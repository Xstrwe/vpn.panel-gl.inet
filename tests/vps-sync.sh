#!/bin/sh
# VPS protocol sync: coordinator poll, safe switch, rollback, CGI token hiding.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SYNC=$ROOT/files/usr/libexec/vpn-panel/vps-sync.sh
CGI=$ROOT/files/www-vpn-panel/cgi-bin/vpn
INIT=$ROOT/files/etc/init.d/vpn-sync-client
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"; [ -n "${MOCK_PID:-}" ] && kill "$MOCK_PID" 2>/dev/null; true' EXIT

D=$TMP/etc/xray
HYD=$TMP/etc/hysteria
NAD=$TMP/etc/naive
OCD=$TMP/etc/openconnect
mkdir -p "$D" "$HYD" "$NAD" "$OCD" "$TMP/bin" "$TMP/panel" "$TMP/www"

echo naive > "$D/proto"
echo '{}' > "$D/config.json"
printf 'vless://00000000-0000-0000-0000-000000000000@192.0.2.10:443\n' > "$D/link.txt"
echo 'server: hy.example' > "$HYD/client.yaml"
echo '{"listen":["socks://127.0.0.1:10828"]}' > "$NAD/config.json"
echo '{"server":"oc.example"}' > "$OCD/config.json"
: > "$TMP/running"
echo naive-client > "$TMP/running"

# Mock vpn.sh: status from files, proto switches unless FAIL_PROTO matches.
cat > "$TMP/vpn.sh" <<EOF
#!/bin/sh
D="$D"
runf="$TMP/running"
log="$TMP/vpn.log"
echo "\$*" >> "\$log"
proto=\$(cat "\$D/proto" 2>/dev/null || echo vless)
running=0
grep -qx xray-client "\$runf" 2>/dev/null && running=1
naive=0; grep -qx naive-client "\$runf" 2>/dev/null && naive=1
hy=0; grep -qx hysteria-client "\$runf" 2>/dev/null && hy=1
oc=0; grep -qx openconnect-client "\$runf" 2>/dev/null && oc=1
active=0
case "\$proto" in
  vless) active=\$running;;
  naive) active=\$naive;;
  hy2) active=\$hy;;
  oc) active=\$oc;;
esac
[ -f "\$D/tproxy.disabled" ] && active=0
case "\$1" in
  status)
    echo "running=\$running"
    echo "hysteria=\$hy"
    echo "naive=\$naive"
    echo "openconnect=\$oc"
    echo "inst_xray=1"
    echo "inst_hysteria=1"
    echo "inst_naive=1"
    echo "inst_openconnect=1"
    echo "oc_conf=1"
    echo "active_up=\$active"
    echo "proto=\$proto"
    ;;
  proto)
    want=\$2
    if [ "\${FAIL_PROTO:-}" = "\$want" ]; then
      echo "ERROR: target did not start"
      exit 1
    fi
    echo "\$want" > "\$D/proto"
    : > "\$runf"
    case "\$want" in
      vless) echo xray-client >> "\$runf";;
      naive) echo naive-client >> "\$runf";;
      hy2) echo hysteria-client >> "\$runf";;
      oc) echo openconnect-client >> "\$runf";;
    esac
    echo OK
    ;;
  svc-running)
    [ "\$active" = 1 ]
    ;;
  *) echo OK;;
esac
EOF
chmod 755 "$TMP/vpn.sh"

# Local mock coordinator.
PORT=$(python3 - <<'PY'
import socket
s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()
PY
)
STATEF=$TMP/coord-state.json
ACKF=$TMP/coord-ack.log
TOKEN='test-token-not-real'
cat > "$STATEF" <<'JSON'
{
  "version": 1,
  "epoch": 1,
  "active_protocol": "naive",
  "reason": "initial",
  "changed_at": "2026-12-27T22:50:00Z",
  "order": ["naive", "vless", "hysteria2", "openconnect"],
  "iat": {"state": "ok", "median_ms": 18.4, "p95_ms": 62.1, "sample_count": 410, "checked_at": "2026-12-27T22:55:00Z"},
  "clients": {
    "router": {"protocol": "naive", "epoch": 1, "at": "2026-12-27T22:55:00Z"},
    "hidemefi": {"protocol": "naive", "epoch": 1, "at": "2026-12-27T22:55:00Z"}
  }
}
JSON
: > "$ACKF"

python3 - "$PORT" "$STATEF" "$ACKF" "$TOKEN" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
port, statef, ackf, token = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        return
    def _auth(self):
        return self.headers.get("Authorization") == "Bearer " + token
    def do_GET(self):
        if self.path != "/state" or not self._auth():
            self.send_response(401); self.end_headers(); return
        body = open(statef, "rb").read()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_POST(self):
        if self.path != "/ack" or not self._auth():
            self.send_response(401); self.end_headers(); return
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n)
        open(ackf, "ab").write(body + b"\n")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"ok":true}')
HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
MOCK_PID=$!
i=0
while [ $i -lt 50 ]; do
  curl -fsS -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:$PORT/state" >/dev/null 2>&1 && break
  i=$((i+1)); sleep 0.1
done

CONF=$TMP/panel/vps-sync.conf
STATUS=$TMP/vpn-sync-status.json
EPOCH=$TMP/vpn-sync-applied-epoch
LOCK=$TMP/vpn-sync.lock
umask 077
cat > "$CONF" <<EOF
ENABLED=1
BASE_URL="http://127.0.0.1:$PORT"
TOKEN="$TOKEN"
INTERVAL_SEC=60
EOF
chmod 600 "$CONF"

export VPS_SYNC_CONF=$CONF
export VPS_SYNC_STATUS=$STATUS
export VPS_SYNC_EPOCH=$EPOCH
export VPS_SYNC_LOCK=$LOCK
export VPS_SYNC_VPN_SH=$TMP/vpn.sh
export VPS_SYNC_ALLOW_HTTP=1
export VLESS_PANEL_DIR=$D
export VLESS_HYSTERIA_DIR=$HYD
export VLESS_NAIVE_DIR=$NAD
export VLESS_OC_DIR=$OCD
export VLESS_SH=$TMP/vpn.sh

# --- GET /state parsing, already on naive, ACK ---
: > "$TMP/vpn.log"
"$SYNC" poll >/dev/null 2>&1
if [ -s "$STATUS" ] && [ "$(jq -r .ok "$STATUS")" = true ] \
   && [ "$(jq -r .remote_protocol "$STATUS")" = naive ] \
   && [ "$(jq -r .epoch "$STATUS")" = 1 ] \
   && [ "$(jq -r .iat.state "$STATUS")" = ok ] \
   && [ "$(jq -r .clients.hidemefi.protocol "$STATUS")" = naive ] \
   && grep -q '"client": "router"' "$ACKF" \
   && grep -q '"protocol": "naive"' "$ACKF" \
   && ! grep -q '^proto ' "$TMP/vpn.log"; then
  ok "GET /state is parsed; already on naive so ACK is sent without a switch"
else
  bad "parse/ack: $(cat "$STATUS" 2>/dev/null) log=$(tr '\n' ';' < "$TMP/vpn.log") ack=$(cat "$ACKF")"
fi

# --- VPN off: do not switch even if coordinator asks for vless ---
python3 - "$STATEF" <<'PY'
import json,sys
p=sys.argv[1]
j=json.load(open(p))
j["epoch"]=2
j["active_protocol"]="vless"
j["reason"]="failover"
json.dump(j, open(p,"w"))
PY
touch "$D/tproxy.disabled"
: > "$TMP/running"
: > "$TMP/vpn.log"
: > "$ACKF"
"$SYNC" poll >/dev/null 2>&1
if [ "$(cat "$D/proto")" = naive ]    && ! grep -q '^proto ' "$TMP/vpn.log" \
   && [ "$(jq -r .error "$STATUS")" = "VPN is off" ] \
   && [ ! -s "$ACKF" ]; then
  ok "VPN off: coordinator epoch advance does not start or switch a service"
else
  bad "vpn off: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS") ack=$(cat "$ACKF")"
fi

# --- VPN on, epoch advances: switch to vless and ACK ---
rm -f "$D/tproxy.disabled"
echo naive > "$D/proto"
echo naive-client > "$TMP/running"
: > "$TMP/vpn.log"
: > "$ACKF"
"$SYNC" poll >/dev/null 2>&1
if [ "$(cat "$D/proto")" = vless ] && grep -q 'proto vless' "$TMP/vpn.log" \
   && [ "$(jq -r .ok "$STATUS")" = true ] \
   && [ "$(jq -r .active_protocol "$STATUS")" = vless ] \
   && grep -q '"protocol": "vless"' "$ACKF" \
   && grep -q '"epoch": 2' "$ACKF"; then
  ok "epoch advance switches to the coordinator protocol and POSTs /ack"
else
  bad "switch: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS") ack=$(cat "$ACKF")"
fi

# --- target start fails: rollback to previous protocol ---
python3 - "$STATEF" <<'PY'
import json,sys
p=sys.argv[1]
j=json.load(open(p))
j["epoch"]=3
j["active_protocol"]="hysteria2"
json.dump(j, open(p,"w"))
PY
echo vless > "$D/proto"
echo xray-client > "$TMP/running"
: > "$TMP/vpn.log"
: > "$ACKF"
FAIL_PROTO=hy2 "$SYNC" poll >/dev/null 2>&1
if [ "$(cat "$D/proto")" = vless ] && grep -q 'proto hy2' "$TMP/vpn.log" \
   && [ "$(jq -r .ok "$STATUS")" = false ] \
   && [ ! -s "$ACKF" ]; then
  ok "failed target start rolls back to the previous protocol and records the error"
else
  bad "rollback: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS") ack=$(cat "$ACKF")"
fi

# --- CGI status never returns the raw token ---
# Seed a status file and a config with a distinctive token.
SECRET='tok_should_never_leak_9f3a'
cat > "$CONF" <<EOF
ENABLED=1
BASE_URL="https://coord.example"
TOKEN="$SECRET"
INTERVAL_SEC=45
EOF
chmod 600 "$CONF"
printf '%s\n' '{"ok":true,"checked_at":"2026-12-27T22:55:00Z","active_protocol":"vless","remote_protocol":"vless","epoch":2,"reason":"failover","iat":{"state":"ok","median_ms":18.4,"p95_ms":62.1},"clients":{"router":{"protocol":"vless"},"hidemefi":{"protocol":"vless"}},"error":""}' > "$STATUS"

cgi_json=$(env REQUEST_METHOD=GET QUERY_STRING=vps_sync_status \
  VPS_SYNC_CONF="$CONF" VPS_SYNC_STATUS="$STATUS" VLESS_PANEL_DIR="$D" VLESS_SH="$TMP/vpn.sh" \
  "$CGI")
cgi_body=$(printf '%s\n' "$cgi_json" | awk 'BEGIN{p=0} p{print} /^\r?$/{p=1}')
if printf '%s\n' "$cgi_json" | grep -q 'Content-Type: application/json' \
   && [ "$(printf '%s\n' "$cgi_body" | jq -r .token_set)" = true ] \
   && [ "$(printf '%s\n' "$cgi_body" | jq -r .base_url)" = "https://coord.example" ] \
   && ! printf '%s\n' "$cgi_json" | grep -q "$SECRET" \
   && [ "$(printf '%s\n' "$cgi_body" | jq -r 'has("token")')" = false ]; then
  ok "CGI vps_sync_status reports token_set and never returns the raw token"
else
  bad "cgi status leak: $cgi_json"
fi

# Save with a blank token keeps the stored token; status still hides it.
body='enabled=1&base_url=https%3A%2F%2Fcoord.example&token=&interval_sec=90'
save=$(printf '%s' "$body" | env REQUEST_METHOD=POST QUERY_STRING=vps_sync_save CONTENT_LENGTH=${#body} \
  VPS_SYNC_CONF="$CONF" VPS_SYNC_STATUS="$STATUS" VPS_SYNC_INIT="$TMP/no-init" \
  VLESS_PANEL_DIR="$D" VLESS_SH="$TMP/vpn.sh" "$CGI")
save_body=$(printf '%s\n' "$save" | awk 'BEGIN{p=0} p{print} /^\r?$/{p=1}')
if grep -q "$SECRET" "$CONF" && [ "$(stat -c %a "$CONF")" = 600 ] \
   && [ "$(printf '%s\n' "$save_body" | jq -r .token_set)" = true ] \
   && ! printf '%s\n' "$save" | grep -q "$SECRET" \
   && [ "$(printf '%s\n' "$save_body" | jq -r 'has("token")')" = false ] \
   && grep -q 'INTERVAL_SEC=90' "$CONF"; then
  ok "CGI vps_sync_save keeps a blank token, writes 0600, and still hides the secret"
else
  bad "cgi save: $save conf=$(cat "$CONF")"
fi

# Page section is present; existing on/off buttons stay.
html=$(env REQUEST_METHOD=GET VLESS_PANEL_DIR="$D" VLESS_SH="$TMP/vpn.sh" \
  VPS_SYNC_CONF="$CONF" VPS_SYNC_STATUS="$STATUS" \
  VLESS_AU_LIB="$ROOT/files/usr/libexec/vpn-panel/autoupdate-lib.sh" "$CGI")
if printf '%s\n' "$html" | grep -q 'Синхронизация с VPS' \
   && printf '%s\n' "$html" | grep -q 'Автопереключение по сигналу VPS' \
   && printf '%s\n' "$html" | grep -q 'Проверить сейчас' \
   && printf '%s\n' "$html" | grep -q 'Выключить' \
   && printf '%s\n' "$html" | grep -q 'Включить' \
   && ! printf '%s\n' "$html" | grep -q "$SECRET"; then
  ok "panel page shows the VPS sync section and does not print the token"
else
  bad "panel html missing sync section or leaked token"
fi

# sh -n on the new scripts (also done by build.sh)
if sh -n "$SYNC" && sh -n "$INIT" && sh -n "$CGI"; then
  ok "sh -n accepts the sync worker, init script and CGI"
else
  bad "sh -n failed"
fi

if [ "$fail" -eq 0 ]; then echo "All VPS sync tests passed."; else echo "$fail VPS sync test(s) failed." >&2; exit 1; fi
