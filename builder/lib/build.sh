# build.sh: makepkg invocation.
# Delegates the actual build to makepkg. The builder only handles
# discovery, dependency installation, environment setup, and artifact
# collection.

if [ -n "${CURIO_BUILD_SH:-}" ]; then return 0; fi
CURIO_BUILD_SH=1

# shellcheck source=common.sh
. "${CURIO_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/common.sh"
# shellcheck source=discover.sh
. "${CURIO_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/discover.sh"
# shellcheck source=pkgbuild.sh
. "${CURIO_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/pkgbuild.sh"

# Install the makedepends of a PKGBUILD via pacman.
# Resolved from the sourced arch array for the current CARCH.
build_install_deps() {
    local pkgdir="$1" arch="$2"
    local vars makedepends
    vars="$(pkgbuild_source "$pkgdir")"
    makedepends="$(printf '%s\n' "$vars" | awk -F= '/^makedepends=/{print $2}')"
    if [ -z "$makedepends" ]; then
        msg2 "no makedepends declared"
        return 0
    fi
    msg2 "installing makedepends: $makedepends"
    if ! pacman -S --needed --noconfirm --overwrite '*' $makedepends; then
        die "pacman failed installing makedepends for $(basename "$pkgdir")"
    fi
}

# Build a single package for $arch.
# Args: pkgdir arch [extra makepkg args...]
build_one() {
    local pkgdir="$1" arch="$2"; shift 2
    local name
    name="$(basename "$pkgdir")"

    curio_mkdir "$CURIO_PKGDEST" "$CURIO_LOGDEST" "$CURIO_BUILDDIR"

    if ! command -v makepkg >/dev/null 2>&1; then
        die "makepkg not found on PATH"
    fi

    msg "building $name for $arch"

    # Configure makepkg environment. CARCH must match the target arch
    # so makepkg picks the right package filename suffix. For packages
    # whose arch array is 'any', set CARCH=any so the filename uses
    # the -any suffix (the package is architecture-independent).
    local build_arch="$arch"
    local arch_field
    arch_field="$(pkgbuild_source "$pkgdir" | awk -F= '/^arch=/{print $2}')"
    if echo "$arch_field" | grep -qw 'any'; then
        build_arch="any"
    fi
    local env_prefix
    env_prefix=(
        "PKGDEST=$CURIO_PKGDEST"
        "LOGDEST=$CURIO_LOGDEST"
        "BUILDDIR=$CURIO_BUILDDIR"
        "PACKAGER=$CURIO_PACKAGER"
        "PKGEXT=$CURIO_PKGEXT"
        "CARCH=$build_arch"
    )

    # Per-arch makepkg overrides, if any.
    local archconf="$CURIO_ROOT/config/makepkg.$arch.conf"
    [ -f "$archconf" ] || archconf="$CURIO_ROOT/config/makepkg.conf"

    # Run makepkg inside the package directory.
    # --syncdeps: install missing deps via pacman.
    # --noconfirm: never prompt.
    # --skippgpcheck: do not require validpgpkeys (dev env).
    # -f: overwrite existing package files.
    # --holdver: never bump pkgver (we set it in PKGBUILD).
    # --sign: produce a detached .sig next to each package archive.
    #         Requires GPGKEY to point at an imported key.
    local makepkg_args=(--syncdeps --noconfirm --skippgpcheck -f --holdver)
    if [ -n "${CURIO_GPG_KEY_ID:-}" ]; then
        makepkg_args+=(--sign --key "$CURIO_GPG_KEY_ID")
    fi
    # Allow caller to inject --check to run test() / check().
    local extra=("$@")

    # shellcheck disable=SC1091
    (
        set -a
        if [ -f "$archconf" ]; then . "$archconf"; fi
        unset CARCH PKGDEST LOGDEST BUILDDIR PACKAGER PKGEXT GPGKEY
        export "${env_prefix[@]}"
        if [ -n "${CURIO_GPG_KEY_ID:-}" ]; then
            export GPGKEY="$CURIO_GPG_KEY_ID"
        fi
        cd "$pkgdir"
        exec makepkg "${makepkg_args[@]}" "${extra[@]}"
    )
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        error "makepkg exited $rc for $name ($arch)"
        error "logs are under $CURIO_LOGDEST"
        return "$rc"
    fi

    # Collect the produced package files. For arch-specific packages,
    # filter by the target arch. For 'any' packages, look for -any.
    local produced=0 f
    shopt -s nullglob
    for f in "$CURIO_PKGDEST"/*-"$build_arch"$CURIO_PKGEXT \
             "$CURIO_PKGDEST"/*-"$build_arch"$CURIO_PKGEXT.sig; do
        msg2 "produced: $(basename "$f")"
        produced=$((produced + 1))
    done
    shopt -u nullglob
    if [ "$produced" -eq 0 ]; then
        error "makepkg reported success but no package found for arch $arch"
        error "expected pattern: *-$arch$CURIO_PKGEXT under $CURIO_PKGDEST"
        return 1
    fi
}

# Build every discovered package for $arch (or the host arch if unset).
build_all() {
    local arch="$1" name rc=0
    [ -n "$arch" ] || arch="$(curio_host_arch)"
    curio_arch_enabled "$arch" || die "arch $arch not enabled in config"

    for name in $(discover_list); do
        if ! pkgbuild_supports_arch "$name" "$arch"; then
            msg2 "skipping $name: arch $arch not supported"
            continue
        fi
        if ! build_one "$(discover_dir "$name")" "$arch"; then
            rc=1
        fi
    done
    return $rc
}

# Remove build artifacts for one package or all packages.
build_clean() {
    local name="$1" pat
    if [ -n "$name" ]; then
        pat="$CURIO_PKGDEST/$name"-*
    else
        pat="$CURIO_PKGDEST/*"
    fi
    if [ -d "$CURIO_PKGDEST" ]; then
        # shellcheck disable=SC2086
        rm -fv $pat 2>/dev/null || true
    fi
    if [ -d "$CURIO_BUILDDIR" ]; then
        rm -rfv "$CURIO_BUILDDIR"/* 2>/dev/null || true
    fi
}
