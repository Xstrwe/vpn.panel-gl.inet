#!/bin/sh
# OpenConnect DNS: apply tunnel servers to dnsmasq, ignore other interfaces,
# and remove the override on disconnect or service_stopped.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
HELPER=$ROOT/files/usr/libexec/vpn-panel/oc-dns.sh
INIT=$ROOT/files/etc/init.d/openconnect-client
HOOK_UP=$ROOT/files/etc/vpnc/post-connect.d/aurora-openconnect-dns
HOOK_RE=$ROOT/files/etc/vpnc/reconnect.d/aurora-openconnect-dns
HOOK_DOWN=$ROOT/files/etc/vpnc/disconnect.d/aurora-openconnect-dns
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/dns" "$TMP/var" "$TMP/lib"

cat > "$TMP/bin/ip" <<EOF
#!/bin/sh
echo "ip \$*" >> "$TMP/calls.log"
case "\$*" in
  "-6 addr show dev oc-aurora")
    [ -f "$TMP/oc.ipv6" ] && echo "    inet6 fd00::2/64 scope global"
    exit 0
    ;;
esac
exit 0
EOF
cat > "$TMP/dnsmasq" <<EOF
#!/bin/sh
echo "dnsmasq \$*" >> "$TMP/calls.log"
exit 0
EOF
chmod 755 "$TMP/bin/"* "$TMP/dnsmasq"
printf 'conf-dir=%s,*.conf\n' "$TMP/dns" > "$TMP/var/dnsmasq.conf.cfg1"
cp "$HELPER" "$TMP/lib/oc-dns.sh"
chmod 755 "$TMP/lib/oc-dns.sh"

run_dns() {
	env PATH="$TMP/bin:$PATH" \
		AURORA_OC_DNS_DIRS="$TMP/dns.dirs" AURORA_OC_DNS_READY="$TMP/dns.ready" \
		AURORA_DNSMASQ_CONF="$TMP/var/dnsmasq.conf.*" AURORA_DNSMASQ_INIT="$TMP/dnsmasq" \
		TUNDEV="$1" INTERNAL_IP4_DNS="$2" INTERNAL_IP6_DNS="$3" \
		sh "$TMP/lib/oc-dns.sh" "$4"
}

: > "$TMP/calls.log"
if run_dns oc-aurora "10.10.20.1 1.1.1.1" "fd00::1" up \
   && grep -qx 'no-resolv' "$TMP/dns/aurora-openconnect-dns.conf" \
   && grep -qx 'server=10.10.20.1' "$TMP/dns/aurora-openconnect-dns.conf" \
   && grep -qx 'server=1.1.1.1' "$TMP/dns/aurora-openconnect-dns.conf" \
   && ! grep -q 'fd00::1' "$TMP/dns/aurora-openconnect-dns.conf" \
   && [ "$(stat -c %a "$TMP/dns/aurora-openconnect-dns.conf")" = 644 ] \
   && [ -f "$TMP/dns.ready" ] \
   && grep -qx 'dnsmasq restart' "$TMP/calls.log" \
   && ! grep -q 'ip rule' "$TMP/calls.log"; then
	ok "OpenConnect post-connect points dnsmasq at the tunnel DNS servers"
else
	bad "dns up: $(cat "$TMP/dns/aurora-openconnect-dns.conf" 2>/dev/null) $(tr '\n' ';' < "$TMP/calls.log")"
fi

touch "$TMP/oc.ipv6"
: > "$TMP/calls.log"
if run_dns oc-aurora "10.10.20.1" "fd00::1" up \
   && grep -qx 'server=fd00::1' "$TMP/dns/aurora-openconnect-dns.conf"; then
	ok "OpenConnect DNS includes IPv6 servers when oc-aurora has an IPv6 address"
else
	bad "dns ipv6: $(cat "$TMP/dns/aurora-openconnect-dns.conf" 2>/dev/null)"
fi
rm -f "$TMP/oc.ipv6"

: > "$TMP/calls.log"
if run_dns oc-aurora "10.10.20.1" "" down \
   && [ ! -e "$TMP/dns/aurora-openconnect-dns.conf" ] \
   && [ ! -e "$TMP/dns.ready" ] \
   && grep -qx 'dnsmasq restart' "$TMP/calls.log"; then
	ok "OpenConnect disconnect removes the DNS override and restarts dnsmasq"
else
	bad "dns down: $(tr '\n' ';' < "$TMP/calls.log")"
fi

: > "$TMP/calls.log"
rm -f "$TMP/dns.ready"
if run_dns tun0 "9.9.9.9" "" up \
   && [ ! -e "$TMP/dns/aurora-openconnect-dns.conf" ] \
   && [ ! -e "$TMP/dns.ready" ] \
   && ! grep -q 'dnsmasq' "$TMP/calls.log"; then
	ok "OpenConnect DNS ignores a tunnel that is not oc-aurora"
else
	bad "other iface: $(tr '\n' ';' < "$TMP/calls.log")"
fi

: > "$TMP/calls.log"
if run_dns oc-aurora "" "" up \
   && [ ! -e "$TMP/dns/aurora-openconnect-dns.conf" ] \
   && [ -f "$TMP/dns.ready" ] \
   && ! grep -q 'dnsmasq' "$TMP/calls.log"; then
	ok "OpenConnect without tunnel DNS servers leaves dnsmasq unchanged"
else
	bad "no dns: $(tr '\n' ';' < "$TMP/calls.log")"
fi

# Hooks only call the helper and do not exit the caller.
cat > "$TMP/hook-run.sh" <<EOF
#!/bin/sh
TUNDEV=oc-aurora
INTERNAL_IP4_DNS=10.10.20.1
INTERNAL_IP6_DNS=
. "$HOOK_UP"
echo after-up
. "$HOOK_RE"
echo after-reconnect
. "$HOOK_DOWN"
echo after-down
EOF
chmod 755 "$TMP/hook-run.sh"
# Point the packaged helper path at the test copy.
mkdir -p "$TMP/usr/libexec/vpn-panel"
# Hooks call the installed path; run them with a PATH wrapper instead.
sed "s|/usr/libexec/vpn-panel/oc-dns.sh|$TMP/lib/oc-dns.sh|g" "$HOOK_UP" > "$TMP/hook-up"
sed "s|/usr/libexec/vpn-panel/oc-dns.sh|$TMP/lib/oc-dns.sh|g" "$HOOK_RE" > "$TMP/hook-re"
sed "s|/usr/libexec/vpn-panel/oc-dns.sh|$TMP/lib/oc-dns.sh|g" "$HOOK_DOWN" > "$TMP/hook-down"
: > "$TMP/calls.log"
out=$(env PATH="$TMP/bin:$PATH" \
	AURORA_OC_DNS_DIRS="$TMP/dns.dirs" AURORA_OC_DNS_READY="$TMP/dns.ready" \
	AURORA_DNSMASQ_CONF="$TMP/var/dnsmasq.conf.*" AURORA_DNSMASQ_INIT="$TMP/dnsmasq" \
	sh -c "TUNDEV=oc-aurora; INTERNAL_IP4_DNS=10.10.20.1; . '$TMP/hook-up'; echo after-up; . '$TMP/hook-re'; echo after-reconnect; . '$TMP/hook-down'; echo after-down")
if [ "$out" = "after-up
after-reconnect
after-down" ] && [ ! -e "$TMP/dns/aurora-openconnect-dns.conf" ]; then
	ok "vpnc DNS hooks call the helper and return to vpnc-script"
else
	bad "hooks: out=$(printf '%s' "$out" | tr '\n' ';')"
fi

# service_stopped removes a leftover override if disconnect never ran.
run_dns oc-aurora "10.10.20.1" "" up >/dev/null
mkdir -p "$TMP/init-bin"
cat > "$TMP/init-bin/ip" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$TMP/init-bin/ip"
# service_stopped calls the installed helper path; invoke the same cleanup.
if env PATH="$TMP/init-bin:$TMP/bin:$PATH" \
	AURORA_OC_DNS="$TMP/lib/oc-dns.sh" \
	AURORA_OC_DNS_DIRS="$TMP/dns.dirs" AURORA_OC_DNS_READY="$TMP/dns.ready" \
	AURORA_DNSMASQ_CONF="$TMP/var/dnsmasq.conf.*" AURORA_DNSMASQ_INIT="$TMP/dnsmasq" \
	sh -c ". '$INIT'; service_stopped" \
   && [ ! -e "$TMP/dns/aurora-openconnect-dns.conf" ]; then
	ok "openconnect-client service_stopped removes a leftover DNS override"
else
	bad "service_stopped: $(ls "$TMP/dns" 2>/dev/null)"
fi

if [ "$fail" -eq 0 ]; then echo "All OpenConnect DNS tests passed."; else echo "$fail OpenConnect DNS test(s) failed." >&2; exit 1; fi
