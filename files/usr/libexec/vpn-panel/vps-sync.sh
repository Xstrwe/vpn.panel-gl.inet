#!/bin/sh
# VPS protocol sync client for vpn.panel-gl.inet.
#   poll    one check: GET /state, maybe switch, POST /ack, write status
#   daemon  loop poll every INTERVAL_SEC
#
# OpenWrt / BusyBox ash. Uses curl and jq (package dependencies).
# Never turns the VPN on: a switch happens only while a managed protocol
# is already running. Manual "Выключить" is left alone.

CONF=${VPS_SYNC_CONF:-/etc/panel/vps-sync.conf}
STATUS=${VPS_SYNC_STATUS:-/tmp/vpn-sync-status.json}
EPOCHF=${VPS_SYNC_EPOCH:-/tmp/vpn-sync-applied-epoch}
LOCK=${VPS_SYNC_LOCK:-/tmp/vpn-sync.lock}
VPN_SH=${VPS_SYNC_VPN_SH:-${VLESS_SH:-/etc/panel/vpn.sh}}
D=${VLESS_PANEL_DIR:-/etc/xray}
HYD=${VLESS_HYSTERIA_DIR:-/etc/hysteria}
NAD=${VLESS_NAIVE_DIR:-/etc/naive}
OCD=${VLESS_OC_DIR:-/etc/openconnect}
CURL_BIN=${VPS_SYNC_CURL:-curl}

ENABLED=0
BASE_URL=
TOKEN=
INTERVAL_SEC=60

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

load_conf() {
	ENABLED=0
	BASE_URL=
	TOKEN=
	INTERVAL_SEC=60
	[ -f "$CONF" ] || return 0
	while IFS= read -r _ln || [ -n "$_ln" ]; do
		case "$_ln" in
			''|\#*) continue ;;
			ENABLED=*) ENABLED=$(unquote "${_ln#ENABLED=}") ;;
			BASE_URL=*) BASE_URL=$(unquote "${_ln#BASE_URL=}") ;;
			TOKEN=*) TOKEN=$(unquote "${_ln#TOKEN=}") ;;
			INTERVAL_SEC=*) INTERVAL_SEC=$(unquote "${_ln#INTERVAL_SEC=}") ;;
		esac
	done < "$CONF"
	[ "$ENABLED" = 1 ] || ENABLED=0
	INTERVAL_SEC=$(clamp_interval "$INTERVAL_SEC")
	BASE_URL=$(printf '%s' "$BASE_URL" | tr -d '\r\n\t ')
	BASE_URL=${BASE_URL%/}
}

now_iso() {
	date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date +%Y-%m-%dT%H:%M:%SZ
}

json_str() {
	jq -Rn --arg v "$1" '$v'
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
			error:$error
		}' > "$_tmp" 2>/dev/null || {
		printf '{"ok":false,"checked_at":"%s","active_protocol":"","remote_protocol":"","epoch":null,"reason":"","iat":{"state":"","median_ms":null,"p95_ms":null},"clients":{"router":null,"hidemefi":null},"error":"status write failed"}\n' "$(now_iso)" > "$_tmp"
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
		*) echo ;;
	esac
}

to_remote() {
	case "$1" in
		naive) echo naive ;;
		vless|socks|http) echo vless ;;
		hy2) echo hysteria2 ;;
		oc) echo openconnect ;;
		*) echo "$1" ;;
	esac
}

svc_name() {
	case "$1" in
		naive) echo naive-client ;;
		vless) echo xray-client ;;
		hy2) echo hysteria-client ;;
		oc) echo openconnect-client ;;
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
		naive|vless|hy2|oc) return 0 ;;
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
		*) return 1 ;;
	esac
	return 0
}

curl_auth() {
	# $1 method, $2 url, $3 optional body file, $4 output file
	_hf=$LOCK.hdr.$$
	umask 077
	printf 'Authorization: Bearer %s\n' "$TOKEN" > "$_hf"
	if [ "$1" = POST ]; then
		"$CURL_BIN" -fsS --max-time 20 -X POST \
			-H "Content-Type: application/json" \
			-H @"$_hf" \
			--data-binary @"$3" \
			-o "$4" "$2"
		_rc=$?
	else
		"$CURL_BIN" -fsS --max-time 20 \
			-H @"$_hf" \
			-o "$4" "$2"
		_rc=$?
	fi
	rm -f "$_hf"
	return $_rc
}

jqr() {
	jq -r "$1" "$2" 2>/dev/null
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
	_want=$1
	load_vpn_status
	[ "$CUR_PROTO" = "$_want" ] && [ "$ACTIVE_UP" = 1 ]
}

do_switch() {
	_from=$1
	_to=$2
	_out=$("$VPN_SH" proto "$_to" 2>&1) || {
		# vpn.sh already rolls back on a failed start; restore the previous
		# protocol again if the active service is not the one we left.
		if ! applied_ok "$_from"; then
			"$VPN_SH" proto "$_from" >/dev/null 2>&1 || true
		fi
		printf '%s' "$_out" | tr '\n' ' ' | sed 's/[[:space:]]*$//'
		return 1
	}
	if ! applied_ok "$_to"; then
		"$VPN_SH" proto "$_from" >/dev/null 2>&1 || true
		echo "target service did not stay running"
		return 1
	fi
	return 0
}

do_poll() {
	_mode=$1
	load_conf
	_act=
	_rem=
	_ep=
	_rs=
	_iat=
	_med=
	_p95=
	_rt=null
	_hm=null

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
	_iat=$(jqr '.iat.state // empty' "$_raw")
	_med=$(jqr '.iat.median_ms // empty' "$_raw")
	_p95=$(jqr '.iat.p95_ms // empty' "$_raw")
	_rt=$(jq -c '.clients.router // null' "$_raw" 2>/dev/null || echo null)
	_hm=$(jq -c '.clients.hidemefi // null' "$_raw" 2>/dev/null || echo null)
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

	if [ "$_need" = 1 ] && [ "$CUR_PROTO" != "$_local" ]; then
		if ! target_ready "$_local"; then
			write_status false "target protocol is not installed or configured" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
			return 1
		fi
		_prev=$CUR_PROTO
		_swerr=$(do_switch "$_prev" "$_local") || {
			load_vpn_status
			_act=$(to_remote "$CUR_PROTO")
			write_status false "${_swerr:-switch failed}" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
			return 1
		}
	fi

	load_vpn_status
	_act=$(to_remote "$CUR_PROTO")
	if [ "$CUR_PROTO" != "$_local" ]; then
		write_status false "router is not on the coordinator protocol" "$_act" "$_rem" "$_ep" "$_rs" "$_iat" "$_med" "$_p95" "$_rt" "$_hm"
		return 1
	fi

	if ! send_ack "$_rem" "$_ep"; then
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

case "${1:-}" in
	poll)
		with_lock do_poll manual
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
		echo "usage: $0 poll|daemon" >&2
		exit 1
		;;
esac
