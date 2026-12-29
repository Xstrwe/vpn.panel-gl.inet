#!/bin/sh
# Cardinal protocol sync client for vpn.panel-gl.inet.
# Prefer the static Cardinal v2 binary when it is installed.
_cardinal=${CARDINAL_SYNC_BIN:-/usr/libexec/vpn-panel/cardinal-sync}
if [ ! -x "$_cardinal" ]; then
	_here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
	[ -x "$_here/cardinal-sync" ] && _cardinal=$_here/cardinal-sync
fi
if [ -x "$_cardinal" ] && "$_cardinal" 2>&1 | grep -q 'usage: cardinal-sync'; then
	exec "$_cardinal" "$@"
fi

# Legacy HTTP coordinator fallback when the Cardinal binary is absent.
# VPS protocol sync client for vpn.panel-gl.inet.
#   poll    one check: GET /state, maybe switch, POST /ack, write status
#   peek    one short GET /state for the panel page; no switch and no ACK
#   daemon  loop poll every INTERVAL_SEC
#   reset   clear the IP-block flag and failover cycle, then poll
#
# OpenWrt / BusyBox ash. Uses curl and jq (package dependencies).
# Never turns the VPN on: a switch happens only while a managed protocol
# is already running. Manual "Выключить" is left alone.
#
# Coordinator HTTPS can fall back to curl --resolve when DNS fails (exit 6),
# using RESOLVE_IP, the cached remote IP, or /etc/xray/server_ip.
# Each protocol gets ATTEMPTS_PER_PROTOCOL connection/health tries before
# the next configured protocol in the failover order is tried.

CONF=${VPS_SYNC_CONF:-/etc/panel/vps-sync.conf}
STATUS=${VPS_SYNC_STATUS:-/tmp/vpn-sync-status.json}
EPOCHF=${VPS_SYNC_EPOCH:-/tmp/vpn-sync-applied-epoch}
LOCK=${VPS_SYNC_LOCK:-/tmp/vpn-sync.lock}
FAILOVER=${VPS_SYNC_FAILOVER:-/tmp/vpn-sync-failover.json}
HOSTIPF=${VPS_SYNC_HOST_IP:-/tmp/vpn-sync-host-ip}
VPN_SH=${VPS_SYNC_VPN_SH:-${VLESS_SH:-/etc/panel/vpn.sh}}
D=${VLESS_PANEL_DIR:-/etc/xray}
HYD=${VLESS_HYSTERIA_DIR:-/etc/hysteria}
NAD=${VLESS_NAIVE_DIR:-/etc/naive}
OCD=${VLESS_OC_DIR:-/etc/openconnect}
CURL_BIN=${VPS_SYNC_CURL:-curl}
CURL_MAX_TIME=${VPS_SYNC_MAX_TIME:-20}
CURL_CONNECT_TIME=${VPS_SYNC_CONNECT_TIME:-10}
SERVER_IPF=${VPS_SYNC_SERVER_IP:-$D/server_ip}
ATTEMPTS_PER_PROTOCOL=${VPS_SYNC_ATTEMPTS:-3}
ATTEMPT_PAUSE=${VPS_SYNC_ATTEMPT_PAUSE:-1}

ENABLED=0
BASE_URL=
TOKEN=
INTERVAL_SEC=60
RESOLVE_IP=
IP_BLOCKED=false
FAILED_JSON='[]'
COORD_HOST=
COORD_PORT=

unquote() {
	_v=$1
	case "$_v" in
		\"*\") _v=${_v#\"}; _v=${_v%\"} ;;
		\'*\') _v=${_v#\'}; _v=${_v%\'} ;;
	esac
	printf '%s' "$_v"
}

clamp_interval() {
	_i=$1
	case "$_i" in
		''|*[!0-9]*) _i=60 ;;
	esac
	[ "$_i" -lt 15 ] && _i=15
	[ "$_i" -gt 300 ] && _i=300
	printf '%s' "$_i"
}

clamp_attempts() {
	_i=$1
	case "$_i" in
		''|*[!0-9]*) _i=3 ;;
	esac
	[ "$_i" -lt 1 ] && _i=1
	[ "$_i" -gt 10 ] && _i=10
	printf '%s' "$_i"
}

load_conf() {
	ENABLED=0
	BASE_URL=
	TOKEN=
	INTERVAL_SEC=60
	RESOLVE_IP=
	[ -f "$CONF" ] || return 0
	while IFS= read -r _ln || [ -n "$_ln" ]; do
		case "$_ln" in
			''|\#*) continue ;;
			ENABLED=*) ENABLED=$(unquote "${_ln#ENABLED=}") ;;
			BASE_URL=*) BASE_URL=$(unquote "${_ln#BASE_URL=}") ;;
			TOKEN=*) TOKEN=$(unquote "${_ln#TOKEN=}") ;;
			INTERVAL_SEC=*) INTERVAL_SEC=$(unquote "${_ln#INTERVAL_SEC=}") ;;
			RESOLVE_IP=*) RESOLVE_IP=$(unquote "${_ln#RESOLVE_IP=}") ;;
		esac
	done < "$CONF"
	[ "$ENABLED" = 1 ] || ENABLED=0
	INTERVAL_SEC=$(clamp_interval "$INTERVAL_SEC")
	BASE_URL=$(printf '%s' "$BASE_URL" | tr -d '\r\n\t ')
	BASE_URL=${BASE_URL%/}
	RESOLVE_IP=$(printf '%s' "$RESOLVE_IP" | tr -d '\r\n\t ')
}

now_iso() {
	date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date +%Y-%m-%dT%H:%M:%SZ
}

json_str() {
	jq -Rn --arg v "$1" '$v'
}

is_ipv4() {
	printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'
}

read_ip_file() {
	_f=$1
	_ip=$(tr -d '\r\n\t ' < "$_f" 2>/dev/null)
	if is_ipv4 "$_ip"; then
		printf '%s' "$_ip"
		return 0
	fi
	return 1
}

parse_coord_host() {
	COORD_HOST=
	COORD_PORT=
	_u=$BASE_URL
	case "$_u" in
		https://*) _rest=${_u#https://}; _def=443 ;;
		http://*) _rest=${_u#http://}; _def=80 ;;
		*) return 1 ;;
	esac
	_rest=${_rest%%/*}
	_rest=${_rest%%\?*}
	case "$_rest" in
		\[*\]:*)
			COORD_HOST=${_rest%%]*}; COORD_HOST=${COORD_HOST#[}
			COORD_PORT=${_rest##*:}
			;;
		\[*\])
			COORD_HOST=${_rest#[}; COORD_HOST=${COORD_HOST%]}
			COORD_PORT=$_def
			;;
		*:*)
			COORD_HOST=${_rest%:*}
			COORD_PORT=${_rest##*:}
			;;
		*)
			COORD_HOST=$_rest
			COORD_PORT=$_def
			;;
	esac
	case "$COORD_PORT" in
		''|*[!0-9]*) COORD_PORT=$_def ;;
	esac
	[ -n "$COORD_HOST" ]
}

pick_resolve_ip() {
	if is_ipv4 "$RESOLVE_IP"; then
		printf '%s' "$RESOLVE_IP"
		return 0
	fi
	if read_ip_file "$HOSTIPF"; then
		return 0
	fi
	if read_ip_file "$SERVER_IPF"; then
		return 0
	fi
	return 1
}

cache_remote_ip() {
	_ip=$1
	is_ipv4 "$_ip" || return 0
	umask 077
	printf '%s\n' "$_ip" > "$HOSTIPF" 2>/dev/null || true
}

write_status() {
	# $1 ok(true|false) $2 error $3 active $4 remote $5 epoch $6 reason
	# $7 iat_state $8 median $9 p95 $10 router_json $11 hidemefi_json
	_ok=$1
	_err=$2
	_act=$3
	_rem=$4
	_ep=$5
	_rs=$6
	_iat=$7
	_med=$8
	_p95=$9
	_rt=${10}
	_hm=${11}
	_tmp=$STATUS.tmp.$$
	umask 077
	jq -n \
		--argjson ok "$_ok" \
		--arg checked_at "$(now_iso)" \
		--arg active_protocol "$_act" \
		--arg remote_protocol "$_rem" \
		--arg epoch "$_ep" \
		--arg reason "$_rs" \
		--arg iat_state "$_iat" \
		--arg median_ms "$_med" \
		--arg p95_ms "$_p95" \
		--argjson router "${_rt:-null}" \
		--argjson hidemefi "${_hm:-null}" \
		--arg error "$_err" \
		--argjson ip_blocked "${IP_BLOCKED:-false}" \
		--argjson failed_protocols "${FAILED_JSON:-[]}" \
		'{
			ok:$ok,
			checked_at:$checked_at,
			active_protocol:$active_protocol,
			remote_protocol:$remote_protocol,
			epoch:(if $epoch=="" then null else ($epoch|tonumber? // $epoch) end),
			reason:$reason,
			iat:{
				state:$iat_state,
				median_ms:(if $median_ms=="" then null else ($median_ms|tonumber? // $median_ms) end),
				p95_ms:(if $p95_ms=="" then null else ($p95_ms|tonumber? // $p95_ms) end)
			},
			clients:{router:$router,hidemefi:$hidemefi},
			error:$error,
			ip_blocked:$ip_blocked,
			failed_protocols:$failed_protocols
		}' > "$_tmp" 2>/dev/null || {
		printf '{"ok":false,"checked_at":"%s","active_protocol":"","remote_protocol":"","epoch":null,"reason":"","iat":{"state":"","median_ms":null,"p95_ms":null},"clients":{"router":null,"hidemefi":null},"error":"status write failed","ip_blocked":false,"failed_protocols":[]}\n' "$(now_iso)" > "$_tmp"
	}
	mv "$_tmp" "$STATUS"
}

url_ok() {
	case "$1" in
		https://*) return 0 ;;
		http://*) [ "${VPS_SYNC_ALLOW_HTTP:-}" = 1 ] && return 0 ;;
	esac
	return 1
}

have_creds() {
	[ -n "$BASE_URL" ] && [ -n "$TOKEN" ] && url_ok "$BASE_URL"
}

# Map coordinator protocol names to vpn.sh proto ids.
to_local() {
	case "$1" in
		naive) echo naive ;;
		vless) echo vless ;;
		hysteria2) echo hy2 ;;
		openconnect) echo oc ;;
		wireguard) echo wg ;;
		*) echo ;;
	esac
}

to_remote() {
	case "$1" in
		naive) echo naive ;;
		vless|socks|http) echo vless ;;
		hy2) echo hysteria2 ;;
		oc) echo openconnect ;;
		wg) echo wireguard ;;
		*) echo "$1" ;;
	esac
}

svc_name() {
	case "$1" in
		naive) echo naive-client ;;
		vless) echo xray-client ;;
		hy2) echo hysteria-client ;;
		oc) echo openconnect-client ;;
		wg) echo wireguard-client ;;
		*) echo ;;
	esac
}

st_get() {
	printf '%s\n' "$STATUS_TXT" | sed -n "s/^$1=//p" | head -1
}

load_vpn_status() {
	STATUS_TXT=$("$VPN_SH" status 2>/dev/null) || STATUS_TXT=
	CUR_PROTO=$(st_get proto)
	[ -n "$CUR_PROTO" ] || CUR_PROTO=$(cat "$D/proto" 2>/dev/null || echo vless)
	ACTIVE_UP=$(st_get active_up)
	[ -n "$ACTIVE_UP" ] || ACTIVE_UP=0
}

vpn_is_on() {
	[ -f "$D/tproxy.disabled" ] && return 1
	load_vpn_status
	[ "$ACTIVE_UP" = 1 ] || return 1
	case "$CUR_PROTO" in
		naive|vless|hy2|oc|wg) return 0 ;;
	esac
	return 1
}

target_ready() {
	# $1 local proto: installed and configured
	load_vpn_status
	case "$1" in
		naive)
			[ "$(st_get inst_naive)" = 1 ] || [ -x "${VLESS_NAIVE_BIN:-/usr/bin/naive}" ] || return 1
			[ -s "$NAD/config.json" ] || [ -s "$D/naive.txt" ] || return 1
			;;
		vless)
			[ "$(st_get inst_xray)" = 1 ] || [ -x "${VLESS_XRAY_BIN:-/usr/bin/xray}" ] || return 1
			[ -s "$D/config.json" ] || [ -s "$D/link.txt" ] || return 1
			;;
		hy2)
			[ "$(st_get inst_hysteria)" = 1 ] || [ -x "${VLESS_HYSTERIA_BIN:-/usr/bin/hysteria}" ] || return 1
			[ -s "$HYD/client.yaml" ] || [ -s "$D/hy2.txt" ] || return 1
			;;
		oc)
			[ "$(st_get inst_openconnect)" = 1 ] || [ -x "${VLESS_OC_BIN:-/usr/sbin/openconnect}" ] || return 1
			[ -s "$OCD/config.json" ] || [ "$(st_get oc_conf)" = 1 ] || return 1
			;;
		wg)
			[ "$(st_get inst_wireguard)" = 1 ] || [ -x "${VLESS_WG_BIN:-/usr/bin/wg}" ] || return 1
			[ -s "$D/wg.json" ] || [ -s "$D/wg.conf" ] || [ "$(st_get wg_conf)" = 1 ] || return 1
			;;
		*) return 1 ;;
	esac
	return 0
}

health_ok() {
	if [ -n "${VPS_SYNC_HEALTH:-}" ]; then
		sh "$VPS_SYNC_HEALTH"
		return $?
	fi
	_h=$("$VPN_SH" health 2>/dev/null) || _h=
	[ "$_h" = ok ]
}

curl_once() {
	# $1 method, $2 url, $3 optional body file, $4 output file, $5 optional --resolve spec
	_hf=$LOCK.hdr.$$
	_ipf=$LOCK.rip.$$
	umask 077
	printf 'Authorization: Bearer %s\n' "$TOKEN" > "$_hf"
	_resolve=
	[ -n "${5:-}" ] && _resolve=$5
	if [ "$1" = POST ]; then
		if [ -n "$_resolve" ]; then
			"$CURL_BIN" -fsS --connect-timeout "$CURL_CONNECT_TIME" --max-time "$CURL_MAX_TIME" -X POST \
				--resolve "$_resolve" \
				-H "Content-Type: application/json" \
				-H @"$_hf" \
				--data-binary @"$3" \
				-o "$4" -w '%{remote_ip}' "$2" > "$_ipf"
			_rc=$?
		else
			"$CURL_BIN" -fsS --connect-timeout "$CURL_CONNECT_TIME" --max-time "$CURL_MAX_TIME" -X POST \
				-H "Content-Type: application/json" \
				-H @"$_hf" \
				--data-binary @"$3" \
				-o "$4" -w '%{remote_ip}' "$2" > "$_ipf"
			_rc=$?
		fi
	else
		if [ -n "$_resolve" ]; then
			"$CURL_BIN" -fsS --connect-timeout "$CURL_CONNECT_TIME" --max-time "$CURL_MAX_TIME" \
				--resolve "$_resolve" \
				-H @"$_hf" \
				-o "$4" -w '%{remote_ip}' "$2" > "$_ipf"
			_rc=$?
		else
			"$CURL_BIN" -fsS --connect-timeout "$CURL_CONNECT_TIME" --max-time "$CURL_MAX_TIME" \
				-H @"$_hf" \
				-o "$4" -w '%{remote_ip}' "$2" > "$_ipf"
			_rc=$?
		fi
	fi
	if [ "$_rc" -eq 0 ]; then
		cache_remote_ip "$(tr -d '\r\n\t ' < "$_ipf" 2>/dev/null)"
	fi
	rm -f "$_hf" "$_ipf"
	return $_rc
}

curl_auth() {
	# $1 method, $2 url, $3 optional body file, $4 output file
	curl_once "$1" "$2" "$3" "$4" ""
	_rc=$?
	[ "$_rc" -eq 0 ] && return 0
	# curl exit 6: Could not resolve host. Retry with --resolve so a DNS
	# failure after leaving VLESS does not hide the coordinator.
	[ "$_rc" -eq 6 ] || return $_rc
	parse_coord_host || return 6
	_rip=$(pick_resolve_ip) || return 6
	curl_once "$1" "$2" "$3" "$4" "${COORD_HOST}:${COORD_PORT}:${_rip}"
	return $?
}

jqr() {
	jq -r "$1" "$2" 2>/dev/null
}

# Read IAT from last_metrics, flat iat_* keys, or the older iat object.
read_iat() {
	_rawf=$1
	_iat=$(jq -r '
		(.last_metrics.status // .iat_status // .iat.state // empty) | tostring
	' "$_rawf" 2>/dev/null)
	_med=$(jq -r '
		(.last_metrics.p50_iat_ms // .iat_p50 // .iat.median_ms // empty) | tostring
	' "$_rawf" 2>/dev/null)
	_p95=$(jq -r '
		(.last_metrics.p95_iat_ms // .iat_p95 // .iat.p95_ms // empty) | tostring
	' "$_rawf" 2>/dev/null)
	_iat_at=$(jq -r '
		(.last_metrics.checked_at // .iat.checked_at // empty) | tostring
	' "$_rawf" 2>/dev/null)
	[ "$_iat" = null ] && _iat=
	[ "$_med" = null ] && _med=
	[ "$_p95" = null ] && _p95=
	[ "$_iat_at" = null ] && _iat_at=
}

last_epoch() {
	_e=$(cat "$EPOCHF" 2>/dev/null)
	case "$_e" in
		''|*[!0-9]*) echo 0 ;;
		*) echo "$_e" ;;
	esac
}

send_ack() {
	_proto=$1
	_epoch=$2
	_body=$LOCK.ack.$$
	_out=$LOCK.ackout.$$
	jq -n --arg p "$_proto" --argjson e "$_epoch" \
		'{client:"router",protocol:$p,epoch:$e}' > "$_body" || return 1
	curl_auth POST "$BASE_URL/ack" "$_body" "$_out"
	_rc=$?
	rm -f "$_body" "$_out"
	return $_rc
}

applied_ok() {
	_awant=$1
	load_vpn_status
	[ "$CUR_PROTO" = "$_awant" ] && [ "$ACTIVE_UP" = 1 ]
}

do_switch() {
	_sfrom=$1
	_sto=$2
	_sout=$("$VPN_SH" proto "$_sto" 2>&1) || {
		# vpn.sh already rolls back on a failed start; restore the previous
		# protocol again if the active service is not the one we left.
		if ! applied_ok "$_sfrom"; then
			"$VPN_SH" proto "$_sfrom" >/dev/null 2>&1 || true
		fi
		printf '%s' "$_sout" | tr '\n' ' ' | sed 's/[[:space:]]*$//'
		return 1
	}
	if ! applied_ok "$_sto"; then
		"$VPN_SH" proto "$_sfrom" >/dev/null 2>&1 || true
		echo "target service did not stay running"
		return 1
	fi
	return 0
}

write_failover() {
	_tmp=$FAILOVER.tmp.$$
	umask 077
	jq -n --argjson failed "${FAILED_JSON:-[]}" \
		'{failed_protocols:$failed}' > "$_tmp" 2>/dev/null || \
		printf '{"failed_protocols":[]}\n' > "$_tmp"
	mv "$_tmp" "$FAILOVER"
}

load_failover() {
	FAILED_JSON='[]'
	if [ -s "$FAILOVER" ] && jq -e . "$FAILOVER" >/dev/null 2>&1; then
		FAILED_JSON=$(jq -c '.failed_protocols // []' "$FAILOVER" 2>/dev/null || echo '[]')
	fi
	case "$FAILED_JSON" in
		\[*\]) ;;
		*) FAILED_JSON='[]' ;;
	esac
}

mark_failed() {
	_p=$1
	_fj=$LOCK.failed.$$
	printf '%s\n' "$FAILED_JSON" > "$_fj"
	FAILED_JSON=$(jq -c --arg p "$_p" 'if index($p) then . else . + [$p] end' "$_fj" 2>/dev/null || printf '%s' "$FAILED_JSON")
	rm -f "$_fj"
	case "$FAILED_JSON" in
		\[*\]) ;;
		*) FAILED_JSON='[]' ;;
	esac
	write_failover
}

clear_block_state() {
	IP_BLOCKED=false
	FAILED_JSON='[]'
	rm -f "$FAILOVER"
}

set_blocked() {
	IP_BLOCKED=true
	write_failover
}

pause_attempt() {
	_p=$ATTEMPT_PAUSE
	case "$_p" in
		''|*[!0-9]*) _p=0 ;;
	esac
	[ "$_p" -gt 0 ] && sleep "$_p"
}

# Try one local protocol up to ATTEMPTS_PER_PROTOCOL times.
# Success = service is the active protocol and health is ok.
try_protocol() {
	_twant=$1
	_tfrom=$2
	_tn=0
	_tmax=$(clamp_attempts "$ATTEMPTS_PER_PROTOCOL")
	while [ "$_tn" -lt "$_tmax" ]; do
		_tn=$((_tn+1))
		load_vpn_status
		if [ "$CUR_PROTO" != "$_twant" ]; then
			if do_switch "$CUR_PROTO" "$_twant"; then
				:
			else
				[ "$_tn" -lt "$_tmax" ] && pause_attempt
				continue
			fi
		fi
		if applied_ok "$_twant" && health_ok; then
			return 0
		fi
		[ "$_tn" -lt "$_tmax" ] && pause_attempt
	done
	# Leave the router on the protocol we started from when this target failed.
	load_vpn_status
	if [ -n "$_tfrom" ] && [ "$CUR_PROTO" != "$_tfrom" ]; then
		"$VPN_SH" proto "$_tfrom" >/dev/null 2>&1 || true
	fi
	return 1
}

# Space-separated remote protocol names from coordinator order, then defaults.
build_order() {
	_rawf=$1
	_ord=
	if [ -n "$_rawf" ] && [ -f "$_rawf" ]; then
		_ord=$(jq -r '.order[]? // empty' "$_rawf" 2>/dev/null | tr '\n' ' ')
	fi
	_ord=$(printf '%s' "$_ord" | tr -s ' ')
	[ -n "$_ord" ] || _ord='naive vless hysteria2 openconnect'
	printf '%s' "$_ord"
}

# Rotate order so the coordinator protocol is tried first.
rotate_order() {
	_ord=$1
	_first=$2
	_out=
	_seen=0
	_found=0
	for _p in $_ord; do
		[ "$_p" = "$_first" ] && { _seen=1; _found=1; }
		[ "$_seen" = 1 ] && _out="$_out $_p"
	done
	for _p in $_ord; do
		[ "$_p" = "$_first" ] && break
		_out="$_out $_p"
	done
	if [ "$_found" != 1 ] && [ -n "$_first" ]; then
		_out="$_first $_out"
	fi
	printf '%s' "$_out" | sed 's/^ //'
}

load_prev_block() {
	IP_BLOCKED=false
	if [ -s "$STATUS" ] && jq -e . "$STATUS" >/dev/null 2>&1; then
		if [ "$(jq -r '.ip_blocked // false' "$STATUS" 2>/dev/null)" = true ]; then
			IP_BLOCKED=true
		fi
		_pf=$(jq -c '.failed_protocols // []' "$STATUS" 2>/dev/null || echo '[]')
		case "$_pf" in
			\[*\]) FAILED_JSON=$_pf ;;
		esac
	fi
}

configured_order() {
	_ord=$1
	_out=
	for _rp in $_ord; do
		_lp=$(to_local "$_rp")
		[ -n "$_lp" ] || continue
		target_ready "$_lp" || continue
		_out="$_out $_rp"
	done
	printf '%s' "$_out" | sed 's/^ //'
}

do_reset() {
	clear_block_state
	if [ -s "$STATUS" ] && jq -e . "$STATUS" >/dev/null 2>&1; then
		_tmp=$STATUS.tmp.$$
		jq -c '.ip_blocked=false | .failed_protocols=[]' "$STATUS" > "$_tmp" 2>/dev/null && mv "$_tmp" "$STATUS"
		rm -f "$_tmp"
	fi
	do_poll manual
}

do_poll() {
	_mode=$1
	load_conf
	load_failover
	load_prev_block
	_act=
	_rem=
	_ep=
	_rs=
	_iat=
	_med=
	_p95=
	_rt=null
	_hm=null
	_coord_blocked=false

	if ! have_creds; then
		write_status false "coordinator URL or token is not set" "" "" "" "" "" "" "" null null
		return 1
	fi

	_raw=$LOCK.state.$$
	if ! curl_auth GET "$BASE_URL/state" "" "$_raw"; then
		rm -f "$_raw"
		write_status false "could not fetch coordinator state" "$(to_remote "$(cat "$D/proto" 2>/dev/null)")" "" "" "" "" "" "" null null
		return 1
	fi
	if ! jq -e . "$_raw" >/dev/null 2>&1; then
		rm -f "$_raw"
		write_status false "coordinator state is not JSON" "$(to_remote "$(cat "$D/proto" 2>/dev/null)")" "" "" "" "" "" "" null null
		return 1
	fi

	_rem=$(jqr '.active_protocol // empty' "$_raw")
	_ep=$(jqr '.epoch // empty' "$_raw")
	_rs=$(jqr '.reason // empty' "$_raw")
	read_iat "$_raw"
	_rt=$(jq -c '.clients.router // null' "$_raw" 2>/dev/null || echo null)
	_hm=$(jq -c '.clients.hidemefi // null' "$_raw" 2>/dev/null || echo null)
	_coord_blocked=$(jq -r '.ip_blocked // false' "$_raw" 2>/dev/null || echo false)
	_order=$(build_order "$_raw")
	rm -f "$_raw"

	case "$_ep" in
		''|*[!0-9]*)
			write_status false "coordinator epoch is missing" "$(to_remote "$(cat "$D/proto" 2>/dev/null)")" "$_rem" "" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
			return 1
			;;
	esac

	_local=$(to_local "$_rem")
	load_vpn_status
	_act=$(to_remote "$CUR_PROTO")

	# Daemon skips switching while auto-switch is off. A manual poll still
	# fetched the coordinator state above.
	if [ "$_mode" != manual ] && [ "$ENABLED" != 1 ]; then
		write_status true "" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
		return 0
	fi
	if [ "$ENABLED" != 1 ] && [ "$_mode" = manual ]; then
		write_status true "" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
		return 0
	fi

	if [ -z "$_local" ]; then
		write_status false "unknown coordinator protocol" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
		return 1
	fi

	if ! vpn_is_on; then
		write_status false "VPN is off" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
		return 0
	fi

	_need=0
	_last=$(last_epoch)
	if [ "$_ep" -gt "$_last" ]; then
		_need=1
	fi
	if [ "$CUR_PROTO" != "$_local" ]; then
		_need=1
	fi
	# Recheck health even when the coordinator epoch did not move.
	if ! health_ok; then
		_need=1
	fi

	_start=$CUR_PROTO
	_ok_local=
	if [ "$_need" = 1 ]; then
		FAILED_JSON='[]'
		write_failover
		_try=$(configured_order "$(rotate_order "$_order" "$_rem")")
		if [ -z "$_try" ]; then
			write_status false "target protocol is not installed or configured" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
			return 1
		fi
		for _rp in $_try; do
			_lp=$(to_local "$_rp")
			[ -n "$_lp" ] || continue
			if try_protocol "$_lp" "$_start"; then
				_ok_local=$_lp
				break
			fi
			mark_failed "$_rp"
			load_vpn_status
			_start=$CUR_PROTO
		done
		if [ -z "$_ok_local" ]; then
			load_vpn_status
			_act=$(to_remote "$CUR_PROTO")
			set_blocked
			write_status false "no protocol passed health after ${ATTEMPTS_PER_PROTOCOL} attempts" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
			return 1
		fi
	else
		_ok_local=$CUR_PROTO
	fi

	load_vpn_status
	_act=$(to_remote "$CUR_PROTO")
	if [ -n "$_ok_local" ] && applied_ok "$_ok_local" && health_ok; then
		# A working protocol clears the IP-block warning even if the
		# coordinator still reports ip_blocked.
		clear_block_state
	elif [ "$_coord_blocked" = true ]; then
		set_blocked
	fi

	if ! applied_ok "$CUR_PROTO" || ! health_ok; then
		if [ "$_coord_blocked" = true ]; then
			set_blocked
		fi
		write_status false "router is not on the coordinator protocol" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
		return 1
	fi

	if ! send_ack "$_act" "$_ep"; then
		write_status false "ack failed" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
		return 1
	fi
	echo "$_ep" > "$EPOCHF"
	write_status true "" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
	return 0
}

with_lock() {
	_n=0
	while ! mkdir "$LOCK" 2>/dev/null; do
		_n=$((_n+1))
		[ "$_n" -ge 30 ] && return 1
		sleep 1
	done
	"$@"
	_rc=$?
	rmdir "$LOCK" 2>/dev/null
	return $_rc
}

do_peek() {
	# Page-load refresh: read coordinator /state and update epoch/IAT only.
	# A dead coordinator must not hang the panel, so curl is capped at 3s.
	CURL_MAX_TIME=${VPS_SYNC_MAX_TIME:-3}
	CURL_CONNECT_TIME=${VPS_SYNC_CONNECT_TIME:-2}
	load_conf
	load_prev_block
	have_creds || return 1
	_raw=$LOCK.peek.$$
	if ! curl_auth GET "$BASE_URL/state" "" "$_raw"; then
		rm -f "$_raw"
		return 1
	fi
	if ! jq -e . "$_raw" >/dev/null 2>&1; then
		rm -f "$_raw"
		return 1
	fi
	_rem=$(jqr '.active_protocol // empty' "$_raw")
	_ep=$(jqr '.epoch // empty' "$_raw")
	_rs=$(jqr '.reason // empty' "$_raw")
	read_iat "$_raw"
	_rt=$(jq -c '.clients.router // null' "$_raw" 2>/dev/null || echo null)
	_hm=$(jq -c '.clients.hidemefi // null' "$_raw" 2>/dev/null || echo null)
	rm -f "$_raw"
	case "$_ep" in
		''|*[!0-9]*) return 1 ;;
	esac
	_act=
	_ok=true
	_err=
	if [ -s "$STATUS" ] && jq -e . "$STATUS" >/dev/null 2>&1; then
		_act=$(jq -r '.active_protocol // empty' "$STATUS" 2>/dev/null)
		_ok=$(jq -r 'if .ok==true then "true" else "false" end' "$STATUS" 2>/dev/null)
		_err=$(jq -r '.error // empty' "$STATUS" 2>/dev/null)
	fi
	[ "$_ok" = true ] || _ok=false
	_when=${_iat_at:-$(now_iso)}
	_tmp=$STATUS.tmp.$$
	umask 077
	jq -n \
		--argjson ok "$_ok" \
		--arg checked_at "$_when" \
		--arg active_protocol "$_act" \
		--arg remote_protocol "$_rem" \
		--arg epoch "$_ep" \
		--arg reason "$_rs" \
		--arg iat_state "$_iat" \
		--arg median_ms "$_med" \
		--arg p95_ms "$_p95" \
		--argjson router "${_rt:-null}" \
		--argjson hidemefi "${_hm:-null}" \
		--arg error "$_err" \
		--argjson ip_blocked "${IP_BLOCKED:-false}" \
		--argjson failed_protocols "${FAILED_JSON:-[]}" \
		'{
			ok:$ok,
			checked_at:$checked_at,
			active_protocol:$active_protocol,
			remote_protocol:$remote_protocol,
			epoch:(if $epoch=="" then null else ($epoch|tonumber? // $epoch) end),
			reason:$reason,
			iat:{
				state:$iat_state,
				median_ms:(if $median_ms=="" then null else ($median_ms|tonumber? // $median_ms) end),
				p95_ms:(if $p95_ms=="" then null else ($p95_ms|tonumber? // $p95_ms) end)
			},
			clients:{router:$router,hidemefi:$hidemefi},
			error:$error,
			ip_blocked:$ip_blocked,
			failed_protocols:$failed_protocols
		}' > "$_tmp" 2>/dev/null && mv "$_tmp" "$STATUS"
	rm -f "$_tmp"
}

case "${1:-}" in
	poll)
		with_lock do_poll manual
		;;
	peek)
		do_peek
		;;
	reset)
		with_lock do_reset
		;;
	daemon)
		load_conf
		while :; do
			load_conf
			if [ "$ENABLED" = 1 ] && have_creds; then
				with_lock do_poll daemon || true
			fi
			sleep "$INTERVAL_SEC"
		done
		;;
	*)
		echo "usage: $0 poll|peek|daemon|reset" >&2
		exit 1
		;;
esac
