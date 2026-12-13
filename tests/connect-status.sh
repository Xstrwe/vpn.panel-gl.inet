#!/bin/sh
# "Подключить <протокол>": while the VPN is off the card only saves the settings and chooses the
# protocol, and the page says "Сначала запустите службу"; while the VPN is on, "Подключено" appears
# only after traffic really passes through the server.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SH=$ROOT/files/etc/panel/vpn.sh
CGI=$ROOT/files/www-vpn-panel/cgi-bin/vpn
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

D=$TMP/etc/xray
mkdir -p "$D/autoupdate" "$TMP/initd" "$TMP/bin" "$TMP/hy" "$TMP/na" "$TMP/hooks"
echo ru > "$D/mode"
echo '{}' > "$D/config.json"
VLINK='vless://00000000-0000-0000-0000-000000000000@192.0.2.10:443?security=none&type=tcp'
printf '%s\n' "$VLINK" > "$D/link.txt"
echo 192.0.2.10 > "$D/server_ip"
printf '#!/bin/sh\nprintf "tproxy %%s\\n" "$1" >> "%s/calls.log"\n' "$TMP" > "$D/tproxy.sh"
chmod 755 "$D/tproxy.sh"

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
echo "tcp 0 0 0.0.0.0:10828 0.0.0.0:* LISTEN"
echo "tcp 0 0 0.0.0.0:12366 0.0.0.0:* LISTEN"
EOF
cat > "$TMP/bin/ip" <<EOF
#!/bin/sh
if [ "\$1 \$2" = "link show" ]; then grep -qx wireguard-client "$TMP/up.state" 2>/dev/null; exit \$?; fi
exit 0
EOF
printf '#!/bin/sh\n[ ! -f "%s/etc/xray/tproxy.disabled" ]\n' "$TMP" > "$TMP/bin/nft"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/killall"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/xray-ok"
printf '#!/bin/sh\necho "steer $1 $2" >> "%s/calls.log"\nexit 0\n' "$TMP" > "$TMP/hooks/steer.sh"
printf '#!/bin/sh\necho "xrestart" >> "%s/calls.log"\necho xray-client >> "%s/up.state"\nexit 0\n' "$TMP" "$TMP" > "$TMP/hooks/xrestart-ok.sh"
printf '#!/bin/sh\nexit 0\n' > "$TMP/hooks/probe-ok.sh"
printf '#!/bin/sh\nexit 1\n' > "$TMP/hooks/probe-fail.sh"
printf '#!/bin/sh\necho 198.51.100.7\n' > "$TMP/hooks/egress.sh"
cat > "$TMP/bin/ucode" <<'EOF'
#!/bin/sh
# Stand-in for gen.uc: a base config with a placeholder proxy outbound.
echo '{"inbounds":[],"outbounds":[{"tag":"proxy","protocol":"vless","settings":{}},{"tag":"direct","protocol":"freedom"}],"routing":{"domainStrategy":"IPIfNonMatch","rules":[{"type":"field","inboundTag":["dns-in"],"outboundTag":"proxy"}]}}'
EOF
chmod 755 "$TMP/bin/ucode"
chmod 755 "$TMP/bin/"* "$TMP/hooks/"*

export PATH="$TMP/bin:$PATH"
export VLESS_PANEL_DIR=$D VLESS_SH=$SH VLESS_AU_LIB=$ROOT/files/usr/libexec/vpn-panel/autoupdate-lib.sh
export VLESS_INITD=$TMP/initd VLESS_HYSTERIA_DIR=$TMP/hy VLESS_NAIVE_DIR=$TMP/na
export VLESS_AU_STEER=$TMP/hooks/steer.sh VLESS_AU_STABLE_SECS=0 VLESS_AU_NOLISTENCHECK=1 VLESS_AU_SKIP_XRAY_TEST=1
export VLESS_AU_XRESTART=$TMP/hooks/xrestart-ok.sh VLESS_AU_DNSCHECK=$TMP/hooks/probe-ok.sh
export VLESS_AU_PROBE=$TMP/hooks/probe-ok.sh VLESS_AU_EGRESS=$TMP/hooks/egress.sh VLESS_HEALTH_CACHE=$TMP/health.cache
export VLESS_XRAY_BIN=$TMP/bin/xray-ok VLESS_NAIVE_BIN=$TMP/bin/xray-ok VLESS_HYSTERIA_BIN=$TMP/bin/xray-ok
export VLESS_WG_BIN=$TMP/bin/xray-ok VLESS_WG_SYSMOD=$TMP
: > "$TMP/up.state"

post() { printf '%s' "$1" | REQUEST_METHOD=POST CONTENT_LENGTH=${#1} "$CGI" 2>/dev/null; }
get() { REQUEST_METHOD=GET "$CGI" 2>/dev/null; }
msg() { printf '%s\n' "$1" | sed -n 's/.*<div data-k=[a-z]* class=msg>\(.*\)<\/div>.*/\1/p' | head -1; }
calls() { tr '\n' ';' < "$TMP/calls.log" 2>/dev/null; }
started() { grep -qE '(start|restart)$|^xrestart$|steer .* up|^tproxy up$' "$TMP/calls.log" 2>/dev/null; }
NVBODY='action=naivesave&proto=naive&host=192.0.2.31&port=8445&user=u&pass=p&scheme=https'
VLBODY="action=save&proto=vless&link=$(printf '%s' "$VLINK" | sed 's/:/%3A/g;s/\//%2F/g')"

# ---------- VPN switched off with "Выключить" ----------
for proto in vless naive; do
	echo vless > "$D/proto"
	touch "$D/tproxy.disabled"
	: > "$TMP/up.state"; : > "$TMP/calls.log"; rm -f "$TMP/health.cache"
	case "$proto" in vless) body=$VLBODY;; naive) body=$NVBODY;; esac
	page=$(post "$body"); m=$(msg "$page")
	if [ "$m" = "Сначала запустите службу" ] && ! printf '%s\n' "$page" | grep -q 'Подключено' \
	   && [ -f "$D/tproxy.disabled" ] && [ "$(cat "$D/proto")" = "$proto" ] && ! started && [ ! -s "$TMP/up.state" ]; then
		ok "off: Подключить $proto says «Сначала запустите службу», saves and chooses $proto, starts nothing"
	else
		bad "off: $proto ($m | proto=$(cat "$D/proto") | $(calls) | up=$(tr '\n' ' ' < "$TMP/up.state"))"
	fi
done

page=$(get)
if ! printf '%s\n' "$page" | grep -q 'Подключено' && printf '%s\n' "$page" | grep -q 'Выключено'; then
	ok "off: the status card says «Выключено», nothing says connected"
else
	bad "off: status card"
fi

: > "$TMP/calls.log"
"$SH" on >/dev/null 2>&1
if [ "$(cat "$D/proto")" = naive ] && grep -qx naive-client "$TMP/up.state" && [ ! -f "$D/tproxy.disabled" ]; then
	ok "on after choosing Naive while off: starts Naive"
else
	bad "on after choice ($(calls) | up=$(tr '\n' ' ' < "$TMP/up.state"))"
fi

# ---------- VPN on, server reachable ----------
echo vless > "$D/proto"; rm -f "$D/tproxy.disabled"
echo xray-client > "$TMP/up.state"; : > "$TMP/calls.log"; rm -f "$TMP/health.cache"
page=$(post "$NVBODY"); m=$(msg "$page")
if [ "$m" = "Подключено" ] && [ "$(cat "$D/proto")" = naive ] && grep -qx naive-client "$TMP/up.state"; then
	ok "on + server reachable: Подключить Naive says «Подключено» after the connection check"
else
	bad "on reachable ($m | proto=$(cat "$D/proto") | $(calls))"
fi

# ---------- VPN on, server unreachable ----------
echo vless > "$D/proto"; rm -f "$D/tproxy.disabled"
echo xray-client > "$TMP/up.state"; : > "$TMP/calls.log"; rm -f "$TMP/health.cache"
page=$(VLESS_AU_PROBE=$TMP/hooks/probe-fail.sh post "$NVBODY"); m=$(msg "$page")
if [ "$m" != "Подключено" ] && printf '%s' "$m" | grep -q '^ERROR' && ! printf '%s\n' "$page" | grep -q '>Подключено<'; then
	ok "on + server unreachable: Подключить Naive reports the failure, not «Подключено» ($m)"
else
	bad "on unreachable ($m | proto=$(cat "$D/proto") | $(calls))"
fi

# ---------- active service stopped but not switched off by the button ----------
echo vless > "$D/proto"; rm -f "$D/tproxy.disabled"
: > "$TMP/up.state"; : > "$TMP/calls.log"; rm -f "$TMP/health.cache"
page=$(post "$NVBODY"); m=$(msg "$page")
if [ "$m" = "Сначала запустите службу" ] && ! started && [ "$(cat "$D/proto")" = naive ]; then
	ok "active service not running: Подключить Naive says «Сначала запустите службу» and starts nothing"
else
	bad "service stopped ($m | proto=$(cat "$D/proto") | $(calls))"
fi

[ "$fail" = 0 ] || exit 1
exit 0
