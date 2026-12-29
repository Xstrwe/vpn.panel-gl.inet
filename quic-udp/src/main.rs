//! CONNECT-UDP client. The secret is read from the settings file and is never logged.

use bytes::Bytes;
use h3::ext::Protocol;
use quic_udp::{decode_udp_datagram, encode_udp_datagram, Settings};
use quinn::crypto::rustls::QuicClientConfig;
use rustls::{ClientConfig, RootCertStore};
use std::env;
use std::fs;
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::path::PathBuf;
use std::str::FromStr;
use std::sync::Arc;
use std::time::Duration;
use tokio::net::UdpSocket;

struct ReadyGuard(PathBuf);

impl Drop for ReadyGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn fail(message: &str) -> ! {
    eprintln!("quic-udp: {message}");
    std::process::exit(1);
}

fn tls_config() -> Result<ClientConfig, String> {
    let mut roots = RootCertStore::empty();
    roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    // Test builds may add a local root. Release builds use public roots only.
    #[cfg(feature = "test-roots")]
    if let Ok(path) = env::var("QUIC_UDP_TEST_ROOTS") {
        let file = fs::File::open(&path).map_err(|e| format!("test roots: {e}"))?;
        let mut reader = std::io::BufReader::new(file);
        for cert in rustls_pemfile::certs(&mut reader) {
            let cert = cert.map_err(|e| format!("test roots: {e}"))?;
            roots.add(cert).map_err(|e| format!("test roots: {e}"))?;
        }
    }
    let mut tls = ClientConfig::builder_with_provider(Arc::new({
        #[allow(deprecated)]
        rustls::crypto::ring::default_provider()
    }))
    .with_protocol_versions(&[&rustls::version::TLS13])
    .map_err(|e| format!("tls: {e}"))?
    .with_root_certificates(roots)
    .with_no_client_auth();
    tls.alpn_protocols = vec![b"h3".to_vec()];
    tls.enable_early_data = false;
    Ok(tls)
}

fn transport() -> quinn::TransportConfig {
    let mut transport = quinn::TransportConfig::default();
    transport.initial_mtu(1452);
    transport.mtu_discovery_config(Some(quinn::MtuDiscoveryConfig::default()));
    transport.keep_alive_interval(Some(Duration::from_secs(10)));
    transport.datagram_receive_buffer_size(Some(1024 * 1024));
    transport
}

#[tokio::main]
async fn main() {
    let mut args = env::args().skip(1);
    let config_path = match (args.next(), args.next()) {
        (Some(path), None) => PathBuf::from(path),
        _ => fail("usage: quic-udp <settings.json>"),
    };
    if let Err(e) = run(config_path).await {
        fail(&e);
    }
}

async fn run(config_path: PathBuf) -> Result<(), String> {
    let settings = Settings::load(&config_path)?;
    let ready = Settings::ready_path(&config_path);
    let _ = fs::remove_file(&ready);

    let tls = tls_config()?;
    let quic = QuicClientConfig::try_from(tls).map_err(|e| format!("tls: {e}"))?;
    let mut client_config = quinn::ClientConfig::new(Arc::new(quic));
    client_config.transport_config(Arc::new(transport()));

    let mut endpoint = quinn::Endpoint::client(SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0)))
        .map_err(|e| e.to_string())?;
    endpoint.set_default_client_config(client_config);
    let connecting = endpoint
        .connect(settings.server_addr(), &settings.sni)
        .map_err(|e| format!("connect: {e}"))?;
    let connection = tokio::time::timeout(Duration::from_secs(10), connecting)
        .await
        .map_err(|_| "quic handshake timed out".to_string())?
        .map_err(|e| format!("quic handshake: {e}"))?;

    let quic_conn = connection.clone();
    let h3_conn = h3_quinn::Connection::new(connection);
    let (mut driver, mut sender): (
        h3::client::Connection<h3_quinn::Connection, Bytes>,
        h3::client::SendRequest<h3_quinn::OpenStreams, Bytes>,
    ) = h3::client::builder()
        .enable_datagram(true)
        .enable_extended_connect(true)
        .build(h3_conn)
        .await
        .map_err(|e| format!("h3: {e}"))?;
    let driver_task = tokio::spawn(async move {
        let _ = std::future::poll_fn(|cx| driver.poll_close(cx)).await;
    });

    let uri = format!("https://{}{}", settings.sni, settings.connect_path());
    let mut request = http::Request::builder()
        .method(http::Method::CONNECT)
        .uri(uri)
        .header("capsule-protocol", "?1")
        .header("authorization", format!("Bearer {}", settings.secret))
        .body(())
        .map_err(|e| format!("request: {e}"))?;
    request
        .extensions_mut()
        .insert(Protocol::from_str("connect-udp").map_err(|_| "connect-udp protocol".to_string())?);

    let mut stream = tokio::time::timeout(Duration::from_secs(10), sender.send_request(request))
        .await
        .map_err(|_| "connect-udp request timed out".to_string())?
        .map_err(|e| format!("connect-udp request: {e}"))?;
    let response = tokio::time::timeout(Duration::from_secs(10), stream.recv_response())
        .await
        .map_err(|_| "connect-udp response timed out".to_string())?
        .map_err(|e| format!("connect-udp response: {e}"))?;
    if response.status() != http::StatusCode::OK {
        return Err(format!("connect-udp status {}", response.status().as_u16()));
    }
    let stream_id = stream.id().into_inner();

    let local = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, settings.local_port));
    let udp = UdpSocket::bind(local)
        .await
        .map_err(|e| format!("local udp: {e}"))?;

    fs::write(&ready, b"ready\n").map_err(|e| format!("readiness file: {e}"))?;
    let _ready = ReadyGuard(ready);

    let mut latest: Option<SocketAddr> = None;
    let mut buf = vec![0u8; 65535];
    let mut interrupt = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt())
        .map_err(|e| format!("signal: {e}"))?;
    let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .map_err(|e| format!("signal: {e}"))?;

    loop {
        tokio::select! {
            _ = interrupt.recv() => {
                quic_conn.close(0u32.into(), b"stop");
                driver_task.abort();
                return Ok(());
            }
            _ = terminate.recv() => {
                quic_conn.close(0u32.into(), b"stop");
                driver_task.abort();
                return Ok(());
            }
            closed = quic_conn.closed() => {
                let _ = closed;
                driver_task.abort();
                return Err("quic connection ended".into());
            }
            ended = stream.recv_data() => {
                match ended {
                    Ok(Some(_)) => {}
                    Ok(None) | Err(_) => {
                        driver_task.abort();
                        return Err("connect-udp stream ended".into());
                    }
                }
            }
            incoming = quic_conn.read_datagram() => {
                let datagram = incoming.map_err(|_| "quic connection ended".to_string())?;
                let Some(parsed) = decode_udp_datagram(&datagram) else { continue };
                if parsed.stream_id != stream_id || parsed.context_id != 0 {
                    continue;
                }
                if let Some(peer) = latest {
                    let _ = udp.send_to(parsed.payload, peer).await;
                }
            }
            received = udp.recv_from(&mut buf) => {
                let (n, from) = received.map_err(|e| format!("local udp: {e}"))?;
                if !from.ip().is_loopback() {
                    continue;
                }
                latest = Some(from);
                let encoded = encode_udp_datagram(stream_id, &buf[..n]);
                let limit = quic_conn.max_datagram_size().unwrap_or(0);
                if encoded.len() > limit {
                    continue;
                }
                if quic_conn.send_datagram(Bytes::from(encoded)).is_err() {
                    continue;
                }
            }
        }
    }
}
