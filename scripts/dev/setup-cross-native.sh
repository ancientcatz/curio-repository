#!/usr/bin/env bash
# setup-cross-native.sh: configure native cross-compilation (no QEMU).
#
# Unlike setup-cross.sh (which downloads ndk-sysroot at runtime),
# this script assumes the cross-target's sysroot is already installed
# in the Docker image (see image/Dockerfile.cross).
#
# The script does two things:
#   1. Creates stub shared libraries for missing system libs
#   2. Outputs env vars (via heredoc) for the caller to eval
#
# Usage (inside the Docker container):
#   eval "$(bash scripts/dev/setup-cross-native.sh <target-arch>)"
#   bash ./builder/curio-builder --arch <target-arch> build <pkg>

set -euo pipefail

TARGET_ARCH="${1:?usage: setup-cross-native.sh <target-arch>}"
HOST_ARCH="$(uname -m)"

case "$HOST_ARCH" in
    x86_64)  HOST_ARCH=x86_64  ;;
    aarch64) HOST_ARCH=aarch64 ;;
esac

if [ "$TARGET_ARCH" = "$HOST_ARCH" ]; then
    echo "echo 'setup-cross-native: target equals host; no cross needed'" >&2
    echo "exit 0"
    exit 0
fi

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"

case "$TARGET_ARCH" in
    aarch64)
        TRIPLE="aarch64-linux-android"
        RUST_TARGET="aarch64-linux-android"
        EXTRA_CFLAGS="-fPIC"
        ;;
    x86_64)
        TRIPLE="x86_64-linux-android"
        RUST_TARGET="x86_64-linux-android"
        EXTRA_CFLAGS="-fPIC"
        ;;
    *)
        echo "setup-cross-native: unsupported target: $TARGET_ARCH" >&2
        exit 1
        ;;
esac

# The cross sysroot is baked into the Docker image at the Termux PREFIX.
SYSROOT="${PREFIX}/cross-sysroot"

if [ ! -d "$SYSROOT" ]; then
    echo "setup-cross-native: sysroot not found at $SYSROOT" >&2
    echo "setup-cross-native: falling back to host PREFIX" >&2
    SYSROOT="$PREFIX"
fi

SYSROOT_LIB="$SYSROOT/data/data/com.termux/files/usr/lib"

# Create stub shared libraries for missing system libs.
# The Docker container only has the HOST arch's system libraries
# (/system/lib64/libc.so is x86_64). The cross-target's ndk-sysroot
# doesn't include device-specific shared libraries.
#
# We create minimal ELF stub shared libraries with the correct target
# arch header. These stubs are empty — the actual libraries will be
# provided at runtime on the target device.
echo "setup-cross-native: creating stub shared libs in $SYSROOT_LIB" >&2
ls "$SYSROOT_LIB"/crtbegin_dynamic.o >&2 2>/dev/null || echo "  WARNING: crtbegin_dynamic.o not found" >&2
for lib in libc libdl libm liblog libunwind; do
    stub="$SYSROOT_LIB/lib${lib}.so"
    if [ -f "$stub" ]; then
        echo "  $lib.so already exists ($(stat -c%s "$stub") bytes)" >&2
    else
        # Create an empty aarch64 shared library.
        # Method: compile empty C source to object, then link as .so.
        echo "" | clang --target="$TRIPLE" -c -o /tmp/empty_stub.o -x c - 2>/dev/null
        if clang --target="$TRIPLE" -shared -nostdlib -o "$stub" /tmp/empty_stub.o 2>/dev/null; then
            echo "  created $lib.so ($(stat -c%s "$stub") bytes)" >&2
        else
            echo "  FAILED to create $lib.so — trying alternative method" >&2
            # Alternative: use ld.lld directly
            if ld.lld --target="$TRIPLE" -shared -o "$stub" /tmp/empty_stub.o 2>/dev/null; then
                echo "  created $lib.so via ld.lld ($(stat -c%s "$stub") bytes)" >&2
            else
                echo "  FAILED to create $lib.so — linker will use HOST libs" >&2
            fi
        fi
        rm -f /tmp/empty_stub.o
    fi
done

# Create a clang wrapper that always uses the correct cross-compilation flags.
# This bypasses clang's default library path logic, which always finds
# HOST system libraries at /system/lib64/ even with --nostdlib.
WRAPPER="${CURIO_ROOT:-$PWD}/.cross-clang-$TARGET_ARCH.sh"
cat > "$WRAPPER" <<WRAPPER_EOF
#!/bin/sh
exec clang --target=$TRIPLE --sysroot=$SYSROOT -nostdlib -nostartfiles -L$SYSROOT_LIB "$@"
WRAPPER_EOF
chmod +x "$WRAPPER"

# Output env vars for the caller to eval.
# All variables below are expanded by this script's shell.
cat <<EOF
export CROSS_TARGET="$TRIPLE"
export CROSS_SYSROOT="$SYSROOT"
export CC="clang --target=$TRIPLE --sysroot=$SYSROOT"
export CXX="clang++ --target=$TRIPLE --sysroot=$SYSROOT"
export CFLAGS="-O2 $EXTRA_CFLAGS --sysroot=$SYSROOT -L$SYSROOT_LIB"
export CXXFLAGS="-O2 $EXTRA_CFLAGS --sysroot=$SYSROOT -L$SYSROOT_LIB"
export LDFLAGS="-fPIC --sysroot=$SYSROOT -L$SYSROOT_LIB"
export CARCH="$TARGET_ARCH"
export STRIP="llvm-strip"
export AR="llvm-ar"
export NM="llvm-nm"
export RANLIB="llvm-ranlib"
export OBJCOPY="llvm-objcopy"
export OBJDUMP="llvm-objdump"
export CARGO_BUILD_TARGET="$RUST_TARGET"
export CARGO_TARGET_$(echo "$RUST_TARGET" | tr 'a-z-' 'A-Z_')_LINKER="$WRAPPER"
export CARGO_TARGET_$(echo "$RUST_TARGET" | tr 'a-z-' 'A-Z_')_RUSTFLAGS="-C link-arg=$SYSROOT_LIB/crtbegin_dynamic.o -C link-arg=$SYSROOT_LIB/crtend_android.o"
echo "setup-cross-native: configured for $TARGET_ARCH (triple=$TRIPLE, sysroot=$SYSROOT, linker=$WRAPPER)" >&2
EOF
