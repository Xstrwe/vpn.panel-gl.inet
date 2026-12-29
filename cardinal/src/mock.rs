use crate::proto::{
    read_frame, server_handshake, write_frame, CommitMsg, Message, ProposeMsg, StateMsg,
};
use std::collections::HashSet;
use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

#[derive(Clone, Debug)]
pub struct MockPlan {
    pub token: String,
    pub state: StateMsg,
    pub propose: Option<ProposeMsg>,
    pub commit: Option<CommitMsg>,
    pub commit_delay_ms: u64,
    pub acked: HashSet<String>,
}

fn hold_silent() -> bool {
    std::env::var("CARDINAL_MOCK_HOLD").ok().as_deref() == Some("1")
}

fn mock_via() -> &'static str {
    if std::env::var("CARDINAL_MOCK_TLS").ok().as_deref() == Some("1") {
        "fallback"
    } else {
        "tunnel"
    }
}

fn mock_log_line(line: &str) {
    if let Ok(path) = std::env::var("CARDINAL_MOCK_LOG") {
        let _ = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .and_then(|mut f| writeln!(f, "{line}"));
    }
}

fn refuse_after_ack() -> &'static AtomicBool {
    static FLAG: AtomicBool = AtomicBool::new(false);
    &FLAG
}

fn should_propose(plan: &Arc<Mutex<MockPlan>>, client: &str) -> Option<ProposeMsg> {
    let plan = plan.lock().unwrap();
    let propose = plan.propose.clone()?;
    if plan.acked.contains(client) {
        None
    } else {
        Some(propose)
    }
}

fn accept_ack(plan: &Arc<Mutex<MockPlan>>, client: &str) -> Option<CommitMsg> {
    {
        let mut plan = plan.lock().unwrap();
        plan.acked.insert(client.to_string());
    }
    if std::env::var("CARDINAL_MOCK_REFUSE_AFTER_ACK")
        .ok()
        .as_deref()
        == Some("1")
    {
        refuse_after_ack().store(true, Ordering::SeqCst);
    }
    if let Ok(next) = std::env::var("CARDINAL_MOCK_REPLACE_NEXT") {
        if !next.is_empty() {
            let mut plan = plan.lock().unwrap();
            if let Some(mut p) = plan.propose.clone() {
                if p.next_protocol != next {
                    p.current_protocol = p.next_protocol.clone();
                    p.next_protocol = next;
                    plan.propose = Some(p);
                    plan.acked.clear();
                    plan.commit = None;
                    return None;
                }
            }
        }
    }
    let commit = plan.lock().unwrap().commit.clone();
    if let Some(c) = commit.clone() {
        {
            let mut plan = plan.lock().unwrap();
            plan.state.active_protocol = c.next_protocol.clone();
            plan.state.phase = "confirming".into();
            plan.state.next_protocol.clear();
            plan.state.protocol_port = c.protocol_port;
            plan.state.client_profile = c.client_profile.clone();
            plan.propose = None;
            plan.commit = None;
        }
        if let Ok(path) = std::env::var("CARDINAL_MOCK_STATE") {
            let _ = std::fs::write(path, format!("{}\n", c.next_protocol));
        }
        Some(c)
    } else {
        None
    }
}

fn mock_state(plan: &Arc<Mutex<MockPlan>>) -> StateMsg {
    let mut state = plan.lock().unwrap().state.clone();
    if let Ok(path) = std::env::var("CARDINAL_MOCK_EPOCH_FILE") {
        if let Ok(text) = std::fs::read_to_string(&path) {
            if let Ok(epoch) = text.trim().parse::<u64>() {
                state.epoch = epoch;
            }
        }
    }
    if let Ok(path) = std::env::var("CARDINAL_MOCK_STATE") {
        if let Ok(next) = std::fs::read_to_string(&path) {
            let next = next.trim();
            if !next.is_empty() {
                state.active_protocol = next.to_string();
                state.phase = "confirming".into();
            }
        }
    }
    state
}

fn report_reply(
    plan: &Arc<Mutex<MockPlan>>,
    report: &crate::proto::ReportFailureMsg,
) -> (StateMsg, Option<CommitMsg>) {
    let mut state = mock_state(plan);
    if std::env::var("CARDINAL_MOCK_SETTLE_NEWER").ok().as_deref() == Some("1") {
        state.epoch = report.epoch.saturating_add(1);
        state.active_protocol = report.started.clone();
        state.phase = "switched".into();
        state.next_protocol.clear();
        return (state, None);
    }
    if std::env::var("CARDINAL_MOCK_SETTLE_PREV").ok().as_deref() == Some("1") {
        state.epoch = report.epoch.saturating_sub(1);
        state.active_protocol = report.started.clone();
        state.phase = "switched".into();
        state.next_protocol.clear();
        return (state, None);
    }
    if std::env::var("CARDINAL_MOCK_COMMIT_OTHER").ok().as_deref() == Some("1") {
        let commit = CommitMsg {
            epoch: report.epoch,
            current_protocol: report.started.clone(),
            next_protocol: report.failed.clone(),
            wait_seconds: 0,
            activate_at_ms: 0,
            in_tunnel_address: state.in_tunnel_address.clone(),
            protocol_port: state.protocol_port,
            client_profile: state.client_profile.clone(),
        };
        return (state, Some(commit));
    }
    if std::env::var("CARDINAL_MOCK_FOLLOW_STARTED")
        .ok()
        .as_deref()
        == Some("1")
    {
        let mut plan = plan.lock().unwrap();
        plan.state.active_protocol = report.started.clone();
        plan.state.phase = "confirming".into();
        plan.state.next_protocol.clear();
        let commit = CommitMsg {
            epoch: report.epoch,
            current_protocol: report.failed.clone(),
            next_protocol: report.started.clone(),
            wait_seconds: 0,
            activate_at_ms: 0,
            in_tunnel_address: plan.state.in_tunnel_address.clone(),
            protocol_port: plan.state.protocol_port,
            client_profile: plan.state.client_profile.clone(),
        };
        return (state, Some(commit));
    }
    (state, None)
}

fn handle(
    mut stream: TcpStream,
    psk: [u8; 32],
    plan: Arc<Mutex<MockPlan>>,
    log: Arc<Mutex<Vec<String>>>,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(15)));
    let (keys, mut frames) = match server_handshake(&mut stream, &psk) {
        Ok(v) => v,
        Err(_) => return,
    };
    mock_log_line(&format!("session {}", mock_via()));
    let mut answered = false;
    loop {
        if answered && hold_silent() {
            // Keep the accepted socket open and stop answering. The client sees
            // an established connection that no longer carries Cardinal frames.
            thread::sleep(Duration::from_secs(30));
            continue;
        }
        let msg = match read_frame(&mut stream, &keys.c2s, &mut frames) {
            Ok(m) => m,
            Err(_) => break,
        };
        match msg {
            Message::GetState { client } => {
                log.lock().unwrap().push(format!("getstate {client}"));
                mock_log_line(&format!("getstate {} {}", mock_via(), client));
                let state = mock_state(&plan);
                if write_frame(&mut stream, &keys.s2c, &mut frames, &Message::State(state)).is_err()
                {
                    break;
                }
                answered = true;
                if std::env::var("CARDINAL_MOCK_DROP").ok().as_deref() == Some("1") {
                    return;
                }
                if let Some(p) = should_propose(&plan, &client) {
                    mock_log_line(&format!("propose {} {}", mock_via(), p.next_protocol));
                    let _ = write_frame(&mut stream, &keys.s2c, &mut frames, &Message::Propose(p));
                }
                if let Ok(protocol) = std::env::var("CARDINAL_MOCK_POLL") {
                    let epoch = plan.lock().unwrap().state.epoch;
                    let _ = write_frame(
                        &mut stream,
                        &keys.s2c,
                        &mut frames,
                        &Message::PollClient(crate::proto::PollClientMsg { epoch, protocol }),
                    );
                }
                if std::env::var("CARDINAL_MOCK_RECOMMIT").ok().as_deref() == Some("1") {
                    let state = mock_state(&plan);
                    let commit = CommitMsg {
                        epoch: state.epoch,
                        current_protocol: state.active_protocol.clone(),
                        next_protocol: state.active_protocol.clone(),
                        wait_seconds: 0,
                        activate_at_ms: 0,
                        in_tunnel_address: state.in_tunnel_address.clone(),
                        protocol_port: state.protocol_port,
                        client_profile: std::env::var("CARDINAL_MOCK_COMMIT_PROFILE")
                            .unwrap_or_else(|_| state.client_profile.clone()),
                    };
                    let _ = write_frame(
                        &mut stream,
                        &keys.s2c,
                        &mut frames,
                        &Message::Commit(commit),
                    );
                }
            }
            Message::Ack { epoch, client } => {
                log.lock().unwrap().push(format!("ack {epoch} {client}"));
                mock_log_line(&format!("ack {} {epoch} {client}", mock_via()));
                let delay = plan.lock().unwrap().commit_delay_ms;
                if let Some(c) = accept_ack(&plan, &client) {
                    if delay > 0 {
                        thread::sleep(Duration::from_millis(delay));
                    }
                    let _ = write_frame(&mut stream, &keys.s2c, &mut frames, &Message::Commit(c));
                }
                if std::env::var("CARDINAL_MOCK_CLOSE_AFTER_ACK")
                    .ok()
                    .as_deref()
                    == Some("1")
                {
                    return;
                }
            }
            Message::ReportFailure(r) => {
                log.lock()
                    .unwrap()
                    .push(format!("failure {} {} {}", r.epoch, r.failed, r.started));
                if let Ok(path) = std::env::var("CARDINAL_MOCK_LOG") {
                    let _ = std::fs::OpenOptions::new()
                        .create(true)
                        .append(true)
                        .open(path)
                        .and_then(|mut f| {
                            writeln!(f, "failure {} {} {}", r.epoch, r.failed, r.started)
                        });
                }
                let (state, commit) = report_reply(&plan, &r);
                let _ = write_frame(&mut stream, &keys.s2c, &mut frames, &Message::State(state));
                if let Some(commit) = commit {
                    let _ = write_frame(
                        &mut stream,
                        &keys.s2c,
                        &mut frames,
                        &Message::Commit(commit),
                    );
                }
            }
            Message::ClientStatus(s) => {
                log.lock().unwrap().push(format!(
                    "clientstatus {} {} {} {}",
                    s.epoch, s.protocol, s.running, s.connected
                ));
                if let Ok(path) = std::env::var("CARDINAL_MOCK_LOG") {
                    let _ = std::fs::OpenOptions::new()
                        .create(true)
                        .append(true)
                        .open(path)
                        .and_then(|mut f| {
                            writeln!(
                                f,
                                "clientstatus {} {} {} {}",
                                s.epoch, s.protocol, s.running, s.connected
                            )
                        });
                }
                let state = mock_state(&plan);
                let _ = write_frame(&mut stream, &keys.s2c, &mut frames, &Message::State(state));
            }
            other => {
                log.lock().unwrap().push(format!("other {other:?}"));
            }
        }
    }
}

pub fn serve_tls(
    bind: &str,
    cert_pem: &str,
    key_pem: &str,
    plan: MockPlan,
    log: Arc<Mutex<Vec<String>>>,
) -> io::Result<()> {
    use rustls::{ServerConfig, ServerConnection, StreamOwned};
    use std::fs::File;
    use std::io::BufReader;

    let mut certs = Vec::new();
    let mut rd = BufReader::new(File::open(cert_pem)?);
    for c in rustls_pemfile::certs(&mut rd) {
        certs.push(c.map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?);
    }
    let mut kr = BufReader::new(File::open(key_pem)?);
    let key = rustls_pemfile::private_key(&mut kr)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "no key"))?;
    let config = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    let config = Arc::new(config);
    let listener = TcpListener::bind(bind)?;
    let psk = crate::proto::derive_psk(&plan.token);
    let plan = Arc::new(Mutex::new(plan));
    for conn in listener.incoming() {
        let tcp = conn?;
        let config = config.clone();
        let plan = plan.clone();
        let log = log.clone();
        thread::spawn(move || {
            let conn = match ServerConnection::new(config) {
                Ok(c) => c,
                Err(_) => return,
            };
            let mut tls = StreamOwned::new(conn, tcp);
            handle_stream(&mut tls, psk, plan, log);
        });
    }
    Ok(())
}

fn handle_stream<S: Read + Write>(
    stream: &mut S,
    psk: [u8; 32],
    plan: Arc<Mutex<MockPlan>>,
    log: Arc<Mutex<Vec<String>>>,
) {
    let (keys, mut frames) = match server_handshake(stream, &psk) {
        Ok(v) => v,
        Err(_) => return,
    };
    mock_log_line(&format!("session {}", mock_via()));
    let mut answered = false;
    loop {
        if answered && hold_silent() {
            thread::sleep(Duration::from_secs(30));
            continue;
        }
        let msg = match read_frame(stream, &keys.c2s, &mut frames) {
            Ok(m) => m,
            Err(_) => break,
        };
        match msg {
            Message::GetState { client } => {
                log.lock().unwrap().push(format!("getstate {client}"));
                mock_log_line(&format!("getstate {} {}", mock_via(), client));
                let state = mock_state(&plan);
                if write_frame(stream, &keys.s2c, &mut frames, &Message::State(state)).is_err() {
                    break;
                }
                answered = true;
                if std::env::var("CARDINAL_MOCK_DROP").ok().as_deref() == Some("1") {
                    return;
                }
                if let Some(p) = should_propose(&plan, &client) {
                    mock_log_line(&format!("propose {} {}", mock_via(), p.next_protocol));
                    let _ = write_frame(stream, &keys.s2c, &mut frames, &Message::Propose(p));
                }
                if let Ok(protocol) = std::env::var("CARDINAL_MOCK_POLL") {
                    let epoch = plan.lock().unwrap().state.epoch;
                    let _ = write_frame(
                        stream,
                        &keys.s2c,
                        &mut frames,
                        &Message::PollClient(crate::proto::PollClientMsg { epoch, protocol }),
                    );
                }
                if std::env::var("CARDINAL_MOCK_RECOMMIT").ok().as_deref() == Some("1") {
                    let state = mock_state(&plan);
                    let commit = CommitMsg {
                        epoch: state.epoch,
                        current_protocol: state.active_protocol.clone(),
                        next_protocol: state.active_protocol.clone(),
                        wait_seconds: 0,
                        activate_at_ms: 0,
                        in_tunnel_address: state.in_tunnel_address.clone(),
                        protocol_port: state.protocol_port,
                        client_profile: std::env::var("CARDINAL_MOCK_COMMIT_PROFILE")
                            .unwrap_or_else(|_| state.client_profile.clone()),
                    };
                    let _ = write_frame(stream, &keys.s2c, &mut frames, &Message::Commit(commit));
                }
            }
            Message::Ack { epoch, client } => {
                log.lock().unwrap().push(format!("ack {epoch} {client}"));
                mock_log_line(&format!("ack {} {epoch} {client}", mock_via()));
                let delay = plan.lock().unwrap().commit_delay_ms;
                if let Some(c) = accept_ack(&plan, &client) {
                    if delay > 0 {
                        thread::sleep(Duration::from_millis(delay));
                    }
                    let _ = write_frame(stream, &keys.s2c, &mut frames, &Message::Commit(c));
                }
                if std::env::var("CARDINAL_MOCK_CLOSE_AFTER_ACK")
                    .ok()
                    .as_deref()
                    == Some("1")
                {
                    return;
                }
            }
            Message::ReportFailure(r) => {
                log.lock()
                    .unwrap()
                    .push(format!("failure {} {} {}", r.epoch, r.failed, r.started));
                if let Ok(path) = std::env::var("CARDINAL_MOCK_LOG") {
                    let _ = std::fs::OpenOptions::new()
                        .create(true)
                        .append(true)
                        .open(path)
                        .and_then(|mut f| {
                            writeln!(f, "failure {} {} {}", r.epoch, r.failed, r.started)
                        });
                }
                let (state, commit) = report_reply(&plan, &r);
                let _ = write_frame(stream, &keys.s2c, &mut frames, &Message::State(state));
                if let Some(commit) = commit {
                    let _ = write_frame(stream, &keys.s2c, &mut frames, &Message::Commit(commit));
                }
            }
            Message::ClientStatus(s) => {
                log.lock().unwrap().push(format!(
                    "clientstatus {} {} {} {}",
                    s.epoch, s.protocol, s.running, s.connected
                ));
                let state = mock_state(&plan);
                let _ = write_frame(stream, &keys.s2c, &mut frames, &Message::State(state));
            }
            other => {
                log.lock().unwrap().push(format!("other {other:?}"));
            }
        }
    }
}

pub fn serve_plain(bind: &str, plan: MockPlan, log: Arc<Mutex<Vec<String>>>) -> io::Result<()> {
    let listener = TcpListener::bind(bind)?;
    let psk = crate::proto::derive_psk(&plan.token);
    let plan = Arc::new(Mutex::new(plan));
    for conn in listener.incoming() {
        let stream = conn?;
        if refuse_after_ack().load(Ordering::SeqCst) {
            continue;
        }
        let plan = plan.clone();
        let log = log.clone();
        thread::spawn(move || handle(stream, psk, plan, log));
    }
    Ok(())
}

pub fn socks_proxy(bind: &str, target: &str) -> io::Result<()> {
    let listener = TcpListener::bind(bind)?;
    let target = target.to_string();
    for conn in listener.incoming() {
        let mut c = conn?;
        let target = target.clone();
        thread::spawn(move || {
            let _ = (|| -> io::Result<()> {
                let mut hdr = [0u8; 2];
                c.read_exact(&mut hdr)?;
                let mut methods = vec![0u8; hdr[1] as usize];
                c.read_exact(&mut methods)?;
                c.write_all(&[0x05, 0x00])?;
                let mut req = [0u8; 4];
                c.read_exact(&mut req)?;
                match req[3] {
                    0x01 => {
                        let mut skip = [0u8; 6];
                        c.read_exact(&mut skip)?;
                    }
                    0x03 => {
                        let mut n = [0u8; 1];
                        c.read_exact(&mut n)?;
                        let mut skip = vec![0u8; n[0] as usize + 2];
                        c.read_exact(&mut skip)?;
                    }
                    _ => return Ok(()),
                }
                let mut upstream = TcpStream::connect(&target)?;
                c.write_all(&[0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0])?;
                let mut c2 = c.try_clone()?;
                let mut u2 = upstream.try_clone()?;
                let client_done = c.try_clone()?;
                let upstream_done = upstream.try_clone()?;
                thread::spawn(move || {
                    let _ = io::copy(&mut c2, &mut u2);
                    let _ = client_done.shutdown(std::net::Shutdown::Both);
                    let _ = upstream_done.shutdown(std::net::Shutdown::Both);
                });
                let _ = io::copy(&mut upstream, &mut c);
                let _ = c.shutdown(std::net::Shutdown::Both);
                let _ = upstream.shutdown(std::net::Shutdown::Both);
                Ok(())
            })();
        });
    }
    Ok(())
}
