#!/bin/sh
# Build the host quic-udp client and the static aarch64 musl release binary.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${1:-$ROOT/files/usr/libexec/vpn-panel/quic-udp}

if ! command -v cargo >/dev/null 2>&1; then
	echo "ERROR: cargo is required to build quic-udp" >&2
	exit 1
fi

( cd "$ROOT/quic-udp" && cargo build --release --bin quic-udp --offline 2>/dev/null || cargo build --release --bin quic-udp )

if command -v zig >/dev/null 2>&1; then
	ZIG=$(command -v zig)
elif [ -x /tmp/zig/zig ]; then
	ZIG=/tmp/zig/zig
else
	echo "ERROR: zig is required to link the aarch64 musl quic-udp client" >&2
	exit 1
fi

WRAP=$(mktemp -d)
trap 'rm -rf "$WRAP"' EXIT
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
cat > "$WRAP/aarch64-linux-musl-gcc" <<EOF
#!/bin/sh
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

rustup target add aarch64-unknown-linux-musl >/dev/null
(
	cd "$ROOT/quic-udp"
	CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="$WRAP/linker" \
	CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C link-self-contained=no" \
	CC_aarch64_unknown_linux_musl="$WRAP/aarch64-linux-musl-gcc" \
	TARGET_CC="$WRAP/aarch64-linux-musl-gcc" \
		cargo build --release --target aarch64-unknown-linux-musl --bin quic-udp
)
mkdir -p "$(dirname "$OUT")"
cp "$ROOT/quic-udp/target/aarch64-unknown-linux-musl/release/quic-udp" "$OUT"
chmod 755 "$OUT"
file "$OUT" || true
echo "Built $OUT"
