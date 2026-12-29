#!/bin/sh
# Protocol Cardinal v2: handshake, frames, two-phase switch, tunnel and TLS fallback.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
BIN=${CARDINAL_SYNC_BIN:-$ROOT/cardinal/target/release/cardinal-sync}
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

if [ ! -x "$BIN" ]; then
	( cd "$ROOT/cardinal" && cargo build --release ) || {
		echo "FAIL - could not build cardinal-sync" >&2
		exit 1
	}
fi

( cd "$ROOT/cardinal" && cargo test --offline --quiet ) || {
	echo "FAIL - cardinal unit tests" >&2
	exit 1
}
ok "Cardinal unit tests cover PSK, handshake MAC, and ChaCha20-Poly1305 frames"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"; [ -n "${MOCK_PID:-}" ] && kill "$MOCK_PID" 2>/dev/null; [ -n "${TLS_PID:-}" ] && kill "$TLS_PID" 2>/dev/null; true' EXIT

D=$TMP/etc/xray
NAD=$TMP/etc/naive
HYD=$TMP/etc/hysteria
OCD=$TMP/etc/openconnect
mkdir -p "$D" "$NAD" "$HYD" "$OCD"
echo naive > "$D/proto"
rm -f "$D/cardinal.released"
echo '{}' > "$D/config.json"
printf 'vless://00000000-0000-0000-0000-000000000000@192.0.2.10:443\n' > "$D/link.txt"
echo 'server: hy.example' > "$HYD/client.yaml"
echo '{"listen":["socks://127.0.0.1:10828"]}' > "$NAD/config.json"
echo '{"server":"oc.example"}' > "$OCD/config.json"
echo '{"protocol":"wireguard","settings":{"peers":[{"endpoint":"192.0.2.40:51820"}]}}' > "$D/wg.json"

cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo naive)
case "\$1" in
  status)
    echo running=1
    echo hysteria=0
    echo naive=1
    echo openconnect=0
    echo inst_xray=1
    echo inst_hysteria=1
    echo inst_naive=1
    echo inst_openconnect=1
    echo inst_wireguard=1
    echo oc_conf=1
    echo wg_conf=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) echo ok ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
  proto)
    echo "\$2" > "\$D/proto"
    echo switched "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"

CONF=$TMP/vps-sync.conf
STATUS=$TMP/status.json
TOKEN=test-token-not-real
PORT=$(python3 - <<'PY'
import socket
s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()
PY
)
SOCKS=$(python3 - <<'PY'
import socket
s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()
PY
)
FALL=$(python3 - <<'PY'
import socket
s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()
PY
)

cat > "$CONF" <<EOF
ENABLED=1
BASE_URL="https://cardinal.test"
TOKEN="$TOKEN"
INTERVAL_SEC=60
RESOLVE_IP="127.0.0.1"
CARDINAL_FALLBACK_PORT=$FALL
CARDINAL_TUNNEL_PORT=$PORT
EOF
chmod 600 "$CONF"

export VPS_SYNC_CONF=$CONF
export VPS_SYNC_STATUS=$STATUS
export VPS_SYNC_VPN_SH=$TMP/vpn.sh
export VLESS_PANEL_DIR=$D
export VLESS_NAIVE_DIR=$NAD
export VLESS_HYSTERIA_DIR=$HYD
export VLESS_OC_DIR=$OCD
export VPS_SYNC_ATTEMPT_PAUSE=0
export CARDINAL_SOCKS=127.0.0.1:$SOCKS
export CARDINAL_NAIVE_SOCKS=127.0.0.1:$SOCKS
export CARDINAL_HY2_SOCKS=127.0.0.1:$SOCKS
export CARDINAL_DIRECT_TUNNEL=1
export CARDINAL_TLS_INSECURE=1
export CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT
export CARDINAL_MOCK_STATE=$TMP/mock-active
openssl req -x509 -newkey rsa:2048 -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -days 1 -nodes \
	-subj "/CN=cardinal.test" >/dev/null 2>&1

# --- in-tunnel GetState ---
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_EPOCH=4 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock.log" 2>&1 &
MOCK_PID=$!
i=0
while [ $i -lt 50 ]; do
	python3 - "$PORT" "$SOCKS" <<'PY' && break
import socket,sys
for p in sys.argv[1:]:
    s=socket.socket(); s.settimeout(0.2)
    try:
        s.connect(("127.0.0.1", int(p))); s.close()
    except Exception:
        raise SystemExit(1)
PY
	i=$((i+1)); sleep 0.1
done

"$BIN" daemon >"$TMP/daemon-peek.log" 2>&1 &
DAEMON_PID=$!
sleep 0.4
"$BIN" peek >/dev/null 2>&1
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if [ "$(sed -n 's/.*"epoch":\([0-9]*\).*/\1/p' "$STATUS")" = 4 ] \
   && grep -q '"remote_protocol":"naive"' "$STATUS" \
   && grep -q '"via":"tunnel"' "$STATUS" \
   && grep -q '"ok":true' "$STATUS"; then
	ok "in-tunnel Cardinal GetState updates epoch and remote protocol"
else
	bad "tunnel peek: $(cat "$STATUS" 2>/dev/null) mock=$(cat "$TMP/mock.log")"
fi

kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.2

# --- ProposeSwitch releases, acks, and starts the next protocol ---
: > "$TMP/vpn.log"
echo naive > "$D/proto"
rm -f "$D/cardinal.released"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_NEXT=vless CARDINAL_MOCK_EPOCH=5 CARDINAL_MOCK_WAIT=2 \
CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
start=$(date +%s)
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_NEXT=vless CARDINAL_MOCK_EPOCH=5 \
	"$BIN" mock-server >"$TMP/tls-switch.log" 2>&1 &
TLS_PID=$!
sleep 0.2
"$BIN" daemon >"$TMP/daemon-switch.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '^switched vless' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
kill "$TLS_PID" 2>/dev/null || true
wait "$TLS_PID" 2>/dev/null || true
TLS_PID=
end=$(date +%s)
elapsed=$((end-start))
if [ "$(cat "$D/proto")" = vless ] \
   && grep -q '^release' "$TMP/vpn.log" \
   && grep -q '^switched vless' "$TMP/vpn.log"; then
	ok "ProposeSwitch releases the current service and starts the next protocol"
else
	bad "commit wait: elapsed=$elapsed proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS")"
fi
# The switch must not happen before the wait. Re-run with a marker file written by a watcher.
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

# --- a normal switch acks in-tunnel, reconnects in-tunnel, and opens no fallback ---
: > "$TMP/vpn.log"
: > "$TMP/mock-switch-order.log"
: > "$TMP/tls-switch-order.log"
echo naive > "$D/proto"
rm -f "$D/cardinal.released" "$CARDINAL_MOCK_STATE" "$D/cardinal-intunnel"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
order="$TMP/mock-switch-order.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo naive)
case "\$1" in
  status)
    echo running=1
    echo naive=1
    echo inst_xray=1
    echo inst_naive=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) echo ok ;;
  release) echo release >> "\$log"; echo release >> "\$order" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    echo switched "\$2" >> "\$order"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_LOG=$TMP/mock-switch-order.log CARDINAL_MOCK_BIND=127.0.0.1:$PORT \
CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive CARDINAL_MOCK_NEXT=vless \
CARDINAL_MOCK_EPOCH=5 CARDINAL_MOCK_WAIT=2 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/mock-switch-order.err" 2>&1 &
MOCK_PID=$!
CARDINAL_MOCK_LOG=$TMP/tls-switch-order.log CARDINAL_MOCK_TLS=1 \
CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_NEXT=vless CARDINAL_MOCK_EPOCH=5 CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/tls-switch-order.err" 2>&1 &
TLS_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-switch-order.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '^switched vless' "$TMP/vpn.log" && grep -q '^getstate tunnel ' "$TMP/mock-switch-order.log" && break
	i=$((i+1)); sleep 0.2
done
sleep 0.4
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
ack_line=$(grep -n '^ack tunnel ' "$TMP/mock-switch-order.log" | head -1 | cut -d: -f1)
release_line=$(grep -n '^release$' "$TMP/mock-switch-order.log" | head -1 | cut -d: -f1)
switch_line=$(grep -n '^switched vless$' "$TMP/mock-switch-order.log" | head -1 | cut -d: -f1)
confirm_line=$(awk -v s="$switch_line" 'NR>s && /^getstate tunnel / { print NR; exit }' "$TMP/mock-switch-order.log")
sessions=$(grep -c '^session tunnel$' "$TMP/mock-switch-order.log" || true)
if [ -n "$ack_line" ] && [ -n "$release_line" ] && [ -n "$switch_line" ] && [ -n "$confirm_line" ] \
   && [ "$ack_line" -lt "$release_line" ] && [ "$release_line" -lt "$switch_line" ] \
   && [ "$switch_line" -lt "$confirm_line" ] && [ "$sessions" -ge 2 ] \
   && [ ! -s "$TMP/tls-switch-order.log" ] && [ "$(cat "$D/proto")" = vless ]; then
	ok "a normal switch acks in-tunnel before release, reconnects in-tunnel, and opens no fallback"
else
	bad "in-tunnel switch: order=$ack_line/$release_line/$switch_line/$confirm_line sessions=$sessions tunnel=$(tr '\n' ';' < "$TMP/mock-switch-order.log") fallback=$(tr '\n' ';' < "$TMP/tls-switch-order.log") log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$TLS_PID" "$MOCK_PID" 2>/dev/null || true
TLS_PID=
MOCK_PID=
sleep 0.2
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo naive)
case "\$1" in
  status)
    echo running=1
    echo hysteria=0
    echo naive=1
    echo openconnect=0
    echo inst_xray=1
    echo inst_hysteria=1
    echo inst_naive=1
    echo inst_openconnect=1
    echo inst_wireguard=1
    echo oc_conf=1
    echo wg_conf=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) echo ok ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
  proto)
    echo "\$2" > "\$D/proto"
    echo switched "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"

# --- a closed tunnel after ack still releases and starts the next protocol ---
: > "$TMP/vpn.log"
echo naive > "$D/proto"
rm -f "$D/cardinal.released" "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_CLOSE_AFTER_ACK=1 CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=naive CARDINAL_MOCK_NEXT=vless CARDINAL_MOCK_EPOCH=51 \
CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/mock-close-ack.err" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-close-ack.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '^switched vless' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^release' "$TMP/vpn.log" && grep -q '^switched vless' "$TMP/vpn.log" \
   && [ "$(cat "$D/proto")" = vless ]; then
	ok "a closed tunnel after ack still releases and starts the next protocol"
else
	bad "close after ack: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.2

# --- a failed in-tunnel reconnect waits on fallback while the switch is still open ---
: > "$TMP/vpn.log"
: > "$TMP/mock-wait-switch.log"
echo vless > "$D/proto"
rm -f "$D/cardinal.released" "$CARDINAL_MOCK_STATE"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo vless)
case "\$1" in
  status) echo inst_xray=1; echo inst_hysteria=1; echo inst_naive=1; echo active_up=1; echo proto=\$proto ;;
  health) echo ok ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
  cardinal-launch) echo launch "\$2" >> "\$log" ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_NO_COMMIT=1 CARDINAL_MOCK_REFUSE_AFTER_ACK=1 CARDINAL_MOCK_LOG=$TMP/mock-wait-switch.log \
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=vless \
CARDINAL_MOCK_NEXT=hysteria2 CARDINAL_MOCK_EPOCH=52 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/mock-wait-switch.err" 2>&1 &
MOCK_PID=$!
CARDINAL_MOCK_NO_COMMIT=1 CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" \
CARDINAL_MOCK_KEY="$TMP/key.pem" CARDINAL_MOCK_LOG=$TMP/mock-wait-switch.log \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=vless \
CARDINAL_MOCK_NEXT=hysteria2 CARDINAL_MOCK_EPOCH=52 CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/tls-wait-switch.err" 2>&1 &
TLS_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-wait-switch.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '^session fallback$' "$TMP/mock-wait-switch.log" && break
	i=$((i+1)); sleep 0.2
done
sleep 0.6
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^switched hy2' "$TMP/vpn.log" && grep -q '^session fallback$' "$TMP/mock-wait-switch.log" \
   && ! grep -q '^failure ' "$TMP/mock-wait-switch.log" && ! grep -q '^launch ' "$TMP/vpn.log"; then
	ok "a failed reconnect stays on fallback while Cardinal is still proposing"
else
	bad "wait switch: log=$(tr '\n' ';' < "$TMP/vpn.log") mock=$(tr '\n' ';' < "$TMP/mock-wait-switch.log")"
fi
kill "$TLS_PID" "$MOCK_PID" 2>/dev/null || true
TLS_PID=
MOCK_PID=
sleep 0.2

# --- a failed reconnect starts the failure cycle only after the switch is committed ---
: > "$TMP/vpn.log"
: > "$TMP/mock-commit-fail.log"
echo vless > "$D/proto"
rm -f "$D/cardinal.released" "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_REFUSE_AFTER_ACK=1 CARDINAL_MOCK_LOG=$TMP/mock-commit-fail.log \
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=vless \
CARDINAL_MOCK_NEXT=hysteria2 CARDINAL_MOCK_EPOCH=53 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/mock-commit-fail.err" 2>&1 &
MOCK_PID=$!
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_LOG=$TMP/mock-commit-fail.log CARDINAL_MOCK_BIND=127.0.0.1:$FALL \
CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 CARDINAL_MOCK_EPOCH=53 \
CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/tls-commit-fail.err" 2>&1 &
TLS_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-commit-fail.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '^failure ' "$TMP/mock-commit-fail.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^failure 53 hysteria2 ' "$TMP/mock-commit-fail.log" && grep -q '^launch ' "$TMP/vpn.log"; then
	ok "a failed reconnect starts the failure cycle after Cardinal committed the switch"
else
	bad "commit fail: log=$(tr '\n' ';' < "$TMP/vpn.log") mock=$(tr '\n' ';' < "$TMP/mock-commit-fail.log")"
fi
kill "$TLS_PID" "$MOCK_PID" 2>/dev/null || true
TLS_PID=
MOCK_PID=
sleep 0.2

# --- a cancelled switch restores the previous protocol ---
: > "$TMP/vpn.log"
echo vless > "$D/proto"
rm -f "$D/cardinal.released" "$CARDINAL_MOCK_STATE"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo vless)
case "\$1" in
  status) echo inst_xray=1; echo inst_hysteria=1; echo inst_naive=1; echo active_up=1; echo proto=\$proto ;;
  health) echo ok ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
  cardinal-launch) echo launch "\$2" >> "\$log" ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_NO_COMMIT=1 CARDINAL_MOCK_REFUSE_AFTER_ACK=1 \
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=vless \
CARDINAL_MOCK_NEXT=hysteria2 CARDINAL_MOCK_EPOCH=55 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/mock-cancel.err" 2>&1 &
MOCK_PID=$!
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=vless \
CARDINAL_MOCK_EPOCH=55 CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/tls-cancel.err" 2>&1 &
TLS_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-cancel.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '^switched vless' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^switched hy2' "$TMP/vpn.log" && grep -q '^switched vless' "$TMP/vpn.log" \
   && [ "$(cat "$D/proto")" = vless ] && ! grep -q '^launch ' "$TMP/vpn.log"; then
	ok "a cancelled switch restores the previous protocol"
else
	bad "cancel restore: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$TLS_PID" "$MOCK_PID" 2>/dev/null || true
TLS_PID=
MOCK_PID=
sleep 0.2

# --- a failed restore after a cancelled switch starts the failure cycle ---
: > "$TMP/vpn.log"
: > "$TMP/mock-cancel-fail.log"
echo vless > "$D/proto"
rm -f "$D/cardinal.released" "$CARDINAL_MOCK_STATE"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo vless)
case "\$1" in
  status) echo inst_xray=1; echo inst_hysteria=1; echo inst_naive=1; echo active_up=1; echo proto=\$proto ;;
  health) [ "\$proto" = hy2 ] && echo ok || echo fail ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    if [ "\$2" = vless ]; then echo switched vless >> "\$log"; exit 1; fi
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
  cardinal-launch)
    echo "\$2" > "\$D/proto"
    echo launch "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_NO_COMMIT=1 CARDINAL_MOCK_REFUSE_AFTER_ACK=1 CARDINAL_MOCK_LOG=$TMP/mock-cancel-fail.log \
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=vless \
CARDINAL_MOCK_NEXT=hysteria2 CARDINAL_MOCK_EPOCH=56 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/mock-cancel-fail.err" 2>&1 &
MOCK_PID=$!
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_LOG=$TMP/mock-cancel-fail.log CARDINAL_MOCK_BIND=127.0.0.1:$FALL \
CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=vless CARDINAL_MOCK_EPOCH=56 \
CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/tls-cancel-fail.err" 2>&1 &
TLS_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-cancel-fail.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '^failure ' "$TMP/mock-cancel-fail.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^switched vless' "$TMP/vpn.log" && grep -q '^failure 56 vless ' "$TMP/mock-cancel-fail.log" \
   && grep -q '^launch ' "$TMP/vpn.log"; then
	ok "a failed restore after a cancelled switch starts the failure cycle"
else
	bad "cancel fail: log=$(tr '\n' ';' < "$TMP/vpn.log") mock=$(tr '\n' ';' < "$TMP/mock-cancel-fail.log")"
fi
kill "$TLS_PID" "$MOCK_PID" 2>/dev/null || true
TLS_PID=
MOCK_PID=
sleep 0.2

# --- a replacement proposal for the same epoch is not treated as already acknowledged ---
: > "$TMP/vpn.log"
echo vless > "$D/proto"
rm -f "$D/cardinal.released" "$CARDINAL_MOCK_STATE"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo vless)
case "\$1" in
  status)
    echo running=1
    echo hysteria=0
    echo naive=1
    echo inst_xray=1
    echo inst_hysteria=1
    echo inst_naive=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) echo ok ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_REPLACE_NEXT=naive CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=vless CARDINAL_MOCK_NEXT=hysteria2 CARDINAL_MOCK_EPOCH=54 \
CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/mock-replace.err" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-replace.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '^switched naive' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^switched hy2' "$TMP/vpn.log" && grep -q '^switched naive' "$TMP/vpn.log" \
   && [ "$(cat "$D/proto")" = naive ]; then
	ok "a replacement proposal for the same epoch starts the new next protocol"
else
	bad "replace propose: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.2
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo naive)
case "\$1" in
  status)
    echo running=1
    echo hysteria=0
    echo naive=1
    echo openconnect=0
    echo inst_xray=1
    echo inst_hysteria=1
    echo inst_naive=1
    echo inst_openconnect=1
    echo inst_wireguard=1
    echo oc_conf=1
    echo wg_conf=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) echo ok ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
  proto)
    echo "\$2" > "\$D/proto"
    echo switched "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"

# --- TLS 1.3 fallback when the tunnel is down ---
echo naive > "$D/proto"
rm -f "$D/cardinal.released"
rm -f "$D/tproxy.disabled"
rm -f "$CARDINAL_MOCK_STATE"
printf '#!/bin/sh\nexit 1\n' > "$TMP/health-fail"
chmod 755 "$TMP/health-fail"
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=vless \
CARDINAL_MOCK_EPOCH=6 \
	"$BIN" mock-server >"$TMP/tls.log" 2>&1 &
TLS_PID=$!
sleep 0.3
VPS_SYNC_HEALTH=$TMP/health-fail "$BIN" daemon >"$TMP/daemon-fall.log" 2>&1 &
DAEMON_PID=$!
sleep 0.4
VPS_SYNC_HEALTH=$TMP/health-fail "$BIN" peek >/dev/null 2>&1
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '"via":"fallback"' "$STATUS" \
   && grep -q '"epoch":6' "$STATUS" \
   && grep -q '"remote_protocol":"vless"' "$STATUS"; then
	ok "TLS 1.3 fallback on the configured port fetches Cardinal state when the tunnel is down"
else
	bad "fallback peek: $(cat "$STATUS" 2>/dev/null) tls=$(cat "$TMP/tls.log")"
fi

# peek must not open a session when the daemon process is not running.
: > "$STATUS"
"$BIN" peek >/dev/null 2>&1
if [ ! -s "$STATUS" ]; then
	ok "peek does not fetch Cardinal state when the daemon is not running"
else
	bad "peek without daemon wrote $(cat "$STATUS")"
fi

# User-off and a disabled daemon must not open a Cardinal session.
: > "$STATUS"
touch "$D/tproxy.disabled"
"$BIN" peek >/dev/null 2>&1
if [ ! -s "$STATUS" ]; then
	ok "peek does not fetch Cardinal state while the VPN is user-off"
else
	bad "user-off peek wrote $(cat "$STATUS")"
fi
rm -f "$D/tproxy.disabled"
sed -i 's/^ENABLED=1/ENABLED=0/' "$CONF"
"$BIN" peek >/dev/null 2>&1
if [ ! -s "$STATUS" ]; then
	ok "peek does not fetch Cardinal state while the daemon is disabled"
else
	bad "disabled peek wrote $(cat "$STATUS")"
fi
sed -i 's/^ENABLED=0/ENABLED=1/' "$CONF"

# Fallback port 443 is rejected and the default stays 8443.
if grep -q 'CARDINAL_FALLBACK_PORT' "$ROOT/cardinal/src/config.rs" \
   && grep -q '8443' "$ROOT/cardinal/src/config.rs" \
   && grep -q 'p != 443' "$ROOT/cardinal/src/config.rs"; then
	ok "fallback port defaults to 8443 and never uses 443"
else
	bad "fallback port defaults missing"
fi

# --- WireGuard is a Cardinal peer: ProposeSwitch starts wg ---
kill "$TLS_PID" 2>/dev/null || true
TLS_PID=
: > "$TMP/vpn.log"
echo naive > "$D/proto"
rm -f "$D/cardinal.released"
rm -f "$D/tproxy.disabled"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_NEXT=wireguard CARDINAL_MOCK_EPOCH=7 CARDINAL_MOCK_WAIT=1 \
CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-wg.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_NEXT=wireguard CARDINAL_MOCK_EPOCH=7 \
	"$BIN" mock-server >"$TMP/tls-wg.log" 2>&1 &
TLS_PID=$!
sleep 0.2
"$BIN" daemon >"$TMP/daemon-wg.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 50 ]; do
	grep -q '^switched wg' "$TMP/vpn.log" && grep -q '"remote_protocol":"wireguard"' "$STATUS" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
kill "$TLS_PID" 2>/dev/null || true
TLS_PID=
if [ "$(cat "$D/proto")" = wg ] \
   && grep -q '^switched wg' "$TMP/vpn.log" \
   && grep -q '"remote_protocol":"wireguard"' "$STATUS"; then
	ok "Cardinal maps wireguard to the panel WireGuard client"
else
	bad "wireguard mapping: elapsed=$elapsed proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS")"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

# A standard client config keeps DNS and PersistentKeepalive, and wg setconf receives the keepalive.
WGDIR=$TMP/wgstore
mkdir -p "$WGDIR"
cat > "$TMP/wg-standard.conf" <<'WG'
[Interface]
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEE=
Address = 10.8.0.2/32
DNS = 1.1.1.1
MTU = 1420

[Peer]
PublicKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA=
AllowedIPs = 0.0.0.0/0
Endpoint = 192.0.2.40:51820
PersistentKeepalive = 25
WG
if VLESS_PANEL_DIR=$WGDIR "$ROOT/files/etc/panel/vpn.sh" store wg "$TMP/wg-standard.conf" >/dev/null \
   && [ "$(jq -r '.settings.mtu' "$WGDIR/wg.json")" = 1420 ] \
   && [ "$(jq -r '.settings.dns[0]' "$WGDIR/wg.json")" = 1.1.1.1 ] \
   && [ "$(jq -r '.settings.peers[0].persistentKeepalive' "$WGDIR/wg.json")" = 25 ] \
   && grep -q '^PersistentKeepalive = 25$' "$WGDIR/wg.conf"; then
	ok "a standard WireGuard config keeps DNS, MTU and PersistentKeepalive"
else
	bad "wg store: $(cat "$WGDIR/wg.json" 2>/dev/null)"
fi

# --- commit wait: the old service dies, the committed protocol is still activated ---
echo oc > "$D/proto"
rm -f "$D/cardinal.released"
echo 1 > "$D/active_up"
: > "$TMP/vpn.log"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo oc)
up=\$(cat "\$D/active_up" 2>/dev/null || echo 1)
case "\$1" in
  status)
    echo inst_xray=1
    echo inst_hysteria=1
    echo inst_openconnect=1
    echo oc_conf=1
    echo active_up=\$up
    echo proto=\$proto
    ;;
  health) echo ok ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    echo 1 > "\$D/active_up"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
  proto)
    echo "\$2" > "\$D/proto"
    echo 1 > "\$D/active_up"
    echo switched "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=openconnect \
CARDINAL_MOCK_NEXT=hysteria2 CARDINAL_MOCK_EPOCH=15 CARDINAL_MOCK_WAIT=2 \
CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-die.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=openconnect \
CARDINAL_MOCK_NEXT=hysteria2 CARDINAL_MOCK_EPOCH=15 \
	"$BIN" mock-server >"$TMP/tls-die.log" 2>&1 &
TLS_PID=$!
sleep 0.2
"$BIN" daemon >"$TMP/poll-die.log" 2>&1 &
POLL_PID=$!
sleep 1
echo 0 > "$D/active_up"
i=0
while [ $i -lt 40 ]; do
	grep -q '^switched hy2' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$POLL_PID" 2>/dev/null || true
wait "$POLL_PID" 2>/dev/null || true
kill "$TLS_PID" 2>/dev/null || true
TLS_PID=
if [ "$(cat "$D/proto")" = hy2 ] && grep -q '^switched hy2' "$TMP/vpn.log" \
   && ! grep -q 'VPN is off' "$STATUS" \
   && ! grep -q 'no protocol passed health after 3 attempts' "$STATUS"; then
	ok "ProposeSwitch still starts the next protocol after the old service dies"
else
	bad "commit after death: proto=$(cat "$D/proto") up=$(cat "$D/active_up") log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS" 2>/dev/null)"
fi
kill "$MOCK_PID" 2>/dev/null || true
wait "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.3
echo 1 > "$D/active_up"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo naive)
case "\$1" in
  status)
    echo running=1
    echo hysteria=0
    echo naive=1
    echo openconnect=0
    echo inst_xray=1
    echo inst_hysteria=1
    echo inst_naive=1
    echo inst_openconnect=1
    echo inst_wireguard=1
    echo oc_conf=1
    echo wg_conf=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) echo ok ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
  proto)
    echo "\$2" > "\$D/proto"
    echo switched "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"

# --- a silent established session is detected and the daemon reconnects ---
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
rm -f "$D/tproxy.disabled"
: > "$STATUS"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_HOLD=1 CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=vless CARDINAL_MOCK_EPOCH=4 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-hold.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-hold.log" 2>&1 &
DAEMON_PID=$!
i=0
first=""
while [ $i -lt 80 ]; do
	first=$(sed -n 's/.*"checked_at":"\([^"]*\)".*/\1/p' "$STATUS" 2>/dev/null)
	[ -n "$first" ] && break
	i=$((i+1)); sleep 0.2
done
sleep 4
second=$(sed -n 's/.*"checked_at":"\([^"]*\)".*/\1/p' "$STATUS" 2>/dev/null)
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if [ -n "$first" ] && [ -n "$second" ] && [ "$first" != "$second" ] && grep -q '"ok":true' "$STATUS"; then
	ok "a silent Cardinal session is detected and the daemon reconnects"
else
	bad "stale session: first=$first second=$second st=$(cat "$STATUS" 2>/dev/null) mock=$(cat "$TMP/mock-hold.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
wait "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.3

# --- reconnect follows the server's committed protocol, not a pending proposal ---
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
: > "$TMP/vpn.log"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=6 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-recon.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-recon.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	[ "$(cat "$D/proto")" = hy2 ] && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if [ "$(cat "$D/proto")" = hy2 ] && grep -q '^switched hy2' "$TMP/vpn.log"; then
	ok "after connecting, the daemon follows the server committed protocol"
else
	bad "reconcile: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS" 2>/dev/null)"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

echo vless > "$D/proto"
rm -f "$D/cardinal.released"
: > "$TMP/vpn.log"
: > "$TMP/mock-prop.log"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_NO_COMMIT=1 CARDINAL_MOCK_LOG=$TMP/mock-prop.log CARDINAL_MOCK_BIND=127.0.0.1:$PORT \
CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=vless CARDINAL_MOCK_NEXT=hysteria2 \
CARDINAL_MOCK_EPOCH=7 CARDINAL_MOCK_WAIT=1 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-prop.err" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_MOCK_NO_COMMIT=1 CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_LOG=$TMP/mock-prop.log CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=vless CARDINAL_MOCK_NEXT=hysteria2 CARDINAL_MOCK_EPOCH=7 \
	"$BIN" mock-server >"$TMP/tls-prop.log" 2>&1 &
TLS_PID=$!
sleep 0.2
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-prop.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 30 ]; do
	grep -q '^switched hy2' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
sleep 0.6
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
kill "$TLS_PID" 2>/dev/null || true
TLS_PID=
ack_line=$(grep -n '^ack tunnel ' "$TMP/mock-prop.log" | head -1 | cut -d: -f1)
repropose=$(awk -v a="$ack_line" 'NR>a && /^propose / { n++ } END { print n+0 }' "$TMP/mock-prop.log")
if [ "$(cat "$D/proto")" = hy2 ] && grep -q '^switched hy2' "$TMP/vpn.log" \
   && [ -n "$ack_line" ] && [ "$repropose" -eq 0 ] \
   && grep -q '"phase":"proposing"' "$STATUS"; then
	ok "an uncommitted proposal starts the next protocol"
else
	bad "proposal switch: proto=$(cat "$D/proto") repropose=$repropose log=$(tr '\n' ';' < "$TMP/vpn.log") mock=$(tr '\n' ';' < "$TMP/mock-prop.log") st=$(cat "$STATUS" 2>/dev/null)"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

echo vless > "$D/proto"
rm -f "$D/cardinal.released"
touch "$D/tproxy.disabled"
: > "$TMP/vpn.log"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=8 \
	"$BIN" mock-server >"$TMP/mock-off.log" 2>&1 &
TLS_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-off.log" 2>&1 &
DAEMON_PID=$!
sleep 2
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if [ "$(cat "$D/proto")" = vless ] && ! grep -q '^proto ' "$TMP/vpn.log"; then
	ok "reconnect does not switch protocol while the VPN is off"
else
	bad "vpn off reconcile: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$TLS_PID" 2>/dev/null || true
TLS_PID=
rm -f "$D/tproxy.disabled"

# --- a failed activation is not retried forever ---
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
: > "$TMP/vpn.log"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo vless)
case "\$1" in
  status)
    echo inst_xray=1
    echo inst_hysteria=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) echo fail ;;
  release) echo release >> "\$log" ;;
  cardinal-proto) echo switched "\$2" >> "\$log"; exit 1 ;;
  cardinal-launch) echo launch "\$2" >> "\$log"; exit 1 ;;
  proto) echo switched "\$2" >> "\$log"; exit 1 ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=9 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-fail.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 VPS_SYNC_ATTEMPT_PAUSE=0 "$BIN" daemon >"$TMP/daemon-fail.log" 2>&1 &
DAEMON_PID=$!
sleep 5
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
tries=$(grep -c '^switched hy2' "$TMP/vpn.log" || true)
if [ "$tries" -eq 1 ] && grep -q 'no remaining protocol could be started' "$STATUS"; then
	ok "a failed committed-protocol activation tries that protocol once"
else
	bad "activation retries: tries=$tries log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS" 2>/dev/null)"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

# Restore the working panel stub for the recovery cases below.
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo naive)
up=\$(cat "\$D/active_up" 2>/dev/null || echo 1)
case "\$1" in
  status)
    echo inst_xray=1
    echo inst_hysteria=1
    echo inst_naive=1
    echo active_up=\$up
    if [ -f "\$D/proto" ]; then echo proto=\$proto; fi
    ;;
  health) echo ok ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
  proto)
    echo "\$2" > "\$D/proto"
    echo switched "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
echo 1 > "$D/active_up"

# --- phase switched starts immediately and ignores activate_at_ms ---
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
: > "$TMP/vpn.log"
act=$(python3 - <<'PY'
import time
print(int(time.time()*1000) + 3000)
PY
)
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_PHASE=switched CARDINAL_MOCK_ACTIVATE_AT_MS=$act CARDINAL_MOCK_WAIT=60 \
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=10 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-wait.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-wait.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 20 ]; do
	[ "$(cat "$D/proto")" = hy2 ] && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if [ "$(cat "$D/proto")" = hy2 ]; then
	ok "phase switched starts the server protocol without waiting for activate_at_ms"
else
	bad "activate wait: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
wait "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.3

# --- a reused epoch with a different protocol is not suppressed ---
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
: > "$TMP/vpn.log"
cat > "$TMP/vpn-fail.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$TMP/vpn.log"
case "\$1" in
  status) echo active_up=1; echo proto=vless ;;
  health) echo fail ;;
  release) ;;
  cardinal-proto) exit 1 ;;
  cardinal-launch) exit 1 ;;
  proto) exit 1 ;;
esac
EOF
chmod 755 "$TMP/vpn-fail.sh"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=0 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-epoch0.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 VPS_SYNC_VPN_SH=$TMP/vpn-fail.sh VPS_SYNC_ATTEMPT_PAUSE=0 \
	"$BIN" daemon >"$TMP/daemon-epoch.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 80 ]; do
	[ "$(grep -c 'hy2' "$TMP/vpn.log" || true)" -ge 1 ] && break
	i=$((i+1)); sleep 0.2
done
kill "$MOCK_PID" 2>/dev/null || true
wait "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.3
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_EPOCH=0 CARDINAL_MOCK_ACTIVATE_AT_MS=1 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-epoch1.log" 2>&1 &
MOCK_PID=$!
i=0
while [ $i -lt 80 ]; do
	grep -q 'naive' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q 'hy2' "$TMP/vpn.log" && grep -q 'naive' "$TMP/vpn.log"; then
	ok "a restarted server epoch still applies a different committed protocol"
else
	bad "epoch reuse: $(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

# --- unsupported protocol or missing local proto is not an activation failure ---
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
: > "$TMP/vpn.log"
rm -f "$STATUS"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=not-a-protocol \
CARDINAL_MOCK_EPOCH=11 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-bad.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-bad.log" 2>&1 &
DAEMON_PID=$!
sleep 2
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if [ "$(cat "$D/proto")" = vless ] && ! grep -q '^switched ' "$TMP/vpn.log" \
   && ! grep -q 'no protocol passed health' "$STATUS" && ! grep -q '"ip_blocked":true' "$STATUS"; then
	ok "an unsupported server protocol does not record a failed activation"
else
	bad "unsupported: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS" 2>/dev/null)"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

rm -f "$D/proto"
: > "$TMP/vpn.log"
rm -f "$STATUS"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=12 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-noproto.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-noproto.log" 2>&1 &
DAEMON_PID=$!
sleep 2
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if [ ! -f "$D/proto" ] && ! grep -q '^switched ' "$TMP/vpn.log" \
   && ! grep -q 'no protocol passed health' "$STATUS" && ! grep -q '"ip_blocked":true' "$STATUS"; then
	ok "a missing local proto does not record a failed activation"
else
	bad "missing proto: log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS" 2>/dev/null)"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

# --- dead service recovers when the user did not turn the VPN off ---
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
echo 0 > "$D/active_up"
rm -f "$D/tproxy.disabled"
: > "$TMP/vpn.log"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=13 \
	"$BIN" mock-server >"$TMP/mock-dead.log" 2>&1 &
TLS_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 "$BIN" daemon >"$TMP/daemon-dead.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	[ "$(cat "$D/proto")" = hy2 ] && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if [ "$(cat "$D/proto")" = hy2 ]; then
	ok "a dead local service still follows the Cardinal committed protocol"
else
	bad "dead service recovery: proto=$(cat "$D/proto") st=$(cat "$STATUS" 2>/dev/null) tls=$(cat "$TMP/mock-dead.log")"
fi
kill "$TLS_PID" 2>/dev/null || true
TLS_PID=
echo 1 > "$D/active_up"

# --- repeated drops after State reconnect without climbing to the 30s backoff ---
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
: > "$TMP/mock-drop.log"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_DROP=1 CARDINAL_MOCK_LOG=$TMP/mock-drop.log \
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=vless \
CARDINAL_MOCK_EPOCH=14 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-drop.err" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-drop.log" 2>&1 &
DAEMON_PID=$!
sleep 6
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
drops=$(grep -c '^getstate ' "$TMP/mock-drop.log" || true)
if [ "$drops" -ge 6 ]; then
	ok "sessions that received State reconnect without waiting out the daemon backoff"
else
	bad "backoff reset: drops=$drops log=$(tr '\n' ';' < "$TMP/mock-drop.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

# --- a live fallback session moves to in-tunnel after State learns the address ---
kill "$TLS_PID" 2>/dev/null || true
TLS_PID=
echo naive > "$D/proto"
rm -f "$D/cardinal.released"
rm -f "$D/tproxy.disabled" "$STATUS" "$D/cardinal-intunnel"
rm -f "$CARDINAL_MOCK_STATE"
printf '#!/bin/sh\nexit 1\n' > "$TMP/health-fail"
chmod 755 "$TMP/health-fail"
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_EPOCH=16 CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT \
	"$BIN" mock-server >"$TMP/tls-up.log" 2>&1 &
TLS_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=2 VPS_SYNC_HEALTH=$TMP/health-fail "$BIN" daemon >"$TMP/daemon-up.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 30 ]; do
	grep -q '"via":"fallback"' "$STATUS" 2>/dev/null && break
	i=$((i+1)); sleep 0.2
done
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_EPOCH=16 CARDINAL_MOCK_INTUNNEL=127.0.0.1:$PORT CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-up.log" 2>&1 &
MOCK_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '"via":"tunnel"' "$STATUS" 2>/dev/null && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '"via":"tunnel"' "$STATUS"; then
	ok "a live fallback session moves to in-tunnel after State learns the address"
else
	bad "fallback upgrade: st=$(cat "$STATUS" 2>/dev/null) tls=$(cat "$TMP/tls-up.log") mock=$(cat "$TMP/mock-up.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
kill "$TLS_PID" 2>/dev/null || true
MOCK_PID=
TLS_PID=

# --- saved Xray config without the Cardinal rule is migrated ---
MIG=$TMP/migrate
mkdir -p "$MIG"
jq -n '{routing:{rules:[
  {type:"field",inboundTag:["dns-in"],outboundTag:"proxy"},
  {type:"field",ip:["geoip:private"],outboundTag:"direct"},
  {type:"field",network:"tcp,udp",outboundTag:"proxy"}
]}}' > "$MIG/config.json"
chmod 600 "$MIG/config.json"
printf 'wg 10.8.0.1:17892\nvless 10.9.0.8:%s\n' "$PORT" > "$MIG/cardinal-intunnel"
if VLESS_PANEL_DIR=$MIG CARDINAL_TUNNEL_PORT=$PORT "$ROOT/files/etc/panel/vpn.sh" cardinal-route >/dev/null \
   && [ "$(jq -r '.routing.rules[1].inboundTag[0]' "$MIG/config.json")" = socks ] \
   && [ "$(jq -r '.routing.rules[1].outboundTag' "$MIG/config.json")" = proxy ] \
   && [ "$(jq -r '.routing.rules[2].ip[0]' "$MIG/config.json")" = geoip:private ] \
   && [ "$(jq -r '.routing.rules[1].ip[0]' "$MIG/config.json")" = 10.9.0.8 ] \
   && [ "$(jq -r '.routing.rules[1].port' "$MIG/config.json")" = "$PORT" ] \
   && [ "$(stat -c %a "$MIG/config.json")" = 600 ]; then
	ok "an existing Xray config gains the narrow Cardinal SOCKS route before geoip:private"
else
	bad "migrate route: $(jq -c '.routing.rules' "$MIG/config.json" 2>/dev/null) mode=$(stat -c %a "$MIG/config.json" 2>/dev/null)"
fi
printf 'wg 10.8.0.1:17892\n' > "$MIG/cardinal-intunnel"
printf 'CARDINAL_TUNNEL_PORT=%s\n' "$PORT" > "$TMP/vps-sync-port.conf"
chmod 640 "$MIG/config.json"
if VLESS_PANEL_DIR=$MIG VPS_SYNC_CONF=$TMP/vps-sync-port.conf "$ROOT/files/etc/panel/vpn.sh" cardinal-route >/dev/null \
   && [ "$(jq -r '.routing.rules[1].ip[0]' "$MIG/config.json")" = 127.0.0.1 ] \
   && [ "$(jq -r '.routing.rules[1].port' "$MIG/config.json")" = "$PORT" ] \
   && [ "$(stat -c %a "$MIG/config.json")" = 640 ]; then
	ok "a WireGuard gateway line is not used as the Xray Cardinal route"
else
	bad "wg route leak: $(jq -c '.routing.rules[1]' "$MIG/config.json" 2>/dev/null) mode=$(stat -c %a "$MIG/config.json" 2>/dev/null)"
fi

# Source checks for release, coordinated rollback, and persistent released state.
if grep -q 'cardinal_wait_released' "$ROOT/files/etc/panel/vpn.sh" \
   && grep -q 'cardinal.released' "$ROOT/files/etc/panel/vpn.sh" \
   && grep -q 'xray-client" disable' "$ROOT/files/etc/panel/vpn.sh" \
   && grep -q 'CARDINAL_COORD' "$ROOT/files/etc/panel/vpn.sh" \
   && grep -q '( proto_switch "$2" )' "$ROOT/files/etc/panel/vpn.sh" \
   && ! grep -q 'cardinal-proto timed out' "$ROOT/files/etc/panel/vpn.sh" \
   && ! grep -q 'CARDINAL_PROTO_BUDGET' "$ROOT/files/etc/panel/vpn.sh" \
   && ! grep -q 'CARDINAL_ACTIVATE_SECS' "$ROOT/cardinal/src/client.rs" \
   && ! grep -q 'CARDINAL_CONFIRM_SECS' "$ROOT/cardinal/src/client.rs"; then
	ok "release waits for services and coordinated activation keeps a persistent released state"
else
	bad "vpn.sh release/coord markers missing"
fi
if ! grep -q 'CARDINAL_PROBE_TIMEOUT' "$ROOT/files/etc/panel/vpn.sh" \
   && ! grep -q 'CARDINAL_DNS_TRIES' "$ROOT/files/etc/panel/vpn.sh" \
   && ! grep -q 'CARDINAL_START_WAIT' "$ROOT/files/etc/panel/vpn.sh" \
   && ! grep -q 'CARDINAL_OC_WAIT' "$ROOT/files/etc/panel/vpn.sh" \
   && ! grep -q 'cardinal-activate' "$ROOT/files/etc/panel/vpn.sh"; then
	ok "coordinated activation uses the normal start, probe and DNS-check waits"
else
	bad "shortened coordinated waits are still present"
fi

# poll returns promptly when the read timeout is WouldBlock
if grep -q 'WouldBlock' "$ROOT/cardinal/src/client.rs" \
   && grep -q 'stay_for_switch' "$ROOT/cardinal/src/client.rs"; then
	ok "poll treats a Linux WouldBlock read timeout as the end of the wait"
else
	bad "poll WouldBlock handling missing"
fi

# --- health failure after a successful start releases the target ---
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
: > "$TMP/vpn.log"
rm -f "$D/cardinal.released"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo vless)
case "\$1" in
  status)
    echo inst_xray=1
    echo inst_hysteria=1
    echo inst_wireguard=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) echo fail ;;
  release) echo release >> "\$log"; echo 1 > "\$D/cardinal.released" ;;
  cardinal-proto)
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=21 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-health.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 VPS_SYNC_ATTEMPT_PAUSE=0 \
	"$BIN" daemon >"$TMP/daemon-health.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '^release' "$TMP/vpn.log" && [ -f "$D/cardinal.released" ] && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^switched hy2' "$TMP/vpn.log" && grep -q '^release' "$TMP/vpn.log" \
   && [ -f "$D/cardinal.released" ]; then
	ok "a health failure after a successful start releases the target and keeps released state"
else
	bad "health release: log=$(tr '\n' ';' < "$TMP/vpn.log") released=$( [ -f "$D/cardinal.released" ] && echo yes || echo no)"
fi
kill "$MOCK_PID" 2>/dev/null || true
wait "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.2

# --- reset clears the attempted marker while a session is open ---
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
: > "$TMP/vpn.log"
rm -f "$D/cardinal.released" "$D/cardinal-retry"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo vless)
case "\$1" in
  status)
    echo inst_xray=1
    echo inst_hysteria=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health)
    if [ -f "\$D/health-ok" ]; then echo ok; else echo fail; fi
    ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    echo switched "\$2" >> "\$log"
    if [ -f "\$D/health-ok" ]; then
      echo "\$2" > "\$D/proto"
      rm -f "\$D/cardinal.released"
      exit 0
    fi
    exit 1
    ;;
  cardinal-launch) exit 1 ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
rm -f "$CARDINAL_MOCK_STATE"
CARDINAL_MOCK_LOG=$TMP/mock-reset.gets CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=hysteria2 CARDINAL_MOCK_EPOCH=22 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-reset.log" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=30 VPS_SYNC_ATTEMPT_PAUSE=0 "$BIN" daemon >"$TMP/daemon-reset.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	[ "$(grep -c '^switched hy2' "$TMP/vpn.log" || true)" -ge 1 ] && break
	i=$((i+1)); sleep 0.2
done
sleep 2
before=$(grep -c '^switched hy2' "$TMP/vpn.log" || true)
touch "$D/health-ok"
gets_before=$(grep -c '^getstate ' "$TMP/mock-reset.gets" || true)
"$BIN" reset >/dev/null 2>&1 || true
i=0
while [ $i -lt 15 ]; do
	[ "$(grep -c '^getstate ' "$TMP/mock-reset.gets" || true)" -gt "$gets_before" ] && break
	i=$((i+1)); sleep 0.2
done
gets_after=$(grep -c '^getstate ' "$TMP/mock-reset.gets" || true)
gets_wait=$i
i=0
while [ $i -lt 20 ]; do
	[ "$(grep -c '^switched hy2' "$TMP/vpn.log" || true)" -gt "$before" ] && break
	i=$((i+1)); sleep 0.2
done
after=$(grep -c '^switched hy2' "$TMP/vpn.log" || true)
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
sleep 0.5
if [ "$before" -ge 1 ] && [ "$after" -gt "$before" ] && [ "$gets_after" -gt "$gets_before" ]; then
	ok "reset clears the daemon attempted marker while a session is open"
else
	bad "reset retry: before=$before after=$after gets=$gets_before->$gets_after log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi
if [ "$gets_after" -gt "$gets_before" ] && [ "$gets_wait" -lt 15 ]; then
	ok "reset sends GetState immediately instead of waiting for the idle probe"
else
	bad "reset getstate: before=$gets_before after=$gets_after"
fi
kill "$MOCK_PID" 2>/dev/null || true
wait "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.2

# --- a failed committed start reports a launched candidate and waits for Cardinal ---
: > "$TMP/vpn.log"
echo naive > "$D/proto"
rm -f "$D/cardinal.released" "$CARDINAL_MOCK_STATE"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo naive)
case "\$1" in
  status)
    echo inst_xray=1
    echo inst_hysteria=1
    echo inst_naive=1
    echo running=1
    echo hysteria=0
    echo naive=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health)
    [ "\$proto" = naive ] && echo ok || echo fail
    ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    if [ "\$2" = hy2 ]; then echo switched hy2 >> "\$log"; exit 1; fi
    echo "\$2" > "\$D/proto"
    rm -f "\$D/cardinal.released"
    echo switched "\$2" >> "\$log"
    ;;
  cardinal-launch)
    echo "\$2" > "\$D/proto"
    echo launch "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_LOG=$TMP/mock-report.log CARDINAL_MOCK_FOLLOW_STARTED=1 \
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=41 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-report.err" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_LOG=$TMP/mock-report.log CARDINAL_MOCK_FOLLOW_STARTED=1 \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=hysteria2 CARDINAL_MOCK_EPOCH=41 \
	"$BIN" mock-server >"$TMP/tls-report.log" 2>&1 &
TLS_PID=$!
sleep 0.2
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-report.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 40 ]; do
	grep -q '^switched naive' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
kill "$TLS_PID" 2>/dev/null || true
TLS_PID=
if grep -q '^launch naive' "$TMP/vpn.log" && grep -q '^failure 41 hysteria2 naive' "$TMP/mock-report.log" \
   && grep -q '^switched naive' "$TMP/vpn.log" && [ "$(cat "$D/proto")" = naive ]; then
	ok "a failed committed start reports the launched candidate and connects it after Cardinal commits"
else
	bad "report failure: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log") mock=$(tr '\n' ';' < "$TMP/mock-report.log") daemon=$(cat "$TMP/daemon-report.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
wait "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.2

# --- PollClient is answered with ClientStatus ---
: > "$TMP/vpn.log"
echo naive > "$D/proto"
rm -f "$D/cardinal.released" "$CARDINAL_MOCK_STATE" "$TMP/mock-poll.log"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo naive)
case "\$1" in
  status)
    echo inst_naive=1
    echo naive=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) echo ok ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_LOG=$TMP/mock-poll.log CARDINAL_MOCK_POLL=naive \
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_EPOCH=42 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-poll.err" 2>&1 &
MOCK_PID=$!
sleep 0.4
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_LOG=$TMP/mock-poll.log CARDINAL_MOCK_POLL=naive \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=naive \
CARDINAL_MOCK_EPOCH=42 \
	"$BIN" mock-server >"$TMP/tls-poll.err" 2>&1 &
TLS_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-poll.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 30 ]; do
	grep -q '^clientstatus 42 naive 1 1' "$TMP/mock-poll.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
kill "$TLS_PID" 2>/dev/null || true
TLS_PID=
if grep -q '^clientstatus 42 naive 1 1' "$TMP/mock-poll.log" 2>/dev/null; then
	ok "PollClient is answered with ClientStatus for the local protocol"
else
	bad "poll: mock=$(tr '\n' ';' < "$TMP/mock-poll.log" 2>/dev/null) err=$(cat "$TMP/mock-poll.err" 2>/dev/null) tls=$(cat "$TMP/tls-poll.err" 2>/dev/null) daemon=$(cat "$TMP/daemon-poll.log" 2>/dev/null)"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

# --- real cardinal-launch: release first, keep cardinal.released, stop a failed launch, wait for Xray ---
LT=$TMP/launch
mkdir -p "$LT/bin" "$LT/initd" "$LT/panel" "$LT/hy" "$LT/na" "$LT/oc"
cp "$ROOT/files/etc/xray/gen.uc" "$LT/panel/gen.uc"
printf 'vless://11111111-2222-3333-4444-555555555555@192.0.2.10:443?security=none&type=tcp#t\n' > "$LT/panel/link.txt"
echo '{}' > "$LT/panel/config.json"
echo ru > "$LT/panel/mode"
echo hy2 > "$LT/panel/proto"
printf '#!/bin/sh\necho "tproxy $1" >> "%s/svc.log"\nexit 0\n' "$LT" > "$LT/panel/tproxy.sh"
chmod 755 "$LT/panel/tproxy.sh"
if [ -x /tmp/ucode-build/ucode ]; then
	cat > "$LT/bin/ucode" <<'EOF'
#!/bin/sh
LD_LIBRARY_PATH=/tmp/ucode-build exec /tmp/ucode-build/ucode -L /tmp/ucode-build "$@"
EOF
elif command -v ucode >/dev/null 2>&1; then
	ln -sf "$(command -v ucode)" "$LT/bin/ucode"
fi
cat > "$LT/bin/nslookup" <<'EOF'
#!/bin/sh
printf 'Name: x\nAddress: 192.0.2.10\n'
EOF
cat > "$LT/bin/pidof" <<EOF
#!/bin/sh
[ "\$1" = xray ] && [ -f "$LT/xray.up" ] && { echo 11; exit 0; }
[ "\$1" = hysteria ] && [ -f "$LT/hy.up" ] && { echo 12; exit 0; }
exit 1
EOF
cat > "$LT/bin/killall" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$LT/bin/ip" <<'EOF'
#!/bin/sh
exit 1
EOF
cat > "$LT/bin/nft" <<'EOF'
#!/bin/sh
exit 1
EOF
cat > "$LT/bin/netstat" <<EOF
#!/bin/sh
if [ -f "$LT/ports.up" ]; then
	printf 'tcp 0 0 0.0.0.0:10808 0.0.0.0:* LISTEN\ntcp 0 0 0.0.0.0:12346 0.0.0.0:* LISTEN\n'
fi
exit 0
EOF
cat > "$LT/bin/ubus" <<'EOF'
#!/bin/sh
echo '{"hysteria-client":{"instances":{"instance1":{"running":true}}}}'
EOF
for nm in xray-client hysteria-client naive-client wireguard-client openconnect-client wg-quic; do
	cat > "$LT/initd/$nm" <<EOF
#!/bin/sh
echo "$nm \$1 launch=\${AURORA_LAUNCH_ONLY:-}" >> "$LT/svc.log"
case "\$1" in
  start|restart)
    [ "$nm" = xray-client ] && touch "$LT/xray.up"
    [ "$nm" = hysteria-client ] && touch "$LT/hy.up"
    ;;
  stop)
    [ "$nm" = xray-client ] && rm -f "$LT/xray.up" "$LT/ports.up"
    [ "$nm" = hysteria-client ] && rm -f "$LT/hy.up"
    ;;
esac
exit 0
EOF
done
chmod 755 "$LT/bin/"* "$LT/initd/"* "$LT/panel/tproxy.sh"
touch "$LT/hy.up"
: > "$LT/svc.log"
# Ports come up only after the first wait second, so a loop that stops after one
# second would fail the launch.
( sleep 2; touch "$LT/ports.up" ) &
launch_out=$(env PATH="$LT/bin:$PATH" VLESS_PANEL_DIR="$LT/panel" VLESS_INITD="$LT/initd" \
	VLESS_HYSTERIA_DIR="$LT/hy" VLESS_NAIVE_DIR="$LT/na" VLESS_OC_DIR="$LT/oc" \
	VLESS_AU_SKIP_XRAY_TEST=1 CARDINAL_RELEASE_WAIT=2 \
	"$ROOT/files/etc/panel/vpn.sh" cardinal-launch vless 2>"$LT/launch.err" || true)
wait
hy_stop=$(grep -n 'hysteria-client stop' "$LT/svc.log" | head -1 | cut -d: -f1)
xray_start=$(grep -n 'xray-client start' "$LT/svc.log" | head -1 | cut -d: -f1)
if [ "$(printf '%s\n' "$launch_out" | tail -1)" = OK ] && [ -f "$LT/panel/cardinal.released" ] \
   && [ -n "$hy_stop" ] && [ -n "$xray_start" ] && [ "$hy_stop" -lt "$xray_start" ] \
   && grep -q 'xray-client start launch=1' "$LT/svc.log"; then
	ok "cardinal-launch releases the running protocol, keeps cardinal.released, and waits for Xray"
else
	bad "cardinal-launch xray: out=$launch_out err=$(cat "$LT/launch.err") log=$(tr '\n' ';' < "$LT/svc.log")"
fi

rm -f "$LT/xray.up" "$LT/ports.up" "$LT/panel/cardinal.released"
: > "$LT/svc.log"
fail_out=$(env PATH="$LT/bin:$PATH" VLESS_PANEL_DIR="$LT/panel" VLESS_INITD="$LT/initd" \
	VLESS_HYSTERIA_DIR="$LT/hy" VLESS_NAIVE_DIR="$LT/na" VLESS_OC_DIR="$LT/oc" \
	VLESS_AU_SKIP_XRAY_TEST=1 CARDINAL_RELEASE_WAIT=2 \
	"$ROOT/files/etc/panel/vpn.sh" cardinal-launch vless 2>"$LT/fail.err" || true)
if [ "$fail_out" != OK ] && grep -q 'xray-client start' "$LT/svc.log" \
   && grep -q 'xray-client stop' "$LT/svc.log" && [ ! -f "$LT/xray.up" ]; then
	ok "a failed cardinal-launch stops the service it started"
else
	bad "failed launch: out=$fail_out err=$(cat "$LT/fail.err") log=$(tr '\n' ';' < "$LT/svc.log")"
fi

# --- waiting ignores a CommitSwitch for another protocol at the reported epoch ---
: > "$TMP/vpn.log"
echo naive > "$D/proto"
rm -f "$D/cardinal.released" "$TMP/mock-other.log"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo naive)
case "\$1" in
  status)
    echo inst_xray=1
    echo inst_naive=1
    echo running=1
    echo naive=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) [ "\$proto" = naive ] && echo ok || echo fail ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    if [ "\$2" = hy2 ]; then echo switched hy2 >> "\$log"; exit 1; fi
    echo "\$2" > "\$D/proto"
    echo switched "\$2" >> "\$log"
    ;;
  cardinal-launch)
    echo "\$2" > "\$D/proto"
    echo launch "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_LOG=$TMP/mock-other.log CARDINAL_MOCK_COMMIT_OTHER=1 \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=hysteria2 CARDINAL_MOCK_EPOCH=61 \
	"$BIN" mock-server >"$TMP/tls-other.err" 2>&1 &
TLS_PID=$!
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=61 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-other.err" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-other.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 25 ]; do
	grep -q '^failure 61 hysteria2 naive' "$TMP/mock-other.log" && break
	i=$((i+1)); sleep 0.2
done
sleep 1
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^launch naive' "$TMP/vpn.log" && ! grep -q '^switched naive' "$TMP/vpn.log" \
   && ! grep -q '^switched vless' "$TMP/vpn.log"; then
	ok "a CommitSwitch for another protocol at the reported epoch is ignored while waiting"
else
	bad "other commit: log=$(tr '\n' ';' < "$TMP/vpn.log") mock=$(tr '\n' ';' < "$TMP/mock-other.log")"
fi
kill "$TLS_PID" "$MOCK_PID" 2>/dev/null || true
TLS_PID=
MOCK_PID=
sleep 0.2

# --- epoch-1 settled State for started connects the candidate ---
: > "$TMP/vpn.log"
echo naive > "$D/proto"
rm -f "$D/cardinal.released" "$TMP/mock-prev.log"
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_LOG=$TMP/mock-prev.log CARDINAL_MOCK_SETTLE_PREV=1 \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=hysteria2 CARDINAL_MOCK_EPOCH=62 \
	"$BIN" mock-server >"$TMP/tls-prev.err" 2>&1 &
TLS_PID=$!
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=62 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-prev.err" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-prev.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 30 ]; do
	grep -q '^switched naive' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^switched naive' "$TMP/vpn.log"; then
	ok "a settled State at epoch-1 for the launched protocol connects it"
else
	bad "epoch-1 settle: log=$(tr '\n' ';' < "$TMP/vpn.log") mock=$(tr '\n' ';' < "$TMP/mock-prev.log")"
fi
kill "$TLS_PID" "$MOCK_PID" 2>/dev/null || true
TLS_PID=
MOCK_PID=
sleep 0.2

# --- an exhausted cycle ignores a redelivered CommitSwitch until the epoch changes ---
: > "$TMP/vpn.log"
echo vless > "$D/proto"
rm -f "$D/cardinal.released"
echo 71 > "$TMP/epoch.file"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
case "\$1" in
  status)
    echo inst_xray=1
    echo running=1
    echo active_up=1
    echo proto=vless
    ;;
  health) echo fail ;;
  release) echo release >> "\$log" ;;
  cardinal-proto) echo switched "\$2" >> "\$log"; exit 1 ;;
  cardinal-launch) echo launch "\$2" >> "\$log"; exit 1 ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_EPOCH_FILE=$TMP/epoch.file CARDINAL_MOCK_RECOMMIT=1 \
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=71 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-exh.err" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-exh.log" 2>&1 &
DAEMON_PID=$!
sleep 3
first=$(grep -c '^launch ' "$TMP/vpn.log" || true)
first_proto=$(grep -c '^switched ' "$TMP/vpn.log" || true)
sleep 2
again=$(grep -c '^launch ' "$TMP/vpn.log" || true)
again_proto=$(grep -c '^switched ' "$TMP/vpn.log" || true)
echo 72 > "$TMP/epoch.file"
sleep 3
later=$(grep -c '^launch ' "$TMP/vpn.log" || true)
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if [ "$first" -gt 0 ] && [ "$again" -eq "$first" ] && [ "$again_proto" -eq "$first_proto" ] && [ "$later" -gt "$again" ]; then
	ok "an exhausted cycle ignores the same epoch and starts again after the epoch changes"
else
	bad "exhausted cycle: first=$first again=$again proto=$first_proto/$again_proto later=$later log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.2

# --- a newer settled epoch for started connects without CommitSwitch ---
: > "$TMP/vpn.log"
echo naive > "$D/proto"
rm -f "$D/cardinal.released" "$TMP/mock-newer.log"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo naive)
case "\$1" in
  status)
    echo inst_xray=1
    echo inst_naive=1
    echo running=1
    echo naive=1
    echo active_up=1
    echo proto=\$proto
    ;;
  health) [ "\$proto" = naive ] && echo ok || echo fail ;;
  release) echo release >> "\$log" ;;
  cardinal-proto)
    if [ "\$2" = hy2 ]; then echo switched hy2 >> "\$log"; exit 1; fi
    echo "\$2" > "\$D/proto"
    echo switched "\$2" >> "\$log"
    ;;
  cardinal-launch)
    echo "\$2" > "\$D/proto"
    echo launch "\$2" >> "\$log"
    ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_TLS=1 CARDINAL_MOCK_CERT="$TMP/cert.pem" CARDINAL_MOCK_KEY="$TMP/key.pem" \
CARDINAL_MOCK_LOG=$TMP/mock-newer.log CARDINAL_MOCK_SETTLE_NEWER=1 \
CARDINAL_MOCK_BIND=127.0.0.1:$FALL CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=hysteria2 CARDINAL_MOCK_EPOCH=81 \
	"$BIN" mock-server >"$TMP/tls-newer.err" 2>&1 &
TLS_PID=$!
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN CARDINAL_MOCK_ACTIVE=hysteria2 \
CARDINAL_MOCK_EPOCH=81 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-newer.err" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-newer.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 30 ]; do
	grep -q '^switched naive' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^switched naive' "$TMP/vpn.log"; then
	ok "a newer settled epoch for the launched protocol connects it without CommitSwitch"
else
	bad "newer settle: log=$(tr '\n' ';' < "$TMP/vpn.log") mock=$(tr '\n' ';' < "$TMP/mock-newer.log" 2>/dev/null)"
fi
kill "$TLS_PID" "$MOCK_PID" 2>/dev/null || true
TLS_PID=
MOCK_PID=

# --- cardinal-store writes each profile format and does not start a service ---
ST=$TMP/store
mkdir -p "$ST/panel" "$ST/hy" "$ST/na" "$ST/oc" "$ST/initd"
cp "$ROOT/files/etc/xray/hy2.uc" "$ST/panel/hy2.uc" 2>/dev/null || true
cp "$ROOT/files/etc/xray/gen.uc" "$ST/panel/gen.uc"
if [ -x /tmp/ucode-build/ucode ]; then
	mkdir -p "$ST/bin"
	cat > "$ST/bin/ucode" <<'EOF'
#!/bin/sh
LD_LIBRARY_PATH=/tmp/ucode-build exec /tmp/ucode-build/ucode -L /tmp/ucode-build "$@"
EOF
	chmod 755 "$ST/bin/ucode"
fi
store_env() {
	env PATH="$ST/bin:$PATH" VLESS_PANEL_DIR="$ST/panel" VLESS_HYSTERIA_DIR="$ST/hy" \
		VLESS_NAIVE_DIR="$ST/na" VLESS_OC_DIR="$ST/oc" VLESS_INITD="$ST/initd" \
		VLESS_AU_SKIP_XRAY_TEST=1 "$ROOT/files/etc/panel/vpn.sh" cardinal-store "$@"
}
printf 'vless://11111111-2222-3333-4444-555555555555@192.0.2.10:443?security=none&type=tcp#n\n' > "$ST/vless"
printf 'hysteria2://secret@192.0.2.10:8443?sni=hy.example#n\n' > "$ST/hy2"
printf 'naive+https://user:pass@192.0.2.10:443#n\n' > "$ST/naive"
cat > "$ST/wg" <<'EOF'
[Interface]
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEE=
Address = 10.8.0.2/32

[Peer]
PublicKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA=
AllowedIPs = 0.0.0.0/0
Endpoint = 192.0.2.40:51820
# Andromeda-QUIC-Port = 443
EOF
cat > "$ST/oc.snippet" <<'EOF'
protocol=anyconnect
server=192.0.2.50
port=443
username=alice
password=p=ass
openconnect --protocol=anyconnect
EOF
chmod 600 "$ST/vless" "$ST/hy2" "$ST/naive" "$ST/wg" "$ST/oc.snippet"
if store_env vless "$ST/vless" >/dev/null && grep -q '192.0.2.10:443' "$ST/panel/link.txt" \
   && store_env hy2 "$ST/hy2" >/dev/null && grep -q 'hysteria2://' "$ST/panel/hy2.txt" \
   && store_env naive "$ST/naive" >/dev/null && grep -q 'naive+https://' "$ST/panel/naive.txt" \
   && store_env wg "$ST/wg" >/dev/null && grep -q 'Andromeda-QUIC-Port' "$ST/panel/wg.conf" \
   && store_env oc "$ST/oc.snippet" >/dev/null && [ "$(jq -r .user "$ST/oc/config.json")" = alice ] \
   && [ "$(jq -r .pass "$ST/oc/config.json")" = 'p=ass' ]; then
	ok "cardinal-store saves vless, hysteria2, naive, wireguard and openconnect without starting them"
else
	bad "cardinal-store formats"
fi
if [ "$(stat -c %a "$ST/panel/link.txt")" = 600 ]; then
	ok "cardinal-store keeps the VLESS link mode 600"
else
	bad "vless link mode $(stat -c %a "$ST/panel/link.txt" 2>/dev/null)"
fi
printf 'port=9443\n' > "$ST/port"
chmod 600 "$ST/port"
if store_env hy2 "$ST/port" >/dev/null && grep -q ':9443' "$ST/panel/hy2.txt"; then
	ok "a port-only Hysteria update keeps the saved link"
else
	bad "hy2 port: $(cat "$ST/panel/hy2.txt" 2>/dev/null)"
fi
sed -i 's/Endpoint = 192.0.2.40:51820/Endpoint = [2001:db8::8]:51820/' "$ST/panel/wg.conf"
printf 'port=51821\n' > "$ST/port"
if store_env wg "$ST/port" >/dev/null && grep -q 'Endpoint = \[2001:db8::8\]:51821' "$ST/panel/wg.conf"; then
	ok "a port-only WireGuard update keeps a bracketed IPv6 endpoint"
else
	bad "wg ipv6 port: $(grep Endpoint "$ST/panel/wg.conf" 2>/dev/null)"
fi
cp "$ST/hy/client.yaml" "$ST/hy.prev"
printf 'not-a-link\n' > "$ST/bad"
if ! store_env hy2 "$ST/bad" >/dev/null 2>&1 && cmp -s "$ST/hy/client.yaml" "$ST/hy.prev" \
   && ! ls "$ST/panel"/cardinal-store.* >/dev/null 2>&1; then
	ok "a failed native store restores the previous settings"
else
	bad "failed hy2 store"
fi

# --- sync off does not apply a Cardinal profile ---
: > "$TMP/vpn.log"
echo 'vless://keep@192.0.2.10:443' > "$D/link.txt"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$TMP/vpn.log"
case "\$1" in
  status) echo proto=vless; echo running=1; echo active_up=1 ;;
  health) echo ok ;;
  cardinal-store) echo stored >> "$TMP/vpn.log" ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
sed -i 's/^ENABLED=1/ENABLED=0/' "$CONF"
CARDINAL_MOCK_PROFILE='{"protocol":"vless","port":443,"format":"uri","config":"vless://new@cardinal.invalid:443","host":""}' \
CARDINAL_MOCK_PORT=443 CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=vless CARDINAL_MOCK_EPOCH=91 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-sync.err" 2>&1 &
MOCK_PID=$!
sleep 0.2
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-sync.log" 2>&1 &
DAEMON_PID=$!
sleep 1
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if ! grep -q '^stored' "$TMP/vpn.log" && grep -q 'keep@192.0.2.10' "$D/link.txt"; then
	ok "sync turned off does not store a Cardinal client profile"
else
	bad "sync-off store: log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sed -i 's/^ENABLED=0/ENABLED=1/' "$CONF"

# --- peek does not store, and a failed store is not retried on every State ---
: > "$TMP/vpn.log"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$TMP/vpn.log"
case "\$1" in
  status) echo proto=vless; echo running=1; echo active_up=1; echo inst_xray=1 ;;
  health) echo ok ;;
  cardinal-store) echo stored >> "$TMP/vpn.log"; exit 1 ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_PROFILE='{"protocol":"vless","port":443,"format":"uri","config":"vless://new@cardinal.invalid:443?security=none#n","host":""}' \
CARDINAL_MOCK_PORT=443 CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=vless CARDINAL_MOCK_EPOCH=92 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-retry.err" 2>&1 &
MOCK_PID=$!
sleep 0.2
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-retry.log" 2>&1 &
DAEMON_PID=$!
sleep 2
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
stores=$(grep -c '^stored' "$TMP/vpn.log" || true)
if [ "$stores" -eq 1 ]; then
	ok "a failed profile store is not retried on every State"
else
	bad "store retries: $stores log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.2
: > "$TMP/vpn.log"
rm -f "$TMP/mock-peek.log"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$TMP/vpn.log"
case "\$1" in
  status) echo proto=vless; echo running=1; echo active_up=1; echo inst_xray=1 ;;
  health) echo ok ;;
  cardinal-store) echo stored >> "$TMP/vpn.log" ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_LOG=$TMP/mock-peek.log CARDINAL_MOCK_PROFILE='{"protocol":"vless","port":443,"format":"uri","config":"vless://peek@cardinal.invalid:443?security=none#n","host":""}' \
CARDINAL_MOCK_PORT=443 CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=vless CARDINAL_MOCK_EPOCH=92 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-peek.err" 2>&1 &
MOCK_PID=$!
sleep 0.2
# A stand-in whose command line looks like the daemon, but which opens no session.
bash -c 'exec -a "cardinal-sync daemon" sleep 20' &
STANDIN_PID=$!
sleep 0.2
gets_before=$(grep -c '^getstate ' "$TMP/mock-peek.log" 2>/dev/null || true)
CARDINAL_IDLE_SECS=1 "$BIN" peek >"$TMP/peek-store.log" 2>&1 || true
gets_after=$(grep -c '^getstate ' "$TMP/mock-peek.log" 2>/dev/null || true)
kill "$STANDIN_PID" 2>/dev/null || true
wait "$STANDIN_PID" 2>/dev/null || true
if [ "$gets_after" -gt "${gets_before:-0}" ] && ! grep -q 'cardinal-store' "$TMP/vpn.log"; then
	ok "peek opens a Cardinal session and does not store connection settings"
else
	bad "peek store: gets=$gets_before/$gets_after log=$(tr '\n' ';' < "$TMP/vpn.log") mock=$(tr '\n' ';' < "$TMP/mock-peek.log" 2>/dev/null) err=$(tr '\n' ';' < "$TMP/mock-peek.err" 2>/dev/null) peek=$(tr '\n' ';' < "$TMP/peek-store.log" 2>/dev/null)"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.2

# --- a changed profile on the running protocol restarts it through cardinal-proto ---
: > "$TMP/vpn.log"
rm -f "$D/cardinal-profile.vless"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$TMP/vpn.log"
case "\$1" in
  status) echo proto=vless; echo running=1; echo active_up=1; echo inst_xray=1 ;;
  health) echo ok ;;
  cardinal-store) echo stored >> "$TMP/vpn.log" ;;
  cardinal-proto) echo restarted "\$2" >> "$TMP/vpn.log" ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_PROFILE='{"protocol":"vless","port":443,"format":"uri","config":"vless://changed@cardinal.invalid:443?security=none#n","host":""}' \
CARDINAL_MOCK_PORT=443 CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=vless CARDINAL_MOCK_EPOCH=93 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-restart.err" 2>&1 &
MOCK_PID=$!
sleep 0.2
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-restart.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 20 ]; do
	grep -q '^restarted vless' "$TMP/vpn.log" && break
	i=$((i+1)); sleep 0.2
done
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
if grep -q '^stored' "$TMP/vpn.log" && grep -q '^restarted vless' "$TMP/vpn.log"; then
	ok "a changed profile on the running protocol restarts it with cardinal-proto"
else
	bad "profile restart: $(tr '\n' ';' < "$TMP/vpn.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=
sleep 0.2

# --- CommitSwitch restarts an already running protocol once before confirming ---
: > "$TMP/vpn.log"
rm -f "$D/cardinal-profile.vless" "$CARDINAL_MOCK_STATE" "$D/cardinal.released"
: > "$TMP/mock-commit-restart.log"
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$TMP/vpn.log"
case "\$1" in
  status) echo proto=vless; echo running=1; echo active_up=1; echo inst_xray=1 ;;
  health) echo ok ;;
  cardinal-store) echo stored >> "$TMP/vpn.log"; echo stored >> "$TMP/mock-commit-restart.log" ;;
  cardinal-proto) echo restarted "\$2" >> "$TMP/vpn.log"; echo restarted >> "$TMP/mock-commit-restart.log" ;;
esac
EOF
chmod 755 "$TMP/vpn.sh"
CARDINAL_MOCK_LOG=$TMP/mock-commit-restart.log CARDINAL_MOCK_RECOMMIT=1 \
CARDINAL_MOCK_COMMIT_PROFILE='{"protocol":"vless","port":443,"format":"uri","config":"vless://commit@cardinal.invalid:443?security=none#n","host":""}' \
CARDINAL_MOCK_BIND=127.0.0.1:$PORT CARDINAL_MOCK_TOKEN=$TOKEN \
CARDINAL_MOCK_ACTIVE=vless CARDINAL_MOCK_EPOCH=94 CARDINAL_MOCK_SOCKS=127.0.0.1:$SOCKS \
	"$BIN" mock-server >"$TMP/mock-commit-restart.err" 2>&1 &
MOCK_PID=$!
sleep 0.3
CARDINAL_IDLE_SECS=1 "$BIN" daemon >"$TMP/daemon-commit-restart.log" 2>&1 &
DAEMON_PID=$!
i=0
while [ $i -lt 25 ]; do
	grep -q '^restarted$' "$TMP/mock-commit-restart.log" && break
	i=$((i+1)); sleep 0.2
done
sleep 0.4
kill "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
restarts=$(grep -c '^restarted$' "$TMP/mock-commit-restart.log" || true)
store_line=$(grep -n '^stored$' "$TMP/mock-commit-restart.log" | head -1 | cut -d: -f1)
restart_line=$(grep -n '^restarted$' "$TMP/mock-commit-restart.log" | head -1 | cut -d: -f1)
confirm_line=$(awk -v r="$restart_line" 'NR>r && /^getstate / { print NR; exit }' "$TMP/mock-commit-restart.log")
if [ "$restarts" -eq 1 ] && [ -n "$store_line" ] && [ -n "$restart_line" ] && [ -n "$confirm_line" ] \
   && [ "$store_line" -lt "$restart_line" ] && [ "$restart_line" -lt "$confirm_line" ]; then
	ok "CommitSwitch restarts an already running protocol once before confirming"
else
	bad "commit restart: restarts=$restarts order=$store_line/$restart_line/$confirm_line log=$(tr '\n' ';' < "$TMP/mock-commit-restart.log")"
fi
kill "$MOCK_PID" 2>/dev/null || true
MOCK_PID=

# --- VLESS validation does not need DNS, and a failed port update leaves no temp files ---
printf 'vless://11111111-2222-3333-4444-555555555555@no-such-cardinal.invalid:443?security=none&type=tcp#n\n' > "$ST/vless-host"
chmod 600 "$ST/vless-host"
if store_env vless "$ST/vless-host" >/dev/null && grep -q 'no-such-cardinal.invalid' "$ST/panel/link.txt"; then
	ok "a VLESS profile with an unresolvable hostname is still stored"
else
	bad "unresolvable vless store"
fi
EMPTY=$(mktemp -d)
printf 'not-a-hysteria-link\n' > "$ST/panel/hy2.txt"
printf 'port=9444\n' > "$ST/port"
rm -f /tmp/hy2.link /tmp/hy2.yaml
if ! TMPDIR="$EMPTY" store_env hy2 "$ST/port" >/dev/null 2>&1 && [ -z "$(ls -A "$EMPTY")" ] \
   && [ ! -e /tmp/hy2.link ] && [ ! -e /tmp/hy2.yaml ]; then
	ok "a failed port update leaves no temporary files"
else
	bad "temp leftovers: $(ls -A "$EMPTY" 2>/dev/null) hy2=$(ls /tmp/hy2.link /tmp/hy2.yaml 2>/dev/null)"
fi
rm -rf "$EMPTY"

if [ "$fail" -eq 0 ]; then echo "All Cardinal v2 tests passed."; else echo "$fail Cardinal v2 test(s) failed." >&2; exit 1; fi
