#!/bin/sh
# WireGuard endpoint resolve: save-time cache, and wg.server_ip when DNS is down.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/panel"

cat > "$TMP/bin/nslookup" <<'EOF'
#!/bin/sh
[ -n "${NS_FAIL:-}" ] && exit 1
printf 'Server: 127.0.0.1\nAddress: 127.0.0.1#53\n\nName: %s\nAddress: %s\n' "$1" "${NS_IP:-203.0.113.10}"
EOF
cat > "$TMP/bin/ip" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/bin/wg" <<EOF
#!/bin/sh
cat > "$TMP/setconf.txt"
exit 0
EOF
chmod 755 "$TMP/bin/nslookup" "$TMP/bin/ip" "$TMP/bin/wg"

cat > "$TMP/wg.conf" <<'WG'
[Interface]
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEE=
Address = 10.8.0.2/32

[Peer]
PublicKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA=
AllowedIPs = 0.0.0.0/0
Endpoint = freeiptvonline.org:51820
WG

if PATH="$TMP/bin:$PATH" VLESS_PANEL_DIR="$TMP/panel" NS_IP=203.0.113.10 \
	"$ROOT/files/etc/panel/vpn.sh" store wg "$TMP/wg.conf" >/dev/null \
   && [ "$(cat "$TMP/panel/wg.server_ip")" = 203.0.113.10 ] \
   && grep -qx 'freeiptvonline.org 203.0.113.10' "$TMP/panel/wg.resolved"; then
	ok "saving a WireGuard config records the resolved endpoint in wg.resolved"
else
	bad "store cache: ip=$(cat "$TMP/panel/wg.server_ip" 2>/dev/null) resolved=$(cat "$TMP/panel/wg.resolved" 2>/dev/null)"
fi

# First start with DNS down and an empty cache uses the IP saved with the config.
rm -f "$TMP/panel/wg.resolved" "$TMP/setconf.txt"
echo '{"protocol":"wireguard","settings":{"secretKey":"SECRETKEY","address":["10.8.0.2/32"],"mtu":1420,"peers":[{"publicKey":"PUBKEY","endpoint":"freeiptvonline.org:51820","allowedIPs":["0.0.0.0/0"]}]}}' > "$TMP/panel/wg.json"
echo 203.0.113.10 > "$TMP/panel/wg.server_ip"
if PATH="$TMP/bin:$PATH" NS_FAIL=1 \
	AURORA_WG_JSON="$TMP/panel/wg.json" AURORA_WG_CACHE="$TMP/panel/wg.resolved" AURORA_WG_SERVER_IP="$TMP/panel/wg.server_ip" \
	sh -c ". '$ROOT/files/etc/init.d/wireguard-client'; start" >/dev/null 2>&1 \
   && grep -qx 'Endpoint = 203.0.113.10:51820' "$TMP/setconf.txt"; then
	ok "wg_resolve uses wg.server_ip for the first peer when DNS and wg.resolved are empty"
else
	bad "server_ip fallback: $(cat "$TMP/setconf.txt" 2>/dev/null)"
fi

# A working DNS answer wins over the saved IP.
rm -f "$TMP/setconf.txt" "$TMP/panel/wg.resolved"
if PATH="$TMP/bin:$PATH" NS_IP=198.51.100.20 \
	AURORA_WG_JSON="$TMP/panel/wg.json" AURORA_WG_CACHE="$TMP/panel/wg.resolved" AURORA_WG_SERVER_IP="$TMP/panel/wg.server_ip" \
	sh -c ". '$ROOT/files/etc/init.d/wireguard-client'; start" >/dev/null 2>&1 \
   && grep -qx 'Endpoint = 198.51.100.20:51820' "$TMP/setconf.txt" \
   && grep -qx 'freeiptvonline.org 198.51.100.20' "$TMP/panel/wg.resolved"; then
	ok "wg_resolve prefers a fresh DNS answer over wg.server_ip"
else
	bad "fresh dns: $(cat "$TMP/setconf.txt" 2>/dev/null) resolved=$(cat "$TMP/panel/wg.resolved" 2>/dev/null)"
fi

if [ "$fail" -eq 0 ]; then echo "All WireGuard resolve tests passed."; else echo "$fail WireGuard resolve test(s) failed." >&2; exit 1; fi
