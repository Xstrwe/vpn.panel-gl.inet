use crate::config::Config;
use crate::proto::{
    client_handshake, derive_psk, read_frame, write_frame, CommitMsg, FrameState, Message, ProposeMsg,
    SessionKeys, StateMsg,
};
use rustls::pki_types::ServerName;
use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};
use std::fs;
use std::io::{self, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::process::Command;
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

enum Stream {
    Plain(TcpStream),
    Tls(StreamOwned<ClientConnection, TcpStream>),
}

impl Read for Stream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Stream::Plain(s) => s.read(buf),
            Stream::Tls(s) => s.read(buf),
        }
    }
}
impl Write for Stream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Stream::Plain(s) => s.write(buf),
            Stream::Tls(s) => s.write(buf),
        }
    }
    fn flush(&mut self) -> io::Result<()> {
        match self {
            Stream::Plain(s) => s.flush(),
            Stream::Tls(s) => s.flush(),
        }
    }
}

impl Stream {
    fn set_timeouts(&self, d: Duration) {
        let sock = match self {
            Stream::Plain(s) => s,
            Stream::Tls(s) => s.get_ref(),
        };
        let _ = sock.set_read_timeout(Some(d));
        let _ = sock.set_write_timeout(Some(d));
    }
}

struct Session {
    stream: Stream,
    keys: SessionKeys,
    frames: FrameState,
    via: &'static str,
}

fn now_iso() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    // UTC timestamp without pulling chrono.
    let days = secs / 86400;
    let tod = secs % 86400;
    let (y, m, d) = civil_from_days(days as i64);
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
        y,
        m,
        d,
        tod / 3600,
        (tod % 3600) / 60,
        tod % 60
    )
}

fn civil_from_days(z: i64) -> (i32, u32, u32) {
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    (y as i32, m as u32, d as u32)
}

fn json_escape(s: &str) -> String {
    let mut o = String::new();
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            c if c.is_control() => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o
}

fn read_trim(path: &std::path::Path) -> String {
    fs::read_to_string(path)
        .unwrap_or_default()
        .trim()
        .to_string()
}

fn is_ipv4(s: &str) -> bool {
    let parts: Vec<_> = s.split('.').collect();
    parts.len() == 4 && parts.iter().all(|p| p.parse::<u8>().is_ok())
}

fn pick_ip(cfg: &Config) -> Option<String> {
    if is_ipv4(&cfg.resolve_ip) {
        return Some(cfg.resolve_ip.clone());
    }
    let cached = read_trim(&cfg.host_ip_path);
    if is_ipv4(&cached) {
        return Some(cached);
    }
    let sip = read_trim(&cfg.server_ip_path);
    if is_ipv4(&sip) {
        return Some(sip);
    }
    None
}

fn vpn_status(cfg: &Config) -> Vec<(String, String)> {
    let out = Command::new(&cfg.vpn_sh).arg("status").output();
    let text = out
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        .unwrap_or_default();
    text.lines()
        .filter_map(|l| l.split_once('=').map(|(k, v)| (k.to_string(), v.to_string())))
        .collect()
}

fn st_get<'a>(st: &'a [(String, String)], key: &str) -> &'a str {
    st.iter()
        .find(|(k, _)| k == key)
        .map(|(_, v)| v.as_str())
        .unwrap_or("")
}

fn vpn_on(cfg: &Config) -> bool {
    if user_vpn_off(cfg) {
        return false;
    }
    let st = vpn_status(cfg);
    st_get(&st, "active_up") == "1"
}

// The user switched the VPN off. A dead protocol service is not this case.
fn user_vpn_off(cfg: &Config) -> bool {
    cfg.panel_dir.join("tproxy.disabled").exists()
}

fn local_proto(remote: &str) -> Option<&'static str> {
    match remote {
        "naive" => Some("naive"),
        "vless" => Some("vless"),
        "hysteria2" | "hy2" => Some("hy2"),
        "openconnect" | "oc" => Some("oc"),
        "wireguard" | "wg" => Some("wg"),
        _ => None,
    }
}

fn remote_proto(local: &str) -> String {
    match local {
        "hy2" => "hysteria2".into(),
        "oc" => "openconnect".into(),
        "wg" => "wireguard".into(),
        "socks" | "http" | "vless" => "vless".into(),
        other => other.to_string(),
    }
}

fn target_ready(cfg: &Config, local: &str) -> bool {
    let st = vpn_status(cfg);
    match local {
        "naive" => {
            (st_get(&st, "inst_naive") == "1" || std::path::Path::new("/usr/bin/naive").exists())
                && (cfg.panel_dir.join("../naive/config.json").exists()
                    || std::path::Path::new("/etc/naive/config.json").exists()
                    || cfg.panel_dir.join("naive.txt").exists()
                    || std::env::var("VLESS_NAIVE_DIR")
                        .ok()
                        .map(|d| std::path::Path::new(&d).join("config.json").exists())
                        .unwrap_or(false))
        }
        "vless" => {
            (st_get(&st, "inst_xray") == "1" || std::path::Path::new("/usr/bin/xray").exists())
                && (cfg.panel_dir.join("config.json").exists() || cfg.panel_dir.join("link.txt").exists())
        }
        "hy2" => {
            (st_get(&st, "inst_hysteria") == "1" || std::path::Path::new("/usr/bin/hysteria").exists())
                && (std::env::var("VLESS_HYSTERIA_DIR")
                    .ok()
                    .map(|d| std::path::Path::new(&d).join("client.yaml").exists())
                    .unwrap_or_else(|| std::path::Path::new("/etc/hysteria/client.yaml").exists())
                    || cfg.panel_dir.join("hy2.txt").exists())
        }
        "oc" => {
            st_get(&st, "inst_openconnect") == "1"
                || st_get(&st, "oc_conf") == "1"
                || std::path::Path::new("/usr/sbin/openconnect").exists()
        }
        "wg" => {
            (st_get(&st, "inst_wireguard") == "1"
                || st_get(&st, "wg_conf") == "1"
                || std::path::Path::new("/usr/bin/wg").exists())
                && (cfg.panel_dir.join("wg.json").exists() || cfg.panel_dir.join("wg.conf").exists())
        }
        _ => false,
    }
}

fn health_ok(cfg: &Config) -> bool {
    if let Ok(cmd) = std::env::var("VPS_SYNC_HEALTH") {
        return Command::new("sh")
            .arg(cmd)
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
    }
    let out = Command::new(&cfg.vpn_sh).arg("health").output();
    out.ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim() == "ok")
        .unwrap_or(false)
}

fn switch_proto(cfg: &Config, local: &str) -> bool {
    Command::new(&cfg.vpn_sh)
        .args(["cardinal-proto", local])
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn release_vpn(cfg: &Config) -> bool {
    Command::new(&cfg.vpn_sh)
        .arg("release")
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn load_prev(cfg: &Config) -> (bool, String) {
    let text = fs::read_to_string(&cfg.status_path).unwrap_or_default();
    let blocked = text.contains("\"ip_blocked\":true") || text.contains("\"ip_blocked\": true");
    (blocked, text)
}

fn write_status(
    cfg: &Config,
    ok: bool,
    error: &str,
    active: &str,
    remote: &str,
    epoch: Option<u64>,
    phase: &str,
    next: &str,
    wait_seconds: u16,
    via: &str,
) {
    let (prev_blocked, _) = load_prev(cfg);
    // A successful state check with a healthy local protocol clears the warning.
    // A failed check keeps the previous ip_blocked value.
    let blocked = if ok && error.is_empty() && health_ok(cfg) {
        false
    } else {
        prev_blocked
    };
    let epoch_json = epoch
        .map(|e| e.to_string())
        .unwrap_or_else(|| "null".into());
    let body = format!(
        "{{\"ok\":{},\"checked_at\":\"{}\",\"active_protocol\":\"{}\",\"remote_protocol\":\"{}\",\"epoch\":{},\"phase\":\"{}\",\"next_protocol\":\"{}\",\"wait_seconds\":{},\"reason\":\"{}\",\"via\":\"{}\",\"iat\":{{\"state\":\"\",\"median_ms\":null,\"p95_ms\":null}},\"clients\":{{\"router\":null,\"hidemefi\":null}},\"error\":\"{}\",\"ip_blocked\":{},\"failed_protocols\":[]}}\n",
        if ok { "true" } else { "false" },
        now_iso(),
        json_escape(active),
        json_escape(remote),
        epoch_json,
        json_escape(phase),
        json_escape(next),
        wait_seconds,
        json_escape(phase),
        json_escape(via),
        json_escape(error),
        if blocked { "true" } else { "false" }
    );
    let tmp = cfg.status_path.with_extension("tmp");
    let _ = fs::write(&tmp, body);
    let _ = fs::rename(&tmp, &cfg.status_path);
}

fn set_blocked(cfg: &Config, blocked: bool) {
    let text = fs::read_to_string(&cfg.status_path).unwrap_or_else(|_| "{}".into());
    let next = if blocked {
        text.replace("\"ip_blocked\":false", "\"ip_blocked\":true")
            .replace("\"ip_blocked\": false", "\"ip_blocked\":true")
    } else {
        text.replace("\"ip_blocked\":true", "\"ip_blocked\":false")
            .replace("\"ip_blocked\": true", "\"ip_blocked\":false")
    };
    let _ = fs::write(&cfg.status_path, next);
}

fn connect_tcp(addr: &str, timeout: Duration) -> io::Result<TcpStream> {
    let mut last = io::Error::new(io::ErrorKind::TimedOut, "connect");
    for a in addr.to_socket_addrs()? {
        match TcpStream::connect_timeout(&a, timeout) {
            Ok(s) => {
                let _ = s.set_nodelay(true);
                return Ok(s);
            }
            Err(e) => last = e,
        }
    }
    Err(last)
}

fn socks_addr_for(local: &str) -> String {
    match local {
        "hy2" => std::env::var("CARDINAL_HY2_SOCKS").unwrap_or_else(|_| "127.0.0.1:10818".into()),
        "naive" => std::env::var("CARDINAL_NAIVE_SOCKS").unwrap_or_else(|_| "127.0.0.1:10828".into()),
        _ => std::env::var("CARDINAL_SOCKS").unwrap_or_else(|_| "127.0.0.1:10808".into()),
    }
}

fn split_host_port(addr: &str, default_port: u16) -> (String, u16) {
    if let Some((h, p)) = addr.rsplit_once(':') {
        if let Ok(port) = p.parse::<u16>() {
            return (h.trim_matches(|c| c == '[' || c == ']').to_string(), port);
        }
    }
    (addr.to_string(), default_port)
}

fn socks_connect(socks: &str, dest: &str, timeout: Duration) -> io::Result<TcpStream> {
    let mut s = connect_tcp(socks, timeout)?;
    s.set_read_timeout(Some(timeout))?;
    s.set_write_timeout(Some(timeout))?;
    s.write_all(&[0x05, 0x01, 0x00])?;
    let mut resp = [0u8; 2];
    s.read_exact(&mut resp)?;
    if resp != [0x05, 0x00] {
        return Err(io::Error::new(io::ErrorKind::Other, "socks auth"));
    }
    let (host, port) = split_host_port(dest, 17892);
    let mut req = vec![0x05, 0x01, 0x00];
    if is_ipv4(&host) {
        req.push(0x01);
        for part in host.split('.') {
            req.push(part.parse::<u8>().unwrap_or(0));
        }
    } else {
        req.push(0x03);
        req.push(host.len() as u8);
        req.extend_from_slice(host.as_bytes());
    }
    req.extend_from_slice(&port.to_be_bytes());
    s.write_all(&req)?;
    let mut hdr = [0u8; 4];
    s.read_exact(&mut hdr)?;
    if hdr[1] != 0x00 {
        return Err(io::Error::new(io::ErrorKind::Other, "socks connect"));
    }
    match hdr[3] {
        0x01 => {
            let mut skip = [0u8; 6];
            s.read_exact(&mut skip)?;
        }
        0x03 => {
            let mut n = [0u8; 1];
            s.read_exact(&mut n)?;
            let mut skip = vec![0u8; n[0] as usize + 2];
            s.read_exact(&mut skip)?;
        }
        0x04 => {
            let mut skip = [0u8; 18];
            s.read_exact(&mut skip)?;
        }
        _ => return Err(io::Error::new(io::ErrorKind::Other, "socks atyp")),
    }
    Ok(s)
}

fn tls_config(cfg: &Config) -> io::Result<Arc<ClientConfig>> {
    let mut roots = RootCertStore::empty();
    if let Some(ca) = &cfg.tls_ca {
        let file = fs::File::open(ca)?;
        let mut rd = io::BufReader::new(file);
        for cert in rustls_pemfile::certs(&mut rd) {
            let cert = cert.map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
            roots
                .add(cert)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
        }
    } else {
        roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    }
    let mut config = ClientConfig::builder()
        .with_root_certificates(roots)
        .with_no_client_auth();
    if cfg.tls_insecure {
        config
            .dangerous()
            .set_certificate_verifier(Arc::new(NoVerify));
    }
    config.alpn_protocols.clear();
    Ok(Arc::new(config))
}

#[derive(Debug)]
struct NoVerify;

impl rustls::client::danger::ServerCertVerifier for NoVerify {
    fn verify_server_cert(
        &self,
        _end_entity: &rustls::pki_types::CertificateDer<'_>,
        _intermediates: &[rustls::pki_types::CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: rustls::pki_types::UnixTime,
    ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        Ok(rustls::client::danger::ServerCertVerified::assertion())
    }
    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &rustls::pki_types::CertificateDer<'_>,
        _dss: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Ok(rustls::client::danger::HandshakeSignatureValid::assertion())
    }
    fn verify_tls13_signature(
        &self,
        _message: &[u8],
        _cert: &rustls::pki_types::CertificateDer<'_>,
        _dss: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        Ok(rustls::client::danger::HandshakeSignatureValid::assertion())
    }
    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        rustls::crypto::ring::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

fn tls_connect(cfg: &Config, timeout: Duration) -> io::Result<Stream> {
    let host = cfg.host();
    let ip = pick_ip(cfg).or_else(|| {
        (host.as_str(), cfg.fallback_port)
            .to_socket_addrs()
            .ok()
            .and_then(|mut i| i.next())
            .map(|a| a.ip().to_string())
    });
    let ip = ip.ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no server ip"))?;
    let addr = format!("{}:{}", ip, cfg.fallback_port);
    let tcp = connect_tcp(&addr, timeout)?;
    tcp.set_read_timeout(Some(timeout))?;
    tcp.set_write_timeout(Some(timeout))?;
    let config = tls_config(cfg)?;
    let name = ServerName::try_from(host)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "bad sni"))?;
    let conn = ClientConnection::new(config, name)
        .map_err(|e| io::Error::new(io::ErrorKind::Other, e.to_string()))?;
    let mut tls = StreamOwned::new(conn, tcp);
    // Force handshake now.
    tls.flush()?;
    while tls.conn.is_handshaking() {
        tls.conn
            .complete_io(&mut tls.sock)
            .map_err(|e| io::Error::new(io::ErrorKind::Other, e.to_string()))?;
    }
    if tls.conn.protocol_version() != Some(rustls::ProtocolVersion::TLSv1_3) {
        return Err(io::Error::new(io::ErrorKind::Other, "tls not 1.3"));
    }
    Ok(Stream::Tls(tls))
}

fn addr_path(cfg: &Config) -> std::path::PathBuf {
    cfg.panel_dir.join("cardinal-intunnel")
}

fn remember_addr(cfg: &Config, proto: &str, addr: &str) {
    if proto.is_empty() || addr.is_empty() {
        return;
    }
    let path = addr_path(cfg);
    let mut lines: Vec<String> = fs::read_to_string(&path)
        .unwrap_or_default()
        .lines()
        .filter(|l| !l.starts_with(&format!("{proto} ")))
        .map(|l| l.to_string())
        .collect();
    lines.push(format!("{proto} {addr}"));
    let _ = fs::write(path, lines.join("\n") + "\n");
}

fn remembered_addr(cfg: &Config, proto: &str) -> String {
    let path = addr_path(cfg);
    fs::read_to_string(path)
        .unwrap_or_default()
        .lines()
        .find_map(|l| {
            let (p, a) = l.split_once(' ')?;
            if p == proto {
                Some(a.to_string())
            } else {
                None
            }
        })
        .unwrap_or_default()
}

fn tunnel_dest(cfg: &Config, local: &str, advertised: &str) -> String {
    if !advertised.is_empty() {
        return advertised.to_string();
    }
    let saved = remembered_addr(cfg, local);
    if !saved.is_empty() {
        return saved;
    }
    format!("127.0.0.1:{}", cfg.tunnel_port)
}

fn device_connect(dev: &str, dest: &str, timeout: Duration) -> io::Result<TcpStream> {
    if std::env::var("CARDINAL_DIRECT_TUNNEL").ok().as_deref() == Some("1") {
        return connect_tcp(dest, timeout);
    }
    let sock = socket2_connect(dev, dest, timeout)?;
    Ok(sock)
}

fn socket2_connect(dev: &str, dest: &str, timeout: Duration) -> io::Result<TcpStream> {
    let mut last = io::Error::new(io::ErrorKind::NotFound, "no address");
    for addr in dest.to_socket_addrs()? {
        match connect_bound(dev, &addr, timeout) {
            Ok(s) => return Ok(s),
            Err(e) => last = e,
        }
    }
    Err(last)
}

fn connect_bound(dev: &str, addr: &std::net::SocketAddr, timeout: Duration) -> io::Result<TcpStream> {
    use std::os::unix::io::FromRawFd;
    let domain = if addr.is_ipv4() { libc::AF_INET } else { libc::AF_INET6 };
    let fd = unsafe { libc::socket(domain, libc::SOCK_STREAM, 0) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let dev_c = std::ffi::CString::new(dev).map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e.to_string()))?;
    let rc = unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_BINDTODEVICE,
            dev_c.as_ptr() as *const libc::c_void,
            dev_c.as_bytes_with_nul().len() as libc::socklen_t,
        )
    };
    if rc != 0 {
        let err = io::Error::last_os_error();
        unsafe { libc::close(fd) };
        return Err(err);
    }
    let stream = unsafe { TcpStream::from_raw_fd(fd) };
    stream.set_nonblocking(true)?;
    let rc = unsafe {
        match addr {
            std::net::SocketAddr::V4(v4) => {
                let mut sa: libc::sockaddr_in = std::mem::zeroed();
                sa.sin_family = libc::AF_INET as libc::sa_family_t;
                sa.sin_port = v4.port().to_be();
                sa.sin_addr = libc::in_addr {
                    s_addr: u32::from_ne_bytes(v4.ip().octets()),
                };
                libc::connect(
                    std::os::unix::io::AsRawFd::as_raw_fd(&stream),
                    &sa as *const _ as *const libc::sockaddr,
                    std::mem::size_of_val(&sa) as libc::socklen_t,
                )
            }
            std::net::SocketAddr::V6(v6) => {
                let mut sa: libc::sockaddr_in6 = std::mem::zeroed();
                sa.sin6_family = libc::AF_INET6 as libc::sa_family_t;
                sa.sin6_port = v6.port().to_be();
                sa.sin6_addr = libc::in6_addr {
                    s6_addr: v6.ip().octets(),
                };
                libc::connect(
                    std::os::unix::io::AsRawFd::as_raw_fd(&stream),
                    &sa as *const _ as *const libc::sockaddr,
                    std::mem::size_of_val(&sa) as libc::socklen_t,
                )
            }
        }
    };
    match rc {
        0 => {}
        _ if io::Error::last_os_error().raw_os_error() == Some(libc::EINPROGRESS) => {
            let start = Instant::now();
            loop {
                if start.elapsed() > timeout {
                    return Err(io::Error::new(io::ErrorKind::TimedOut, "connect"));
                }
                match stream.take_error()? {
                    Some(err) => return Err(err),
                    None => {
                        if stream.peer_addr().is_ok() {
                            break;
                        }
                    }
                }
                thread::sleep(Duration::from_millis(20));
            }
        }
        _ => return Err(io::Error::last_os_error()),
    }
    stream.set_nonblocking(false)?;
    let _ = stream.set_nodelay(true);
    Ok(stream)
}

fn open_tunnel(cfg: &Config, local: &str, advertised: &str, timeout: Duration) -> io::Result<TcpStream> {
    let dest = tunnel_dest(cfg, local, advertised);
    match local {
        "wg" => device_connect("wg-aurora", &dest, timeout),
        "oc" => device_connect("oc-aurora", &dest, timeout),
        "hy2" | "naive" | "vless" | "socks" | "http" => socks_connect(&socks_addr_for(local), &dest, timeout),
        _ => socks_connect(&socks_addr_for("vless"), &dest, timeout),
    }
}

fn open_fallback(cfg: &Config, timeout: Duration) -> io::Result<Session> {
    let psk = derive_psk(&cfg.token);
    let mut stream = tls_connect(cfg, timeout)?;
    stream.set_timeouts(timeout);
    let (keys, frames) = client_handshake(&mut stream, &psk)?;
    Ok(Session {
        stream,
        keys,
        frames,
        via: "fallback",
    })
}

fn open_session(cfg: &Config, timeout: Duration) -> io::Result<Session> {
    let psk = derive_psk(&cfg.token);
    let local = st_get(&vpn_status(cfg), "proto").to_string();
    if vpn_on(cfg) && !local.is_empty() {
        if let Ok(tcp) = open_tunnel(cfg, &local, "", timeout) {
            let mut stream = Stream::Plain(tcp);
            stream.set_timeouts(timeout);
            if let Ok((keys, frames)) = client_handshake(&mut stream, &psk) {
                return Ok(Session {
                    stream,
                    keys,
                    frames,
                    via: "tunnel",
                });
            }
        }
    }
    open_fallback(cfg, timeout)
}

fn apply_state(cfg: &Config, state: &StateMsg, via: &str, error: &str) {
    let st = vpn_status(cfg);
    let active = remote_proto(st_get(&st, "proto"));
    write_status(
        cfg,
        error.is_empty(),
        error,
        &active,
        &state.active_protocol,
        Some(state.epoch),
        &state.phase,
        &state.next_protocol,
        state.wait_seconds,
        via,
    );
}

fn send_ack(cfg: &Config, sess: &mut Session, epoch: u64) -> io::Result<()> {
    write_frame(
        &mut sess.stream,
        &sess.keys.c2s,
        &mut sess.frames,
        &Message::Ack {
            epoch,
            client: cfg.client_name.clone(),
        },
    )
}

fn ensure_fallback(cfg: &Config, sess: &mut Session, deadline_ms: u64) -> io::Result<()> {
    if sess.via == "fallback" {
        return Ok(());
    }
    loop {
        match open_fallback(cfg, Duration::from_secs(8)) {
            Ok(next) => {
                *sess = next;
                return Ok(());
            }
            Err(e) => {
                if deadline_ms != 0 && crate::proto::now_ms() >= deadline_ms {
                    return Err(e);
                }
                thread::sleep(Duration::from_millis(300));
            }
        }
    }
}

fn handle_propose(
    cfg: &Config,
    sess: &mut Session,
    p: &ProposeMsg,
    released_epoch: &mut Option<u64>,
) -> io::Result<()> {
    remember_addr(cfg, local_proto(&p.current_protocol).unwrap_or(""), &p.in_tunnel_address);
    if user_vpn_off(cfg) {
        // Stay off, but acknowledge so an idle client does not block the server.
        if sess.via != "fallback" {
            let _ = ensure_fallback(cfg, sess, p.deadline_ms);
        }
        send_ack(cfg, sess, p.epoch)?;
        return Ok(());
    }
    let Some(local) = local_proto(&p.next_protocol) else {
        write_status(
            cfg,
            false,
            "unknown next protocol",
            "",
            &p.current_protocol,
            Some(p.epoch),
            "proposing",
            &p.next_protocol,
            p.wait_seconds,
            sess.via,
        );
        return Ok(());
    };
    if !target_ready(cfg, local) {
        write_status(
            cfg,
            false,
            "next protocol is not available locally",
            "",
            &p.current_protocol,
            Some(p.epoch),
            "proposing",
            &p.next_protocol,
            p.wait_seconds,
            sess.via,
        );
        return Ok(());
    }
    if *released_epoch != Some(p.epoch) {
        let _ = release_vpn(cfg);
        *released_epoch = Some(p.epoch);
    }
    ensure_fallback(cfg, sess, p.deadline_ms)?;
    send_ack(cfg, sess, p.epoch)?;
    write_status(
        cfg,
        true,
        "",
        &remote_proto(st_get(&vpn_status(cfg), "proto")),
        &p.current_protocol,
        Some(p.epoch),
        "proposing",
        &p.next_protocol,
        p.wait_seconds,
        sess.via,
    );
    Ok(())
}

fn confirm_in_tunnel(cfg: &Config, local: &str, advertised: &str) -> bool {
    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline {
        if let Ok(tcp) = open_tunnel(cfg, local, advertised, Duration::from_secs(3)) {
            let psk = derive_psk(&cfg.token);
            let mut stream = Stream::Plain(tcp);
            stream.set_timeouts(Duration::from_secs(5));
            if let Ok((keys, mut frames)) = client_handshake(&mut stream, &psk) {
                if write_frame(
                    &mut stream,
                    &keys.c2s,
                    &mut frames,
                    &Message::GetState {
                        client: cfg.client_name.clone(),
                    },
                )
                .is_ok()
                {
                    return true;
                }
            }
        }
        thread::sleep(Duration::from_millis(250));
    }
    false
}

fn handle_commit(cfg: &Config, sess: &Session, c: &CommitMsg) -> io::Result<bool> {
    remember_addr(
        cfg,
        local_proto(&c.next_protocol).unwrap_or(""),
        &c.in_tunnel_address,
    );
    // wait_seconds 0 means switch now.
    if c.wait_seconds > 0 {
        thread::sleep(Duration::from_secs(c.wait_seconds as u64));
    }
    Ok(activate_committed(cfg, sess, c, c.wait_seconds))
}

// Switch to the protocol Cardinal committed. Used by CommitSwitch and by
// recovery from State. Returns true only when activation was actually tried.
// A dead local service is not the user turning the VPN off.
fn activate_committed(cfg: &Config, sess: &Session, c: &CommitMsg, wait: u16) -> bool {
    if user_vpn_off(cfg) {
        write_status(
            cfg,
            false,
            "VPN is off",
            &remote_proto(st_get(&vpn_status(cfg), "proto")),
            &c.next_protocol,
            Some(c.epoch),
            "switched",
            &c.next_protocol,
            wait,
            sess.via,
        );
        return false;
    }
    let Some(local) = local_proto(&c.next_protocol) else {
        return false;
    };
    let mut ok = false;
    for _ in 0..3 {
        if switch_proto(cfg, local) && health_ok(cfg) {
            ok = true;
            break;
        }
        thread::sleep(Duration::from_secs(
            std::env::var("VPS_SYNC_ATTEMPT_PAUSE")
                .ok()
                .and_then(|v| v.parse().ok())
                .unwrap_or(1),
        ));
    }
    if ok {
        let local = local_proto(&c.next_protocol).unwrap_or("");
        let _ = confirm_in_tunnel(cfg, local, &c.in_tunnel_address);
        set_blocked(cfg, false);
        write_status(
            cfg,
            true,
            "",
            &c.next_protocol,
            &c.next_protocol,
            Some(c.epoch),
            "switched",
            "",
            wait,
            sess.via,
        );
    } else {
        set_blocked(cfg, true);
        write_status(
            cfg,
            false,
            "no protocol passed health after 3 attempts",
            &remote_proto(st_get(&vpn_status(cfg), "proto")),
            &c.next_protocol,
            Some(c.epoch),
            "switched",
            &c.next_protocol,
            wait,
            sess.via,
        );
        // write_status preserves previous ip_blocked; force true after.
        set_blocked(cfg, true);
    }
    true
}

fn switch_pending(phase: &str) -> bool {
    matches!(phase, "proposing" | "committing")
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Attempt {
    epoch: u64,
    active_protocol: String,
    activate_at_ms: u64,
}

fn attempt_of(state: &StateMsg) -> Attempt {
    Attempt {
        epoch: state.epoch,
        active_protocol: state.active_protocol.clone(),
        activate_at_ms: state.activate_at_ms,
    }
}

// Seconds still left before activate_at_ms, never more than wait_seconds.
fn remaining_activate_secs(state: &StateMsg) -> u64 {
    let cap = state.wait_seconds as u64;
    if state.activate_at_ms == 0 {
        return 0;
    }
    let now = crate::proto::now_ms();
    if state.activate_at_ms <= now {
        return 0;
    }
    let remain_ms = state.activate_at_ms - now;
    let remain_secs = remain_ms.div_ceil(1000);
    remain_secs.min(cap)
}

fn idle_timeout() -> Duration {
    let secs = std::env::var("CARDINAL_IDLE_SECS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(30);
    Duration::from_secs(secs.max(1))
}

// Follow the server's committed protocol when this session learned it from State
// rather than from CommitSwitch. An uncommitted proposal, a pending switch, a
// user-disabled VPN, and an epoch that already failed activation are left alone.
fn reconcile_committed(
    cfg: &Config,
    sess: &Session,
    state: &StateMsg,
    attempted: &mut Option<Attempt>,
) {
    if switch_pending(&state.phase) {
        return;
    }
    if state.phase != "idle" && state.phase != "switched" && state.phase != "confirming" {
        return;
    }
    remember_addr(
        cfg,
        local_proto(&state.active_protocol).unwrap_or(""),
        &state.in_tunnel_address,
    );
    let proto = st_get(&vpn_status(cfg), "proto").to_string();
    if proto.is_empty() || local_proto(&state.active_protocol).is_none() {
        return;
    }
    let local = remote_proto(&proto);
    let released = std::path::Path::new("/tmp/cardinal-released").exists();
    if state.active_protocol.is_empty() || (state.active_protocol == local && !released) {
        *attempted = None;
        return;
    }
    let key = attempt_of(state);
    if attempted.as_ref() == Some(&key) {
        return;
    }
    // Recovery after a dead service still follows the server. Only the user
    // switching the VPN off leaves the router where it is.
    if user_vpn_off(cfg) {
        return;
    }
    let remain = remaining_activate_secs(state);
    if remain > 0 {
        thread::sleep(Duration::from_secs(remain));
    }
    let commit = CommitMsg {
        epoch: state.epoch,
        current_protocol: local,
        next_protocol: state.active_protocol.clone(),
        wait_seconds: state.wait_seconds,
        activate_at_ms: state.activate_at_ms,
        in_tunnel_address: state.in_tunnel_address.clone(),
    };
    let wait = commit.wait_seconds;
    // Record the attempt only after activation was actually tried. A user-off
    // VPN or an unsupported protocol must not suppress a later recovery.
    if activate_committed(cfg, sess, &commit, wait) {
        *attempted = Some(key);
    }
}

fn session_loop(
    cfg: &Config,
    mut sess: Session,
    once: bool,
    stay_for_switch: bool,
    attempted: &mut Option<Attempt>,
) -> io::Result<StateMsg> {
    write_frame(
        &mut sess.stream,
        &sess.keys.c2s,
        &mut sess.frames,
        &Message::GetState {
            client: cfg.client_name.clone(),
        },
    )?;
    let mut last = StateMsg {
        epoch: 0,
        phase: "idle".into(),
        active_protocol: String::new(),
        next_protocol: String::new(),
        wait_seconds: 0,
        deadline_ms: 0,
        activate_at_ms: 0,
        in_tunnel_address: String::new(),
    };
    let idle = if once {
        Duration::from_secs(3)
    } else {
        idle_timeout()
    };
    sess.stream.set_timeouts(idle);
    let mut probe_outstanding = false;
    let mut got_state = false;
    loop {
        match read_frame(&mut sess.stream, &sess.keys.s2c, &mut sess.frames) {
            Ok(Message::State(s)) => {
                probe_outstanding = false;
                got_state = true;
                apply_state(cfg, &s, sess.via, "");
                if !once {
                    reconcile_committed(cfg, &sess, &s, attempted);
                    let proto = st_get(&vpn_status(cfg), "proto").to_string();
                    let local = remote_proto(&proto);
                    if attempted.as_ref() == Some(&attempt_of(&s))
                        && !proto.is_empty()
                        && local_proto(&s.active_protocol).is_some()
                        && !s.active_protocol.is_empty()
                        && s.active_protocol != local
                        && !user_vpn_off(cfg)
                    {
                        write_status(
                            cfg,
                            false,
                            "no protocol passed health after 3 attempts",
                            &local,
                            &s.active_protocol,
                            Some(s.epoch),
                            "switched",
                            &s.active_protocol,
                            s.wait_seconds,
                            sess.via,
                        );
                        set_blocked(cfg, true);
                    }
                }
                last = s;
                if once && !stay_for_switch {
                    return Ok(last);
                }
            }
            Ok(Message::Propose(p)) => {
                probe_outstanding = false;
                // One-shot peek/poll only reads state. The daemon carries a switch through.
                if !once {
                    let mut released = None;
                    handle_propose(cfg, &mut sess, &p, &mut released)?;
                }
                if once && !stay_for_switch {
                    return Ok(last);
                }
            }
            Ok(Message::Commit(c)) => {
                if !once && handle_commit(cfg, &sess, &c)? {
                    *attempted = Some(Attempt {
                        epoch: c.epoch,
                        active_protocol: c.next_protocol.clone(),
                        activate_at_ms: c.activate_at_ms,
                    });
                }
                return Ok(last);
            }
            Ok(_) => {
                probe_outstanding = false;
            }
            Err(e)
                if e.kind() == io::ErrorKind::WouldBlock
                    || e.kind() == io::ErrorKind::TimedOut
                    || e.kind() == io::ErrorKind::UnexpectedEof =>
            {
                if once && !stay_for_switch {
                    if last.epoch == 0 && last.active_protocol.is_empty() {
                        return Err(e);
                    }
                    return Ok(last);
                }
                if once && stay_for_switch && e.kind() == io::ErrorKind::TimedOut {
                    return Ok(last);
                }
                if e.kind() == io::ErrorKind::UnexpectedEof {
                    if got_state && !once {
                        return Ok(last);
                    }
                    return Err(e);
                }
                // A persistent session can be quiet while the server has nothing
                // to push. Probe with GetState. A second timeout means the peer
                // is gone or silent, so the daemon must reconnect.
                if probe_outstanding {
                    if got_state && !once {
                        return Ok(last);
                    }
                    return Err(e);
                }
                write_frame(
                    &mut sess.stream,
                    &sess.keys.c2s,
                    &mut sess.frames,
                    &Message::GetState {
                        client: cfg.client_name.clone(),
                    },
                )?;
                probe_outstanding = true;
            }
            Err(e) => {
                // A session that already received State is a successful session.
                // Ending it must not keep the daemon backoff climbing.
                if got_state && !once {
                    return Ok(last);
                }
                return Err(e);
            }
        }
    }
}

pub fn peek_or_poll(once_timeout: Duration, stay_for_switch: bool) -> i32 {
    let cfg = Config::load();
    if !cfg.have_creds() {
        write_status(
            &cfg,
            false,
            "Cardinal URL or token is not set",
            "",
            "",
            None,
            "",
            "",
            0,
            "",
        );
        return 1;
    }
    let mut attempted = None;
    match open_session(&cfg, once_timeout)
        .and_then(|s| session_loop(&cfg, s, true, stay_for_switch, &mut attempted))
    {
        Ok(_) => 0,
        Err(e) => {
            write_status(
                &cfg,
                false,
                &format!("could not fetch Cardinal state: {e}"),
                "",
                "",
                None,
                "",
                "",
                0,
                "",
            );
            1
        }
    }
}

pub fn reset() -> i32 {
    let cfg = Config::load();
    set_blocked(&cfg, false);
    peek_or_poll(Duration::from_secs(8), true)
}

pub fn daemon() -> i32 {
    let mut backoff = 1u64;
    let mut attempted = None;
    loop {
        let cfg = Config::load();
        if !cfg.enabled || !cfg.have_creds() {
            thread::sleep(Duration::from_secs(cfg.interval_sec.max(1)));
            continue;
        }
        match open_session(&cfg, Duration::from_secs(8))
            .and_then(|s| session_loop(&cfg, s, false, true, &mut attempted))
        {
            Ok(_) => backoff = 1,
            Err(_) => {
                thread::sleep(Duration::from_secs(backoff));
                backoff = (backoff * 2).min(30);
                continue;
            }
        }
        thread::sleep(Duration::from_millis(200));
        let _ = Instant::now();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    static ENV_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn healthy_success_clears_ip_blocked() {
        let _guard = ENV_LOCK.lock().unwrap();
        let dir = std::env::temp_dir().join(format!("cardinal-block-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let status = dir.join("status.json");
        let health = dir.join("health.sh");
        fs::write(
            &status,
            "{\"ok\":false,\"ip_blocked\":true,\"failed_protocols\":[\"vless\"]}\n",
        )
        .unwrap();
        fs::write(&health, "#!/bin/sh\nexit 0\n").unwrap();
        let mut perms = fs::metadata(&health).unwrap().permissions();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            perms.set_mode(0o755);
        }
        fs::set_permissions(&health, perms).unwrap();
        std::env::set_var("VPS_SYNC_STATUS", &status);
        std::env::set_var("VPS_SYNC_HEALTH", &health);
        std::env::set_var("VPS_SYNC_CONF", dir.join("missing.conf"));
        let cfg = Config::load();
        write_status(
            &cfg,
            true,
            "",
            "vless",
            "vless",
            Some(4),
            "idle",
            "",
            60,
            "tunnel",
        );
        let text = fs::read_to_string(&status).unwrap();
        assert!(text.contains("\"ok\":true"), "{text}");
        assert!(text.contains("\"ip_blocked\":false"), "{text}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn wireguard_maps_to_the_panel_client() {
        assert_eq!(local_proto("wireguard"), Some("wg"));
        assert_eq!(local_proto("wg"), Some("wg"));
        assert_eq!(remote_proto("wg"), "wireguard");
        assert_eq!(local_proto("vless"), Some("vless"));
        assert_eq!(remote_proto("hy2"), "hysteria2");
        assert_eq!(remote_proto("oc"), "openconnect");
    }

    #[test]
    fn failed_check_keeps_ip_blocked() {
        let _guard = ENV_LOCK.lock().unwrap();
        let dir = std::env::temp_dir().join(format!("cardinal-block-keep-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let status = dir.join("status.json");
        fs::write(&status, "{\"ok\":false,\"ip_blocked\":true}\n").unwrap();
        std::env::set_var("VPS_SYNC_STATUS", &status);
        std::env::set_var("VPS_SYNC_CONF", dir.join("missing.conf"));
        let cfg = Config::load();
        write_status(
            &cfg,
            false,
            "could not fetch Cardinal state",
            "vless",
            "",
            None,
            "",
            "",
            0,
            "",
        );
        let text = fs::read_to_string(&status).unwrap();
        assert!(text.contains("\"ip_blocked\":true"), "{text}");
        let _ = fs::remove_dir_all(&dir);
    }
}
