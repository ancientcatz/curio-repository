#!/usr/bin/env bash
# publish-keys.sh: extract public key metadata from the GPG secret,
# generate index.json, and upload the key and index to R2 under keys/.
#
# This implements the key publication side of the HKP keyserver:
#   - Extracts the public key in ASCII armor
#   - Parses fingerprints, key IDs, UIDs, subkeys
#   - Generates keys/index.json
#   - Uploads keys/<fingerprint>.asc and keys/index.json to R2
#
# Usage: called from the CI publish job after the GPG key is imported.
# Requires: gpg, aws CLI, CURIO_R2_* and AWS_* env vars set.

set -euo pipefail

KEY_ID="${CURIO_GPG_KEY_ID:-C0154EAA6442F9E1}"
R2_ENDPOINT="${CURIO_R2_ENDPOINT:?CURIO_R2_ENDPOINT required}"
R2_BUCKET="${CURIO_R2_BUCKET:?CURIO_R2_BUCKET required}"
TMPDIR_KEYS="${TMPDIR:-/tmp}/curio-keys"
mkdir -p "$TMPDIR_KEYS"

# --- Extract the public key ---
echo "==> Extracting public key for $KEY_ID..."
gpg --armor --export "$KEY_ID" > "$TMPDIR_KEYS/pub.asc"
if [ ! -s "$TMPDIR_KEYS/pub.asc" ]; then
    echo "ERROR: could not export public key" >&2
    exit 1
fi

# --- Parse key metadata using gpg --with-colons ---
# Format: pub:<fingerprint>:<algorithm>:<keylength>:<created>:<expires>...
#         sub:...
#         uid:...
echo "==> Parsing key metadata..."
COLONS_OUTPUT="$(gpg --with-colons --list-keys "$KEY_ID" 2>/dev/null)"

PRIMARY_FP=""
PRIMARY_KEYID=""
PRIMARY_ALGO=""
PRIMARY_KEYLEN=""
PRIMARY_CREATED=""
PRIMARY_EXPIRES=""
SUBKEYS=""
UIDS=""

while IFS=: read -r type _ fp algo keylen created expires _ _ _ _ rest; do
    case "$type" in
        pub)
            PRIMARY_FP="$fp"
            PRIMARY_KEYID="${fp: -16}"
            PRIMARY_ALGO="$algo"
            PRIMARY_KEYLEN="$keylen"
            PRIMARY_CREATED="$created"
            PRIMARY_EXPIRES="$expires"
            ;;
        sub)
            SUB_KEYID="${fp: -16}"
            SUBKEYS="${SUBKEYS}{\"fingerprint\":\"$fp\",\"keyid\":\"$SUB_KEYID\",\"algorithm\":\"$algo\",\"keylength\":\"$keylen\",\"created\":\"$created\",\"expires\":\"$expires\"},"
            ;;
        uid)
            # rest field contains the UID string like "Name <email>"
            UID_STR="$rest"
            # Parse name and email.
            UID_NAME="$UID_STR"
            UID_EMAIL=""
            if echo "$UID_STR" | grep -q '<.*>'; then
                UID_NAME="$(echo "$UID_STR" | sed 's/ <.*>//' | sed 's/"/\\"/g')"
                UID_EMAIL="$(echo "$UID_STR" | sed 's/.*<\(.*\)>.*/\1/')"
            fi
            UIDS="${UIDS}{\"name\":\"$UID_NAME\",\"email\":\"$UID_EMAIL\"},"
            ;;
    esac
done <<< "$COLONS_OUTPUT"

# Remove trailing commas.
SUBKEYS="${SUBKEYS%,}"
UIDS="${UIDS%,}"

if [ -z "$PRIMARY_FP" ]; then
    echo "ERROR: could not parse primary key fingerprint" >&2
    exit 1
fi

echo "  Primary fingerprint: $PRIMARY_FP"
echo "  Primary key ID: $PRIMARY_KEYID"
echo "  Subkeys: ${SUBKEYS:-none}"
echo "  UIDs: ${UIDS:-none}"

# --- Generate index.json ---
# Also include the primary key in the search index under its keyid.
INDEX_FILE="$TMPDIR_KEYS/index.json"
cat > "$INDEX_FILE" <<ENDJSON
{
  "keys": [
    {
      "fingerprint": "$PRIMARY_FP",
      "keyid": "$PRIMARY_KEYID",
      "algorithm": "$PRIMARY_ALGO",
      "keylength": "$PRIMARY_KEYLEN",
      "created": "$PRIMARY_CREATED",
      "expires": "$PRIMARY_EXPIRES",
      "subkeys": [${SUBKEYS}],
      "uids": [${UIDS}]
    }
  ]
}
ENDJSON

echo "==> Generated index.json:"
cat "$INDEX_FILE"

# --- Upload to R2 ---
KEY_ASC_KEY="keys/${PRIMARY_FP}.asc"
INDEX_KEY="keys/index.json"

echo "==> Uploading $KEY_ASC_KEY to R2..."
aws s3api put-object \
    --endpoint-url "$R2_ENDPOINT" \
    --bucket "$R2_BUCKET" \
    --key "$KEY_ASC_KEY" \
    --body "$TMPDIR_KEYS/pub.asc" \
    --cache-control "public, max-age=86400" \
    --content-type "application/pgp-keys" \
    >/dev/null

echo "==> Uploading $INDEX_KEY to R2..."
aws s3api put-object \
    --endpoint-url "$R2_ENDPOINT" \
    --bucket "$R2_BUCKET" \
    --key "$INDEX_KEY" \
    --body "$INDEX_FILE" \
    --cache-control "no-cache, no-store, max-age=0, must-revalidate" \
    --content-type "application/json" \
    >/dev/null

echo "==> Keys published to R2."
echo "  Key: $KEY_ASC_KEY"
echo "  Index: $INDEX_KEY"

# Clean up.
rm -rf "$TMPDIR_KEYS"
