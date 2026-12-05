# common.sh: shared helpers for curio-builder.
# Sourced by the main script and every lib/*.sh. Not executable standalone.

# Guard against double-source.
if [ -n "${CURIO_COMMON_SH:-}" ]; then return 0; fi
CURIO_COMMON_SH=1

# Color output only when stdout is a tty.
if [ -t 1 ]; then
    _C_RESET=$'\033[0m'
    _C_BOLD=$'\033[1m'
    _C_RED=$'\033[31m'
    _C_GREEN=$'\033[32m'
    _C_YELLOW=$'\033[33m'
    _C_BLUE=$'\033[34m'
    _C_DIM=$'\033[2m'
else
    _C_RESET="" _C_BOLD="" _C_RED="" _C_GREEN="" _C_YELLOW="" _C_BLUE="" _C_DIM=""
fi

msg()    { printf '%s==>%s %s\n'  "${_C_BOLD}${_C_BLUE}"   "${_C_RESET}" "$*"; }
msg2()   { printf '%s  ->%s %s\n' "${_C_DIM}"              "${_C_RESET}" "$*"; }
warning(){ printf '%s==> WARNING:%s %s\n' "${_C_BOLD}${_C_YELLOW}" "${_C_RESET}" "$*"; }
error()  { printf '%s==> ERROR:%s %s\n'   "${_C_BOLD}${_C_RED}"    "${_C_RESET}" "$*" >&2; }
die()    { error "$*"; exit 1; }

# Locate the repository root by scanning upward for builder/curio-builder.
# Falls back to $PWD if not found.
curio_find_root() {
    local d="$PWD"
    while [ "$d" != "/" ]; do
        if [ -f "$d/builder/curio-builder" ]; then
            printf '%s' "$d"
            return 0
        fi
        d="$(dirname "$d")"
    done
    printf '%s' "$PWD"
}

CURIO_ROOT="${CURIO_ROOT:-$(curio_find_root)}"
export CURIO_ROOT

# Load config/curio.conf if present.
curio_load_config() {
    local conf="$CURIO_ROOT/config/curio.conf"
    if [ -f "$conf" ]; then
        # shellcheck disable=SC1090
        . "$conf"
    fi

    # Resolve build paths under the repo root if not set explicitly.
    [ -z "$CURIO_PKGDEST"   ] && CURIO_PKGDEST="$CURIO_ROOT/build/output"
    [ -z "$CURIO_LOGDEST"   ] && CURIO_LOGDEST="$CURIO_ROOT/build/logs"
    [ -z "$CURIO_BUILDDIR"  ] && CURIO_BUILDDIR="$CURIO_ROOT/build/src"
    [ -z "$CURIO_REPODEST"  ] && CURIO_REPODEST="$CURIO_ROOT/repo"

    # Export so makepkg and subshells see them.
    export CURIO_REPO_NAME CURIO_ARCHES
    export CURIO_PKGDEST CURIO_LOGDEST CURIO_BUILDDIR CURIO_REPODEST
    export CURIO_PACKAGER CURIO_PKGEXT
    export CURIO_R2_ACCOUNT_ID CURIO_R2_BUCKET CURIO_R2_ENDPOINT CURIO_R2_PUBLIC_URL
}

# Map `uname -m` to the Termux/pacman arch name.
curio_host_arch() {
    local m
    m="$(uname -m)"
    case "$m" in
        x86_64)  printf 'x86_64'  ;;
        aarch64) printf 'aarch64' ;;
        armv7l|armv7-a) printf 'arm' ;;
        arm*)   printf 'arm' ;;
        i686|i386) printf 'i686' ;;
        *) printf '%s' "$m" ;;
    esac
}

# Test whether $1 is in the configured CURIO_ARCHES list.
curio_arch_enabled() {
    local needle="$1" a
    for a in $CURIO_ARCHES; do
        [ "$a" = "$needle" ] && return 0
    done
    return 1
}

# Ensure a directory exists, creating parents.
curio_mkdir() {
    local d
    for d in "$@"; do
        mkdir -p "$d" || die "could not create $d"
    done
}
