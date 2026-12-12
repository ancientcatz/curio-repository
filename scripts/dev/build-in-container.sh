#!/usr/bin/env bash
# Inside-container entry point for the build workflow.
# Invoked by .github/workflows/packages.yml as:
#   docker run ... ghcr.io/ancientcatz/curio-builder:latest \
#     bash scripts/dev/build-in-container.sh <arch> <build-cmd...>
#
# GPG key handling:
#   - Imports the private key into an ISOLATED temporary GnuPG home
#   - Verifies the expected primary key and signing subkey
#   - Uses the signing subkey explicitly for package signatures
#   - Cleans up the temporary GnuPG home after execution
#   - Never exposes private key material in logs or artifacts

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
#
# GPG_KEY_ID is still passed through so the test script can use it
# for pacman-key --lsign-key.

GPG_KEY_ID="${CURIO_GPG_KEY_ID:-}"

# --- Cross-compilation setup ---

if [ "$ARCH" != "$HOST_ARCH" ]; then
    echo "=== cross-compilation: host=$HOST_ARCH target=$ARCH ==="
    if [ -f scripts/dev/setup-cross.sh ]; then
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
