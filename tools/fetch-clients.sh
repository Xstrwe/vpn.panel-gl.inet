#!/bin/sh
# Fetch official aarch64 VPN client builds into a staging directory.
# Downloads are checked against the publisher checksum or GitHub asset digest.
# Usage: tools/fetch-clients.sh <destdir>
#   destdir/usr/bin/xray
#   destdir/usr/share/xray/geoip.dat
#   destdir/usr/share/xray/geosite.dat
#   destdir/usr/bin/hysteria
#   destdir/usr/bin/naive
#   destdir/usr/sbin/dnsproxy
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DEST=${1:-}
[ -n "$DEST" ] || { echo "usage: $0 <destdir>" >&2; exit 1; }

# Pinned official releases. Checksums are re-read from the publisher on every fetch.
XRAY_TAG=v26.12.22
XRAY_ASSET=Xray-linux-arm64-v8a.zip
HY2_TAG=app/v2.14.1
HY2_ASSET=hysteria-linux-arm64
NAIVE_TAG=v154.0.8037.49-5
NAIVE_ASSET=naiveproxy-v154.0.8037.49-5-openwrt-aarch64_cortex-a53-static.tar.xz
DP_TAG=v0.87.1
DP_ASSET=dnsproxy-linux-arm64-v0.87.1.tar.gz

CACHE=${CLIENT_CACHE:-$ROOT/build/clients-cache}
mkdir -p "$CACHE" "$DEST/usr/bin" "$DEST/usr/sbin" "$DEST/usr/share/xray"

need() {
	command -v "$1" >/dev/null 2>&1 || { echo "ERROR: $1 is required to fetch client binaries" >&2; exit 1; }
}
need curl
need sha256sum
need unzip
need tar
need xz

fetch() { # url out
	_url=$1
	_out=$2
	if [ -s "$_out" ]; then
		return 0
	fi
	curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 300 -o "$_out.part" "$_url"
	mv "$_out.part" "$_out"
}

sha_ok() { # file expected
	[ -n "$2" ] && [ "$(sha256sum "$1" | awk '{print $1}')" = "$2" ]
}

gh_digest() { # repo tag asset -> sha256
	curl -fsSL "https://api.github.com/repos/$1/releases/tags/$2" \
		| awk -v n="$3" '
			$0 ~ "\"name\": \"" n "\"" { hit=1 }
			hit && $0 ~ "\"digest\": \"sha256:" {
				sub(/.*sha256:/, "")
				sub(/".*/, "")
				print
				exit
			}
		'
}

elf_aarch64() { # file
	# ELF64 little-endian, e_machine = 183 (EM_AARCH64)
	python3 - "$1" <<'PY'
import sys
p=sys.argv[1]
b=open(p,"rb").read(20)
ok=len(b)>=20 and b[:4]==b"\x7fELF" and b[4]==2 and b[5]==1 and b[18]==183 and b[19]==0
sys.exit(0 if ok else 1)
PY
}

# --- Xray ---
XURL="https://github.com/XTLS/Xray-core/releases/download/${XRAY_TAG}/${XRAY_ASSET}"
fetch "$XURL" "$CACHE/$XRAY_ASSET"
fetch "$XURL.dgst" "$CACHE/$XRAY_ASSET.dgst"
XSHA=$(sed -n 's/^SHA2-256= *//p' "$CACHE/$XRAY_ASSET.dgst" | head -1)
sha_ok "$CACHE/$XRAY_ASSET" "$XSHA" || { echo "ERROR: Xray checksum mismatch" >&2; exit 1; }
rm -rf "$CACHE/xray"
mkdir -p "$CACHE/xray"
unzip -o -q "$CACHE/$XRAY_ASSET" xray geoip.dat geosite.dat -d "$CACHE/xray"
[ -s "$CACHE/xray/xray" ] && [ -s "$CACHE/xray/geoip.dat" ] && [ -s "$CACHE/xray/geosite.dat" ] \
	|| { echo "ERROR: Xray archive is missing xray, geoip.dat or geosite.dat" >&2; exit 1; }
elf_aarch64 "$CACHE/xray/xray" || { echo "ERROR: xray is not an aarch64 ELF binary" >&2; exit 1; }
cp "$CACHE/xray/xray" "$DEST/usr/bin/xray"
cp "$CACHE/xray/geoip.dat" "$DEST/usr/share/xray/geoip.dat"
cp "$CACHE/xray/geosite.dat" "$DEST/usr/share/xray/geosite.dat"
chmod 755 "$DEST/usr/bin/xray"
chmod 644 "$DEST/usr/share/xray/geoip.dat" "$DEST/usr/share/xray/geosite.dat"

# --- Hysteria 2 ---
# Tag contains a slash; GitHub download URLs keep it as app/v2.14.1.
HURL="https://github.com/apernet/hysteria/releases/download/${HY2_TAG}/${HY2_ASSET}"
fetch "$HURL" "$CACHE/$HY2_ASSET"
fetch "https://github.com/apernet/hysteria/releases/download/${HY2_TAG}/hashes.txt" "$CACHE/hysteria-hashes.txt"
HSHA=$(awk -v f="build/$HY2_ASSET" '$2==f {print $1}' "$CACHE/hysteria-hashes.txt" | head -1)
[ -n "$HSHA" ] || HSHA=$(awk -v f="$HY2_ASSET" '$2==f {print $1}' "$CACHE/hysteria-hashes.txt" | head -1)
sha_ok "$CACHE/$HY2_ASSET" "$HSHA" || { echo "ERROR: Hysteria checksum mismatch" >&2; exit 1; }
elf_aarch64 "$CACHE/$HY2_ASSET" || { echo "ERROR: hysteria is not an aarch64 ELF binary" >&2; exit 1; }
cp "$CACHE/$HY2_ASSET" "$DEST/usr/bin/hysteria"
chmod 755 "$DEST/usr/bin/hysteria"

# --- NaiveProxy ---
NURL="https://github.com/klzgrad/naiveproxy/releases/download/${NAIVE_TAG}/${NAIVE_ASSET}"
fetch "$NURL" "$CACHE/$NAIVE_ASSET"
NSHA=$(gh_digest klzgrad/naiveproxy "$NAIVE_TAG" "$NAIVE_ASSET")
sha_ok "$CACHE/$NAIVE_ASSET" "$NSHA" || { echo "ERROR: NaiveProxy checksum mismatch" >&2; exit 1; }
rm -rf "$CACHE/naive"
mkdir -p "$CACHE/naive"
tar -xJf "$CACHE/$NAIVE_ASSET" -C "$CACHE/naive"
NB=$(find "$CACHE/naive" -type f -name naive | head -1)
[ -n "$NB" ] && [ -s "$NB" ] || { echo "ERROR: NaiveProxy archive has no naive binary" >&2; exit 1; }
elf_aarch64 "$NB" || { echo "ERROR: naive is not an aarch64 ELF binary" >&2; exit 1; }
cp "$NB" "$DEST/usr/bin/naive"
chmod 755 "$DEST/usr/bin/naive"

# --- dnsproxy ---
DURL="https://github.com/AdguardTeam/dnsproxy/releases/download/${DP_TAG}/${DP_ASSET}"
fetch "$DURL" "$CACHE/$DP_ASSET"
DSHA=$(gh_digest AdguardTeam/dnsproxy "$DP_TAG" "$DP_ASSET")
if [ -z "$DSHA" ]; then
	fetch "https://github.com/AdguardTeam/dnsproxy/releases/download/${DP_TAG}/checksums.txt" "$CACHE/dnsproxy-checksums.txt"
	DSHA=$(awk -v f="$DP_ASSET" '$2==f || $2=="*" f {print $1}' "$CACHE/dnsproxy-checksums.txt" | head -1)
fi
sha_ok "$CACHE/$DP_ASSET" "$DSHA" || { echo "ERROR: dnsproxy checksum mismatch" >&2; exit 1; }
rm -rf "$CACHE/dnsproxy"
mkdir -p "$CACHE/dnsproxy"
tar -xzf "$CACHE/$DP_ASSET" -C "$CACHE/dnsproxy"
DPB=$(find "$CACHE/dnsproxy" -type f -name dnsproxy | head -1)
[ -n "$DPB" ] && [ -s "$DPB" ] || { echo "ERROR: dnsproxy archive has no dnsproxy binary" >&2; exit 1; }
elf_aarch64 "$DPB" || { echo "ERROR: dnsproxy is not an aarch64 ELF binary" >&2; exit 1; }
cp "$DPB" "$DEST/usr/sbin/dnsproxy"
chmod 755 "$DEST/usr/sbin/dnsproxy"

# Record the verified versions next to the cache, not in git.
cat > "$CACHE/VERSIONS" <<EOF
xray $XRAY_TAG $XSHA
hysteria $HY2_TAG $HSHA
naive $NAIVE_TAG $NSHA
dnsproxy $DP_TAG $DSHA
EOF

echo "Fetched verified aarch64 clients into $DEST"
cat "$CACHE/VERSIONS"
