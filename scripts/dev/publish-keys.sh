#!/usr/bin/env bash
# publish-keys.sh: extract public key metadata from GPG, generate
# index.json, and upload the key and index to R2 under keys/.
#
# Implements the key publication side of the HKP keyserver.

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
# The colon format is:
#   pub:<validity>:<keylength>:<algo>:<created>:<expires>:<...>:<keyid>:...
#   fpr:::::::::<fingerprint>:
#   sub:<validity>:<keylength>:<algo>:<created>:<expires>:<...>:<keyid>:...
#   fpr:::::::::<fingerprint>:
#   uid:<validity>:<...>:<created>:<expires>:<...>:<...>:<...>:<...>:<uid_string>:
#
# The fingerprint is in a separate fpr: record that follows the
# pub:/sub: record.

echo "==> Parsing key metadata..."
COLONS_OUTPUT="$(gpg --with-colons --list-keys "$KEY_ID" 2>/dev/null)"

# Parse using Python for reliable field extraction.
# Export KEY_ID so Python can read it from the environment.
export CURIO_PUBKEY_KEY_ID="$KEY_ID"
python3 << 'PYEOF' > "$TMPDIR_KEYS/index.json"
import json, sys, subprocess, os

key_id = os.environ.get('CURIO_PUBKEY_KEY_ID', '')

output = subprocess.run(
    ['gpg', '--with-colons', '--list-keys', key_id],
    capture_output=True, text=True
)

keys = []
current_pub = None
current_sub = None
current_fpr = None

for line in output.stdout.strip().split('\n'):
    fields = line.split(':')
    rec_type = fields[0]

    if rec_type == 'pub':
        # Save previous key if any.
        if current_pub:
            keys.append(current_pub)
        # fields: pub:validity:keylen:algo:created:expires:...:keyid:...
        current_pub = {
            'fingerprint': '',
            'keyid': fields[4] if len(fields) > 4 else '',
            'algorithm': fields[3] if len(fields) > 3 else '',
            'keylength': fields[2] if len(fields) > 2 else '',
            'created': fields[4] if len(fields) > 4 else '',
            'expires': fields[5] if len(fields) > 5 else '',
            'subkeys': [],
            'uids': []
        }
        # Actually the field layout for pub is:
        # pub:validity:keylen:algo:created:expires:flag:keyid
        # But keyid is in field 4 (0-indexed: index 4)
        # Let me re-parse more carefully.
        # gpg --with-colons pub record:
        # 0: type (pub)
        # 1: validity
        # 2: keylength
        # 3: algo (pubkey algorithm number)
        # 4: keyid (long)
        # 5: created (timestamp)
        # 6: expires (timestamp)
        current_pub = {
            'fingerprint': '',
            'keyid': fields[4] if len(fields) > 4 else '',
            'algorithm': fields[3] if len(fields) > 3 else '',
            'keylength': fields[2] if len(fields) > 2 else '',
            'created': fields[5] if len(fields) > 5 else '',
            'expires': fields[6] if len(fields) > 6 else '',
            'subkeys': [],
            'uids': []
        }
        current_sub = None

    elif rec_type == 'sub':
        current_sub = {
            'fingerprint': '',
            'keyid': fields[4] if len(fields) > 4 else '',
            'algorithm': fields[3] if len(fields) > 3 else '',
            'keylength': fields[2] if len(fields) > 2 else '',
            'created': fields[5] if len(fields) > 5 else '',
            'expires': fields[6] if len(fields) > 6 else '',
        }

    elif rec_type == 'fpr':
        # fields[9] contains the fingerprint.
        fpr = fields[9] if len(fields) > 9 else ''
        if current_sub:
            current_sub['fingerprint'] = fpr
            if current_pub:
                current_pub['subkeys'].append(current_sub)
            current_sub = None
        elif current_pub:
            current_pub['fingerprint'] = fpr

    elif rec_type == 'uid':
        # fields[9] contains the UID string like "Name <email>"
        uid_str = fields[9] if len(fields) > 9 else ''
        name = uid_str
        email = ''
        if '<' in uid_str and '>' in uid_str:
            name = uid_str.split('<')[0].strip()
            email = uid_str.split('<')[1].split('>')[0].strip()
        if current_pub:
            current_pub['uids'].append({
                'name': name,
                'email': email
            })

# Save the last key.
if current_pub:
    keys.append(current_pub)

# Print as JSON.
result = {'keys': keys}
print(json.dumps(result, indent=2))
PYEOF

# Show the generated index.
echo "==> Generated index.json:"
cat "$TMPDIR_KEYS/index.json"

# Extract the primary fingerprint for the filename.
PRIMARY_FP="$(python3 -c "import json; d=json.load(open('$TMPDIR_KEYS/index.json')); print(d['keys'][0]['fingerprint'])" 2>/dev/null || true)"
if [ -z "$PRIMARY_FP" ]; then
    echo "ERROR: could not extract primary fingerprint" >&2
    exit 1
fi

echo "==> Primary fingerprint: $PRIMARY_FP"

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
    --body "$TMPDIR_KEYS/index.json" \
    --cache-control "no-cache, no-store, max-age=0, must-revalidate" \
    --content-type "application/json" \
    >/dev/null

echo "==> Keys published to R2."
echo "  Key: $KEY_ASC_KEY"
echo "  Index: $INDEX_KEY"

# Clean up.
rm -rf "$TMPDIR_KEYS"
