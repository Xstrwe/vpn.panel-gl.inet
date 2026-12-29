#!/bin/sh
# vpn.sh proto stops the active protocol before preparing the next one, so a
# dead tunnel DNS path cannot block the switch. A failed target brings the
# previous protocol back.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SH=$ROOT/files/etc/panel/vpn.sh
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
D=$TMP/panel
mkdir -p "$D" "$TMP/bin" "$TMP/initd" "$TMP/hooks"
cp "$ROOT/files/etc/xray/gen.uc" "$D/gen.uc"
printf '#!/bin/sh\nexit 0\n' > "$D/tproxy.sh"
chmod 755 "$D/tproxy.sh"

if [ -x /tmp/ucode-build/ucode ]; then
	cat > "$TMP/bin/ucode" <<'EOF'
#!/bin/sh
LD_LIBRARY_PATH=/tmp/ucode-build exec /tmp/ucode-build/ucode -L /tmp/ucode-build "$@"
EOF
elif command -v ucode >/dev/null 2>&1; then
	ln -sf "$(command -v ucode)" "$TMP/bin/ucode"
else
	echo "FAIL - ucode is required to generate the VLESS config" >&2
	exit 1
fi

# DNS works only after the previous protocol has released its tunnel DNS path.
cat > "$TMP/bin/nslookup" <<EOF
#!/bin/sh
if [ -f "$TMP/dns-dead" ]; then exit 1; fi
printf 'Server: 127.0.0.1\nAddress: 127.0.0.1#53\n\nName: %s\nAddress: 203.0.113.44\n' "\$1"
EOF
cat > "$TMP/bin/ip" <<EOF
#!/bin/sh
if [ "\$1 \$2" = "link show" ] && [ "\$3" = wg-aurora ] && [ -f "$TMP/wg.up" ]; then exit 0; fi
exit 1
EOF
cat > "$TMP/initd/wireguard-client" <<EOF
#!/bin/sh
echo "wireguard-client \$1" >> "$TMP/svc.log"
case "\$1" in
  start|restart) touch "$TMP/wg.up" "$TMP/dns-dead" ;;
  stop) rm -f "$TMP/wg.up" "$TMP/dns-dead" ;;
esac
exit 0
EOF
for nm in xray-client hysteria-client naive-client openconnect-client; do
	printf '#!/bin/sh\necho "%s $1" >> "%s/svc.log"\nexit 0\n' "$nm" "$TMP" > "$TMP/initd/$nm"
done
cat > "$TMP/hooks/steer.sh" <<EOF
#!/bin/sh
echo "steer \$1 \$2" >> "$TMP/steer.log"
exit 0
EOF
cat > "$TMP/hooks/xrestart-ok.sh" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/hooks/xrestart-fail.sh" <<'EOF'
#!/bin/sh
exit 1
EOF
cat > "$TMP/hooks/probe-ok.sh" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$TMP/bin/"* "$TMP/initd/"* "$TMP/hooks/"*

printf 'vless://11111111-2222-3333-4444-555555555555@vpn.example:443?security=none&type=tcp#t\n' > "$D/link.txt"
echo '{"protocol":"wireguard","settings":{"peers":[{"endpoint":"192.0.2.40:51820"}]}}' > "$D/wg.json"
echo wg > "$D/proto"
echo ru > "$D/mode"
touch "$TMP/wg.up" "$TMP/dns-dead"

run_proto() {
	env PATH="$TMP/bin:$PATH" VLESS_PANEL_DIR="$D" VLESS_INITD="$TMP/initd" \
		VLESS_WG_BIN="$TMP/bin/nslookup" VLESS_WG_SYSMOD="$TMP" \
		VLESS_AURORA_SPLIT="$ROOT/files/usr/libexec/vpn-panel/aurora-split.sh" \
		VLESS_AU_STEER="$TMP/hooks/steer.sh" VLESS_AU_SKIP_XRAY_TEST=1 \
		VLESS_AU_XRESTART="$1" VLESS_AU_PROBE="$TMP/hooks/probe-ok.sh" \
		VLESS_AU_DNSCHECK="$TMP/hooks/probe-ok.sh" VLESS_AU_NOLISTENCHECK=1 \
		"$SH" proto "$2"
}

: > "$TMP/svc.log"
: > "$TMP/steer.log"
if out=$(run_proto "$TMP/hooks/xrestart-ok.sh" vless 2>"$TMP/err") \
   && [ "$out" = OK ] && [ "$(cat "$D/proto")" = vless ] \
   && grep -qx 'wireguard-client stop' "$TMP/svc.log" \
   && [ ! -f "$TMP/dns-dead" ] \
   && grep -q '203.0.113.44' "$D/config.json"; then
	ok "proto vless succeeds after the previous protocol releases its dead DNS path"
else
	bad "dead dns switch: out=${out:-} err=$(cat "$TMP/err" 2>/dev/null) proto=$(cat "$D/proto" 2>/dev/null) log=$(tr '\n' ';' < "$TMP/svc.log")"
fi

# A valid target that fails after the previous protocol was stopped restores it.
echo wg > "$D/proto"
touch "$TMP/wg.up" "$TMP/dns-dead"
: > "$TMP/svc.log"
: > "$TMP/steer.log"
rc=0
out=$(run_proto "$TMP/hooks/xrestart-fail.sh" vless 2>"$TMP/err") || rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q '^ERROR: Xray did not start' \
   && [ "$(cat "$D/proto")" = wg ] \
   && grep -qx 'wireguard-client stop' "$TMP/svc.log" \
   && grep -Eqx 'wireguard-client (start|restart)' "$TMP/svc.log" \
   && grep -qx 'steer wg up' "$TMP/steer.log" \
   && [ -f "$TMP/wg.up" ]; then
	ok "a failed proto switch restores the previous protocol and its steering"
else
	bad "restore: rc=$rc out=$out err=$(cat "$TMP/err" 2>/dev/null) proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/svc.log") steer=$(tr '\n' ';' < "$TMP/steer.log")"
fi

if [ "$fail" -eq 0 ]; then echo "All protocol switch DNS tests passed."; else echo "$fail protocol switch DNS test(s) failed." >&2; exit 1; fi
