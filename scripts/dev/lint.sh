#!/usr/bin/env bash
# lint.sh: validate PKGBUILDs and check for duplicate packages in
# our own pacman repositories on R2.
#
# Usage:
#   bash scripts/dev/lint.sh                  # lint all packages
#   bash scripts/dev/lint.sh --check-duplicates <repo-name> <arch> [<arch>...]
#
# The duplicate check downloads the repo database from R2 and checks
# whether any package in packages/ already exists with the same
# version+pkgrel. Only our own repos are checked (curio-alpha, curio).
# External repositories are never queried.

set -euo pipefail

CURIO_ROOT="${CURIO_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
export CURIO_ROOT

# Run the builder's check command first.
bash "$CURIO_ROOT/builder/curio-builder" check || exit 1

# Parse args.
CHECK_DUP=false
REPO_NAME=""
ARCHES=()
while [ $# -gt 0 ]; do
    case "$1" in
        --check-duplicates)
            CHECK_DUP=true
            REPO_NAME="$2"
            shift 2
            while [ $# -gt 0 ] && [[ "$1" != --* ]]; do
                ARCHES+=("$1")
                shift
            done
            ;;
        *) shift ;;
    esac
done

if [ "$CHECK_DUP" = "false" ]; then
    exit 0
fi

# Duplicate check: download the repo database from R2 and compare.
if [ -z "$REPO_NAME" ]; then
    echo "lint: --check-duplicates requires a repo name" >&2
    exit 2
fi

if [ "${#ARCHES[@]}" -eq 0 ]; then
    echo "lint: --check-duplicates requires at least one arch" >&2
    exit 2
fi

PUBLIC_URL="${CURIO_R2_PUBLIC_URL:-https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev}"

# Collect our packages: name, version, pkgrel.
declare -A OUR_PKGS
for pkgdir in "$CURIO_ROOT"/packages/*/; do
    [ -f "$pkgdir/PKGBUILD" ] || continue
    name="$(basename "$pkgdir")"
    # Source the PKGBUILD metadata via the builder.
    vars="$(bash "$CURIO_ROOT/builder/curio-builder" source "$pkgdir/PKGBUILD" 2>/dev/null || \
            bash -c "set -e; . '$pkgdir/PKGBUILD'; echo pkgname=\$pkgname; echo pkgver=\$pkgver; echo pkgrel=\$pkgrel" 2>/dev/null)"
    pkgver="$(echo "$vars" | awk -F= '/^pkgver=/{print $2}')"
    pkgrel="$(echo "$vars" | awk -F= '/^pkgrel=/{print $2}')"
    if [ -n "$name" ] && [ -n "$pkgver" ] && [ -n "$pkgrel" ]; then
        OUR_PKGS["$name"]="$pkgver-$pkgrel"
    fi
done

if [ "${#OUR_PKGS[@]}" -eq 0 ]; then
    echo "lint: no packages found in packages/"
    exit 0
fi

DUPLICATES_FOUND=0

for arch in "${ARCHES[@]}"; do
    DB_URL="$PUBLIC_URL/$REPO_NAME/$arch/$REPO_NAME.db.tar.gz"
    echo "lint: checking duplicates against $DB_URL"

    # Download the repo database. If it doesn't exist (first publish),
    # there are no duplicates.
    HTTP_CODE=$(curl -sS -o /tmp/curio-lint-db.tar.gz -w '%{http_code}' "$DB_URL" || true)
    if [ "$HTTP_CODE" != "200" ]; then
        echo "lint: database not found (HTTP $HTTP_CODE) - no duplicates possible"
        continue
    fi

    # Extract package names and versions from the db.
    # The db tarball contains directories named <pkgname>-<ver>-<rel>
    # with a desc file inside.
    while IFS= read -r entry; do
        # entry is like "arm-none-eabi-binutils-2.47-1"
        entry_name="$(echo "$entry" | sed 's/^\(.*\)-[0-9].*$/\1/')"
        entry_ver="$(echo "$entry" | sed 's/^.*-\([0-9][^-]*-[0-9]*\)$/\1/')"

        for our_name in "${!OUR_PKGS[@]}"; do
            if [ "$entry_name" = "$our_name" ]; then
                our_ver="${OUR_PKGS[$our_name]}"
                if [ "$entry_ver" = "$our_ver" ]; then
                    echo "lint: DUPLICATE: $our_name $our_ver already exists in $REPO_NAME/$arch" >&2
                    DUPLICATES_FOUND=1
                else
                    echo "lint: UPDATE: $our_name $entry_ver -> $our_ver in $REPO_NAME/$arch"
                fi
            fi
        done
    done < <(tar tzf /tmp/curio-lint-db.tar.gz 2>/dev/null | grep '/$' | sed 's:/$::' | sort -u)
done

if [ "$DUPLICATES_FOUND" -ne 0 ]; then
    echo "lint: duplicate packages found - bump pkgrel or remove the duplicate" >&2
    exit 1
fi

echo "lint: no duplicates found"
exit 0
