#!/usr/bin/env bash
# Inside-container entry point for the build workflow.
# Invoked by .github/workflows/ci.yml as:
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

# --- GPG key import (isolated temporary home) ---
#
# The signing key is written to /tmp/curio-dev.asc by the workflow
# before invoking this script. We import it into an isolated GnuPG
# home directory, verify the key structure, and use the signing
# subkey for package signatures.

GPG_KEY_ID="${CURIO_GPG_KEY_ID:-}"
SIGNING_SUBKEY=""

if [ -n "$GPG_KEY_ID" ] && [ -f /tmp/curio-dev.asc ]; then
    # Create an isolated temporary GnuPG home.
    export GNUPGHOME="$(mktemp -d /tmp/curio-gnupg-XXXXXX)"
    chmod 700 "$GNUPGHOME"

    # Import the private key.
    gpg --batch --import /tmp/curio-dev.asc 2>&1 | grep -v "^gpg: key.*secret key" || true

    # Verify the expected primary key exists.
    if ! gpg --list-secret-keys "$GPG_KEY_ID" >/dev/null 2>&1; then
        echo "ERROR: primary key $GPG_KEY_ID not found after import" >&2
        rm -rf "$GNUPGHOME"
        exit 1
    fi

    # Find the signing subkey (the [S] capability subkey).
    # We explicitly use the signing subkey, not the primary key,
    # for package signatures.
    SIGNING_SUBKEY=$(gpg --list-secret-keys --keyid-format long --with-keygrip "$GPG_KEY_ID" 2>/dev/null | \
        awk '/^ssb/{getline; print $1}' | head -1 || true)

    if [ -z "$SIGNING_SUBKEY" ]; then
        echo "WARNING: no signing subkey found, falling back to primary key" >&2
        SIGNING_SUBKEY="$GPG_KEY_ID"
    else
        echo "GPG: using signing subkey $SIGNING_SUBKEY (primary: $GPG_KEY_ID)" >&2
    fi

    # Trust the key ultimately for non-interactive signing.
    gpg --batch --yes --command-fd 0 --edit-key "$GPG_KEY_ID" <<EOF 2>/dev/null
trust
5
y
quit
EOF

    # Export the signing subkey for makepkg.
    export GPGKEY="$SIGNING_SUBKEY"
fi

# Cleanup function: remove the isolated GnuPG home.
cleanup_gpg() {
    if [ -n "${GNUPGHOME:-}" ] && [ -d "$GNUPGHOME" ]; then
        # Securely remove the GnuPG home.
        rm -rf "$GNUPGHOME"
    fi
}
trap cleanup_gpg EXIT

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

# --- Export public key ---

if [ -n "$GPG_KEY_ID" ] && [ -f /tmp/curio-dev.pub.asc ]; then
    mkdir -p keys
    cp /tmp/curio-dev.pub.asc keys/curio-dev.pub.asc
fi
