#!/bin/sh
# Build the static Cardinal v2 client for GL-BE6500 (aarch64 OpenWrt musl)
# and a host binary used by the test suite.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${1:-$ROOT/files/usr/libexec/vpn-panel/cardinal-sync}
HOST_OUT=${CARDINAL_HOST_BIN:-$ROOT/cardinal/target/release/cardinal-sync}

if ! command -v cargo >/dev/null 2>&1; then
	echo "ERROR: cargo is required to build cardinal-sync" >&2
	exit 1
fi

( cd "$ROOT/cardinal" && cargo build --release --offline 2>/dev/null || cargo build --release )

# Host binary for tests.
mkdir -p "$(dirname "$HOST_OUT")"

# Cross-compile a static aarch64 musl binary for OpenWrt.
if command -v zig >/dev/null 2>&1; then
	ZIG=$(command -v zig)
elif [ -x /tmp/zig/zig ]; then
	ZIG=/tmp/zig/zig
else
	echo "ERROR: zig is required to link the aarch64 musl Cardinal client" >&2
	exit 1
fi

WRAP=$(mktemp -d)
trap 'rm -rf "$WRAP"' EXIT
cat > "$WRAP/aarch64-linux-musl-gcc" <<EOF
#!/bin/sh
# cc-rs passes --target=aarch64-unknown-linux-musl; zig wants aarch64-linux-musl.
args=""
for a in "\$@"; do
	case "\$a" in
		--target=*|-mfix-cortex-a53-843419) ;;
		*) args="\$args \$a" ;;
	esac
done
# shellcheck disable=SC2086
exec "$ZIG" cc -target aarch64-linux-musl \$args
EOF
chmod 755 "$WRAP/aarch64-linux-musl-gcc"
cat > "$WRAP/linker" <<EOF
#!/bin/sh
args=""
for a in "\$@"; do
	case "\$a" in
		-mfix-cortex-a53-843419) ;;
		*) args="\$args \$a" ;;
	esac
done
# shellcheck disable=SC2086
exec "$ZIG" cc -target aarch64-linux-musl \$args
EOF
chmod 755 "$WRAP/linker"

rustup target add aarch64-unknown-linux-musl >/dev/null
(
	cd "$ROOT/cardinal"
	CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="$WRAP/linker" \
	CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C link-self-contained=no" \
	CC_aarch64_unknown_linux_musl="$WRAP/aarch64-linux-musl-gcc" \
	TARGET_CC="$WRAP/aarch64-linux-musl-gcc" \
		cargo build --release --target aarch64-unknown-linux-musl
)
mkdir -p "$(dirname "$OUT")"
cp "$ROOT/cardinal/target/aarch64-unknown-linux-musl/release/cardinal-sync" "$OUT"
chmod 755 "$OUT"
file "$OUT" || true
echo "Built $OUT"
echo "Host binary: $HOST_OUT"
