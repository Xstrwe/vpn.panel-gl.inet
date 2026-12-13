#!/bin/sh
# oc-run.sh: starts openconnect from /etc/openconnect/config.json (run by the
# openconnect-client service). The password goes to openconnect on stdin, never on a
# command line. The server is reached by its saved address (--resolve keeps the name
# for TLS), so reconnecting never needs DNS, which itself goes through the tunnel.
OCD=${AURORA_OC_DIR:-/etc/openconnect}
CFG=$OCD/config.json
OC_BIN=${AURORA_OC_BIN:-/usr/sbin/openconnect}
OCSCRIPT=${AURORA_OC_SCRIPT:-/usr/libexec/vpn-panel/oc-script.sh}
OCIF=oc-aurora
[ -s "$CFG" ] || { echo "OpenConnect settings are not saved ($CFG)" >&2; exit 1; }
j(){ jq -r ".$1 // empty | tostring" "$CFG" 2>/dev/null; }
SRV=$(j server); PORT=$(j port); USR=$(j user); PRO=$(j protocol); GRP=$(j authgroup); CERT=$(j servercert)
[ -n "$SRV" ] || { echo "no OpenConnect server in $CFG" >&2; exit 1; }
SIP=$(grep -E '^[0-9]+(\.[0-9]+){3}$' "$OCD/server_ip" 2>/dev/null | head -1)
set -- --interface="$OCIF" --script="$OCSCRIPT" --protocol="${PRO:-anyconnect}" --non-inter --passwd-on-stdin --reconnect-timeout=60
[ -n "$USR" ] && set -- "$@" --user="$USR"
[ -n "$GRP" ] && set -- "$@" --authgroup="$GRP"
[ -n "$CERT" ] && set -- "$@" --servercert="$CERT"
case "$SRV" in
	*:*) URL="https://[$SRV]:${PORT:-443}";;
	*[!0-9.]*) URL="https://$SRV:${PORT:-443}"; [ -n "$SIP" ] && set -- "$@" --resolve="$SRV:$SIP";;
	*) URL="https://$SRV:${PORT:-443}";;
esac
umask 077
PF=$(mktemp /tmp/aurora-oc.XXXXXX) || exit 1
{ jq -j '.pass // ""' "$CFG"; printf '\n'; } > "$PF"
exec 0<"$PF"
rm -f "$PF"
exec "$OC_BIN" "$@" "$URL"
