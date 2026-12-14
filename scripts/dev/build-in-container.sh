#!/usr/bin/env bash
# Inside-container entry point for the build workflow.
# Invoked by .github/workflows/packages.yml as:
#   docker run ... ghcr.io/ancientcatz/curio-builder:latest \
#     bash scripts/dev/build-in-container.sh <arch> <build-cmd...>
#
# Supports both native builds (ARCH == HOST_ARCH) and native cross-
# compilation (ARCH != HOST_ARCH) without QEMU. When cross-compiling,
# the cross-target's sysroot and Rust std lib are already installed
# in the Docker image (see image/Dockerfile.cross).

set -euo pipefail

ARCH="${1:-}"
shift || true
BUILD_CMD=("$@")

if [ -z "$ARCH" ]; then
    echo "build-in-container.sh: missing ARCH argument" >&2
    exit 2
fi

HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
    x86_64)  HOST_ARCH=x86_64  ;;
    aarch64) HOST_ARCH=aarch64 ;;
esac

# --- GPG key handling ---
#
# Packages are built WITHOUT --sign (signing happens in the merge job
# with gpg --detach-sign). The private key is not needed during build.
# Only the public key (/tmp/curio.pub.asc) is needed for the integration
# test step (test-in-container.sh imports it for pacman-key --add).

GPG_KEY_ID="${CURIO_GPG_KEY_ID:-}"

# --- Cross-compilation setup ---
#
# When ARCH != HOST_ARCH, we use native cross-compilation:
#   - C/C++: clang --target=<triple> --sysroot=/opt/cross-sysroot
#   - Rust:  cargo build --target=<triple> with linker config
#
# The cross sysroot and Rust std lib are baked into the Docker image.
# No QEMU, no runtime downloads.

if [ "$ARCH" != "$HOST_ARCH" ]; then
    echo "=== native cross-compilation: host=$HOST_ARCH target=$ARCH ==="
    if [ -f scripts/dev/setup-cross-native.sh ]; then
        eval "$(bash scripts/dev/setup-cross-native.sh "$ARCH")"
    elif [ -f scripts/dev/setup-cross.sh ]; then
        echo "WARNING: setup-cross-native.sh not found, falling back to setup-cross.sh" >&2
        eval "$(bash scripts/dev/setup-cross.sh "$ARCH")"
    fi
fi

# --- Build ---

if [ "${#BUILD_CMD[@]}" -gt 0 ]; then
    bash ./builder/curio-builder --arch "$ARCH" "${BUILD_CMD[@]}"
else
    bash ./builder/curio-builder --arch "$ARCH" build-all
fi

# --- Export public key (for the integration test step) ---

if [ -n "$GPG_KEY_ID" ] && [ -f /tmp/curio.pub.asc ]; then
    mkdir -p keys
    cp /tmp/curio.pub.asc keys/curio.pub.asc
fi
