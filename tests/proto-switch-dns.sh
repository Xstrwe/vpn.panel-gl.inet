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
cat > "$D/tproxy.sh" <<EOF
#!/bin/sh
echo "tproxy \$1" >> "$TMP/svc.log"
[ "\$1" = down ] && rm -f "$TMP/dns-dead"
exit 0
EOF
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
cat > "$TMP/bin/pidof" <<EOF
#!/bin/sh
[ "\$1" = xray ] && [ -f "$TMP/xray.up" ] && { echo 4242; exit 0; }
[ "\$1" = hysteria ] && [ -f "$TMP/hy.up" ] && { echo 4243; exit 0; }
exit 1
EOF
cat > "$TMP/bin/killall" <<'EOF'
#!/bin/sh
exit 0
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
cat > "$TMP/initd/xray-client" <<EOF
#!/bin/sh
echo "xray-client \$1" >> "$TMP/svc.log"
case "\$1" in
  start|restart) touch "$TMP/xray.up" ;;
  stop) rm -f "$TMP/xray.up" ;;
esac
exit 0
EOF
cat > "$TMP/initd/hysteria-client" <<EOF
#!/bin/sh
echo "hysteria-client \$1" >> "$TMP/svc.log"
case "\$1" in
  start|restart) touch "$TMP/hy.up" "$TMP/dns-dead" ;;
  stop) rm -f "$TMP/hy.up" "$TMP/dns-dead" ;;
esac
exit 0
EOF
for nm in naive-client openconnect-client; do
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
cat > "$TMP/hooks/xrestart-fail.sh" <<EOF
#!/bin/sh
if [ ! -f "$TMP/xrestart.failed" ]; then
  touch "$TMP/xrestart.failed"
  exit 1
fi
echo "xray-client restart" >> "$TMP/svc.log"
touch "$TMP/xray.up"
exit 0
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

# Previous service already died, but its DNS rules are still installed.
echo hy2 > "$D/proto"
echo 'server: hy.example:443' > "$TMP/hy.yaml"
mkdir -p "$TMP/hysteria"
# hysteria config lives in VLESS_HYSTERIA_DIR; point the test at a temp dir below.
rm -f "$TMP/hy.up" "$TMP/wg.up"
touch "$TMP/dns-dead"
: > "$TMP/svc.log"
: > "$TMP/steer.log"
if out=$(env PATH="$TMP/bin:$PATH" VLESS_PANEL_DIR="$D" VLESS_INITD="$TMP/initd" \
	VLESS_HYSTERIA_DIR="$TMP/hysteria" VLESS_HYSTERIA_BIN="$TMP/bin/nslookup" \
	VLESS_AURORA_SPLIT="$ROOT/files/usr/libexec/vpn-panel/aurora-split.sh" \
	VLESS_AU_STEER="$TMP/hooks/steer.sh" VLESS_AU_SKIP_XRAY_TEST=1 \
	VLESS_AU_XRESTART="$TMP/hooks/xrestart-ok.sh" VLESS_AU_PROBE="$TMP/hooks/probe-ok.sh" \
	VLESS_AU_DNSCHECK="$TMP/hooks/probe-ok.sh" VLESS_AU_NOLISTENCHECK=1 \
	"$SH" proto vless 2>"$TMP/err") \
   && [ "$out" = OK ] && [ "$(cat "$D/proto")" = vless ] \
   && grep -qx 'hysteria-client stop' "$TMP/svc.log" \
   && grep -qx 'steer hy down' "$TMP/steer.log" \
   && [ ! -f "$TMP/dns-dead" ]; then
	ok "a dead previous service still releases its leftover DNS and steering before the switch"
else
	bad "dead service release: out=${out:-} err=$(cat "$TMP/err" 2>/dev/null) proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/svc.log") steer=$(tr '\n' ';' < "$TMP/steer.log")"
fi

# The dead previous service must not be started again if the target fails.
echo hy2 > "$D/proto"
rm -f "$TMP/hy.up" "$TMP/xrestart.failed"
touch "$TMP/dns-dead"
: > "$TMP/svc.log"
rc=0
out=$(env PATH="$TMP/bin:$PATH" VLESS_PANEL_DIR="$D" VLESS_INITD="$TMP/initd" \
	VLESS_HYSTERIA_DIR="$TMP/hysteria" VLESS_HYSTERIA_BIN="$TMP/bin/nslookup" \
	VLESS_AURORA_SPLIT="$ROOT/files/usr/libexec/vpn-panel/aurora-split.sh" \
	VLESS_AU_STEER="$TMP/hooks/steer.sh" VLESS_AU_SKIP_XRAY_TEST=1 \
	VLESS_AU_XRESTART="$TMP/hooks/xrestart-fail.sh" VLESS_AU_PROBE="$TMP/hooks/probe-ok.sh" \
	VLESS_AU_DNSCHECK="$TMP/hooks/probe-ok.sh" VLESS_AU_NOLISTENCHECK=1 \
	"$SH" proto vless 2>"$TMP/err") || rc=$?
if [ "$rc" != 0 ] && [ "$(cat "$D/proto")" = hy2 ] \
   && grep -qx 'hysteria-client stop' "$TMP/svc.log" \
   && ! grep -Eqx 'hysteria-client (start|restart)' "$TMP/svc.log" \
   && [ ! -f "$TMP/hy.up" ]; then
	ok "a failed switch does not restart a previous service that was already down"
else
	bad "dead service restore: rc=$rc out=$out proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/svc.log")"
fi

# Xray to Xray: drop steering and stop Xray before resolving, without disabling it first.
mkdir -p "$TMP/hysteria"
printf '%s\n' '{"address":"socks.example","port":1080,"user":"","pass":""}' > "$D/socks.json"
printf '%s\n' '{"outbounds":[{"protocol":"vless","settings":{"address":"192.0.2.10"}}]}' > "$D/config.json"
echo 192.0.2.10 > "$D/server_ip"
echo vless > "$D/proto"
touch "$TMP/xray.up" "$TMP/dns-dead"
: > "$TMP/svc.log"
if out=$(run_proto "$TMP/hooks/xrestart-ok.sh" socks 2>"$TMP/err") \
   && [ "$out" = OK ] && [ "$(cat "$D/proto")" = socks ] \
   && [ "$(sed -n '1,2p' "$TMP/svc.log" | tr '\n' ' ')" = "tproxy down xray-client stop " ] \
   && ! grep -qx 'xray-client disable' "$TMP/svc.log"; then
	ok "an Xray-to-Xray switch drops steering and stops Xray before resolving"
else
	bad "xray switch: out=${out:-} err=$(cat "$TMP/err" 2>/dev/null) proto=$(cat "$D/proto") log=$(tr '\n' ';' < "$TMP/svc.log")"
fi

# Failed Xray-to-Xray switch restores the previous config and server_ip.
printf '%s\n' '{"outbounds":[{"protocol":"vless","settings":{"address":"192.0.2.10"}}]}' > "$D/config.json"
echo 192.0.2.10 > "$D/server_ip"
echo vless > "$D/proto"
touch "$TMP/xray.up"
rm -f "$TMP/xrestart.failed"
: > "$TMP/svc.log"
rc=0
out=$(run_proto "$TMP/hooks/xrestart-fail.sh" socks 2>"$TMP/err") || rc=$?
if [ "$rc" != 0 ] && [ "$(cat "$D/proto")" = vless ] \
   && grep -q '192.0.2.10' "$D/config.json" \
   && [ "$(cat "$D/server_ip")" = 192.0.2.10 ] \
   && grep -Eqx 'xray-client (start|restart)' "$TMP/svc.log"; then
	ok "a failed Xray-to-Xray switch restores the previous config and server_ip"
else
	bad "xray restore: rc=$rc out=$out proto=$(cat "$D/proto") ip=$(cat "$D/server_ip") cfg=$(cat "$D/config.json") log=$(tr '\n' ';' < "$TMP/svc.log")"
fi

# Coordinated Cardinal activation must not restart the previous protocol.
echo hy2 > "$D/proto"
touch "$TMP/hy.up" "$TMP/dns-dead"
rm -f "$TMP/xrestart.failed" "$D/cardinal.released"
: > "$TMP/svc.log"
rc=0
out=$(env PATH="$TMP/bin:$PATH" VLESS_PANEL_DIR="$D" VLESS_INITD="$TMP/initd" \
	VLESS_HYSTERIA_DIR="$TMP/hysteria" VLESS_HYSTERIA_BIN="$TMP/bin/nslookup" \
	VLESS_AURORA_SPLIT="$ROOT/files/usr/libexec/vpn-panel/aurora-split.sh" \
	VLESS_AU_STEER="$TMP/hooks/steer.sh" VLESS_AU_SKIP_XRAY_TEST=1 \
	VLESS_AU_XRESTART="$TMP/hooks/xrestart-fail.sh" VLESS_AU_PROBE="$TMP/hooks/probe-ok.sh" \
	VLESS_AU_DNSCHECK="$TMP/hooks/probe-ok.sh" VLESS_AU_NOLISTENCHECK=1 \
	CARDINAL_PROTO_BUDGET=8 \
	sh -c '"$0" release >/dev/null && "$0" cardinal-proto vless' "$SH" 2>"$TMP/err") || rc=$?
if [ "$rc" != 0 ] && [ -f "$D/cardinal.released" ] \
   && ! grep -Eqx 'hysteria-client (start|restart)' "$TMP/svc.log" \
   && ! grep -Eqx 'xray-client (start|restart)' "$TMP/svc.log"; then
	ok "a coordinated activation failure leaves the target stopped and keeps released state"
else
	bad "coord fail: rc=$rc out=$out proto=$(cat "$D/proto") released=$( [ -f "$D/cardinal.released" ] && echo yes || echo no) log=$(tr '\n' ';' < "$TMP/svc.log") err=$(cat "$TMP/err")"
fi

# A coordinated timeout must kill the whole activation group and disable the target.
echo hy2 > "$D/proto"
touch "$TMP/hy.up"
rm -f "$TMP/late-start" "$D/cardinal.released"
cat > "$TMP/hooks/xrestart-slow.sh" <<EOF
#!/bin/sh
sleep 6
echo late > "$TMP/late-start"
echo "xray-client restart" >> "$TMP/svc.log"
touch "$TMP/xray.up"
exit 0
EOF
chmod 755 "$TMP/hooks/xrestart-slow.sh"
: > "$TMP/svc.log"
rc=0
out=$(env PATH="$TMP/bin:$PATH" VLESS_PANEL_DIR="$D" VLESS_INITD="$TMP/initd" \
	VLESS_HYSTERIA_DIR="$TMP/hysteria" VLESS_HYSTERIA_BIN="$TMP/bin/nslookup" \
	VLESS_AURORA_SPLIT="$ROOT/files/usr/libexec/vpn-panel/aurora-split.sh" \
	VLESS_AU_STEER="$TMP/hooks/steer.sh" VLESS_AU_SKIP_XRAY_TEST=1 \
	VLESS_AU_XRESTART="$TMP/hooks/xrestart-slow.sh" VLESS_AU_PROBE="$TMP/hooks/probe-ok.sh" \
	VLESS_AU_DNSCHECK="$TMP/hooks/probe-ok.sh" VLESS_AU_NOLISTENCHECK=1 \
	CARDINAL_PROTO_BUDGET=2 CARDINAL_RELEASE_WAIT=4 \
	"$SH" cardinal-proto vless 2>"$TMP/err") || rc=$?
sleep 6
if [ "$rc" != 0 ] && [ ! -f "$TMP/late-start" ] \
   && grep -qx 'xray-client disable' "$TMP/svc.log"; then
	ok "a coordinated timeout kills the activation group and disables the target"
else
	bad "coord timeout: rc=$rc late=$( [ -f "$TMP/late-start" ] && echo yes || echo no) log=$(tr '\n' ';' < "$TMP/svc.log") err=$(cat "$TMP/err")"
fi

if grep -A16 '^cardinal-activate)' "$SH" | grep -q 'CARDINAL_PROTO_BUDGET:-90' \
   && grep -A16 '^cardinal-activate)' "$SH" | grep -q 'XRESTART_MAX' \
   && ! grep -A16 '^cardinal-activate)' "$SH" | grep -q 'XSTART_WAIT=' \
   && ! grep -A16 '^cardinal-activate)' "$SH" | grep -q 'STABLE_SECS=0' \
   && grep -q 'setsid sh "$0" cardinal-activate' "$SH"; then
	ok "cardinal-activate keeps the normal start limits and caps restarts at the remaining budget"
else
	bad "cardinal-activate limits missing"
fi
rc=0
out=$(VLESS_PANEL_DIR="$D" "$SH" cardinal-activate bogus 2>"$TMP/err") || rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'cardinal-activate'; then
	ok "cardinal-activate rejects an unknown protocol"
else
	bad "cardinal-activate validation: rc=$rc err=$(cat "$TMP/err")"
fi

if [ "$fail" -eq 0 ]; then echo "All protocol switch DNS tests passed."; else echo "$fail protocol switch DNS test(s) failed." >&2; exit 1; fi
