#!/usr/bin/env bash
# setup-cross-native.sh: configure native cross-compilation (no QEMU).
#
# Unlike setup-cross.sh (which downloads ndk-sysroot at runtime),
# this script assumes the cross-target's sysroot is already installed
# at /opt/cross-sysroot (baked into the Docker image).
#
# The script exports env vars that makepkg and cargo will pick up:
#   For C/C++:  CC, CXX, CFLAGS, CXXFLAGS, LDFLAGS, --target, --sysroot
#   For Rust:   CARGO_TARGET_<triple>_LINKER, CARGO_BUILD_TARGET
#   General:    CARCH, STRIP, AR, NM, RANLIB, OBJCOPY, OBJDUMP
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
# Using $PREFIX/cross-sysroot instead of /opt/cross-sysroot because /opt
# may not persist across Docker layers in the Termux container.
SYSROOT="${PREFIX:-/data/data/com.termux/files/usr}/cross-sysroot"

if [ ! -d "$SYSROOT" ]; then
    echo "setup-cross-native: sysroot not found at $SYSROOT" >&2
    echo "setup-cross-native: falling back to host PREFIX" >&2
    SYSROOT="$PREFIX"
fi

# The sysroot's libs are at $SYSROOT/data/data/com.termux/files/usr/lib
# because the ndk-sysroot package uses Termux's PREFIX-relative paths.
SYSROOT_LIB="$SYSROOT/data/data/com.termux/files/usr/lib"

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

# Rust cross-compilation: tell cargo the target and linker.
#
# The fundamental problem: the Docker container only has the HOST arch's
# Android system libraries (/system/lib64/libc.so etc). The cross-target's
# ndk-sysroot doesn't include these — they're device-specific.
#
# Solution: create minimal aarch64 ELF stub shared libraries for the
# missing system libs (libc, libdl, libm, liblog, libunwind). These
# stubs have the correct ELF header so the linker accepts them as
# compatible with aarch64. They're empty — the actual libraries will
# be provided at runtime on the target device.
for lib in libc libdl libm liblog libunwind; do
    if [ ! -f "$SYSROOT_LIB/lib${lib}.so" ]; then
        clang --target=$TRIPLE -shared -nostdlib \
            -o "$SYSROOT_LIB/lib${lib}.so" -x c /dev/null 2>/dev/null || true
    fi
done

export CARGO_BUILD_TARGET="$RUST_TARGET"
export CARGO_TARGET_$(echo "$RUST_TARGET" | tr 'a-z-' 'A-Z_')_LINKER="clang"
export CARGO_TARGET_$(echo "$RUST_TARGET" | tr 'a-z-' 'A-Z_')_RUSTFLAGS="-C link-arg=--target=$TRIPLE -C link-arg=--sysroot=$SYSROOT -C link-arg=-nostartfiles -C link-arg=-L$SYSROOT_LIB -C link-arg=$SYSROOT_LIB/crtbegin_dynamic.o -C link-arg=$SYSROOT_LIB/crtend_android.o"

echo "setup-cross-native: configured for $TARGET_ARCH (triple=$TRIPLE, sysroot=$SYSROOT)" >&2
EOF
