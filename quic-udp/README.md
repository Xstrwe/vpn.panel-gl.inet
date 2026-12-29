# quic-udp

CONNECT-UDP client for carrying WireGuard over QUIC. `wireguard-client` starts it when the saved profile contains the QUIC comment lines. `vpn.sh` and the panel are otherwise unchanged.

## Settings

The only argument is a JSON file with mode `600`:

```json
{
  "server": "203.0.113.10:443",
  "sni": "vpn.example",
  "wireguard_port": 51820,
  "local_port": 51821,
  "secret": "replace-me"
}
```

- `server`: proxy IP and UDP port.
- `sni`: TLS server name. The certificate is verified against this name with the public WebPKI roots.
- `wireguard_port`: UDP port placed in the CONNECT-UDP path.
- `local_port`: UDP port bound on `127.0.0.1` for the local WireGuard socket.
- `secret`: bearer token. It is never read from the command line and never logged.

```sh
quic-udp /etc/quic-udp.json
```

When the proxy returns status 200, the client writes `/etc/quic-udp.json.ready`. That file is removed when the client exits. The client exits nonzero if the QUIC connection or the CONNECT-UDP stream ends.

## HTTP/3 request

The session uses TLS 1.3 and ALPN `h3`. QUIC starts with `initial_mtu` 1452, MTU discovery enabled, and a keep-alive interval of 10 seconds. HTTP/3 datagrams are enabled.

The client sends one extended CONNECT request and keeps that stream open:

| Field | Value |
| --- | --- |
| `:method` | `CONNECT` |
| `:protocol` | `connect-udp` |
| `:scheme` | `https` |
| `:authority` | the configured SNI |
| `:path` | `/.well-known/masque/udp/127.0.0.1/<wireguard_port>/` |
| `capsule-protocol` | `?1` |
| `authorization` | `Bearer <secret>` |

Only status 200 is accepted.

## Datagrams

Each QUIC datagram is:

1. Quarter Stream ID as a QUIC variable-length integer (`stream id / 4`)
2. Context ID `0` as a QUIC variable-length integer
3. The raw UDP payload

Datagrams with any other context ID are dropped. A datagram larger than the current QUIC datagram limit is dropped.

## Local UDP

The client binds `127.0.0.1:<local_port>`. It accepts datagrams only from loopback addresses and remembers the latest sender. Replies from the proxy are sent to that sender, so a restarted WireGuard interface can use a new source port.

## WireGuard profile

The server may export these comment lines in the WireGuard profile. `vpn.sh` stores that profile unchanged in `wg.conf`:

```
# Andromeda-QUIC-Port = 443
# Andromeda-QUIC-SNI = vpn.example
# Andromeda-QUIC-Secret = replace-me
```

If none of those lines are present, WireGuard starts as before. If any line is present, all three must be valid or startup fails. `wireguard-client` then resolves the first peer, writes a mode-600 settings file under `/tmp`, and starts `/etc/init.d/wg-quic`. That procd service runs `quic-udp` with the settings file, respawns it forever after about 3 seconds, and sends stderr to syslog. It is not enabled at boot. `wireguard-client` waits up to 25 seconds for the readiness file, points that peer at `127.0.0.1:39281`, and caps the interface MTU at 1280. Stop waits until the `quic-udp` process is gone and the local port is free, then removes the settings and readiness files. The saved profile, `wg.json`, and `wg.server_ip` keep the real server address.

## Test trust anchor

A build with the `test-roots` feature may set `QUIC_UDP_TEST_ROOTS` to a PEM file of extra roots. The host integration test uses it for its local certificate. Release builds omit that feature and use only the public roots.
