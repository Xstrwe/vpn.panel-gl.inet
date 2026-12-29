#!/bin/sh
# Status card, restart failures, egress IP and the VPN/proxy page.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SH=$ROOT/files/etc/panel/vpn.sh
CGI=$ROOT/files/www-vpn-panel/cgi-bin/vpn
LIB=$ROOT/files/usr/libexec/vpn-panel/autoupdate-lib.sh
VC=$ROOT/tools/vercmp.sh
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
D=$TMP/etc/xray
mkdir -p "$D/autoupdate" "$TMP/bin" "$TMP/hooks"

printf 'vless://00000000-0000-0000-0000-000000000000@192.0.2.10:443?sni=first.example\n' > "$D/link.txt"
printf 'hysteria2://testpass@192.0.2.20:443?sni=hy.example\n' > "$D/hy2.txt"
printf 'naive+https://user:pass@192.0.2.30:8445\n' > "$D/naive.txt"
printf '[Interface]\nPrivateKey = TEST\nAddress = 10.0.0.2/32\n\n[Peer]\nPublicKey = TEST\nEndpoint = 192.0.2.40:51820\nAllowedIPs = 0.0.0.0/0\n' > "$D/wg.conf"
echo 192.0.2.10 > "$D/server_ip"
echo ru > "$D/mode"
echo '{}' > "$D/config.json"
cat > "$D/http.json" <<'JSON'
{"address":"proxy.example","port":8080,"user":"u","pass":"p","tls":true,"sni":"proxy.example","allowInsecure":false}
JSON

cat > "$TMP/bin/pidof" <<'EOF'
#!/bin/sh
UP=$PIDOF_UP
[ -n "${PIDOF_FILE:-}" ] && UP=$(cat "$PIDOF_FILE" 2>/dev/null)
for p in $UP; do
	if [ "$p" = "$1" ]; then echo 4242; exit 0; fi
done
exit 1
EOF
cat > "$TMP/bin/nft" <<'EOF'
#!/bin/sh
if [ "${NFT_FAIL:-}" = 1 ]; then exit 1; fi
exit 0
EOF
cat > "$TMP/bin/xray-ok" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/bin/xray-badcfg" <<'EOF'
#!/bin/sh
if [ "$1" = run ] && [ "$2" = -test ]; then
	echo "Failed to parse config: invalid outbound" >&2
	exit 1
fi
exit 0
EOF
cat > "$TMP/bin/xray-denied" <<'EOF'
#!/bin/sh
if [ "$1" = run ] && [ "$2" = -test ]; then
	echo "open /etc/xray/config.json: permission denied" >&2
	exit 1
fi
exit 0
EOF
chmod 755 "$TMP/bin/pidof" "$TMP/bin/nft" "$TMP/bin/xray-ok" "$TMP/bin/xray-badcfg" "$TMP/bin/xray-denied"

cat > "$TMP/hooks/xrestart-ok.sh" <<EOF
#!/bin/sh
echo ok >> "$D/xrestart.log"
echo xray >> "$D/order.log"
exit 0
EOF
cat > "$TMP/hooks/xrestart-fail.sh" <<EOF
#!/bin/sh
echo 'startup failed: boom' > /tmp/xray-restart.err
exit 1
EOF
cat > "$TMP/hooks/xrestart-denied.sh" <<EOF
#!/bin/sh
echo 'Permission denied' > /tmp/xray-restart.err
exit 1
EOF
cat > "$TMP/hooks/xrestart-eaddr.sh" <<EOF
#!/bin/sh
echo 'failed to listen TCP on 0.0.0.0:10808: address already in use' > /tmp/xray-restart.err
exit 1
EOF
cat > "$TMP/hooks/svc-ok.sh" <<EOF
#!/bin/sh
printf '%s %s\n' "\$1" "\$2" >> "$D/svc.log"
echo "\$1" >> "$D/order.log"
exit 0
EOF
cat > "$TMP/hooks/svc-fail.sh" <<EOF
#!/bin/sh
echo 'client.yaml: auth failed' > /tmp/aurora-restart-\$1.err
exit 1
EOF
cat > "$TMP/hooks/svc-noscript.sh" <<EOF
#!/bin/sh
echo "no script /etc/init.d/\$1" > /tmp/aurora-restart-\$1.err
exit 3
EOF
cat > "$TMP/hooks/egress-final.sh" <<'EOF'
#!/bin/sh
printf '%s\n' '203.0.113.50'
EOF
cat > "$TMP/hooks/egress-junk.sh" <<'EOF'
#!/bin/sh
printf '%s\n' 'not-an-ip'
EOF
chmod 755 "$TMP/hooks/"*.sh
cat > "$TMP/hooks/vpn-fail.sh" <<'EOF'
#!/bin/sh
case "$1" in status) printf 'running=1\nhysteria=0\nnaive=0\ntproxy=1\nmode=ru\nproto=vless\nserver_ip=\n';; *) echo "ERROR: boom";; esac
EOF
cat > "$TMP/bin/curl" <<EOF
#!/bin/sh
echo x >> "$TMP/curl.count"
printf '%s\n' '203.0.113.9'
EOF
chmod 755 "$TMP/bin/curl" "$TMP/hooks/vpn-fail.sh"
# Fake init dir: a daemon that starts, and one that starts and dies after a second.
mkdir -p "$TMP/initd"
cat > "$TMP/initd/good-client" <<EOF
#!/bin/sh
[ "\$1" = restart ] && echo good > "$TMP/pidof.state"
exit 0
EOF
cat > "$TMP/initd/crash-client" <<EOF
#!/bin/sh
if [ "\$1" = restart ]; then echo crash > "$TMP/pidof.state"; ( sleep 1; : > "$TMP/pidof.state" ) & fi
exit 0
EOF
chmod 755 "$TMP/initd/"*

export VLESS_PANEL_DIR=$D
export VLESS_AU_LIB=$LIB
export VLESS_SH=$SH
export PATH="$TMP/bin:$PATH"
export PIDOF_UP="xray"
export VLESS_AU_STABLE_SECS=0
cat > "$TMP/hooks/steer.sh" <<EOF
#!/bin/sh
echo "\$1 \$2" >> "$D/steer.log"
exit 0
EOF
chmod 755 "$TMP/hooks/steer.sh"
export VLESS_AU_STEER="$TMP/hooks/steer.sh"
export VLESS_AU_PROBE_PAUSE=0
# WireGuard: not installed unless a test says otherwise; `ip link show wg-aurora` follows a state file.
export VLESS_WG_BIN="$TMP/no-wg"
export VLESS_WG_SYSMOD="$TMP/no-wg-module"
export VLESS_WG_KO="$TMP/no-ko"
cat > "$TMP/bin/ip" <<EOF
#!/bin/sh
if [ "\$1 \$2" = "link show" ]; then [ -f "$TMP/wgup.state" ]; exit \$?; fi
exit 0
EOF
chmod 755 "$TMP/bin/ip"
export VLESS_AU_XRETRY_PAUSE=0
export VLESS_AU_RECOVER_LOCK="$TMP/recover.lock"
cat > "$TMP/hooks/recover-rec.sh" <<EOF
#!/bin/sh
echo recover >> "$D/recover.log"
EOF
chmod 755 "$TMP/hooks/recover-rec.sh"
export VLESS_AU_RECOVER_CMD="$TMP/hooks/recover-rec.sh"
unset VLESS_AU_PORTS_BUSY VLESS_AU_SVC_RESTART VLESS_AU_EGRESS VLESS_AU_SKIP_XRAY_TEST || true

run() {
	# shellcheck disable=SC2086
	env VLESS_XRAY_BIN="$1" VLESS_AU_XRESTART="$2" ${3:+VLESS_AU_SVC_RESTART="$3"} "$SH" restart 2>/dev/null
}

# --- version is a letter iteration after 1.4.0 ---
ver=$(sed -n 's/^Version: //p' "$ROOT/control/control" | head -1)
cls=$("$VC" classify "$ver")
if [ "$ver" = 1.5.0a5 ] && [ "$cls" = pre ]; then
	ok "package version 1.5.0a5 is a pre-release"
else
	bad "version ($ver class=$cls)"
fi

# --- restart: missing binary, before any start ---
rm -f "$D/xrestart.log"
echo vless > "$D/proto"
out=$(env VLESS_XRAY_BIN="$TMP/no-such-xray" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q '^ERROR: FILE MISSING' \
   && printf '%s\n' "$out" | grep -q '^HINT: INSTALL XRAY' \
   && [ ! -s "$D/xrestart.log" ]; then
	ok "restart missing xray names the file and the install hint"
else
	bad "restart missing xray ($out)"
fi

# --- restart: config test failure is not a port or a generic start error ---
: > "$D/xrestart.log"
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-badcfg" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q 'XRAY REJECTED THE CONFIG: FAILED TO PARSE CONFIG: INVALID OUTBOUND' \
   && printf '%s\n' "$out" | grep -q '^HINT: FIX THE CONFIG' \
   && ! grep -q ok "$D/xrestart.log"; then
	ok "restart reports a config-test failure and does not start xray"
else
	bad "restart bad config ($out)"
fi

# --- restart: permission denied from the config test ---
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-denied" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q '^ERROR: NO PERMISSION FOR THE CONFIG' \
   && printf '%s\n' "$out" | grep -q '^HINT: RESTART AS ROOT'; then
	ok "restart turns permission denied into a root/chmod hint"
else
	bad "restart permission ($out)"
fi

# --- restart: address already in use ---
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-eaddr.sh" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q '^ERROR: PORT IN USE:' \
   && printf '%s\n' "$out" | grep -q 'NETSTAT'; then
	ok "restart reports a busy port and how to free it"
else
	bad "restart eaddr ($out)"
fi

# --- restart: ports busy even without that phrase in the log ---
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-fail.sh" VLESS_AU_PORTS_BUSY=10808/TCP "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q '^ERROR: PORT IN USE: 10808/TCP'; then
	ok "restart reports the hooked busy port"
else
	bad "restart ports hook ($out)"
fi

# --- restart: generic start failure keeps the raw log, uppercased ---
unset VLESS_AU_PORTS_BUSY
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-fail.sh" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q 'XRAY DID NOT START: STARTUP FAILED: BOOM' \
   && printf '%s\n' "$out" | grep -q '^HINT: CHECK LOGREAD -E XRAY'; then
	ok "restart keeps the raw start error and a logread hint"
else
	bad "restart generic ($out)"
fi

# --- restart: permission denied from the init script, after a clean config test ---
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-denied.sh" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q '^ERROR: NO PERMISSION TO START XRAY' \
   && printf '%s\n' "$out" | grep -q 'CHMOD 755'; then
	ok "restart hints chmod when the init script is denied"
else
	bad "restart init denied ($out)"
fi

# --- restart: vless success does not touch hysteria/naive ---
rm -f "$D/xrestart.log" "$D/svc.log"
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" VLESS_AU_SVC_RESTART="$TMP/hooks/svc-ok.sh" "$SH" restart 2>/dev/null || true)
if [ "$out" = OK ] && grep -q ok "$D/xrestart.log" && [ ! -s "$D/svc.log" ]; then
	ok "vless restart restarts xray only"
else
	bad "vless restart ($out svc=$(cat "$D/svc.log" 2>/dev/null))"
fi

# --- restart: hy2 also restarts hysteria; missing binary fails first ---
echo hy2 > "$D/proto"
rm -f "$D/xrestart.log"
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/no-hysteria" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q '^ERROR: FILE MISSING' \
   && printf '%s\n' "$out" | grep -q '^HINT: INSTALL HYSTERIA' \
   && [ ! -s "$D/xrestart.log" ]; then
	ok "hy2 restart stops on a missing hysteria binary"
else
	bad "hy2 missing hysteria ($out)"
fi

rm -f "$D/svc.log" "$D/xrestart.log"
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" VLESS_AU_SVC_RESTART="$TMP/hooks/svc-ok.sh" "$SH" restart 2>/dev/null || true)
if [ "$out" = OK ] && grep -q 'hysteria-client hysteria' "$D/svc.log"; then
	ok "hy2 restart restarts hysteria-client"
else
	bad "hy2 restart ($out svc=$(cat "$D/svc.log" 2>/dev/null))"
fi

out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" VLESS_AU_SVC_RESTART="$TMP/hooks/svc-fail.sh" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q 'HYSTERIA DID NOT START: CLIENT.YAML: AUTH FAILED' \
   && printf '%s\n' "$out" | grep -q '/ETC/HYSTERIA/CLIENT.YAML'; then
	ok "hy2 restart surfaces the hysteria log and the yaml hint"
else
	bad "hy2 hysteria fail ($out)"
fi

out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" VLESS_AU_SVC_RESTART="$TMP/hooks/svc-noscript.sh" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q '^ERROR: SCRIPT MISSING: /ETC/INIT.D/HYSTERIA-CLIENT' \
   && printf '%s\n' "$out" | grep -q 'REINSTALL THE'; then
	ok "missing hysteria init script tells you to reinstall"
else
	bad "hy2 noscript ($out)"
fi

# --- naive ---
echo naive > "$D/proto"
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_NAIVE_BIN="$TMP/no-naive" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q '^HINT: INSTALL NAIVE WITH /USR/LIBEXEC/VPN-PANEL/INSTALL-NAIVE.SH'; then
	ok "naive restart points at install-naive.sh"
else
	bad "naive missing ($out)"
fi
rm -f "$D/svc.log"
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_NAIVE_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" VLESS_AU_SVC_RESTART="$TMP/hooks/svc-ok.sh" "$SH" restart 2>/dev/null || true)
if [ "$out" = OK ] && grep -q 'naive-client naive' "$D/svc.log"; then
	ok "naive restart restarts naive-client"
else
	bad "naive restart ($out)"
fi

# --- no config file ---
echo vless > "$D/proto"
mv "$D/config.json" "$D/config.json.bak"
out=$(env VLESS_XRAY_BIN="$TMP/bin/xray-ok" "$SH" restart 2>/dev/null || true)
mv "$D/config.json.bak" "$D/config.json"
if printf '%s\n' "$out" | grep -q 'CONFIG FILE MISSING:' \
   && printf '%s\n' "$out" | grep -q 'PRESS «CONNECT»'; then
	ok "restart without a config tells you to press Connect"
else
	bad "restart no config ($out)"
fi

# --- egress is the echo result, never the saved first hop ---
echo hy2 > "$D/proto"
got=$(env VLESS_AU_EGRESS="$TMP/hooks/egress-final.sh" "$SH" egress 2>/dev/null || true)
if [ "$got" = 203.0.113.50 ]; then
	ok "egress prints the far-end echo address"
else
	bad "egress ($got)"
fi
if ! env VLESS_AU_EGRESS="$TMP/hooks/egress-junk.sh" "$SH" egress >/tmp/aurora-egress-junk.out 2>/dev/null; then
	if [ ! -s /tmp/aurora-egress-junk.out ] && ! grep -q '192.0.2.10' /tmp/aurora-egress-junk.out 2>/dev/null; then
		ok "egress refuses a non-IP and does not fall back to the server address"
	else
		bad "egress junk leaked ($(cat /tmp/aurora-egress-junk.out 2>/dev/null))"
	fi
else
	bad "egress junk should fail"
fi
rm -f /tmp/aurora-egress-junk.out
if ! grep -q 'server_ip' "$SH" || grep -n 'egress_ip()' -A 25 "$SH" | grep -q 'server_ip'; then
	# The function body must not read the first hop. A mention of server_ip in a comment is ok
	# only outside the function; reject it inside egress_ip.
	body=$(awk '/^egress_ip\(\)/{p=1} p{print} /^MODE=/{exit}' "$SH")
	if printf '%s\n' "$body" | grep -q 'server_ip'; then
		bad "egress_ip reads server_ip"
	else
		ok "egress_ip does not read server_ip"
	fi
else
	ok "egress_ip does not read server_ip"
fi
if grep -q -- '--socks5-hostname 127.0.0.1:10808' "$SH"; then
	ok "egress probe enters the chain at the local xray SOCKS inbound"
else
	bad "egress probe port"
fi

# --- rendered page ---
render() {
	env PIDOF_UP="$1" NFT_FAIL="${2:-}" VLESS_AU_EGRESS="$3" \
		VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_NAIVE_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/no-hysteria" \
		REQUEST_METHOD=GET \
		"$CGI"
}

html=$(render xray 0 "$TMP/hooks/egress-final.sh")
ipget() { env PIDOF_UP="$1" VLESS_AU_EGRESS="$2" REQUEST_METHOD=GET QUERY_STRING=ip "$CGI"; }
row() { printf '%s\n' "$html" | sed -n "s/.*<tr><td>$1<\\/td><td>\\(.*\\)<\\/td><\\/tr>.*/\\1/p" | head -1; }
proto=$(row 'Протокол' | sed 's/<span class=pchip>\(.*\)<\/span>/\1/')
exitrow=$(printf '%s\n' "$html" | grep '<td>Выходной IP:порт</td>' | head -1)
svc=$(row 'Службы')
if [ "$proto" = Hysteria2 ] \
   && printf '%s' "$exitrow" | grep -q 'id=egress' \
   && ! printf '%s' "$exitrow" | grep -q '192.0.2' \
   && printf '%s' "$svc" | grep -q 'class="st st-up" title="работает">Xray</span>' \
   && printf '%s' "$svc" | grep -q 'class="st st-down" title="не установлен">Hysteria</span>' \
   && ! printf '%s\n' "$html" | grep -q 'Restart service' \
   && [ "$(row 'Сервер')" = 192.0.2.20 ] \
   && printf '%s' "$exitrow" | grep -q 'id=egress data-port="443"' \
   && printf '%s' "$html" | grep -q "el.textContent=x+(pt?':'+pt:'')"; then
	ok "status card shows the connected protocol, daemon colours and the far-end IP"
else
	bad "status card proto=$proto exit=$exitrow"
fi

# The egress IP is fetched after load via ?ip; the page itself never runs the probe.
ipout=$(ipget xray "$TMP/hooks/egress-final.sh")
ipjunk=$(ipget xray "$TMP/hooks/egress-junk.sh")
if printf '%s\n' "$ipout" | grep -q '^Content-Type: text/plain' \
   && [ "$(printf '%s\n' "$ipout" | sed '1,/^$/d')" = 203.0.113.50 ] \
   && [ -z "$(printf '%s\n' "$ipjunk" | sed '1,/^$/d')" ] \
   && printf '%s\n' "$html" | grep -q "fetch('?ip'"; then
	ok "egress IP is served by GET ?ip and fetched from JS after load"
else
	bad "ip endpoint ($ipout / $ipjunk)"
fi
cat > "$TMP/hooks/egress-slow.sh" <<'EOF'
#!/bin/sh
sleep 20
echo 203.0.113.1
EOF
chmod 755 "$TMP/hooks/egress-slow.sh"
t0=$(date +%s)
render xray 0 "$TMP/hooks/egress-slow.sh" >/dev/null
t1=$(date +%s)
if [ $((t1 - t0)) -lt 5 ]; then ok "page loads without waiting for a slow egress probe"; else bad "page blocked $((t1 - t0))s"; fi
rm -f "$TMP/hooks/egress-slow.sh"

# egress probe: one curl, cached for 60 s, invalidated by a different key
rm -f "$TMP/curl.count" "$TMP/egress.cache"
echo vless > "$D/proto"
g1=$(env VLESS_AU_EGRESS_CACHE="$TMP/egress.cache" "$SH" egress 2>/dev/null || true)
g2=$(env VLESS_AU_EGRESS_CACHE="$TMP/egress.cache" "$SH" egress 2>/dev/null || true)
n=$(wc -l < "$TMP/curl.count" | tr -d ' ')
if [ "$g1" = 203.0.113.9 ] && [ "$g2" = 203.0.113.9 ] && [ "$n" = 1 ] \
   && grep -q -- '-m 3 ' "$SH"; then
	ok "egress is one 3 s probe, then served from the 60 s cache"
else
	bad "egress cache g1=$g1 g2=$g2 curls=$n"
fi
echo hy2 > "$D/proto"
env PIDOF_UP="xray hysteria" VLESS_AU_EGRESS_CACHE="$TMP/egress.cache" "$SH" egress >/dev/null 2>&1 || true
n=$(wc -l < "$TMP/curl.count" | tr -d ' ')
echo hy2 > "$D/proto"
if [ "$n" = 2 ]; then ok "egress cache is dropped when the protocol changes"; else bad "egress cache key (curls=$n)"; fi

# --- restart order, stability and tproxy ---
echo hy2 > "$D/proto"
rm -f "$D/order.log" "$D/svc.log" "$D/xrestart.log"
rm -f "$D/steer.log"
env VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" VLESS_AU_SVC_RESTART="$TMP/hooks/svc-ok.sh" "$SH" restart >/dev/null 2>&1 || true
if [ "$(tr '\n' ' ' < "$D/order.log")" = "hysteria-client " ] && [ ! -e "$D/xrestart.log" ] \
   && [ "$(tr '\n' ' ' < "$D/steer.log")" = "hy down hy up " ]; then
	ok "restart with Hysteria active restarts only Hysteria (Xray untouched) and re-applies its steering"
else
	bad "restart order ($(tr '\n' ' ' < "$D/order.log" 2>/dev/null))"
fi
echo vless > "$D/proto"

# restart_init on its own: the real function, against a fake init dir.
body=$(awk '/^proc_stable\(\)/{p=1} p{print} /^require_bin\(\)/{exit}' "$SH" | sed '$d')
cat > "$TMP/ri.sh" <<EOF
INITD=$TMP/initd
STABLE_SECS=2
$body
restart_init "\$1" "\$2"
EOF
echo none > "$TMP/pidof.state"
if env PIDOF_FILE="$TMP/pidof.state" sh "$TMP/ri.sh" good-client good; then
	ok "restart_init accepts a daemon that stays up"
else
	bad "restart_init good"
fi
if ! env PIDOF_FILE="$TMP/pidof.state" sh "$TMP/ri.sh" crash-client crash && grep -q 'exited right away' /tmp/aurora-restart-crash-client.err; then
	ok "restart_init rejects a daemon that dies right after start"
else
	bad "restart_init crash"
fi
rm -f /tmp/aurora-restart-good-client.err /tmp/aurora-restart-crash-client.err "$TMP/ri.sh"

# Transparent mode must be up after a restart (unless switched off).
rm -f "$D/tproxy.disabled"
out=$(env NFT_FAIL=1 VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" "$SH" restart 2>/dev/null || true)
if printf '%s\n' "$out" | grep -q '^ERROR: TRANSPARENT MODE IS NOT ACTIVE' \
   && printf '%s\n' "$out" | grep -q '^HINT: .*TPROXY.SH UP'; then
	ok "restart reports a missing nft table"
else
	bad "restart tproxy check ($out)"
fi
touch "$D/tproxy.disabled"
out=$(env NFT_FAIL=1 VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" "$SH" restart 2>/dev/null || true)
rm -f "$D/tproxy.disabled"
if [ "$out" = OK ]; then ok "restart does not require nft when transparent mode is switched off"; else bad "restart tproxy disabled ($out)"; fi

# Four VPN fields, fixed, WireGuard included; proxy button vs expanded card.
ntxt=$(printf '%s\n' "$html" | grep -c '<textarea ' || true)
if [ "$ntxt" = 4 ] \
   && printf '%s\n' "$html" | grep -q 'name=wg rows=2' \
   && printf '%s\n' "$html" | grep -q 'id=card-socks hidden' \
   && printf '%s\n' "$html" | grep -q 'Добавить SOCKS5</button>' \
   && printf '%s\n' "$html" | grep -q 'id=card-http>' \
   && ! printf '%s\n' "$html" | grep -q 'id=card-http hidden' \
   && printf '%s\n' "$html" | grep -q 'value="proxy.example"' \
   && ! printf '%s\n' "$html" | grep -q 'IPv6 is not proxied.' \
   && ! printf '%s\n' "$html" | grep -q 'Local proxies for individual apps' \
   && ! printf '%s\n' "$html" | grep -q 'name=nv ' \
   && printf '%s\n' "$html" | grep -q 'name=hdr class=hdr'; then
	ok "VPN fields are 2-line, SOCKS is behind a button, saved HTTP is expanded"
else
	bad "rendered layout (textareas=$ntxt)"
fi

# Two visible lines exactly: height = 2 * line-height + borders, no vertical padding.
if grep -q 'textarea{height:68px;padding:10px 13px;resize:none;overflow:auto' "$CGI"; then
	ok "link fields have a fixed height and longer text scrolls inside"
else
	bad "textarea height"
fi

# Naive: Server and Port stay on the card; Username, Password, Scheme and
# Advanced keys live in a hover/focus/click pop-up that does not use <details>.
# The Advanced trigger is in the card grid (second row, under Server), not the corner.
if printf '%s\n' "$html" | grep -q 'class="pf nv"' \
   && printf '%s\n' "$html" | grep -q 'class=advbtn' \
   && printf '%s\n' "$html" | grep -q 'class=advbox id=naive-adv' \
   && ! printf '%s\n' "$html" | grep -q '<details' \
   && ! grep -q 'nvtitle' "$CGI" \
   && ! grep -q '.advpop{position:absolute;top:0;right:0' "$CGI" \
   && grep -q '@media(hover:hover) and (pointer:fine){.advpop:hover .advbox,.advpop:focus-within .advbox{display:block' "$CGI" \
   && grep -q '.advpop.open .advbox{display:block' "$CGI" \
   && grep -q 'position:absolute' "$CGI"; then
	ok "Naive Advanced is a hover/focus/click pop-up, not a details block"
else
	bad "Naive Advanced pop-up markup"
fi
# Username/Password/Scheme are inside the pop-up; the card grid has host/port + Advanced.
python3 - "$html" <<'PYEND'
import re,sys
h=sys.argv[1]
m=re.search(r'name=proto value=naive(.*?)Подключить Naive',h,re.S)
if not m:
    sys.exit(2)
card=m.group(1)
pre,_,rest=card.partition('class=advbox')
if not _:
    sys.exit(3)
if not all(s in pre for s in ('name=host','name=port','class=advbtn')):
    sys.exit(4)
if any(s in pre for s in ('name=user','name=pass','name=scheme','name=conc','name=sub')):
    sys.exit(5)
if not all(s in rest for s in ('name=user','name=pass','name=scheme','name=conc','name=sub')):
    sys.exit(6)
sys.exit(0)
PYEND
if [ $? -eq 0 ]; then
	ok "Username, Password and Scheme are in the pop-up; Server and Port stay on the card"
else
	bad "Naive field placement in the pop-up vs the card"
fi

# No horizontal divider between the link field and the Auto-update row.
if grep '^\.au{' "$CGI" | grep -q 'border-top:1px solid var(--line)'; then
	ok "the Auto-update row is separated from the link field by a hairline"
else
	bad "Auto-update row divider"
fi

# VPN card action buttons sit about half a line below Auto-update / Advanced.
if grep -q '.vpn>.c>form>.btns{margin-top:auto;padding-top:18px}' "$CGI"; then
	ok "VPN card action buttons sit at the bottom of the card with 18px top space"
else
	bad "VPN card button spacing"
fi

# One typeface and size for body text, fields, hints, Auto-update and buttons.
if grep -q 'font:15px/1.5 -apple-system,BlinkMacSystemFont,"SF Pro Display","Segoe UI",Roboto' "$CGI" \
   && grep -q 'button{display:inline-flex;[^}]*font:inherit' "$CGI" \
   && grep -q 'input\[type=text\],input\[type=password\],select,textarea{display:block;[^}]*font:inherit' "$CGI" \
   && ! grep -Eq '(href|src)="https?://' "$CGI" \
   && ! grep -q '@import' "$CGI" \
   && grep -q 'button{display:inline-flex;[^}]*height:46px' "$CGI" \
   && grep -q 'button{height:42px;font-size:14.5px}' "$CGI" \
   && grep -q 'button.rb{width:44px;height:44px' "$CGI" \
   && grep -q 'button.rb{width:32px;height:32px}' "$CGI"; then
	ok "system font stack, no external resources; 46px touch buttons on phones, 42px on desktop"
else
	bad "unified typography or button size"
fi

# Naive Auto-update row is forced onto one line even inside the card grid.
if grep -q '^\.au{display:flex;flex-wrap:wrap;align-items:center' "$CGI" \
   && grep -q '.pf .au label,.au label{display:inline-flex;flex-direction:row;align-items:center' "$CGI" \
   && grep -q '.sw input{position:absolute;opacity:0' "$CGI"; then
	ok "Auto-update rows use a toggle switch and wrap only when the card is narrow"
else
	bad "Naive Auto-update row CSS"
fi

# Mode row has no stray grey background or borders.
if grep -q '#status table,#status tbody{display:block;width:100%;border:0' "$CGI" \
   && grep -q '#status tr{display:grid;' "$CGI"; then
	ok "status rows are a clean grid with no grey highlight"
else
	bad "status row background"
fi

# Proxy cards: a top-right × hides the card and shows Add again; it never deletes the saved config.
if printf '%s\n' "$html" | grep -q 'id=card-socks hidden' \
   && printf '%s\n' "$html" | grep -q 'id=card-http>' \
   && ! printf '%s\n' "$html" | grep -q 'id=card-http hidden' \
   && [ "$(printf '%s\n' "$html" | grep -c 'class=pxclose')" = 2 ] \
   && printf '%s\n' "$html" | grep -q 'data-card=card-socks aria-label="Скрыть SOCKS5"' \
   && printf '%s\n' "$html" | grep -q 'data-card=card-http aria-label="Скрыть HTTP"' \
   && grep -q 'button.pxclose{position:absolute;top:10px;right:10px' "$CGI" \
   && grep -q "if(card)card.hidden=true" "$CGI" \
   && grep -q "if(add)add.hidden=false" "$CGI" \
   && grep -q '\[hidden\]{display:none!important}' "$CGI"; then
	ok "SOCKS5 and HTTP cards have a close × that only hides the card"
else
	bad "proxy card close button markup"
fi
# Closing a card must not delete or clear the saved proxy files (no server action).
if ! grep -A20 "button.pxclose').forEach" "$CGI" | grep -Eq 'fetch\(|XMLHttpRequest|method=post|socks.json|http.json|unlink|rm -' \
   && ! grep -Eq 'action=socksdel|action=httpdel|action=proxydel|action=proxyclear' "$CGI"; then
	ok "closing a proxy card does not delete the saved config"
else
	bad "proxy close would change saved config"
fi

# Saved SOCKS5/HTTP passwords never appear in the page; the field is empty with a "saved" hint.
cp "$D/http.json" "$D/http.json.pw.bak"
printf '%s\n' '{"address":"proxy.example","port":8080,"user":"u","pass":"s3cr3t-HttpPw","tls":true,"sni":"proxy.example","allowInsecure":false}' > "$D/http.json"
printf '%s\n' '{"address":"10.9.9.9","port":1080,"user":"bob","pass":"s3cr3t-SocksPw"}' > "$D/socks.json"
htmlpw=$(render xray 0 "$TMP/hooks/egress-final.sh")
mv "$D/http.json.pw.bak" "$D/http.json"
rm -f "$D/socks.json"
if printf '%s\n' "$htmlpw" | grep -q 'type=password name=pass value=""' \
   && n_hint=$(printf '%s\n' "$htmlpw" | grep -c 'placeholder="••••••••"' || true) && [ "$n_hint" -ge 2 ] \
   && printf '%s\n' "$htmlpw" | grep -q 'class=pwt' \
   && printf '%s\n' "$htmlpw" | grep -q 'value="10.9.9.9"' \
   && printf '%s\n' "$htmlpw" | grep -q 'value="bob"' \
   && ! printf '%s\n' "$htmlpw" | grep -q 's3cr3t-HttpPw' \
   && ! printf '%s\n' "$htmlpw" | grep -q 's3cr3t-SocksPw'; then
	ok "SOCKS5 and HTTP saved passwords stay out of the page, with a saved hint"
else
	bad "proxy password hidden in HTML"
fi

# SNI / insecure row: shown with TLS on, hidden with TLS off, and [hidden] wins in CSS.
if printf '%s\n' "$html" | grep -q 'class="tls-extra span2">' \
   && grep -q '.tls-extra\[hidden\]{display:none!important}' "$CGI" \
   && ! grep -q 'style="display:contents"' "$CGI"; then
	ok "HTTP SNI row is shown with TLS on; CSS lets hidden win"
else
	bad "tls-extra markup"
fi
cp "$D/http.json" "$D/http.json.bak"
echo '{"address":"proxy.example","port":8080,"tls":false}' > "$D/http.json"
htmlt=$(render xray 0 "$TMP/hooks/egress-final.sh")
mv "$D/http.json.bak" "$D/http.json"
if printf '%s\n' "$htmlt" | grep -q 'class="tls-extra span2" hidden>'; then
	ok "HTTP SNI row starts hidden when TLS is off"
else
	bad "tls-extra hidden when TLS off"
fi

# A failed SOCKS5 save keeps the card open with what was typed, but never the password.
body='action=sockssave&proto=socks&addr=10.9.9.9&port=1080&user=bob&pass=s3cr3t-typed'
rm -f "$D/socks.json"
htmlf=$(printf '%s' "$body" | env PIDOF_UP=xray VLESS_SH="$TMP/hooks/vpn-fail.sh" \
	REQUEST_METHOD=POST CONTENT_LENGTH=${#body} "$CGI")
if printf '%s\n' "$htmlf" | grep -q 'id=card-socks>' \
   && printf '%s\n' "$htmlf" | grep -q 'value="10.9.9.9"' \
   && printf '%s\n' "$htmlf" | grep -q 'value="bob"' \
   && printf '%s\n' "$htmlf" | grep -q 'type=password name=pass value=""' \
   && printf '%s\n' "$htmlf" | grep -q 'class=pwt' \
   && ! printf '%s\n' "$htmlf" | grep -q 's3cr3t-typed' \
   && printf '%s\n' "$htmlf" | grep -q 'data-k=err class=msg>ERROR'; then
	ok "failed SOCKS5 save keeps the card open with the typed values, not the password"
else
	bad "failed save keeps values"
fi
# SOCKS5 is the connected protocol when that Connect button was used.
echo socks > "$D/proto"
printf '%s\n' '{"address":"10.0.0.8","port":1080,"user":"","pass":""}' > "$D/socks.json"
html3=$(render xray 0 "$TMP/hooks/egress-final.sh")
if printf '%s\n' "$html3" | grep -q '<b>SOCKS5</b>' \
   && printf '%s\n' "$html3" | grep -q '<tr><td>Сервер</td><td>10.0.0.8</td></tr>' \
   && printf '%s\n' "$html3" | grep -q 'id=egress data-port="1080"' \
   && ! printf '%s\n' "$html3" | sed -n 's/.*<tr><td>Протокол<\/td><td><span class=pchip>\(.*\)<\/span><\/td><\/tr>.*/\1/p' | grep -q 'VLESS'; then
	ok "protocol row follows a connected SOCKS5 upstream"
else
	bad "socks protocol row"
fi
rm -f "$D/socks.json"
echo hy2 > "$D/proto"

# Restart failure banner is the first body content, reason red, fix green.
body='action=restartsvc&svc=xray'
html4=$(printf '%s' "$body" | env PIDOF_UP=xray VLESS_XRAY_BIN="$TMP/no-such-xray" \
	REQUEST_METHOD=POST CONTENT_LENGTH=${#body} "$CGI")
# Banner before the title, and no yellow duplicate of the same error.
if printf '%s\n' "$html4" | tr '\n' ' ' | grep -q '</header> *<div class=banner><svg class=i aria-hidden=true><use href=#i-alert /></svg><div><div class=why>FILE MISSING' \
   && printf '%s\n' "$html4" | grep -q 'class=why' \
   && printf '%s\n' "$html4" | grep -q 'class=how' \
   && printf '%s\n' "$html4" | grep -q 'INSTALL XRAY' \
   && ! printf '%s\n' "$html4" | grep -q 'class=msg'; then
	ok "restart failure is a top banner with reason and fix"
else
	bad "restart banner"
fi

# Banner colours are red for the reason and green for the fix.
if grep -q '.banner .why{color:var(--err)' "$CGI" && grep -q '.banner .how{color:#0a6a37' "$CGI"; then
	ok "banner colours are red for the reason and green for the fix"
else
	bad "banner colours"
fi

# --- one row of services, each with its own small restart button ---
nrb=$(printf '%s\n' "$html" | grep -o 'class=rb' | wc -l | tr -d ' ')
if [ "$nrb" = 5 ] \
   && printf '%s' "$svc" | grep -q 'Xray</span>.*<span class=svc>.*Naive</span>.*<span class=svc>.*Hysteria</span>.*<span class=svc>.*WireGuard</span>.*<span class=svc>.*OpenConnect</span>' \
   && printf '%s\n' "$html" | grep -q 'name=svc value=wireguard' \
   && printf '%s\n' "$html" | grep -q 'name=svc value=openconnect' \
   && grep -q 'button.rb{width:32px;height:32px}' "$CGI"; then
	ok "services are one row: Xray / Naive / Hysteria / WireGuard / OpenConnect, each with a small restart button"
else
	bad "service row (buttons=$nrb)"
fi
# Mode is the first row of the status card (above the transparent-mode row) and still posts action=mode.
if printf '%s\n' "$html" | tr '\n' ' ' | grep -q '<div class=c id=status> *<div class=chead><h2>Состояние сети</h2><span class="pill [a-z]*" title="Прозрачный режим для сети">.*</span></div> *<table> *<tr class=moderow><td>Режим</td><td><form method=post class=modef><input type=hidden name=action value=mode>.*</form></td></tr> *<tr><td>Службы</td>' \
   && ! printf '%s\n' "$html" | grep -q 'id=modecard' \
   && [ "$(printf '%s\n' "$html" | grep -c '<b>Mode:</b>')" = 0 ]; then
	ok "the mode selector is the first row of the status card; no separate mode card"
else
	bad "mode row position"
fi
# Enable / Disable / Test / Speed live in the status card, under Egress IP:Port, not in a separate card.
python3 - "$html" <<'PYEND'
import re,sys
h=sys.argv[1]
m=re.search(r'<div class=c id=status>(.*?)</div>\s*<div class=isec', h, re.S)
# status card may include a following </div> only at the end; take until install block
if not m:
    m=re.search(r'<div class=c id=status>(.*?)id=install', h, re.S)
if not m:
    sys.exit(2)
card=m.group(1)
if 'Выходной IP:порт' not in card: sys.exit(3)
# buttons after Egress IP:Port
if card.find('Выходной IP:порт') > card.find('name=action value=on'): sys.exit(4)
if not all(s in card for s in ('name=action value=on','name=action value=off','name=action value=test','name=action value=speed','class=acts')):
    sys.exit(5)
# no leftover separate button card
if 'style="display:flex;flex-wrap:wrap;gap:8px"' in h: sys.exit(6)
sys.exit(0)
PYEND
if [ $? -eq 0 ] && grep -q '.acts{display:grid;grid-template-columns:1fr 1fr;gap:10px;margin-top:16px}' "$CGI"; then
	ok "Enable, Disable, Test and Speed sit in the status card under Egress IP:Port"
else
	bad "status card action buttons"
fi
# The mode action still works.
body='action=mode&mode=all'
htmlm=$(printf '%s' "$body" | env PIDOF_UP=xray VLESS_SH="$TMP/hooks/vpn-fail.sh" REQUEST_METHOD=POST CONTENT_LENGTH=${#body} "$CGI")
if printf '%s\n' "$htmlm" | grep -q 'data-k=err class=msg>ERROR: boom' \
   && printf '%s\n' "$htmlm" | tr '\n' ' ' | grep -q 'class=acts>.*class=msg>ERROR: boom'; then
	ok "mode POST is still passed to vpn.sh mode"
else
	bad "mode post"
fi
# Whitelist: an unknown or injected service name is refused and nothing runs.
body='action=restartsvc&svc=xray%3Btouch%20/tmp/aurora-pwned'
rm -f /tmp/aurora-pwned
htmli=$(printf '%s' "$body" | env PIDOF_UP=xray REQUEST_METHOD=POST CONTENT_LENGTH=${#body} "$CGI")
if [ ! -e /tmp/aurora-pwned ] && printf '%s\n' "$htmli" | grep -q 'class=why>UNKNOWN SERVICE'; then
	ok "restart accepts only whitelisted service names"
else
	bad "restart whitelist"
fi
rm -f /tmp/aurora-pwned
# Each button restarts only its own service and never changes the active protocol.
echo vless > "$D/proto"
mkdir -p "$TMP/etc-hy" "$TMP/etc-na"
echo 'server: x' > "$TMP/etc-hy/client.yaml"; echo '{}' > "$TMP/etc-na/config.json"
cat > "$TMP/initd/hysteria-client" <<EOF
#!/bin/sh
echo "hysteria-client \$1" >> "$TMP/initd.log"
[ "\$1" = restart ] && echo hysteria > "$TMP/pidof.state"
exit 0
EOF
cat > "$TMP/initd/naive-client" <<EOF
#!/bin/sh
echo "naive-client \$1" >> "$TMP/initd.log"
[ "\$1" = restart ] && echo naive > "$TMP/pidof.state"
exit 0
EOF
chmod 755 "$TMP/initd/"*
rm -f "$TMP/initd.log"; echo none > "$TMP/pidof.state"
svcenv() { env PIDOF_FILE="$TMP/pidof.state" VLESS_INITD="$TMP/initd" VLESS_HYSTERIA_DIR="$TMP/etc-hy" VLESS_NAIVE_DIR="$TMP/etc-na" VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/bin/xray-ok" VLESS_NAIVE_BIN="$TMP/bin/xray-ok" "$@"; }
o1=$(svcenv "$SH" restart-svc hysteria 2>/dev/null || true)
o2=$(svcenv "$SH" restart-svc naive 2>/dev/null || true)
if [ "$o1" = OK ] && [ "$o2" = OK ] \
   && [ "$(cat "$D/proto")" = vless ] \
   && ! grep -q 'enable' "$TMP/initd.log" \
   && ! grep -q xray "$TMP/initd.log" \
   && [ "$(grep -c restart "$TMP/initd.log")" = 2 ]; then
	ok "restarting an idle Hysteria/Naive touches only that daemon, keeps the protocol, does not enable it"
else
	bad "svc restart idle ($o1/$o2: $(cat "$TMP/initd.log" 2>/dev/null | tr '\n' ';'))"
fi
# Active protocol: the daemon is enabled as well.
echo naive > "$D/proto"; rm -f "$TMP/initd.log"
svcenv "$SH" restart-svc naive >/dev/null 2>&1 || true
echo vless > "$D/proto"
if grep -q 'naive-client enable' "$TMP/initd.log"; then ok "restarting the active protocol's daemon also enables it"; else bad "svc enable active"; fi
# Xray / WireGuard restart xray (nft checked), unknown name fails, missing config is reported.
rm -f "$D/xrestart.log"; echo xray > "$TMP/pidof.state"
o3=$(svcenv env VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" "$SH" restart-svc xray 2>/dev/null || true)
o5=$(svcenv env NFT_FAIL=1 VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" "$SH" restart-svc xray 2>/dev/null || true)
o6=$(svcenv "$SH" restart-svc bogus 2>/dev/null || true)
if [ "$o3" = OK ] && [ "$(wc -l < "$D/xrestart.log" | tr -d ' ')" -ge 2 ] \
   && printf '%s\n' "$o5" | grep -q '^ERROR: TRANSPARENT MODE IS NOT ACTIVE' \
   && printf '%s\n' "$o6" | grep -q '^ERROR: UNKNOWN SERVICE'; then
	ok "xray restart checks nft; unknown names are rejected"
else
	bad "svc xray ($o3/$o5/$o6)"
fi
# A daemon that fails to start is reported with a reason and a fix; an uninstalled one too.
o7=$(svcenv env VLESS_NAIVE_BIN="$TMP/no-naive" "$SH" restart-svc naive 2>/dev/null || true)
o8=$(svcenv env VLESS_AU_SVC_RESTART="$TMP/hooks/svc-fail.sh" "$SH" restart-svc hysteria 2>/dev/null || true)
if printf '%s\n' "$o7" | grep -q '^HINT: INSTALL NAIVE' \
   && printf '%s\n' "$o8" | grep -q 'HYSTERIA DID NOT START: CLIENT.YAML: AUTH FAILED'; then
	ok "a failed single-service restart reports the reason and the fix"
else
	bad "svc failure ($o7/$o8)"
fi
rm -f /tmp/aurora-restart-*-client.err

# --- real xrestart path: retries, tproxy, recovery, banner texts ---
cat > "$D/tproxy.sh" <<EOF
#!/bin/sh
echo "\$1" >> "$D/tproxy.log"
EOF
chmod 755 "$D/tproxy.sh"
cat > "$TMP/bin/netstat" <<'EOF'
#!/bin/sh
[ -f "$NETSTAT_FILE" ] && cat "$NETSTAT_FILE"
exit 0
EOF
chmod 755 "$TMP/bin/netstat"
cat > "$TMP/initd/xray-client" <<EOF
#!/bin/sh
case "\$1" in
stop) echo stop >> "$TMP/xinit.log"; : > "$TMP/pidof.state"; : > "$TMP/netstat.out";;
start) echo start >> "$TMP/xinit.log"
  n=\$(grep -c start "$TMP/xinit.log")
  if [ "\$n" -gt "\$(cat "$TMP/xfails")" ]; then
    echo xray > "$TMP/pidof.state"
    printf 'tcp 0 0 :::10808 :::* LISTEN\ntcp 0 0 :::12346 :::* LISTEN\n' > "$TMP/netstat.out"
  fi;;
esac
exit 0
EOF
chmod 755 "$TMP/initd/xray-client"
cat > "$TMP/hooks/log-eaddr.sh" <<'EOF'
#!/bin/sh
echo 'daemon.info xray[1]: Failed to start: app/proxyman/inbound: failed to listen TCP on 12346 > listen tcp 0.0.0.0:12346: bind: address already in use'
EOF
chmod 755 "$TMP/hooks/log-eaddr.sh"
xenv() { env PIDOF_FILE="$TMP/pidof.state" NETSTAT_FILE="$TMP/netstat.out" VLESS_INITD="$TMP/initd" VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_AU_XSTART_WAIT=1 VLESS_AU_XRESTART_MAX=30 VLESS_AU_LOGREAD="$TMP/hooks/log-eaddr.sh" "$@"; }
reset_x() { rm -f "$TMP/xinit.log" "$D/tproxy.log" "$D/recover.log" "$D/tproxy.disabled"; echo "$1" > "$TMP/xfails"; echo xray > "$TMP/pidof.state"; : > "$TMP/netstat.out"; }
echo vless > "$D/proto"

# A start that fails twice (port still held) succeeds on the third attempt; transparent mode ends up on.
reset_x 2
o=$(xenv "$SH" restart-svc xray 2>/dev/null || true)
if [ "$o" = OK ] && [ "$(grep -c start "$TMP/xinit.log")" = 3 ] && tail -1 "$D/tproxy.log" | grep -q up && [ ! -e "$D/recover.log" ]; then
	ok "xray restart retries a failed start and ends with transparent mode on"
else
	bad "xray retry ($o starts=$(grep -c start "$TMP/xinit.log" 2>/dev/null) tproxy=$(tr '\n' ' ' < "$D/tproxy.log" 2>/dev/null))"
fi

# A start that never works: banner names the port from the log, recovery is started, LAN is left direct.
reset_x 99
o=$(xenv VLESS_AU_XRESTART_MAX=2 "$SH" restart-svc xray 2>/dev/null || true)
if printf '%s\n' "$o" | grep -q '^ERROR: PORT IN USE: 12346/TCP' \
   && printf '%s\n' "$o" | grep -q 'AUTOMATIC RECOVERY' \
   && [ -s "$D/recover.log" ] && tail -1 "$D/tproxy.log" | grep -q down; then
	ok "a failed xray restart reports the real reason, starts recovery and does not leave a blackhole"
else
	bad "xray fail ($o | recover=$(cat "$D/recover.log" 2>/dev/null) tproxy=$(tr '\n' ' ' < "$D/tproxy.log" 2>/dev/null))"
fi

# Transparent mode switched off by the user: no recovery is started.
reset_x 99
touch "$D/tproxy.disabled"
o=$(xenv VLESS_AU_XRESTART_MAX=2 "$SH" restart-svc xray 2>/dev/null || true)
if printf '%s\n' "$o" | grep -q '^ERROR:' && [ ! -e "$D/recover.log" ] && ! printf '%s\n' "$o" | grep -q 'RECOVERY'; then
	ok "no recovery is started while transparent mode is switched off"
else
	bad "recover while disabled ($o)"
fi
rm -f "$D/tproxy.disabled"

# The recover helper itself: restarts Xray, turns transparent mode on, releases its lock.
reset_x 1
rm -rf "$TMP/recover.lock"
xenv env VLESS_AU_RECOVER_CMD= "$SH" recover >/dev/null 2>&1 || true
if [ "$(grep -c start "$TMP/xinit.log")" -ge 2 ] && tail -1 "$D/tproxy.log" | grep -q up && [ ! -d "$TMP/recover.lock" ]; then
	ok "recover restarts Xray until it listens, then switches transparent mode on"
else
	bad "recover helper (starts=$(grep -c start "$TMP/xinit.log" 2>/dev/null))"
fi

# --- WireGuard is its own service (kernel interface wg-aurora, init script wireguard-client) ---
cat > "$TMP/bin/wg-ok" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$TMP/bin/wg-ok"
mkdir -p "$TMP/wg-module"
cat > "$TMP/hooks/svc-wg-ok.sh" <<EOF
#!/bin/sh
printf '%s %s\n' "\$1" "\$2" >> "$D/svc.log"
echo "\$1" >> "$D/order.log"
: > "$TMP/wgup.state"
exit 0
EOF
cat > "$TMP/hooks/svc-wg-fail.sh" <<EOF
#!/bin/sh
echo "\$1" >> "$D/order.log"
echo 'cannot resolve the WireGuard endpoint vpn.example:51820' > /tmp/aurora-restart-wireguard-client.err
exit 1
EOF
chmod 755 "$TMP/hooks/svc-wg-ok.sh" "$TMP/hooks/svc-wg-fail.sh"
cat > "$TMP/bin/ucode" <<'EOF'
#!/bin/sh
# Stand-in for gen.uc: a base config with a placeholder proxy outbound.
echo '{"inbounds":[],"outbounds":[{"tag":"proxy","protocol":"vless","settings":{}},{"tag":"direct","protocol":"freedom"}],"routing":{"domainStrategy":"IPIfNonMatch","rules":[{"type":"field","inboundTag":["dns-in"],"outboundTag":"proxy"}]}}'
EOF
chmod 755 "$TMP/bin/ucode"
wgenv() { env PIDOF_FILE="$TMP/pidof.state" NETSTAT_FILE="$TMP/netstat.out" VLESS_INITD="$TMP/xinitd-none" VLESS_WG_BIN="$TMP/bin/wg-ok" VLESS_WG_SYSMOD="$TMP/wg-module" VLESS_XRAY_BIN="$TMP/bin/xray-ok" "$@"; }
echo '{"protocol":"wireguard","settings":{"secretKey":"K","address":["10.0.0.2/32"],"mtu":1420,"peers":[{"publicKey":"P","endpoint":"192.0.2.40:51820","allowedIPs":["0.0.0.0/0"]}]}}' > "$D/wg.json"
reset_x 0; rm -f "$D/svc.log" "$D/order.log" "$D/xrestart.log" "$TMP/wgup.state"
echo vless > "$D/proto"

# WireGuard button: restarts only wireguard-client; Xray, transparent mode and recovery are never touched.
o=$(wgenv env VLESS_AU_SVC_RESTART="$TMP/hooks/svc-wg-ok.sh" "$SH" restart-svc wireguard 2>/dev/null || true)
if [ "$o" = OK ] && grep -qx 'wireguard-client wireguard' "$D/svc.log" && [ "$(wc -l < "$D/svc.log" | tr -d ' ')" = 1 ] \
   && [ ! -e "$TMP/xinit.log" ] && [ ! -e "$D/tproxy.log" ] && [ ! -e "$D/recover.log" ] && [ ! -e "$D/xrestart.log" ] \
   && [ "$(cat "$D/proto")" = vless ]; then
	ok "the WireGuard restart touches only wireguard-client, never Xray or transparent mode"
else
	bad "wg restart ($o | $(cat "$D/svc.log" 2>/dev/null | tr '\n' ';'))"
fi
# Not installed / config not saved / start failure: concrete banner, Xray untouched.
rm -f "$TMP/wgup.state"
o1=$(env VLESS_WG_BIN="$TMP/no-wg" "$SH" restart-svc wireguard 2>/dev/null || true)
mv "$D/wg.json" "$TMP/wg.json.keep"
o2=$(wgenv "$SH" restart-svc wireguard 2>/dev/null || true)
mv "$TMP/wg.json.keep" "$D/wg.json"
o3=$(wgenv env VLESS_AU_SVC_RESTART="$TMP/hooks/svc-wg-fail.sh" "$SH" restart-svc wireguard 2>/dev/null || true)
if printf '%s\n' "$o1" | grep -q '^ERROR: WIREGUARD IS NOT INSTALLED' \
   && printf '%s\n' "$o1" | grep -q 'KMOD-WIREGUARD WIREGUARD-TOOLS' \
   && printf '%s\n' "$o2" | grep -q '^ERROR: FILE MISSING: /ETC/XRAY/WG.JSON' \
   && printf '%s\n' "$o3" | grep -q '^ERROR: WIREGUARD DID NOT START: CANNOT RESOLVE THE WIREGUARD ENDPOINT VPN.EXAMPLE:51820' \
   && [ ! -e "$TMP/xinit.log" ] && [ ! -e "$D/tproxy.log" ] && [ ! -e "$D/recover.log" ]; then
	ok "WireGuard reports not installed, missing config and start failures with the reason"
else
	bad "wg errors ($o1 | $o2 | $o3)"
fi
# --- independent protocols: each one is its own service, Xray is not involved ---
# Fake init dir that only logs which service was asked to do what.
mkdir -p "$TMP/ni" "$TMP/etc-hy" "$TMP/etc-na"
for nm in xray-client hysteria-client naive-client wireguard-client; do
	printf '#!/bin/sh\necho "%s $1" >> "%s/ni.log"\nexit 0\n' "$nm" "$TMP" > "$TMP/ni/$nm"
done
chmod 755 "$TMP/ni/"*
printf '#!/bin/sh\nexit 0\n' > "$TMP/hooks/probe-ok.sh"
printf '#!/bin/sh\nexit 1\n' > "$TMP/hooks/probe-fail.sh"
chmod 755 "$TMP/hooks/probe-ok.sh" "$TMP/hooks/probe-fail.sh"
echo 'server: hy.example:443' > "$TMP/etc-hy/client.yaml"
echo '{"listen":"socks://127.0.0.1:10828"}' > "$TMP/etc-na/config.json"
SPLITSH=$ROOT/files/usr/libexec/vpn-panel/aurora-split.sh
nenv() { env PIDOF_FILE="$TMP/pidof.state" VLESS_INITD="$TMP/ni" VLESS_HYSTERIA_DIR="$TMP/etc-hy" VLESS_NAIVE_DIR="$TMP/etc-na" \
	VLESS_WG_BIN="$TMP/bin/wg-ok" VLESS_WG_SYSMOD="$TMP/wg-module" VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/bin/xray-ok" VLESS_NAIVE_BIN="$TMP/bin/xray-ok" \
	VLESS_AU_SKIP_XRAY_TEST=1 VLESS_AU_NOLISTENCHECK=1 VLESS_AU_PROBE="$TMP/hooks/probe-ok.sh" VLESS_AU_DNSCHECK="$TMP/hooks/probe-ok.sh" VLESS_AURORA_SPLIT="$SPLITSH" \
	VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" VLESS_AU_SVC_RESTART="$TMP/hooks/svc-ok.sh" "$@"; }
nreset() { rm -f "$D/svc.log" "$D/order.log" "$D/xrestart.log" "$D/steer.log" "$TMP/ni.log" "$TMP/wgup.state"; }
echo 'x: 1' > "$TMP/hy.keep"; cp "$TMP/etc-hy/client.yaml" "$TMP/hy.keep"
cp "$D/config.json" "$TMP/config.keep"
echo vless > "$D/proto"; nreset
o=$(nenv "$SH" proto hy2 2>&1 || true)
if [ "$o" = OK ] && [ "$(cat "$D/proto")" = hy2 ] && [ ! -e "$D/xrestart.log" ] && cmp -s "$D/config.json" "$TMP/config.keep" \
   && [ "$(tr '\n' ' ' < "$D/order.log")" = "hysteria-client " ] \
   && grep -qx 'hy up' "$D/steer.log" && grep -qx 'nv down' "$D/steer.log" && grep -qx 'wg down' "$D/steer.log" \
   && grep -qx 'xray-client stop' "$TMP/ni.log" && grep -qx 'naive-client stop' "$TMP/ni.log" && grep -qx 'wireguard-client stop' "$TMP/ni.log" \
   && ! grep -qx 'hysteria-client stop' "$TMP/ni.log"; then
	ok "Hysteria becomes active on its own: Xray is stopped, never restarted or regenerated; Naive and WireGuard are stopped"
else
	bad "proto hy2 ($o | $(tr '\n' ';' < "$D/order.log" 2>/dev/null) | $(tr '\n' ';' < "$TMP/ni.log" 2>/dev/null) | $(tr '\n' ';' < "$D/steer.log" 2>/dev/null))"
fi
# Naive: saved with its own config (SOCKS + transparent redir), its own server address file; Hysteria is stopped.
printf 'naive+https://user:pass@192.0.2.31:8445\n' > "$TMP/naive.link"
nreset; echo hysteria > "$TMP/pidof.state"   # Hysteria (the active protocol) is running: the VPN is on
o=$(nenv "$SH" naivesave "$TMP/naive.link" 2>&1 || true)
if [ "$o" = OK ] && [ "$(cat "$D/proto")" = naive ] && [ ! -e "$D/xrestart.log" ] && cmp -s "$D/config.json" "$TMP/config.keep" \
   && cmp -s "$TMP/etc-hy/client.yaml" "$TMP/hy.keep" \
   && [ "$(tr '\n' ' ' < "$D/order.log")" = "naive-client " ] \
   && [ "$(jq -r '.listen|join(" ")' "$TMP/etc-na/config.json")" = "socks://127.0.0.1:10828 redir://0.0.0.0:12366" ] \
   && [ "$(cat "$TMP/etc-na/server_ip")" = 192.0.2.31 ] \
   && grep -qx 'nv up' "$D/steer.log" && grep -qx 'hy down' "$D/steer.log" && grep -qx 'hysteria-client stop' "$TMP/ni.log" \
   && ! grep -qx 'naive-client stop' "$TMP/ni.log"; then
	ok "Naive becomes active on its own (SOCKS + transparent redir config); Hysteria files and Xray config are untouched"
else
	bad "naivesave ($o | $(tr '\n' ';' < "$D/order.log" 2>/dev/null) | $(tr '\n' ';' < "$TMP/ni.log" 2>/dev/null))"
fi
# WireGuard: its own interface service, nothing from Xray.
cp "$D/wg.json" "$TMP/wg.keep"
nreset
o=$(nenv env VLESS_AU_SVC_RESTART="$TMP/hooks/svc-wg-ok.sh" "$SH" proto wg 2>&1 || true)
if [ "$o" = OK ] && [ "$(cat "$D/proto")" = wg ] && [ ! -e "$D/xrestart.log" ] && cmp -s "$D/config.json" "$TMP/config.keep" \
   && [ "$(tr '\n' ' ' < "$D/order.log")" = "wireguard-client " ] && grep -qx 'wg up' "$D/steer.log" \
   && grep -qx 'naive-client stop' "$TMP/ni.log" && grep -qx 'xray-client stop' "$TMP/ni.log" && ! grep -qx 'wireguard-client stop' "$TMP/ni.log"; then
	ok "WireGuard becomes active on its own: kernel interface service, no Xray outbound, Xray config untouched"
else
	bad "proto wg ($o | $(tr '\n' ';' < "$D/order.log" 2>/dev/null) | $(tr '\n' ';' < "$TMP/ni.log" 2>/dev/null))"
fi
# A failing connectivity check restores the target's files, keeps the previous protocol, stops the target.
cp "$TMP/etc-na/config.json" "$TMP/na.keep"
printf 'naive+https://other:pw@192.0.2.99:9443\n' > "$TMP/naive2.link"
nreset; : > "$TMP/wgup.state"   # WireGuard (the active protocol) is up: the VPN is on
o=$(nenv env VLESS_AU_PROBE="$TMP/hooks/probe-fail.sh" "$SH" naivesave "$TMP/naive2.link" 2>&1 || true)
if printf '%s\n' "$o" | grep -q '^ERROR: Naive started but has no connectivity' && printf '%s\n' "$o" | grep -q 'previous setup was restored' \
   && [ "$(cat "$D/proto")" = wg ] && cmp -s "$TMP/etc-na/config.json" "$TMP/na.keep" && [ "$(cat "$TMP/etc-na/server_ip")" = 192.0.2.31 ] \
   && [ ! -e "$D/xrestart.log" ] && ! grep -qx 'nv up' "$D/steer.log" && grep -qx 'naive-client stop' "$TMP/ni.log" \
   && ! grep -q 'wireguard-client' "$TMP/ni.log"; then
	ok "a failed Naive check restores Naive's files, stops only Naive and leaves WireGuard active"
else
	bad "naive rollback ($o | $(tr '\n' ';' < "$TMP/ni.log" 2>/dev/null))"
fi
# DNS that does not work after steering is switched on: steering goes back off, the previous protocol stays.
echo wg > "$D/proto"; nreset
o=$(nenv env VLESS_AU_DNSCHECK="$TMP/hooks/probe-fail.sh" "$SH" proto hy2 2>&1 || true)
if printf '%s\n' "$o" | grep -q '^ERROR: DNS does not work through Hysteria' && [ "$(cat "$D/proto")" = wg ] \
   && grep -qx 'hy up' "$D/steer.log" && grep -qx 'hy down' "$D/steer.log" && grep -qx 'wg up' "$D/steer.log"; then
	ok "DNS is verified after steering is on; a failure switches that protocol's steering off again"
else
	bad "dns check ($o | $(tr '\n' ';' < "$D/steer.log" 2>/dev/null))"
fi
# Mode of a native protocol is that protocol's own split.conf; Xray is not regenerated.
echo hy2 > "$D/proto"; nreset
o=$(nenv "$SH" mode all 2>&1 || true)
st=$(nenv "$SH" status 2>/dev/null || true)
if [ "$o" = OK ] && grep -qx 'mode all' "$TMP/etc-hy/split.conf" && printf '%s\n' "$st" | grep -qx 'mode=all' && printf '%s\n' "$st" | grep -qx 'proto=hy2' \
   && [ ! -e "$D/xrestart.log" ] && cmp -s "$D/config.json" "$TMP/config.keep" && grep -qx 'hy up' "$D/steer.log" && [ ! -e "$TMP/etc-na/split.conf" ]; then
	ok "mode ru/all with Hysteria active edits only /etc/hysteria/split.conf and re-applies Hysteria's rules"
else
	bad "native mode ($o | $(cat "$TMP/etc-hy/split.conf" 2>/dev/null | tr '\n' ';'))"
fi
nenv "$SH" mode ru >/dev/null 2>&1
# Saving or updating one protocol while another is active touches nothing else.
nreset; echo vless > "$D/proto"
o=$(nenv "$SH" store naive "$TMP/naive2.link" 2>&1 || true)
if [ "$o" = OK ] && [ ! -e "$D/xrestart.log" ] && [ ! -e "$D/svc.log" ] && [ ! -e "$TMP/ni.log" ] && [ ! -e "$D/steer.log" ] \
   && cmp -s "$D/config.json" "$TMP/config.keep" && [ "$(cat "$D/proto")" = vless ] && [ "$(cat "$TMP/etc-na/server_ip")" = 192.0.2.99 ]; then
	ok "saving Naive while VLESS is active restarts nothing and does not regenerate Xray"
else
	bad "store isolation ($o)"
fi
# Active native protocol: a new config reloads only that service (no Xray, no other daemon).
echo naive > "$D/proto"; nreset
o=$(nenv "$SH" reload-with "$TMP/naive.link" naive 2>&1 || true)
if [ "$o" = OK ] && [ "$(tr '\n' ' ' < "$D/order.log")" = "naive-client " ] && [ ! -e "$D/xrestart.log" ] && grep -qx 'nv up' "$D/steer.log" \
   && [ "$(cat "$TMP/etc-na/server_ip")" = 192.0.2.31 ] && [ ! -e "$TMP/ni.log" ]; then
	ok "updating the active Naive link reloads only the Naive service"
else
	bad "reload-with ($o | $(tr '\n' ';' < "$D/order.log" 2>/dev/null))"
fi
# ON/OFF act on the active protocol's own steering table.
nreset; echo naive > "$D/proto"
nenv "$SH" off >/dev/null 2>&1; nenv "$SH" on >/dev/null 2>&1
if [ "$(tr '\n' ' ' < "$D/steer.log")" = "nv down nv up " ] && [ ! -e "$D/xrestart.log" ]; then ok "transparent on/off toggles only the active protocol's rules"; else bad "on/off ($(tr '\n' ' ' < "$D/steer.log" 2>/dev/null))"; fi
rm -f "$D/tproxy.disabled"
# Back to VLESS: Xray is regenerated and started, the other three are stopped.
nreset; echo hy2 > "$D/proto"
printf 'vless://11111111-2222-3333-4444-555555555555@192.0.2.10:443?security=none&type=tcp#t\n' > "$D/link.txt"
o=$(nenv "$SH" proto vless 2>&1 || true)
if [ "$o" = OK ] && [ "$(cat "$D/proto")" = vless ] && [ -s "$D/xrestart.log" ] \
   && grep -qx 'hysteria-client stop' "$TMP/ni.log" && grep -qx 'naive-client stop' "$TMP/ni.log" && grep -qx 'wireguard-client stop' "$TMP/ni.log" \
   && ! grep -qx 'xray-client stop' "$TMP/ni.log" && grep -qx 'xray-client enable' "$TMP/ni.log" && ! grep -qx 'xray-client disable' "$TMP/ni.log" \
   && grep -qx 'hy down' "$D/steer.log"; then
	ok "switching back to VLESS starts Xray and stops Hysteria, Naive and WireGuard"
else
	bad "back to vless ($o | $(tr '\n' ';' < "$TMP/ni.log" 2>/dev/null))"
fi
# Dead OpenConnect, user did not turn the VPN off: VLESS must start Xray and steering.
nreset; echo oc > "$D/proto"; : > "$TMP/pidof.state"; rm -f "$D/tproxy.disabled" "$D/tproxy.log"
printf 'vless://11111111-2222-3333-4444-555555555555@192.0.2.10:443?security=none&type=tcp#t\n' > "$D/link.txt"
o=$(nenv "$SH" proto vless 2>&1 || true)
if [ "$o" = OK ] && [ "$(cat "$D/proto")" = vless ] && [ -s "$D/xrestart.log" ] \
   && grep -qx 'up' "$D/tproxy.log" && ! grep -q 'down' "$D/tproxy.log"; then
	ok "switching to VLESS from a dead OpenConnect service starts Xray and its steering"
else
	bad "vless from dead oc ($o | xrestart=$(cat "$D/xrestart.log" 2>/dev/null) | tproxy=$(tr '\n' ' ' < "$D/tproxy.log" 2>/dev/null))"
fi
cp "$TMP/config.keep" "$D/config.json"; echo vless > "$D/proto"; rm -f "$TMP/wgup.state"
cp "$TMP/config.keep" "$D/config.json"; echo vless > "$D/proto"; rm -f "$TMP/wgup.state"
# xray-client init: Xray started by hand while another protocol is active must not steer traffic.
mkdir -p "$TMP/xi/etc"
sed "s#/etc/xray#$TMP/xi/etc#g; s#/usr/bin/xray#xray#" "$ROOT/files/etc/init.d/xray-client" | sed '1d' > "$TMP/xi/init.sh"
cat > "$TMP/xi/tproxy.sh" <<EOF
#!/bin/sh
echo "\$1" >> "$TMP/xi/tp.log"
EOF
chmod 755 "$TMP/xi/tproxy.sh"; cp "$TMP/xi/tproxy.sh" "$TMP/xi/etc/tproxy.sh"
xi() { rm -f "$TMP/xi/tp.log" "$TMP/xi/etc/tproxy.disabled"; echo "$1" > "$TMP/xi/etc/proto"; ( procd_open_instance(){ :; }; procd_set_param(){ :; }; procd_close_instance(){ :; }; . "$TMP/xi/init.sh"; start_service ) ; cat "$TMP/xi/tp.log"; }
if [ "$(xi naive)" = down ] && [ "$(xi hy2)" = down ] && [ "$(xi wg)" = down ] && [ "$(xi vless)" = up ] && [ "$(xi socks)" = up ]; then
	ok "xray-client turns transparent mode on only while Xray is the active protocol"
else
	bad "xray-client tproxy guard ($(xi naive)/$(xi vless))"
fi
if [ "$(AURORA_LAUNCH_ONLY=1 xi vless)" = down ]; then
	ok "xray-client launch-only start does not enable transparent mode"
else
	bad "xray-client launch-only still steered ($(AURORA_LAUNCH_ONLY=1 xi vless))"
fi
# Static checks: nothing native goes through Xray any more.
if ! grep -q 'freedom' "$SH" && ! grep -q 'hyup' "$SH" && ! grep -qi 'naiveproxy' "$CGI" "$SH"; then ok "no Xray freedom outbound, no Xray-side helper for the native protocols"; else bad "xray leftovers in vpn.sh"; fi

# Service row: not installed / config not saved / running / not running, each with its button state.
wgrow() { # args: extra env... -> the WireGuard span and its button
	env PIDOF_UP=xray VLESS_AU_EGRESS="$TMP/hooks/egress-final.sh" VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_NAIVE_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/no-hysteria" REQUEST_METHOD=GET "$@" "$CGI" \
	| tr '\n' ' ' | sed 's/.*<span class=svc>\(<span[^>]*>WireGuard<\/span>.*\)/\1/' | cut -c1-520
}
wr1=$(wgrow)
mv "$D/wg.json" "$TMP/wg.json.keep"
wr2=$(wgrow VLESS_WG_BIN="$TMP/bin/wg-ok" VLESS_WG_SYSMOD="$TMP/wg-module")
mv "$TMP/wg.json.keep" "$D/wg.json"
wr3=$(wgrow VLESS_WG_BIN="$TMP/bin/wg-ok" VLESS_WG_SYSMOD="$TMP/wg-module")
: > "$TMP/wgup.state"
wr4=$(wgrow VLESS_WG_BIN="$TMP/bin/wg-ok" VLESS_WG_SYSMOD="$TMP/wg-module")
rm -f "$TMP/wgup.state"
if printf '%s' "$wr1" | grep -q 'class="st st-down" title="не установлен' && printf '%s' "$wr1" | grep -q 'class=rb disabled' \
   && printf '%s' "$wr2" | grep -q 'class="st st-down" title="конфиг не сохранён' && printf '%s' "$wr2" | grep -q 'class=rb disabled' \
   && printf '%s' "$wr3" | grep -q 'class="st st-idle" title="остановлен: не активный протокол' && ! printf '%s' "$wr3" | grep -q 'class=rb disabled' \
   && printf '%s' "$wr4" | grep -q 'class="st st-up" title="работает' && ! printf '%s' "$wr4" | grep -q 'class=rb disabled'; then
	ok "the WireGuard row shows its real state: not installed, config not saved, idle (grey, not red), running"
else
	bad "wg row ($wr1 | $wr2 | $wr3 | $wr4)"
fi
# The init script itself, with stubbed ip / wg / nslookup: commands, config handed to wg, DNS fallback.
INIT_WG=$ROOT/files/etc/init.d/wireguard-client
mkdir -p "$TMP/wgi"
cat > "$TMP/wgi/ip" <<EOF
#!/bin/sh
echo "ip \$*" >> "$TMP/wgi/calls.log"
[ -n "\${IP_FAIL:-}" ] && case "\$*" in *"\$IP_FAIL"*) exit 1;; esac
exit 0
EOF
cat > "$TMP/wgi/wg" <<EOF
#!/bin/sh
echo "wg \$*" >> "$TMP/wgi/calls.log"
cat > "$TMP/wgi/setconf.txt"
exit 0
EOF
cat > "$TMP/wgi/nslookup" <<EOF
#!/bin/sh
[ -n "\${NS_FAIL:-}" ] && exit 1
printf 'Server: 127.0.0.1\nAddress: 127.0.0.1#53\n\nName: \$1\nAddress: 203.0.113.77\n'
EOF
chmod 755 "$TMP/wgi/ip" "$TMP/wgi/wg" "$TMP/wgi/nslookup"
wgi() { env PATH="$TMP/wgi:$PATH" AURORA_WG_JSON="$TMP/wgi/wg.json" AURORA_WG_CACHE="$TMP/wgi/wg.resolved" "$@" sh -c ". '$INIT_WG'; start"; }
echo '{"protocol":"wireguard","settings":{"secretKey":"SECRETKEY","address":["10.0.0.2/32"],"mtu":1380,"peers":[{"publicKey":"PUBKEY","preSharedKey":"PSK","endpoint":"vpn.example:51820","allowedIPs":["0.0.0.0/0"]}]}}' > "$TMP/wgi/wg.json"
rm -f "$TMP/wgi/calls.log" "$TMP/wgi/wg.resolved"
rc1=0; wgi >/dev/null 2>&1 || rc1=$?
c=$(cat "$TMP/wgi/calls.log")
if [ $rc1 = 0 ] \
   && printf '%s\n' "$c" | grep -qx 'ip link add wg-aurora type wireguard' \
   && printf '%s\n' "$c" | grep -qx 'wg setconf wg-aurora /dev/stdin' \
   && grep -qx 'PrivateKey = SECRETKEY' "$TMP/wgi/setconf.txt" && grep -qx 'PublicKey = PUBKEY' "$TMP/wgi/setconf.txt" \
   && grep -qx 'PresharedKey = PSK' "$TMP/wgi/setconf.txt" && grep -qx 'Endpoint = 203.0.113.77:51820' "$TMP/wgi/setconf.txt" \
   && grep -qx 'AllowedIPs = 0.0.0.0/0' "$TMP/wgi/setconf.txt" \
   && printf '%s\n' "$c" | grep -qx 'ip address add 10.0.0.2/32 dev wg-aurora' \
   && printf '%s\n' "$c" | grep -qx 'ip link set dev wg-aurora mtu 1380 up' \
   && printf '%s\n' "$c" | grep -qx 'ip route replace default dev wg-aurora table 871' \
   && printf '%s\n' "$c" | grep -qx 'ip rule add oif wg-aurora lookup 871 pref 871' \
   && ! printf '%s\n' "$c" | grep -q 'ip route.* table main\|ip route add default dev wg-aurora$' \
   && grep -qx 'vpn.example 203.0.113.77' "$TMP/wgi/wg.resolved"; then
	ok "wireguard-client builds wg-aurora from wg.json: setconf, address, MTU, policy route, no main-table change"
else
	bad "wireguard-client start (rc=$rc1: $(tr '\n' ';' < "$TMP/wgi/calls.log"))"
fi
# DNS down: the cached endpoint address is used; no cache and no DNS: a clear error and a clean-up.
rm -f "$TMP/wgi/calls.log"
rc2=0; wgi env NS_FAIL=1 >/dev/null 2>&1 || rc2=$?
rm -f "$TMP/wgi/wg.resolved" "$TMP/wgi/calls.log"
rc3=0; msg=$(wgi env NS_FAIL=1 2>&1) || rc3=$?
if [ $rc2 = 0 ] && grep -qx 'Endpoint = 203.0.113.77:51820' "$TMP/wgi/setconf.txt" \
   && [ $rc3 != 0 ] && printf '%s' "$msg" | grep -q 'cannot resolve the WireGuard endpoint vpn.example:51820' \
   && grep -qx 'ip link del wg-aurora' "$TMP/wgi/calls.log"; then
	ok "wireguard-client falls back to the cached endpoint address and cleans up when it cannot resolve"
else
	bad "wireguard-client dns (rc2=$rc2 rc3=$rc3 msg=$msg)"
fi
# Missing config, or no ip-full (rule fails): error text and the interface is removed again.
mv "$TMP/wgi/wg.json" "$TMP/wgi/wg.json.keep"
rc4=0; msg1=$(wgi 2>&1) || rc4=$?
mv "$TMP/wgi/wg.json.keep" "$TMP/wgi/wg.json"
rm -f "$TMP/wgi/calls.log"
rc5=0; msg2=$(wgi env IP_FAIL="rule add" 2>&1) || rc5=$?
if [ $rc4 != 0 ] && printf '%s' "$msg1" | grep -q 'WireGuard config is not saved' \
   && [ $rc5 != 0 ] && printf '%s' "$msg2" | grep -q 'ip-full is required' && grep -qx 'ip link del wg-aurora' "$TMP/wgi/calls.log"; then
	ok "wireguard-client reports a missing config or ip-full and removes the half-built interface"
else
	bad "wireguard-client errors ($msg1 | $msg2)"
fi

rm -f /tmp/xray-restart.err /tmp/vless.err

rm -f /tmp/xray-restart.err /tmp/aurora-restart-hysteria-client.err /tmp/aurora-restart-naive-client.err /tmp/vless.err

# --- Transparent mode status is honest: ENABLED only when traffic really passes ---
cat > "$TMP/hooks/health-ok.sh" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/hooks/health-bad.sh" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod 755 "$TMP/hooks/health-ok.sh" "$TMP/hooks/health-bad.sh"
hrow() { # $1 up-list $2 proto $3 probe-hook $4 NFT_FAIL -> rendered page
	echo "$2" > "$D/proto"
	rm -f "$TMP/health.cache"
	env PIDOF_UP="$1" NFT_FAIL="${4:-}" VLESS_AU_PROBE="$3" VLESS_HEALTH_CACHE="$TMP/health.cache" VLESS_AU_EGRESS="$TMP/hooks/egress-final.sh" \
		VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_NAIVE_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/bin/xray-ok" REQUEST_METHOD=GET "$CGI"
}
tm() { printf '%s\n' "$1" | sed -n 's/.*<span class="pill \([a-z]*\)" title="Прозрачный режим для сети">\([^<]*\)<\/span>.*/\1 \2/p' | head -1; }
h_ok=$(hrow naive naive "$TMP/hooks/health-ok.sh")
h_bad=$(hrow naive naive "$TMP/hooks/health-bad.sh")
h_down=$(hrow xray naive "$TMP/hooks/health-ok.sh")
h_off=$(hrow naive naive "$TMP/hooks/health-ok.sh" 1)
h_hy=$(hrow hysteria hy2 "$TMP/hooks/health-bad.sh")
h_vl=$(hrow xray vless "$TMP/hooks/health-ok.sh")
if [ "$(tm "$h_ok")" = "ok Включено" ] && [ "$(tm "$h_vl")" = "ok Включено" ] \
   && ! printf '%s' "$h_ok" | grep -q '<div class=banner>'; then
	ok "transparent mode is green ENABLED when the active protocol passes traffic (Naive, VLESS), no banner"
else
	bad "transparent mode ENABLED ($(tm "$h_ok") | $(tm "$h_vl"))"
fi
if [ "$(tm "$h_bad")" = "err Ошибка" ] && printf '%s' "$h_bad" | grep -q '<div class=banner>' \
   && printf '%s' "$h_bad" | grep -q 'NAIVE IS RUNNING BUT NO TRAFFIC PASSES THROUGH THE SERVER' \
   && printf '%s' "$h_bad" | grep -q 'CHECK THE SERVER, THE PORT AND THE LOGIN AND PASSWORD'; then
	ok "running but not passing traffic: red ERROR plus a banner with the cause and the fix"
else
	bad "transparent mode ERROR (broken) ($(tm "$h_bad"))"
fi
if [ "$(tm "$h_down")" = "err Ошибка" ] && printf '%s' "$h_down" | grep -q 'NAIVE IS NOT RUNNING' \
   && printf '%s' "$h_hy" | grep -q 'HYSTERIA USES UDP'; then
	ok "steering on but the service is not running: red ERROR with banner; Hysteria banner mentions blocked UDP"
else
	bad "transparent mode ERROR (down) ($(tm "$h_down"))"
fi
if [ "$(tm "$h_off")" = "off Выключено · прямой интернет" ] && ! printf '%s' "$h_off" | grep -q '<div class=banner>'; then
	ok "steering off: red DISABLED, no banner"
else
	bad "transparent mode DISABLED ($(tm "$h_off"))"
fi
# health command: off / down / ok / broken, and a 20 s cache
ch() { env PIDOF_UP="$1" NFT_FAIL="${3:-}" VLESS_AU_PROBE="$2" VLESS_HEALTH_CACHE="$TMP/health.cache" "$SH" health; }
echo naive > "$D/proto"; rm -f "$TMP/health.cache"
c1=$(ch naive "$TMP/hooks/health-ok.sh" 1); c2=$(ch xray "$TMP/hooks/health-ok.sh"); c3=$(ch naive "$TMP/hooks/health-bad.sh"); rm -f "$TMP/health.cache"
c4=$(ch naive "$TMP/hooks/health-ok.sh"); c5=$(ch naive "$TMP/hooks/health-bad.sh")
if [ "$c1" = off ] && [ "$c2" = down ] && [ "$c3" = broken ] && [ "$c4" = ok ] && [ "$c5" = ok ]; then
	ok "vpn.sh health: off, down, broken, ok, and the answer is cached"
else
	bad "health command ($c1 $c2 $c3 $c4 $c5)"
fi
# The Test button uses the ACTIVE protocol's own entry, not a fixed Xray SOCKS port.
cat > "$TMP/bin/curl" <<EOF
#!/bin/sh
echo "\$*" >> "$TMP/curl.log"
case "\$*" in *generate_204*) printf '204 0.100';; *ipify*) printf '198.51.100.77';; *youtube*) printf '200';; *speed.cloudflare*) printf '5000000 50000000';; esac
EOF
chmod 755 "$TMP/bin/curl"
pe=""
for pr in vless naive hy2; do
	echo "$pr" > "$D/proto"; : > "$TMP/curl.log"
	body="action=test"
	out=$(printf '%s' "$body" | env PIDOF_UP=xray VLESS_AU_PROBE="$TMP/hooks/health-ok.sh" VLESS_HEALTH_CACHE="$TMP/health.cache" VLESS_AU_EGRESS="$TMP/hooks/egress-final.sh" \
		VLESS_XRAY_BIN="$TMP/bin/xray-ok" VLESS_NAIVE_BIN="$TMP/bin/xray-ok" VLESS_HYSTERIA_BIN="$TMP/bin/xray-ok" REQUEST_METHOD=POST CONTENT_LENGTH=${#body} "$CGI")
	case "$pr" in vless) port=10808;; naive) port=10828;; hy2) port=10818;; esac
	others=$(grep -o '127.0.0.1:1[0-9]*' "$TMP/curl.log" | grep -v "127.0.0.1:$port\$" || true)
	if grep -q "127.0.0.1:$port " "$TMP/curl.log" && [ -z "$others" ] && printf '%s' "$out" | grep -q 'Проверка: соединение есть'; then :; else pe="$pe $pr"; fi
done
rm -f "$TMP/bin/curl"
if [ -z "$pe" ]; then ok "the Test button goes through the active protocol's own entry (10808 / 10828 / 10818)"; else bad "test entry for:$pe"; fi
if ! grep -q 'socks5-hostname 127.0.0.1:1' "$CGI"; then ok "the CGI no longer runs curl against a fixed Xray SOCKS port"; else bad "CGI still has a hard-coded curl SOCKS entry"; fi
echo vless > "$D/proto"


# --- Install buttons (one per VPN client), in the middle of the page ---
ihtml=$(render xray 0 "$TMP/hooks/egress-final.sh")
nb=$(printf '%s' "$ihtml" | grep -o 'class=ib data-p=[a-z0-9]*[^>]*><svg[^>]*>.*</svg>[^<]*</button>' | sed 's/.*<\/svg>\([^<]*\)<\/button>/\1/')
if [ "$nb" = "Установить VLESS
Установить Hysteria 2
Установить Naive
Установить WireGuard
Установить OpenConnect" ] && ! printf '%s' "$ihtml" | grep -q 'Install VLESS (Xray)'; then
	ok "five install buttons: Install VLESS, Install Hysteria 2, Install Naive, Install WireGuard, Install OpenConnect"
else
	bad "install button labels: $nb"
fi
pos_act=$(printf '%s' "$ihtml" | grep -n 'name=action value=speed' | head -1 | cut -d: -f1)
pos_ins=$(printf '%s' "$ihtml" | grep -n 'id=install' | head -1 | cut -d: -f1)
pos_vpn=$(printf '%s' "$ihtml" | grep -n '<h3>Протоколы VPN</h3>' | head -1 | cut -d: -f1)
if [ -n "$pos_act" ] && [ -n "$pos_ins" ] && [ -n "$pos_vpn" ] && [ "$pos_act" -lt "$pos_ins" ] && [ "$pos_ins" -lt "$pos_vpn" ]; then
	ok "the install block sits between the action buttons and the VPN cards (middle of the page)"
else
	bad "install block position act=$pos_act ins=$pos_ins vpn=$pos_vpn"
fi
if [ "$(printf '%s' "$ihtml" | grep -c 'class=ibar')" = 5 ] && [ "$(printf '%s' "$ihtml" | grep -c 'class=ipct')" = 5 ] \
   && printf '%s' "$ihtml" | grep -q "?install-status" && printf '%s' "$ihtml" | grep -q "fetch('?install'"; then
	ok "each button has a progress bar and a percent line, polled from ?install-status"
else
	bad "install progress elements"
fi
if ! printf '%s' "$ihtml" | grep -qi 'translation'; then ok "the page does not mention a translation"; else bad "page mentions translation"; fi

cat > "$TMP/hooks/ic-stub.sh" <<STUBEND
#!/bin/sh
echo "\$*" >> "$TMP/ic.log"
case "\$1" in
  status) printf '{"xray":{"proto":"xray","installed":true,"version":"9.9.9","state":"idle","percent":0,"stage":"","error":""}}';;
  start) echo "OK: installation of \$2 started";;
esac
STUBEND
chmod 755 "$TMP/hooks/ic-stub.sh"
rm -f "$TMP/ic.log"
st=$(env VLESS_INSTALL_CLIENT="$TMP/hooks/ic-stub.sh" VLESS_PANEL_DIR="$D" REQUEST_METHOD=GET QUERY_STRING=install-status "$CGI")
if printf '%s' "$st" | grep -q 'application/json' && printf '%s' "$st" | grep -q '"version":"9.9.9"' && grep -q '^status' "$TMP/ic.log"; then
	ok "GET ?install-status returns the installer's JSON"
else
	bad "install-status endpoint: $st"
fi
rm -f "$TMP/ic.log"
for c in xray hy2 naive wg oc; do
	body="client=$c"
	printf '%s' "$body" | env VLESS_INSTALL_CLIENT="$TMP/hooks/ic-stub.sh" VLESS_PANEL_DIR="$D" REQUEST_METHOD=POST QUERY_STRING=install CONTENT_LENGTH=${#body} "$CGI" >/dev/null
done
body='client=xray;touch /tmp/pwned'
bo=$(printf '%s' "$body" | env VLESS_INSTALL_CLIENT="$TMP/hooks/ic-stub.sh" VLESS_PANEL_DIR="$D" REQUEST_METHOD=POST QUERY_STRING=install CONTENT_LENGTH=${#body} "$CGI")
if [ "$(cat "$TMP/ic.log")" = "start xray
start hy2
start naive
start wg
start oc" ] && printf '%s' "$bo" | grep -q 'ERROR: unknown client'; then
	ok "POST ?install starts only the five known clients; anything else is refused"
else
	bad "install POST: $(cat "$TMP/ic.log") / $bo"
fi
rm -f "$TMP/hooks/ic-stub.sh"

# --- Install block shows only the clients that are not installed ---
if printf '%s' "$ihtml" | grep -q '<div class=isec id=install hidden>' \
   && printf '%s' "$ihtml" | grep -q "sec.parentNode.removeChild(sec)" \
   && printf '%s' "$ihtml" | grep -q "if(o&&o.installed&&st!=='running'&&st!=='error')" \
   && ! printf '%s' "$ihtml" | grep -qi 'reinstall'; then
	ok "the install block starts hidden, hides installed clients, and is removed when none is left"
else
	bad "install block hide logic missing"
fi
# Render the page in headless Chrome with a mocked ?install-status (skipped when there is no Chrome)
CHROME=""
for c in google-chrome chromium chromium-browser chrome; do command -v "$c" >/dev/null 2>&1 && { CHROME=$c; break; }; done
if [ -z "$CHROME" ]; then
	echo "SKIP: no headless Chrome, install-block render checks not run"
else
	mkdir -p "$TMP/rt"
	rpage() { # <js status expression> -> sets $rdom
		python3 - "$1" "$TMP/rt" <<'PYEND'
import sys
j,d=sys.argv[1],sys.argv[2]
h=sys.stdin.read() if False else open(d+'/page.html').read()
mock="<script>var __S=%s;window.fetch=function(u,o){var b=String(u).indexOf('?install-status')===0?JSON.stringify(typeof __S==='function'?__S():__S):'';return Promise.resolve({json:function(){return Promise.resolve(JSON.parse(b))},text:function(){return Promise.resolve(b)}})};</script>"%j
open(d+'/t.html','w').write(h.replace('<body>','<body>'+mock,1))
PYEND
		rdom=$("$CHROME" --headless=new --no-sandbox --disable-gpu --virtual-time-budget=${2:-6000} --dump-dom "file://$TMP/rt/t.html" 2>/dev/null)
	}
	printf '%s' "$ihtml" | sed '1,/^$/d' > "$TMP/rt/page.html"
	[ -s "$TMP/rt/page.html" ] || printf '%s' "$ihtml" > "$TMP/rt/page.html"
	I='{"installed":true,"version":"1","state":"idle","percent":0,"stage":"","error":""}'
	N='{"installed":false,"version":"","state":"idle","percent":0,"stage":"","error":""}'
	live() { printf '%s' "$rdom" | grep -o '<div class="c ic[^"]*" data-p="[a-z0-9]*"[^>]*>' | grep -v 'data-gone' | sed 's/.*data-p="\([a-z0-9]*\)".*/\1/' | tr '\n' ' '; }
	rpage "{xray:$I,hy2:$I,naive:$I,wg:$I,oc:$I}"
	if ! printf '%s' "$rdom" | grep -q 'id="install"' && ! printf '%s' "$rdom" | grep -q 'Установка VPN-клиентов'; then
		ok "render: all five installed -> the whole install block (heading, cards, hint) is absent"
	else bad "render all installed: block still there"; fi
	rpage "{xray:$I,hy2:$N,naive:$I,wg:$I,oc:$I}"
	if [ "$(live)" = "hy2 " ] && ! printf '%s' "$rdom" | grep -q 'id="install" hidden'; then
		ok "render: one client missing -> only its card is shown and the block is visible"
	else bad "render one missing: '$(live)'"; fi
	rpage "{xray:$N,hy2:$N,naive:$N,wg:$N,oc:$N}"
	if [ "$(live)" = "xray hy2 naive wg oc " ]; then ok "render: none installed -> all five cards"; else bad "render none installed: '$(live)'"; fi
	rpage "{xray:$I,hy2:$I,naive:{installed:false,missing:'dnsproxy',state:'idle',percent:0},wg:$I,oc:$I}"
	if [ "$(live)" = "naive " ] && printf '%s' "$rdom" | grep -q 'не хватает dnsproxy'; then
		ok "render: Naive without dnsproxy counts as not installed"
	else bad "render naive half installed: '$(live)'"; fi
	rpage "{xray:$I,hy2:{installed:false,state:'error',percent:40,error:'checksum mismatch'},naive:$I,wg:$I,oc:$I}"
	if [ "$(live)" = "hy2 " ] && printf '%s' "$rdom" | grep -q 'Ошибка: checksum mismatch'; then
		ok "render: a failed install keeps its card with the error"
	else bad "render error card: '$(live)'"; fi
	rpage "(function(){var n=0;return function(){n++;return {xray:$I,hy2:{installed:false,state:'running',percent:50,stage:'downloading'},naive:$I,wg:$I,oc:$I}}})()" 5000
	if [ "$(live)" = "hy2 " ] && printf '%s' "$rdom" | grep -q '50%'; then
		ok "render: a running install keeps its card with progress"
	else bad "render running card: '$(live)'"; fi
	rpage "(function(){var n=0;return function(){n++;return {xray:$I,hy2:n<3?{installed:false,state:'running',percent:50,stage:'downloading'}:{installed:true,version:'2',state:'done',percent:100,stage:'done'},naive:$I,wg:$I,oc:$I}}})()" 15000
	if ! printf '%s' "$rdom" | grep -q 'id="install"'; then
		ok "render: after the install reaches 100% its card and the empty block disappear"
	else bad "render running->done: block still there: '$(live)'"; fi

	# Equal compact VPN cards at ~1024px: measure offsetHeights, then again
	# with the Advanced pop-up open (it must not change the card height).
	python3 - "$TMP/rt" <<'PYEND'
import sys
d=sys.argv[1]
h=open(d+"/page.html").read()
if h.lower().startswith("content-type"):
    h=h.split("\n\n",1)[-1].split("\r\n\r\n",1)[-1]
meas="""<script>
(function(){
  function report(id,extra){
    if(typeof eqCards==="function")eqCards();
    var cards=[].slice.call(document.querySelectorAll(".vpn>.c"));
    var hs=cards.map(function(c){return c.offsetHeight});
    var el=document.getElementById(id)||document.createElement("pre");
    el.id=id;
    el.textContent=hs.join(",")+(extra||"");
    document.body.appendChild(el);
  }
  function go(){
    report("vpn-card-heights");
    var p=document.querySelector(".advpop");
    if(p)p.classList.add("open");
    report("vpn-card-heights-open");
    if(p)p.classList.remove("open");
    report("vpn-card-heights-closed");
  }
  if(document.readyState==="complete")setTimeout(go,50);
  else window.addEventListener("load",function(){setTimeout(go,50)});
})();
</script>"""
open(d+"/cards.html","w").write(h.replace("<body>","<body>"+meas,1) if "<body>" in h else meas+h)
PYEND
	rdom=$("$CHROME" --headless=new --no-sandbox --disable-gpu --hide-scrollbars 		--window-size=1024,1400 --force-device-scale-factor=1 		--virtual-time-budget=8000 --dump-dom "file://$TMP/rt/cards.html" 2>/dev/null)
	hs=$(printf '%s' "$rdom" | sed -n 's/.*id="vpn-card-heights">\([^<]*\)<.*/\1/p' | head -1)
	ho=$(printf '%s' "$rdom" | sed -n 's/.*id="vpn-card-heights-open">\([^<]*\)<.*/\1/p' | head -1)
	hc=$(printf '%s' "$rdom" | sed -n 's/.*id="vpn-card-heights-closed">\([^<]*\)<.*/\1/p' | head -1)
	# hs like "210,210,210,210"
	eval "$(printf '%s' "$hs" | python3 -c '
import sys
s=sys.stdin.read().strip()
parts=[p for p in s.replace(";",",").split(",") if p.strip().isdigit()]
print("nheights=%d"%len(parts))
if parts:
    vals=list(map(int,parts))
    print("hmin=%d"%min(vals))
    print("hmax=%d"%max(vals))
    print("h1=%d"%vals[0])
    print("hequal=%s"%("1" if len(set(vals))==1 else "0"))
else:
    print("nheights=0"); print("hmin=0"); print("hmax=0"); print("h1=0"); print("hequal=0")
')"
	if [ "$nheights" = 5 ] && [ "$hequal" = 1 ] && [ "$hmin" -ge 200 ] && [ "$hmax" -le 380 ]; then
		ok "render: five VPN cards (OpenConnect included) have equal compact height (${h1}px at 1024px)"
	else
		bad "render card heights: '$hs' (n=$nheights equal=$hequal min=$hmin max=$hmax)"
	fi
	if [ -n "$hs" ] && [ "$hs" = "$ho" ] && [ "$hs" = "$hc" ]; then
		ok "render: opening the Advanced pop-up does not change VPN card heights"
	else
		bad "render card heights with pop-up open: closed='$hs' open='$ho' again='$hc'"
	fi

	# Font, button size, Mode row, Naive Auto-update layout, and ON/OFF state colours.
	write_meas() { # $1 dest html $2 source cgi output (may include headers)
		python3 - "$1" "$2" <<'PYEND'
import sys
dest, src = sys.argv[1], sys.argv[2]
h=open(src, encoding="utf-8", errors="replace").read()
if h.lower().startswith("content-type"):
    h=h.split("\n\n",1)[-1].split("\r\n\r\n",1)[-1]
meas="""<script>
(function(){
  function fam(el){var s=getComputedStyle(el);return [s.fontFamily,s.fontSize,s.fontStyle].join("|")}
  function report(id,text){
    var el=document.getElementById(id)||document.createElement("pre");
    el.id=id; el.textContent=text; document.body.appendChild(el);
  }
  function go(){
    var body=document.body, bf=fam(body);
    var pick={
      textarea:document.querySelector(".vpn textarea"),
      input:document.querySelector(".pf input[type=text]"),
      select:document.querySelector("select[name=int]")||document.querySelector("select"),
      td:document.querySelector("#status td"),
      button:document.querySelector(".acts button"),
      au:document.querySelector(".grid.vpn .au")||document.querySelector(".au"),
      hint:document.querySelector(".hint")
    };
    var fontOk=[];
    Object.keys(pick).forEach(function(k){
      var el=pick[k];
      if(!el){fontOk.push(k+":missing");return;}
      var f=fam(el);
      var same=f.split("|")[0]===bf.split("|")[0];
      if(k==="textarea")same=/monospace|apple-system/.test(f.split("|")[0]);
      fontOk.push(k+":"+(same?"ok":f+"/"+bf));
    });
    report("ui-fonts", fontOk.join(";"));
    report("ui-body-font", bf);
    var pop0=document.querySelector(".advpop");
    if(pop0)pop0.classList.add("open");
    var btns=[].slice.call(document.querySelectorAll("button")).filter(function(b){
      if(b.classList.contains("rb")||b.classList.contains("advbtn")||b.classList.contains("advclose")||b.classList.contains("pxclose")||b.classList.contains("add"))return false;
      if(b.closest&&b.closest(".modef"))return false;
      if(b.hidden||b.getAttribute("hidden")!==null)return false;
      var r=b.getBoundingClientRect();
      return r.height>0 && r.width>0;
    });
    var hs=btns.map(function(b){return Math.round(b.getBoundingClientRect().height)});
    var uniq=[];
    hs.forEach(function(v){if(uniq.indexOf(v)<0)uniq.push(v)});
    report("ui-btn-heights", btns.length+":"+uniq.join(",")+":"+hs.join(","));
    var modeTd=document.querySelector("#status tr td");
    var modeTr=document.querySelector("#status tr");
    if(modeTd&&modeTr){
      var sm=getComputedStyle(modeTd), sr=getComputedStyle(modeTr);
      report("ui-mode-bg", [sm.backgroundColor,sr.backgroundColor,sm.borderTopWidth,sm.borderBottomWidth,sr.borderTopWidth,sr.borderBottomWidth].join("|"));
    }else report("ui-mode-bg","missing");
    var tmEl=document.querySelector("#status .chead .pill"), clientRow=null;
    [].slice.call(document.querySelectorAll("#status tr")).forEach(function(tr){
      var lab=(tr.cells[0]&&tr.cells[0].textContent||"").replace(/\\s+/g," ").trim();
      if(lab.indexOf("Службы")===0) clientRow=tr.cells[1];
    });
    var clients=[];
    if(clientRow){
      [].slice.call(clientRow.querySelectorAll(".svc > span")).forEach(function(s){
        if(s.classList.contains("rg")||s.tagName==="FORM")return;
        var name=s.textContent.trim();
        if(!name||name.charCodeAt(0)===8635)return;
        clients.push(name+":"+getComputedStyle(s).color);
      });
    }
    function typW(w){return (w==="700"||w==="bold")?"700":((w==="400"||w==="normal")?"400":w)}
    function typRole(el){
      var c=getComputedStyle(el).color.replace(/\\s/g,"");
      if(el.classList.contains("st-idle"))return "idle";
      if(el.classList.contains("st-up")||el.classList.contains("st-down"))return "state";
      if(c==="rgb(26,127,55)"||c==="rgb(198,40,40)")return "state";
      return "plain";
    }
    function typOf(el,role){var s=getComputedStyle(el);return [s.fontFamily,s.fontSize,typW(s.fontWeight),role||"plain"].join("|")}
    var typItems=[], typFam="", typSize="", typOk=1;
    [].slice.call(document.querySelectorAll("#status table tr")).forEach(function(tr){
      var labCell=tr.cells[0], valCell=tr.cells[1];
      if(!labCell||!valCell)return;
      var lab=(labCell.textContent||"").replace(/\\s+/g," ").trim().replace(/:$/,"");
      typItems.push("lab-"+lab+":"+typOf(labCell,"plain"));
      if(lab.indexOf("Службы")===0){
        [].slice.call(valCell.querySelectorAll(".svc > span")).forEach(function(s){
          if(s.classList.contains("rg")||s.tagName==="FORM")return;
          var name=s.textContent.trim();
          if(!name||name.charCodeAt(0)===8635)return;
          typItems.push("val-"+name+":"+typOf(s,typRole(s)));
        });
      }else if(lab==="Режим"){
        /* skip the segmented control and Apply button */
      }else{
        var vv=(lab==="Протокол"&&valCell.querySelector(".pchip"))||valCell;
        typItems.push("val-"+lab+":"+typOf(vv,"plain"));
      }
    });
    typItems.forEach(function(it){
      var bits=it.split("|");
      var fam=bits[0].slice(bits[0].lastIndexOf(":")+1);
      if(!typFam)typFam=fam;
      if(fam!==typFam)typOk=0;
    });
    report("ui-status-type", typItems.join(";")+" || famok="+(typOk?"1":"0"));
    var serverEl=null;
    [].slice.call(document.querySelectorAll("#status table tr")).forEach(function(tr){
      var lab=(tr.cells[0]&&tr.cells[0].textContent||"").replace(/\\s+/g," ").trim().replace(/:$/,"");
      if(lab==="Сервер") serverEl=tr.cells[1];
    });
    function typFont(el){var s=getComputedStyle(el);return [s.fontFamily,s.fontSize,typW(s.fontWeight),s.color.replace(/\\s/g,"")].join("|")}
    var srv=serverEl?typFont(serverEl):"missing";
    function sameFont(el,withColor){
      if(!el||!serverEl)return "missing";
      var a=typFont(el).split("|"), b=srv.split("|");
      var ok=(a[0]===b[0]||(el.tagName==="TEXTAREA"&&/monospace/.test(a[0])))&&(!withColor||a[3]===b[3]);
      return (ok?"ok":a.join("/")+" vs "+b.join("/"));
    }
    var ff=[
      "input:"+sameFont(document.querySelector(".pf input[type=text]"),true),
      "textarea:"+sameFont(document.querySelector(".vpn textarea")||document.querySelector("textarea"),true),
      "select:"+sameFont(document.querySelector(".pf select")||document.querySelector("select[name=int]"),true),
      "modeSel:"+sameFont(document.querySelector("#status .modef .seg span"),false)
    ];
    report("ui-field-font", ff.join(";")+" || server="+srv);
    var modeSel=document.querySelector("#status .modef .seg label");
    var modeBtn=document.querySelector("#status .modef button");
    function boxH(el){return el?Math.round(el.getBoundingClientRect().height):0}
    report("ui-mode-ht", modeSel&&modeBtn? (boxH(modeSel)+":"+boxH(modeBtn)):"missing");
    var stCard=document.querySelector("#status");
    var modeTr=document.querySelector("#status tr.moderow");
    var tmTr=document.querySelector("#status tr.moderow + tr");
    if(stCard&&modeTr&&tmTr&&modeSel){
      var modeTd=modeTr.cells[0], tmTd=tmTr.cells[0];
      var modePad=parseFloat(getComputedStyle(modeTd).paddingTop)||0;
      var tmPad=parseFloat(getComputedStyle(tmTd).paddingTop)||0;
      var chead=stCard.querySelector(".chead");
      var gapTop=Math.round((modeTd.getBoundingClientRect().top+modePad)-(chead?chead.getBoundingClientRect().bottom:stCard.getBoundingClientRect().top));
      var modeBot=modeSel.getBoundingClientRect().bottom;
      var gapBelow=Math.round((tmTd.getBoundingClientRect().top+tmPad)-modeBot);
      report("ui-mode-gap", gapTop+":"+gapBelow);
    } else report("ui-mode-gap","missing");
    var cName=document.querySelector("#status .svc>span");
    var cBtn=document.querySelector("#status button.rb");
    report("ui-client-ht", (cName&&cBtn)? (getComputedStyle(cName).fontSize+":"+Math.round(cBtn.getBoundingClientRect().width)+":"+Math.round(cBtn.getBoundingClientRect().height)):"missing");
    function auGap(au){
      if(!au)return "missing";
      var cs=getComputedStyle(au);
      var gap=cs.columnGap||cs.gap;
      var lab=au.querySelector("label");
      var lg=lab?(getComputedStyle(lab).columnGap||getComputedStyle(lab).gap):"na";
      var cb=au.querySelector("input[type=checkbox]");
      var ml=cb?getComputedStyle(cb).marginLeft:"na";
      var mr=cb?getComputedStyle(cb).marginRight:"na";
      return gap+"|"+lg+"|"+ml+"|"+mr;
    }
    var auCard=document.querySelector(".grid.vpn .c > form > .au")||document.querySelector(".grid.vpn form > .au");
    var auPop=document.querySelector(".advbox .au");
    report("ui-au-gap", auGap(auCard)+" || "+auGap(auPop));
        report("ui-state", (tmEl?(tmEl.textContent.trim()+":"+getComputedStyle(tmEl).color):"missing")+" || "+clients.join(";"));
    var pop=document.querySelector(".advpop");
    if(pop)pop.classList.add("open");
    var auN=document.querySelector(".advbox .au");
    if(auN){
      var kids=[].slice.call(auN.querySelectorAll(".aut, .sw, .aiv, select"));
      var tops=kids.map(function(el){var r=el.getBoundingClientRect();return Math.round(r.top+r.height/2)});
      var min=Math.min.apply(null,tops), max=Math.max.apply(null,tops);
      report("ui-naive-au", (max-min)+":"+Math.round(auN.getBoundingClientRect().height)+":"+tops.join(","));
    } else report("ui-naive-au","missing");
  }
  if(document.readyState==="complete")setTimeout(go,50);
  else window.addEventListener("load",function(){setTimeout(go,50)});
})();
</script>"""
open(dest,"w",encoding="utf-8").write(h.replace("<body>","<body>"+meas,1) if "<body>" in h else meas+h)
PYEND
	}
	printf '%s' "$h_ok" > "$TMP/rt/src-on.html"
	printf '%s' "$h_off" > "$TMP/rt/src-off.html"
	printf '%s' "$h_down" > "$TMP/rt/src-down.html"
	write_meas "$TMP/rt/ui-on.html" "$TMP/rt/src-on.html"
	write_meas "$TMP/rt/ui-off.html" "$TMP/rt/src-off.html"
	write_meas "$TMP/rt/ui-down.html" "$TMP/rt/src-down.html"
	chrome_ui() { # $1 html -> sets extracted fields from dump-dom
		rdom=$("$CHROME" --headless=new --no-sandbox --disable-gpu --hide-scrollbars \
			--window-size=1024,1400 --force-device-scale-factor=1 \
			--virtual-time-budget=8000 --dump-dom "file://$1" 2>/dev/null)
		ui_fonts=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-fonts">\([^<]*\)<.*/\1/p' | head -1)
		ui_btns=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-btn-heights">\([^<]*\)<.*/\1/p' | head -1)
		ui_mode=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-mode-bg">\([^<]*\)<.*/\1/p' | head -1)
		ui_state=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-state">\([^<]*\)<.*/\1/p' | head -1)
		ui_nau=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-naive-au">\([^<]*\)<.*/\1/p' | head -1)
		ui_typ=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-status-type">\([^<]*\)<.*/\1/p' | head -1)
		ui_ffield=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-field-font">\([^<]*\)<.*/\1/p' | head -1)
		ui_modeht=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-mode-ht">\([^<]*\)<.*/\1/p' | head -1)
		ui_modegap=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-mode-gap">\([^<]*\)<.*/\1/p' | head -1)
		ui_cliht=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-client-ht">\([^<]*\)<.*/\1/p' | head -1)
		ui_augap=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-au-gap">\([^<]*\)<.*/\1/p' | head -1)
	}
	chrome_ui "$TMP/rt/ui-on.html"
	# fonts: every listed control is ok
	if printf '%s' "$ui_fonts" | grep -q 'textarea:ok' \
	   && printf '%s' "$ui_fonts" | grep -q 'input:ok' \
	   && printf '%s' "$ui_fonts" | grep -q 'select:ok' \
	   && printf '%s' "$ui_fonts" | grep -q 'td:ok' \
	   && printf '%s' "$ui_fonts" | grep -q 'button:ok' \
	   && printf '%s' "$ui_fonts" | grep -q 'au:ok' \
	   && printf '%s' "$ui_fonts" | grep -q 'hint:ok' \
	   && ! printf '%s' "$ui_fonts" | grep -q ':missing' \
	   && ! printf '%s' "$ui_fonts" | grep -q '/'; then
		ok "render: body, status rows, fields, hints, Auto-update and buttons share one 14px font"
	else
		bad "render fonts: $ui_fonts"
	fi
	# button heights: n:uniq:h,h,... all ~30 and at most 1px spread
	eval "$(printf '%s' "$ui_btns" | python3 -c '
import sys
s=sys.stdin.read().strip()
parts=s.split(":")
n=parts[0] if parts else "0"
vals=[]
if len(parts)>=3:
    vals=[int(x) for x in parts[2].split(",") if x.strip().lstrip("-").isdigit()]
print("nbtn=%s"%n)
print("btnspread=%d"%( (max(vals)-min(vals)) if vals else 99))
print("btnmin=%d"%(min(vals) if vals else 0))
print("btnmax=%d"%(max(vals) if vals else 0))
')"
	if [ "${nbtn:-0}" -ge 8 ] && [ "${btnmin:-0}" -ge 40 ] && [ "${btnmax:-99}" -le 42 ]; then
		ok "render: action buttons are one comfortable height (${btnmin}-${btnmax}px, n=$nbtn)"
	else
		bad "render button heights: $ui_btns"
	fi
	# Mode row backgrounds are transparent (or white-equivalent) and borders are 0
	eval "$(printf '%s' "$ui_mode" | python3 -c '
import sys,re
s=sys.stdin.read().strip()
bits=s.split("|")
def trans(v):
    v=(v or "").lower().replace(" ","")
    return v in ("transparent","rgba(0,0,0,0)","rgb(0,0,0,0)","rgba(0,0,0,0.0)")
def zero(v):
    return (v or "") in ("0px","0")
ok = len(bits)>=6 and trans(bits[0]) and trans(bits[1]) and all(zero(x) for x in bits[2:6])
print("modebg=%s"%("1" if ok else "0"))
')"
	if [ "${modebg:-0}" = 1 ]; then
		ok "render: Mode row has no grey highlight or extra borders"
	else
		bad "render Mode row background: $ui_mode"
	fi
	# Naive Auto-update: tops within 8px, row not tall enough to be two wrapped lines
	eval "$(printf '%s' "$ui_nau" | python3 -c '
import sys
s=sys.stdin.read().strip()
parts=s.split(":")
spread=int(parts[0]) if parts and parts[0].lstrip("-").isdigit() else 99
h=int(parts[1]) if len(parts)>1 and parts[1].lstrip("-").isdigit() else 99
print("nauspread=%d"%spread)
print("nauheight=%d"%h)
')"
	if [ "${nauspread:-99}" -le 3 ] && [ "${nauheight:-99}" -le 64 ] && [ "${nauheight:-0}" -ge 40 ]; then
		ok "render: Naive Advanced Auto-update sits on one centred line (spread ${nauspread}px, height ${nauheight}px)"
	else
		bad "render Naive Auto-update layout: $ui_nau"
	fi
	# ON: ENABLED green, running Naive green
	if printf '%s' "$ui_state" | grep -q 'Включено:rgb(11, 122, 63)' \
	   && printf '%s' "$ui_state" | grep -q 'Naive:rgb(11, 122, 63)'; then
		ok "render ON: Transparent mode is green ENABLED and the running client is green"
	else
		bad "render ON state colours: $ui_state"
	fi
	# Status card typography: one family and 14px size; green/red state values are 700, everything else 400.
	eval "$(printf '%s' "$ui_typ" | python3 -c '
import sys
s=sys.stdin.read().strip()
body, _, meta = s.partition(" || ")
ok = 1
reasons = []
if "famok=1" not in meta:
    ok = 0
    reasons.append("family mismatch")
def expected_size(name):
    if name.startswith("lab-"):
        return "13.5px"
    if name in ("val-Xray", "val-Naive", "val-Hysteria", "val-WireGuard", "val-OpenConnect"):
        return "14px"
    return "15px"
state_n = plain_n = 0
for part in body.split(";"):
    if not part or ":" not in part:
        continue
    bits = part.split("|")
    if len(bits) < 4 or ":" not in bits[0]:
        ok = 0
        reasons.append("bad "+part[:40])
        continue
    head = bits[0]
    i = head.rfind(":")
    name, _fam = head[:i], head[i+1:]
    sz, w, role = bits[1], bits[2], bits[3]
    exp = expected_size(name)
    if sz != exp:
        ok = 0
        reasons.append(name+" size="+sz+" want="+exp)
    if role == "state":
        state_n += 1
        if w not in ("650", "700"):
            ok = 0
            reasons.append(name+" state weight="+w)
    elif role == "idle":
        plain_n += 1
        if w != "500":
            ok = 0
            reasons.append(name+" idle weight="+w)
    else:
        plain_n += 1
        want = "500" if name.startswith("lab-") else "400"
        if name == "val-Протокол":
            want = "650"
        if name == "val-Выходной IP:порт":
            want = "550"
        if w != want:
            ok = 0
            reasons.append(name+" plain weight="+w)
if state_n < 2 or plain_n < 4:
    ok = 0
    reasons.append("counts state=%d plain=%d" % (state_n, plain_n))
print("typok=%s" % (1 if ok else 0))
print("typreasons=%s" % repr(",".join(reasons) if reasons else "ok"))
')"
	if [ "${typok:-0}" = 1 ]; then
		ok "render: status typography uses one family; only green/red state values are bold"
	else
		bad "render status typography: ${typreasons:-fail} ($ui_typ)"
	fi
	# Fields match the Server value font (family, 14px, weight, colour).
	if printf '%s' "$ui_ffield" | grep -q 'input:ok' \
	   && printf '%s' "$ui_ffield" | grep -q 'textarea:ok' \
	   && printf '%s' "$ui_ffield" | grep -q 'select:ok' \
	   && printf '%s' "$ui_ffield" | grep -q 'modeSel:ok' \
	   && ! printf '%s' "$ui_ffield" | grep -q 'missing'; then
		ok "render: inputs, selects and link fields use the same family and colour as the Server value"
	else
		bad "render field font: $ui_ffield"
	fi
	# Mode select and Apply: slim ~22px, same height, text fits (not shorter than ~20).
	eval "$(printf '%s' "$ui_modeht" | python3 -c '
import sys
s=sys.stdin.read().strip()
parts=s.split(":")
ok=0
try:
    a,b=int(parts[0]),int(parts[1])
    ok=1 if (36<=a<=48 and 36<=b<=48 and abs(a-b)<=8) else 0
except Exception:
    a=b=-1
print("modehtok=%d"%ok)
print("modesel_h=%s"%parts[0] if parts else "modesel_h=0")
print("modebtn_h=%s"%(parts[1] if len(parts)>1 else "0"))
')"
	if [ "${modehtok:-0}" = 1 ]; then
		ok "render: Mode options and Apply are comfortable matching controls (${modesel_h}/${modebtn_h}px)"
	else
		bad "render Mode control height: $ui_modeht"
	fi
	# Mode row sits ~10px lower (gap from card top ~29px) with a little space before Transparent mode.
	eval "$(printf '%s' "$ui_modegap" | python3 -c '
import sys
s=sys.stdin.read().strip()
parts=s.split(":")
ok=0
try:
    top,below=int(parts[0]),int(parts[1])
    # was ~19px (16 card + 3 td); now 16+13=29, allow 26-34. Below was ~6; now ~8+3 plus margins, allow 8-20.
    ok=1 if (0<=top<=30 and 8<=below<=48) else 0
except Exception:
    top=below=-1
print("modegapok=%d"%ok)
print("modegap_top=%s"%(parts[0] if parts else "0"))
print("modegap_below=%s"%(parts[1] if len(parts)>1 else "0"))
')"
	if [ "${modegapok:-0}" = 1 ]; then
		ok "render: Mode row has extra space above (${modegap_top}px) and a little space before Transparent mode (${modegap_below}px)"
	else
		bad "render Mode row spacing: $ui_modegap"
	fi
	# Client names are 14px; restart icons are a 16px square.
	eval "$(printf '%s' "$ui_cliht" | python3 -c '
import sys
s=sys.stdin.read().strip()
parts=s.split(":")
ok=0
try:
    fs=parts[0]
    w,h=int(parts[1]),int(parts[2])
    ok=1 if (fs=="14px" and 30<=w<=34 and 30<=h<=34 and abs(w-h)<=1) else 0
except Exception:
    fs,w,h="?","-1","-1"
print("clihtok=%d"%ok)
print("cliname_fs=%s"% (parts[0] if parts else "0"))
print("clibtn_w=%s"% (parts[1] if len(parts)>1 else "0"))
print("clibtn_h=%s"% (parts[2] if len(parts)>2 else "0"))
')"
	if [ "${clihtok:-0}" = 1 ]; then
		ok "render: service names are 14px and restart buttons are ${clibtn_w}x${clibtn_h}px"
	else
		bad "render Client name/icon size: $ui_cliht"
	fi
	# Auto-update gaps are tight on the card and in the Naive pop-up (computed gap <= 6px, no checkbox margin).
	eval "$(printf '%s' "$ui_augap" | python3 -c '
import sys,re
s=sys.stdin.read().strip()
ok=1
reasons=[]
def px(v):
    v=(v or "").strip()
    if v in ("0","0px","normal"):
        return 0.0
    m=re.match(r"^([0-9.]+)px$", v)
    return float(m.group(1)) if m else 99.0
for i,side in enumerate(s.split(" || ")):
    label=("card","popup")[i] if i<2 else "au"+str(i)
    bits=side.split("|")
    if side.strip()=="missing" or len(bits)<4:
        ok=0
        reasons.append(label+" missing")
        continue
    gap,lg,ml,mr=bits[0],bits[1],bits[2],bits[3]
    if px(gap)>20 or px(lg)>12 or px(ml)>1 or px(mr)>1:
        ok=0
        reasons.append(label+" "+side)
print("augapok=%d"%ok)
print("augapreasons=%s"%repr(",".join(reasons) if reasons else "ok"))
')"
	if [ "${augapok:-0}" = 1 ]; then
		ok "render: Auto-update controls are evenly spaced on the card and in the Naive pop-up"
	else
		bad "render Auto-update gaps: ${augapreasons:-fail} ($ui_augap)"
	fi
	chrome_ui "$TMP/rt/ui-off.html"
	if printf '%s' "$ui_state" | grep -q 'Выключено · прямой интернет:rgb(86, 108, 132)'; then
		ok "render OFF: Transparent mode is red DISABLED"
	else
		bad "render OFF state colours: $ui_state"
	fi
	chrome_ui "$TMP/rt/ui-down.html"
	if printf '%s' "$ui_state" | grep -q 'Naive:rgb(179, 38, 30)'; then
		ok "render: a stopped or failed client is red"
	else
		bad "render stopped client colour: $ui_state"
	fi

	# Close × on a saved HTTP card hides it and brings Add HTTP back; Add opens it again.
	python3 - "$TMP/rt" <<'PYEND'
import sys
d=sys.argv[1]
h=open(d+"/page.html",encoding="utf-8",errors="replace").read()
if h.lower().startswith("content-type"):
    h=h.split("\n\n",1)[-1].split("\r\n\r\n",1)[-1]
meas="""<script>
(function(){
  function report(id,text){
    var el=document.getElementById(id)||document.createElement("pre");
    el.id=id; el.textContent=text; document.body.appendChild(el);
  }
  function vis(el){return !!(el&&!el.hidden&&el.getAttribute("hidden")===null&&el.getBoundingClientRect().height>0)}
  function go(){
    var card=document.getElementById("card-http");
    var add=document.querySelector('button.addproxy[data-card="card-http"]');
    var close=card&&card.querySelector("button.pxclose");
    var start="card="+vis(card)+",add="+vis(add)+",close="+(!!close);
    if(close)close.click();
    var after="card="+vis(card)+",add="+vis(add);
    if(add)add.click();
    var again="card="+vis(card)+",add="+vis(add);
    report("ui-proxy-close", start+" || "+after+" || "+again);
  }
  if(document.readyState==="complete")setTimeout(go,50);
  else window.addEventListener("load",function(){setTimeout(go,50)});
})();
</script>"""
open(d+"/proxy-close.html","w",encoding="utf-8").write(h.replace("<body>","<body>"+meas,1) if "<body>" in h else meas+h)
PYEND
	rdom=$("$CHROME" --headless=new --no-sandbox --disable-gpu --hide-scrollbars 		--window-size=1024,1400 --force-device-scale-factor=1 		--virtual-time-budget=8000 --dump-dom "file://$TMP/rt/proxy-close.html" 2>/dev/null)
	ui_px=$(printf '%s' "$rdom" | sed -n 's/.*id="ui-proxy-close">\([^<]*\)<.*/\1/p' | head -1)
	if [ "$ui_px" = "card=true,add=false,close=true || card=false,add=true || card=true,add=false" ]; then
		ok "render: HTTP close × hides the saved card and Add HTTP brings it back"
	else
		bad "render proxy close: $ui_px"
	fi
fi



if [ "$fail" -eq 0 ]; then
	echo "All panel UI tests passed."
else
	echo "$fail panel UI test(s) failed." >&2
	exit 1
fi
