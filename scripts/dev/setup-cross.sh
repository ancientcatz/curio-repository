#!/usr/bin/env bash
# Setup cross-compilation for a target Termux arch without QEMU.
#
# Termux's clang is a universal cross-compiler: it can target any
# Android arch with --target=<triple>. The missing piece is the target
# arch's sysroot (libc headers and runtime stubs), because the
# ndk-sysroot package only ships the host arch's sysroot.
#
# This script downloads the target arch's ndk-sysroot package from the
# Termux pacman repo, extracts the arch-specific libs to a temporary
# sysroot directory, and prints the env vars the caller must export
# before running makepkg.
#
# Usage:
#   eval "$(bash scripts/dev/setup-cross.sh <target-arch>)"
#   bash ./builder/curio-builder --arch <target-arch> build <pkg>
#
# The env vars set:
#   CROSS_TARGET    clang --target triple
#   CROSS_SYSROOT   path to the extracted sysroot
#   CC, CXX         clang with --target and --sysroot
#   CFLAGS, CXXFLAGS, LDFLAGS
#   CARCH           target arch (for makepkg package naming)
#   STRIP, AR, NM, RANLIB, OBJCOPY, OBJDUMP  (llvm-prefixed)

set -euo pipefail

TARGET_ARCH="${1:?usage: setup-cross.sh <target-arch>}"
HOST_ARCH="$(uname -m)"

# Map Termux arch to uname -m if needed.
case "$HOST_ARCH" in
    x86_64)  HOST_ARCH=x86_64  ;;
    aarch64) HOST_ARCH=aarch64 ;;
esac

if [ "$TARGET_ARCH" = "$HOST_ARCH" ]; then
    echo "echo 'setup-cross: target arch equals host arch; no cross-compilation needed'" >&2
    echo "exit 0"
    exit 0
fi

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"

# Map target arch to clang target triple and NDK arch.
case "$TARGET_ARCH" in
    aarch64)
        TRIPLE="aarch64-linux-android"
        NDK_ARCH="aarch64"
        EXTRA_CFLAGS="-fPIC"
        ;;
    arm)
        TRIPLE="armv7a-linux-androideabi"
        NDK_ARCH="arm"
        EXTRA_CFLAGS="-march=armv7-a -mfpu=neon -mfloat-abi=softfp -mthumb -fPIC"
        ;;
    i686)
        TRIPLE="i686-linux-android"
        NDK_ARCH="i686"
        EXTRA_CFLAGS="-march=i686 -msse3 -mstackrealign -mfpmath=sse -fPIC"
        ;;
    x86_64)
        TRIPLE="x86_64-linux-android"
        NDK_ARCH="x86_64"
        EXTRA_CFLAGS="-fPIC"
        ;;
    *)
        echo "setup-cross: unknown arch: $TARGET_ARCH" >&2
        exit 1
        ;;
esac

# Download the target arch's ndk-sysroot package from the Termux
# pacman repo. The package name is the same; we just fetch the .pkg
# for the target arch by requesting the right repo URL.
SYSROOT_DIR="/tmp/curio-sysroot-$TARGET_ARCH"
mkdir -p "$SYSROOT_DIR"

# The Termux pacman repo serves per-arch packages at:
#   https://service.termux-pacman.dev/main/<target-arch>/ndk-sysroot-<ver>-<target-arch>.pkg.tar.xz
# We use pacman's own cache to download it, then extract just the
# arch-specific libs.
REPO_URL="https://service.termux-pacman.dev/main/$TARGET_ARCH"

# Use pacman -Sw to download the package without installing.
PKG_FILE=$(pacman -Sw --noconfirm --cachedir /tmp/pacman-cross ndk-sysroot 2>/dev/null | grep -oE '/[^ ]+\.pkg\.tar\.[a-z0-9]+' | head -1 || true)

# If pacman -Sw doesn't work cross-arch, fetch directly from the repo.
if [ -z "$PKG_FILE" ] || [ ! -f "$PKG_FILE" ]; then
    # Fetch the repo database to find the exact package filename.
    REPO_DB="/tmp/curio-cross-$TARGET_ARCH.db"
    curl -fsSL "$REPO_URL/main.db" -o "$REPO_DB" 2>/dev/null || true
    # Extract the ndk-sysroot package filename from the db.
    PKG_FILE=$(tar xOf "$REPO_DB" 2>/dev/null | grep -oE 'ndk-sysroot-[0-9][^ ]*-'"$TARGET_ARCH"'\.pkg\.tar\.[a-z0-9]+' | head -1 || true)
    if [ -n "$PKG_FILE" ]; then
        curl -fsSL "$REPO_URL/$PKG_FILE" -o "/tmp/$PKG_FILE"
        PKG_FILE="/tmp/$PKG_FILE"
    fi
fi

if [ -z "$PKG_FILE" ] || [ ! -f "$PKG_FILE" ]; then
    echo "setup-cross: could not download ndk-sysroot for $TARGET_ARCH" >&2
    echo "setup-cross: falling back to host sysroot (may not link correctly)" >&2
    # Fall back: use the host PREFIX as sysroot. Headers are mostly
    # arch-independent; arch-specific stubs will be missing.
    SYSROOT_DIR="$PREFIX"
else
    # Extract the arch-specific libs from the downloaded package.
    tar xf "$PKG_FILE" -C "$SYSROOT_DIR" --strip-components 0 2>/dev/null || true
fi

# Build the env var exports. clang finds the target arch's libs via
# --sysroot pointing at the extracted sysroot, and --target for the
# code generation target.
SYSROOT="$SYSROOT_DIR"

cat <<EOF
export CROSS_TARGET="$TRIPLE"
export CROSS_SYSROOT="$SYSROOT"
export CC="clang --target=$TRIPLE --sysroot=$SYSROOT"
export CXX="clang++ --target=$TRIPLE --sysroot=$SYSROOT"
export CFLAGS="-O2 $EXTRA_CFLAGS"
export CXXFLAGS="-O2 $EXTRA_CFLAGS"
export LDFLAGS="-fPIC"
export CARCH="$TARGET_ARCH"
export STRIP="llvm-strip"
export AR="llvm-ar"
export NM="llvm-nm"
export RANLIB="llvm-ranlib"
export OBJCOPY="llvm-objcopy"
export OBJDUMP="llvm-objdump"
echo "setup-cross: configured for $TARGET_ARCH (triple=$TRIPLE)" >&2
EOF
