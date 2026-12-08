# publish.sh: sync $CURIO_REPODEST to Cloudflare R2 via aws-cli.
#
# Upload order is chosen to keep the public repo consistent at all times:
#   1. Remove old package versions (only keep latest)
#   2. Upload new package archives + .sig files
#   3. Upload .files.tar.gz + .files (bare) + .sig files
#   4. Upload .db.tar.gz + .db (bare) + .sig files (must be last)
#
# The bare .db and .files files (without .tar.gz extension) are uploaded
# because pacman fetches <repo>.db first and only falls back to
# <repo>.db.tar.gz if that 404s. Without the bare form, pacman -Sy fails.
#
# The pubkey (curio.pub.asc) is NOT uploaded to the repo. The keyring
# is distributed as the curio-keyring package, following the same
# convention as TUR (tur-keyring).

if [ -n "${CURIO_PUBLISH_SH:-}" ]; then return 0; fi
CURIO_PUBLISH_SH=1

. "${CURIO_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/common.sh"

publish_check_config() {
    local missing=0
    [ -n "$CURIO_R2_BUCKET" ]    || { error "CURIO_R2_BUCKET unset";    missing=1; }
    [ -n "$CURIO_R2_ENDPOINT" ]  || { error "CURIO_R2_ENDPOINT unset";  missing=1; }
    [ -n "$CURIO_R2_PUBLIC_URL" ]|| { error "CURIO_R2_PUBLIC_URL unset";missing=1; }
    [ -n "$AWS_ACCESS_KEY_ID" ]     || { error "AWS_ACCESS_KEY_ID env unset";     missing=1; }
    [ -n "$AWS_SECRET_ACCESS_KEY" ] || { error "AWS_SECRET_ACCESS_KEY env unset"; missing=1; }
    return $missing
}

publish_key_for() {
    local arch="$1" file="$2" base
    base="$(basename "$file")"
    printf '%s/%s/%s' "$CURIO_REPO_NAME" "$arch" "$base"
}

publish_put() {
    local local_file="$1" key="$2" cache="$3"
    local bucket="$CURIO_R2_BUCKET"
    if [ ! -f "$local_file" ]; then
        error "publish_put: missing local file $local_file"
        return 1
    fi
    msg2 "uploading $key"
    if ! aws s3api put-object \
            --endpoint-url "$CURIO_R2_ENDPOINT" \
            --bucket "$bucket" \
            --key "$key" \
            --body "$local_file" \
            --cache-control "$cache" \
            >/dev/null; then
        error "upload failed: $key"
        return 1
    fi
}

publish_delete() {
    local key="$1"
    msg2 "deleting old $key"
    aws s3api delete-object \
        --endpoint-url "$CURIO_R2_ENDPOINT" \
        --bucket "$CURIO_R2_BUCKET" \
        --key "$key" \
        >/dev/null 2>&1 || true
}

# List existing package files in R2 for a given arch.
# Returns one key per line, sorted.
publish_list_existing() {
    local arch="$1"
    aws s3api list-objects-v2 \
        --endpoint-url "$CURIO_R2_ENDPOINT" \
        --bucket "$CURIO_R2_BUCKET" \
        --prefix "$CURIO_REPO_NAME/$arch/" \
        --query 'Contents[].Key' \
        --output text 2>/dev/null | tr '\t' '\n' | sort -u
}

# Remove old package versions from R2. Only removes packages that
# have the SAME pkgname as a package being published now, but with a
# different version. Packages from other PKGBUILDs are left untouched.
publish_prune_old() {
    local arch="$1" src
    src="$CURIO_REPODEST/$arch"
    [ -d "$src" ] || return 0

    # Collect pkgnames being published (not full filenames).
    local -a keep_names=()
    shopt -s nullglob
    for f in "$src"/*"$CURIO_PKGEXT"; do
        local base
        base="$(basename "$f")"
        # Extract pkgname: strip -<ver>-<rel>-<arch>.pkg.tar.<ext>
        local pkgname
        pkgname="$(echo "$base" | sed -E "s/-(.*)-(${arch}|any)${CURIO_PKGEXT//./\\.}/\1/")"
        # Strip version-rel from the end.
        pkgname="$(echo "$pkgname" | sed -E 's/-[0-9].*-[0-9]+$//')"
        keep_names+=("$pkgname")
    done
    shopt -u nullglob

    # List existing R2 objects and delete old versions of packages
    # being replaced (same pkgname, different filename).
    local existing
    existing="$(publish_list_existing "$arch")"
    [ -z "$existing" ] && return 0

    local key base pkgname is_replaced is_current
    while IFS= read -r key; do
        [ -z "$key" ] && continue
        base="$(basename "$key")"
        case "$base" in
            *"$CURIO_PKGEXT"|*"$CURIO_PKGEXT.sig")
                # Extract pkgname from existing R2 file.
                pkgname="$(echo "$base" | sed -E "s/-(.*)-(${arch}|any)${CURIO_PKGEXT//./\\.}//" | sed -E 's/-[0-9].*-[0-9]+$//')"
                # Is this pkgname being published now?
                is_replaced=false
                for name in "${keep_names[@]}"; do
                    [ "$pkgname" = "$name" ] && is_replaced=true && break
                done
                # If being replaced, check if this exact file is the new version.
                if [ "$is_replaced" = "true" ]; then
                    is_current=false
                    shopt -s nullglob
                    for f in "$src"/*"$CURIO_PKGEXT"; do
                        local fbase
                        fbase="$(basename "$f")"
                        [ "$base" = "$fbase" ] || [ "$base" = "$fbase.sig" ] && is_current=true && break
                    done
                    shopt -u nullglob
                    [ "$is_current" = "false" ] && publish_delete "$key"
                fi
                ;;
        esac
    done <<< "$existing"
}

publish_arch() {
    local arch="$1" src f key
    src="$CURIO_REPODEST/$arch"
    [ -d "$src" ] || die "no repo directory for $arch: $src"

    local pkg_cache="public, max-age=86400"
    local meta_cache="no-cache, no-store, max-age=0, must-revalidate"

    # 1. Remove old package versions from R2 (only keep latest).
    publish_prune_old "$arch"

    # 2. Upload new package archives and their .sig files.
    shopt -s nullglob
    local pkgs=()
    for f in "$src"/*"$CURIO_PKGEXT"; do
        pkgs+=("$f")
    done
    shopt -u nullglob
    for f in "${pkgs[@]}"; do
        key="$(publish_key_for "$arch" "$f")"
        publish_put "$f" "$key" "$pkg_cache" || return 1
        if [ -f "$f.sig" ]; then
            publish_put "$f.sig" "$key.sig" "$pkg_cache" || return 1
        fi
    done

    # 3. .files.tar.gz + bare .files + .sig files.
    local files_tar="$src/$CURIO_REPO_NAME.files.tar.gz"
    if [ -f "$files_tar" ]; then
        publish_put "$files_tar" \
            "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.files.tar.gz" \
            "$meta_cache" || return 1
        # Bare .files (same content, no .tar.gz extension).
        publish_put "$files_tar" \
            "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.files" \
            "$meta_cache" || return 1
        if [ -f "$files_tar.sig" ]; then
            publish_put "$files_tar.sig" \
                "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.files.tar.gz.sig" \
                "$meta_cache" || return 1
            publish_put "$files_tar.sig" \
                "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.files.sig" \
                "$meta_cache" || return 1
        fi
    fi

    # 4. .db.tar.gz + bare .db + .sig files (must be last).
    local db_tar="$src/$CURIO_REPO_NAME.db.tar.gz"
    if [ -f "$db_tar" ]; then
        publish_put "$db_tar" \
            "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.db.tar.gz" \
            "$meta_cache" || return 1
        # Bare .db (same content, no .tar.gz extension).
        # pacman fetches <repo>.db first; without this, pacman -Sy fails.
        publish_put "$db_tar" \
            "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.db" \
            "$meta_cache" || return 1
        if [ -f "$db_tar.sig" ]; then
            publish_put "$db_tar.sig" \
                "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.db.tar.gz.sig" \
                "$meta_cache" || return 1
            publish_put "$db_tar.sig" \
                "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.db.sig" \
                "$meta_cache" || return 1
        fi
    fi
}

publish_verify_object() {
    local arch="$1" filename="$2" url
    url="$CURIO_R2_PUBLIC_URL/$CURIO_REPO_NAME/$arch/$filename"
    local code
    code="$(curl -sS -o /dev/null -w '%{http_code}' "$url" || echo 000)"
    if [ "$code" != "200" ]; then
        error "verify failed: $url returned HTTP $code"
        return 1
    fi
    msg2 "ok: $url"
}

publish_verify_arch() {
    local arch="$1"
    # Verify the bare .db (what pacman fetches first).
    publish_verify_object "$arch" "$CURIO_REPO_NAME.db" || return 1
    # Verify the .db.tar.gz (fallback).
    publish_verify_object "$arch" "$CURIO_REPO_NAME.db.tar.gz" || return 1
}

publish_all() {
    local arch rc=0
    publish_check_config || return 1

    if ! command -v aws >/dev/null 2>&1; then
        die "aws CLI not found; install with: pacman -S aws-cli"
    fi

    for arch in $CURIO_ARCHES; do
        local src="$CURIO_REPODEST/$arch"
        [ -d "$src" ] || continue
        msg "publishing $arch"
        if ! publish_arch "$arch"; then
            rc=1
            continue
        fi
        publish_verify_arch "$arch" || rc=1
    done
    return $rc
}
