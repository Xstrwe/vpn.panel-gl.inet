use crate::config::Config;
use crate::profile::apply_settings;
use crate::proto::{
    client_handshake, derive_psk, read_frame, read_frame_buf, write_frame, ClientStatusMsg,
    CommitMsg, FrameState, Message, PollClientMsg, ProposeMsg, ReportFailureMsg, SessionKeys,
    StateMsg,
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
    fn sock(&self) -> &TcpStream {
        match self {
            Stream::Plain(s) => s,
            Stream::Tls(s) => s.get_ref(),
        }
    }
    fn set_timeouts(&self, d: Duration) {
        self.set_read_timeout(d);
        self.set_write_timeout(d);
    }
    fn set_read_timeout(&self, d: Duration) {
        let _ = self.sock().set_read_timeout(Some(d));
    }
    fn set_write_timeout(&self, d: Duration) {
        let _ = self.sock().set_write_timeout(Some(d));
    }
}

struct Session {
    stream: Stream,
    keys: SessionKeys,
    frames: FrameState,
    via: &'static str,
    rx: Vec<u8>,
    url: String,
    token: String,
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
        .filter_map(|l| {
            l.split_once('=')
                .map(|(k, v)| (k.to_string(), v.to_string()))
        })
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

fn nonempty(path: &std::path::Path) -> bool {
    fs::metadata(path).map(|m| m.len() > 0).unwrap_or(false)
}

fn installed_flag(st: &[(String, String)], key: &str, bin: &str) -> bool {
    let reported = st_get(st, key);
    if !reported.is_empty() {
        return reported == "1";
    }
    std::path::Path::new(bin).exists()
}

fn wg_installed(st: &[(String, String)]) -> bool {
    let reported = st_get(st, "inst_wireguard");
    if !reported.is_empty() {
        return reported == "1";
    }
    false
}

// Match vpn.sh proto_ready: the client proto_switch actually starts, plus the
// saved config that start uses.
fn target_ready(cfg: &Config, local: &str) -> bool {
    let st = vpn_status(cfg);
    match local {
        "vless" => nonempty(&cfg.panel_dir.join("link.txt")),
        "socks" => nonempty(&cfg.panel_dir.join("socks.json")),
        "http" => nonempty(&cfg.panel_dir.join("http.json")),
        "hy2" => {
            let yaml = std::env::var("VLESS_HYSTERIA_DIR")
                .map(|d| std::path::PathBuf::from(d).join("client.yaml"))
                .unwrap_or_else(|_| std::path::PathBuf::from("/etc/hysteria/client.yaml"));
            installed_flag(&st, "inst_hysteria", "/usr/bin/hysteria") && nonempty(&yaml)
        }
        "naive" => {
            let json = std::env::var("VLESS_NAIVE_DIR")
                .map(|d| std::path::PathBuf::from(d).join("config.json"))
                .unwrap_or_else(|_| std::path::PathBuf::from("/etc/naive/config.json"));
            installed_flag(&st, "inst_naive", "/usr/bin/naive") && nonempty(&json)
        }
        "wg" => wg_installed(&st) && nonempty(&cfg.panel_dir.join("wg.json")),
        "oc" => {
            let json = std::env::var("VLESS_OC_DIR")
                .map(|d| std::path::PathBuf::from(d).join("config.json"))
                .unwrap_or_else(|_| std::path::PathBuf::from("/etc/openconnect/config.json"));
            installed_flag(&st, "inst_openconnect", "/usr/sbin/openconnect") && nonempty(&json)
        }
        _ => false,
    }
}

fn health_cache_path() -> std::path::PathBuf {
    std::env::var("VLESS_HEALTH_CACHE")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|_| std::path::PathBuf::from("/tmp/aurora-health"))
}

fn health_ok_fresh(cfg: &Config) -> bool {
    let _ = fs::remove_file(health_cache_path());
    health_ok(cfg)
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

fn service_up(cfg: &Config, local: &str) -> bool {
    let st = vpn_status(cfg);
    match local {
        "hy2" => st_get(&st, "hysteria") == "1",
        "naive" => st_get(&st, "naive") == "1",
        "wg" => st_get(&st, "wireguard") == "1",
        "oc" => st_get(&st, "openconnect") == "1",
        _ => st_get(&st, "running") == "1" || st_get(&st, "active_up") == "1",
    }
}

fn launch_candidate(cfg: &Config, local: &str) -> bool {
    Command::new(&cfg.vpn_sh)
        .args(["cardinal-launch", local])
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn sync_still_current(cfg: &Config, sess: &Session) -> bool {
    let fresh = Config::load();
    fresh.enabled && fresh.base_url == sess.url && fresh.token == sess.token && cfg.enabled
}

fn apply_message_settings(
    cfg: &Config,
    sess: &Session,
    remote: &str,
    port: u16,
    profile: &str,
    failed: &mut Vec<String>,
) -> io::Result<bool> {
    if !sync_still_current(cfg, sess) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "sync settings changed",
        ));
    }
    apply_settings(
        cfg,
        &sess.url,
        &sess.token,
        remote,
        port,
        profile,
        &cfg.host(),
        failed,
    )
}

fn restart_if_settings_changed(cfg: &Config, remote: &str, changed: bool, cycle: &FailureCycle) {
    if !changed || cycle.active || cycle.waiting {
        return;
    }
    let local = st_get(&vpn_status(cfg), "proto").to_string();
    if local.is_empty() || remote_proto(&local) != remote || !service_up(cfg, &local) {
        return;
    }
    let Some(local) = local_proto(remote) else {
        return;
    };
    let _ = Command::new(&cfg.vpn_sh)
        .args(["cardinal-proto", local])
        .status();
}

fn switch_proto(cfg: &Config, local: &str) -> bool {
    Command::new(&cfg.vpn_sh)
        .args(["cardinal-proto", local])
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

#[derive(Clone, Debug, Default)]
struct FailureCycle {
    active: bool,
    waiting: bool,
    pending_report: bool,
    awaiting_report_reply: bool,
    exhausted: bool,
    epoch: u64,
    asked: String,
    started: String,
    last_working: String,
    failed: Vec<String>,
}

impl FailureCycle {
    fn clear(&mut self) {
        *self = Self::default();
    }

    fn clear_keep_working(&mut self) {
        let working = self.last_working.clone();
        self.clear();
        self.last_working = working;
    }
}

fn candidate_order(cfg: &Config, last_working: &str, failed: &[String]) -> Vec<&'static str> {
    let mut out = Vec::new();
    let all = ["vless", "hy2", "naive", "wg", "oc"];
    if let Some(local) = local_proto(last_working) {
        let remote = remote_proto(local);
        if target_ready(cfg, local) && !failed.iter().any(|f| f == &remote) {
            out.push(local);
        }
    }
    for local in all {
        let remote = remote_proto(local);
        if out.contains(&local) || failed.iter().any(|f| f == &remote) || !target_ready(cfg, local)
        {
            continue;
        }
        out.push(local);
    }
    out
}

fn ensure_fallback(cfg: &Config, sess: &mut Session, idle: Duration) -> io::Result<()> {
    if sess.via == "fallback" {
        return Ok(());
    }
    let mut next = open_fallback(cfg, Duration::from_secs(8))?;
    next.stream.set_timeouts(idle);
    *sess = next;
    Ok(())
}

fn send_report_failure(
    cfg: &Config,
    sess: &mut Session,
    cycle: &mut FailureCycle,
    idle: Duration,
) -> io::Result<()> {
    let msg = Message::ReportFailure(ReportFailureMsg {
        epoch: cycle.epoch,
        client: cfg.client_name.clone(),
        failed: cycle.asked.clone(),
        started: cycle.started.clone(),
    });
    if sess.via != "fallback" && ensure_fallback(cfg, sess, idle).is_err() {
        cycle.pending_report = true;
        return Ok(());
    }
    if write_frame(&mut sess.stream, &sess.keys.c2s, &mut sess.frames, &msg).is_err() {
        cycle.pending_report = true;
        cycle.awaiting_report_reply = false;
        return Ok(());
    }
    cycle.pending_report = false;
    cycle.awaiting_report_reply = true;
    Ok(())
}

fn note_report_reply(cycle: &mut FailureCycle) {
    cycle.awaiting_report_reply = false;
}

fn keep_report_if_unanswered(cycle: &mut FailureCycle) {
    if cycle.awaiting_report_reply {
        cycle.pending_report = true;
        cycle.awaiting_report_reply = false;
    }
}

fn connect_started(
    cfg: &Config,
    sess: &mut Session,
    cycle: &mut FailureCycle,
    advertised: &str,
    idle: Duration,
) -> bool {
    let Some(local) = local_proto(&cycle.started) else {
        return false;
    };
    remember_addr(cfg, local, advertised);
    let connected = switch_proto(cfg, local) && health_ok_fresh(cfg);
    if !connected {
        if !cycle.failed.iter().any(|f| f == &cycle.started) {
            cycle.failed.push(cycle.started.clone());
        }
        if service_up(cfg, local) {
            let _ = release_vpn(cfg);
            mark_released(cfg);
        }
        return false;
    }
    set_blocked(cfg, false);
    cycle.last_working = cycle.started.clone();
    let _ = confirm_once(cfg, sess, local, advertised, idle);
    let working = cycle.last_working.clone();
    cycle.clear();
    cycle.last_working = working;
    true
}

fn try_next_candidate(
    cfg: &Config,
    sess: &mut Session,
    cycle: &mut FailureCycle,
    idle: Duration,
) -> io::Result<()> {
    let mut launched = None;
    for local in candidate_order(cfg, &cycle.last_working, &cycle.failed) {
        if launch_candidate(cfg, local) {
            launched = Some(remote_proto(local));
            break;
        }
        let remote = remote_proto(local);
        if !cycle.failed.iter().any(|f| f == &remote) {
            cycle.failed.push(remote);
        }
    }
    let Some(started) = launched else {
        cycle.active = false;
        cycle.waiting = false;
        cycle.exhausted = true;
        set_blocked(cfg, true);
        write_status(
            cfg,
            false,
            "no remaining protocol could be started",
            &remote_proto(st_get(&vpn_status(cfg), "proto")),
            &cycle.asked,
            Some(cycle.epoch),
            "switched",
            &cycle.asked,
            0,
            sess.via,
        );
        set_blocked(cfg, true);
        return Ok(());
    };
    cycle.started = started;
    cycle.waiting = true;
    write_status(
        cfg,
        false,
        "waiting for Cardinal to start the candidate",
        &remote_proto(st_get(&vpn_status(cfg), "proto")),
        &cycle.asked,
        Some(cycle.epoch),
        "switched",
        &cycle.started,
        0,
        sess.via,
    );
    send_report_failure(cfg, sess, cycle, idle)
}

fn begin_failure_cycle(
    cfg: &Config,
    sess: &mut Session,
    cycle: &mut FailureCycle,
    epoch: u64,
    asked: &str,
    idle: Duration,
) -> io::Result<()> {
    if cycle.exhausted {
        if epoch == cycle.epoch {
            return Ok(());
        }
        cycle.clear_keep_working();
    }
    cycle.active = true;
    cycle.waiting = false;
    cycle.exhausted = false;
    cycle.epoch = epoch;
    cycle.asked = asked.to_string();
    if !asked.is_empty() && !cycle.failed.iter().any(|f| f == asked) {
        cycle.failed.push(asked.to_string());
    }
    try_next_candidate(cfg, sess, cycle, idle)
}

fn fail_started_connect(
    cfg: &Config,
    sess: &mut Session,
    cycle: &mut FailureCycle,
    epoch: u64,
    idle: Duration,
) -> io::Result<()> {
    cycle.asked = cycle.started.clone();
    cycle.epoch = epoch;
    try_next_candidate(cfg, sess, cycle, idle)
}

fn leave_waiting_for(cycle: &FailureCycle, epoch: u64, protocol: &str) -> bool {
    if !cycle.waiting {
        return false;
    }
    if epoch < cycle.epoch {
        return true;
    }
    epoch > cycle.epoch && protocol != cycle.started
}

fn release_vpn(cfg: &Config) -> bool {
    Command::new(&cfg.vpn_sh)
        .arg("release")
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn mark_released(cfg: &Config) {
    let path = cfg.panel_dir.join("cardinal.released");
    if !path.exists() {
        let _ = fs::write(path, b"1\n");
    }
}

fn daemon_running() -> bool {
    let Ok(dir) = fs::read_dir("/proc") else {
        return false;
    };
    for ent in dir.flatten() {
        let cmd = fs::read(ent.path().join("cmdline")).unwrap_or_default();
        if cmd.is_empty() {
            continue;
        }
        let text = String::from_utf8_lossy(&cmd).replace('\0', " ");
        if text.contains("daemon")
            && (text.contains("cardinal-sync") || text.contains("vps-sync.sh"))
        {
            return true;
        }
    }
    false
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
        "naive" => {
            std::env::var("CARDINAL_NAIVE_SOCKS").unwrap_or_else(|_| "127.0.0.1:10828".into())
        }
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
    let (host, port) = split_host_port(dest, cfg_tunnel_port());
    let mut req = vec![0x05, 0x01, 0x00];
    if is_ipv4(&host) {
        req.push(0x01);
        for part in host.split('.') {
            req.push(part.parse::<u8>().unwrap_or(0));
        }
    } else if let Ok(v6) = host.parse::<std::net::Ipv6Addr>() {
        req.push(0x04);
        req.extend_from_slice(&v6.octets());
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
            let cert =
                cert.map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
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
    let current = fs::read_to_string(&path).unwrap_or_default();
    let want = format!("{proto} {addr}");
    if current.lines().any(|l| l == want) {
        return;
    }
    let mut lines: Vec<String> = current
        .lines()
        .filter(|l| !l.starts_with(&format!("{proto} ")))
        .map(|l| l.to_string())
        .collect();
    lines.push(want);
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

fn cfg_tunnel_port() -> u16 {
    std::env::var("CARDINAL_TUNNEL_PORT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(17892)
}

fn tunnel_dest(cfg: &Config, local: &str, advertised: &str) -> String {
    if !advertised.is_empty() {
        return advertised.to_string();
    }
    let saved = remembered_addr(cfg, local);
    if !saved.is_empty() {
        return saved;
    }
    // Binding 127.0.0.1 on wg-aurora or oc-aurora never reaches the server.
    if local == "wg" || local == "oc" {
        return String::new();
    }
    format!("127.0.0.1:{}", cfg.tunnel_port)
}

fn released_now(cfg: &Config) -> bool {
    cfg.panel_dir.join("cardinal.released").exists()
        || std::path::Path::new("/tmp/cardinal-released").exists()
}

fn ensure_xray_route(cfg: &Config, local: &str) {
    if matches!(local, "vless" | "socks" | "http") {
        let _ = Command::new(&cfg.vpn_sh).arg("cardinal-route").status();
    }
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

fn connect_bound(
    dev: &str,
    addr: &std::net::SocketAddr,
    timeout: Duration,
) -> io::Result<TcpStream> {
    use std::os::unix::io::FromRawFd;
    let domain = if addr.is_ipv4() {
        libc::AF_INET
    } else {
        libc::AF_INET6
    };
    let fd = unsafe { libc::socket(domain, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let dev_c = std::ffi::CString::new(dev)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e.to_string()))?;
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
            let mut pfd = libc::pollfd {
                fd: std::os::unix::io::AsRawFd::as_raw_fd(&stream),
                events: libc::POLLOUT,
                revents: 0,
            };
            let ms = timeout.as_millis().min(i32::MAX as u128) as i32;
            let rc = unsafe { libc::poll(&mut pfd, 1, ms) };
            if rc == 0 {
                return Err(io::Error::new(io::ErrorKind::TimedOut, "connect"));
            }
            if rc < 0 {
                return Err(io::Error::last_os_error());
            }
            if let Some(err) = stream.take_error()? {
                return Err(err);
            }
            if stream.peer_addr().is_err() {
                return Err(io::Error::new(io::ErrorKind::Other, "connect"));
            }
        }
        _ => return Err(io::Error::last_os_error()),
    }
    stream.set_nonblocking(false)?;
    let _ = stream.set_nodelay(true);
    Ok(stream)
}

fn open_tunnel(
    cfg: &Config,
    local: &str,
    advertised: &str,
    timeout: Duration,
) -> io::Result<TcpStream> {
    let dest = tunnel_dest(cfg, local, advertised);
    if dest.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            "no in-tunnel address",
        ));
    }
    ensure_xray_route(cfg, local);
    match local {
        "wg" => device_connect("wg-aurora", &dest, timeout),
        "oc" => device_connect("oc-aurora", &dest, timeout),
        "hy2" | "naive" | "vless" | "socks" | "http" => {
            socks_connect(&socks_addr_for(local), &dest, timeout)
        }
        _ => socks_connect(&socks_addr_for("vless"), &dest, timeout),
    }
}

fn open_tunnel_session(
    cfg: &Config,
    local: &str,
    advertised: &str,
    timeout: Duration,
) -> io::Result<Session> {
    let psk = derive_psk(&cfg.token);
    let tcp = open_tunnel(cfg, local, advertised, timeout)?;
    let mut stream = Stream::Plain(tcp);
    stream.set_timeouts(timeout);
    let (keys, frames) = client_handshake(&mut stream, &psk)?;
    Ok(Session {
        stream,
        keys,
        frames,
        via: "tunnel",
        rx: Vec::new(),
        url: cfg.base_url.clone(),
        token: cfg.token.clone(),
    })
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
        rx: Vec::new(),
        url: cfg.base_url.clone(),
        token: cfg.token.clone(),
    })
}

fn maybe_learn_tunnel_addr(cfg: &Config, local: &str) {
    if (local == "wg" || local == "oc") && tunnel_dest(cfg, local, "").is_empty() {
        learn_addr_from_fallback(cfg);
    }
}

fn open_session(cfg: &Config, timeout: Duration) -> io::Result<Session> {
    let local = st_get(&vpn_status(cfg), "proto").to_string();
    if vpn_on(cfg) && !local.is_empty() && !released_now(cfg) {
        maybe_learn_tunnel_addr(cfg, &local);
        match open_tunnel_session(cfg, &local, "", timeout) {
            Ok(sess) => return Ok(sess),
            Err(e) if health_ok_fresh(cfg) => return Err(e),
            Err(_) => {}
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

fn protocol_running(cfg: &Config, local: &str) -> bool {
    if user_vpn_off(cfg) {
        return false;
    }
    let st = vpn_status(cfg);
    st_get(&st, "proto") == local && st_get(&st, "active_up") == "1"
}

fn confirm_once(
    cfg: &Config,
    sess: &mut Session,
    local: &str,
    advertised: &str,
    idle: Duration,
) -> Option<StateMsg> {
    let (next, state) = try_tunnel_confirm(cfg, local, advertised)?;
    next.stream.set_timeouts(idle);
    *sess = next;
    apply_state(cfg, &state, sess.via, "");
    let _ = write_frame(
        &mut sess.stream,
        &sess.keys.c2s,
        &mut sess.frames,
        &Message::GetState {
            client: cfg.client_name.clone(),
        },
    );
    Some(state)
}

fn flush_ack(cfg: &Config, sess: &mut Session, idle: Duration) -> io::Result<()> {
    sess.stream.set_read_timeout(idle);
    if write_frame(
        &mut sess.stream,
        &sess.keys.c2s,
        &mut sess.frames,
        &Message::GetState {
            client: cfg.client_name.clone(),
        },
    )
    .is_err()
    {
        // The old tunnel may already be gone. The ack was written, so release.
        return Ok(());
    }
    loop {
        match read_frame_buf(
            &mut sess.stream,
            &sess.keys.s2c,
            &mut sess.frames,
            &mut sess.rx,
        ) {
            Ok(Message::State(_)) => return Ok(()),
            Ok(_) => {}
            Err(e)
                if e.kind() == io::ErrorKind::WouldBlock || e.kind() == io::ErrorKind::TimedOut =>
            {
                return Ok(());
            }
            Err(_) => return Ok(()),
        }
    }
}

fn reconnect_proposed(
    cfg: &Config,
    sess: &mut Session,
    local: &str,
    advertised: &str,
    idle: Duration,
) -> bool {
    for _ in 0..3 {
        if !(switch_proto(cfg, local) && health_ok_fresh(cfg)) {
            continue;
        }
        maybe_learn_tunnel_addr(cfg, local);
        match open_tunnel_session(cfg, local, advertised, Duration::from_secs(3)) {
            Ok(mut next) => {
                next.stream.set_timeouts(idle);
                if write_frame(
                    &mut next.stream,
                    &next.keys.c2s,
                    &mut next.frames,
                    &Message::GetState {
                        client: cfg.client_name.clone(),
                    },
                )
                .is_ok()
                {
                    *sess = next;
                    set_blocked(cfg, false);
                    return true;
                }
            }
            Err(_) => {}
        }
    }
    false
}

fn follow_fallback_state(
    cfg: &Config,
    sess: &mut Session,
    next_protocol: &str,
    attempted: &mut Option<Attempt>,
    idle: Duration,
) -> io::Result<bool> {
    let mut next = open_fallback(cfg, Duration::from_secs(8))?;
    next.stream.set_timeouts(idle);
    write_frame(
        &mut next.stream,
        &next.keys.c2s,
        &mut next.frames,
        &Message::GetState {
            client: cfg.client_name.clone(),
        },
    )?;
    let state = loop {
        match read_frame_buf(
            &mut next.stream,
            &next.keys.s2c,
            &mut next.frames,
            &mut next.rx,
        ) {
            Ok(Message::State(s)) => break s,
            Ok(_) => {}
            Err(e) => return Err(e),
        }
    };
    *sess = next;
    apply_state(cfg, &state, sess.via, "");
    if switch_pending(&state.phase) {
        return Ok(true);
    }
    if state.active_protocol == next_protocol {
        return Ok(false);
    }
    let _ = reconcile_committed(cfg, sess, &state, attempted, idle);
    Ok(true)
}

fn handle_propose(
    cfg: &Config,
    sess: &mut Session,
    p: &ProposeMsg,
    released_epoch: &mut Option<u64>,
    acked: &mut Option<(u64, String)>,
    attempted: &mut Option<Attempt>,
    idle: Duration,
    start_now: bool,
) -> io::Result<bool> {
    remember_addr(
        cfg,
        local_proto(&p.next_protocol).unwrap_or(""),
        &p.in_tunnel_address,
    );
    if user_vpn_off(cfg) {
        return Ok(true);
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
        return Ok(false);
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
        return Ok(false);
    }
    if released_epoch.map(|e| p.epoch < e).unwrap_or(false) {
        *released_epoch = None;
    }
    if acked.as_ref().map(|(e, _)| p.epoch < *e).unwrap_or(false) {
        *acked = None;
    }
    let already_acked = acked
        .as_ref()
        .map(|(e, next)| *e == p.epoch && next == &p.next_protocol)
        .unwrap_or(false);
    send_ack(cfg, sess, p.epoch)?;
    *acked = Some((p.epoch, p.next_protocol.clone()));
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
    if already_acked || !start_now {
        return Ok(true);
    }
    flush_ack(cfg, sess, idle)?;
    let released = release_vpn(cfg);
    mark_released(cfg);
    if !released {
        return Err(io::Error::new(io::ErrorKind::Other, "release failed"));
    }
    *released_epoch = Some(p.epoch);
    if reconnect_proposed(cfg, sess, local, &p.in_tunnel_address, idle) {
        return Ok(true);
    }
    let _ = release_vpn(cfg);
    mark_released(cfg);
    follow_fallback_state(cfg, sess, &p.next_protocol, attempted, idle)
}

fn learn_addr_from_fallback(cfg: &Config) {
    if let Ok(mut sess) = open_fallback(cfg, Duration::from_secs(3)) {
        sess.stream.set_timeouts(Duration::from_secs(3));
        if write_frame(
            &mut sess.stream,
            &sess.keys.c2s,
            &mut sess.frames,
            &Message::GetState {
                client: cfg.client_name.clone(),
            },
        )
        .is_ok()
        {
            if let Ok(Message::State(s)) =
                read_frame(&mut sess.stream, &sess.keys.s2c, &mut sess.frames)
            {
                remember_addr(
                    cfg,
                    local_proto(&s.active_protocol).unwrap_or(""),
                    &s.in_tunnel_address,
                );
            }
        }
        drop(sess);
    }
}

fn try_tunnel_confirm(cfg: &Config, local: &str, advertised: &str) -> Option<(Session, StateMsg)> {
    if tunnel_dest(cfg, local, advertised).is_empty() && (local == "wg" || local == "oc") {
        learn_addr_from_fallback(cfg);
    }
    let mut sess = open_tunnel_session(cfg, local, advertised, Duration::from_secs(3)).ok()?;
    sess.stream.set_timeouts(Duration::from_secs(5));
    write_frame(
        &mut sess.stream,
        &sess.keys.c2s,
        &mut sess.frames,
        &Message::GetState {
            client: cfg.client_name.clone(),
        },
    )
    .ok()?;
    let Message::State(state) = read_frame_buf(
        &mut sess.stream,
        &sess.keys.s2c,
        &mut sess.frames,
        &mut sess.rx,
    )
    .ok()?
    else {
        return None;
    };
    remember_addr(
        cfg,
        local_proto(&state.active_protocol).unwrap_or(""),
        &state.in_tunnel_address,
    );
    Some((sess, state))
}

fn handle_commit(
    cfg: &Config,
    sess: &mut Session,
    c: &CommitMsg,
    idle: Duration,
) -> io::Result<(bool, bool, bool)> {
    remember_addr(
        cfg,
        local_proto(&c.next_protocol).unwrap_or(""),
        &c.in_tunnel_address,
    );
    if let Some(local) = local_proto(&c.next_protocol) {
        if protocol_running(cfg, local) {
            let Some(state) = confirm_once(cfg, sess, local, &c.in_tunnel_address, idle) else {
                return Ok((false, true, false));
            };
            let rolled_back =
                !state.active_protocol.is_empty() && state.active_protocol != c.next_protocol;
            return Ok((false, true, !rolled_back));
        }
    }
    let (tried, started, confirmed) = activate_committed(cfg, sess, c, c.wait_seconds);
    Ok((tried, started, confirmed))
}

// Switch to the protocol Cardinal committed. Used by CommitSwitch and by
// recovery from State. Returns whether activation was tried, and the live
// in-tunnel session when confirmation succeeded.
// A dead local service is not the user turning the VPN off.
fn activate_committed(
    cfg: &Config,
    sess: &mut Session,
    c: &CommitMsg,
    wait: u16,
) -> (bool, bool, bool) {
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
        return (false, false, false);
    }
    let Some(local) = local_proto(&c.next_protocol) else {
        return (false, false, false);
    };
    let mut ok = false;
    let mut switched = false;
    if switch_proto(cfg, local) {
        switched = true;
        if health_ok_fresh(cfg) {
            ok = true;
        }
    }
    if !ok && switched {
        // The target came up, but health never passed. Leave it stopped and
        // keep the released marker so the daemon can follow the server later.
        let _ = release_vpn(cfg);
        mark_released(cfg);
    }
    if ok {
        set_blocked(cfg, false);
        let confirmed = confirm_once(
            cfg,
            sess,
            local,
            &c.in_tunnel_address,
            Duration::from_secs(1),
        );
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
        let rolled_back = confirmed.as_ref().is_some_and(|state| {
            !state.active_protocol.is_empty() && state.active_protocol != c.next_protocol
        });
        (true, true, confirmed.is_some() && !rolled_back)
    } else {
        write_status(
            cfg,
            false,
            "protocol activation failed",
            &remote_proto(st_get(&vpn_status(cfg), "proto")),
            &c.next_protocol,
            Some(c.epoch),
            "switched",
            &c.next_protocol,
            wait,
            sess.via,
        );
        (true, false, false)
    }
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
    sess: &mut Session,
    state: &StateMsg,
    attempted: &mut Option<Attempt>,
    idle: Duration,
) -> bool {
    if switch_pending(&state.phase) {
        return false;
    }
    if state.phase != "idle" && state.phase != "switched" && state.phase != "confirming" {
        return false;
    }
    remember_addr(
        cfg,
        local_proto(&state.active_protocol).unwrap_or(""),
        &state.in_tunnel_address,
    );
    let proto = st_get(&vpn_status(cfg), "proto").to_string();
    if proto.is_empty() || local_proto(&state.active_protocol).is_none() {
        return false;
    }
    let local = remote_proto(&proto);
    let released = released_now(cfg);
    if state.active_protocol.is_empty() || (state.active_protocol == local && !released) {
        *attempted = None;
        return false;
    }
    let key = attempt_of(state);
    if attempted.as_ref() == Some(&key) {
        return false;
    }
    // Recovery after a dead service still follows the server. Only the user
    // switching the VPN off leaves the router where it is.
    if user_vpn_off(cfg) {
        return false;
    }
    let commit = CommitMsg {
        epoch: state.epoch,
        current_protocol: local,
        next_protocol: state.active_protocol.clone(),
        wait_seconds: state.wait_seconds,
        activate_at_ms: state.activate_at_ms,
        in_tunnel_address: state.in_tunnel_address.clone(),
        protocol_port: state.protocol_port,
        client_profile: state.client_profile.clone(),
    };
    let wait = commit.wait_seconds;
    // Record the attempt only after activation was actually tried. A user-off
    // VPN or an unsupported protocol must not suppress a later recovery.
    let (tried, started, confirmed) = activate_committed(cfg, sess, &commit, wait);
    if tried {
        *attempted = Some(key);
    }
    if confirmed {
        sess.stream.set_timeouts(idle);
        return false;
    }
    // A start that succeeded but did not confirm is not an activation failure.
    if started {
        return false;
    }
    tried
}

fn handle_poll(
    cfg: &Config,
    sess: &mut Session,
    poll: &PollClientMsg,
    cycle: &mut FailureCycle,
) -> io::Result<()> {
    let local = st_get(&vpn_status(cfg), "proto").to_string();
    let protocol = if local.is_empty() {
        poll.protocol.clone()
    } else {
        remote_proto(&local)
    };
    let (running, connected) = if cycle.waiting {
        (0, 0)
    } else {
        let up = !local.is_empty() && service_up(cfg, &local);
        let running = if up { 1 } else { 0 };
        let connected = if up && protocol == poll.protocol && health_ok(cfg) {
            1
        } else {
            0
        };
        (running, connected)
    };
    write_frame(
        &mut sess.stream,
        &sess.keys.c2s,
        &mut sess.frames,
        &Message::ClientStatus(ClientStatusMsg {
            epoch: poll.epoch,
            client: cfg.client_name.clone(),
            protocol,
            running,
            connected,
        }),
    )?;
    Ok(())
}

fn retry_confirming(cfg: &Config, sess: &mut Session, state: &StateMsg) {
    if state.phase != "confirming" || sess.via != "fallback" || released_now(cfg) || !vpn_on(cfg) {
        return;
    }
    let local = st_get(&vpn_status(cfg), "proto").to_string();
    if local.is_empty() || remote_proto(&local) != state.active_protocol {
        return;
    }
    let _ = confirm_once(
        cfg,
        sess,
        &local,
        &state.in_tunnel_address,
        Duration::from_secs(1),
    );
}

fn maybe_upgrade_tunnel(
    cfg: &Config,
    sess: &mut Session,
    state: &StateMsg,
    next_try: &mut Instant,
    backoff: &mut u64,
    idle: Duration,
) {
    if sess.via != "fallback" {
        return;
    }
    if switch_pending(&state.phase) || released_now(cfg) {
        return;
    }
    if !vpn_on(cfg) {
        return;
    }
    if Instant::now() < *next_try {
        return;
    }
    let local = st_get(&vpn_status(cfg), "proto").to_string();
    if local.is_empty() {
        return;
    }
    if remote_proto(&local) != state.active_protocol {
        return;
    }
    let advertised = remembered_addr(cfg, &local);
    let advertised = if advertised.is_empty() {
        state.in_tunnel_address.clone()
    } else {
        advertised
    };
    match open_tunnel_session(cfg, &local, &advertised, Duration::from_secs(3)) {
        Ok(next) => {
            next.stream.set_timeouts(idle);
            *sess = next;
            *backoff = 2;
            *next_try = Instant::now();
            let _ = write_frame(
                &mut sess.stream,
                &sess.keys.c2s,
                &mut sess.frames,
                &Message::GetState {
                    client: cfg.client_name.clone(),
                },
            );
        }
        Err(_) => {
            *next_try = Instant::now() + Duration::from_secs(*backoff);
            *backoff = (*backoff * 2).min(30);
        }
    }
}

fn session_loop(
    cfg: &Config,
    mut sess: Session,
    once: bool,
    stay_for_switch: bool,
    attempted: &mut Option<Attempt>,
    released_epoch: &mut Option<u64>,
    acked: &mut Option<(u64, String)>,
    cycle: &mut FailureCycle,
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
        protocol_port: 0,
        client_profile: String::new(),
    };
    let idle = if once {
        Duration::from_secs(3)
    } else {
        idle_timeout()
    };
    let poll = if once { idle } else { Duration::from_secs(1) };
    sess.stream.set_timeouts(poll);
    let mut probe_outstanding = false;
    let mut got_state = false;
    let mut failed_profiles = Vec::new();
    let mut tunnel_backoff = 2u64;
    let mut tunnel_next = Instant::now();
    let mut last_probe = Instant::now();
    loop {
        sess.stream.set_read_timeout(poll);
        sess.stream.set_write_timeout(idle);
        if !once && cycle.waiting {
            if sess.via != "fallback" {
                let _ = ensure_fallback(cfg, &mut sess, idle);
            }
            if cycle.pending_report && sess.via == "fallback" {
                let _ = send_report_failure(cfg, &mut sess, cycle, idle);
            }
        }
        if !once && !sync_still_current(cfg, &sess) {
            return Ok(last);
        }
        if !once && user_vpn_off(cfg) {
            cycle.clear();
            return Ok(last);
        }
        if !once && cfg.panel_dir.join("cardinal-retry").exists() {
            *attempted = None;
            cycle.clear();
            let _ = fs::remove_file(cfg.panel_dir.join("cardinal-retry"));
            write_frame(
                &mut sess.stream,
                &sess.keys.c2s,
                &mut sess.frames,
                &Message::GetState {
                    client: cfg.client_name.clone(),
                },
            )?;
            probe_outstanding = true;
            last_probe = Instant::now();
        }
        match read_frame_buf(
            &mut sess.stream,
            &sess.keys.s2c,
            &mut sess.frames,
            &mut sess.rx,
        ) {
            Ok(Message::State(s)) => {
                probe_outstanding = false;
                got_state = true;
                last_probe = Instant::now();
                note_report_reply(cycle);
                if cycle.waiting {
                    remember_addr(
                        cfg,
                        local_proto(&s.active_protocol).unwrap_or(""),
                        &s.in_tunnel_address,
                    );
                } else {
                    apply_state(cfg, &s, sess.via, "");
                }
                if !once {
                    if released_epoch.map(|e| s.epoch < e).unwrap_or(false) {
                        *released_epoch = None;
                    }
                    if acked.as_ref().map(|(e, _)| s.epoch < *e).unwrap_or(false) {
                        *acked = None;
                    }
                    let settled = matches!(s.phase.as_str(), "confirming" | "switched" | "idle");
                    let accepted_prev = cycle.waiting
                        && !cycle.started.is_empty()
                        && s.active_protocol == cycle.started
                        && cycle.epoch > 0
                        && s.epoch == cycle.epoch - 1
                        && settled;
                    if !accepted_prev
                        && leave_waiting_for(cycle, s.epoch, &s.active_protocol)
                        && settled
                    {
                        cycle.clear_keep_working();
                    }
                    if cycle.exhausted && s.epoch != cycle.epoch {
                        cycle.clear_keep_working();
                    }
                    let changed = if once {
                        false
                    } else {
                        apply_message_settings(
                            cfg,
                            &sess,
                            &s.active_protocol,
                            s.protocol_port,
                            &s.client_profile,
                            &mut failed_profiles,
                        )?
                    };
                    let switching = matches!(s.phase.as_str(), "proposing" | "committing");
                    if !switching {
                        restart_if_settings_changed(cfg, &s.active_protocol, changed, cycle);
                    }
                    if !cycle.waiting && health_ok(cfg) {
                        let proto = st_get(&vpn_status(cfg), "proto").to_string();
                        if !proto.is_empty() {
                            cycle.last_working = remote_proto(&proto);
                        }
                    }
                    if cycle.waiting {
                        if !cycle.started.is_empty()
                            && s.active_protocol == cycle.started
                            && settled
                            && (s.epoch >= cycle.epoch || accepted_prev)
                        {
                            if connect_started(cfg, &mut sess, cycle, &s.in_tunnel_address, idle) {
                                sess.stream.set_timeouts(poll);
                            } else {
                                fail_started_connect(cfg, &mut sess, cycle, s.epoch, idle)?;
                            }
                        }
                    } else {
                        let failed = reconcile_committed(cfg, &mut sess, &s, attempted, idle);
                        if failed {
                            begin_failure_cycle(
                                cfg,
                                &mut sess,
                                cycle,
                                s.epoch,
                                &s.active_protocol,
                                idle,
                            )?;
                        } else {
                            if health_ok(cfg) {
                                let proto = st_get(&vpn_status(cfg), "proto").to_string();
                                if !proto.is_empty() {
                                    cycle.last_working = remote_proto(&proto);
                                }
                            }
                            retry_confirming(cfg, &mut sess, &s);
                            maybe_upgrade_tunnel(
                                cfg,
                                &mut sess,
                                &s,
                                &mut tunnel_next,
                                &mut tunnel_backoff,
                                idle,
                            );
                        }
                    }
                    let proto = st_get(&vpn_status(cfg), "proto").to_string();
                    if !released_now(cfg)
                        && !s.active_protocol.is_empty()
                        && remote_proto(&proto) == s.active_protocol
                        && (s.phase == "idle" || s.phase == "switched")
                    {
                        *released_epoch = None;
                        *acked = None;
                    }
                    let local = remote_proto(&proto);
                    if cycle.exhausted
                        && attempted.as_ref() == Some(&attempt_of(&s))
                        && !proto.is_empty()
                        && local_proto(&s.active_protocol).is_some()
                        && !s.active_protocol.is_empty()
                        && s.active_protocol != local
                        && !user_vpn_off(cfg)
                    {
                        write_status(
                            cfg,
                            false,
                            "no remaining protocol could be started",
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
                note_report_reply(cycle);
                // One-shot peek/poll only reads state. The daemon carries a switch through.
                if !once {
                    if cycle.exhausted && p.epoch != cycle.epoch {
                        cycle.clear_keep_working();
                    }
                    if cycle.exhausted && p.epoch == cycle.epoch {
                        if once && !stay_for_switch {
                            return Ok(last);
                        }
                        continue;
                    }
                    if leave_waiting_for(cycle, p.epoch, &p.next_protocol) {
                        cycle.clear_keep_working();
                    }
                    if !once {
                        apply_message_settings(
                            cfg,
                            &sess,
                            &p.next_protocol,
                            p.protocol_port,
                            &p.client_profile,
                            &mut failed_profiles,
                        )?;
                    }
                    if cycle.waiting && p.next_protocol == cycle.started {
                        // Acknowledge on this session and keep waiting for
                        // CommitSwitch or a settled State.
                        handle_propose(
                            cfg,
                            &mut sess,
                            &p,
                            released_epoch,
                            acked,
                            attempted,
                            idle,
                            false,
                        )?;
                    } else if !cycle.waiting {
                        let switched = handle_propose(
                            cfg,
                            &mut sess,
                            &p,
                            released_epoch,
                            acked,
                            attempted,
                            idle,
                            true,
                        )?;
                        if !switched && !user_vpn_off(cfg) {
                            begin_failure_cycle(
                                cfg,
                                &mut sess,
                                cycle,
                                p.epoch,
                                &p.next_protocol,
                                idle,
                            )?;
                        }
                    }
                }
                if once && !stay_for_switch {
                    return Ok(last);
                }
            }
            Ok(Message::Commit(c)) => {
                note_report_reply(cycle);
                if !once {
                    if cycle.exhausted && c.epoch != cycle.epoch {
                        cycle.clear_keep_working();
                    }
                    if cycle.exhausted && c.epoch == cycle.epoch {
                        continue;
                    }
                    if cycle.waiting && c.epoch == cycle.epoch && c.next_protocol != cycle.started {
                        continue;
                    }
                    if leave_waiting_for(cycle, c.epoch, &c.next_protocol) {
                        cycle.clear_keep_working();
                    }
                    let changed = if once {
                        false
                    } else {
                        apply_message_settings(
                            cfg,
                            &sess,
                            &c.next_protocol,
                            c.protocol_port,
                            &c.client_profile,
                            &mut failed_profiles,
                        )?
                    };
                    if changed && !(cycle.waiting && c.next_protocol == cycle.started) {
                        if let Some(local) = local_proto(&c.next_protocol) {
                            if protocol_running(cfg, local) {
                                let _ = switch_proto(cfg, local);
                            }
                        }
                    }
                    if cycle.waiting && c.next_protocol == cycle.started {
                        if connect_started(cfg, &mut sess, cycle, &c.in_tunnel_address, idle) {
                            sess.stream.set_timeouts(poll);
                            continue;
                        }
                        fail_started_connect(cfg, &mut sess, cycle, c.epoch, idle)?;
                        continue;
                    }
                    let (tried, started, live) = handle_commit(cfg, &mut sess, &c, idle)?;
                    if tried {
                        *attempted = Some(Attempt {
                            epoch: c.epoch,
                            active_protocol: c.next_protocol.clone(),
                            activate_at_ms: c.activate_at_ms,
                        });
                    }
                    if !live {
                        if tried && !started {
                            begin_failure_cycle(
                                cfg,
                                &mut sess,
                                cycle,
                                c.epoch,
                                &c.next_protocol,
                                idle,
                            )?;
                            continue;
                        }
                        // Confirmation did not land. Follow State on fallback.
                        return Ok(last);
                    }
                    if health_ok(cfg) {
                        cycle.last_working = c.next_protocol.clone();
                    }
                    cycle.clear_keep_working();
                    sess.stream.set_timeouts(poll);
                    continue;
                }
                return Ok(last);
            }
            Ok(Message::PollClient(p)) => {
                probe_outstanding = false;
                note_report_reply(cycle);
                if !once {
                    handle_poll(cfg, &mut sess, &p, cycle)?;
                }
            }
            Ok(_) => {
                probe_outstanding = false;
                note_report_reply(cycle);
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
                if once
                    && stay_for_switch
                    && (e.kind() == io::ErrorKind::TimedOut
                        || e.kind() == io::ErrorKind::WouldBlock)
                {
                    return Ok(last);
                }
                if e.kind() == io::ErrorKind::UnexpectedEof {
                    if got_state && !once {
                        return Ok(last);
                    }
                    return Err(e);
                }
                if !once {
                    if user_vpn_off(cfg) {
                        cycle.clear();
                        return Ok(last);
                    }
                    if !cycle.waiting {
                        retry_confirming(cfg, &mut sess, &last);
                    }
                    if sess.via != "fallback" {
                        sess.stream.set_timeouts(poll);
                    }
                    if last_probe.elapsed() < idle {
                        continue;
                    }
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
                last_probe = Instant::now();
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
    if !cfg.enabled || user_vpn_off(&cfg) || !daemon_running() {
        return 0;
    }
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
    let mut released_epoch = None;
    let mut acked = None;
    let mut cycle = FailureCycle::default();
    match open_session(&cfg, once_timeout).and_then(|s| {
        session_loop(
            &cfg,
            s,
            true,
            stay_for_switch,
            &mut attempted,
            &mut released_epoch,
            &mut acked,
            &mut cycle,
        )
    }) {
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
    let _ = fs::write(cfg.panel_dir.join("cardinal-retry"), b"1\n");
    peek_or_poll(Duration::from_secs(8), true)
}

pub fn daemon() -> i32 {
    let mut backoff = 1u64;
    let mut attempted = None;
    let mut released_epoch = None;
    let mut acked = None;
    let mut cycle = FailureCycle::default();
    loop {
        let cfg = Config::load();
        if cfg.panel_dir.join("cardinal-retry").exists() {
            attempted = None;
            cycle.clear();
            let _ = fs::remove_file(cfg.panel_dir.join("cardinal-retry"));
        }
        if user_vpn_off(&cfg) {
            cycle.clear();
        }
        if !cfg.enabled || !cfg.have_creds() || user_vpn_off(&cfg) {
            thread::sleep(Duration::from_secs(1));
            continue;
        }
        match open_session(&cfg, Duration::from_secs(8)).and_then(|s| {
            session_loop(
                &cfg,
                s,
                false,
                true,
                &mut attempted,
                &mut released_epoch,
                &mut acked,
                &mut cycle,
            )
        }) {
            Ok(_) => {
                keep_report_if_unanswered(&mut cycle);
                backoff = 1;
            }
            Err(_) => {
                keep_report_if_unanswered(&mut cycle);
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

    #[test]
    fn remember_addr_writes_only_when_the_value_changes() {
        let _guard = ENV_LOCK.lock().unwrap();
        let dir = std::env::temp_dir().join(format!("cardinal-addr-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        std::env::set_var("VLESS_PANEL_DIR", &dir);
        std::env::set_var("VPS_SYNC_CONF", dir.join("missing.conf"));
        let cfg = Config::load();
        remember_addr(&cfg, "vless", "10.8.0.1:17892");
        let first = fs::metadata(addr_path(&cfg)).unwrap().modified().unwrap();
        std::thread::sleep(Duration::from_millis(20));
        remember_addr(&cfg, "vless", "10.8.0.1:17892");
        let second = fs::metadata(addr_path(&cfg)).unwrap().modified().unwrap();
        assert_eq!(first, second);
        remember_addr(&cfg, "vless", "10.8.0.1:17900");
        let text = fs::read_to_string(addr_path(&cfg)).unwrap();
        assert!(text.contains("vless 10.8.0.1:17900"), "{text}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn wireguard_without_an_address_does_not_dial_loopback() {
        let _guard = ENV_LOCK.lock().unwrap();
        let dir = std::env::temp_dir().join(format!("cardinal-wgdest-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        std::env::set_var("VLESS_PANEL_DIR", &dir);
        std::env::set_var("VPS_SYNC_CONF", dir.join("missing.conf"));
        let cfg = Config::load();
        assert_eq!(tunnel_dest(&cfg, "wg", ""), "");
        assert_eq!(tunnel_dest(&cfg, "oc", ""), "");
        assert!(tunnel_dest(&cfg, "vless", "").starts_with("127.0.0.1:"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn socks_encodes_ipv6_destinations_with_atyp_4() {
        use std::net::TcpListener;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let handle = std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let mut greet = [0u8; 3];
            s.read_exact(&mut greet).unwrap();
            s.write_all(&[0x05, 0x00]).unwrap();
            let mut req = [0u8; 22];
            s.read_exact(&mut req).unwrap();
            assert_eq!(req[3], 0x04, "ATYP");
            s.write_all(&[0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                .unwrap();
        });
        let _ = socks_connect(
            &addr.to_string(),
            "[2001:db8::1]:17892",
            Duration::from_secs(2),
        )
        .unwrap();
        handle.join().unwrap();
    }

    #[test]
    fn target_ready_matches_saved_proto_switch_config() {
        let _guard = ENV_LOCK.lock().unwrap();
        let dir = std::env::temp_dir().join(format!("cardinal-ready-{}", std::process::id()));
        let hyd = dir.join("hy");
        let nad = dir.join("nv");
        let ocd = dir.join("oc");
        let _ = fs::create_dir_all(&dir);
        let _ = fs::create_dir_all(&hyd);
        let _ = fs::create_dir_all(&nad);
        let _ = fs::create_dir_all(&ocd);
        std::env::set_var("VLESS_PANEL_DIR", &dir);
        std::env::set_var("VLESS_HYSTERIA_DIR", &hyd);
        std::env::set_var("VLESS_NAIVE_DIR", &nad);
        std::env::set_var("VLESS_OC_DIR", &ocd);
        std::env::set_var("VPS_SYNC_CONF", dir.join("missing.conf"));
        let vpn = dir.join("vpn.sh");
        fs::write(
            &vpn,
            "#!/bin/sh\necho inst_hysteria=1\necho inst_naive=1\necho inst_wireguard=1\necho inst_openconnect=1\n",
        )
        .unwrap();
        let mut perms = fs::metadata(&vpn).unwrap().permissions();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            perms.set_mode(0o755);
        }
        fs::set_permissions(&vpn, perms).unwrap();
        std::env::set_var("VPS_SYNC_VPN_SH", &vpn);
        let cfg = Config::load();
        assert!(!target_ready(&cfg, "vless"));
        fs::write(dir.join("link.txt"), "vless://x\n").unwrap();
        assert!(target_ready(&cfg, "vless"));
        fs::write(dir.join("wg.json"), "{}\n").unwrap();
        assert!(target_ready(&cfg, "wg"));
        fs::write(
            &vpn,
            "#!/bin/sh\necho inst_hysteria=1\necho inst_wireguard=0\n",
        )
        .unwrap();
        assert!(!target_ready(&cfg, "wg"));
        assert!(!target_ready(&cfg, "hy2"));
        fs::write(hyd.join("client.yaml"), "server: hy\n").unwrap();
        assert!(target_ready(&cfg, "hy2"));
        fs::write(dir.join("hy2.txt"), "hy2://x\n").unwrap();
        fs::remove_file(hyd.join("client.yaml")).unwrap();
        assert!(!target_ready(&cfg, "hy2"));
        let _ = fs::remove_dir_all(&dir);
    }
}
