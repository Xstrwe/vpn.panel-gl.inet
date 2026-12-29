//! Shared CONNECT-UDP datagram framing and client settings.

use serde::Deserialize;
use std::fs;
use std::net::SocketAddr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

#[derive(Deserialize)]
pub struct Settings {
    pub server: String,
    pub sni: String,
    pub wireguard_port: u16,
    pub local_port: u16,
    pub secret: String,
}

impl std::fmt::Debug for Settings {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Settings")
            .field("server", &self.server)
            .field("sni", &self.sni)
            .field("wireguard_port", &self.wireguard_port)
            .field("local_port", &self.local_port)
            .field("secret", &"<redacted>")
            .finish()
    }
}

impl Settings {
    pub fn load(path: &Path) -> Result<Self, String> {
        let meta = fs::metadata(path).map_err(|e| format!("cannot read settings: {e}"))?;
        let mode = meta.permissions().mode() & 0o777;
        if mode != 0o600 {
            return Err("settings file must be mode 600".into());
        }
        let text = fs::read_to_string(path).map_err(|e| format!("cannot read settings: {e}"))?;
        let settings: Settings = serde_json::from_str(&text)
            .map_err(|_| "settings file is not valid JSON".to_string())?;
        if settings.server.parse::<SocketAddr>().is_err() {
            return Err("server must be ip:port".into());
        }
        if settings.sni.is_empty() || settings.secret.is_empty() {
            return Err("sni and secret are required".into());
        }
        if settings.wireguard_port == 0 || settings.local_port == 0 {
            return Err("ports must be nonzero".into());
        }
        Ok(settings)
    }

    pub fn server_addr(&self) -> SocketAddr {
        self.server.parse().expect("server checked at load")
    }

    pub fn connect_path(&self) -> String {
        format!("/.well-known/masque/udp/127.0.0.1/{}/", self.wireguard_port)
    }

    pub fn ready_path(config: &Path) -> PathBuf {
        let mut ready = config.as_os_str().to_os_string();
        ready.push(".ready");
        PathBuf::from(ready)
    }
}

/// QUIC variable-length integer, RFC 9000 section 16.
pub fn encode_varint(value: u64, out: &mut Vec<u8>) {
    if value < 64 {
        out.push(value as u8);
    } else if value < 16384 {
        out.extend_from_slice(&(0x4000 | value as u16).to_be_bytes());
    } else if value < 1_073_741_824 {
        out.extend_from_slice(&(0x8000_0000 | value as u32).to_be_bytes());
    } else {
        out.extend_from_slice(&(0xc000_0000_0000_0000 | value).to_be_bytes());
    }
}

pub fn decode_varint(buf: &[u8]) -> Option<(u64, usize)> {
    let first = *buf.first()?;
    let len = 1usize << (first >> 6);
    if buf.len() < len {
        return None;
    }
    let mut value = (first & 0x3f) as u64;
    for b in &buf[1..len] {
        value = (value << 8) | u64::from(*b);
    }
    Some((value, len))
}

/// Quarter Stream ID, Context ID 0, then the UDP payload.
pub fn encode_udp_datagram(stream_id: u64, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(payload.len() + 4);
    encode_varint(stream_id / 4, &mut out);
    encode_varint(0, &mut out);
    out.extend_from_slice(payload);
    out
}

pub struct UdpDatagram<'a> {
    pub stream_id: u64,
    pub context_id: u64,
    pub payload: &'a [u8],
}

pub fn decode_udp_datagram(buf: &[u8]) -> Option<UdpDatagram<'_>> {
    let (quarter, n1) = decode_varint(buf)?;
    let (context, n2) = decode_varint(&buf[n1..])?;
    Some(UdpDatagram {
        stream_id: quarter.checked_mul(4)?,
        context_id: context,
        payload: &buf[n1 + n2..],
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn datagram_round_trip_uses_quarter_stream_and_context_zero() {
        let encoded = encode_udp_datagram(0, b"wg");
        assert_eq!(encoded[0], 0);
        assert_eq!(encoded[1], 0);
        let decoded = decode_udp_datagram(&encoded).unwrap();
        assert_eq!(decoded.stream_id, 0);
        assert_eq!(decoded.context_id, 0);
        assert_eq!(decoded.payload, b"wg");
    }
}
