//! Protocol Cardinal v2 handshake, frames, and messages.

use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{ChaCha20Poly1305, Nonce};
use std::io::{self, Read, Write};
use std::time::{SystemTime, UNIX_EPOCH};
use x25519_dalek::{PublicKey, StaticSecret};

pub const CLIENT_HELLO_LEN: usize = 72;
pub const SERVER_HELLO_LEN: usize = 64;
pub const PSK_CONTEXT: &str = "andromeda-cardinal-v2-psk";
pub const C2S_CONTEXT: &str = "andromeda-cardinal-v2-c2s";
pub const S2C_CONTEXT: &str = "andromeda-cardinal-v2-s2c";

pub const MSG_GET_STATE: u8 = 1;
pub const MSG_STATE: u8 = 2;
pub const MSG_PROPOSE: u8 = 3;
pub const MSG_ACK: u8 = 4;
pub const MSG_COMMIT: u8 = 5;
pub const MSG_REPORT_FAILURE: u8 = 6;
pub const MSG_POLL_CLIENT: u8 = 7;
pub const MSG_CLIENT_STATUS: u8 = 8;

#[derive(Clone, Debug)]
pub struct SessionKeys {
    pub c2s: [u8; 32],
    pub s2c: [u8; 32],
}

#[derive(Clone, Debug)]
pub struct FrameState {
    pub send_ctr: u64,
    pub recv_ctr: u64,
}

impl FrameState {
    pub fn new() -> Self {
        Self {
            send_ctr: 0,
            recv_ctr: 0,
        }
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct StateMsg {
    pub epoch: u64,
    pub phase: String,
    pub active_protocol: String,
    pub next_protocol: String,
    pub wait_seconds: u16,
    pub deadline_ms: u64,
    pub activate_at_ms: u64,
    pub in_tunnel_address: String,
    pub protocol_port: u16,
    pub client_profile: String,
}

#[derive(Clone, PartialEq, Eq)]
pub struct ProposeMsg {
    pub epoch: u64,
    pub current_protocol: String,
    pub next_protocol: String,
    pub wait_seconds: u16,
    pub deadline_ms: u64,
    pub in_tunnel_address: String,
    pub protocol_port: u16,
    pub client_profile: String,
}

#[derive(Clone, PartialEq, Eq)]
pub struct CommitMsg {
    pub epoch: u64,
    pub current_protocol: String,
    pub next_protocol: String,
    pub wait_seconds: u16,
    pub activate_at_ms: u64,
    pub in_tunnel_address: String,
    pub protocol_port: u16,
    pub client_profile: String,
}

fn redact_profile(profile: &str) -> &'static str {
    if profile.is_empty() {
        ""
    } else {
        "<redacted>"
    }
}

impl std::fmt::Debug for StateMsg {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StateMsg")
            .field("epoch", &self.epoch)
            .field("phase", &self.phase)
            .field("active_protocol", &self.active_protocol)
            .field("next_protocol", &self.next_protocol)
            .field("wait_seconds", &self.wait_seconds)
            .field("deadline_ms", &self.deadline_ms)
            .field("activate_at_ms", &self.activate_at_ms)
            .field("in_tunnel_address", &self.in_tunnel_address)
            .field("protocol_port", &self.protocol_port)
            .field("client_profile", &redact_profile(&self.client_profile))
            .finish()
    }
}

impl std::fmt::Debug for ProposeMsg {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ProposeMsg")
            .field("epoch", &self.epoch)
            .field("current_protocol", &self.current_protocol)
            .field("next_protocol", &self.next_protocol)
            .field("wait_seconds", &self.wait_seconds)
            .field("deadline_ms", &self.deadline_ms)
            .field("in_tunnel_address", &self.in_tunnel_address)
            .field("protocol_port", &self.protocol_port)
            .field("client_profile", &redact_profile(&self.client_profile))
            .finish()
    }
}

impl std::fmt::Debug for CommitMsg {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CommitMsg")
            .field("epoch", &self.epoch)
            .field("current_protocol", &self.current_protocol)
            .field("next_protocol", &self.next_protocol)
            .field("wait_seconds", &self.wait_seconds)
            .field("activate_at_ms", &self.activate_at_ms)
            .field("in_tunnel_address", &self.in_tunnel_address)
            .field("protocol_port", &self.protocol_port)
            .field("client_profile", &redact_profile(&self.client_profile))
            .finish()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReportFailureMsg {
    pub epoch: u64,
    pub client: String,
    pub failed: String,
    pub started: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PollClientMsg {
    pub epoch: u64,
    pub protocol: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClientStatusMsg {
    pub epoch: u64,
    pub client: String,
    pub protocol: String,
    pub running: u8,
    pub connected: u8,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Message {
    GetState { client: String },
    State(StateMsg),
    Propose(ProposeMsg),
    Ack { epoch: u64, client: String },
    Commit(CommitMsg),
    ReportFailure(ReportFailureMsg),
    PollClient(PollClientMsg),
    ClientStatus(ClientStatusMsg),
}

pub fn derive_psk(sync_token: &str) -> [u8; 32] {
    blake3::derive_key(PSK_CONTEXT, sync_token.as_bytes())
}

pub fn mac16(psk: &[u8; 32], bytes: &[u8]) -> [u8; 16] {
    let hash = blake3::keyed_hash(psk, bytes);
    let mut out = [0u8; 16];
    out.copy_from_slice(&hash.as_bytes()[..16]);
    out
}

fn mac_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for i in 0..a.len() {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

pub fn random_bytes(buf: &mut [u8]) -> io::Result<()> {
    getrandom::getrandom(buf).map_err(|e| io::Error::new(io::ErrorKind::Other, e.to_string()))
}

pub fn client_hello(psk: &[u8; 32]) -> io::Result<([u8; CLIENT_HELLO_LEN], StaticSecret)> {
    let mut secret_bytes = [0u8; 32];
    random_bytes(&mut secret_bytes)?;
    let secret = StaticSecret::from(secret_bytes);
    let public = PublicKey::from(&secret);
    let mut hello = [0u8; CLIENT_HELLO_LEN];
    hello[..32].copy_from_slice(public.as_bytes());
    random_bytes(&mut hello[32..48])?;
    hello[48..56].copy_from_slice(&now_ms().to_be_bytes());
    let mac = mac16(psk, &hello[..56]);
    hello[56..72].copy_from_slice(&mac);
    Ok((hello, secret))
}

pub fn server_hello(
    psk: &[u8; 32],
    client_hello: &[u8; CLIENT_HELLO_LEN],
) -> io::Result<([u8; SERVER_HELLO_LEN], StaticSecret)> {
    let expect = mac16(psk, &client_hello[..56]);
    if !mac_eq(&expect, &client_hello[56..72]) {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "client mac"));
    }
    let mut secret_bytes = [0u8; 32];
    random_bytes(&mut secret_bytes)?;
    let secret = StaticSecret::from(secret_bytes);
    let public = PublicKey::from(&secret);
    let mut hello = [0u8; SERVER_HELLO_LEN];
    hello[..32].copy_from_slice(public.as_bytes());
    random_bytes(&mut hello[32..48])?;
    let mut mac_in = Vec::with_capacity(CLIENT_HELLO_LEN + 48);
    mac_in.extend_from_slice(client_hello);
    mac_in.extend_from_slice(&hello[..48]);
    let mac = mac16(psk, &mac_in);
    hello[48..64].copy_from_slice(&mac);
    Ok((hello, secret))
}

pub fn verify_server_hello(
    psk: &[u8; 32],
    client_hello: &[u8; CLIENT_HELLO_LEN],
    server_hello: &[u8; SERVER_HELLO_LEN],
) -> bool {
    let mut mac_in = Vec::with_capacity(CLIENT_HELLO_LEN + 48);
    mac_in.extend_from_slice(client_hello);
    mac_in.extend_from_slice(&server_hello[..48]);
    let expect = mac16(psk, &mac_in);
    mac_eq(&expect, &server_hello[48..64])
}

pub fn session_keys(
    psk: &[u8; 32],
    secret: &StaticSecret,
    peer_public: &[u8; 32],
    client_hello: &[u8; CLIENT_HELLO_LEN],
    server_hello: &[u8; SERVER_HELLO_LEN],
) -> SessionKeys {
    let shared = secret.diffie_hellman(&PublicKey::from(*peer_public));
    let mut ikm = Vec::with_capacity(32 + 32 + CLIENT_HELLO_LEN + SERVER_HELLO_LEN);
    ikm.extend_from_slice(shared.as_bytes());
    ikm.extend_from_slice(psk);
    ikm.extend_from_slice(client_hello);
    ikm.extend_from_slice(server_hello);
    SessionKeys {
        c2s: blake3::derive_key(C2S_CONTEXT, &ikm),
        s2c: blake3::derive_key(S2C_CONTEXT, &ikm),
    }
}

fn nonce_for(counter: u64) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[4..12].copy_from_slice(&counter.to_be_bytes());
    n
}

fn put_u16(buf: &mut Vec<u8>, v: u16) {
    buf.extend_from_slice(&v.to_be_bytes());
}
fn put_u64(buf: &mut Vec<u8>, v: u64) {
    buf.extend_from_slice(&v.to_be_bytes());
}
fn put_str(buf: &mut Vec<u8>, s: &str) {
    let b = s.as_bytes();
    put_u16(buf, b.len() as u16);
    buf.extend_from_slice(b);
}

fn put_settings(buf: &mut Vec<u8>, addr: &str, port: u16, profile: &str) {
    if port == 0 && profile.is_empty() {
        if !addr.is_empty() {
            put_str(buf, addr);
        }
        return;
    }
    put_str(buf, addr);
    put_u16(buf, port);
    if !profile.is_empty() {
        put_str(buf, profile);
    }
}

fn take_settings(c: &mut Cursor<'_>) -> io::Result<(String, u16, String)> {
    let addr = c.optional_string()?;
    let port = if c.remaining() >= 2 { c.u16()? } else { 0 };
    let profile = c.optional_string()?;
    Ok((addr, port, profile))
}

pub fn encode_body(msg: &Message) -> Vec<u8> {
    let mut body = Vec::new();
    match msg {
        Message::GetState { client } => {
            put_str(&mut body, client);
        }
        Message::Ack { epoch, client } => {
            put_u64(&mut body, *epoch);
            put_str(&mut body, client);
        }
        Message::State(s) => {
            put_u64(&mut body, s.epoch);
            put_str(&mut body, &s.phase);
            put_str(&mut body, &s.active_protocol);
            put_str(&mut body, &s.next_protocol);
            put_u16(&mut body, s.wait_seconds);
            put_u64(&mut body, s.deadline_ms);
            put_u64(&mut body, s.activate_at_ms);
            put_settings(
                &mut body,
                &s.in_tunnel_address,
                s.protocol_port,
                &s.client_profile,
            );
        }
        Message::Propose(p) => {
            put_u64(&mut body, p.epoch);
            put_str(&mut body, &p.current_protocol);
            put_str(&mut body, &p.next_protocol);
            put_u16(&mut body, p.wait_seconds);
            put_u64(&mut body, p.deadline_ms);
            put_settings(
                &mut body,
                &p.in_tunnel_address,
                p.protocol_port,
                &p.client_profile,
            );
        }
        Message::Commit(c) => {
            put_u64(&mut body, c.epoch);
            put_str(&mut body, &c.current_protocol);
            put_str(&mut body, &c.next_protocol);
            put_u16(&mut body, c.wait_seconds);
            put_u64(&mut body, c.activate_at_ms);
            put_settings(
                &mut body,
                &c.in_tunnel_address,
                c.protocol_port,
                &c.client_profile,
            );
        }
        Message::ReportFailure(r) => {
            put_u64(&mut body, r.epoch);
            put_str(&mut body, &r.client);
            put_str(&mut body, &r.failed);
            put_str(&mut body, &r.started);
        }
        Message::PollClient(p) => {
            put_u64(&mut body, p.epoch);
            put_str(&mut body, &p.protocol);
        }
        Message::ClientStatus(s) => {
            put_u64(&mut body, s.epoch);
            put_str(&mut body, &s.client);
            put_str(&mut body, &s.protocol);
            body.push(s.running);
            body.push(s.connected);
        }
    }
    body
}

pub fn msg_type(msg: &Message) -> u8 {
    match msg {
        Message::GetState { .. } => MSG_GET_STATE,
        Message::State(_) => MSG_STATE,
        Message::Propose(_) => MSG_PROPOSE,
        Message::Ack { .. } => MSG_ACK,
        Message::Commit(_) => MSG_COMMIT,
        Message::ReportFailure(_) => MSG_REPORT_FAILURE,
        Message::PollClient(_) => MSG_POLL_CLIENT,
        Message::ClientStatus(_) => MSG_CLIENT_STATUS,
    }
}

struct Cursor<'a> {
    buf: &'a [u8],
    i: usize,
}

impl<'a> Cursor<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self { buf, i: 0 }
    }
    fn take(&mut self, n: usize) -> io::Result<&'a [u8]> {
        if self.i + n > self.buf.len() {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "short body"));
        }
        let s = &self.buf[self.i..self.i + n];
        self.i += n;
        Ok(s)
    }
    fn u16(&mut self) -> io::Result<u16> {
        let b = self.take(2)?;
        Ok(u16::from_be_bytes([b[0], b[1]]))
    }
    fn u8(&mut self) -> io::Result<u8> {
        Ok(self.take(1)?[0])
    }
    fn u64(&mut self) -> io::Result<u64> {
        let b = self.take(8)?;
        let mut a = [0u8; 8];
        a.copy_from_slice(b);
        Ok(u64::from_be_bytes(a))
    }
    fn remaining(&self) -> usize {
        self.buf.len().saturating_sub(self.i)
    }
    fn optional_string(&mut self) -> io::Result<String> {
        if self.remaining() < 2 {
            return Ok(String::new());
        }
        self.string()
    }
    fn string(&mut self) -> io::Result<String> {
        let n = self.u16()? as usize;
        let b = self.take(n)?;
        String::from_utf8(b.to_vec())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "utf8"))
    }
}

pub fn decode_message(typ: u8, body: &[u8]) -> io::Result<Message> {
    let mut c = Cursor::new(body);
    let msg = match typ {
        MSG_GET_STATE => Message::GetState {
            client: c.string()?,
        },
        MSG_STATE => {
            let epoch = c.u64()?;
            let phase = c.string()?;
            let active_protocol = c.string()?;
            let next_protocol = c.string()?;
            let wait_seconds = c.u16()?;
            let deadline_ms = c.u64()?;
            let activate_at_ms = c.u64()?;
            let (in_tunnel_address, protocol_port, client_profile) = take_settings(&mut c)?;
            Message::State(StateMsg {
                epoch,
                phase,
                active_protocol,
                next_protocol,
                wait_seconds,
                deadline_ms,
                activate_at_ms,
                in_tunnel_address,
                protocol_port,
                client_profile,
            })
        }
        MSG_PROPOSE => {
            let epoch = c.u64()?;
            let current_protocol = c.string()?;
            let next_protocol = c.string()?;
            let wait_seconds = c.u16()?;
            let deadline_ms = c.u64()?;
            let (in_tunnel_address, protocol_port, client_profile) = take_settings(&mut c)?;
            Message::Propose(ProposeMsg {
                epoch,
                current_protocol,
                next_protocol,
                wait_seconds,
                deadline_ms,
                in_tunnel_address,
                protocol_port,
                client_profile,
            })
        }
        MSG_ACK => Message::Ack {
            epoch: c.u64()?,
            client: c.string()?,
        },
        MSG_COMMIT => {
            let epoch = c.u64()?;
            let current_protocol = c.string()?;
            let next_protocol = c.string()?;
            let wait_seconds = c.u16()?;
            let activate_at_ms = c.u64()?;
            let (in_tunnel_address, protocol_port, client_profile) = take_settings(&mut c)?;
            Message::Commit(CommitMsg {
                epoch,
                current_protocol,
                next_protocol,
                wait_seconds,
                activate_at_ms,
                in_tunnel_address,
                protocol_port,
                client_profile,
            })
        }
        MSG_REPORT_FAILURE => Message::ReportFailure(ReportFailureMsg {
            epoch: c.u64()?,
            client: c.string()?,
            failed: c.string()?,
            started: c.string()?,
        }),
        MSG_POLL_CLIENT => Message::PollClient(PollClientMsg {
            epoch: c.u64()?,
            protocol: c.string()?,
        }),
        MSG_CLIENT_STATUS => Message::ClientStatus(ClientStatusMsg {
            epoch: c.u64()?,
            client: c.string()?,
            protocol: c.string()?,
            running: c.u8()?,
            connected: c.u8()?,
        }),
        _ => return Err(io::Error::new(io::ErrorKind::InvalidData, "bad type")),
    };
    Ok(msg)
}

pub fn seal_frame(key: &[u8; 32], counter: u64, msg: &Message) -> io::Result<Vec<u8>> {
    let body = encode_body(msg);
    let mut pad_len_b = [0u8; 1];
    random_bytes(&mut pad_len_b)?;
    let pad_len = 16 + (pad_len_b[0] as usize % 81); // 16..=96
    let mut pad = vec![0u8; pad_len];
    random_bytes(&mut pad)?;
    let mut plain = Vec::new();
    put_u64(&mut plain, counter);
    plain.push(msg_type(msg));
    put_u16(&mut plain, body.len() as u16);
    plain.extend_from_slice(&body);
    put_u16(&mut plain, pad_len as u16);
    plain.extend_from_slice(&pad);
    let cipher = ChaCha20Poly1305::new(key.into());
    let nonce = nonce_for(counter);
    let ct = cipher
        .encrypt(Nonce::from_slice(&nonce), plain.as_ref())
        .map_err(|_| io::Error::new(io::ErrorKind::Other, "encrypt"))?;
    if ct.len() > u16::MAX as usize {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "frame too large",
        ));
    }
    let mut out = Vec::with_capacity(2 + ct.len());
    put_u16(&mut out, ct.len() as u16);
    out.extend_from_slice(&ct);
    Ok(out)
}

pub fn open_frame(key: &[u8; 32], expect_ctr: u64, frame: &[u8]) -> io::Result<Message> {
    if frame.len() < 2 {
        return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "short frame"));
    }
    let n = u16::from_be_bytes([frame[0], frame[1]]) as usize;
    if frame.len() != 2 + n {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "frame len"));
    }
    let cipher = ChaCha20Poly1305::new(key.into());
    let nonce = nonce_for(expect_ctr);
    let plain = cipher
        .decrypt(Nonce::from_slice(&nonce), &frame[2..])
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "decrypt"))?;
    if plain.len() < 8 + 1 + 2 + 2 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "short plain"));
    }
    let mut ctr_b = [0u8; 8];
    ctr_b.copy_from_slice(&plain[..8]);
    let ctr = u64::from_be_bytes(ctr_b);
    if ctr != expect_ctr {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "counter"));
    }
    let typ = plain[8];
    let body_len = u16::from_be_bytes([plain[9], plain[10]]) as usize;
    let body_end = 11 + body_len;
    if plain.len() < body_end + 2 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "body"));
    }
    let pad_len = u16::from_be_bytes([plain[body_end], plain[body_end + 1]]) as usize;
    if pad_len < 16 || pad_len > 96 || plain.len() != body_end + 2 + pad_len {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "pad"));
    }
    decode_message(typ, &plain[11..body_end])
}

pub fn write_frame<W: Write>(
    w: &mut W,
    key: &[u8; 32],
    st: &mut FrameState,
    msg: &Message,
) -> io::Result<()> {
    let frame = seal_frame(key, st.send_ctr, msg)?;
    w.write_all(&frame)?;
    w.flush()?;
    st.send_ctr = st.send_ctr.wrapping_add(1);
    Ok(())
}

pub fn read_frame<R: Read>(r: &mut R, key: &[u8; 32], st: &mut FrameState) -> io::Result<Message> {
    let mut lenb = [0u8; 2];
    r.read_exact(&mut lenb)?;
    let n = u16::from_be_bytes(lenb) as usize;
    let mut frame = vec![0u8; 2 + n];
    frame[..2].copy_from_slice(&lenb);
    r.read_exact(&mut frame[2..])?;
    let msg = open_frame(key, st.recv_ctr, &frame)?;
    st.recv_ctr = st.recv_ctr.wrapping_add(1);
    Ok(msg)
}

// Keep partial frames across read timeouts so a short poll cannot drop bytes
// that read_exact already consumed.
pub fn read_frame_buf<R: Read>(
    r: &mut R,
    key: &[u8; 32],
    st: &mut FrameState,
    buf: &mut Vec<u8>,
) -> io::Result<Message> {
    loop {
        if buf.len() >= 2 {
            let n = u16::from_be_bytes([buf[0], buf[1]]) as usize;
            if buf.len() >= 2 + n {
                let frame = buf[..2 + n].to_vec();
                buf.drain(..2 + n);
                let msg = open_frame(key, st.recv_ctr, &frame)?;
                st.recv_ctr = st.recv_ctr.wrapping_add(1);
                return Ok(msg);
            }
        }
        let need = if buf.len() < 2 {
            2 - buf.len()
        } else {
            let n = u16::from_be_bytes([buf[0], buf[1]]) as usize;
            (2 + n).saturating_sub(buf.len()).max(1)
        };
        let mut tmp = vec![0u8; need.min(4096)];
        match r.read(&mut tmp) {
            Ok(0) => {
                return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "eof"));
            }
            Ok(k) => buf.extend_from_slice(&tmp[..k]),
            Err(e) => return Err(e),
        }
    }
}

pub fn client_handshake<S: Read + Write>(
    stream: &mut S,
    psk: &[u8; 32],
) -> io::Result<(SessionKeys, FrameState)> {
    let (hello, secret) = client_hello(psk)?;
    stream.write_all(&hello)?;
    stream.flush()?;
    let mut server = [0u8; SERVER_HELLO_LEN];
    stream.read_exact(&mut server)?;
    if !verify_server_hello(psk, &hello, &server) {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "server mac"));
    }
    let mut peer = [0u8; 32];
    peer.copy_from_slice(&server[..32]);
    Ok((
        session_keys(psk, &secret, &peer, &hello, &server),
        FrameState::new(),
    ))
}

pub fn server_handshake<S: Read + Write>(
    stream: &mut S,
    psk: &[u8; 32],
) -> io::Result<(SessionKeys, FrameState)> {
    let mut hello = [0u8; CLIENT_HELLO_LEN];
    stream.read_exact(&mut hello)?;
    let (server, secret) = match server_hello(psk, &hello) {
        Ok(v) => v,
        Err(_) => {
            // Spec: server closes silently with 0 bytes on failure.
            return Err(io::Error::new(io::ErrorKind::InvalidData, "handshake"));
        }
    };
    stream.write_all(&server)?;
    stream.flush()?;
    let mut peer = [0u8; 32];
    peer.copy_from_slice(&hello[..32]);
    Ok((
        session_keys(psk, &secret, &peer, &hello, &server),
        FrameState::new(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use std::net::{TcpListener, TcpStream};
    use std::thread;

    #[test]
    fn psk_and_mac_are_stable() {
        let psk = derive_psk("test-token-not-real");
        assert_eq!(psk.len(), 32);
        let mac = mac16(&psk, b"abc");
        assert_eq!(mac.len(), 16);
        assert_eq!(derive_psk("test-token-not-real"), psk);
        assert_ne!(derive_psk("other"), psk);
    }

    #[test]
    fn handshake_roundtrip_over_tcp() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let psk = derive_psk("tok");
        let server = thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let (keys, mut st) = server_handshake(&mut s, &psk).unwrap();
            let msg = read_frame(&mut s, &keys.c2s, &mut st).unwrap();
            assert_eq!(
                msg,
                Message::GetState {
                    client: "router".into()
                }
            );
            write_frame(
                &mut s,
                &keys.s2c,
                &mut st,
                &Message::State(StateMsg {
                    epoch: 4,
                    phase: "idle".into(),
                    active_protocol: "vless".into(),
                    next_protocol: "".into(),
                    wait_seconds: 60,
                    deadline_ms: 0,
                    activate_at_ms: 0,
                    in_tunnel_address: String::new(),
                    protocol_port: 0,
                    client_profile: String::new(),
                }),
            )
            .unwrap();
        });
        let mut c = TcpStream::connect(addr).unwrap();
        let (keys, mut st) = client_handshake(&mut c, &psk).unwrap();
        write_frame(
            &mut c,
            &keys.c2s,
            &mut st,
            &Message::GetState {
                client: "router".into(),
            },
        )
        .unwrap();
        match read_frame(&mut c, &keys.s2c, &mut st).unwrap() {
            Message::State(s) => {
                assert_eq!(s.epoch, 4);
                assert_eq!(s.active_protocol, "vless");
            }
            other => panic!("unexpected {other:?}"),
        }
        server.join().unwrap();
    }

    #[test]
    fn settings_stay_absent_or_roundtrip_after_the_tunnel_address() {
        let plain = Message::State(StateMsg {
            epoch: 1,
            phase: "idle".into(),
            active_protocol: "vless".into(),
            next_protocol: String::new(),
            wait_seconds: 0,
            deadline_ms: 0,
            activate_at_ms: 0,
            in_tunnel_address: String::new(),
            protocol_port: 0,
            client_profile: String::new(),
        });
        let encoded = encode_body(&plain);
        assert!(encoded.ends_with(&0u64.to_be_bytes()));
        let Message::State(decoded) = decode_message(MSG_STATE, &encoded).unwrap() else {
            panic!("state");
        };
        assert_eq!(decoded.protocol_port, 0);
        assert!(decoded.client_profile.is_empty());

        let full = Message::Propose(ProposeMsg {
            epoch: 2,
            current_protocol: "naive".into(),
            next_protocol: "vless".into(),
            wait_seconds: 1,
            deadline_ms: 0,
            in_tunnel_address: String::new(),
            protocol_port: 443,
            client_profile: "{\"protocol\":\"vless\"}".into(),
        });
        let encoded = encode_body(&full);
        let Message::Propose(decoded) = decode_message(MSG_PROPOSE, &encoded).unwrap() else {
            panic!("propose");
        };
        assert_eq!(decoded.protocol_port, 443);
        assert_eq!(decoded.client_profile, "{\"protocol\":\"vless\"}");
        let shown = format!("{decoded:?}");
        assert!(shown.contains("<redacted>"));
        assert!(!shown.contains("vless\"}"));

        let commit = Message::Commit(CommitMsg {
            epoch: 3,
            current_protocol: "vless".into(),
            next_protocol: "hysteria2".into(),
            wait_seconds: 0,
            activate_at_ms: 0,
            in_tunnel_address: "127.0.0.1:17892".into(),
            protocol_port: 8443,
            client_profile: String::new(),
        });
        let Message::Commit(decoded) = decode_message(MSG_COMMIT, &encode_body(&commit)).unwrap()
        else {
            panic!("commit");
        };
        assert_eq!(decoded.protocol_port, 8443);
        assert!(decoded.client_profile.is_empty());
    }

    #[test]
    fn bad_client_mac_is_rejected() {
        let psk = derive_psk("tok");
        let (mut hello, _) = client_hello(&psk).unwrap();
        hello[56] ^= 0xff;
        assert!(server_hello(&psk, &hello).is_err());
    }

    #[test]
    fn frame_rejects_wrong_counter() {
        let key = [7u8; 32];
        let frame = seal_frame(
            &key,
            0,
            &Message::GetState {
                client: "router".into(),
            },
        )
        .unwrap();
        assert!(open_frame(&key, 1, &frame).is_err());
        let msg = open_frame(&key, 0, &frame).unwrap();
        assert_eq!(
            msg,
            Message::GetState {
                client: "router".into()
            }
        );
    }

    #[test]
    fn client_hello_layout() {
        let psk = derive_psk("tok");
        let (hello, _) = client_hello(&psk).unwrap();
        assert_eq!(hello.len(), 72);
        let mac = mac16(&psk, &hello[..56]);
        assert_eq!(&hello[56..], &mac);
        let mut cur = Cursor::new(&hello[48..56]);
        let mut t = [0u8; 8];
        std::io::Read::read_exact(&mut cur, &mut t).unwrap();
        let ts = u64::from_be_bytes(t);
        assert!(ts > 1_700_000_000_000);
    }
}
