#!/bin/sh
# WireGuard DNS: apply saved servers while the tunnel is up, restore them on stop,
# and drop old steering before the WireGuard connectivity probe.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
INIT=$ROOT/files/etc/init.d/wireguard-client
SH=$ROOT/files/etc/panel/vpn.sh
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/dns" "$TMP/initd" "$TMP/hooks"
D=$TMP/etc/xray
mkdir -p "$D"

cat > "$TMP/bin/ip" <<EOF
#!/bin/sh
echo "ip \$*" >> "$TMP/calls.log"
exit 0
EOF
cat > "$TMP/bin/wg" <<'EOF'
#!/bin/sh
cat >/dev/null
exit 0
EOF
cat > "$TMP/bin/nslookup" <<'EOF'
#!/bin/sh
printf 'Name: x\nAddress: 192.0.2.40\n'
EOF
cat > "$TMP/dnsmasq" <<EOF
#!/bin/sh
echo "dnsmasq \$*" >> "$TMP/calls.log"
exit 0
EOF
chmod 755 "$TMP/bin/"* "$TMP/dnsmasq"

mkdir -p "$TMP/var" "$TMP/resolv"
printf 'conf-dir=%s,*.conf\n' "$TMP/dns" > "$TMP/var/dnsmasq.conf.cfg1"
printf 'nameserver 127.0.0.1\n' > "$TMP/resolv/resolv.conf"
run_wg() {
	env PATH="$TMP/bin:$PATH" \
		AURORA_WG_JSON="$TMP/wg.json" AURORA_WG_CACHE="$TMP/wg.resolved" \
		AURORA_WG_DNS_STATE="$TMP/dns.rules" AURORA_WG_DNS_DIRS="$TMP/dns.dirs" \
		AURORA_WG_DNS_RESOLV="$TMP/dns.resolv" \
		AURORA_DNSMASQ_CONF="$TMP/var/dnsmasq.conf.*" \
		AURORA_DNSMASQ_INIT="$TMP/dnsmasq" AURORA_RESOLV_CONF="$TMP/resolv/resolv.conf" \
		sh -c ". '$INIT'; $1"
}

echo '{"protocol":"wireguard","settings":{"secretKey":"SECRET","address":["10.8.0.2/32"],"mtu":1420,"dns":["10.8.0.1","1.1.1.1"],"peers":[{"publicKey":"PUB","endpoint":"192.0.2.40:51820","allowedIPs":["0.0.0.0/0"]}]}}' > "$TMP/wg.json"
: > "$TMP/calls.log"
if ( umask 077; run_wg start ) && grep -qx 'no-resolv' "$TMP/dns/aurora-wireguard-dns.conf" \
   && grep -qx 'server=10.8.0.1' "$TMP/dns/aurora-wireguard-dns.conf" \
   && grep -qx 'server=1.1.1.1' "$TMP/dns/aurora-wireguard-dns.conf" \
   && [ "$(stat -c %a "$TMP/dns/aurora-wireguard-dns.conf")" = 644 ] \
   && grep -qx 'ip rule add to 10.8.0.1 lookup 871 pref 870' "$TMP/calls.log" \
   && grep -qx 'ip rule add to 1.1.1.1 lookup 871 pref 870' "$TMP/calls.log" \
   && grep -qx 'dnsmasq restart' "$TMP/calls.log"; then
	ok "starting WireGuard points dnsmasq at the saved DNS servers through wg-aurora"
else
	bad "dns up: $(cat "$TMP/dns/aurora-wireguard-dns.conf" 2>/dev/null) $(tr '\n' ';' < "$TMP/calls.log")"
fi

: > "$TMP/calls.log"
if run_wg stop && [ ! -e "$TMP/dns/aurora-wireguard-dns.conf" ] && [ ! -e "$TMP/dns.rules" ] \
   && grep -qx 'ip rule del to 10.8.0.1 lookup 871' "$TMP/calls.log" \
   && grep -qx 'dnsmasq restart' "$TMP/calls.log"; then
	ok "stopping WireGuard removes the DNS override and restores the previous resolver"
else
	bad "dns down: $(tr '\n' ';' < "$TMP/calls.log")"
fi

# A leftover override must not survive a stop when the tunnel is already down.
mkdir -p "$TMP/dns"
printf 'no-resolv\nserver=9.9.9.9\n' > "$TMP/dns/aurora-wireguard-dns.conf"
echo 9.9.9.9 > "$TMP/dns.rules"
run_wg stop
if [ ! -e "$TMP/dns/aurora-wireguard-dns.conf" ] && [ ! -e "$TMP/dns.rules" ]; then
	ok "a stale WireGuard DNS override is cleared when the tunnel is down"
else
	bad "stale dns override survived stop"
fi

echo '{"protocol":"wireguard","settings":{"secretKey":"SECRET","address":["10.8.0.2/32"],"mtu":1420,"peers":[{"publicKey":"PUB","endpoint":"192.0.2.40:51820","allowedIPs":["0.0.0.0/0"]}]}}' > "$TMP/wg.json"
: > "$TMP/calls.log"
if run_wg start && [ ! -e "$TMP/dns/aurora-wireguard-dns.conf" ] && ! grep -q 'dnsmasq' "$TMP/calls.log"; then
	ok "a WireGuard config without DNS leaves the router resolver unchanged"
else
	bad "no dns: $(tr '\n' ';' < "$TMP/calls.log")"
fi
run_wg stop >/dev/null 2>&1 || true

# Search domains are names; IPv6 servers are skipped when wg-aurora has no IPv6 address.
echo '{"protocol":"wireguard","settings":{"secretKey":"SECRET","address":["10.8.0.2/32"],"mtu":1420,"dns":["10.8.0.1","fd00::1","corp.example"],"peers":[{"publicKey":"PUB","endpoint":"192.0.2.40:51820","allowedIPs":["0.0.0.0/0"]}]}}' > "$TMP/wg.json"
: > "$TMP/calls.log"
if run_wg start && grep -qx 'server=10.8.0.1' "$TMP/dns/aurora-wireguard-dns.conf" \
   && ! grep -q 'fd00::1' "$TMP/dns/aurora-wireguard-dns.conf" \
   && ! grep -q 'ip -6 rule add to fd00::1' "$TMP/calls.log" \
   && grep -qx 'search corp.example' "$TMP/resolv/resolv.conf" \
   && grep -qx 'nameserver 127.0.0.1' "$TMP/resolv/resolv.conf"; then
	ok "WireGuard DNS treats names as search domains and skips IPv6 servers without an IPv6 address"
else
	bad "dns classify: $(cat "$TMP/dns/aurora-wireguard-dns.conf" 2>/dev/null) $(cat "$TMP/resolv/resolv.conf") $(tr '\n' ';' < "$TMP/calls.log")"
fi
run_wg stop
if [ "$(cat "$TMP/resolv/resolv.conf")" = "nameserver 127.0.0.1" ]; then
	ok "stopping WireGuard restores the previous resolv.conf search list"
else
	bad "resolv restore: $(cat "$TMP/resolv/resolv.conf")"
fi

# Activation: old Xray steering is removed before the WireGuard probe.
echo vless > "$D/proto"
echo '{"protocol":"wireguard","settings":{"peers":[{"endpoint":"192.0.2.40:51820"}]}}' > "$D/wg.json"
cat > "$TMP/bin/nft" <<'EOF'
#!/bin/sh
[ "$1" = list ] && [ "$4" = xray ] && exit 0
exit 1
EOF
cat > "$D/tproxy.sh" <<EOF
#!/bin/sh
echo "tproxy \$1" >> "$TMP/order.log"
EOF
cat > "$TMP/hooks/probe.sh" <<EOF
#!/bin/sh
echo probe >> "$TMP/order.log"
grep -qx 'tproxy down' "$TMP/order.log"
EOF
cat > "$TMP/hooks/steer.sh" <<EOF
#!/bin/sh
echo "steer \$1 \$2" >> "$TMP/order.log"
exit 0
EOF
cat > "$TMP/hooks/dns-ok.sh" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/hooks/svc-wg.sh" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/bin/wg-ok" <<'EOF'
#!/bin/sh
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$TMP/initd/wireguard-client"
chmod 755 "$TMP/bin/nft" "$TMP/bin/wg-ok" "$TMP/hooks/"* "$TMP/initd/wireguard-client" "$D/tproxy.sh"
: > "$TMP/order.log"
o=$(env PATH="$TMP/bin:$PATH" VLESS_PANEL_DIR="$D" VLESS_INITD="$TMP/initd" \
	VLESS_WG_BIN="$TMP/bin/wg-ok" VLESS_WG_SYSMOD="$TMP" \
	VLESS_AU_STEER="$TMP/hooks/steer.sh" VLESS_AU_PROBE="$TMP/hooks/probe.sh" \
	VLESS_AU_DNSCHECK="$TMP/hooks/dns-ok.sh" VLESS_AU_SVC_RESTART="$TMP/hooks/svc-wg.sh" \
	VLESS_AU_NOLISTENCHECK=1 "$SH" proto wg 2>&1 || true)
if [ "$o" = OK ] && [ "$(sed -n '1p' "$TMP/order.log")" = "tproxy down" ] \
   && grep -qx probe "$TMP/order.log"; then
	ok "WireGuard activation drops the old port-53 steering before the connectivity probe"
else
	bad "activation order ($o | $(tr '\n' ';' < "$TMP/order.log"))"
fi

echo '{"protocol":"wireguard","settings":{"secretKey":"SECRET","address":["10.8.0.2/32"],"mtu":1420,"dns":["10.8.0.1"],"peers":[{"publicKey":"PUB","endpoint":"192.0.2.40:51820","allowedIPs":["0.0.0.0/0"]}]}}' > "$TMP/wg.json"
: > "$TMP/calls.log"
rm -f "$TMP/dns/aurora-wireguard-dns.conf"
if AURORA_LAUNCH_ONLY=1 run_wg start && [ ! -e "$TMP/dns/aurora-wireguard-dns.conf" ] \
   && ! grep -q 'dnsmasq' "$TMP/calls.log" && grep -q 'ip link add wg-aurora' "$TMP/calls.log"; then
	ok "launch-only WireGuard brings the interface up and does not apply DNS"
else
	bad "launch-only dns: $(tr '\n' ';' < "$TMP/calls.log")"
fi

if [ "$fail" -eq 0 ]; then echo "All WireGuard DNS tests passed."; else echo "$fail WireGuard DNS test(s) failed." >&2; exit 1; fi
