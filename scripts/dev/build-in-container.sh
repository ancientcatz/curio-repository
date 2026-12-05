#!/usr/bin/env bash
# Inside-container entry point for the build workflow.
# Invoked by .github/workflows/build.yml as:
#   docker run ... ghcr.io/cestrenium/curio-builder:latest \
#     bash scripts/dev/build-in-container.sh <arch> <build-cmd...>
#
# The workflow handles workspace ownership (chown to uid 1000 before
# docker run, restore after) and the GPG key (writes the ASCII-armored
# private key to /tmp/curio-dev.asc and the pubkey to
# /tmp/curio-dev.pub.asc before invoking this script).
#
# This script imports the GPG key, sets up cross-compilation if the
# target arch differs from the host, and runs the curio-builder.

set -euxo pipefail

ARCH="${1:-}"
shift || true
BUILD_CMD=("$@")

if [ -z "$ARCH" ]; then
    echo "build-in-container.sh: missing ARCH argument" >&2
    exit 2
fi

# Determine the host arch the way Termux does.
HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
    x86_64)  HOST_ARCH=x86_64  ;;
    aarch64) HOST_ARCH=aarch64 ;;
esac

# Import the dev GPG private key if provided. makepkg --sign and
# repo-add -s read GPGKEY from the environment; the key id is exported
# by the workflow as CURIO_GPG_KEY_ID.
if [ -n "${CURIO_GPG_KEY_ID:-}" ] && [ -f /tmp/curio-dev.asc ]; then
    mkdir -p "$HOME/.gnupg"
    chmod 700 "$HOME/.gnupg"
    gpg --batch --import /tmp/curio-dev.asc
    # Trust our own key ultimately so gpg does not warn on signing.
    gpg --batch --yes --command-fd 0 --edit-key "$CURIO_GPG_KEY_ID" <<EOF
trust
5
y
quit
EOF
fi

# If the target arch differs from the host arch, set up
# cross-compilation. Termux's clang is a universal cross-compiler;
# it just needs --target=<triple> and the right sysroot.
if [ "$ARCH" != "$HOST_ARCH" ]; then
    echo "=== cross-compilation: host=$HOST_ARCH target=$ARCH ==="
    eval "$(bash scripts/dev/setup-cross.sh "$ARCH")"
fi

# Curio builder is invoked via `bash` rather than ./builder/curio-builder
# because the shebang #!/usr/bin/env bash does not resolve inside Termux
# (Termux has no /usr/bin/env; it lives at $PREFIX/bin/env).
if [ "${#BUILD_CMD[@]}" -gt 0 ]; then
    bash ./builder/curio-builder --arch "$ARCH" "${BUILD_CMD[@]}"
else
    bash ./builder/curio-builder --arch "$ARCH" build-all
fi

# Export the public key alongside the build artifacts so the publish
# step can upload it for client download.
if [ -n "${CURIO_GPG_KEY_ID:-}" ] && [ -f /tmp/curio-dev.pub.asc ]; then
    mkdir -p keys
    cp /tmp/curio-dev.pub.asc keys/curio-dev.pub.asc
fi
