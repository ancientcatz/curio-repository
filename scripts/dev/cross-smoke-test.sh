#!/usr/bin/env bash
# cross-smoke-test.sh: compile a small C program for the given target
# arch and verify the resulting ELF machine type.
#
# This directly tests the native cross-compilation infrastructure
# (clang --target, --sysroot, stub libs) without involving makepkg
# or any PKGBUILD. It is the fastest way to verify that the Docker
# image can produce binaries for the opposite arch.
#
# Usage (inside the Docker container, from the repo root):
#   bash scripts/dev/cross-smoke-test.sh <target-arch>
#
# target-arch is one of: x86_64, aarch64
#
# Exit codes:
#   0 — binary compiled and ELF machine matches target
#   1 — ELF machine mismatch
#   2 — usage error

set -euo pipefail

TARGET_ARCH="${1:?usage: cross-smoke-test.sh <target-arch> (x86_64 or aarch64)}"
case "$TARGET_ARCH" in
    x86_64|aarch64) ;;
    *) echo "cross-smoke-test: unsupported target: $TARGET_ARCH" >&2; exit 2 ;;
esac

HOST_ARCH="$(uname -m)"

echo "=== cross-smoke-test: host=$HOST_ARCH target=$TARGET_ARCH ==="

# Apply cross-compilation env vars when target differs from host.
# For native builds (target == host) this is a no-op comment.
eval "$(bash scripts/dev/setup-cross-native.sh "$TARGET_ARCH")"

# Defaults for native builds (setup-cross-native.sh sets these for cross).
CC="${CC:-clang}"
CFLAGS="${CFLAGS:--O2 -fPIC}"
CXX="${CXX:-clang++}"
LDFLAGS="${LDFLAGS:-}"
CRTBEGIN="${CRTBEGIN:-}"
CRTEND="${CRTEND:-}"

# Write a minimal C program that uses libc (printf) so the linker
# has to resolve a real symbol. This catches stub-lib problems.
SRC="$(mktemp -t cross-smoke.XXXXXX.c)"
BIN="$(mktemp -t cross-smoke.XXXXXX.bin)"
trap 'rm -f "$SRC" "$BIN"' EXIT

cat > "$SRC" <<'EOF'
#include <stdio.h>
int main(void) {
    printf("hello from cross-smoke-test\n");
    return 0;
}
EOF

echo "--- compiling $SRC with: $CC $CFLAGS ${CRTBEGIN:-} $LDFLAGS ---"
if ! $CC $CFLAGS ${CRTBEGIN:-} -o "$BIN" "$SRC" ${CRTEND:-} $LDFLAGS; then
    echo "FAIL: compilation failed" >&2
    exit 1
fi

echo "--- binary produced: $(stat -c%s "$BIN") bytes ---"
file "$BIN" || true

# Extract ELF machine (last field of the "Machine:" line, lowercased).
ELF_MACHINE="$(readelf -h "$BIN" | awk '/Machine:/ {print tolower($NF)}')"
echo "--- ELF Machine: $ELF_MACHINE ---"

# readelf reports "x86-64" for x86_64 and "aarch64" for aarch64.
case "$TARGET_ARCH:$ELF_MACHINE" in
    x86_64:x86-64)     echo "PASS: x86_64 binary on $HOST_ARCH host" ;;
    aarch64:aarch64)   echo "PASS: aarch64 binary on $HOST_ARCH host" ;;
    *)
        echo "FAIL: expected $TARGET_ARCH, got $ELF_MACHINE" >&2
        exit 1
        ;;
esac
