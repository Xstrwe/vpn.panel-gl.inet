#!/bin/sh
# Switching to Hysteria must drop the previous protocol's DNS steering before the DNS check,
# and a failed check must put that steering back without stopping the previous service.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SH=$ROOT/files/etc/panel/vpn.sh
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
D=$TMP/etc/xray
HYD=$TMP/etc/hysteria
mkdir -p "$D" "$HYD" "$TMP/bin" "$TMP/initd" "$TMP/hooks"

echo vless > "$D/proto"
echo '{}' > "$D/config.json"
echo 'server: hy.example:443' > "$HYD/client.yaml"
echo hysteria > "$TMP/pidof.state"

cat > "$TMP/bin/pidof" <<'EOF'
#!/bin/sh
UP=$(cat "$PIDOF_FILE" 2>/dev/null)
for p in $UP; do [ "$p" = "$1" ] && { echo 4242; exit 0; }; done
exit 1
EOF
# Only the Xray steering table is present, as after a live VLESS session.
cat > "$TMP/bin/nft" <<'EOF'
#!/bin/sh
echo "nft $*" >> "$NFT_LOG"
[ "$1" = list ] && [ "$2" = table ] && [ "$3" = inet ] && [ "$4" = xray ] && exit 0
exit 1
EOF
cat > "$D/tproxy.sh" <<EOF
#!/bin/sh
echo "tproxy \$1" >> "$TMP/order.log"
EOF
cat > "$TMP/hooks/steer.sh" <<EOF
#!/bin/sh
echo "steer \$1 \$2" >> "$TMP/order.log"
EOF
cat > "$TMP/hooks/dns-ok.sh" <<EOF
#!/bin/sh
echo "dns" >> "$TMP/order.log"
# The old Xray DNS redirect must already be gone when this check runs.
grep -qx 'tproxy down' "$TMP/order.log"
EOF
cat > "$TMP/hooks/dns-fail.sh" <<EOF
#!/bin/sh
echo "dns" >> "$TMP/order.log"
grep -qx 'tproxy down' "$TMP/order.log" || exit 1
exit 1
EOF
cat > "$TMP/hooks/probe-ok.sh" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/hooks/svc-ok.sh" <<EOF
#!/bin/sh
echo "\$1 \$2" >> "$TMP/svc.log"
exit 0
EOF
for nm in xray-client hysteria-client naive-client wireguard-client openconnect-client; do
	printf '#!/bin/sh\necho "%s $1" >> "%s/init.log"\nexit 0\n' "$nm" "$TMP" > "$TMP/initd/$nm"
done
cat > "$TMP/initd/xray-client" <<EOF
#!/bin/sh
echo "xray-client \$1" >> "$TMP/init.log"
case "\$1" in
  stop|disable) echo hysteria > "$TMP/pidof.state" ;;
  start|restart|enable) echo xray > "$TMP/pidof.state" ;;
esac
exit 0
EOF
chmod 755 "$TMP/bin/"* "$TMP/hooks/"* "$TMP/initd/"* "$D/tproxy.sh"

run() {
	env PATH="$TMP/bin:$PATH" PIDOF_FILE="$TMP/pidof.state" NFT_LOG="$TMP/nft.log" \
		VLESS_PANEL_DIR="$D" VLESS_HYSTERIA_DIR="$HYD" VLESS_INITD="$TMP/initd" \
		VLESS_HYSTERIA_BIN="$TMP/bin/pidof" VLESS_XRAY_BIN="$TMP/bin/pidof" \
		VLESS_AU_STEER="$TMP/hooks/steer.sh" VLESS_AU_PROBE="$TMP/hooks/probe-ok.sh" \
		VLESS_AU_DNSCHECK="$1" VLESS_AU_SVC_RESTART="$TMP/hooks/svc-ok.sh" \
		VLESS_AU_NOLISTENCHECK=1 VLESS_AU_STABLE_SECS=0 \
		"$SH" proto hy2
}

: > "$TMP/order.log"; : > "$TMP/init.log"; : > "$TMP/nft.log"
o=$(run "$TMP/hooks/dns-ok.sh" 2>&1 || true)
if [ "$o" = OK ] && [ "$(cat "$D/proto")" = hy2 ] \
   && grep -qx 'tproxy down' "$TMP/order.log" \
   && [ "$(grep -n -e 'tproxy down' -e 'dns' "$TMP/order.log" | head -1 | cut -d: -f2)" = "tproxy down" ]; then
	ok "Hysteria DNS is checked only after the previous Xray steering is removed"
else
	bad "success path ($o | $(tr '\n' ';' < "$TMP/order.log") | $(tr '\n' ';' < "$TMP/init.log"))"
fi

echo vless > "$D/proto"
echo xray > "$TMP/pidof.state"
: > "$TMP/order.log"; : > "$TMP/init.log"
o=$(run "$TMP/hooks/dns-fail.sh" 2>&1 || true)
if printf '%s\n' "$o" | grep -q 'DNS does not work through Hysteria' && [ "$(cat "$D/proto")" = vless ] \
   && grep -qx 'tproxy down' "$TMP/order.log" && grep -qx 'steer hy down' "$TMP/order.log" \
   && grep -qx 'tproxy up' "$TMP/order.log"; then
	ok "a failed Hysteria DNS check restores the previous Xray config and steering"
else
	bad "rollback path ($o | $(tr '\n' ';' < "$TMP/order.log") | $(tr '\n' ';' < "$TMP/init.log"))"
fi

if [ "$fail" -eq 0 ]; then echo "All DNS steering tests passed."; else echo "$fail DNS steering test(s) failed." >&2; exit 1; fi
