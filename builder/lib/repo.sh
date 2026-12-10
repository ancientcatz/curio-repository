# repo.sh: pacman repository database generation via repo-add.
#
# Layout under $CURIO_REPODEST:
#   $CURIO_REPODEST/<arch>/
#       <pkg>-<ver>-<rel>-<arch>.pkg.tar.xz   (copied from PKGDEST)
#       $CURIO_REPO_NAME.db                  (repo-add output, bare)
#       $CURIO_REPO_NAME.files               (repo-add output, bare)
#
# Signing follows the termux-pacman pattern:
#   - makepkg builds WITHOUT --sign (no embedded signatures)
#   - repo-add runs WITHOUT --sign (no %PGPSIG% in database)
#   - All signing (packages + database) is done in the upload job
#     with gpg --detach-sign --no-armor, producing sidecar .sig files
#   - pacman verifies via SigLevel = Required, fetching .sig at install
#
# This eliminates the need for repo_inject_pgpsig() (which was 80 lines
# of fragile awk/tar that corrupted desc files twice).

if [ -n "${CURIO_REPO_SH:-}" ]; then return 0; fi
CURIO_REPO_SH=1

# shellcheck source=common.sh
. "${CURIO_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/common.sh"
# shellcheck source=build.sh
. "${CURIO_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/build.sh"

# Stage built packages for $arch into $CURIO_REPODEST/$arch/.
# Copies package archives (no .sig files — signing happens in the
# upload job, not during build). Packages built with arch=('any')
# are staged in every configured arch directory.
repo_stage() {
    local arch="$1" dest f count=0
    dest="$CURIO_REPODEST/$arch"
    curio_mkdir "$dest"

    shopt -s nullglob
    # Stage package archives for this arch.
    for f in "$CURIO_PKGDEST"/*-"$arch"$CURIO_PKGEXT; do
        local base
        base="$(basename "$f")"
        rm -f "$dest/$base"
        if ln "$f" "$dest/$base" 2>/dev/null; then :
        else cp -f "$f" "$dest/$base"; fi
        count=$((count + 1))
    done
    # Stage 'any' arch packages into this arch directory too.
    for f in "$CURIO_PKGDEST"/*-any$CURIO_PKGEXT; do
        local base
        base="$(basename "$f")"
        rm -f "$dest/$base"
        if ln "$f" "$dest/$base" 2>/dev/null; then :
        else cp -f "$f" "$dest/$base"; fi
        count=$((count + 1))
    done
    shopt -u nullglob
    msg2 "staged $count package(s) for $arch"
    return 0
}

# Generate $CURIO_REPO_NAME.db and .files for $arch.
# repo-add produces <name>.db.tar.gz and <name>.files.tar.gz by
# default; we rename them to the bare <name>.db / <name>.files form.
#
# If an existing database exists on R2, it is downloaded first so
# repo-add can MERGE the new packages into it. This preserves
# packages from previous publishes that were not rebuilt in this run.
#
# repo-add is called WITHOUT --sign. Signing is done separately in
# the upload job with gpg --detach-sign.
repo_generate() {
    local arch="$1" dest db db_tar files_tar
    dest="$CURIO_REPODEST/$arch"
    [ -d "$dest" ] || die "no staged packages for $arch under $dest"

    if ! command -v repo-add >/dev/null 2>&1; then
        die "repo-add not found on PATH"
    fi

    db="$dest/$CURIO_REPO_NAME.db"
    db_tar="$dest/$CURIO_REPO_NAME.db.tar.gz"
    files_tar="$dest/$CURIO_REPO_NAME.files.tar.gz"

    # Download the existing database from R2 so repo-add can merge
    # new packages into it. This preserves packages from previous
    # publishes that were not rebuilt in this run.
    if [ -n "${CURIO_R2_PUBLIC_URL:-}" ]; then
        local existing_db_url="$CURIO_R2_PUBLIC_URL/$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.db"
        local http_code
        http_code=$(curl -sS -o "$db_tar" -w '%{http_code}' "$existing_db_url" 2>/dev/null || echo "000")
        if [ "$http_code" = "200" ] && [ -s "$db_tar" ] && \
           tar tzf "$db_tar" >/dev/null 2>&1; then
            msg2 "downloaded existing database from R2"
            curl -sS -o "$files_tar" \
                "$CURIO_R2_PUBLIC_URL/$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.files" \
                2>/dev/null || true
        else
            rm -f "$db_tar" "$files_tar"
            msg2 "no existing database on R2 (HTTP $http_code), starting fresh"
        fi
    fi

    # Remove any old .sig and bare files.
    rm -f "$db_tar.sig" "$files_tar.sig"
    rm -f "$db" "$dest/$CURIO_REPO_NAME.files"

    # Collect package files in deterministic order.
    local pkgs=()
    shopt -s nullglob
    local f
    for f in "$dest"/*"$CURIO_PKGEXT"; do
        pkgs+=("$f")
    done
    shopt -u nullglob

    if [ "${#pkgs[@]}" -eq 0 ]; then
        warning "no packages to add for $arch; skipping db generation"
        return 0
    fi

    msg "repo-add: $arch (${#pkgs[@]} package(s))"
    # Plain repo-add — no --sign, no --key.
    # Signing is done separately in the upload job with gpg --detach-sign.
    if ! repo-add "$db_tar" "${pkgs[@]}"; then
        die "repo-add failed for $arch"
    fi

    # Rename .db.tar.gz -> .db and .files.tar.gz -> .files (bare form).
    mv -f "$db_tar" "$db"
    mv -f "$files_tar" "$dest/$CURIO_REPO_NAME.files"

    msg2 "generated $CURIO_REPO_NAME.db and $CURIO_REPO_NAME.files"
}

# Generate repository databases for every arch with staged packages.
repo_all() {
    local arch rc=0
    for arch in $CURIO_ARCHES; do
        repo_stage "$arch" || rc=1
        if ! repo_generate "$arch"; then
            rc=1
        fi
    done
    return $rc
}
