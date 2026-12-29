//! Apply Cardinal client_profile settings without logging their contents.

use crate::config::Config;
use std::fs;
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;
use std::process::Command;

pub fn profile_hash(protocol: &str, port: u16, profile: &str, host: &str) -> String {
    let mut input = Vec::new();
    input.extend_from_slice(protocol.as_bytes());
    input.push(0);
    input.extend_from_slice(&port.to_be_bytes());
    input.push(0);
    input.extend_from_slice(host.as_bytes());
    input.push(0);
    input.extend_from_slice(profile.as_bytes());
    blake3::hash(&input).to_hex().to_string()
}

fn hash_path(cfg: &Config, local: &str) -> PathBuf {
    cfg.panel_dir.join(format!("cardinal-profile.{local}"))
}

pub fn last_hash(cfg: &Config, local: &str) -> String {
    fs::read_to_string(hash_path(cfg, local))
        .unwrap_or_default()
        .trim()
        .to_string()
}

fn remember_hash(cfg: &Config, local: &str, hash: &str) {
    let _ = fs::write(hash_path(cfg, local), format!("{hash}\n"));
}

pub fn bracket_host(host: &str) -> String {
    if host.contains(':') && !host.starts_with('[') {
        format!("[{host}]")
    } else {
        host.to_string()
    }
}

fn json_string(raw: &str, key: &str) -> Option<String> {
    let needle = format!("\"{key}\"");
    let start = raw.find(&needle)?;
    let rest = raw[start + needle.len()..].trim_start();
    let rest = rest.strip_prefix(':')?.trim_start();
    if let Some(num) = rest.strip_prefix(|c: char| c.is_ascii_digit()) {
        let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
        let _ = num;
        return Some(digits);
    }
    let rest = rest.strip_prefix('"')?;
    let mut out = String::new();
    let mut chars = rest.chars();
    while let Some(ch) = chars.next() {
        match ch {
            '"' => return Some(out),
            '\\' => match chars.next()? {
                '"' => out.push('"'),
                '\\' => out.push('\\'),
                '/' => out.push('/'),
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                other => out.push(other),
            },
            _ => out.push(ch),
        }
    }
    None
}

pub struct Profile {
    pub protocol: String,
    pub port: u16,
    pub format: String,
    pub config: String,
}

pub fn parse_profile(raw: &str) -> Option<Profile> {
    let protocol = json_string(raw, "protocol")?;
    let format = json_string(raw, "format")?;
    let config = json_string(raw, "config")?;
    let port = json_string(raw, "port")?.parse().ok()?;
    if protocol.is_empty() || format.is_empty() || config.is_empty() {
        return None;
    }
    Some(Profile {
        protocol,
        port,
        format,
        config,
    })
}

fn expected_format(protocol: &str) -> Option<&'static str> {
    match protocol {
        "vless" | "hysteria2" | "naive" => Some("uri"),
        "wireguard" => Some("wireguard-conf"),
        "openconnect" => Some("snippet"),
        _ => None,
    }
}

pub fn rewrite_config(protocol: &str, format: &str, config: &str, host: &str) -> Option<String> {
    if expected_format(protocol) != Some(format) {
        return None;
    }
    let host_port = bracket_host(host);
    let replaced = config.replace("cardinal.invalid:", &format!("{host_port}:"));
    let replaced = if protocol == "openconnect" {
        replaced.replace("cardinal.invalid", host)
    } else {
        replaced.replace("cardinal.invalid", &host_port)
    };
    if replaced.contains("cardinal.invalid") {
        return None;
    }
    match (protocol, format) {
        ("vless", "uri") if replaced.starts_with("vless://") => Some(replaced),
        ("hysteria2", "uri") if replaced.starts_with("hysteria2://") => Some(replaced),
        ("naive", "uri")
            if replaced.starts_with("naive+https://") || replaced.starts_with("naive+quic://") =>
        {
            Some(replaced)
        }
        ("wireguard", "wireguard-conf") if replaced.contains("[Interface]") => Some(replaced),
        ("openconnect", "snippet") if replaced.contains("server=") => Some(replaced),
        _ => None,
    }
}

fn write_secret_file(path: &PathBuf, body: &str) -> io::Result<()> {
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(body.as_bytes())?;
    file.sync_all()?;
    Ok(())
}

fn run_store(cfg: &Config, local: &str, body: &str) -> bool {
    let path = cfg.panel_dir.join(format!("cardinal-store.{local}"));
    if write_secret_file(&path, body).is_err() {
        return false;
    }
    let ok = Command::new(&cfg.vpn_sh)
        .args(["cardinal-store", local, path.to_str().unwrap_or("")])
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    let _ = fs::remove_file(&path);
    ok
}

fn run_port(cfg: &Config, local: &str, port: u16) -> bool {
    run_store(cfg, local, &format!("port={port}\n"))
}

/// Returns true when settings were stored and differ from the last applied hash.
pub fn apply_settings(
    cfg: &Config,
    session_url: &str,
    session_token: &str,
    remote: &str,
    port: u16,
    profile: &str,
    host: &str,
) -> io::Result<bool> {
    let fresh = Config::load();
    if !fresh.enabled || fresh.base_url != session_url || fresh.token != session_token {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "sync settings changed",
        ));
    }
    let Some(local) = local_name(remote) else {
        return Ok(false);
    };
    if profile.is_empty() && port == 0 {
        return Ok(false);
    }
    let hash = profile_hash(remote, port, profile, host);
    if last_hash(cfg, local) == hash {
        return Ok(false);
    }
    let stored = if profile.is_empty() {
        run_port(cfg, local, port)
    } else {
        let Some(parsed) = parse_profile(profile) else {
            return Ok(false);
        };
        if parsed.protocol != remote {
            return Ok(false);
        }
        let Some(config) = rewrite_config(&parsed.protocol, &parsed.format, &parsed.config, host) else {
            return Ok(false);
        };
        run_store(cfg, local, &config)
    };
    if !stored {
        return Ok(false);
    }
    remember_hash(cfg, local, &hash);
    Ok(true)
}

fn local_name(remote: &str) -> Option<&'static str> {
    match remote {
        "vless" => Some("vless"),
        "hysteria2" => Some("hy2"),
        "naive" => Some("naive"),
        "wireguard" => Some("wg"),
        "openconnect" => Some("oc"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rewrites_each_profile_format_and_brackets_ipv6() {
        let vless = rewrite_config(
            "vless",
            "uri",
            "vless://uuid@cardinal.invalid:443?security=none#n",
            "vpn.example",
        )
        .unwrap();
        assert!(vless.contains("@vpn.example:443"));
        let hy = rewrite_config(
            "hysteria2",
            "uri",
            "hysteria2://pw@cardinal.invalid:8443?sni=x#n",
            "2001:db8::1",
        )
        .unwrap();
        assert!(hy.contains("@[2001:db8::1]:8443"));
        let naive = rewrite_config(
            "naive",
            "uri",
            "naive+https://u:p@cardinal.invalid:443#n",
            "vpn.example",
        )
        .unwrap();
        assert!(naive.starts_with("naive+https://u:p@vpn.example:443"));
        let wg = rewrite_config(
            "wireguard",
            "wireguard-conf",
            "[Interface]\nPrivateKey = x\n\n[Peer]\nEndpoint = cardinal.invalid:51820\n# Andromeda-QUIC-Port = 443\n",
            "vpn.example",
        )
        .unwrap();
        assert!(wg.contains("Endpoint = vpn.example:51820"));
        assert!(wg.contains("# Andromeda-QUIC-Port = 443"));
        let oc = rewrite_config(
            "openconnect",
            "snippet",
            "protocol=anyconnect\nserver=cardinal.invalid\nport=443\nusername=a\npassword=b=c\nopenconnect --protocol=anyconnect\n",
            "2001:db8::2",
        )
        .unwrap();
        assert!(oc.contains("server=2001:db8::2\n"));
        assert!(!oc.contains("cardinal.invalid"));
    }

    #[test]
    fn rejects_a_mismatched_profile() {
        assert!(rewrite_config("vless", "snippet", "server=cardinal.invalid", "h").is_none());
        assert!(parse_profile("{\"protocol\":\"vless\"}").is_none());
    }
}
