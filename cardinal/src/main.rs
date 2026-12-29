mod client;
mod config;
mod mock;
mod profile;
mod proto;

use crate::proto::{CommitMsg, ProposeMsg, StateMsg};
use std::env;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

fn usage() -> ! {
    eprintln!("usage: cardinal-sync poll|peek|daemon|reset|mock-server");
    std::process::exit(1);
}

fn main() {
    let cmd = env::args().nth(1).unwrap_or_default();
    let code = match cmd.as_str() {
        "peek" => client::peek_or_poll(Duration::from_secs(3), false),
        "poll" => client::peek_or_poll(Duration::from_secs(8), true),
        "reset" => client::reset(),
        "daemon" => client::daemon(),
        "mock-server" => {
            let bind = env::var("CARDINAL_MOCK_BIND").unwrap_or_else(|_| "127.0.0.1:17892".into());
            let token =
                env::var("CARDINAL_MOCK_TOKEN").unwrap_or_else(|_| "test-token-not-real".into());
            let wait: u16 = env::var("CARDINAL_MOCK_WAIT")
                .ok()
                .and_then(|v| v.parse().ok())
                .unwrap_or(1);
            let epoch: u64 = env::var("CARDINAL_MOCK_EPOCH")
                .ok()
                .and_then(|v| v.parse().ok())
                .unwrap_or(1);
            let active = env::var("CARDINAL_MOCK_ACTIVE").unwrap_or_else(|_| "naive".into());
            let next = env::var("CARDINAL_MOCK_NEXT").unwrap_or_default();
            let phase = env::var("CARDINAL_MOCK_PHASE").unwrap_or_else(|_| {
                if next.is_empty() {
                    "idle".into()
                } else {
                    "proposing".into()
                }
            });
            let plan = mock::MockPlan {
                token,
                state: StateMsg {
                    epoch,
                    phase: phase.clone(),
                    active_protocol: active.clone(),
                    next_protocol: next.clone(),
                    wait_seconds: wait,
                    deadline_ms: 0,
                    activate_at_ms: env::var("CARDINAL_MOCK_ACTIVATE_AT_MS")
                        .ok()
                        .and_then(|v| v.parse().ok())
                        .unwrap_or(0),
                    in_tunnel_address: env::var("CARDINAL_MOCK_INTUNNEL").unwrap_or_default(),
                    protocol_port: env::var("CARDINAL_MOCK_PORT")
                        .ok()
                        .and_then(|v| v.parse().ok())
                        .unwrap_or(0),
                    client_profile: env::var("CARDINAL_MOCK_PROFILE").unwrap_or_default(),
                },
                propose: if next.is_empty() {
                    None
                } else {
                    Some(ProposeMsg {
                        epoch,
                        current_protocol: active.clone(),
                        next_protocol: next.clone(),
                        wait_seconds: wait,
                        deadline_ms: 0,
                        in_tunnel_address: env::var("CARDINAL_MOCK_INTUNNEL").unwrap_or_default(),
                        protocol_port: env::var("CARDINAL_MOCK_PORT")
                            .ok()
                            .and_then(|v| v.parse().ok())
                            .unwrap_or(0),
                        client_profile: env::var("CARDINAL_MOCK_PROFILE").unwrap_or_default(),
                    })
                },
                commit: if next.is_empty()
                    || env::var("CARDINAL_MOCK_NO_COMMIT").ok().as_deref() == Some("1")
                {
                    None
                } else {
                    Some(CommitMsg {
                        epoch,
                        current_protocol: active,
                        next_protocol: next,
                        wait_seconds: 0,
                        activate_at_ms: 0,
                        in_tunnel_address: env::var("CARDINAL_MOCK_INTUNNEL").unwrap_or_default(),
                        protocol_port: env::var("CARDINAL_MOCK_PORT")
                            .ok()
                            .and_then(|v| v.parse().ok())
                            .unwrap_or(0),
                        client_profile: env::var("CARDINAL_MOCK_COMMIT_PROFILE")
                            .or_else(|_| env::var("CARDINAL_MOCK_PROFILE"))
                            .unwrap_or_default(),
                    })
                },
                commit_delay_ms: 50,
                acked: std::collections::HashSet::new(),
            };
            if let Ok(socks) = env::var("CARDINAL_MOCK_SOCKS") {
                let target = bind.clone();
                thread::spawn(move || {
                    let _ = mock::socks_proxy(&socks, &target);
                });
                thread::sleep(Duration::from_millis(50));
            }
            let log = Arc::new(Mutex::new(Vec::new()));
            let result = if env::var("CARDINAL_MOCK_TLS").ok().as_deref() == Some("1") {
                let cert = env::var("CARDINAL_MOCK_CERT").unwrap_or_default();
                let key = env::var("CARDINAL_MOCK_KEY").unwrap_or_default();
                mock::serve_tls(&bind, &cert, &key, plan, log)
            } else {
                mock::serve_plain(&bind, plan, log)
            };
            if let Err(e) = result {
                eprintln!("mock-server: {e}");
                std::process::exit(1);
            }
            0
        }
        _ => usage(),
    };
    std::process::exit(code);
}
