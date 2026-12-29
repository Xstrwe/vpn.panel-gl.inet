//! Minimal HTTP/3 CONNECT-UDP echo server for the host integration test.
//! It checks the request format and echoes context-0 datagrams.

use bytes::{Buf, Bytes};
use quic_udp::{decode_udp_datagram, encode_udp_datagram, Settings};
use quinn::crypto::rustls::QuicServerConfig;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::ServerConfig;
use std::env;
use std::fs::File;
use std::io::BufReader;
use std::path::PathBuf;
use std::sync::Arc;

fn fail(message: &str) -> ! {
    eprintln!("quic-udp-test-server: {message}");
    std::process::exit(1);
}

fn load_certs(path: &PathBuf) -> Vec<CertificateDer<'static>> {
    let mut reader = BufReader::new(File::open(path).expect("cert"));
    rustls_pemfile::certs(&mut reader)
        .map(|c| c.expect("cert pem"))
        .collect()
}

fn load_key(path: &PathBuf) -> PrivateKeyDer<'static> {
    let mut reader = BufReader::new(File::open(path).expect("key"));
    rustls_pemfile::private_key(&mut reader)
        .expect("key pem")
        .expect("private key")
}

#[tokio::main]
async fn main() {
    let mut args = env::args().skip(1);
    let (Some(config), Some(cert), Some(key), None) =
        (args.next(), args.next(), args.next(), args.next())
    else {
        fail("usage: quic-udp-test-server <settings.json> <cert.pem> <key.pem>");
    };
    let settings = Settings::load(PathBuf::from(config).as_path()).unwrap_or_else(|e| fail(&e));
    let mut tls = ServerConfig::builder_with_provider(Arc::new({
        #[allow(deprecated)]
        rustls::crypto::ring::default_provider()
    }))
    .with_protocol_versions(&[&rustls::version::TLS13])
    .unwrap_or_else(|e| fail(&format!("tls: {e}")))
    .with_no_client_auth()
    .with_single_cert(
        load_certs(&PathBuf::from(cert)),
        load_key(&PathBuf::from(key)),
    )
    .unwrap_or_else(|e| fail(&format!("tls: {e}")));
    tls.alpn_protocols = vec![b"h3".to_vec()];
    let mut transport = quinn::TransportConfig::default();
    transport.initial_mtu(1452);
    transport.datagram_receive_buffer_size(Some(1024 * 1024));
    let mut server = quinn::ServerConfig::with_crypto(Arc::new(
        QuicServerConfig::try_from(tls).unwrap_or_else(|e| fail(&format!("quic tls: {e}"))),
    ));
    server.transport_config(Arc::new(transport));
    let endpoint = quinn::Endpoint::server(server, settings.server_addr())
        .unwrap_or_else(|e| fail(&format!("bind: {e}")));
    println!("listening");

    let shutdown = endpoint.clone();
    tokio::spawn(async move {
        let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            .expect("signal");
        tokio::select! {
            _ = term.recv() => {}
            _ = tokio::signal::ctrl_c() => {}
        }
        shutdown.close(0u32.into(), b"stop");
    });

    while let Some(incoming) = endpoint.accept().await {
        let settings_sni = settings.sni.clone();
        let settings_secret = settings.secret.clone();
        let path = settings.connect_path();
        tokio::spawn(async move {
            let Ok(connection) = incoming.await else {
                return;
            };
            if let Err(err) = serve(connection, &settings_sni, &settings_secret, &path).await {
                eprintln!("quic-udp-test-server: {err}");
            }
        });
    }
}

async fn serve(
    connection: quinn::Connection,
    sni: &str,
    secret: &str,
    path: &str,
) -> Result<(), String> {
    let quic = connection.clone();
    let h3_conn = h3_quinn::Connection::new(connection);
    let mut h3: h3::server::Connection<h3_quinn::Connection, Bytes> = h3::server::builder()
        .enable_datagram(true)
        .enable_extended_connect(true)
        .build(h3_conn)
        .await
        .map_err(|e| format!("h3: {e}"))?;

    let resolver = h3
        .accept()
        .await
        .map_err(|e| format!("accept: {e}"))?
        .ok_or_else(|| "no request".to_string())?;
    let (request, mut stream) = resolver
        .resolve_request()
        .await
        .map_err(|e| format!("request: {e}"))?;

    let protocol = request
        .extensions()
        .get::<h3::ext::Protocol>()
        .map(|p| p.as_str().to_string())
        .unwrap_or_default();
    let capsule = request
        .headers()
        .get("capsule-protocol")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let auth = request
        .headers()
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let expect_auth = format!("Bearer {secret}");
    if request.method() != http::Method::CONNECT
        || protocol != "connect-udp"
        || request.uri().scheme_str() != Some("https")
        || request.uri().authority().map(|a| a.as_str()) != Some(sni)
        || request.uri().path() != path
        || capsule != "?1"
        || auth != expect_auth
    {
        let response = http::Response::builder().status(400).body(()).unwrap();
        let _ = stream.send_response(response).await;
        return Err("request format rejected".into());
    }

    let response = http::Response::builder()
        .status(200)
        .header("capsule-protocol", "?1")
        .body(())
        .unwrap();
    stream
        .send_response(response)
        .await
        .map_err(|e| format!("response: {e}"))?;
    let stream_id = stream.id().into_inner();

    loop {
        tokio::select! {
            datagram = quic.read_datagram() => {
                let datagram = datagram.map_err(|e| format!("datagram: {e}"))?;
                let Some(parsed) = decode_udp_datagram(&datagram) else { continue };
                if parsed.stream_id != stream_id || parsed.context_id != 0 {
                    continue;
                }
                let encoded = encode_udp_datagram(stream_id, parsed.payload);
                let _ = quic.send_datagram(Bytes::from(encoded));
            }
            ended = stream.recv_data() => {
                let _ = ended.map(|chunk| chunk.map(|b| b.remaining()));
                return Err("stream ended".into());
            }
        }
    }
}
