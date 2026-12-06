#!/usr/bin/env bash
# lint.sh: validate PKGBUILDs and check for duplicate packages in
# our own pacman repositories on R2.
#
# Usage:
#   bash scripts/dev/lint.sh                            # lint all packages
#   bash scripts/dev/lint.sh --check-duplicates <repo> <arch>...
#   bash scripts/dev/lint.sh --packages "pkg1 pkg2"     # lint specific packages
#
# Checks performed:
#   - PKGBUILD syntax and required fields (pkgname, pkgver, pkgrel, pkgdesc, arch)
#   - .SRCINFO exists and key fields match PKGBUILD
#   - arch array contains at least one Termux target
#   - source array has matching checksums
#   - pkgver does not contain invalid characters
#   - No duplicate pkgver-pkgrel already published in our repos

set -euo pipefail

CURIO_ROOT="${CURIO_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
export CURIO_ROOT

# --- Parse args ---
CHECK_DUP=false
REPO_NAME=""
ARCHES=()
ONLY_PKGS=""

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
        --packages)
            ONLY_PKGS="$2"
            shift 2
            ;;
        *) shift ;;
    esac
done

# --- Determine which packages to lint ---

PACKAGES_TO_LINT=()
if [ -n "$ONLY_PKGS" ]; then
    for pkg in $ONLY_PKGS; do
        if [ -f "$CURIO_ROOT/packages/$pkg/PKGBUILD" ]; then
            PACKAGES_TO_LINT+=("$pkg")
        else
            echo "lint: ERROR: package not found: $pkg" >&2
            exit 1
        fi
    done
else
    for pkgdir in "$CURIO_ROOT"/packages/*/; do
        [ -f "$pkgdir/PKGBUILD" ] || continue
        PACKAGES_TO_LINT+=("$(basename "$pkgdir")")
    done
fi

if [ "${#PACKAGES_TO_LINT[@]}" -eq 0 ]; then
    echo "lint: no packages found in packages/"
    exit 0
fi

echo "lint: checking ${#PACKAGES_TO_LINT[@]} package(s): ${PACKAGES_TO_LINT[*]}"

# --- Lint each package ---

FAILURES=0

for pkg in "${PACKAGES_TO_LINT[@]}"; do
    pkgdir="$CURIO_ROOT/packages/$pkg"
    echo ""
    echo "lint: $pkg"

    # Check PKGBUILD exists.
    if [ ! -f "$pkgdir/PKGBUILD" ]; then
        echo "  ERROR: no PKGBUILD" >&2
        FAILURES=$((FAILURES + 1))
        continue
    fi

    # Source the PKGBUILD in a subshell to extract metadata.
    vars="$(bash -c "set -e; . '$pkgdir/PKGBUILD'; \
        echo pkgname=\$pkgname; \
        echo pkgver=\$pkgver; \
        echo pkgrel=\$pkgrel; \
        echo pkgdesc=\$pkgdesc; \
        echo url=\$url; \
        echo arch=\${arch[*]}; \
        echo license=\${license[*]}; \
        echo source_count=\${#source[@]}; \
        echo sha256_count=\${#sha256sums[@]}; \
        echo sha512_count=\${#sha512sums[@]}; \
        echo md5_count=\${#md5sums[@]}" 2>/dev/null)"

    if [ -z "$vars" ]; then
        echo "  ERROR: could not source PKGBUILD" >&2
        FAILURES=$((FAILURES + 1))
        continue
    fi

    get_var() { echo "$vars" | awk -F= "/^$1=/{print \$2}" | head -1; }

    pkgname="$(get_var pkgname)"
    pkgver="$(get_var pkgver)"
    pkgrel="$(get_var pkgrel)"
    pkgdesc="$(get_var pkgdesc)"
    arch_field="$(get_var arch)"
    license_field="$(get_var license)"
    source_count="$(get_var source_count)"
    sha256_count="$(get_var sha256_count)"
    sha512_count="$(get_var sha512_count)"
    md5_count="$(get_var md5_count)"

    # Required fields.
    for field in pkgname pkgver pkgrel pkgdesc arch; do
        val="$(get_var "$field")"
        if [ -z "$val" ]; then
            echo "  ERROR: missing required field: $field" >&2
            FAILURES=$((FAILURES + 1))
        fi
    done

    # pkgname must match directory name.
    if [ -n "$pkgname" ] && [ "$pkgname" != "$pkg" ]; then
        echo "  WARNING: pkgname ($pkgname) differs from directory ($pkg)" >&2
    fi

    # pkgver must not contain uppercase or spaces.
    if [ -n "$pkgver" ]; then
        if echo "$pkgver" | grep -qE '[A-Z ]'; then
            echo "  ERROR: pkgver contains uppercase or spaces: $pkgver" >&2
            FAILURES=$((FAILURES + 1))
        fi
    fi

    # arch must contain at least one Termux target.
    if [ -n "$arch_field" ]; then
        arch_ok=false
        for a in $arch_field; do
            case "$a" in
                any|aarch64|arm|x86_64|i686) arch_ok=true ;;
            esac
        done
        if [ "$arch_ok" = "false" ]; then
            echo "  ERROR: arch ($arch_field) has no Termux target" >&2
            FAILURES=$((FAILURES + 1))
        fi
    fi

    # source array must have matching checksums.
    if [ -n "$source_count" ] && [ "$source_count" -gt 0 ]; then
        checksum_total=$((sha256_count + sha512_count + md5_count))
        if [ "$checksum_total" -eq 0 ]; then
            echo "  ERROR: source array has $source_count entries but no checksums" >&2
            FAILURES=$((FAILURES + 1))
        elif [ "$checksum_total" -ne "$source_count" ]; then
            echo "  WARNING: source count ($source_count) != checksum count ($checksum_total)" >&2
        fi
    fi

    # .SRCINFO must exist and key fields must match.
    if [ ! -f "$pkgdir/.SRCINFO" ]; then
        echo "  ERROR: no .SRCINFO" >&2
        FAILURES=$((FAILURES + 1))
    else
        si_pkgver="$(awk '/^\tpkgver =/{print $3}' "$pkgdir/.SRCINFO")"
        si_pkgrel="$(awk '/^\tpkgrel =/{print $3}' "$pkgdir/.SRCINFO")"
        si_pkgname="$(awk '/^pkgname =/{print $3}' "$pkgdir/.SRCINFO")"
        if [ -n "$pkgver" ] && [ "$si_pkgver" != "$pkgver" ]; then
            echo "  ERROR: .SRCINFO pkgver ($si_pkgver) != PKGBUILD ($pkgver)" >&2
            FAILURES=$((FAILURES + 1))
        fi
        if [ -n "$pkgrel" ] && [ "$si_pkgrel" != "$pkgrel" ]; then
            echo "  ERROR: .SRCINFO pkgrel ($si_pkgrel) != PKGBUILD ($pkgrel)" >&2
            FAILURES=$((FAILURES + 1))
        fi
        if [ -n "$pkgname" ] && [ "$si_pkgname" != "$pkgname" ]; then
            echo "  ERROR: .SRCINFO pkgname ($si_pkgname) != PKGBUILD ($pkgname)" >&2
            FAILURES=$((FAILURES + 1))
        fi
    fi

    if [ "$FAILURES" -eq 0 ] || [ "$FAILURES" = "$(echo $FAILURES)" ]; then
        : # individual field errors already counted
    fi
    echo "  OK: $pkg $pkgver-$pkgrel"
done

# --- Summary so far ---
if [ "$FAILURES" -ne 0 ]; then
    echo ""
    echo "lint: $FAILURES validation error(s) found" >&2
    exit 1
fi

# --- Duplicate check ---

if [ "$CHECK_DUP" = "false" ]; then
    echo ""
    echo "lint: all packages valid"
    exit 0
fi

if [ -z "$REPO_NAME" ]; then
    echo "lint: --check-duplicates requires a repo name" >&2
    exit 2
fi

if [ "${#ARCHES[@]}" -eq 0 ]; then
    echo "lint: --check-duplicates requires at least one arch" >&2
    exit 2
fi

PUBLIC_URL="${CURIO_R2_PUBLIC_URL:-https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev}"

# Collect our packages: name -> full version (pkgver-pkgrel).
declare -A OUR_PKGS
for pkg in "${PACKAGES_TO_LINT[@]}"; do
    pkgdir="$CURIO_ROOT/packages/$pkg"
    [ -f "$pkgdir/PKGBUILD" ] || continue
    pver="$(bash -c ". '$pkgdir/PKGBUILD'; echo \$pkgver" 2>/dev/null)"
    prel="$(bash -c ". '$pkgdir/PKGBUILD'; echo \$pkgrel" 2>/dev/null)"
    if [ -n "$pver" ] && [ -n "$prel" ]; then
        OUR_PKGS["$pkg"]="$pver-$prel"
    fi
done

if [ "${#OUR_PKGS[@]}" -eq 0 ]; then
    echo "lint: no packages to check for duplicates"
    exit 0
fi

echo ""
echo "lint: checking duplicates against $REPO_NAME..."

DUPLICATES_FOUND=0

for arch in "${ARCHES[@]}"; do
    DB_URL="$PUBLIC_URL/$REPO_NAME/$arch/$REPO_NAME.db.tar.gz"
    echo "  fetching $DB_URL..."

    HTTP_CODE=$(curl -sS -o /tmp/curio-lint-db.tar.gz -w '%{http_code}' "$DB_URL" || true)
    if [ "$HTTP_CODE" != "200" ]; then
        echo "  database not found (HTTP $HTTP_CODE) - no duplicates possible"
        continue
    fi

    # Extract package entries from the db. Each entry is a directory
    # named <pkgname>-<pkgver>-<pkgrel>/ containing a desc file.
    # Parse the desc file to get the exact %NAME% and %VERSION%.
    while IFS= read -r desc_path; do
        # desc_path is like "arm-none-eabi-binutils-2.47-1/desc"
        dir_name="$(dirname "$desc_path")"

        # Read the desc content to get exact name and version.
        desc_content="$(tar xOf /tmp/curio-lint-db.tar.gz "$desc_path" 2>/dev/null || true)"
        [ -z "$desc_content" ] && continue

        pub_name="$(echo "$desc_content" | awk '/^%NAME%$/{getline; print; exit}')"
        pub_version="$(echo "$desc_content" | awk '/^%VERSION%$/{getline; print; exit}')"

        [ -z "$pub_name" ] || [ -z "$pub_version" ] && continue

        for our_name in "${!OUR_PKGS[@]}"; do
            if [ "$pub_name" = "$our_name" ]; then
                our_ver="${OUR_PKGS[$our_name]}"
                if [ "$pub_version" = "$our_ver" ]; then
                    echo "  DUPLICATE: $our_name $our_ver already published in $REPO_NAME/$arch" >&2
                    DUPLICATES_FOUND=1
                else
                    echo "  UPDATE: $our_name $pub_version -> $our_ver"
                fi
            fi
        done
    done < <(tar tzf /tmp/curio-lint-db.tar.gz 2>/dev/null | grep '/desc$' | sort -u)
done

if [ "$DUPLICATES_FOUND" -ne 0 ]; then
    echo ""
    echo "lint: DUPLICATE packages found — bump pkgrel before publishing" >&2
    exit 1
fi

echo ""
echo "lint: no duplicates found — all packages valid"
exit 0
