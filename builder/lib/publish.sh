# publish.sh: sync $CURIO_REPODEST to Cloudflare R2 via aws-cli.
# Upload order is chosen to keep the public repo consistent at all times:
#   1. package archives
#   2. .files.tar.gz (and .files symlink target)
#   3. .db.tar.gz    (and .db symlink target)
# If any step fails before the .db upload, the public repo still reflects
# the previous state.

if [ -n "${CURIO_PUBLISH_SH:-}" ]; then return 0; fi
CURIO_PUBLISH_SH=1

# shellcheck source=common.sh
. "${CURIO_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/common.sh"

# Require R2 configuration to be present.
publish_check_config() {
    local missing=0
    [ -n "$CURIO_R2_BUCKET" ]    || { error "CURIO_R2_BUCKET unset";    missing=1; }
    [ -n "$CURIO_R2_ENDPOINT" ]  || { error "CURIO_R2_ENDPOINT unset";  missing=1; }
    [ -n "$CURIO_R2_PUBLIC_URL" ]|| { error "CURIO_R2_PUBLIC_URL unset";missing=1; }
    [ -n "$AWS_ACCESS_KEY_ID" ]     || { error "AWS_ACCESS_KEY_ID env unset";     missing=1; }
    [ -n "$AWS_SECRET_ACCESS_KEY" ] || { error "AWS_SECRET_ACCESS_KEY env unset"; missing=1; }
    return $missing
}

# Resolve a local file under $CURIO_REPODEST/$arch to its R2 object key.
# R2 keys are: $CURIO_REPO_NAME/$arch/<filename>
# The .db and .files symlinks are NOT uploaded; their .tar.gz targets are.
publish_key_for() {
    local arch="$1" file="$2" base
    base="$(basename "$file")"
    printf '%s/%s/%s' "$CURIO_REPO_NAME" "$arch" "$base"
}

# Upload a single file to R2 with a given Cache-Control.
# Args: local_file r2_key cache_control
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

# Publish one architecture's repo directory.
# Upload order: package archives -> package .sig files ->
# .files.tar.gz -> .files.tar.gz.sig -> .db.tar.gz -> .db.tar.gz.sig
# The database is uploaded last so the public repo never references
# packages that have not yet been uploaded.
publish_arch() {
    local arch="$1" src f key
    src="$CURIO_REPODEST/$arch"
    [ -d "$src" ] || die "no repo directory for $arch: $src"

    local pkg_cache="public, max-age=86400"
    local meta_cache="no-cache, no-store, max-age=0, must-revalidate"

    # 1. Package archives and their .sig files.
    shopt -s nullglob
    local pkgs=()
    for f in "$src"/*"$CURIO_PKGEXT"; do
        pkgs+=("$f")
    done
    shopt -u nullglob
    for f in "${pkgs[@]}"; do
        key="$(publish_key_for "$arch" "$f")"
        publish_put "$f" "$key" "$pkg_cache" || return 1
        # Matching .sig, if any.
        if [ -f "$f.sig" ]; then
            publish_put "$f.sig" "$key.sig" "$pkg_cache" || return 1
        fi
    done

    # 2. .files.tar.gz and its .sig
    local files_tar="$src/$CURIO_REPO_NAME.files.tar.gz"
    if [ -f "$files_tar" ]; then
        publish_put "$files_tar" \
            "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.files.tar.gz" \
            "$meta_cache" || return 1
        if [ -f "$files_tar.sig" ]; then
            publish_put "$files_tar.sig" \
                "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.files.tar.gz.sig" \
                "$meta_cache" || return 1
        fi
    fi

    # 3. .db.tar.gz and its .sig (must be last).
    local db_tar="$src/$CURIO_REPO_NAME.db.tar.gz"
    if [ -f "$db_tar" ]; then
        publish_put "$db_tar" \
            "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.db.tar.gz" \
            "$meta_cache" || return 1
        if [ -f "$db_tar.sig" ]; then
            publish_put "$db_tar.sig" \
                "$CURIO_REPO_NAME/$arch/$CURIO_REPO_NAME.db.tar.gz.sig" \
                "$meta_cache" || return 1
        fi
    fi
}

# Publish the repo's public GPG key under curio/curio-dev.pub.asc so
# clients can fetch and import it with pacman-key.
publish_pubkey() {
    local pubkey_file="${CURIO_GPG_PUBKEY_FILE:-}"
    if [ -z "$pubkey_file" ] || [ ! -f "$pubkey_file" ]; then
        return 0
    fi
    local key="$CURIO_REPO_NAME/curio-dev.pub.asc"
    msg2 "uploading $key"
    if ! aws s3api put-object \
            --endpoint-url "$CURIO_R2_ENDPOINT" \
            --bucket "$CURIO_R2_BUCKET" \
            --key "$key" \
            --body "$pubkey_file" \
            --cache-control "public, max-age=86400" \
            --content-type "application/pgp-keys" \
            >/dev/null; then
        error "upload failed: $key"
        return 1
    fi
}

# Verify a single object is reachable through the public URL.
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

# Verify the published repository for $arch is reachable.
publish_verify_arch() {
    local arch="$1"
    publish_verify_object "$arch" "$CURIO_REPO_NAME.db.tar.gz" || return 1
    publish_verify_object "$arch" "$CURIO_REPO_NAME.files.tar.gz" || return 1
    # Verify the db signature too, if signing is enabled.
    if [ -n "${CURIO_GPG_KEY_ID:-}" ]; then
        publish_verify_object "$arch" "$CURIO_REPO_NAME.db.tar.gz.sig" || return 1
    fi
}

# Publish all configured arches that have a repo directory.
publish_all() {
    local arch rc=0
    publish_check_config || return 1

    if ! command -v aws >/dev/null 2>&1; then
        die "aws CLI not found; install with: pacman -S aws-cli"
    fi

    # Publish the repo public key once, if provided.
    if [ -n "${CURIO_GPG_PUBKEY_FILE:-}" ] && [ -f "$CURIO_GPG_PUBKEY_FILE" ]; then
        publish_pubkey || rc=1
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
