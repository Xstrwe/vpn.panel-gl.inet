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
wg=0; grep -qx wireguard-client "\$runf" 2>/dev/null && wg=1
active=0
case "\$proto" in
  vless) active=\$running;;
  naive) active=\$naive;;
  hy2) active=\$hy;;
  oc) active=\$oc;;
  wg) active=\$wg;;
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
    echo "inst_wireguard=1"
    echo "oc_conf=1"
    echo "wg_conf=1"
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
      wg) echo wireguard-client >> "\$runf";;
    esac
    echo OK
    ;;
  svc-running)
    [ "\$active" = 1 ]
    ;;
  health)
    proto=\$(cat "\$D/proto" 2>/dev/null || echo vless)
    echo "\$proto" >> "$TMP/health.log"
    if [ "\${HEALTH_FAIL_ALL:-}" = 1 ]; then echo broken; exit 0; fi
    if [ -n "\${HEALTH_FAIL:-}" ] && [ "\$HEALTH_FAIL" = "\$proto" ]; then echo broken; exit 0; fi
    echo ok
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
export VPS_SYNC_FAILOVER=$TMP/vpn-sync-failover.json
export VPS_SYNC_HOST_IP=$TMP/vpn-sync-host-ip
export VPS_SYNC_SERVER_IP=$D/server_ip
export VPS_SYNC_ATTEMPT_PAUSE=0
export VLESS_PANEL_DIR=$D
export VLESS_HYSTERIA_DIR=$HYD
export VLESS_NAIVE_DIR=$NAD
export VLESS_OC_DIR=$OCD
export VLESS_SH=$TMP/vpn.sh
: > "$TMP/health.log"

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

# --- target start fails 3 times, then the next configured protocol is tried ---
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
: > "$TMP/health.log"
: > "$ACKF"
FAIL_PROTO=hy2 "$SYNC" poll >/dev/null 2>&1
hy2_tries=$(grep -c '^proto hy2$' "$TMP/vpn.log" || true)
if [ "$hy2_tries" = 3 ] && [ "$(cat "$D/proto")" = oc ] \
   && grep -q 'proto oc' "$TMP/vpn.log" \
   && [ "$(jq -r .ok "$STATUS")" = true ] \
   && [ "$(jq -r .active_protocol "$STATUS")" = openconnect ] \
   && [ "$(jq -r .ip_blocked "$STATUS")" = false ] \
   && grep -q '"protocol": "openconnect"' "$ACKF"; then
  ok "a protocol is tried 3 times before failover advances to the next configured protocol"
else
  bad "3-attempt failover: tries=$hy2_tries proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS") ack=$(cat "$ACKF")"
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
if printf '%s\n' "$html" | grep -q 'Синхронизация с Кардиналом' \
   && printf '%s\n' "$html" | grep -q 'Автопереключение по сигналу Кардинала' \
   && printf '%s\n' "$html" | grep -q 'Состояние Кардинала' \
   && printf '%s\n' "$html" | grep -q 'Активный протокол Кардинала' \
   && printf '%s\n' "$html" | grep -q 'Адрес Кардинала' \
   && ! printf '%s\n' "$html" | grep -q 'Синхронизация с VPS' \
   && ! printf '%s\n' "$html" | grep -q 'сигналу VPS' \
   && printf '%s\n' "$html" | grep -q 'Проверить сейчас' \
   && printf '%s\n' "$html" | grep -q 'Выключить' \
   && printf '%s\n' "$html" | grep -q 'Включить' \
   && ! printf '%s\n' "$html" | grep -q 'Синхронизация клиентов' \
   && ! printf '%s\n' "$html" | grep -q 'id=vps-clients' \
   && ! printf '%s\n' "$html" | grep -q 'vps_sync_live' \
   && ! printf '%s\n' "$html" | grep -q 'setInterval' \
   && ! printf '%s\n' "$html" | grep -q "$SECRET"; then
  ok "panel page shows the Cardinal sync section and does not print the token"
else
  bad "panel html missing sync section or leaked token"
fi

# Live coordinator last_metrics must render as epoch + formatted IAT.
cat > "$CONF" <<EOF
ENABLED=1
BASE_URL="http://127.0.0.1:$PORT"
TOKEN="$TOKEN"
INTERVAL_SEC=60
EOF
chmod 600 "$CONF"
python3 - "$STATEF" <<'PY'
import json,sys
p=sys.argv[1]
j=json.load(open(p))
j.pop("iat", None)
j["epoch"]=4
j["active_protocol"]="vless"
j["last_metrics"]={
  "status":"ok",
  "p50_iat_ms":3.29,
  "p95_iat_ms":320.447,
  "checked_at":"2026-12-28T05:06:57Z"
}
json.dump(j, open(p,"w"))
PY
"$SYNC" poll >/dev/null 2>&1
htmlm=$(env REQUEST_METHOD=GET VLESS_PANEL_DIR="$D" VLESS_SH="$TMP/vpn.sh" \
  VPS_SYNC_CONF="$CONF" VPS_SYNC_STATUS="$STATUS" VPS_SYNC_SH="$SYNC" \
  VLESS_AU_LIB="$ROOT/files/usr/libexec/vpn-panel/autoupdate-lib.sh" "$CGI")
if [ "$(jq -r .epoch "$STATUS")" = 4 ] \
   && [ "$(jq -r .iat.state "$STATUS")" = ok ] \
   && [ "$(jq -r .iat.median_ms "$STATUS")" = 3.29 ] \
   && [ "$(jq -r .iat.p95_ms "$STATUS")" = 320.447 ] \
   && printf '%s\n' "$htmlm" | grep -q 'id=vps-epoch>4<' \
   && printf '%s\n' "$htmlm" | grep -q 'ok · 3.3 / 320.4 мс'; then
  ok "last_metrics from /state render as epoch 4 and ok · 3.3 / 320.4 мс"
else
  bad "last_metrics render: st=$(cat "$STATUS") html=$(printf '%s\n' "$htmlm" | grep -E 'vps-epoch|vps-iat')"
fi

# Page load peeks /state once and refreshes epoch/IAT without a protocol switch.
printf '%s\n' '{"ok":true,"checked_at":"2026-12-28T04:00:00Z","active_protocol":"vless","remote_protocol":"vless","epoch":1,"reason":"","iat":{"state":"","median_ms":null,"p95_ms":null},"clients":{"router":null,"hidemefi":null},"error":"","ip_blocked":false,"failed_protocols":[]}' > "$STATUS"
python3 - "$STATEF" <<'PY'
import json,sys
p=sys.argv[1]
j=json.load(open(p))
j["epoch"]=5
j["last_metrics"]["p50_iat_ms"]=4.04
j["last_metrics"]["p95_iat_ms"]=11.16
json.dump(j, open(p,"w"))
PY
: > "$TMP/vpn.log"
htmlp=$(env REQUEST_METHOD=GET VLESS_PANEL_DIR="$D" VLESS_SH="$TMP/vpn.sh" \
  VPS_SYNC_CONF="$CONF" VPS_SYNC_STATUS="$STATUS" VPS_SYNC_SH="$SYNC" \
  VLESS_AU_LIB="$ROOT/files/usr/libexec/vpn-panel/autoupdate-lib.sh" "$CGI")
if [ "$(jq -r .epoch "$STATUS")" = 5 ] \
   && printf '%s\n' "$htmlp" | grep -q 'id=vps-epoch>5<' \
   && printf '%s\n' "$htmlp" | grep -q 'ok · 4 / 11.2 мс' \
   && ! grep -q '^proto ' "$TMP/vpn.log"; then
  ok "panel page load peeks coordinator /state and refreshes epoch and IAT"
else
  bad "page peek: st=$(cat "$STATUS") html=$(printf '%s\n' "$htmlp" | grep -E 'vps-epoch|vps-iat') log=$(tr '\n' ';' < "$TMP/vpn.log")"
fi

# --- curl exit 6 falls back to --resolve using RESOLVE_IP ---
# Restore HTTP coordinator URL on a hostname that cannot resolve.
python3 - "$STATEF" <<'PY'
import json,sys
p=sys.argv[1]
j=json.load(open(p))
j["epoch"]=4
j["active_protocol"]="openconnect"
j.pop("ip_blocked", None)
json.dump(j, open(p,"w"))
PY
echo oc > "$D/proto"
echo openconnect-client > "$TMP/running"
: > "$ACKF"
rm -f "$TMP/vpn-sync-host-ip" "$D/server_ip"
cat > "$CONF" <<EOF
ENABLED=1
BASE_URL="http://coord.invalid:$PORT"
TOKEN="$TOKEN"
INTERVAL_SEC=60
RESOLVE_IP="127.0.0.1"
EOF
chmod 600 "$CONF"
# Capture curl argv so the test can see --resolve.
# coord.invalid may still resolve in this environment, so force curl exit 6
# unless --resolve is present.
REAL_CURL=$(command -v curl)
cat > "$TMP/bin/curl" <<EOF
#!/bin/sh
echo "\$*" >> "$TMP/curl.args"
_resolve=0
_invalid=0
for _a in "\$@"; do
  [ "\$_a" = "--resolve" ] && _resolve=1
  case "\$_a" in *coord.invalid*) _invalid=1 ;; esac
done
if [ "\$_invalid" = 1 ] && [ "\$_resolve" = 0 ]; then
  echo "curl: (6) Could not resolve host: coord.invalid" >&2
  exit 6
fi
exec "$REAL_CURL" "\$@"
EOF
chmod 755 "$TMP/bin/curl"
: > "$TMP/curl.args"
PATH="$TMP/bin:$PATH" "$SYNC" poll >/dev/null 2>&1
if grep -q -- "--resolve coord.invalid:$PORT:127.0.0.1" "$TMP/curl.args" \
   && [ "$(jq -r .ok "$STATUS")" = true ] \
   && [ "$(jq -r .remote_protocol "$STATUS")" = openconnect ]; then
  ok "curl exit 6 retries coordinator GET with --resolve host:port:ip"
else
  bad "resolve fallback: st=$(cat "$STATUS") curl=$(tr '\n' ';' < "$TMP/curl.args")"
fi

# Cached remote IP is reused when RESOLVE_IP is absent.
rm -f "$D/server_ip"
printf '127.0.0.1\n' > "$TMP/vpn-sync-host-ip"
cat > "$CONF" <<EOF
ENABLED=1
BASE_URL="http://coord.invalid:$PORT"
TOKEN="$TOKEN"
INTERVAL_SEC=60
EOF
chmod 600 "$CONF"
: > "$TMP/curl.args"
PATH="$TMP/bin:$PATH" "$SYNC" poll >/dev/null 2>&1
if grep -q -- "--resolve coord.invalid:$PORT:127.0.0.1" "$TMP/curl.args" \
   && [ "$(jq -r .ok "$STATUS")" = true ]; then
  ok "cached /tmp/vpn-sync-host-ip is used for --resolve after DNS failure"
else
  bad "cached resolve: st=$(cat "$STATUS") curl=$(tr '\n' ';' < "$TMP/curl.args")"
fi

# /etc/xray/server_ip is the last fallback.
rm -f "$TMP/vpn-sync-host-ip"
echo 127.0.0.1 > "$D/server_ip"
: > "$TMP/curl.args"
PATH="$TMP/bin:$PATH" "$SYNC" poll >/dev/null 2>&1
if grep -q -- "--resolve coord.invalid:$PORT:127.0.0.1" "$TMP/curl.args" \
   && [ "$(jq -r .ok "$STATUS")" = true ]; then
  ok "server_ip is used for --resolve when DNS fails and no cache is present"
else
  bad "server_ip resolve: st=$(cat "$STATUS") curl=$(tr '\n' ';' < "$TMP/curl.args")"
fi

# Restore a resolvable coordinator URL for the remaining tests.
cat > "$CONF" <<EOF
ENABLED=1
BASE_URL="http://127.0.0.1:$PORT"
TOKEN="$TOKEN"
INTERVAL_SEC=60
EOF
chmod 600 "$CONF"

# --- full cycle failure sets ip_blocked ---
python3 - "$STATEF" <<'PY'
import json,sys
p=sys.argv[1]
j=json.load(open(p))
j["epoch"]=5
j["active_protocol"]="naive"
json.dump(j, open(p,"w"))
PY
echo naive > "$D/proto"
echo naive-client > "$TMP/running"
: > "$TMP/health.log"
: > "$ACKF"
HEALTH_FAIL_ALL=1 "$SYNC" poll >/dev/null 2>&1
naive_h=$(grep -c '^naive$' "$TMP/health.log" || true)
vless_h=$(grep -c '^vless$' "$TMP/health.log" || true)
hy2_h=$(grep -c '^hy2$' "$TMP/health.log" || true)
oc_h=$(grep -c '^oc$' "$TMP/health.log" || true)
if [ "$(jq -r .ip_blocked "$STATUS")" = true ] \
   && [ "$(jq -r '.failed_protocols|length' "$STATUS")" = 4 ] \
   && [ "$naive_h" -ge 3 ] && [ "$vless_h" -ge 3 ] && [ "$hy2_h" -ge 3 ] && [ "$oc_h" -ge 3 ] \
   && [ ! -s "$ACKF" ]; then
  ok "a full failover cycle with 3 failed attempts per protocol sets ip_blocked"
else
  bad "full cycle block: st=$(cat "$STATUS") health=$(tr '\n' ';' < "$TMP/health.log") n=$naive_h v=$vless_h h=$hy2_h o=$oc_h"
fi

# Banner is rendered from the status file.
htmlb=$(env REQUEST_METHOD=GET VLESS_PANEL_DIR="$D" VLESS_SH="$TMP/vpn.sh" \
  VPS_SYNC_CONF="$CONF" VPS_SYNC_STATUS="$STATUS" \
  VLESS_AU_LIB="$ROOT/files/usr/libexec/vpn-panel/autoupdate-lib.sh" "$CGI")
if printf '%s\n' "$htmlb" | grep -q 'ВОЗМОЖНА ПОЛНАЯ БЛОКИРОВКА ПО IP' \
   && printf '%s\n' "$htmlb" | grep -q 'Ни один протокол не заработал после 3 попыток подключения на каждый. Проверьте доступность IP сервера.' \
   && ! printf '%s\n' "$htmlb" | grep -q 'Повторить проверку' \
   && ! printf '%s\n' "$htmlb" | grep -q 'ipblock-retry' \
   && printf '%s\n' "$htmlb" | grep -q 'class=ipblock' \
   && printf '%s\n' "$htmlb" | grep -q 'class=ipblock-txt' \
   && printf '%s\n' "$htmlb" | grep -q '<body class=ip-blocked>' \
   && printf '%s\n' "$htmlb" | grep -q 'body.ip-blocked button.rb' \
   && printf '%s\n' "$htmlb" | grep -q 'body.ip-blocked button.danger' \
   && printf '%s\n' "$htmlb" | grep -q 'body.ip-blocked' \
   && printf '%s\n' "$htmlb" | tr '\n' ' ' | grep -q 'id=ipblock.*<header class=top>' \
   && printf '%s\n' "$htmlb" | grep -q 'Выключить' \
   && printf '%s\n' "$htmlb" | grep -q 'Включить'; then
  ok "panel pins the IP-block banner in the top bar, turns the page red, and keeps on/off controls"
else
  bad "ip-block banner missing from panel html"
fi
printf '%s\n' '{"ok":true,"ip_blocked":false,"failed_protocols":[]}' > "$TMP/vpn-sync-status-clear.json"
htmln=$(env REQUEST_METHOD=GET VLESS_PANEL_DIR="$D" VLESS_SH="$TMP/vpn.sh" \
  VPS_SYNC_CONF="$CONF" VPS_SYNC_STATUS="$TMP/vpn-sync-status-clear.json" \
  VLESS_AU_LIB="$ROOT/files/usr/libexec/vpn-panel/autoupdate-lib.sh" "$CGI")
if printf '%s\n' "$htmln" | grep -q '<body>' \
   && ! printf '%s\n' "$htmln" | grep -q '<body class=ip-blocked>' \
   && ! printf '%s\n' "$htmln" | grep -q 'id=ipblock'; then
  ok "cleared ip_blocked returns the normal light panel without the red theme"
else
  bad "cleared panel still shows the red IP-block theme"
fi

# --- recovery: a working protocol clears ip_blocked ---
: > "$TMP/health.log"
: > "$ACKF"
echo naive > "$D/proto"
echo naive-client > "$TMP/running"
"$SYNC" poll >/dev/null 2>&1
if [ "$(jq -r .ip_blocked "$STATUS")" = false ] \
   && [ "$(jq -r .ok "$STATUS")" = true ] \
   && [ "$(jq -r '.failed_protocols|length' "$STATUS")" = 0 ]; then
  ok "a successful protocol health check clears ip_blocked"
else
  bad "recovery: st=$(cat "$STATUS") health=$(tr '\n' ';' < "$TMP/health.log")"
fi

# Coordinator ip_blocked is recorded when local health cannot recover.
python3 - "$STATEF" <<'PY'
import json,sys
p=sys.argv[1]
j=json.load(open(p))
j["epoch"]=6
j["active_protocol"]="naive"
j["ip_blocked"]=True
json.dump(j, open(p,"w"))
PY
HEALTH_FAIL_ALL=1 "$SYNC" poll >/dev/null 2>&1
if [ "$(jq -r .ip_blocked "$STATUS")" = true ]; then
  ok "coordinator ip_blocked is stored when no protocol passes health"
else
  bad "coordinator ip_blocked: $(cat "$STATUS")"
fi

# Manual reset clears the flag, then a healthy poll keeps it clear.
python3 - "$STATEF" <<'PY'
import json,sys
p=sys.argv[1]
j=json.load(open(p))
j["ip_blocked"]=False
json.dump(j, open(p,"w"))
PY
"$SYNC" reset >/dev/null 2>&1
if [ "$(jq -r .ip_blocked "$STATUS")" = false ] && [ "$(jq -r .ok "$STATUS")" = true ]; then
  ok "manual reset clears ip_blocked after a healthy recheck"
else
  bad "reset: $(cat "$STATUS")"
fi

# CGI reset endpoint also clears the warning state.
printf '%s\n' '{"ok":false,"ip_blocked":true,"failed_protocols":["naive","vless","hysteria2","openconnect"],"error":"blocked"}' > "$STATUS"
resetj=$(env REQUEST_METHOD=POST QUERY_STRING=vps_sync_reset \
  VPS_SYNC_CONF="$CONF" VPS_SYNC_STATUS="$STATUS" VPS_SYNC_SH="$SYNC" \
  VPS_SYNC_VPN_SH="$TMP/vpn.sh" VLESS_PANEL_DIR="$D" VLESS_SH="$TMP/vpn.sh" \
  VPS_SYNC_FAILOVER="$TMP/vpn-sync-failover.json" \
  "$CGI")
resetb=$(printf '%s\n' "$resetj" | awk 'BEGIN{p=0} p{print} /^\r?$/{p=1}')
if [ "$(printf '%s\n' "$resetb" | jq -r .ip_blocked)" = false ]; then
  ok "CGI vps_sync_reset clears ip_blocked"
else
  bad "cgi reset: $resetj"
fi

# sh -n on the new scripts (also done by build.sh)
if sh -n "$SYNC" && sh -n "$INIT" && sh -n "$CGI"; then
  ok "sh -n accepts the sync worker, init script and CGI"
else
  bad "sh -n failed"
fi

# Shell fallback maps the coordinator name wireguard to the panel proto wg.
# Force the shell path: the packaged Cardinal binary is aarch64 and is not this test's subject.
echo '{"protocol":"wireguard","settings":{"peers":[{"endpoint":"192.0.2.40:51820"}]}}' > "$D/wg.json"
python3 - "$STATEF" <<'PY'
import json,sys
p=sys.argv[1]
j=json.load(open(p))
j["epoch"]=9
j["active_protocol"]="wireguard"
j["order"]=["naive","vless","hysteria2","openconnect","wireguard"]
json.dump(j, open(p,"w"))
PY
echo naive > "$D/proto"
echo naive-client > "$TMP/running"
: > "$TMP/vpn.log"
# Teach the mock to treat wg as a running native protocol.
# The existing mock ignores unknown proto names for active_up, so record the switch from the log.
CARDINAL_SYNC_BIN=/nonexistent "$SYNC" poll >/dev/null 2>&1 || true
if grep -q '^proto wg' "$TMP/vpn.log" && [ "$(cat "$D/proto")" = wg ]; then
  ok "shell Cardinal fallback maps wireguard to the panel WireGuard client"
else
  bad "shell wireguard map: proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/vpn.log") st=$(cat "$STATUS")"
fi

if [ "$fail" -eq 0 ]; then echo "All VPS sync tests passed."; else echo "$fail VPS sync test(s) failed." >&2; exit 1; fi
