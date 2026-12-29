#!/bin/sh
# OpenConnect (Cisco AnyConnect / ocserv): its own service (openconnect-client, tun oc-aurora),
# the bundled unmodified vpnc-script, LAN forwarding and masquerade, the card and its fields,
# and the packaging (the panel package depends on openconnect, so one package installs the client too).
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SH=$ROOT/files/etc/panel/vpn.sh
CGI=$ROOT/files/www-vpn-panel/cgi-bin/vpn
SPLIT=$ROOT/files/usr/libexec/vpn-panel/aurora-split.sh
OCRUN=$ROOT/files/usr/libexec/vpn-panel/oc-run.sh
VPNC=$ROOT/files/usr/libexec/vpn-panel/vpnc-script
VPNC_UPSTREAM=$ROOT/files/usr/libexec/vpn-panel/vpnc-script.upstream
IC=$ROOT/files/usr/libexec/vpn-panel/install-client.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

D=$TMP/etc/xray; OCD=$TMP/etc/openconnect
mkdir -p "$D/autoupdate" "$OCD" "$TMP/initd" "$TMP/bin" "$TMP/hy" "$TMP/na" "$TMP/hooks"
echo ru > "$D/mode"
echo '{}' > "$D/config.json"
printf 'vless://00000000-0000-0000-0000-000000000000@192.0.2.10:443?security=none&type=tcp\n' > "$D/link.txt"
echo '{}' > "$TMP/na/config.json"
printf '#!/bin/sh\nprintf "tproxy %%s\\n" "$1" >> "%s/calls.log"\n' "$TMP" > "$D/tproxy.sh"
chmod 755 "$D/tproxy.sh"

# Fake init scripts: log every call; start/restart marks the service up, stop marks it down.
for s in xray-client naive-client hysteria-client wireguard-client openconnect-client; do
	cat > "$TMP/initd/$s" <<EOF
#!/bin/sh
echo "$s \$1" >> "$TMP/calls.log"
case "\$1" in
  start|restart) echo "$s" >> "$TMP/up.state"; [ "$s" = openconnect-client ] && : > "$TMP/oc-dns.ready" ;;
  stop) grep -v "^$s\$" "$TMP/up.state" > "$TMP/up.tmp" 2>/dev/null; mv "$TMP/up.tmp" "$TMP/up.state"; [ "$s" = openconnect-client ] && rm -f "$TMP/oc-dns.ready" ;;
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
echo "tcp 0 0 0.0.0.0:12366 0.0.0.0:* LISTEN"
EOF
# ip: oc-aurora has an address while openconnect-client is up; wg-aurora exists while wireguard-client is up
cat > "$TMP/bin/ip" <<EOF
#!/bin/sh
echo "ip \$*" >> "$TMP/calls.log"
case "\$*" in
  "link show wg-aurora") grep -qx wireguard-client "$TMP/up.state" 2>/dev/null; exit \$?;;
  "-4 addr show dev oc-aurora") grep -qx openconnect-client "$TMP/up.state" 2>/dev/null && echo "    inet 10.10.20.2/32 scope global oc-aurora"; exit 0;;
esac
exit 0
EOF
printf '#!/bin/sh\n[ ! -f "%s/tproxy.disabled" ]\n' "$D" > "$TMP/bin/nft"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/killall"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/logread"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/oc-ok"
printf '#!/bin/sh\necho "curl $*" >> "%s/calls.log"\necho 198.51.100.9\n' "$TMP" > "$TMP/bin/curl"
cat > "$TMP/bin/nslookup" <<'EOF'
#!/bin/sh
case "$1" in vpn.example.com) printf 'Server: 127.0.0.1\nAddress: 127.0.0.1#53\n\nName: vpn.example.com\nAddress: 192.0.2.60\n';; *) exit 1;; esac
EOF
printf '#!/bin/sh\necho "steer $1 $2" >> "%s/calls.log"\nexit 0\n' "$TMP" > "$TMP/hooks/steer.sh"
printf '#!/bin/sh\nexit 0\n' > "$TMP/hooks/probe-ok.sh"
printf '#!/bin/sh\necho 198.51.100.9\n' > "$TMP/hooks/egress.sh"
chmod 755 "$TMP/bin/"* "$TMP/hooks/"*

REAL_PATH=$PATH
export PATH="$TMP/bin:$PATH"
export VLESS_PANEL_DIR=$D VLESS_SH=$SH VLESS_AU_LIB=$ROOT/files/usr/libexec/vpn-panel/autoupdate-lib.sh
export VLESS_INITD=$TMP/initd VLESS_HYSTERIA_DIR=$TMP/hy VLESS_NAIVE_DIR=$TMP/na VLESS_OC_DIR=$OCD
export VLESS_AU_STEER=$TMP/hooks/steer.sh VLESS_AU_STABLE_SECS=0 VLESS_AU_NOLISTENCHECK=1 VLESS_AU_SKIP_XRAY_TEST=1
export VLESS_AU_DNSCHECK=$TMP/hooks/probe-ok.sh VLESS_AU_PROBE=$TMP/hooks/probe-ok.sh VLESS_HEALTH_CACHE=$TMP/health.cache
export VLESS_XRAY_BIN=$TMP/bin/oc-ok VLESS_NAIVE_BIN=$TMP/bin/oc-ok VLESS_HYSTERIA_BIN=$TMP/bin/oc-ok
export VLESS_WG_BIN=$TMP/bin/oc-ok VLESS_WG_SYSMOD=$TMP VLESS_OC_BIN=$TMP/bin/oc-ok VLESS_OC_WAIT=2
export AURORA_OC_DNS_READY=$TMP/oc-dns.ready
export VLESS_AU_EGRESS_CACHE=$TMP/egress.cache
: > "$TMP/up.state"
reset() { : > "$TMP/calls.log"; rm -f "$D/tproxy.disabled" "$TMP/health.cache"; }
calls() { tr '\n' ';' < "$TMP/calls.log"; }
cfg() { jq -r ".$1 // empty | tostring" "$OCD/config.json" 2>/dev/null; }
others_touched() { grep -E '^(xray|naive|hysteria|wireguard)-client ' "$TMP/calls.log" || true; }

# --- save while the VPN is off: the fields are stored, OpenConnect is chosen, nothing starts ---
echo naive > "$D/proto"; reset
printf 'server=https://192.0.2.50:4443/\nport=\nuser=aletta\npass=s3cr3t-Pw\nauthgroup=\nprotocol=anyconnect\nservercert=\n' > "$TMP/f1"
o=$("$SH" ocsave "$TMP/f1" 2>&1)
if [ "$o" = OK ] && [ "$(cat "$D/proto")" = oc ] && [ "$(cfg server)" = 192.0.2.50 ] && [ "$(cfg port)" = 4443 ] \
   && [ "$(cfg user)" = aletta ] && [ "$(cfg pass)" = s3cr3t-Pw ] && [ "$(cfg protocol)" = anyconnect ] \
   && [ "$(stat -c %a "$OCD/config.json")" = 600 ] && [ "$(cat "$OCD/server_ip")" = 192.0.2.50 ] \
   && ! grep -q 'openconnect-client' "$TMP/calls.log"; then
	ok "ocsave (VPN off): a pasted https://server:port/ is split, saved 0600 and chosen; nothing is started"
else
	bad "ocsave off: $o | $(calls) | $(cat "$OCD/config.json" 2>/dev/null)"
fi

# --- oc-show never prints the password ---
sj=$("$SH" oc-show)
if printf '%s' "$sj" | jq -e '.server=="192.0.2.50" and .port=="4443" and .user=="aletta" and .has_pass==true and .protocol=="anyconnect"' >/dev/null \
   && ! printf '%s' "$sj" | grep -q 's3cr3t'; then
	ok "oc-show returns the card fields without the password"
else
	bad "oc-show: $sj"
fi

# --- an empty password keeps the saved one; a host name is resolved for the bypass and the reconnect ---
printf 'server=vpn.example.com\nport=4443\nuser=aletta\npass=\nauthgroup=staff\nprotocol=anyconnect\nservercert=pin-sha256:AbCdEf0123456789+/=\n' > "$TMP/f2"
o=$("$SH" ocsave "$TMP/f2" 2>&1)
if [ "$o" = OK ] && [ "$(cfg pass)" = s3cr3t-Pw ] && [ "$(cfg server)" = vpn.example.com ] && [ "$(cat "$OCD/server_ip")" = 192.0.2.60 ] \
   && [ "$(cfg authgroup)" = staff ] && [ "$(cfg servercert)" = 'pin-sha256:AbCdEf0123456789+/=' ]; then
	ok "an empty password keeps the saved one; group, certificate pin and resolved server address are stored"
else
	bad "keep password: $o | $(cat "$OCD/config.json")"
fi

# --- invalid fields are refused and the saved settings stay as they were ---
cp "$OCD/config.json" "$TMP/cfg.before"
allbad=1
for f in 'server=\nport=443\nuser=a\npass=b' 'server=192.0.2.50\nport=70000\nuser=a\npass=b' 'server=192.0.2.50\nport=443\nuser=\npass=b' \
         'server=192.0.2.50\nport=443\nuser=a\npass=b\nprotocol=evil;rm' 'server=192.0.2.50\nport=443\nuser=a\npass=b\nservercert=x y' \
         'server=bad host;x\nport=443\nuser=a\npass=b'; do
	printf "$f\n" > "$TMP/fb"
	o=$("$SH" ocsave "$TMP/fb" 2>&1)
	case "$o" in *ERROR*) ;; *) allbad=0; echo "  accepted: $f -> $o";; esac
done
if [ "$allbad" = 1 ] && cmp -s "$OCD/config.json" "$TMP/cfg.before"; then
	ok "missing server/user, a bad port, protocol, certificate pin or host are refused; the saved settings are kept"
else
	bad "validation"
fi

# --- not installed: a clear error ---
o=$(VLESS_OC_BIN=$TMP/none "$SH" ocsave "$TMP/f2" 2>&1)
case "$o" in *"Install OpenConnect first"*) ok "ocsave without openconnect asks to install it";; *) bad "not installed: $o";; esac

# --- status reports the service, the install and the saved settings ---
st=$("$SH" status)
if printf '%s\n' "$st" | grep -qx 'openconnect=0' && printf '%s\n' "$st" | grep -qx 'inst_openconnect=1' \
   && printf '%s\n' "$st" | grep -qx 'oc_conf=1' && printf '%s\n' "$st" | grep -qx 'proto=oc' \
   && printf '%s\n' "$st" | grep -qx 'server_ip=192.0.2.60'; then
	ok "status: openconnect, inst_openconnect, oc_conf and the OpenConnect server address"
else
	bad "status: $st"
fi

# --- on / off act on openconnect-client only ---
reset; : > "$TMP/up.state"
o=$("$SH" on 2>&1)
if [ "$o" = OK ] && grep -qE '^openconnect-client (start|restart)$' "$TMP/calls.log" && grep -qx 'steer oc up' "$TMP/calls.log" \
   && [ -z "$(others_touched)" ]; then
	ok "on (oc): starts openconnect-client and its steering; other services untouched"
else
	bad "on oc: $o | $(calls)"
fi
st=$("$SH" status)
printf '%s\n' "$st" | grep -qx 'openconnect=1' && printf '%s\n' "$st" | grep -qx 'active_up=1' && ok "status: openconnect=1 once oc-aurora has its address" || bad "status up: $st"
reset
o=$("$SH" off 2>&1)
if [ "$o" = OK ] && [ -f "$D/tproxy.disabled" ] && grep -qx 'steer oc down' "$TMP/calls.log" && grep -qx 'openconnect-client stop' "$TMP/calls.log" \
   && grep -qx 'ip rule del oif oc-aurora lookup 881' "$TMP/calls.log" && [ -z "$(others_touched)" ] && ! grep -q ' disable' "$TMP/calls.log"; then
	ok "off (oc): steering off, openconnect-client stopped, its rule removed; others untouched"
else
	bad "off oc: $o | $(calls)"
fi

# --- switching: Naive -> OpenConnect -> Naive, each stops the other ---
echo naive > "$D/proto"; reset; printf 'naive-client\n' > "$TMP/up.state"
o=$("$SH" proto oc 2>&1)
if [ "$o" = OK ] && [ "$(cat "$D/proto")" = oc ] && grep -qx 'steer oc up' "$TMP/calls.log" && grep -qx 'naive-client stop' "$TMP/calls.log" \
   && grep -qx 'steer nv down' "$TMP/calls.log" && grep -qx openconnect-client "$TMP/up.state" && ! grep -qx naive-client "$TMP/up.state"; then
	ok "proto oc (VPN on): OpenConnect comes up with its own steering, Naive is stopped"
else
	bad "switch to oc: $o | $(calls)"
fi
reset
o=$("$SH" proto naive 2>&1)
if [ "$o" = OK ] && [ "$(cat "$D/proto")" = naive ] && grep -qx 'openconnect-client stop' "$TMP/calls.log" && grep -qx 'steer oc down' "$TMP/calls.log" \
   && ! grep -qx openconnect-client "$TMP/up.state"; then
	ok "switching away from OpenConnect stops openconnect-client and removes its steering"
else
	bad "switch from oc: $o | $(calls)"
fi

# --- restart-svc openconnect touches only openconnect-client; probes go through oc-aurora ---
echo oc > "$D/proto"; reset; printf 'openconnect-client\n' > "$TMP/up.state"
o=$("$SH" restart-svc openconnect 2>&1)
if [ "$o" = OK ] && grep -qx 'openconnect-client restart' "$TMP/calls.log" && [ -z "$(others_touched)" ] \
   && grep -qx 'steer oc down' "$TMP/calls.log" && grep -qx 'steer oc up' "$TMP/calls.log"; then
	ok "restart-svc openconnect restarts only openconnect-client (steering re-applied)"
else
	bad "restart-svc: $o | $(calls)"
fi
reset
ip=$("$SH" probe ip 2>&1)
if [ "$ip" = 198.51.100.9 ] && grep -q 'curl -4 --interface oc-aurora' "$TMP/calls.log"; then
	ok "Test/Speed/egress go through oc-aurora itself (curl --interface oc-aurora)"
else
	bad "probe: $ip | $(calls)"
fi

# --- aurora-split.sh oc: LAN forward and masquerade only; WireGuard unchanged ---
printf 'mode all\ndirect 203.0.113.0/24\n' > "$TMP/oc.split"; echo 192.0.2.60 > "$TMP/oc.sip"
printf 'mode all\n' > "$TMP/wg.split"; echo 192.0.2.40 > "$TMP/wg.sip"
r=$(AURORA_OC_SPLIT=$TMP/oc.split AURORA_OC_SERVER_IP=$TMP/oc.sip sh "$SPLIT" oc render)
w=$(AURORA_WG_SPLIT=$TMP/wg.split AURORA_WG_SERVER_IP=$TMP/wg.sip sh "$SPLIT" wg render)
if printf '%s' "$r" | grep -q 'table inet aurora_oc' && printf '%s' "$r" | grep -q 'oifname "oc-aurora" counter masquerade' \
   && printf '%s' "$r" | grep -q 'oifname "oc-aurora" tcp flags syn' && ! printf '%s' "$r" | grep -q '0x5b000000\|mark_pre\|dns_out\|wg-aurora' \
   && printf '%s' "$w" | grep -q 'table inet aurora_wg' && printf '%s' "$w" | grep -q '0x5a000000' && printf '%s' "$w" | grep -q 'oifname "wg-aurora"' \
   && ! printf '%s' "$w" | grep -q 'oc-aurora\|0x5b000000'; then
	ok "split oc: masquerade and MSS on oc-aurora, no traffic or DNS mark; wg unchanged"
else
	bad "split render: $r"
fi
printf '#!/bin/sh\necho "nft $*" >> "%s/split.log"\nexit 0\n' "$TMP" > "$TMP/hooks/nft"
printf '#!/bin/sh\necho "ip $*" >> "%s/split.log"\nexit 0\n' "$TMP" > "$TMP/hooks/ip"
chmod 755 "$TMP/hooks/nft" "$TMP/hooks/ip"
: > "$TMP/split.log"
AURORA_NFT=$TMP/hooks/nft AURORA_IP=$TMP/hooks/ip AURORA_OC_SPLIT=$TMP/oc.split AURORA_OC_SERVER_IP=$TMP/oc.sip sh "$SPLIT" oc up
u=$(cat "$TMP/split.log"); : > "$TMP/split.log"
AURORA_NFT=$TMP/hooks/nft AURORA_IP=$TMP/hooks/ip AURORA_OC_SPLIT=$TMP/oc.split AURORA_OC_SERVER_IP=$TMP/oc.sip sh "$SPLIT" oc down
dn=$(cat "$TMP/split.log")
if printf '%s\n' "$u" | grep -q 'nft insert rule inet fw4 forward iifname br-lan oifname oc-aurora accept comment aurora-oc' \
   && ! printf '%s\n' "$u" | grep -q 'rule add fwmark 0x5b000000' \
   && printf '%s\n' "$u" | grep -qx 'ip rule del fwmark 0x5b000000/0xff000000 lookup 881' \
   && printf '%s\n' "$dn" | grep -qx 'nft delete table inet aurora_oc' && printf '%s\n' "$dn" | grep -qx 'ip rule del fwmark 0x5b000000/0xff000000 lookup 881' \
   && ! printf '%s\n%s\n' "$u" "$dn" | grep -q 'route .*default\|871'; then
	ok "split oc up/down: fw4 forward accept and masquerade for oc-aurora; leftover table 881 rules removed; WireGuard rules untouched"
else
	bad "split up/down: $u // $dn"
fi

# --- bundled vpnc-script is the pinned upstream file, unmodified and executable ---
sum=$(sha256sum "$VPNC" | awk '{print $1}')
want=$(sed -n 's/^sha256=//p' "$VPNC_UPSTREAM")
commit=$(sed -n 's/^commit=//p' "$VPNC_UPSTREAM")
if [ -x "$VPNC" ] && [ "$sum" = "$want" ] && [ "$commit" = ce9e961bd0f6b867e1c7c35f78f6fb973f6ff101 ] \
   && [ "$(sed -n '1p' "$VPNC")" = '#!/bin/sh' ] && grep -q 'GNU General Public License' "$VPNC" \
   && sh -n "$VPNC" && { ! command -v busybox >/dev/null || busybox ash -n "$VPNC"; }; then
	ok "bundled vpnc-script matches upstream commit $commit, keeps its license header, and parses under ash"
else
	bad "vpnc-script pin: sum=$sum want=$want commit=$commit"
fi

# --- oc-run.sh: password on stdin only; --resolve keeps reconnects off DNS ---
cat > "$TMP/hooks/openconnect" <<EOF
#!/bin/sh
printf '%s\n' "\$@" > "$TMP/oc.args"
cat > "$TMP/oc.stdin"
EOF
chmod 755 "$TMP/hooks/openconnect"
AURORA_OC_DIR=$OCD AURORA_OC_BIN=$TMP/hooks/openconnect sh "$OCRUN"
if grep -qx -- '--interface=oc-aurora' "$TMP/oc.args" && grep -qx -- '--script=/usr/libexec/vpn-panel/vpnc-script' "$TMP/oc.args" \
   && grep -qx -- '--passwd-on-stdin' "$TMP/oc.args" && grep -qx -- '--user=aletta' "$TMP/oc.args" && grep -qx -- '--protocol=anyconnect' "$TMP/oc.args" \
   && grep -qx -- '--resolve=vpn.example.com:192.0.2.60' "$TMP/oc.args" && grep -qx -- '--authgroup=staff' "$TMP/oc.args" \
   && grep -qx -- '--servercert=pin-sha256:AbCdEf0123456789+/=' "$TMP/oc.args" && grep -qx 'https://vpn.example.com:4443' "$TMP/oc.args" \
   && ! grep -q 's3cr3t' "$TMP/oc.args" && [ "$(cat "$TMP/oc.stdin")" = s3cr3t-Pw ] && ! ls /tmp/aurora-oc.* >/dev/null 2>&1; then
	ok "oc-run.sh: oc-aurora + bundled vpnc-script, password only on stdin (temp file removed), server pinned with --resolve"
else
	bad "oc-run: $(tr '\n' ' ' < "$TMP/oc.args")"
fi

# --- the card: fields, masked password, never the saved password ---
cgi_get() { env REQUEST_METHOD=GET QUERY_STRING= "$CGI" 2>/dev/null; }
cgi_post() { body=$1; printf '%s' "$body" | env REQUEST_METHOD=POST QUERY_STRING= CONTENT_LENGTH=${#body} "$CGI" 2>/dev/null; }
echo oc > "$D/proto"; reset; printf 'openconnect-client\n' > "$TMP/up.state"
html=$(cgi_get)
card=$(printf '%s' "$html" | tr '\n' ' ' | sed 's/.*\(<div class="c[^"]*"><form method=post><input type=hidden name=proto value=oc>.*value=ocsave>Подключить OpenConnect<\/button>\).*/\1/')
if printf '%s' "$card" | grep -q 'name=server value="vpn.example.com"' && printf '%s' "$card" | grep -q 'name=port value="4443"' \
   && printf '%s' "$card" | grep -q 'name=user value="aletta"' && printf '%s' "$card" | grep -q 'type=password name=pass value="" placeholder="••••••••"' \
   && printf '%s' "$card" | grep -q 'class=pwt' && printf '%s' "$card" | grep -q 'name=authgroup value="staff"' \
   && printf '%s' "$card" | grep -q '<option value=anyconnect selected>' && printf '%s' "$card" | grep -q 'name=servercert' \
   && printf '%s' "$card" | grep -q 'aria-controls=oc-adv' && printf '%s' "$card" | grep -q '<span class=badge>Активен</span>' \
   && ! printf '%s' "$html" | grep -q 's3cr3t'; then
	ok "OpenConnect card: Server/Port, Advanced with Login, masked Password (показать), Protocol, Group, certificate pin; the password never reaches the page"
else
	bad "card: $(printf '%s' "$card" | cut -c1-600)"
fi
if printf '%s' "$html" | grep -q 'name=svc value=openconnect' && printf '%s' "$html" | grep -q '<span class=pchip>OpenConnect</span>' \
   && printf '%s' "$html" | grep -q 'vpn.example.com'; then
	ok "status card: protocol OpenConnect, its server, and an OpenConnect entry with a restart button in the service row"
else
	bad "status card for oc"
fi

# --- Connect: while off "Сначала запустите службу", while on "Подключено" once traffic passes ---
reset; touch "$D/tproxy.disabled"; : > "$TMP/up.state"
out=$(cgi_post 'action=ocsave&proto=oc&server=vpn.example.com&port=4443&user=aletta&pass=&authgroup=staff&protocol=anyconnect&servercert=')
if printf '%s' "$out" | grep -q 'class=msg>Сначала запустите службу<' && ! grep -q 'openconnect-client' "$TMP/calls.log" && [ ! -e /tmp/cgi-oc.in ]; then
	ok "Подключить OpenConnect while the VPN is off: settings saved, «Сначала запустите службу», nothing started"
else
	bad "connect off: $(printf '%s' "$out" | grep -o 'class=msg>[^<]*' | head -1) | $(calls)"
fi
reset; printf 'openconnect-client\n' > "$TMP/up.state"
out=$(cgi_post 'action=ocsave&proto=oc&server=vpn.example.com&port=4443&user=aletta&pass=N3w%26Pass%2B1&authgroup=&protocol=anyconnect&servercert=')
if printf '%s' "$out" | grep -q 'class=msg>Подключено<' && [ "$(cfg pass)" = 'N3w&Pass+1' ] && ! printf '%s' "$out" | grep -q 'N3w'; then
	ok "Подключить OpenConnect while the VPN is on: «Подключено» after the check; a typed password with & and + is stored exactly"
else
	bad "connect on: $(printf '%s' "$out" | grep -o 'class=msg>[^<]*' | head -1) | pass=$(cfg pass)"
fi
reset
out=$(cgi_post 'action=ocsave&proto=oc&server=vpn.example.com&port=99999&user=aletta&pass=&authgroup=&protocol=anyconnect&servercert=')
if printf '%s' "$out" | grep -q 'data-k=err' && printf '%s' "$out" | grep -q 'name=port value="99999"' && printf '%s' "$out" | grep -q 'class="advpop open"'; then
	ok "a refused save keeps the typed values and opens the Advanced pop-up"
else
	bad "refused save"
fi

# --- activation drops leftover steering before the probe, and puts it back if the probe fails ---
echo vless > "$D/proto"
printf 'vless\n' > "$TMP/up.state"
: > "$TMP/order.log"
cat > "$TMP/bin/nft" <<'EOF'
#!/bin/sh
[ "$1" = list ] && [ "$2" = table ] && [ "$3" = inet ] && [ "$4" = xray ] && exit 0
exit 1
EOF
cat > "$D/tproxy.sh" <<EOF
#!/bin/sh
echo "tproxy \$1" >> "$TMP/order.log"
EOF
cat > "$TMP/hooks/probe-order.sh" <<EOF
#!/bin/sh
echo probe >> "$TMP/order.log"
grep -qx 'tproxy down' "$TMP/order.log"
EOF
cat > "$TMP/hooks/probe-fail.sh" <<EOF
#!/bin/sh
echo probe >> "$TMP/order.log"
exit 1
EOF
chmod 755 "$TMP/bin/nft" "$D/tproxy.sh" "$TMP/hooks/probe-order.sh" "$TMP/hooks/probe-fail.sh"
printf 'openconnect-client\n' > "$TMP/up.state"
o=$(VLESS_AU_PROBE="$TMP/hooks/probe-order.sh" "$SH" proto oc 2>&1)
if [ "$o" = OK ] && [ "$(sed -n '1p' "$TMP/order.log")" = "tproxy down" ] \
   && grep -qx probe "$TMP/order.log"; then
	ok "OpenConnect activation drops the old port-53 steering before the connectivity probe"
else
	bad "activation order ($o | $(tr '\n' ';' < "$TMP/order.log"))"
fi
echo vless > "$D/proto"
: > "$TMP/order.log"
rm -f "$D/tproxy.disabled"
o=$(VLESS_AU_PROBE="$TMP/hooks/probe-fail.sh" "$SH" proto oc 2>&1 || true)
if [ "$(cat "$D/proto")" = vless ] && grep -qx 'tproxy down' "$TMP/order.log" && grep -qx 'tproxy up' "$TMP/order.log"; then
	ok "a failed OpenConnect probe restores the previous steering and leaves the previous protocol selected"
else
	bad "probe restore ($o | proto=$(cat "$D/proto") | $(tr '\n' ';' < "$TMP/order.log"))"
fi

# --- packaging: the panel package installs and wires the OpenConnect client ---
CTL=$ROOT/control/control
dep=$(sed -n 's/^Depends: //p' "$CTL")
case ", $dep," in *", openconnect,"*) d1=1;; *) d1=0;; esac
case ", $dep," in *", ip-full,"*) d2=1;; *) d2=0;; esac
if [ $d1 = 1 ] && [ $d2 = 1 ] && grep -q 'hy2|naive|wg|oc)' "$ROOT/control/postinst" && grep -q 'mkdir -p /etc/openconnect' "$ROOT/control/postinst"; then
	ok "control: Depends has openconnect and ip-full; postinst creates /etc/openconnect and re-activates OpenConnect after an upgrade"
else
	bad "control/postinst: $dep"
fi
B=$TMP/build; mkdir -p "$B"
if [ -n "${VPN_PANEL_IN_BUILD:-}" ]; then
	echo "SKIP: ipk contents (already inside build.sh)"
elif ( cd "$ROOT" && tar --exclude=./.git -cf - . ) | ( cd "$B" && tar -xf - ) && ( cd "$B" && env -i PATH="$REAL_PATH" HOME="$HOME" RUSTUP_HOME="${RUSTUP_HOME:-}" CARGO_HOME="${CARGO_HOME:-}" sh ./build.sh >"$TMP/build.log" 2>&1 ); then
	ipk=$(ls "$B"/feed/all/*.ipk | head -1)
	mkdir -p "$TMP/ipk" && ( cd "$TMP/ipk" && tar -xzf "$ipk" && tar -tzvf data.tar.gz > data.list && tar -xzf control.tar.gz ./control ./postinst )
	if grep -qE '^-rwxr-xr-x .* \./etc/init\.d/openconnect-client$' "$TMP/ipk/data.list" \
	   && grep -qE '^-rwxr-xr-x .* \./usr/libexec/vpn-panel/oc-run\.sh$' "$TMP/ipk/data.list" \
	   && grep -qE '^-rwxr-xr-x .* \./usr/libexec/vpn-panel/oc-dns\.sh$' "$TMP/ipk/data.list" \
	   && grep -qE '\./etc/vpnc/post-connect\.d/aurora-openconnect-dns$' "$TMP/ipk/data.list" \
	   && grep -qE '\./etc/vpnc/reconnect\.d/aurora-openconnect-dns$' "$TMP/ipk/data.list" \
	   && grep -qE '\./etc/vpnc/disconnect\.d/aurora-openconnect-dns$' "$TMP/ipk/data.list" \
	   && grep -qE '^-rwxr-xr-x .* \./usr/libexec/vpn-panel/vpnc-script$' "$TMP/ipk/data.list" \
	   && ! grep -q 'oc-script\.sh' "$TMP/ipk/data.list" \
	   && grep -q '^Depends: .*openconnect' "$TMP/ipk/control" && grep -q '/etc/init.d/openconnect-client' "$TMP/ipk/postinst" \
	   && ! grep -q 'etc/openconnect/config.json' "$TMP/ipk/data.list" \
	   && tar -xOf "$TMP/ipk/data.tar.gz" ./usr/libexec/vpn-panel/vpnc-script | sha256sum | grep -q "^$want "; then
		ok "ipk: ships openconnect-client, oc-run.sh, oc-dns.sh, vpnc DNS hooks, unmodified vpnc-script (755), depends on openconnect, no user state"
	else
		bad "ipk contents: $(grep -E 'openconnect|oc-' "$TMP/ipk/data.list" | tr '\n' ' ')"
	fi
else
	bad "build.sh failed: $(tail -3 "$TMP/build.log" | tr -d '\n')"
fi

# --- the Install OpenConnect button (repair path): opkg openconnect + ip-full ---
SD=$TMP/ics; mkdir -p "$SD"
cat > "$TMP/hooks/opkg" <<EOF
#!/bin/sh
echo "opkg \$*" >> "$TMP/opkg.log"
[ "\$1 \$2" = "install openconnect" ] && { printf '#!/bin/sh\necho "OpenConnect version v9.12-unknown"\n' > "$TMP/ocbin"; chmod 755 "$TMP/ocbin"; }
[ "\$1" = list-installed ] && [ "\$2" = openconnect ] && [ -x "$TMP/ocbin" ] && echo "openconnect - 9.12-2"
exit 0
EOF
chmod 755 "$TMP/hooks/opkg"; cp "$TMP/hooks/opkg" "$TMP/bin/opkg"
: > "$TMP/opkg.log"
s0=$(AURORA_INSTALL_DIR=$SD VLESS_OC_BIN=$TMP/ocbin sh "$IC" status)
AURORA_INSTALL_DIR=$SD VLESS_OC_BIN=$TMP/ocbin sh "$IC" run oc >/dev/null 2>&1
s1=$(AURORA_INSTALL_DIR=$SD VLESS_OC_BIN=$TMP/ocbin sh "$IC" status oc)
if printf '%s' "$s0" | jq -e '.oc.installed==false' >/dev/null && printf '%s' "$s1" | jq -e '.installed==true and .state=="done" and .version=="9.12-2"' >/dev/null \
   && grep -qx 'opkg update' "$TMP/opkg.log" && grep -qx 'opkg install openconnect' "$TMP/opkg.log" && grep -qx 'opkg install ip-full' "$TMP/opkg.log" \
   && ! grep -q 'upgrade' "$TMP/opkg.log"; then
	ok "install-client oc: status lists OpenConnect; the button installs openconnect and ip-full with opkg"
else
	bad "install-client oc: $s0 / $s1 / $(tr '\n' ';' < "$TMP/opkg.log")"
fi

if [ "$fail" -eq 0 ]; then echo "All OpenConnect tests passed."; else echo "$fail OpenConnect test(s) failed." >&2; exit 1; fi
