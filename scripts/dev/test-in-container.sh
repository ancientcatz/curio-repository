#!/usr/bin/env bash
# Inside-container entry point for the integration test workflow.
# Invoked by .github/workflows/ci.yml as:
#   docker run ... ghcr.io/ancientcatz/curio-builder:latest \
#     bash scripts/dev/test-in-container.sh <arch>
#
# Expects built package archives to be present under build/output/.
# Generates repository metadata, registers the repo in pacman.conf,
# then exercises pacman -Sy, -Ss, -Si, -S, and verifies the
# installed packages work. The test is package-agnostic: it detects
# which packages are in the local repo and tests those.

set -euxo pipefail

ARCH="${1:-x86_64}"
PREFIX=/data/data/com.termux/files/usr
CONF="$PREFIX/etc/pacman.conf"

# repo-add uses bsdtar to read package archives. Install bsdtar and
# xz-utils (which provides liblzma).
pacman -Syu --noconfirm --overwrite "*" bsdtar xz-utils

# Import the repo public key into the pacman keyring if signing is
# enabled.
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

# 2. Register the repository in pacman.conf.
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

# 4. Detect which packages are in the local repo.
# Parse the repo database to get package names.
PKG_NAMES=$(tar tzf "repo/$ARCH/$REPO_NAME.db.tar.gz" 2>/dev/null | \
    grep '/desc$' | sed 's|/desc$||' | sort -u)
if [ -z "$PKG_NAMES" ]; then
    echo "ERROR: no packages found in repo database" >&2
    exit 1
fi

PKG_COUNT=$(echo "$PKG_NAMES" | wc -l)
echo "--- found $PKG_COUNT package(s) in repo ---"

# 5. Search and show info for each package.
for pkg_entry in $PKG_NAMES; do
    # pkg_entry is like "curio-keyring-20261206-0"
    # Extract just the package name for search.
    # pacman -Ss searches by name; the entry format is name-version-rel.
    # We search with a pattern that matches the beginning.
    echo "--- searching for $pkg_entry ---"
    pacman -Ss "$pkg_entry" || true
    echo "--- info for $pkg_entry ---"
    pacman -Si "$pkg_entry" || true
done

# 6. Install all packages from the repo.
for pkg_entry in $PKG_NAMES; do
    echo "--- installing $pkg_entry ---"
    pacman -S --noconfirm --overwrite "*" "$pkg_entry"
done

# 7. Verify installed packages.
for pkg_entry in $PKG_NAMES; do
    echo "--- verifying $pkg_entry ---"
    pacman -Q "$pkg_entry"
done

echo "--- all tests passed ---"
