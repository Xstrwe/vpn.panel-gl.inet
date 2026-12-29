use std::env;
use std::fs;
use std::path::PathBuf;

#[derive(Clone, Debug)]
pub struct Config {
    pub enabled: bool,
    pub base_url: String,
    pub token: String,
    pub interval_sec: u64,
    pub resolve_ip: String,
    pub fallback_port: u16,
    pub tunnel_port: u16,
    pub socks: String,
    pub conf_path: PathBuf,
    pub status_path: PathBuf,
    pub vpn_sh: String,
    pub panel_dir: PathBuf,
    pub server_ip_path: PathBuf,
    pub host_ip_path: PathBuf,
    pub tls_ca: Option<PathBuf>,
    pub tls_insecure: bool,
    pub client_name: String,
}

fn load_or_create_client_id(panel_dir: &std::path::Path) -> String {
    let path = panel_dir.join("cardinal-client");
    if let Ok(text) = fs::read_to_string(&path) {
        let id = text.trim();
        if !id.is_empty() && id != "router-0000000000000000" {
            return id.to_string();
        }
    }
    let mut raw = [0u8; 8];
    let mut filled = false;
    for _ in 0..8 {
        if getrandom_bytes(&mut raw).is_ok() && raw.iter().any(|b| *b != 0) {
            filled = true;
            break;
        }
    }
    if !filled {
        // Last resort that is still unique enough to persist, never the all-zero id.
        let mix = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(1)
            ^ ((std::process::id() as u128) << 32)
            ^ 0x9e37_79b9_7f4a_7c15;
        raw.copy_from_slice(&mix.to_le_bytes()[..8]);
        if raw.iter().all(|b| *b == 0) {
            raw[0] = 1;
        }
    }
    let id = format!(
        "router-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7]
    );
    let _ = fs::create_dir_all(panel_dir);
    let tmp = panel_dir.join("cardinal-client.tmp");
    if fs::write(&tmp, format!("{id}\n")).is_ok() {
        if let Ok(f) = fs::File::open(&tmp) {
            let _ = f.sync_all();
        }
        let _ = fs::rename(&tmp, &path);
        if let Ok(dir) = fs::File::open(panel_dir) {
            let _ = dir.sync_all();
        }
    }
    if let Ok(text) = fs::read_to_string(&path) {
        let saved = text.trim();
        if !saved.is_empty() {
            return saved.to_string();
        }
    }
    id
}

fn getrandom_bytes(buf: &mut [u8]) -> Result<(), ()> {
    if getrandom::getrandom(buf).is_ok() {
        return Ok(());
    }
    std::fs::File::open("/dev/urandom")
        .and_then(|mut f| {
            use std::io::Read;
            f.read_exact(buf)
        })
        .map_err(|_| ())
}

fn unquote(v: &str) -> String {
    let v = v.trim();
    if (v.starts_with('"') && v.ends_with('"')) || (v.starts_with('\'') && v.ends_with('\'')) {
        v[1..v.len() - 1].to_string()
    } else {
        v.to_string()
    }
}

fn env_or(key: &str, default: &str) -> String {
    env::var(key).unwrap_or_else(|_| default.to_string())
}

impl Config {
    pub fn load() -> Self {
        let conf_path = PathBuf::from(env_or("VPS_SYNC_CONF", "/etc/panel/vps-sync.conf"));
        let mut cfg = Self {
            enabled: false,
            base_url: String::new(),
            token: String::new(),
            interval_sec: 60,
            resolve_ip: String::new(),
            fallback_port: 8443,
            tunnel_port: 17892,
            socks: env_or("CARDINAL_SOCKS", "127.0.0.1:10808"),
            conf_path: conf_path.clone(),
            status_path: PathBuf::from(env_or("VPS_SYNC_STATUS", "/tmp/vpn-sync-status.json")),
            vpn_sh: env_or("VPS_SYNC_VPN_SH", &env_or("VLESS_SH", "/etc/panel/vpn.sh")),
            panel_dir: PathBuf::from(env_or("VLESS_PANEL_DIR", "/etc/xray")),
            server_ip_path: PathBuf::from(env_or(
                "VPS_SYNC_SERVER_IP",
                &format!("{}/server_ip", env_or("VLESS_PANEL_DIR", "/etc/xray")),
            )),
            host_ip_path: PathBuf::from(env_or("VPS_SYNC_HOST_IP", "/tmp/vpn-sync-host-ip")),
            tls_ca: env::var("CARDINAL_TLS_CA").ok().map(PathBuf::from),
            tls_insecure: env::var("CARDINAL_TLS_INSECURE").ok().as_deref() == Some("1"),
            client_name: env_or("CARDINAL_CLIENT", "router"),
        };
        if let Ok(text) = fs::read_to_string(&conf_path) {
            for line in text.lines() {
                let line = line.trim();
                if line.is_empty() || line.starts_with('#') {
                    continue;
                }
                if let Some((k, v)) = line.split_once('=') {
                    let v = unquote(v);
                    match k {
                        "ENABLED" => cfg.enabled = v == "1",
                        "BASE_URL" => cfg.base_url = v.trim_end_matches('/').to_string(),
                        "TOKEN" => cfg.token = v,
                        "INTERVAL_SEC" => {
                            cfg.interval_sec = v.parse().unwrap_or(60);
                        }
                        "RESOLVE_IP" => cfg.resolve_ip = v,
                        "CARDINAL_FALLBACK_PORT" => {
                            if let Ok(p) = v.parse::<u16>() {
                                if p != 443 {
                                    cfg.fallback_port = p;
                                }
                            }
                        }
                        "CARDINAL_TUNNEL_PORT" => {
                            if let Ok(p) = v.parse::<u16>() {
                                cfg.tunnel_port = p;
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
        if let Ok(p) = env::var("CARDINAL_FALLBACK_PORT") {
            if let Ok(p) = p.parse::<u16>() {
                if p != 443 {
                    cfg.fallback_port = p;
                }
            }
        }
        if let Ok(p) = env::var("CARDINAL_TUNNEL_PORT") {
            if let Ok(p) = p.parse::<u16>() {
                cfg.tunnel_port = p;
            }
        }
        if cfg.interval_sec < 15 {
            cfg.interval_sec = 15;
        }
        if cfg.interval_sec > 300 {
            cfg.interval_sec = 300;
        }
        if env::var("CARDINAL_CLIENT")
            .ok()
            .filter(|v| !v.is_empty())
            .is_none()
        {
            cfg.client_name = load_or_create_client_id(&cfg.panel_dir);
        }
        cfg
    }

    pub fn host(&self) -> String {
        let u = self.base_url.trim();
        let rest = u
            .strip_prefix("https://")
            .or_else(|| u.strip_prefix("http://"))
            .unwrap_or(u);
        let hostport = rest.split('/').next().unwrap_or(rest);
        if let Some(h) = hostport.strip_prefix('[') {
            return h.split(']').next().unwrap_or(h).to_string();
        }
        hostport.split(':').next().unwrap_or(hostport).to_string()
    }

    pub fn have_creds(&self) -> bool {
        !self.base_url.is_empty() && !self.token.is_empty()
    }
}
