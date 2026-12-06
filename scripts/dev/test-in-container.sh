#!/usr/bin/env bash
# Inside-container entry point for the integration test workflow.
# Invoked by .github/workflows/test.yml as:
#   docker run ... termux/termux-docker-pacman bash scripts/dev/test-in-container.sh <arch>
#
# Expects built package archives to be present under build/output/
# (placed there by the preceding workflow steps from the build-output
# artifact). Generates repository metadata, registers the repo in
# pacman.conf, then exercises pacman -Sy, -Ss, -Si, -S, and verifies
# the installed binaries work.
#
# If CURIO_GPG_KEY_ID is set, the workflow has placed the ASCII-armored
# public key at /tmp/curio-dev.pub.asc. This script imports it into
# the pacman keyring and sets SigLevel accordingly.

set -euxo pipefail

ARCH="${1:-x86_64}"
PREFIX=/data/data/com.termux/files/usr
CONF="$PREFIX/etc/pacman.conf"

# repo-add uses bsdtar to read package archives. Install bsdtar and
# xz-utils (which provides liblzma). libarchive in Termux is not
# linked against libzstd at build time, so .tar.zst is unreliable;
# we build with .pkg.tar.xz instead, which libarchive handles
# internally via liblzma.
pacman -Syu --noconfirm --overwrite "*" bsdtar xz-utils

# Import the repo public key into the pacman keyring if signing is
# enabled. The workflow writes /tmp/curio-dev.pub.asc from the
# CURIO_GPG_PUBKEY secret before invoking this script.
#
# SigLevel in the test container:
#   PackageRequired  — packages are signed (makepkg --sign ran in build)
#   DatabaseOptional — database is NOT signed here (signing happens in
#                      the publish step where the private key is available)
# The client-facing SigLevel (DatabaseRequired PackageOptional) is
# different: clients get a signed database from R2.
SIGLEVEL="Optional"
if [ -n "${CURIO_GPG_KEY_ID:-}" ] && [ -f /tmp/curio-dev.pub.asc ]; then
    pacman-key --add /tmp/curio-dev.pub.asc
    pacman-key --lsign-key "$CURIO_GPG_KEY_ID"
    SIGLEVEL="PackageRequired DatabaseOptional"
fi

# 1. Generate repository metadata for the target arch.
bash ./builder/curio-builder --arch "$ARCH" repo "$ARCH"

echo "--- generated repo tree ---"
find repo -maxdepth 3 \( -type f -o -type l \) -printf "%p\n" | sort

# 2. Register the repository in pacman.conf. The section name must
#    match CURIO_REPO_NAME so pacman fetches the right database file.
#    Single quotes keep $arch literal so pacman expands it at sync
#    time against the [options] Architecture value baked into the
#    termux-docker-pacman image.
REPO_NAME="${CURIO_REPO_NAME:-curio}"
if ! grep -q "^\[$REPO_NAME\]" "$CONF"; then
    {
        echo ""
        echo "[$REPO_NAME]"
        echo 'Server = file:///work/repo/$arch'
        echo "SigLevel = $SIGLEVEL"
    } >> "$CONF"
fi

# 3. Synchronize the repository database.
pacman -Sy

# 4. Search for the package.
pacman -Ss arm-none-eabi-binutils

# 5. Show package info from the repository.
pacman -Si arm-none-eabi-binutils

# 6. Install the package.
pacman -S --noconfirm --overwrite "*" arm-none-eabi-binutils

# 7. Verify the binaries are installed and functional.
arm-none-eabi-as --version | head -1
arm-none-eabi-ld --version | head -1
arm-none-eabi-objcopy --version | head -1

# 8. Confirm pacman -Q sees the installed package.
pacman -Q arm-none-eabi-binutils
