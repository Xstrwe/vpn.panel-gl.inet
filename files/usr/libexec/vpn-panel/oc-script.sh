#!/bin/sh
# oc-script.sh: the vpnc-script of the panel's OpenConnect client (openconnect --script).
# Unlike the stock /lib/netifd/vpnc-script it never changes the main routing table, the
# default route or /etc/resolv.conf. It only sets up the tun interface and policy routing
# table 881 (rule "oif oc-aurora"); LAN traffic is steered into it by aurora-split.sh oc,
# exactly like WireGuard (table 871). The routes and DNS the server pushes are ignored.
#   oc-script.sh cleanup   remove the rule, the table and the interface (service stop)
IPC=${AURORA_IP:-ip}
OCIF=oc-aurora
OCTABLE=881
STATE=${AURORA_OC_STATE:-/tmp/aurora-oc.env}

oc_clean() {
	$IPC rule del oif "$OCIF" lookup "$OCTABLE" 2>/dev/null
	$IPC route flush table "$OCTABLE" 2>/dev/null
	rm -f "$STATE"
	return 0
}

case "${1:-${reason:-}}" in
	pre-init)
		[ -c /dev/net/tun ] || modprobe tun 2>/dev/null
		exit 0;;
	connect|reconnect)
		dev=${TUNDEV:-$OCIF}
		[ -n "${INTERNAL_IP4_ADDRESS:-}" ] || { echo "oc-script: the server gave no IPv4 address" >&2; exit 1; }
		$IPC link set dev "$dev" up mtu "${INTERNAL_IP4_MTU:-1300}" || exit 1
		$IPC -4 addr flush dev "$dev" 2>/dev/null
		$IPC -4 addr add "$INTERNAL_IP4_ADDRESS/32" dev "$dev" || exit 1
		$IPC route replace default dev "$dev" table "$OCTABLE" || exit 1
		$IPC rule del oif "$dev" lookup "$OCTABLE" 2>/dev/null
		$IPC rule add oif "$dev" lookup "$OCTABLE" pref "$OCTABLE" || exit 1
		printf 'addr=%s\ndns=%s\ngateway=%s\n' "$INTERNAL_IP4_ADDRESS" "${INTERNAL_IP4_DNS:-}" "${VPNGATEWAY:-}" > "$STATE"
		exit 0;;
	disconnect)
		oc_clean
		exit 0;;
	cleanup)
		oc_clean
		$IPC link del "$OCIF" 2>/dev/null
		exit 0;;
	*)
		# attempt-reconnect and anything newer: nothing to change
		exit 0;;
esac
