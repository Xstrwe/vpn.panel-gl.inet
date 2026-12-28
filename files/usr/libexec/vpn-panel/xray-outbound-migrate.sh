#!/bin/sh
# Rewrite legacy Xray outbounds in a config file to the flat settings schema
# required by Xray-core 26.12.22, then check the result with xray run -test.
#   vless/vmess: settings.vnext[0] + users[0] -> settings.address/port/id/...
#   socks/http:  settings.servers[0] (+ users[0]) -> settings.address/port/user/pass
# The original file is kept as <config>.pre-flat.bak. The replacement is written
# to a temp file and renamed only after jq succeeds. If the new core rejects the
# migrated file, the backup is put back.
set -u
CFG=${1:-/etc/xray/config.json}
XRAY_BIN=${VLESS_XRAY_BIN:-/usr/bin/xray}
ASSET=${VLESS_XRAY_ASSET:-/usr/share/xray}

[ -s "$CFG" ] || exit 0
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required to migrate $CFG" >&2; exit 1; }
jq -e . "$CFG" >/dev/null 2>&1 || { echo "ERROR: $CFG is not JSON" >&2; exit 1; }

needs=$(jq -r '
  [ .outbounds[]?
    | select(
        ((.protocol=="vless" or .protocol=="vmess") and ((.settings.vnext|type)=="array"))
        or ((.protocol=="socks" or .protocol=="http") and ((.settings.servers|type)=="array"))
      )
  ] | length
' "$CFG")

if [ "${needs:-0}" -gt 0 ]; then
	bad=$(jq -r '
	  [ .outbounds[]?
	    | select((.protocol=="vless" or .protocol=="vmess") and ((.settings.vnext|type)=="array"))
	    | select((.settings.vnext|length) != 1 or ((.settings.vnext[0].users // [])|length) != 1)
	  ] | length
	' "$CFG")
	[ "${bad:-0}" = 0 ] || { echo "ERROR: $CFG has a VLESS outbound with more than one server or user" >&2; exit 1; }
	bad=$(jq -r '
	  [ .outbounds[]?
	    | select((.protocol=="socks" or .protocol=="http") and ((.settings.servers|type)=="array"))
	    | select((.settings.servers|length) != 1)
	  ] | length
	' "$CFG")
	[ "${bad:-0}" = 0 ] || { echo "ERROR: $CFG has a proxy outbound with more than one server" >&2; exit 1; }

	TMP=$CFG.flat.$$
	BAK=$CFG.pre-flat.bak
	cp -p "$CFG" "$BAK" || { echo "ERROR: could not back up $CFG" >&2; exit 1; }
	if ! jq '
	  def one_vnext:
	    .settings as $s
	    | $s.vnext[0] as $n
	    | $n.users[0] as $u
	    | .settings = (($s | del(.vnext)) + {address:$n.address, port:$n.port} + $u);
	  def one_server:
	    .settings as $s
	    | $s.servers[0] as $n
	    | ($n.users[0] // {}) as $u
	    | .settings = (
	        ($s | del(.servers))
	        + {address:$n.address, port:$n.port}
	        + (if (($u.user // $n.user // "") != "" or ($u.pass // $n.pass // "") != "")
	           then {user:($u.user // $n.user // ""), pass:($u.pass // $n.pass // "")}
	           else {} end)
	      );
	  .outbounds |= map(
	    if (.protocol=="vless" or .protocol=="vmess") and ((.settings.vnext|type)=="array") then one_vnext
	    elif (.protocol=="socks" or .protocol=="http") and ((.settings.servers|type)=="array") then one_server
	    else .
	    end
	  )
	' "$CFG" > "$TMP"; then
		rm -f "$TMP"
		echo "ERROR: could not migrate $CFG" >&2
		exit 1
	fi
	chmod 600 "$TMP" 2>/dev/null || true
	mv "$TMP" "$CFG" || { echo "ERROR: could not replace $CFG" >&2; exit 1; }
fi

if [ -x "$XRAY_BIN" ]; then
	if ! XRAY_LOCATION_ASSET=$ASSET "$XRAY_BIN" run -test -c "$CFG" >/tmp/xray-migrate-test.err 2>&1; then
		if [ -f "$CFG.pre-flat.bak" ]; then
			cp -p "$CFG.pre-flat.bak" "$CFG"
		fi
		echo "ERROR: Xray rejected $CFG: $(tail -3 /tmp/xray-migrate-test.err | tr '\n' ' ')" >&2
		exit 1
	fi
fi
exit 0
