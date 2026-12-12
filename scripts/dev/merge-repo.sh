#!/usr/bin/env bash
# merge-repo.sh: merge staged packages into the public R2 repo.
#
# This script implements the decoupled publish pipeline:
#   1. List packages in the R2 staging prefix (staging/<repo>/<arch>/)
#   2. Download them to a local working directory
#   3. Download the existing public .db from R2
#   4. Run repo-add to merge new packages into the database
#   5. Sign packages + database with gpg --detach-sign
#   6. Upload everything to the public R2 prefix
#   7. Prune old package versions
#   8. Delete staging objects
#   9. Write DEPLOYED_SHA for change detection
#
# Environment variables:
#   CURIO_R2_BUCKET     — R2 bucket name
#   CURIO_R2_ENDPOINT   — R2 S3 endpoint URL
#   CURIO_R2_PUBLIC_URL — R2 public URL (for downloading existing db)
#   CURIO_REPO_NAME     — repository name (curio or curio-alpha)
#   CURIO_GPG_KEY_ID    — GPG key ID for signing
#   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION
#
# Usage:
#   bash scripts/dev/merge-repo.sh [--repo <name>] [--arch <arch>...]
#   If no --arch is given, processes all arches (aarch64 x86_64).

set -euo pipefail

CURIO_ROOT="${CURIO_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"

# --- Parse args ---
REPO_NAME="${CURIO_REPO_NAME:-curio-alpha}"
ARCHES=""
while [ $# -gt 0 ]; do
    case "$1" in
        --repo) REPO_NAME="$2"; shift 2 ;;
        --arch) ARCHES="$ARCHES $2"; shift 2 ;;
        *) shift ;;
    esac
done
[ -z "$ARCHES" ] && ARCHES="aarch64 x86_64"

# --- Config ---
BUCKET="${CURIO_R2_BUCKET:?CURIO_R2_BUCKET not set}"
ENDPOINT="${CURIO_R2_ENDPOINT:?CURIO_R2_ENDPOINT not set}"
PUBLIC_URL="${CURIO_R2_PUBLIC_URL:?CURIO_R2_PUBLIC_URL not set}"
KEY_ID="${CURIO_GPG_KEY_ID:-}"
PKGEXT=".pkg.tar.xz"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# Track staging keys across all arches for cleanup on failure.
STAGING_KEYS_ALL=""

# --- Helpers ---
msg()    { printf '==> %s\n' "$*"; }
msg2()   { printf '  -> %s\n' "$*"; }
warning(){ printf '==> WARNING: %s\n' "$*" >&2; }
error()  { printf '==> ERROR: %s\n' "$*" >&2; }
die()    { error "$*"; exit 1; }

s3_list() {
    # List objects under a prefix. Returns keys, one per line.
    local prefix="$1"
    aws s3api list-objects-v2 \
        --endpoint-url "$ENDPOINT" \
        --bucket "$BUCKET" \
        --prefix "$prefix" \
        --query 'Contents[].Key' \
        --output text 2>/dev/null | tr '\t' '\n' | sort -u
}

s3_download() {
    # Download an object to a local path.
    local key="$1" dest="$2"
    aws s3api get-object \
        --endpoint-url "$ENDPOINT" \
        --bucket "$BUCKET" \
        --key "$key" \
        "$dest" >/dev/null 2>&1
}

s3_upload() {
    # Upload a local file to an R2 key with cache control.
    local local_file="$1" key="$2" cache="$3"
    aws s3api put-object \
        --endpoint-url "$ENDPOINT" \
        --bucket "$BUCKET" \
        --key "$key" \
        --body "$local_file" \
        --cache-control "$cache" \
        >/dev/null 2>&1
}

s3_delete() {
    # Delete an object.
    local key="$1"
    aws s3api delete-object \
        --endpoint-url "$ENDPOINT" \
        --bucket "$BUCKET" \
        --key "$key" \
        >/dev/null 2>&1 || true
}

sign_file() {
    # Sign a file with gpg --detach-sign if a key is available.
    local file="$1"
    [ -z "$KEY_ID" ] && return 0
    [ -f "$file.sig" ] && return 0
    gpg --batch --yes --detach-sign --no-armor \
        --local-user "$KEY_ID" \
        --output "$file.sig" "$file" 2>/dev/null
}

# --- Per-arch merge ---
merge_arch() {
    local arch="$1"
    local staging_prefix="staging/$REPO_NAME/$arch/"
    local public_prefix="$REPO_NAME/$arch/"
    local archdir="$WORKDIR/$arch"
    mkdir -p "$archdir"

    msg "Processing $REPO_NAME/$arch"

    # 1. List staging objects.
    local staging_keys
    staging_keys="$(s3_list "$staging_prefix")"
    if [ -z "$staging_keys" ]; then
        msg2 "no staged packages"
        return 0
    fi

    # 2. Download staged packages.
    local key base count=0
    while IFS= read -r key; do
        [ -z "$key" ] && continue
        base="$(basename "$key")"
        s3_download "$key" "$archdir/$base"
        msg2 "downloaded $base from staging"
        count=$((count + 1))
    done <<< "$staging_keys"
    msg2 "$count package(s) from staging"

    # 3. Download existing public database (for merge).
    local db_file="$archdir/$REPO_NAME.db"
    local files_file="$archdir/$REPO_NAME.files"
    local db_tar="$archdir/$REPO_NAME.db.tar.gz"
    local files_tar="$archdir/$REPO_NAME.files.tar.gz"
    local http_code
    http_code=$(curl -sS -o "$db_tar" -w '%{http_code}' \
        "$PUBLIC_URL/$REPO_NAME/$arch/$REPO_NAME.db" 2>/dev/null || echo "000")
    if [ "$http_code" = "200" ] && [ -s "$db_tar" ] && \
       tar tzf "$db_tar" >/dev/null 2>&1; then
        msg2 "downloaded existing database from R2"
        curl -sS -o "$files_tar" \
            "$PUBLIC_URL/$REPO_NAME/$arch/$REPO_NAME.files" \
            2>/dev/null || true
    else
        rm -f "$db_tar" "$files_tar"
        msg2 "no existing database (HTTP $http_code), starting fresh"
    fi

    # 4. Run repo-add to merge (no --sign, plain like termux-pacman).
    local pkgs=()
    shopt -s nullglob
    for f in "$archdir"/*"$PKGEXT"; do
        pkgs+=("$f")
    done
    shopt -u nullglob

    if [ "${#pkgs[@]}" -eq 0 ]; then
        msg2 "no packages to add"
        return 0
    fi

    msg2 "repo-add: ${#pkgs[@]} package(s)"
    rm -f "$db_tar.sig" "$files_tar.sig" "$db_file" "$files_file"
    if ! repo-add "$db_tar" "${pkgs[@]}"; then
        die "repo-add failed for $arch"
    fi

    # Rename to bare .db / .files.
    mv -f "$db_tar" "$db_file"
    mv -f "$files_tar" "$files_file"

    # 5. Sign packages and databases.
    if [ -n "$KEY_ID" ]; then
        msg2 "signing packages and database"
        for f in "$archdir"/*"$PKGEXT"; do
            sign_file "$f"
        done
        sign_file "$db_file"
        sign_file "$files_file"
    fi

    # 6. Upload to public prefix.
    local pkg_cache="public, max-age=86400"
    local meta_cache="no-cache, no-store, max-age=0, must-revalidate"

    for f in "$archdir"/*"$PKGEXT"; do
        base="$(basename "$f")"
        s3_upload "$f" "$public_prefix$base" "$pkg_cache"
        [ -f "$f.sig" ] && s3_upload "$f.sig" "$public_prefix$base.sig" "$pkg_cache"
        msg2 "published $base"
    done

    s3_upload "$db_file" "$public_prefix$REPO_NAME.db" "$meta_cache"
    s3_upload "$files_file" "$public_prefix$REPO_NAME.files" "$meta_cache"
    [ -f "$db_file.sig" ] && s3_upload "$db_file.sig" "$public_prefix$REPO_NAME.db.sig" "$meta_cache"
    [ -f "$files_file.sig" ] && s3_upload "$files_file.sig" "$public_prefix$REPO_NAME.files.sig" "$meta_cache"
    msg2 "database published"

    # 7. Prune old package versions.
    #
    # Only remove packages that have the SAME pkgname as a package being
    # published now, but with a DIFFERENT version. Packages from other
    # PKGBUILDs (not in this staging batch) must be left untouched.
    #
    # Example: if staging has arm-none-eabi-binutils-2.47-18, prune
    # arm-none-eabi-binutils-2.47-16 and -2.47-17, but do NOT prune
    # xmloxide-0.6.0-0 or curio-keyring-20261206-5.
    local existing_keys
    existing_keys="$(s3_list "$public_prefix")"
    if [ -n "$existing_keys" ] && [ "${#pkgs[@]}" -gt 0 ]; then
        # Extract pkgname from each staged package filename.
        # Format: <pkgname>-<ver>-<rel>-<arch>.pkg.tar.xz
        # pkgname is everything before the last -<ver>-<rel>-<arch>.
        declare -A staged_pkgnames
        for f in "${pkgs[@]}"; do
            local base pkgname
            base="$(basename "$f")"
            # Strip .pkg.tar.xz, then strip -<arch>, then strip -<rel>, then strip -<ver>
            # This gives us just the pkgname.
            pkgname="$(echo "$base" | sed -E "s/-[0-9].*-[0-9]+-(${arch}|any)${PKGEXT//./\\.}//")"
            [ -n "$pkgname" ] && staged_pkgnames["$pkgname"]=1
        done

        # Delete existing files whose pkgname matches a staged pkgname
        # but whose full filename doesn't match any staged file.
        declare -A current_files
        for f in "${pkgs[@]}"; do
            current_files["$(basename "$f")"]=1
        done
        while IFS= read -r key; do
            [ -z "$key" ] && continue
            base="$(basename "$key")"
            case "$base" in
                *"$PKGEXT"|*"$PKGEXT.sig")
                    # Skip if this exact file is in the current set.
                    [ -n "${current_files[$base]:-}" ] && continue
                    [ -n "${current_files[${base%.sig}]:-}" ] && continue
                    # Extract pkgname from the existing file.
                    local existing_pkgname
                    existing_pkgname="$(echo "$base" | sed -E "s/-[0-9].*-[0-9]+-(${arch}|any)${PKGEXT//./\\.}(\.sig)?//")"
                    # Only prune if this pkgname is in the staged set.
                    if [ -n "${staged_pkgnames[$existing_pkgname]:-}" ]; then
                        s3_delete "$key"
                        msg2 "pruned old: $base"
                    fi
                    ;;
            esac
        done <<< "$existing_keys"
    fi

    # 8. Delete staging objects.
    while IFS= read -r key; do
        [ -z "$key" ] && continue
        s3_delete "$key"
    done <<< "$staging_keys"
    msg2 "staging cleaned"

    # 9. Coverage gate: verify every staged package has a .sig on public.
    if [ -n "$KEY_ID" ]; then
        for f in "$archdir"/*"$PKGEXT"; do
            base="$(basename "$f")"
            sig_http=$(curl -sS -o /dev/null -w '%{http_code}' \
                "$PUBLIC_URL/$REPO_NAME/$arch/$base.sig" 2>/dev/null || echo "000")
            if [ "$sig_http" != "200" ]; then
                warning "coverage gate: $base.sig not found on R2 (HTTP $sig_http)"
            fi
        done
    fi

    # 10. Coverage gate: verify database has an entry for every PKGBUILD.
    local expected="" actual=""
    if [ -d "$CURIO_ROOT/packages" ]; then
        for pkgdir in "$CURIO_ROOT"/packages/*/; do
            [ -f "$pkgdir/PKGBUILD" ] || continue
            local pname pver prel
            pname=$(bash -c ". '$pkgdir/PKGBUILD'; echo \$pkgname" 2>/dev/null)
            pver=$(bash -c ". '$pkgdir/PKGBUILD'; echo \$pkgver" 2>/dev/null)
            prel=$(bash -c ". '$pkgdir/PKGBUILD'; echo \$pkgrel" 2>/dev/null)
            [ -n "$pname" ] && expected="$expected$pname $pver-$prel\n"
        done
    fi
    # Read actual entries from the database we just generated.
    while IFS= read -r desc_path; do
        [ -z "$desc_path" ] && continue
        local dname dver
        dname=$(tar xOf "$db_file" "$desc_path" 2>/dev/null | awk '/^%NAME%$/{getline;print;exit}')
        dver=$(tar xOf "$db_file" "$desc_path" 2>/dev/null | awk '/^%VERSION%$/{getline;print;exit}')
        [ -n "$dname" ] && actual="$actual$dname $dver\n"
    done < <(tar tzf "$db_file" 2>/dev/null | grep '/desc$' | sort -u)
    if [ -n "$expected" ] && [ -n "$actual" ]; then
        local exp_file="$WORKDIR/expected.tsv" act_file="$WORKDIR/actual.tsv"
        printf '%b' "$expected" | sort > "$exp_file"
        printf '%b' "$actual" | sort > "$act_file"
        if ! diff -q "$exp_file" "$act_file" >/dev/null 2>&1; then
            warning "coverage gate: database entries do not match PKGBUILDs"
            diff -u "$exp_file" "$act_file" >&2 || true
        fi
    fi
}

# --- Main ---
msg "Merging staging into public repo: $REPO_NAME"

if ! command -v repo-add >/dev/null 2>&1; then
    die "repo-add not found on PATH. Install pacman or use pacman-actions."
fi

if ! command -v aws >/dev/null 2>&1; then
    die "aws CLI not found. Install with: pip install awscli"
fi

if [ -n "$KEY_ID" ]; then
    if ! gpg --list-secret-keys "$KEY_ID" >/dev/null 2>&1; then
        warning "GPG key $KEY_ID not in keyring — packages will be unsigned"
        KEY_ID=""
    fi
fi

# Fail-fast: process all arches, but track failures.
# Don't publish DEPLOYED_SHA if any arch failed — this ensures the
# next cron run will retry the merge.
local_rc=0
for arch in $ARCHES; do
    if ! merge_arch "$arch"; then
        error "merge failed for $arch"
        local_rc=1
    fi
done

# Cross-arch consistency check.
# Verify every package has the SAME version across all arches.
# Catches the case where one arch had staging packages but another
# didn't — the merge silently skipped the empty arch, leaving a stale
# version in its database while the other arch got the new version.
if [ "$local_rc" -eq 0 ] && [ -n "$ARCHES" ]; then
    msg "Cross-arch consistency check..."
    declare -A versions_by_pkg
    inconsistent=false
    for arch in $ARCHES; do
        db_url="$PUBLIC_URL/$REPO_NAME/$arch/$REPO_NAME.db"
        http_code=$(curl -sS -o "$WORKDIR/cross-$arch.db" -w '%{http_code}' \
            "$db_url" 2>/dev/null || echo "000")
        if [ "$http_code" != "200" ]; then
            warning "cannot fetch $arch database for cross-check (HTTP $http_code)"
            continue
        fi
        while IFS= read -r desc_path; do
            [ -z "$desc_path" ] && continue
            pname=$(tar xOf "$WORKDIR/cross-$arch.db" "$desc_path" 2>/dev/null | \
                awk '/^%NAME%$/{getline;print;exit}')
            dver=$(tar xOf "$WORKDIR/cross-$arch.db" "$desc_path" 2>/dev/null | \
                awk '/^%VERSION%$/{getline;print;exit}')
            [ -z "$pname" ] && continue
            key="${pname}@${arch}"
            versions_by_pkg["$key"]="$dver"
            # Compare with other arches.
            for other_arch in $ARCHES; do
                [ "$other_arch" = "$arch" ] && continue
                other_key="${pname}@${other_arch}"
                other_ver="${versions_by_pkg[$other_key]:-}"
                if [ -n "$other_ver" ] && [ "$other_ver" != "$dver" ]; then
                    warning "version mismatch: $pname $dver ($arch) vs $other_ver ($other_arch)"
                    inconsistent=true
                fi
            done
        done < <(tar tzf "$WORKDIR/cross-$arch.db" 2>/dev/null | grep '/desc$' | sort -u)
    done
    if [ "$inconsistent" = "true" ]; then
        error "cross-arch version mismatch detected — one or more arches have stale versions"
        error "the merge job published some arches but not others"
        local_rc=1
    else
        msg2 "all arches consistent"
    fi
fi

# Write DEPLOYED_SHA to R2 for change detection.
# Only if merge succeeded and all arches are consistent.
if [ -n "${GITHUB_SHA:-}" ] && [ "$local_rc" -eq 0 ]; then
    sha_file="$WORKDIR/deployed_sha.txt"
    printf '%s\n' "$GITHUB_SHA" > "$sha_file"
    s3_upload "$sha_file" "$REPO_NAME/DEPLOYED_SHA" \
        "no-cache, no-store, max-age=0, must-revalidate"
    msg2 "DEPLOYED_SHA written: $GITHUB_SHA"
fi

if [ "$local_rc" -eq 0 ]; then
    msg "Merge complete."
else
    die "Merge completed with errors."
fi
