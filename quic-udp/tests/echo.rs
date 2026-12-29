use std::fs;
use std::net::UdpSocket;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

fn bin(name: &str) -> PathBuf {
    let mut path = PathBuf::from(env!("CARGO_BIN_EXE_quic-udp"));
    path.set_file_name(name);
    path
}

#[test]
fn echoes_a_1312_byte_payload_through_connect_udp() {
    let dir = std::env::temp_dir().join(format!("quic-udp-test-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();

    let cert = rcgen::generate_simple_self_signed(vec!["masque.test".into()]).unwrap();
    let cert_path = dir.join("cert.pem");
    let key_path = dir.join("key.pem");
    fs::write(&cert_path, cert.cert.pem()).unwrap();
    fs::write(&key_path, cert.key_pair.serialize_pem()).unwrap();

    let server_port = free_udp_port();
    let local_port = free_udp_port();
    let config = dir.join("settings.json");
    let secret = "test-secret-not-for-logs";
    fs::write(
        &config,
        format!(
            "{{\"server\":\"127.0.0.1:{server_port}\",\"sni\":\"masque.test\",\"wireguard_port\":51820,\"local_port\":{local_port},\"secret\":\"{secret}\"}}\n"
        ),
    )
    .unwrap();
    fs::set_permissions(&config, fs::Permissions::from_mode(0o600)).unwrap();

    let mut server = Command::new(bin("quic-udp-test-server"))
        .arg(&config)
        .arg(&cert_path)
        .arg(&key_path)
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .expect("start test server");
    wait_listening(&mut server);

    let mut client = Command::new(bin("quic-udp"))
        .arg(&config)
        .env("QUIC_UDP_TEST_ROOTS", &cert_path)
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("start client");

    let ready = dir.join("settings.json.ready");
    let deadline = Instant::now() + Duration::from_secs(8);
    while !ready.exists() {
        if Instant::now() > deadline {
            let _ = client.kill();
            let _ = server.kill();
            panic!("client did not become ready");
        }
        if let Ok(Some(status)) = client.try_wait() {
            let _ = server.kill();
            panic!("client exited before ready: {status}");
        }
        thread::sleep(Duration::from_millis(50));
    }

    let sock = UdpSocket::bind("127.0.0.1:0").unwrap();
    sock.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
    let payload = vec![0x5a; 1312];
    sock.send_to(&payload, ("127.0.0.1", local_port)).unwrap();
    let mut buf = vec![0u8; 2048];
    let (n, _) = sock.recv_from(&mut buf).expect("echo");
    assert_eq!(&buf[..n], payload.as_slice());

    let _ = Command::new("kill").arg(server.id().to_string()).status();
    let _ = server.wait();
    let deadline = Instant::now() + Duration::from_secs(5);
    let status = loop {
        if let Some(status) = client.try_wait().unwrap() {
            break status;
        }
        if Instant::now() > deadline {
            let _ = client.kill();
            panic!("client did not exit after the server stopped");
        }
        thread::sleep(Duration::from_millis(50));
    };
    assert!(
        !status.success(),
        "client must exit nonzero when the session ends"
    );
    assert!(!ready.exists(), "readiness file must be removed on exit");

    let stderr = client.stderr.take().map(|mut s| {
        let mut text = String::new();
        use std::io::Read;
        let _ = s.read_to_string(&mut text);
        text
    });
    if let Some(text) = stderr {
        assert!(!text.contains(secret), "secret leaked to client stderr");
    }
    let _ = fs::remove_dir_all(&dir);
}

fn free_udp_port() -> u16 {
    UdpSocket::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn wait_listening(server: &mut std::process::Child) {
    use std::io::{BufRead, BufReader};
    let stdout = server.stdout.take().unwrap();
    let mut lines = BufReader::new(stdout).lines();
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if let Some(Ok(line)) = lines.next() {
            if line.contains("listening") {
                return;
            }
        }
    }
    let _ = server.kill();
    panic!("test server did not start");
}
