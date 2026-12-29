#!/bin/sh
# Point dnsmasq at the OpenConnect tunnel DNS servers. vpnc-script already
# routes those servers through oc-aurora, so this helper adds no routes.
# UCI is not changed. Act only for oc-aurora on connect and reconnect.

OCIF=oc-aurora
OCDNSDIRS=${AURORA_OC_DNS_DIRS:-/tmp/aurora-oc-dns.dirs}
OCDNSREADY=${AURORA_OC_DNS_READY:-/tmp/aurora-oc-dns.ready}
DNSMASQ_CONF=${AURORA_DNSMASQ_CONF:-/var/etc/dnsmasq.conf.*}
DNSMASQ_INIT=${AURORA_DNSMASQ_INIT:-/etc/init.d/dnsmasq}

oc_dns_conf_dirs() {
	for _cf in $DNSMASQ_CONF; do
		[ -f "$_cf" ] || continue
		_dir=$(sed -n 's/^conf-dir=//p' "$_cf" | head -1)
		_dir=${_dir%%,*}
		if [ -z "$_dir" ]; then
			_cfg=${_cf##*/dnsmasq.conf.}
			[ -n "$_cfg" ] && [ "$_cfg" != "$_cf" ] || continue
			_dir=/tmp/dnsmasq.${_cfg}.d
		fi
		printf '%s\n' "$_dir"
	done | awk 'NF && !seen[$0]++'
}

oc_has_ipv6() {
	ip -6 addr show dev "$OCIF" 2>/dev/null | grep -q 'inet6 '
}

oc_dns_down() {
	_changed=0
	{
		[ -f "$OCDNSDIRS" ] && cat "$OCDNSDIRS"
		oc_dns_conf_dirs
	} | awk 'NF && !seen[$0]++' | while IFS= read -r _dir; do
		[ -n "$_dir" ] || continue
		if [ -f "$_dir/aurora-openconnect-dns.conf" ]; then
			rm -f "$_dir/aurora-openconnect-dns.conf"
			echo changed > "$OCDNSDIRS.changed"
		fi
	done
	if [ -f "$OCDNSDIRS.changed" ]; then
		_changed=1
		rm -f "$OCDNSDIRS.changed"
	fi
	rm -f "$OCDNSDIRS" "$OCDNSREADY"
	[ "$_changed" = 1 ] && [ -x "$DNSMASQ_INIT" ] && "$DNSMASQ_INIT" restart >/dev/null 2>&1
	return 0
}

oc_dns_up() {
	[ "${TUNDEV:-}" = "$OCIF" ] || return 0
	_servers=
	for _dns in $INTERNAL_IP4_DNS; do
		[ -n "$_dns" ] || continue
		_servers="$_servers $_dns"
	done
	if oc_has_ipv6; then
		for _dns in $INTERNAL_IP6_DNS; do
			[ -n "$_dns" ] || continue
			_servers="$_servers $_dns"
		done
	fi
	if [ -z "$_servers" ]; then
		: > "$OCDNSREADY"
		return 0
	fi
	oc_dns_down
	_dirs=$(oc_dns_conf_dirs)
	[ -n "$_dirs" ] || return 1
	: > "$OCDNSDIRS"
	for _dir in $_dirs; do
		mkdir -p "$_dir" || return 1
		echo "$_dir" >> "$OCDNSDIRS"
		{
			echo "# OpenConnect DNS from the tunnel. Removed when the tunnel stops."
			echo "no-resolv"
			for _dns in $_servers; do
				echo "server=$_dns"
			done
		} > "$_dir/aurora-openconnect-dns.conf" || return 1
		chmod 644 "$_dir/aurora-openconnect-dns.conf" || return 1
	done
	if [ -x "$DNSMASQ_INIT" ]; then
		"$DNSMASQ_INIT" restart >/dev/null 2>&1 || return 1
	fi
	: > "$OCDNSREADY"
	return 0
}

case "${1:-}" in
	up) oc_dns_up ;;
	down) oc_dns_down ;;
	*) echo "usage: oc-dns.sh up|down" >&2; exit 1 ;;
esac
