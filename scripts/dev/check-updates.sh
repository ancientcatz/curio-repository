#!/usr/bin/env bash
# check-updates.sh: run nvchecker against all packages and report
# updates. Designed to be called from the repo-update workflow.
#
# Outputs:
#   Sets GITHUB_OUTPUT: update_count, updates
#   Writes JSON to $CURIO_NVCHECKER_JSON (default /tmp/curio-nvchecker.json)
#     Format: {"pkgname": "upstream_version", ...}
#     Consumed by the Go index generator to avoid running nvchecker twice.
#   Prints human-readable status to stdout
#   Exits 0 always (the workflow handles issue creation)

set -euo pipefail

CURIO_ROOT="${CURIO_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
UPDATE_COUNT=0
UPDATES=""
ALL_UPSTREAM=""  # tab-separated "pkgname\tversion" for all packages

for pkgdir in "$CURIO_ROOT"/packages/*/; do
    [ -f "$pkgdir/PKGBUILD" ] || continue
    [ -f "$pkgdir/.nvchecker.toml" ] || continue

    pkgname="$(basename "$pkgdir")"

    # Get current version from PKGBUILD.
    current_ver="$(bash -c ". '$pkgdir/PKGBUILD'; echo \$pkgver" 2>/dev/null)"
    current_rel="$(bash -c ". '$pkgdir/PKGBUILD'; echo \$pkgrel" 2>/dev/null)"

    # Run nvchecker.
    tmp_toml="$(mktemp)"
    tmp_json="$(mktemp)"
    cp "$pkgdir/.nvchecker.toml" "$tmp_toml"

    nvchecker -c "$tmp_toml" -j -l error 2>/dev/null > "$tmp_json" || true

    # Parse JSON output using python3.
    upstream_ver="$(python3 -c "
import json, sys
with open('$tmp_json') as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        try:
            for k, v in json.loads(line).items():
                if isinstance(v, dict) and 'version' in v:
                    print(v['version'])
                    sys.exit(0)
        except:
            pass
" 2>/dev/null || true)"

    rm -f "$tmp_toml" "$tmp_json"

    if [ -z "$upstream_ver" ]; then
        echo "$pkgname: could not determine upstream version"
        continue
    fi

    # Collect for JSON output (all packages, not just updates).
    ALL_UPSTREAM="${ALL_UPSTREAM}${pkgname}"$'\t'"${upstream_ver}"$'\n'

    if [ "$current_ver" != "$upstream_ver" ]; then
        echo "$pkgname: $current_ver-$current_rel -> upstream $upstream_ver (UPDATE AVAILABLE)"
        UPDATES="${UPDATES}- ${pkgname}: ${current_ver} -> ${upstream_ver}
"
        UPDATE_COUNT=$((UPDATE_COUNT + 1))
    else
        echo "$pkgname: $current_ver-$current_rel (up to date)"
    fi
done

# Set GitHub Actions outputs if GITHUB_OUTPUT is set.
if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "update_count=$UPDATE_COUNT" >> "$GITHUB_OUTPUT"
    {
        echo "updates<<EOF"
        echo "$UPDATES"
        echo "EOF"
    } >> "$GITHUB_OUTPUT"
fi

# Write JSON results for the Go index generator.
# This avoids the Go code running nvchecker a second time.
JSON_FILE="${CURIO_NVCHECKER_JSON:-/tmp/curio-nvchecker.json}"
printf '%s' "$ALL_UPSTREAM" | python3 -c "
import json, sys
data = {}
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    parts = line.split('\t')
    if len(parts) == 2:
        data[parts[0]] = parts[1]
with open('$JSON_FILE', 'w') as f:
    json.dump(data, f)
" 2>/dev/null || echo '{}' > "$JSON_FILE"

echo ""
echo "Summary: $UPDATE_COUNT package(s) need updating"
echo "nvchecker JSON: $JSON_FILE"
