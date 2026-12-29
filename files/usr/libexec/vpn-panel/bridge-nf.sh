#!/bin/sh
# LAN UDP misses TPROXY when br_netfilter runs prerouting early. Remember the
# current bridge netfilter flags, set them to 0 while a TPROXY table is up, and
# restore them only after both inet xray and inet aurora_hy are gone.
# Paths can be overridden so tests never touch the host.

IPT=${AURORA_BRIDGE_NF_IPTABLES:-/proc/sys/net/bridge/bridge-nf-call-iptables}
IP6T=${AURORA_BRIDGE_NF_IP6TABLES:-/proc/sys/net/bridge/bridge-nf-call-ip6tables}
BRIPT=${AURORA_BRIDGE_NF_BR_IPTABLES:-/sys/class/net/br-lan/bridge/nf_call_iptables}
BRIP6T=${AURORA_BRIDGE_NF_BR_IP6TABLES:-/sys/class/net/br-lan/bridge/nf_call_ip6tables}
STATE=${AURORA_BRIDGE_NF_STATE:-/tmp/aurora-bridge-nf.state}
NFT=${AURORA_NFT:-nft}

save_one() { # $1 key $2 path
	[ -f "$2" ] || return 0
	printf '%s=%s\n' "$1" "$(cat "$2" 2>/dev/null | tr -d '\r\n')"
}

set_one() { # $1 path $2 value
	[ -f "$1" ] || return 0
	printf '%s\n' "$2" > "$1" 2>/dev/null || true
}

disable_all() {
	set_one "$IPT" 0
	set_one "$IP6T" 0
	set_one "$BRIPT" 0
	set_one "$BRIP6T" 0
}

restore_one() { # $1 key $2 path
	[ -f "$2" ] || return 0
	_v=$(sed -n "s/^$1=//p" "$STATE" | head -1)
	[ -n "$_v" ] || return 0
	set_one "$2" "$_v"
}

table_present() {
	$NFT list table inet xray >/dev/null 2>&1 && return 0
	$NFT list table inet aurora_hy >/dev/null 2>&1 && return 0
	return 1
}

up() {
	if [ ! -f "$STATE" ]; then
		{
			save_one iptables "$IPT"
			save_one ip6tables "$IP6T"
			save_one br_iptables "$BRIPT"
			save_one br_ip6tables "$BRIP6T"
		} > "$STATE"
	fi
	disable_all
}

down() {
	[ -f "$STATE" ] || return 0
	table_present && return 0
	restore_one iptables "$IPT"
	restore_one ip6tables "$IP6T"
	restore_one br_iptables "$BRIPT"
	restore_one br_ip6tables "$BRIP6T"
	rm -f "$STATE"
}

keep() {
	[ -f "$STATE" ] || return 0
	disable_all
}

case "${1:-}" in
	up) up ;;
	down) down ;;
	keep) keep ;;
	*) echo "usage: bridge-nf.sh up|down|keep" >&2; exit 1 ;;
esac
