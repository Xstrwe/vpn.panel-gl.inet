#!/bin/sh
# "Включить" / "Выключить" start and stop only the active protocol's service.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SH=$ROOT/files/etc/panel/vpn.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

D=$TMP/etc/xray
mkdir -p "$D" "$TMP/initd" "$TMP/bin" "$TMP/hy" "$TMP/na" "$TMP/hooks"
echo ru > "$D/mode"
echo '{}' > "$D/config.json"
printf 'vless://00000000-0000-0000-0000-000000000000@192.0.2.10:443\n' > "$D/link.txt"
echo 'server: x' > "$TMP/hy/client.yaml"
echo '{}' > "$TMP/na/config.json"
echo '{"settings":{"peers":[{"endpoint":"192.0.2.40:51820"}]}}' > "$D/wg.json"
printf '#!/bin/sh\nprintf "tproxy %%s\\n" "$1" >> "%s/calls.log"\n' "$TMP" > "$D/tproxy.sh"
chmod 755 "$D/tproxy.sh"

# Fake init scripts: log every call; start/restart marks the daemon running, stop marks it stopped.
for s in xray-client naive-client hysteria-client wireguard-client; do
	cat > "$TMP/initd/$s" <<EOF
#!/bin/sh
echo "$s \$1" >> "$TMP/calls.log"
case "\$1" in
  start|restart) echo "$s" >> "$TMP/up.state" ;;
  stop) grep -v "^$s\$" "$TMP/up.state" > "$TMP/up.tmp" 2>/dev/null; mv "$TMP/up.tmp" "$TMP/up.state" ;;
esac
exit 0
EOF
	chmod 755 "$TMP/initd/$s"
done
# pidof <proc>: running when its init script is in up.state
cat > "$TMP/bin/pidof" <<EOF
#!/bin/sh
case "\$1" in xray) s=xray-client;; naive) s=naive-client;; hysteria) s=hysteria-client;; *) exit 1;; esac
grep -qx "\$s" "$TMP/up.state" 2>/dev/null && { echo 4242; exit 0; }
exit 1
EOF
cat > "$TMP/bin/netstat" <<'EOF'
#!/bin/sh
echo "tcp 0 0 0.0.0.0:10808 0.0.0.0:* LISTEN"
echo "tcp 0 0 0.0.0.0:12346 0.0.0.0:* LISTEN"
echo "tcp 0 0 0.0.0.0:12366 0.0.0.0:* LISTEN"
echo "tcp 0 0 0.0.0.0:12356 0.0.0.0:* LISTEN"
echo "udp 0 0 0.0.0.0:12355 0.0.0.0:*"
EOF
cat > "$TMP/bin/ip" <<EOF
#!/bin/sh
echo "ip \$*" >> "$TMP/calls.log"
if [ "\$1 \$2" = "link show" ]; then grep -qx wireguard-client "$TMP/up.state" 2>/dev/null; exit \$?; fi
exit 0
EOF
cat > "$TMP/bin/killall" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$TMP/bin/"*
cat > "$TMP/hooks/steer.sh" <<EOF
#!/bin/sh
echo "steer \$1 \$2" >> "$TMP/calls.log"
exit 0
EOF
chmod 755 "$TMP/hooks/steer.sh"

export PATH="$TMP/bin:$PATH"
export VLESS_PANEL_DIR=$D VLESS_INITD=$TMP/initd VLESS_HYSTERIA_DIR=$TMP/hy VLESS_NAIVE_DIR=$TMP/na
export VLESS_AU_STEER=$TMP/hooks/steer.sh VLESS_AU_STABLE_SECS=0 VLESS_AU_NOLISTENCHECK=1
export VLESS_XRAY_BIN=$TMP/bin/pidof VLESS_NAIVE_BIN=$TMP/bin/pidof VLESS_HYSTERIA_BIN=$TMP/bin/pidof
export VLESS_WG_BIN=$TMP/bin/pidof VLESS_WG_SYSMOD=$TMP
: > "$TMP/up.state"

reset() { : > "$TMP/calls.log"; rm -f "$D/tproxy.disabled"; }
calls() { tr '\n' ';' < "$TMP/calls.log"; }
others_touched() { # $1 = active init script; prints calls to the other three
	grep -E '^(xray|naive|hysteria|wireguard)-client ' "$TMP/calls.log" | grep -v "^$1 " || true
}

for proto in naive hy2 wg vless; do
	case "$proto" in
		naive) act=naive-client; down='steer nv down'; up='steer nv up';;
		hy2) act=hysteria-client; down='steer hy down'; up='steer hy up';;
		wg) act=wireguard-client; down='steer wg down'; up='steer wg up';;
		vless) act=xray-client; down='tproxy down'; up='tproxy up';;
	esac
	echo "$proto" > "$D/proto"

	# off: transparent mode off, only the active service stopped
	reset
	printf '%s\n' xray-client naive-client hysteria-client wireguard-client > "$TMP/up.state"
	o=$("$SH" off 2>&1)
	if [ "$o" = OK ] && [ -f "$D/tproxy.disabled" ] && grep -qx "$down" "$TMP/calls.log" \
	   && grep -qx "$act stop" "$TMP/calls.log" && [ -z "$(others_touched "$act")" ] \
	   && ! grep -q ' disable' "$TMP/calls.log"; then
		ok "off ($proto): transparent mode off and only $act is stopped"
	else
		bad "off ($proto): $o | $(calls)"
	fi

	# on: starts the stopped active service and turns transparent mode on, others untouched
	reset
	: > "$TMP/up.state"
	o=$("$SH" on 2>&1)
	if [ "$o" = OK ] && [ ! -f "$D/tproxy.disabled" ] && grep -qx "$up" "$TMP/calls.log" \
	   && grep -qE "^$act (start|restart)$" "$TMP/calls.log" && grep -qx "$act" "$TMP/up.state" \
	   && [ -z "$(others_touched "$act")" ]; then
		ok "on ($proto): starts $act and turns transparent mode on"
	else
		bad "on ($proto) stopped: $o | $(calls)"
	fi

	# on while the active service already runs: it is not restarted, others untouched
	reset
	printf '%s\n' "$act" > "$TMP/up.state"
	o=$("$SH" on 2>&1)
	if [ "$o" = OK ] && ! grep -qE "^$act (start|restart)$" "$TMP/calls.log" && [ -z "$(others_touched "$act")" ]; then
		ok "on ($proto): a running $act is left running, not restarted"
	else
		bad "on ($proto) running: $o | $(calls)"
	fi

	# off twice, on twice: idempotent
	reset
	"$SH" off >/dev/null 2>&1; "$SH" off >/dev/null 2>&1
	a=$(calls)
	reset
	"$SH" on >/dev/null 2>&1; "$SH" on >/dev/null 2>&1
	if [ -n "$a" ] && [ ! -f "$D/tproxy.disabled" ] && [ -z "$(others_touched "$act")" ]; then
		ok "off/on ($proto) twice: idempotent, other services untouched"
	else
		bad "idempotent ($proto): $(calls)"
	fi
done

# A missing init script (service not installed) does not break off.
echo naive > "$D/proto"; reset
mv "$TMP/initd/naive-client" "$TMP/naive-client.keep"
o=$("$SH" off 2>&1)
mv "$TMP/naive-client.keep" "$TMP/initd/naive-client"
if [ "$o" = OK ] && [ -f "$D/tproxy.disabled" ]; then ok "off with the active service not installed still succeeds"; else bad "off missing init: $o"; fi
rm -f "$D/tproxy.disabled"

if [ "$fail" -eq 0 ]; then echo "All on/off tests passed."; else echo "$fail on/off test(s) failed." >&2; exit 1; fi
