#!/bin/sh
# Generate VLESS configs with gen.uc and prove official Xray-core v26.12.22 accepts them.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Host ucode (OpenWrt ships it; this build VM may only have a local build).
UCODE=${UCODE:-}
if [ -z "$UCODE" ]; then
	if command -v ucode >/dev/null 2>&1; then UCODE=$(command -v ucode)
	elif [ -x /tmp/ucode-build/ucode ]; then UCODE=/tmp/ucode-build/ucode
	fi
fi
[ -n "$UCODE" ] && [ -x "$UCODE" ] || { echo "FAIL - ucode is required to run gen.uc" >&2; exit 1; }
ucode_gen() {
	if [ -d /tmp/ucode-build ]; then
		LD_LIBRARY_PATH=/tmp/ucode-build "$UCODE" -L /tmp/ucode-build "$@"
	else
		"$UCODE" "$@"
	fi
}

# Official linux-64 build of the same release the ipk bundles for the router.
XRAY=${XRAY_TEST_BIN:-}
if [ -z "$XRAY" ]; then
	if [ -x /tmp/xray-host/xray ]; then XRAY=/tmp/xray-host/xray
	elif command -v xray >/dev/null 2>&1 && xray version 2>/dev/null | grep -q '26.12.22'; then XRAY=$(command -v xray)
	fi
fi
if [ -z "$XRAY" ] || [ ! -x "$XRAY" ]; then
	mkdir -p /tmp/xray-host
	curl -fsSL -o /tmp/xray-host/Xray-linux-64.zip https://github.com/XTLS/Xray-core/releases/download/v26.12.22/Xray-linux-64.zip
	curl -fsSL -o /tmp/xray-host/Xray-linux-64.zip.dgst https://github.com/XTLS/Xray-core/releases/download/v26.12.22/Xray-linux-64.zip.dgst
	want=$(sed -n 's/^SHA2-256= *//p' /tmp/xray-host/Xray-linux-64.zip.dgst | head -1)
	got=$(sha256sum /tmp/xray-host/Xray-linux-64.zip | cut -d' ' -f1)
	[ -n "$want" ] && [ "$want" = "$got" ] || { echo "FAIL - Xray linux-64 checksum mismatch" >&2; exit 1; }
	unzip -o -q /tmp/xray-host/Xray-linux-64.zip xray geoip.dat geosite.dat -d /tmp/xray-host
	chmod 755 /tmp/xray-host/xray
	XRAY=/tmp/xray-host/xray
fi
"$XRAY" version | grep -q 'Xray 26.12.22' || { echo "FAIL - expected Xray 26.12.22, got: $("$XRAY" version | head -1)" >&2; exit 1; }
ASSET=${XRAY_LOCATION_ASSET:-}
if [ -z "$ASSET" ]; then
	if [ -s /tmp/xray-host/geoip.dat ]; then ASSET=/tmp/xray-host
	elif [ -s "$ROOT/build/clients-cache/xray/geoip.dat" ]; then ASSET=$ROOT/build/clients-cache/xray
	fi
fi
[ -n "$ASSET" ] && [ -s "$ASSET/geoip.dat" ] && [ -s "$ASSET/geosite.dat" ] || { echo "FAIL - geoip.dat and geosite.dat are required for xray run -test" >&2; exit 1; }

PBK=$("$XRAY" x25519 | sed -n 's/^Password (PublicKey): //p' | head -1)
[ -n "$PBK" ] || { echo "FAIL - could not generate a Reality public key" >&2; exit 1; }
UUID=b831381d-6324-4d53-ad4f-8cda48b30811

gen_one() { # name link
	printf '%s\n' "$2" > "$TMP/$1.link"
	ucode_gen "$ROOT/files/etc/xray/gen.uc" "$TMP/$1.link" 203.0.113.10 ru > "$TMP/$1.json"
}

check_flat() { # file
	jq -e '
	  .outbounds[] | select(.tag=="proxy")
	  | .protocol=="vless"
	    and (.settings.vnext|not)
	    and (.settings.address=="203.0.113.10")
	    and (.settings.port==443)
	    and (.settings.id=="b831381d-6324-4d53-ad4f-8cda48b30811")
	    and (.settings.encryption=="none")
	' "$1" >/dev/null
}

xray_ok() { # file
	XRAY_LOCATION_ASSET=$ASSET "$XRAY" run -test -c "$1" >"$TMP/xray.out" 2>&1
}

# 1. TCP + TLS + Vision
gen_one tls "vless://$UUID@example.com:443?type=tcp&security=tls&sni=example.com&fp=chrome&flow=xtls-rprx-vision"
if check_flat "$TMP/tls.json" \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.settings.flow' "$TMP/tls.json")" = xtls-rprx-vision ] \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.streamSettings.security' "$TMP/tls.json")" = tls ] \
   && xray_ok "$TMP/tls.json"; then
	ok "TCP+TLS+Vision VLESS config is flat and Xray 26.12.22 accepts it"
else
	bad "TCP+TLS+Vision: $(tail -3 "$TMP/xray.out" | tr '\n' ' ') $(jq -c '.outbounds[0].settings' "$TMP/tls.json" 2>/dev/null)"
fi

# 2. TCP + Reality + Vision
gen_one reality "vless://$UUID@example.com:443?type=tcp&security=reality&sni=www.example.com&fp=chrome&pbk=$PBK&sid=abcd1234&flow=xtls-rprx-vision"
if check_flat "$TMP/reality.json" \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.settings.flow' "$TMP/reality.json")" = xtls-rprx-vision ] \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.streamSettings.security' "$TMP/reality.json")" = reality ] \
   && xray_ok "$TMP/reality.json"; then
	ok "TCP+Reality+Vision VLESS config is flat and Xray 26.12.22 accepts it"
else
	bad "TCP+Reality+Vision: $(tail -3 "$TMP/xray.out" | tr '\n' ' ')"
fi

# 3. XHTTP + Reality: flow from the link is omitted
gen_one xhttp "vless://$UUID@example.com:443?type=xhttp&security=reality&sni=www.example.com&fp=chrome&pbk=$PBK&sid=abcd1234&path=%2Fx&flow=xtls-rprx-vision"
if check_flat "$TMP/xhttp.json" \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.settings|has("flow")' "$TMP/xhttp.json")" = false ] \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.streamSettings.network' "$TMP/xhttp.json")" = xhttp ] \
   && xray_ok "$TMP/xhttp.json"; then
	ok "XHTTP+Reality VLESS config omits flow and Xray 26.12.22 accepts it"
else
	bad "XHTTP+Reality: $(tail -3 "$TMP/xray.out" | tr '\n' ' ') flow=$(jq -c '.outbounds[0].settings' "$TMP/xhttp.json" 2>/dev/null)"
fi

# 4. Legacy vnext is rejected, then migration makes the same file pass
jq '.outbounds |= map(if .tag=="proxy" then
  .settings = { vnext: [ { address: .settings.address, port: .settings.port, users: [ { id: .settings.id, encryption: .settings.encryption, flow: .settings.flow } ] } ], reverse: { tag: "r-in" } }
else . end)' "$TMP/tls.json" > "$TMP/legacy.json"
if XRAY_LOCATION_ASSET=$ASSET "$XRAY" run -test -c "$TMP/legacy.json" >"$TMP/legacy.out" 2>&1; then
	bad "legacy settings.vnext should be rejected by Xray 26.12.22"
else
	ok "Xray 26.12.22 rejects a legacy settings.vnext VLESS outbound"
fi
cp "$TMP/legacy.json" "$TMP/migrate.json"
if VLESS_XRAY_BIN=$XRAY VLESS_XRAY_ASSET=$ASSET sh "$ROOT/files/usr/libexec/vpn-panel/xray-outbound-migrate.sh" "$TMP/migrate.json" \
   && [ -f "$TMP/migrate.json.pre-flat.bak" ] \
   && jq -e '.outbounds[]|select(.tag=="proxy")|.settings.vnext|not' "$TMP/migrate.json" >/dev/null \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.settings.id' "$TMP/migrate.json")" = "$UUID" ] \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.settings.flow' "$TMP/migrate.json")" = xtls-rprx-vision ] \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.settings.reverse.tag' "$TMP/migrate.json")" = r-in ] \
   && xray_ok "$TMP/migrate.json"; then
	ok "legacy VLESS config is migrated in place, reverse is kept, and Xray 26.12.22 accepts it"
else
	bad "migrate legacy vless: $(jq -c '.outbounds[0].settings' "$TMP/migrate.json" 2>/dev/null)"
fi

# 5. Reader accepts both schemas
mkdir -p "$TMP/panel"
export VLESS_PANEL_DIR=$TMP/panel
cp "$TMP/tls.json" "$TMP/panel/config.json"
flat=$("$ROOT/files/etc/panel/vpn.sh" vless-show)
cp "$TMP/legacy.json" "$TMP/panel/config.json"
legacy=$("$ROOT/files/etc/panel/vpn.sh" vless-show)
if [ "$(printf '%s' "$flat" | jq -r '.schema+" "+.address+" "+.id+" "+.flow')" = "flat 203.0.113.10 $UUID xtls-rprx-vision" ] \
   && [ "$(printf '%s' "$legacy" | jq -r '.schema+" "+.address+" "+.id+" "+.flow')" = "vnext 203.0.113.10 $UUID xtls-rprx-vision" ]; then
	ok "vless-show reads both flat settings and legacy settings.vnext"
else
	bad "vless-show flat=$flat legacy=$legacy"
fi

# 6. postinst migrates before it restarts xray-client
if awk '
  /xray-outbound-migrate.sh/ { mig=NR }
  /restart_running_client xray-client xray/ { rst=NR }
  END { exit !(mig && rst && mig < rst) }
' "$ROOT/control/postinst" && grep -q 'xray run -test' "$ROOT/files/usr/libexec/vpn-panel/xray-outbound-migrate.sh"; then
	ok "postinst migrates the VLESS config and runs xray -test before restarting xray-client"
else
	bad "postinst order"
fi

# 7. SOCKS and HTTP outbounds written by the panel are also accepted
printf '%s\n' '{"address":"192.0.2.80","port":1080,"user":"alice","pass":"secret"}' > "$TMP/socks.json"
printf '%s\n' '{"address":"192.0.2.81","port":8443,"user":"","pass":"","tls":true,"sni":"proxy.example","allowInsecure":false}' > "$TMP/http.json"
unset CARDINAL_TUNNEL_PORT CARDINAL_INTUNNEL
VPS_SYNC_CONF=$TMP/missing-vps-sync.conf ucode_gen "$ROOT/files/etc/xray/gen.uc" --base ru > "$TMP/base.json"
if jq -e '
  (.routing.rules | map(.ip==["geoip:private"]) | index(true)) as $priv
  | (.routing.rules | map(select(.inboundTag==["socks"] and .outboundTag=="proxy" and .network=="tcp")) | .[0]) as $card
  | $card != null
    and $priv != null
    and ((.routing.rules | map(.inboundTag==["socks"] and .outboundTag=="proxy") | index(true)) < $priv)
    and $card.ip == ["127.0.0.1"]
    and $card.port == "17892"
    and ([.routing.rules[] | select(.outboundTag=="direct")] | length) >= 1
' "$TMP/base.json" >/dev/null; then
	ok "generated Xray config sends only SOCKS Cardinal in-tunnel TCP through proxy before geoip:private"
else
	bad "cardinal route: $(jq -c '.routing.rules' "$TMP/base.json")"
fi
mkdir -p "$TMP/panel"
printf 'wg 10.8.0.1:17892\nvless 10.9.0.8:17922\n' > "$TMP/panel/cardinal-intunnel"
printf 'CARDINAL_TUNNEL_PORT=17933\n' > "$TMP/panel/vps-sync.conf"
VLESS_PANEL_DIR=$TMP/panel VPS_SYNC_CONF=$TMP/panel/vps-sync.conf ucode_gen "$ROOT/files/etc/xray/gen.uc" --base ru > "$TMP/base-vless.json"
if [ "$(jq -r '.routing.rules[]|select(.inboundTag==["socks"])|.ip[0]' "$TMP/base-vless.json")" = 10.9.0.8 ] \
   && [ "$(jq -r '.routing.rules[]|select(.inboundTag==["socks"])|.port' "$TMP/base-vless.json")" = 17922 ]; then
	ok "generated Cardinal route uses the vless in-tunnel entry and ignores a WireGuard line"
else
	bad "vless route: $(jq -c '.routing.rules[1]' "$TMP/base-vless.json")"
fi
printf 'wg 10.8.0.1:17892\n' > "$TMP/panel/cardinal-intunnel"
VLESS_PANEL_DIR=$TMP/panel VPS_SYNC_CONF=$TMP/panel/vps-sync.conf ucode_gen "$ROOT/files/etc/xray/gen.uc" --base ru > "$TMP/base-wg.json"
if [ "$(jq -r '.routing.rules[]|select(.inboundTag==["socks"])|.ip[0]' "$TMP/base-wg.json")" = 127.0.0.1 ] \
   && [ "$(jq -r '.routing.rules[]|select(.inboundTag==["socks"])|.port' "$TMP/base-wg.json")" = 17933 ]; then
	ok "generated Cardinal route falls back to the configured tunnel port"
else
	bad "fallback route: $(jq -c '.routing.rules[1]' "$TMP/base-wg.json")"
fi
CARDINAL_INTUNNEL='10.9.0.1:17911' ucode_gen "$ROOT/files/etc/xray/gen.uc" --base ru > "$TMP/base-adv.json"
if [ "$(jq -r '.routing.rules[]|select(.inboundTag==["socks"])|.ip[0]' "$TMP/base-adv.json")" = 10.9.0.1 ] \
   && [ "$(jq -r '.routing.rules[]|select(.inboundTag==["socks"])|.port' "$TMP/base-adv.json")" = 17911 ]; then
	ok "generated Cardinal route follows the advertised in-tunnel address"
else
	bad "advertised route: $(jq -c '.routing.rules[1]' "$TMP/base-adv.json")"
fi
if "$ROOT/files/etc/panel/vpn.sh" mergecfg socks "$TMP/base.json" "$TMP/socks.json" "$TMP/out.socks.json" >/dev/null \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.settings.address' "$TMP/out.socks.json")" = 192.0.2.80 ] \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.settings|has("servers")' "$TMP/out.socks.json")" = false ] \
   && xray_ok "$TMP/out.socks.json"; then
	ok "SOCKS outbound uses flat settings and Xray 26.12.22 accepts it"
else
	bad "socks flat: $(tail -3 "$TMP/xray.out" | tr '\n' ' ')"
fi
if "$ROOT/files/etc/panel/vpn.sh" mergecfg http "$TMP/base.json" "$TMP/http.json" "$TMP/out.http.json" >/dev/null \
   && [ "$(jq -r '.outbounds[]|select(.tag=="proxy")|.settings|has("servers")' "$TMP/out.http.json")" = false ] \
   && xray_ok "$TMP/out.http.json"; then
	ok "HTTP outbound uses flat settings and Xray 26.12.22 accepts it"
else
	bad "http flat: $(tail -3 "$TMP/xray.out" | tr '\n' ' ')"
fi

if [ "$fail" -eq 0 ]; then echo "All Xray VLESS tests passed."; else echo "$fail Xray VLESS test(s) failed." >&2; exit 1; fi
