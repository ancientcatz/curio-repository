# discover.sh: package discovery.
# A package is any subdirectory of packages/ containing a PKGBUILD.

if [ -n "${CURIO_DISCOVER_SH:-}" ]; then return 0; fi
CURIO_DISCOVER_SH=1

# shellcheck source=common.sh
. "${CURIO_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/common.sh"

# Print one package name per line, sorted, that exist under packages/.
discover_list() {
    local pkgdir="$CURIO_ROOT/packages"
    [ -d "$pkgdir" ] || return 0
    local d
    for d in "$pkgdir"/*/; do
        [ -d "$d" ] || continue
        [ -f "$d/PKGBUILD" ] || continue
        basename "$d"
    done | sort
}

# Resolve a package name to its directory.
discover_dir() {
    local name="$1"
    local dir="$CURIO_ROOT/packages/$name"
    [ -d "$dir" ] || die "package not found: $name"
    [ -f "$dir/PKGBUILD" ] || die "package has no PKGBUILD: $name"
    printf '%s' "$dir"
}

# Print packages whose arch array includes $1.
discover_for_arch() {
    local arch="$1" name
    for name in $(discover_list); do
        if pkgbuild_supports_arch "$name" "$arch"; then
            printf '%s\n' "$name"
        fi
    done
}
