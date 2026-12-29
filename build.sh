#!/bin/sh
# Rebuild the OpenWrt .ipk and the opkg feed index under feed/all/.
# Requires GNU tar and gzip. Reproducible: fixed mtime, owner root:root, gzip -n.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PKG=$(sed -n 's/^Package: //p' "$ROOT/control/control" | head -1)
VER=$(sed -n 's/^Version: //p' "$ROOT/control/control" | head -1)
ARCH=$(sed -n 's/^Architecture: //p' "$ROOT/control/control" | head -1)
IPK_NAME="${PKG}_${VER}_${ARCH}.ipk"
FEED="$ROOT/feed/all"
STAGING=$(mktemp -d)
trap 'rm -rf "$STAGING"' EXIT

# Fixed timestamp so Packages SHA256sum stays stable across rebuilds.
SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-1794268800} # 2026-11-10 00:00:00 UTC
export LC_ALL=C
TAR="tar --format=gnu --sort=name --owner=0 --group=0 --numeric-owner --mtime=@${SOURCE_DATE_EPOCH}"

# --- data.tar.gz ---
DATA="$STAGING/data"
mkdir -p "$DATA"
# Copy tree, then re-apply permissions so a checkout without the exec bit
# (e.g. on some CI runners) still produces a correct package.
cp -a "$ROOT/files/." "$DATA/"
chmod 644 "$DATA/www-vpn-panel/index.html" \
          "$DATA/etc/xray/gen.uc" \
          "$DATA/etc/xray/hy2.uc"
chmod 644 "$DATA/usr/libexec/vpn-panel/autoupdate-lib.sh" \
          "$DATA/usr/libexec/vpn-panel/install-lib.sh"
chmod 755 "$DATA/www-vpn-panel/cgi-bin/vpn" \
          "$DATA/etc/panel/vpn.sh" \
          "$DATA/etc/xray/tproxy.sh" \
          "$DATA/etc/init.d/xray-client" \
          "$DATA/etc/init.d/hysteria-client" \
          "$DATA/etc/init.d/naive-client" \
          "$DATA/etc/init.d/wireguard-client" \
          "$DATA/etc/init.d/wg-quic" \
          "$DATA/etc/init.d/openconnect-client" \
          "$DATA/etc/init.d/aurora-steer" \
          "$DATA/etc/init.d/vpn-sync-client" \
          "$DATA/usr/libexec/vpn-panel/aurora-split.sh" \
          "$DATA/usr/libexec/vpn-panel/aurora-geoip.sh" \
          "$DATA/usr/libexec/vpn-panel/client-update.sh" \
          "$DATA/usr/libexec/vpn-panel/install-naive.sh" \
          "$DATA/usr/libexec/vpn-panel/install-client.sh" \
          "$DATA/usr/libexec/vpn-panel/oc-run.sh" \
          "$DATA/usr/libexec/vpn-panel/oc-dns.sh" \
          "$DATA/usr/libexec/vpn-panel/bridge-nf.sh" \
          "$DATA/usr/libexec/vpn-panel/vpnc-script" \
          "$DATA/usr/libexec/vpn-panel/autoupdate-run.sh" \
          "$DATA/usr/libexec/vpn-panel/vps-sync.sh" \
          "$DATA/usr/libexec/vpn-panel/xray-outbound-migrate.sh"
if [ -f "$DATA/usr/libexec/vpn-panel/cardinal-sync" ]; then
  chmod 755 "$DATA/usr/libexec/vpn-panel/cardinal-sync"
fi
if [ -f "$DATA/usr/libexec/vpn-panel/quic-udp" ]; then
  chmod 755 "$DATA/usr/libexec/vpn-panel/quic-udp"
fi
# Official aarch64 client binaries are fetched into a gitignored cache and
# packed at their runtime paths. They are not stored in git.
"$ROOT/tools/fetch-clients.sh" "$DATA"
chmod 755 "$DATA/usr/bin/xray" "$DATA/usr/bin/hysteria" "$DATA/usr/bin/naive"
chmod 644 "$DATA/usr/share/xray/geoip.dat" "$DATA/usr/share/xray/geosite.dat"

# Syntax-check shipped shell scripts (POSIX sh).
for s in \
  "$DATA/www-vpn-panel/cgi-bin/vpn" \
  "$DATA/etc/panel/vpn.sh" \
  "$DATA/etc/xray/tproxy.sh" \
  "$DATA/etc/init.d/xray-client" \
  "$DATA/etc/init.d/hysteria-client" \
  "$DATA/etc/init.d/naive-client" \
  "$DATA/etc/init.d/wireguard-client" \
  "$DATA/etc/init.d/wg-quic" \
  "$DATA/etc/init.d/openconnect-client" \
  "$DATA/etc/init.d/aurora-steer" \
  "$DATA/etc/init.d/vpn-sync-client" \
  "$DATA/usr/libexec/vpn-panel/aurora-split.sh" \
  "$DATA/usr/libexec/vpn-panel/aurora-geoip.sh" \
  "$DATA/usr/libexec/vpn-panel/client-update.sh" \
  "$DATA/usr/libexec/vpn-panel/install-naive.sh" \
  "$DATA/usr/libexec/vpn-panel/oc-run.sh" \
  "$DATA/usr/libexec/vpn-panel/oc-dns.sh" \
  "$DATA/usr/libexec/vpn-panel/bridge-nf.sh" \
  "$DATA/etc/vpnc/post-connect.d/aurora-openconnect-dns" \
  "$DATA/etc/vpnc/reconnect.d/aurora-openconnect-dns" \
  "$DATA/etc/vpnc/disconnect.d/aurora-openconnect-dns" \
  "$DATA/usr/libexec/vpn-panel/vpnc-script" \
  "$DATA/usr/libexec/vpn-panel/autoupdate-run.sh" \
  "$DATA/usr/libexec/vpn-panel/autoupdate-lib.sh" \
  "$DATA/usr/libexec/vpn-panel/install-client.sh" \
  "$DATA/usr/libexec/vpn-panel/install-lib.sh" \
  "$DATA/usr/libexec/vpn-panel/vps-sync.sh" \
  "$DATA/usr/libexec/vpn-panel/xray-outbound-migrate.sh" \
  "$ROOT/control/postinst" "$ROOT/control/prerm" "$ROOT/control/postrm" \
  "$ROOT/build.sh" "$ROOT/tools/vercmp.sh" "$ROOT/tools/mkfeed.sh" "$ROOT/tools/fetch-clients.sh"
do
  sh -n "$s" || { echo "ERROR: sh -n failed for $s" >&2; exit 1; }
done

# Fail if we accidentally staged user-state files.

for f in \
  etc/xray/link.txt etc/xray/config.json etc/xray/hy2.txt \
  etc/xray/naive.txt etc/xray/wg.conf etc/xray/wg.json \
  etc/xray/socks.json etc/xray/http.json \
  etc/xray/server_ip etc/xray/mode etc/xray/proto \
  etc/xray/httpd.conf etc/hysteria/client.yaml \
  etc/naive/config.json etc/openconnect/config.json etc/openconnect/server_ip \
  etc/panel/vps-sync.conf
do
  if [ -e "$DATA/$f" ]; then
    echo "ERROR: refusing to ship user-state file $f" >&2
    exit 1
  fi
done
if [ -d "$DATA/etc/xray/autoupdate" ]; then
  echo "ERROR: refusing to ship user autoupdate state under etc/xray/autoupdate" >&2
  exit 1
fi
# Installed-Size is unpacked payload size in KiB (1024-byte).
UNPACKED=$(find "$DATA" -type f -exec stat -c %s {} + | awk '{s+=$1} END {print s+0}')
INSTALLED_SIZE=$(( (UNPACKED + 1023) / 1024 ))

( cd "$DATA" && $TAR -cf - . | gzip -n > "$STAGING/data.tar.gz" )

# --- control.tar.gz ---
CTRL="$STAGING/control"
mkdir -p "$CTRL"
# Inject Installed-Size after Architecture (OpenWrt convention).
awk -v size="$INSTALLED_SIZE" '
  { print }
  /^Architecture:/ { print "Installed-Size: " size }
' "$ROOT/control/control" > "$CTRL/control"
# Fill the file list used by the opkg ownership self-heal in postinst
# (regular files of the package, absolute paths).
FILES=$(cd "$DATA" && find . -type f | sed 's#^\.##' | LC_ALL=C sort | tr '\n' ' ')
sed "s#@FILES@#${FILES}#" "$ROOT/control/postinst" > "$CTRL/postinst"
sh -n "$CTRL/postinst" || { echo "ERROR: generated postinst has a syntax error" >&2; exit 1; }
cp "$ROOT/control/prerm" "$CTRL/prerm"
cp "$ROOT/control/postrm" "$CTRL/postrm"
chmod 755 "$CTRL/postinst" "$CTRL/prerm" "$CTRL/postrm"
# No conffiles: package does not ship user state.

( cd "$CTRL" && $TAR -cf - ./control ./postinst ./prerm ./postrm | gzip -n > "$STAGING/control.tar.gz" )

# --- outer ipk (gzip-compressed tar, OpenWrt 23.05) ---
printf '2.0\n' > "$STAGING/debian-binary"
( cd "$STAGING" && $TAR -cf - ./debian-binary ./control.tar.gz ./data.tar.gz | gzip -n > "$STAGING/$IPK_NAME" )

mkdir -p "$FEED"
rm -f "$FEED"/*.ipk
cp "$STAGING/$IPK_NAME" "$FEED/$IPK_NAME"
SIZE=$(stat -c %s "$FEED/$IPK_NAME")
SHA256=$(sha256sum "$FEED/$IPK_NAME" | awk '{print $1}')

# --- Packages / Packages.gz ---
# Filename is relative to the feed directory.
{
  cat "$CTRL/control"
  echo "Filename: $IPK_NAME"
  echo "Size: $SIZE"
  echo "SHA256sum: $SHA256"
  echo
} > "$FEED/Packages"
gzip -n -c "$FEED/Packages" > "$FEED/Packages.gz"

# --- verify by extracting back ---
VERIFY="$STAGING/verify"
mkdir -p "$VERIFY/outer" "$VERIFY/ctrl" "$VERIFY/data"
# Outer archive must be a gzip tar whose first three members are, in order,
# ./debian-binary ./control.tar.gz ./data.tar.gz (what OpenWrt opkg expects).
ORDER=$(gzip -dc "$FEED/$IPK_NAME" | tar -tf - | tr '\n' ' ')
[ "$ORDER" = "./debian-binary ./control.tar.gz ./data.tar.gz " ] || { echo "ERROR: bad ipk member order: $ORDER" >&2; exit 1; }
gzip -dc "$FEED/$IPK_NAME" | tar -C "$VERIFY/outer" -xf -
printf '2.0\n' > "$STAGING/expected-debian-binary"
cmp "$STAGING/expected-debian-binary" "$VERIFY/outer/debian-binary"
gzip -dc "$VERIFY/outer/control.tar.gz" | tar -C "$VERIFY/ctrl" -xf -
gzip -dc "$VERIFY/outer/data.tar.gz" | tar -C "$VERIFY/data" -xf -

# Check required data paths and modes.
# Syntax-check every shipped shell script before packing is enough
# on the host; also verify modes after extract.
test -x "$VERIFY/data/www-vpn-panel/cgi-bin/vpn"
test -x "$VERIFY/data/etc/panel/vpn.sh"
if [ -e "$VERIFY/data/etc/xray/vless.sh" ]; then echo "ERROR: package still ships etc/xray/vless.sh" >&2; exit 1; fi
test -x "$VERIFY/data/etc/xray/tproxy.sh"
test -x "$VERIFY/data/etc/init.d/xray-client"
test -x "$VERIFY/data/etc/init.d/hysteria-client"
test -x "$VERIFY/data/etc/init.d/naive-client"
test -x "$VERIFY/data/etc/init.d/wireguard-client"
test -x "$VERIFY/data/etc/init.d/wg-quic"
test -x "$VERIFY/data/etc/init.d/aurora-steer"
test -x "$VERIFY/data/etc/init.d/vpn-sync-client"
test -x "$VERIFY/data/usr/libexec/vpn-panel/vps-sync.sh"
test -x "$VERIFY/data/usr/libexec/vpn-panel/cardinal-sync"
test -x "$VERIFY/data/usr/libexec/vpn-panel/vpnc-script"
test -f "$VERIFY/data/usr/libexec/vpn-panel/vpnc-script.upstream"
if [ -e "$VERIFY/data/usr/libexec/vpn-panel/oc-script.sh" ]; then
  echo "ERROR: oc-script.sh must not be shipped; OpenConnect uses the bundled vpnc-script" >&2
  exit 1
fi
test -x "$VERIFY/data/usr/libexec/vpn-panel/aurora-split.sh"
test -x "$VERIFY/data/usr/libexec/vpn-panel/bridge-nf.sh"
test -x "$VERIFY/data/usr/libexec/vpn-panel/aurora-geoip.sh"
test -x "$VERIFY/data/usr/libexec/vpn-panel/client-update.sh"
test -x "$VERIFY/data/usr/libexec/vpn-panel/install-naive.sh"
test -x "$VERIFY/data/usr/libexec/vpn-panel/autoupdate-run.sh"
test -x "$VERIFY/data/usr/libexec/vpn-panel/install-client.sh"
test -f "$VERIFY/data/usr/libexec/vpn-panel/install-lib.sh"
test -f "$VERIFY/data/usr/libexec/vpn-panel/autoupdate-lib.sh"
if [ -e "$VERIFY/data/usr/libexec/vpn-panel/autoupdate-server" ]; then
  echo "ERROR: autoupdate-server must not be shipped (server source removed)" >&2
  exit 1
fi
test -f "$VERIFY/data/www-vpn-panel/index.html"
test -f "$VERIFY/data/etc/xray/gen.uc"
test -f "$VERIFY/data/etc/xray/hy2.uc"
# Bundled official aarch64 clients must be present, executable, and ARM aarch64.
for b in usr/bin/xray usr/bin/hysteria usr/bin/naive usr/libexec/vpn-panel/cardinal-sync; do
  test -x "$VERIFY/data/$b" || { echo "ERROR: missing executable $b" >&2; exit 1; }
  python3 - "$VERIFY/data/$b" <<'PY' || { echo "ERROR: $b is not an aarch64 ELF binary" >&2; exit 1; }
import sys
b=open(sys.argv[1],"rb").read(20)
ok=len(b)>=20 and b[:4]==b"\x7fELF" and b[4]==2 and b[5]==1 and b[18]==183 and b[19]==0
sys.exit(0 if ok else 1)
PY
done
test -s "$VERIFY/data/usr/share/xray/geoip.dat"
test -s "$VERIFY/data/usr/share/xray/geosite.dat"
if find "$VERIFY/data" -name dnsproxy | grep -q .; then
  echo "ERROR: dnsproxy must not be packed; the router already provides it" >&2
  exit 1
fi
test -x "$VERIFY/ctrl/postinst"
test -x "$VERIFY/ctrl/prerm"
test -x "$VERIFY/ctrl/postrm"
grep -q "^Package: $PKG$" "$VERIFY/ctrl/control"
grep -q "^Version: $VER$" "$VERIFY/ctrl/control"
grep -q "^Architecture: all$" "$VERIFY/ctrl/control"
# Owner must be root (uid 0). GNU tar --numeric-owner stored that.
UID0=$(tar -tzvf "$VERIFY/outer/data.tar.gz" | awk '{print $2}' | head -1)
# Field 2 is typically "0/0" or "root/root" depending on tar.
case "$UID0" in
  0/0|root/root|0/root|root/0) ;;
  *)
    echo "ERROR: data.tar.gz members are not root:root (got: $UID0)" >&2
    exit 1
    ;;
esac

if [ -x "$ROOT/tests/autoupdate.sh" ]; then
  "$ROOT/tests/autoupdate.sh" || { echo "ERROR: autoupdate tests failed" >&2; exit 1; }
fi

if [ -x "$ROOT/tests/version-order.sh" ]; then
  "$ROOT/tests/version-order.sh" || { echo "ERROR: version tests failed" >&2; exit 1; }
fi

if [ -x "$ROOT/tests/split.sh" ]; then
  "$ROOT/tests/split.sh" || { echo "ERROR: split tests failed" >&2; exit 1; }
fi

if [ -x "$ROOT/tests/install-client.sh" ]; then
  "$ROOT/tests/install-client.sh" || { echo "ERROR: install-client tests failed" >&2; exit 1; }
fi

if [ -x "$ROOT/tests/naive-fields.sh" ]; then
  "$ROOT/tests/naive-fields.sh" || { echo "ERROR: naive fields tests failed" >&2; exit 1; }
fi
if [ -x "$ROOT/tests/panel-ui.sh" ]; then
  "$ROOT/tests/panel-ui.sh" || { echo "ERROR: panel UI tests failed" >&2; exit 1; }
fi
if [ -x "$ROOT/tests/openconnect.sh" ]; then
  VPN_PANEL_IN_BUILD=1 "$ROOT/tests/openconnect.sh" || { echo "ERROR: OpenConnect tests failed" >&2; exit 1; }
fi
if [ -x "$ROOT/tests/vps-sync.sh" ]; then
  "$ROOT/tests/vps-sync.sh" || { echo "ERROR: VPS sync tests failed" >&2; exit 1; }
fi
if [ -x "$ROOT/tests/cardinal-v2.sh" ]; then
  "$ROOT/tests/cardinal-v2.sh" || { echo "ERROR: Cardinal v2 tests failed" >&2; exit 1; }
fi
if [ -x "$ROOT/tests/xray-vless.sh" ]; then
  "$ROOT/tests/xray-vless.sh" || { echo "ERROR: Xray VLESS tests failed" >&2; exit 1; }
fi
if [ -x "$ROOT/tests/wg-quic.sh" ]; then
  "$ROOT/tests/wg-quic.sh" || { echo "ERROR: WireGuard QUIC tests failed" >&2; exit 1; }
fi
if [ -x "$ROOT/tests/proto-switch-dns.sh" ]; then
  "$ROOT/tests/proto-switch-dns.sh" || { echo "ERROR: protocol switch DNS tests failed" >&2; exit 1; }
fi

echo "Built $FEED/$IPK_NAME"
echo "Size: $SIZE"
echo "SHA256sum: $SHA256"
echo "Installed-Size: $INSTALLED_SIZE KiB"
echo "Verified: extracted ipk, control, and data look correct."
