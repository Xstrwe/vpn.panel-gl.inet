#!/bin/sh
# Bridge netfilter flags are saved, cleared for TPROXY, kept after a later
# reset, and restored only after both TPROXY tables are gone.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
HELPER=$ROOT/files/usr/libexec/vpn-panel/bridge-nf.sh
fail=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL - $1"; fail=$((fail+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/sys" "$TMP/bin"
printf '1\n' > "$TMP/sys/iptables"
printf '1\n' > "$TMP/sys/ip6tables"
printf '1\n' > "$TMP/sys/br-iptables"
# br-ip6tables is absent on purpose.

cat > "$TMP/bin/nft" <<EOF
#!/bin/sh
if [ "\$1" = list ] && [ "\$2" = table ] && [ "\$3" = inet ]; then
	[ -f "$TMP/tables/\$4" ] && exit 0
	exit 1
fi
exit 0
EOF
chmod 755 "$TMP/bin/nft"

run() {
	env PATH="$TMP/bin:$PATH" \
		AURORA_NFT="$TMP/bin/nft" \
		AURORA_BRIDGE_NF_STATE="$TMP/state" \
		AURORA_BRIDGE_NF_IPTABLES="$TMP/sys/iptables" \
		AURORA_BRIDGE_NF_IP6TABLES="$TMP/sys/ip6tables" \
		AURORA_BRIDGE_NF_BR_IPTABLES="$TMP/sys/br-iptables" \
		AURORA_BRIDGE_NF_BR_IP6TABLES="$TMP/sys/br-ip6tables" \
		sh "$HELPER" "$1"
}

if run up && [ "$(cat "$TMP/sys/iptables")" = 0 ] && [ "$(cat "$TMP/sys/ip6tables")" = 0 ] \
   && [ "$(cat "$TMP/sys/br-iptables")" = 0 ] && [ ! -e "$TMP/sys/br-ip6tables" ] \
   && grep -qx 'iptables=1' "$TMP/state" && grep -qx 'ip6tables=1' "$TMP/state" \
   && grep -qx 'br_iptables=1' "$TMP/state" && ! grep -q 'br_ip6tables=' "$TMP/state"; then
	ok "up saves the existing bridge netfilter flags and sets them to 0"
else
	bad "up: ipt=$(cat "$TMP/sys/iptables") state=$(tr '\n' ';' < "$TMP/state" 2>/dev/null)"
fi

printf '1\n' > "$TMP/sys/iptables"
if run up && [ "$(cat "$TMP/sys/iptables")" = 0 ] && grep -qx 'iptables=1' "$TMP/state"; then
	ok "a second up keeps the remembered values"
else
	bad "second up: ipt=$(cat "$TMP/sys/iptables") state=$(tr '\n' ';' < "$TMP/state")"
fi

printf '1\n' > "$TMP/sys/iptables"
printf '1\n' > "$TMP/sys/br-iptables"
if run keep && [ "$(cat "$TMP/sys/iptables")" = 0 ] && [ "$(cat "$TMP/sys/br-iptables")" = 0 ] \
   && grep -qx 'iptables=1' "$TMP/state"; then
	ok "keep sets the remembered flags back to 0"
else
	bad "keep: ipt=$(cat "$TMP/sys/iptables") br=$(cat "$TMP/sys/br-iptables")"
fi

mkdir -p "$TMP/tables"
touch "$TMP/tables/xray"
if run down && [ -f "$TMP/state" ] && [ "$(cat "$TMP/sys/iptables")" = 0 ]; then
	ok "down leaves the flags at 0 while inet xray is still present"
else
	bad "down with xray: state=$( [ -f "$TMP/state" ] && echo yes || echo no) ipt=$(cat "$TMP/sys/iptables")"
fi

rm -f "$TMP/tables/xray"
touch "$TMP/tables/aurora_hy"
if run down && [ -f "$TMP/state" ] && [ "$(cat "$TMP/sys/iptables")" = 0 ]; then
	ok "down leaves the flags at 0 while inet aurora_hy is still present"
else
	bad "down with aurora_hy: ipt=$(cat "$TMP/sys/iptables")"
fi

rm -f "$TMP/tables/aurora_hy"
if run down && [ ! -e "$TMP/state" ] && [ "$(cat "$TMP/sys/iptables")" = 1 ] \
   && [ "$(cat "$TMP/sys/ip6tables")" = 1 ] && [ "$(cat "$TMP/sys/br-iptables")" = 1 ]; then
	ok "down restores the remembered flags after both TPROXY tables are gone"
else
	bad "restore: ipt=$(cat "$TMP/sys/iptables") ip6=$(cat "$TMP/sys/ip6tables") br=$(cat "$TMP/sys/br-iptables") state=$( [ -f "$TMP/state" ] && echo yes || echo no)"
fi

if run keep && [ "$(cat "$TMP/sys/iptables")" = 1 ]; then
	ok "keep does nothing when no flags were saved"
else
	bad "keep without state: ipt=$(cat "$TMP/sys/iptables")"
fi

if [ "$fail" -eq 0 ]; then echo "All bridge netfilter tests passed."; else echo "$fail bridge netfilter test(s) failed." >&2; exit 1; fi
