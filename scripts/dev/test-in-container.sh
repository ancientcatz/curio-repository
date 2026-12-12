#!/usr/bin/env bash
# Inside-container entry point for the integration test workflow.
# Invoked by .github/workflows/packages.yml as:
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

# Import the repo public key into the pacman keyring if available.
# SigLevel is always Optional during testing — packages are unsigned
# at this stage (signing happens in the upload job with gpg --detach-sign,
# not during makepkg). Requiring signatures here would fail the test.
SIGLEVEL="Optional"
if [ -n "${CURIO_GPG_KEY_ID:-}" ] && [ -f /tmp/curio.pub.asc ]; then
    pacman-key --add /tmp/curio.pub.asc
    pacman-key --lsign-key "$CURIO_GPG_KEY_ID"
fi

# 1. Generate repository metadata for the target arch.
bash ./builder/curio-builder --arch "$ARCH" repo "$ARCH"

# Validate the generated database is a readable tarball.
DB_FILE="repo/$ARCH/${CURIO_REPO_NAME:-curio}.db"
if [ ! -f "$DB_FILE" ]; then
    echo "ERROR: database file not found: $DB_FILE" >&2
    exit 1
fi
if ! tar tzf "$DB_FILE" >/dev/null 2>&1; then
    echo "ERROR: database is not a valid gzip tarball: $DB_FILE" >&2
    exit 1
fi
echo "--- database validated: $(tar tzf "$DB_FILE" | grep -c '/desc$') entries ---"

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

# 4. Detect which packages are in the local repo AND have their
# .pkg.tar.* file present locally.
#
# The repo DB is merged with the existing R2 database (see
# repo_generate in builder/lib/repo.sh), so it may contain entries
# for packages that were NOT built in this run — their .pkg.tar.*
# files exist on R2 but not in the local /work/repo/$ARCH/ directory.
# Installing those would fail with "Could not open file".
#
# We only test packages whose .pkg.tar.* archive is present locally.
# Parse the %NAME% and %FILENAME% fields from each desc file.
# We publish the bare .db form (no .db.tar.gz variant).
PKG_NAMES=""
while IFS= read -r desc_path; do
    [ -z "$desc_path" ] && continue
    desc_content="$(tar xOf "repo/$ARCH/$REPO_NAME.db" "$desc_path" 2>/dev/null)"
    [ -z "$desc_content" ] && continue
    name="$(echo "$desc_content" | awk '/^%NAME%$/{getline; print; exit}')"
    filename="$(echo "$desc_content" | awk '/^%FILENAME%$/{getline; print; exit}')"
    [ -z "$name" ] || [ -z "$filename" ] && continue
    # Only include packages whose .pkg.tar.* file exists locally.
    if [ -f "repo/$ARCH/$filename" ]; then
        PKG_NAMES="$PKG_NAMES $name"
    else
        echo "--- skipping $name (file $filename not built in this run, only on R2) ---"
    fi
done < <(tar tzf "repo/$ARCH/$REPO_NAME.db" 2>/dev/null | grep '/desc$' | sort -u)

if [ -z "$PKG_NAMES" ]; then
    echo "ERROR: no locally-built packages found in repo database" >&2
    exit 1
fi

PKG_COUNT=$(echo "$PKG_NAMES" | wc -w)
echo "--- found $PKG_COUNT locally-built package(s) to test ---"

# 5. Search and show info for each package.
for pkg in $PKG_NAMES; do
    echo "--- searching for $pkg ---"
    pacman -Ss "$pkg" || true
    echo "--- info for $pkg ---"
    pacman -Si "$pkg" || true
done

# 6. Install all packages from the repo.
for pkg in $PKG_NAMES; do
    echo "--- installing $pkg ---"
    pacman -S --noconfirm --overwrite "*" "$pkg"
done

# 7. Verify installed packages.
for pkg in $PKG_NAMES; do
    echo "--- verifying $pkg ---"
    pacman -Q "$pkg"
done

echo "--- all tests passed ---"
