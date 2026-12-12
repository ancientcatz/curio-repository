#!/usr/bin/env bash
# bump-pkgrel.sh: increment the pkgrel field in a PKGBUILD and
# regenerate .SRCINFO.
#
# Usage:
#   bash scripts/dev/bump-pkgrel.sh <package-name>
#
# The script reads packages/<name>/PKGBUILD, increments pkgrel by 1,
# updates .SRCINFO to match, and stages the changes for commit.

set -euo pipefail

PKG_NAME="${1:?usage: bump-pkgrel.sh <package-name>}"
CURIO_ROOT="${CURIO_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"

PKGBUILD="$CURIO_ROOT/packages/$PKG_NAME/PKGBUILD"
SRCINFO="$CURIO_ROOT/packages/$PKG_NAME/.SRCINFO"

if [ ! -f "$PKGBUILD" ]; then
    echo "bump-pkgrel: package not found: $PKG_NAME" >&2
    exit 1
fi

# Read current pkgrel.
CURRENT=$(awk -F= '/^pkgrel=/{print $2}' "$PKGBUILD")
if [ -z "$CURRENT" ]; then
    echo "bump-pkgrel: no pkgrel found in $PKGBUILD" >&2
    exit 1
fi

# Increment.
NEW=$((CURRENT + 1))
echo "bump-pkgrel: $PKG_NAME pkgrel $CURRENT -> $NEW"

# Update PKGBUILD in place.
sed -i "s/^pkgrel=.*/pkgrel=$NEW/" "$PKGBUILD"

# Regenerate .SRCINFO. Try makepkg --printsrcinfo first (handles all
# fields including epoch, xdata, split packages). Fall back to manual
# generation if makepkg is not available (e.g. on the GitHub runner).
if command -v makepkg >/dev/null 2>&1; then
    makepkg --printsrcinfo -p "$PKGBUILD" > "$SRCINFO" 2>/dev/null
else
    bash -c '
set -e
pkgbase=""
pkgname=""
pkgdesc=""
pkgver=""
pkgrel=""
url=""
arch=()
license=()
depends=()
makedepends=()
source=()
sha256sums=()

. "'"$PKGBUILD"'"

if [ -z "$pkgname" ]; then
    pkgname="${pkgname[*]}"
fi

echo "pkgbase = ${pkgname}"
[ -n "$pkgdesc" ]    && printf "\tpkgdesc = %s\n" "$pkgdesc"
[ -n "$pkgver" ]     && printf "\tpkgver = %s\n" "$pkgver"
[ -n "$pkgrel" ]     && printf "\tpkgrel = %s\n" "$pkgrel"
[ -n "$url" ]        && printf "\turl = %s\n" "$url"
for a in "${arch[@]}"; do
    printf "\tarch = %s\n" "$a"
done
for l in "${license[@]}"; do
    printf "\tlicense = %s\n" "$l"
done
for d in "${depends[@]}"; do
    printf "\tdepends = %s\n" "$d"
done
for m in "${makedepends[@]}"; do
    printf "\tmakedepends = %s\n" "$m"
done
for s in "${source[@]}"; do
    printf "\tsource = %s\n" "$s"
done
for s in "${sha256sums[@]}"; do
    printf "\tsha256sums = %s\n" "$s"
done
echo ""
printf "pkgname = %s\n" "${pkgname}"
' > "$SRCINFO"
fi

echo "bump-pkgrel: updated $SRCINFO"
