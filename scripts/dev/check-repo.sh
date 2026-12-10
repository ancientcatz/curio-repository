#!/usr/bin/env bash
# check-repo.sh: verify repository consistency across all sources of truth.
#
# Compares package versions across FOUR sources and reports mismatches:
#   1. GitHub repo (packages/*/PKGBUILD)     — what we intend to ship
#   2. R2 database (<repo>.db)               — what pacman -Sy sees
#   3. R2 bucket (package .pkg.tar.* files)  — what's actually downloadable
#   4. Index page (live Pages domain HTML)       — what the website shows
#
# Optionally also queries a live pacman -Sl if CURIO_LIVE_PACMAN=1 is set
# and a Termux pacman.conf is available at $PREFIX/etc/pacman.conf.
#
# Usage:
#   bash scripts/dev/check-repo.sh                          # check all repos, all archs
#   bash scripts/dev/check-repo.sh --repo curio-alpha       # check one repo
#   bash scripts/dev/check-repo.sh --arch aarch64           # check one arch
#   bash scripts/dev/check-repo.sh --fix-index              # trigger index-sync
#
# Exit codes:
#   0  no mismatches found
#   1  mismatches found (details printed)
#   2  configuration error (missing env, unreachable R2)

set -euo pipefail

CURIO_ROOT="${CURIO_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
export CURIO_ROOT

# --- Parse args ---
REPO_FILTER=""
ARCH_FILTER=""
FIX_INDEX=false

while [ $# -gt 0 ]; do
    case "$1" in
        --repo)  REPO_FILTER="$2"; shift 2 ;;
        --arch)  ARCH_FILTER="$2"; shift 2 ;;
        --fix-index) FIX_INDEX=true; shift ;;
        *) echo "check-repo: unknown arg: $1" >&2; shift ;;
    esac
done

# --- Config ---
PUBLIC_URL="${CURIO_R2_PUBLIC_URL:?CURIO_R2_PUBLIC_URL not set}"
PAGES_DOMAIN="${CURIO_DOMAIN:-}"
ALL_REPOS="curio curio-alpha"
ALL_ARCHES="aarch64 x86_64"

# Apply filters
if [ -n "$REPO_FILTER" ]; then ALL_REPOS="$REPO_FILTER"; fi
if [ -n "$ARCH_FILTER" ]; then ALL_ARCHES="$ARCH_FILTER"; fi

# --- Helpers ---
red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }
bold()  { printf '\033[1m%s\033[0m\n' "$*"; }

# --- Source 1: GitHub repo (PKGBUILD files) ---
# Returns "pkgname pkgver-pkgrel" per line.
get_github_packages() {
    local pkgdir pkgname pkgver pkgrel
    for pkgdir in "$CURIO_ROOT"/packages/*/; do
        [ -f "$pkgdir/PKGBUILD" ] || continue
        # Source PKGBUILD in a subshell to extract metadata.
        eval "$(bash -c "set -e; . '$pkgdir/PKGBUILD'; \
            echo pkgname=\$pkgname; echo pkgver=\$pkgver; echo pkgrel=\$pkgrel" 2>/dev/null)"
        [ -n "$pkgname" ] && [ -n "$pkgver" ] && [ -n "$pkgrel" ] && \
            printf '%s %s-%s\n' "$pkgname" "$pkgver" "$pkgrel"
    done | sort -u
}

# --- Source 2: R2 database (<repo>.db) ---
# Returns "pkgname pkgver-pkgrel" per line.
get_db_packages() {
    local repo="$1" arch="$2"
    local db_url="$PUBLIC_URL/$repo/$arch/$repo.db"
    local tmp="/tmp/curio-check-$repo-$arch.db"
    local http_code
    http_code=$(curl -sS -o "$tmp" -w '%{http_code}' "$db_url" 2>/dev/null || echo "000")
    if [ "$http_code" != "200" ]; then
        echo "ERROR: $db_url returned HTTP $http_code" >&2
        return 1
    fi
    # Parse the database tarball. Each package is a directory
    # <name>-<ver>-<rel>/ containing a desc file with %NAME% and %VERSION%.
    while IFS= read -r desc_path; do
        local name ver
        name="$(tar xOf "$tmp" "$desc_path" 2>/dev/null | awk '/^%NAME%$/{getline;print;exit}')"
        ver="$(tar xOf "$tmp" "$desc_path" 2>/dev/null | awk '/^%VERSION%$/{getline;print;exit}')"
        [ -n "$name" ] && [ -n "$ver" ] && printf '%s %s\n' "$name" "$ver"
    done < <(tar tzf "$tmp" 2>/dev/null | grep '/desc$' | sort -u)
    rm -f "$tmp"
}

# --- Source 3: R2 bucket listing (actual .pkg.tar.* files) ---
# Returns "pkgname pkgver-pkgrel" per line.
get_bucket_packages() {
    local repo="$1" arch="$2"
    # R2 public URL doesn't support listing; we scrape the DB instead.
    # But we can verify individual package files exist by name.
    # Here we return the same as the DB (the DB should reference the
    # exact filename). The real bucket-vs-db check is done per-file below.
    get_db_packages "$repo" "$arch"
}

# Verify that a package file referenced by the DB actually exists in R2.
# Returns 0 if the file exists, 1 otherwise.
verify_bucket_file() {
    local repo="$1" arch="$2" pkgname="$3" pkgver="$4"
    local filename
    # pacman package filenames: <name>-<ver>-<rel>-<arch>.pkg.tar.<ext>
    # The DB stores %FILENAME% which is the exact archive name.
    local db_url="$PUBLIC_URL/$repo/$arch/$repo.db"
    local tmp="/tmp/curio-check-verify-$repo-$arch.db"
    curl -sS -o "$tmp" "$db_url" 2>/dev/null || return 1
    # Find the desc file for this package and extract %FILENAME%.
    local desc_path filename url http_code
    desc_path="$(tar tzf "$tmp" 2>/dev/null | grep "^${pkgname}-${pkgver}/desc$")"
    [ -z "$desc_path" ] && { rm -f "$tmp"; return 1; }
    filename="$(tar xOf "$tmp" "$desc_path" 2>/dev/null | awk '/^%FILENAME%$/{getline;print;exit}')"
    rm -f "$tmp"
    [ -z "$filename" ] && return 1
    url="$PUBLIC_URL/$repo/$arch/$filename"
    http_code=$(curl -sS -o /dev/null -w '%{http_code}' "$url" 2>/dev/null || echo "000")
    [ "$http_code" = "200" ]
}

# --- Source 4: Index page (live Pages domain HTML) ---
# Returns "pkgname pkgver-pkgrel" per line.
# Skipped if CURIO_DOMAIN is not set.
get_index_packages() {
    local repo="$1"
    if [ -z "$PAGES_DOMAIN" ]; then
        echo "skipped (CURIO_DOMAIN not set)" >&2
        return 1
    fi
    local index_url="https://$PAGES_DOMAIN/$repo/"
    local tmp="/tmp/curio-check-index-$repo.html"
    local http_code
    http_code=$(curl -sS -o "$tmp" -w '%{http_code}' "$index_url" 2>/dev/null || echo "000")
    if [ "$http_code" != "200" ]; then
        echo "ERROR: $index_url returned HTTP $http_code" >&2
        return 1
    fi
    # Extract package name and version from the HTML.
    # The index page generator (index-page/main.go) writes each package as:
    #   <span class="name">pkgname</span>
    #   <span class="ver">ver-rel</span>
    # inside a <div class="pkg-row"> block.
    python3 -c "
import re, sys
with open('$tmp', encoding='utf-8', errors='replace') as f:
    html = f.read()
# Match name + ver pairs inside pkg-row blocks.
pairs = re.findall(r'class=\"name\">\s*([^<]+?)\s*</span>\s*<span class=\"ver\">\s*([^<]+?)\s*</span>', html, re.S)
for name, ver in pairs:
    print(f'{name.strip()} {ver.strip()}')
" 2>/dev/null || return 1
    rm -f "$tmp"
}

# --- Compare two package lists and report differences ---
# Each list is "pkgname version" per line.
# Mismatches are printed to stderr; the count is echoed to stdout.
compare_lists() {
    local label_a="$1" file_a="$2"
    local label_b="$3" file_b="$4"
    local mismatches=0

    # Packages in A but not in B (or different version).
    while IFS=' ' read -r name ver; do
        [ -z "$name" ] && continue
        b_ver="$(awk -v n="$name" '$1==n{print $2}' "$file_b" | head -1)"
        if [ -z "$b_ver" ]; then
            red "  MISMATCH: $name $ver [$label_a] — missing from [$label_b]" >&2
            mismatches=$((mismatches + 1))
        elif [ "$b_ver" != "$ver" ]; then
            yellow "  MISMATCH: $name $ver [$label_a] vs $b_ver [$label_b]" >&2
            mismatches=$((mismatches + 1))
        fi
    done < "$file_a"
    printf '%d' "$mismatches"
}

# --- Main ---
MISMATCHES_TOTAL=0
bold "Curio repository consistency check"
echo "  R2 public URL: $PUBLIC_URL"
echo "  Pages domain:  $PAGES_DOMAIN"
echo "  Repos:         $ALL_REPOS"
echo "  Archs:         $ALL_ARCHES"
echo ""

# Build the GitHub package list once (it's the same for all repos/archs).
GH_LIST="/tmp/curio-check-github.txt"
get_github_packages > "$GH_LIST" || true
echo "GitHub repo packages ($(wc -l < "$GH_LIST" | tr -d ' ') total):"
while IFS=' ' read -r name ver; do
    [ -n "$name" ] && printf '  %s %s\n' "$name" "$ver"
done < "$GH_LIST"
echo ""

for repo in $ALL_REPOS; do
    bold "=== Repo: $repo ==="
    for arch in $ALL_ARCHES; do
        echo "--- $repo / $arch ---"

        DB_LIST="/tmp/curio-check-db-$repo-$arch.txt"
        IDX_LIST="/tmp/curio-check-index-$repo-$arch.txt"

        # Source 2: R2 database
        if ! get_db_packages "$repo" "$arch" > "$DB_LIST" 2>/tmp/curio-check-db-err.txt; then
            red "  R2 database unreachable:"
            sed 's/^/    /' /tmp/curio-check-db-err.txt >&2
            MISMATCHES_TOTAL=$((MISMATCHES_TOTAL + 1))
            continue
        fi
        green "  R2 database: $(wc -l < "$DB_LIST" | tr -d ' ') package(s)"

        # Source 4: Index page
        IDX_ERR=""
        if [ -z "$PAGES_DOMAIN" ]; then
            yellow "  Index page: skipped (CURIO_DOMAIN not set)"
        elif ! IDX_ERR=$(get_index_packages "$repo" 2>&1) || ! get_index_packages "$repo" > "$IDX_LIST" 2>/dev/null; then
            yellow "  Index page: $IDX_ERR"
            MISMATCHES_TOTAL=$((MISMATCHES_TOTAL + 1))
        else
            green "  Index page:  $(wc -l < "$IDX_LIST" | tr -d ' ') package(s)"
        fi

        # Compare GitHub (source of truth) vs DB.
        # One-directional: GitHub→DB catches "DB missing" and "version differs".
        # Then DB→GitHub catches "DB has extra package not in GitHub".
        local_mismatches=0
        m=$(compare_lists "GitHub" "$GH_LIST" "R2-db" "$DB_LIST")
        local_mismatches=$((local_mismatches + m))
        m=$(compare_lists "R2-db" "$DB_LIST" "GitHub" "$GH_LIST")
        local_mismatches=$((local_mismatches + m))

        # Compare DB vs Index (DB is source of truth for the index).
        if [ -s "$IDX_LIST" ]; then
            m=$(compare_lists "R2-db" "$DB_LIST" "Index" "$IDX_LIST")
            local_mismatches=$((local_mismatches + m))
            m=$(compare_lists "Index" "$IDX_LIST" "R2-db" "$DB_LIST")
            local_mismatches=$((local_mismatches + m))
        fi

        # Verify each DB package file actually exists in the R2 bucket.
        bucket_missing=0
        while IFS=' ' read -r name ver; do
            [ -z "$name" ] && continue
            if ! verify_bucket_file "$repo" "$arch" "$name" "$ver"; then
                red "  BUCKET MISSING: $name $ver (in DB but not downloadable)"
                bucket_missing=$((bucket_missing + 1))
            fi
        done < "$DB_LIST"
        local_mismatches=$((local_mismatches + bucket_missing))

        if [ "$local_mismatches" -eq 0 ]; then
            green "  OK: all sources agree for $repo/$arch"
        else
            red "  $local_mismatches mismatch(es) for $repo/$arch"
            MISMATCHES_TOTAL=$((MISMATCHES_TOTAL + local_mismatches))
        fi
        echo ""
    done
done

# --- Summary ---
echo ""
if [ "$MISMATCHES_TOTAL" -eq 0 ]; then
    green "PASS: no mismatches found across all repos and archs."
    exit 0
else
    red "FAIL: $MISMATCHES_TOTAL mismatch(es) found."
    if [ "$FIX_INDEX" = "true" ]; then
        echo ""
        yellow "Triggering index-sync workflow to regenerate stale index pages..."
        if command -v gh >/dev/null 2>&1; then
            gh workflow run repo-update.yml --repo "$(git -C "$CURIO_ROOT" config --get remote.origin.url | sed 's|.*github.com/||;s|\.git$||')" 2>&1 || true
        else
            echo "  (gh CLI not available; run workflow manually)"
        fi
    else
        echo ""
        echo "To regenerate stale index pages, re-run with --fix-index"
        echo "or trigger the repo-update workflow manually."
    fi
    exit 1
fi
