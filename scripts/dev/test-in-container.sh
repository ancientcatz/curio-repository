#!/usr/bin/env bash
# Inside-container entry point for the integration test workflow.
# Invoked by .github/workflows/test.yml as:
#   docker run ... termux/termux-docker-pacman bash scripts/dev/test-in-container.sh <arch>
#
# Expects built package archives to be present under build/output/
# (placed there by the preceding workflow steps from the build-output
# artifact). Generates repository metadata, registers the local repo in
# pacman.conf, then exercises pacman -Sy, -Ss, -Si, -S, and verifies
# the installed binaries work.

set -euxo pipefail

ARCH="${1:-x86_64}"
PREFIX=/data/data/com.termux/files/usr
CONF="$PREFIX/etc/pacman.conf"

# repo-add uses bsdtar to read package archives. In Termux:
#   bsdtar   the binary (its own package, not from libarchive)
#   libarchive  the library bsdtar links against; without libzstd
#               linked at build time it spawns external zstd, which
#               fails on some .tar.zst frames with status 70
#   libzstd  the zstd shared library; lets libarchive decompress
#            .tar.zst internally
#   zstd     the zstd binary, fallback path
# Install all four so .pkg.tar.zst files produced by makepkg can be
# read by repo-add.
pacman -Syu --noconfirm --overwrite "*" bsdtar libarchive libzstd zstd

# 1. Generate repository metadata for the target arch.
bash ./builder/curio-builder repo "$ARCH"

echo "--- generated repo tree ---"
find repo -maxdepth 3 \( -type f -o -type l \) -printf "%p\n" | sort

# 2. Register the repository in pacman.conf. Single quotes keep $arch
#    literal so pacman expands it at sync time.
if ! grep -q "^\[curio\]" "$CONF"; then
    {
        echo ""
        echo "[curio]"
        echo "Server = file:///work/repo/$arch"
        echo "SigLevel = Optional"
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
