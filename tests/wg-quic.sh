#!/bin/sh
# WireGuard starts quic-udp only when the saved profile asks for it.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
INIT=$ROOT/files/etc/init.d/wireguard-client
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap ' [ -f "$TMP/child" ] && kill "$(cat "$TMP/child")" 2>/dev/null; [ -f "$TMP/sup" ] && kill "$(cat "$TMP/sup")" 2>/dev/null; rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/ip" <<EOF
#!/bin/sh
echo "ip \$*" >> "$TMP/calls.log"
exit 0
EOF
cat > "$TMP/bin/wg" <<EOF
#!/bin/sh
echo "wg \$*" >> "$TMP/calls.log"
cat > "$TMP/setconf.txt"
exit 0
EOF
cat > "$TMP/bin/nslookup" <<'EOF'
#!/bin/sh
printf 'Server: 127.0.0.1\nAddress: 127.0.0.1#53\n\nName: %s\nAddress: 203.0.113.77\n' "$1"
EOF
cat > "$TMP/bin/quic-udp" <<EOF
#!/bin/sh
echo "quic-udp \$*" >> "$TMP/quic.log"
[ "\$#" = 1 ] || exit 2
grep -q '"secret":"quic-secret"' "\$1" || exit 3
[ "\${FAKE_QUIC_READY:-1}" = 1 ] && echo ready > "\$1.ready"
while [ -f "\$1" ]; do sleep 1; done
rm -f "\$1.ready"
exit 1
EOF
chmod 755 "$TMP/bin/"*

cat > "$TMP/wg.json" <<'EOF'
{"protocol":"wireguard","settings":{"secretKey":"SECRETKEY","address":["10.0.0.2/32"],"mtu":1380,"peers":[{"publicKey":"PUBKEY","endpoint":"vpn.example:51820","allowedIPs":["0.0.0.0/0"]}]}}
EOF
cp "$TMP/wg.json" "$TMP/wg.json.orig"

run_wg() {
	env PATH="$TMP/bin:$PATH" \
		AURORA_WG_JSON="$TMP/wg.json" \
		AURORA_WG_CONF="$TMP/wg.conf" \
		AURORA_WG_CACHE="$TMP/wg.resolved" \
		AURORA_WG_SERVER_IP="$TMP/wg.server_ip" \
		AURORA_QUIC_UDP="$TMP/bin/quic-udp" \
		AURORA_QUIC_SETTINGS="$TMP/quic.json" \
		AURORA_QUIC_SUP="$TMP/sup" \
		AURORA_QUIC_CHILD="$TMP/child" \
		AURORA_QUIC_WAIT="${AURORA_QUIC_WAIT:-3}" \
		sh -c ". '$INIT'; $1"
}

# Absent QUIC comments keep the plain endpoint and MTU.
printf '[Peer]\nEndpoint = vpn.example:51820\n' > "$TMP/wg.conf"
: > "$TMP/calls.log"
if run_wg start >/dev/null 2>&1 \
   && grep -qx 'Endpoint = 203.0.113.77:51820' "$TMP/setconf.txt" \
   && grep -qx 'ip link set dev wg-aurora mtu 1380 up' "$TMP/calls.log" \
   && [ ! -e "$TMP/quic.log" ] && [ ! -e "$TMP/quic.json" ]; then
	ok "a profile without QUIC comments still uses the resolved WireGuard endpoint"
else
	bad "absent quic: $(tr '\n' ';' < "$TMP/calls.log") $(cat "$TMP/setconf.txt" 2>/dev/null)"
fi
run_wg stop >/dev/null 2>&1

# Present and valid: local endpoint, capped MTU, settings mode 600, secret not on argv.
cat > "$TMP/wg.conf" <<'EOF'
[Peer]
Endpoint = vpn.example:51820
# Andromeda-QUIC-Port = 443
# Andromeda-QUIC-SNI = vpn.example
# Andromeda-QUIC-Secret = quic-secret
EOF
echo 203.0.113.77 > "$TMP/wg.server_ip"
cp "$TMP/wg.conf" "$TMP/wg.conf.orig"
: > "$TMP/calls.log"
: > "$TMP/quic.log"
if run_wg start >/dev/null 2>&1 \
   && grep -qx 'Endpoint = 127.0.0.1:39281' "$TMP/setconf.txt" \
   && grep -qx 'ip link set dev wg-aurora mtu 1280 up' "$TMP/calls.log" \
   && [ "$(stat -c %a "$TMP/quic.json")" = 600 ] \
   && grep -q '"server":"203.0.113.77:443"' "$TMP/quic.json" \
   && grep -q '"wireguard_port":51820' "$TMP/quic.json" \
   && grep -q '"local_port":39281' "$TMP/quic.json" \
   && grep -qx "quic-udp $TMP/quic.json" "$TMP/quic.log" \
   && ! grep -q 'quic-secret' "$TMP/quic.log" \
   && cmp -s "$TMP/wg.json" "$TMP/wg.json.orig" \
   && cmp -s "$TMP/wg.conf" "$TMP/wg.conf.orig" \
   && [ "$(cat "$TMP/wg.server_ip")" = 203.0.113.77 ]; then
	ok "QUIC comments start quic-udp and point the peer at the local port without rewriting the saved profile"
else
	bad "present quic: $(tr '\n' ';' < "$TMP/calls.log") $(cat "$TMP/setconf.txt" 2>/dev/null) $(cat "$TMP/quic.log" 2>/dev/null)"
fi

# A dropped quic-udp process is started again. The secret stays off the command line.
_child=$(cat "$TMP/child" 2>/dev/null)
kill "$_child" 2>/dev/null
sleep 2
_starts=$(grep -c "^quic-udp $TMP/quic.json$" "$TMP/quic.log" 2>/dev/null || echo 0)
if [ "$_starts" -ge 2 ] && [ -f "$TMP/quic.json.ready" ] && ! grep -q 'quic-secret' "$TMP/quic.log"; then
	ok "the QUIC supervisor restarts quic-udp after the session drops"
else
	bad "supervisor restart: starts=$_starts log=$(tr '\n' ';' < "$TMP/quic.log")"
fi

# Cleanup stops the supervisor and removes the temporary files.
_child=$(cat "$TMP/child" 2>/dev/null)
_sup=$(cat "$TMP/sup" 2>/dev/null)
run_wg stop >/dev/null 2>&1
sleep 0.2
if [ ! -e "$TMP/quic.json" ] && [ ! -e "$TMP/quic.json.ready" ] && [ ! -e "$TMP/sup" ] && [ ! -e "$TMP/child" ] \
   && ! kill -0 "$_child" 2>/dev/null && ! kill -0 "$_sup" 2>/dev/null; then
	ok "stopping WireGuard stops quic-udp and removes its temporary files"
else
	bad "cleanup left child=$_child sup=$_sup files=$(ls "$TMP"/quic.json "$TMP"/sup "$TMP"/child 2>/dev/null)"
fi

# Incomplete comments fail startup and do not fall back to plain WireGuard.
printf '# Andromeda-QUIC-Port = 443\n' > "$TMP/wg.conf"
: > "$TMP/calls.log"
rm -f "$TMP/quic.log" "$TMP/setconf.txt"
msg=$(run_wg start 2>&1) || rc=$?
if [ "${rc:-0}" != 0 ] && printf '%s' "$msg" | grep -q 'Andromeda-QUIC-SNI is missing or invalid' \
   && [ ! -e "$TMP/setconf.txt" ] && [ ! -e "$TMP/quic.log" ] \
   && grep -qx 'ip link del wg-aurora' "$TMP/calls.log"; then
	ok "incomplete QUIC comments fail startup instead of using plain WireGuard"
else
	bad "incomplete: rc=${rc:-0} msg=$msg"
fi

# Ready timeout cleans up and reports the failure.
cat > "$TMP/wg.conf" <<'EOF'
# Andromeda-QUIC-Port = 443
# Andromeda-QUIC-SNI = vpn.example
# Andromeda-QUIC-Secret = quic-secret
EOF
: > "$TMP/calls.log"
rm -f "$TMP/setconf.txt"
msg=$(FAKE_QUIC_READY=0 AURORA_QUIC_WAIT=1 run_wg start 2>&1) || rc=$?
if [ "${rc:-0}" != 0 ] && printf '%s' "$msg" | grep -q 'quic-udp did not become ready' \
   && [ ! -e "$TMP/setconf.txt" ] && [ ! -e "$TMP/quic.json" ] && [ ! -e "$TMP/quic.json.ready" ]; then
	ok "a QUIC ready timeout cleans up and does not apply the WireGuard config"
else
	bad "timeout: rc=${rc:-0} msg=$msg setconf=$(cat "$TMP/setconf.txt" 2>/dev/null)"
fi

if [ "$fail" -eq 0 ]; then echo "All WireGuard QUIC tests passed."; else echo "$fail WireGuard QUIC test(s) failed." >&2; exit 1; fi
