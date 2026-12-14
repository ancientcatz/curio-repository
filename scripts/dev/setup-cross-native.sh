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
    # Native build — no cross env needed. Emit a comment so the eval
    # is a no-op rather than exiting the caller's shell.
    echo "# setup-cross-native: target equals host ($HOST_ARCH); no cross env needed"
    exit 0
fi

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"

case "$TARGET_ARCH" in
    aarch64)
        # Clang needs a VERSIONED Android triple (e.g. ...-android30)
        # because bionic's <sys/cdefs.h> errors out on unversioned
        # ones. Rust uses the unversioned form.
        TRIPLE="aarch64-linux-android30"
        RUST_TARGET="aarch64-linux-android"
        EXTRA_CFLAGS="-fPIC"
        ;;
    x86_64)
        TRIPLE="x86_64-linux-android30"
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
for lib in c dl m log unwind; do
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

# Output env vars for the caller to eval.
# All variables below are expanded by this script's shell.
#
# -nostartfiles is critical: without it, clang finds the HOST's
# crtbegin_dynamic.o at <resource_dir>/../../crtbegin_dynamic.o
# (because the resource dir is inside PREFIX/lib/clang/<ver>/).
# Those HOST crt objects are the wrong ELF machine and the linker
# rejects them. With -nostartfiles we suppress the automatic search
# and pass the cross-target's crt objects explicitly in LDFLAGS.
cat <<EOF
export CROSS_TARGET="$TRIPLE"
export CROSS_SYSROOT="$SYSROOT"
export CC="clang --target=$TRIPLE --sysroot=$SYSROOT"
export CXX="clang++ --target=$TRIPLE --sysroot=$SYSROOT"
export CFLAGS="-O2 $EXTRA_CFLAGS --sysroot=$SYSROOT -nostartfiles -L$SYSROOT_LIB"
export CXXFLAGS="-O2 $EXTRA_CFLAGS --sysroot=$SYSROOT -nostartfiles -L$SYSROOT_LIB"
export LDFLAGS="-fPIC --sysroot=$SYSROOT -nostartfiles -L$SYSROOT_LIB -Wl,--noinhibit-exec,--allow-shlib-undefined"
export CRTBEGIN="$SYSROOT_LIB/crtbegin_dynamic.o"
export CRTEND="$SYSROOT_LIB/crtend_android.o"
export CARCH="$TARGET_ARCH"
export STRIP="llvm-strip"
export AR="llvm-ar"
export NM="llvm-nm"
export RANLIB="llvm-ranlib"
export OBJCOPY="llvm-objcopy"
export OBJDUMP="llvm-objdump"
export CARGO_BUILD_TARGET="$RUST_TARGET"
export CARGO_TARGET_$(echo "$RUST_TARGET" | tr 'a-z-' 'A-Z_')_LINKER="clang"
export CARGO_TARGET_$(echo "$RUST_TARGET" | tr 'a-z-' 'A-Z_')_RUSTFLAGS="-C link-arg=--target=$TRIPLE -C link-arg=--sysroot=$SYSROOT -C link-arg=-nostartfiles -C link-arg=-Wl,--noinhibit-exec,--allow-shlib-undefined -C link-arg=-L$SYSROOT_LIB -C link-arg=$SYSROOT_LIB/crtbegin_dynamic.o -C link-arg=$SYSROOT_LIB/crtend_android.o"
echo "setup-cross-native: configured for $TARGET_ARCH (clang_triple=$TRIPLE, rust_target=$RUST_TARGET, sysroot=$SYSROOT)" >&2
EOF
