# pkgbuild.sh: source and inspect PKGBUILD files.
# Sources the PKGBUILD in a clean subshell and exposes selected metadata.
# Does not interpret prepare()/build()/package() — makepkg handles those.

if [ -n "${CURIO_PKGBUILD_SH:-}" ]; then return 0; fi
CURIO_PKGBUILD_SH=1

# shellcheck source=common.sh
. "${CURIO_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/common.sh"
# shellcheck source=discover.sh
. "${CURIO_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/discover.sh"

# Source a PKGBUILD in a clean subshell and print selected variables
# as NAME=VALUE lines, one per line. Arrays are joined with spaces.
pkgbuild_source() {
    local pkgdir="$1"
    [ -f "$pkgdir/PKGBUILD" ] || die "no PKGBUILD in $pkgdir"

    # Subshell: blank environment except PATH, source the PKGBUILD,
    # print what we care about. die() inside the subshell exits the
    # subshell, not us; we check the return code.
    (
        unset pkgname pkgver pkgrel pkgdesc arch url license groups \
              depends makedepends checkdepends optdepends provides \
              conflicts replaces source sha256sums sha512sums \
              md5sums noextract options validpgpkeys
        export PATH="$PATH"
        # shellcheck disable=SC1091
        set -e
        . "$pkgdir/PKGBUILD"
        join_arr() {
            local var="$1" val=""
            eval "set -- \"\${$var[@]}\"" 2>/dev/null || return 0
            local x
            for x in "$@"; do
                [ -n "$val" ] && val="$val "
                val="$val$x"
            done
            printf '%s=%s\n' "$var" "$val"
        }
        scalar() {
            local var="$1"
            eval "printf '%s=%s\n' \"$var\" \"\${$var:-}\""
        }
        scalar pkgname
        scalar pkgver
        scalar pkgrel
        scalar pkgdesc
        scalar url
        join_arr arch
        join_arr depends
        join_arr makedepends
        join_arr checkdepends
        join_arr source
        join_arr sha256sums
        join_arr sha512sums
        join_arr license
    )
}

# Resolve a package's metadata into bash variables in the caller.
# Usage: eval "$(pkgbuild_vars "$pkgdir")"
pkgbuild_vars() {
    pkgbuild_source "$1"
}

# Test whether a package's arch array contains the given arch.
# 'any' always matches.
pkgbuild_supports_arch() {
    local name="$1" arch="$2" dir arch_field x
    dir="$(discover_dir "$name")"
    arch_field="$(pkgbuild_source "$dir" | awk -F= '/^arch=/{print $2; exit}')"
    [ -z "$arch_field" ] && return 1
    for x in $arch_field; do
        [ "$x" = "any" ] && return 0
        [ "$x" = "$arch" ] && return 0
    done
    return 1
}

# Validate a PKGBUILD's required metadata. Returns non-zero on failure.
# Prints human-readable diagnostics to stderr.
pkgbuild_validate() {
    local pkgdir="$1" rc=0
    local vars
    if ! vars="$(pkgbuild_source "$pkgdir" 2>&1)"; then
        error "could not source PKGBUILD: $pkgdir"
        printf '%s\n' "$vars" >&2
        return 1
    fi

    local pkgname pkgver pkgrel pkgdesc arch_field
    pkgname="$(printf '%s\n' "$vars" | awk -F= '/^pkgname=/{print $2}')"
    pkgver="$(printf '%s\n' "$vars"  | awk -F= '/^pkgver=/{print $2}')"
    pkgrel="$(printf '%s\n' "$vars"  | awk -F= '/^pkgrel=/{print $2}')"
    pkgdesc="$(printf '%s\n' "$vars" | awk -F= '/^pkgdesc=/{sub(/^pkgdesc=/,""); print}')"
    arch_field="$(printf '%s\n' "$vars" | awk -F= '/^arch=/{print $2}')"

    local fail=0
    [ -n "$pkgname" ] || { error "$pkgdir: missing pkgname"; fail=1; }
    [ -n "$pkgver" ]  || { error "$pkgdir: missing pkgver";  fail=1; }
    [ -n "$pkgrel" ]  || { error "$pkgdir: missing pkgrel";  fail=1; }
    [ -n "$pkgdesc" ] || { error "$pkgdir: missing pkgdesc"; fail=1; }
    [ -n "$arch_field" ] || { error "$pkgdir: missing arch"; fail=1; }

    # pkgname must match the directory name.
    local dirname
    dirname="$(basename "$pkgdir")"
    if [ -n "$pkgname" ] && [ "$pkgname" != "$dirname" ]; then
        # Allowed when split packages exist; warn but do not fail.
        warning "$pkgdir: pkgname ($pkgname) differs from directory ($dirname)"
    fi

    # arch must contain at least one Termux arch or 'any'.
    local ok=0 x
    for x in $arch_field; do
        case "$x" in
            any|aarch64|arm|x86_64|i686) ok=1 ;;
        esac
    done
    [ "$ok" = 1 ] || { error "$pkgdir: arch ($arch_field) has no Termux target"; fail=1; }

    return $fail
}
