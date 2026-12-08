#!/bin/sh
# Curio repository installation script.
#
# Sets up the Curio pacman repository on a Termux system.
#
# Usage:
#   curl -fsSL https://curio.env.pm/install.sh | sh
#
# All URLs are derived from a single domain (CURIO_DOMAIN env var,
# defaults to curio.env.pm). The Pages worker handles routing:
#   /                   → index page
#   /pks/lookup         → HKP keyserver
#   /curio-alpha/...    → R2 repo files
#   /install.sh         → this script (redirect to GitHub)

set -eu

# --- Configuration ---------------------------------------------------

CURIO_DOMAIN="${CURIO_DOMAIN:-curio.env.pm}"
GPG_KEY_ID="${CURIO_GPG_KEY_ID:-C6623EF4935D02E3}"
REPOS="curio:curio curio-alpha:curio-alpha"

# --- Helpers ---------------------------------------------------------

msg()  { printf '==> %s\n' "$*"; }
msg2() { printf '  -> %s\n' "$*"; }
err()  { printf '==> ERROR: %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# --- Step 1: Verify environment -------------------------------------

msg "Verifying Termux environment..."

PREFIX="${PREFIX:-}"
if [ -z "$PREFIX" ] || [ ! -d "$PREFIX/etc" ]; then
    PREFIX="/data/data/com.termux/files/usr"
fi

if [ ! -f "$PREFIX/etc/pacman.conf" ]; then
    die "pacman.conf not found at $PREFIX/etc/pacman.conf. This script must run inside Termux with pacman installed."
fi

for cmd in pacman pacman-key curl; do
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd not found. Install with: pkg install pacman"
done

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64|aarch64) ;;
    *) die "unsupported architecture: $ARCH" ;;
esac

msg2 "Termux confirmed (PREFIX=$PREFIX, ARCH=$ARCH)"

# --- Step 2: Confirm ------------------------------------------------

msg "This script will:"
msg2 "  - Detect and add Curio repositories to pacman.conf"
msg2 "  - Receive and sign the GPG key via HKP keyserver"
msg2 "  - Synchronize package databases"
printf 'Proceed? [Y/n] '
read -r ANSWER
case "$ANSWER" in
    ''|[Yy]*) ;;
    *) die "Aborted." ;;
esac

# --- Step 3: Detect available repos ---------------------------------

CONF="$PREFIX/etc/pacman.conf"
AVAILABLE_REPOS=""

msg "Detecting available repositories..."

for entry in $REPOS; do
    repo_name="${entry%%:*}"
    db_name="${entry##*:}"
    db_url="https://$CURIO_DOMAIN/$repo_name/$ARCH/$db_name.db"
    http_code=$(curl -sS -o /dev/null -w '%{http_code}' "$db_url" || true)
    if [ "$http_code" = "200" ]; then
        msg2 "Found: [$repo_name]"
        AVAILABLE_REPOS="$AVAILABLE_REPOS $repo_name"
    else
        msg2 "Not found: [$repo_name] (HTTP $http_code)"
    fi
done

[ -z "$AVAILABLE_REPOS" ] && die "No Curio repositories available for arch=$ARCH"

# --- Step 4: Configure pacman.conf ----------------------------------

for repo_name in $AVAILABLE_REPOS; do
    if grep -q "^\[$repo_name\]" "$CONF"; then
        msg "Repository [$repo_name] already in pacman.conf"
    else
        msg "Adding [$repo_name] to pacman.conf..."
        {
            printf '\n[%s]\n' "$repo_name"
            printf 'Server = https://%s/$repo/$arch\n' "$CURIO_DOMAIN"
        } >> "$CONF"
        msg2 "Added."
    fi
done

# --- Step 5: Receive GPG key ---------------------------------------
#
# Try pacman-key --recv-key via HKP first. If it fails (IPv6 routing,
# network issues, etc.), fall back to direct HTTPS download and
# manual import via pacman-key --add.

msg "Receiving GPG key $GPG_KEY_ID..."

if pacman-key --recv-key "$GPG_KEY_ID" --keyserver "hkps://$CURIO_DOMAIN"; then
    msg2 "Key received via HKP keyserver."
else
    msg2 "HKP failed, falling back to direct HTTPS download..."
    KEY_FILE="$PREFIX/tmp/curio-key.asc"
    if ! curl -fsSL -o "$KEY_FILE" "https://$CURIO_DOMAIN/pks/lookup?op=get&search=0x${GPG_KEY_ID}"; then
        die "Could not download GPG key from https://$CURIO_DOMAIN"
    fi
    if ! pacman-key --add "$KEY_FILE"; then
        rm -f "$KEY_FILE"
        die "Could not import GPG key."
    fi
    rm -f "$KEY_FILE"
    msg2 "Key received via direct download."
fi

# --- Step 6: Locally sign the key -----------------------------------

msg "Locally signing key $GPG_KEY_ID..."

if ! pacman-key --lsign-key "$GPG_KEY_ID"; then
    die "Local signing failed."
fi
msg2 "Key signed and trusted."

# --- Step 7: Synchronize --------------------------------------------

msg "Synchronizing package databases..."
if ! pacman -Sy; then
    err "pacman -Sy failed. Try manually: pacman -Sy"
    die "Sync failed."
fi
msg2 "Databases synchronized."

# --- Done -----------------------------------------------------------

msg "Curio repository setup complete."
for repo_name in $AVAILABLE_REPOS; do
    msg2 "Repository: [$repo_name] -> https://$CURIO_DOMAIN/\$repo/\$arch"
done
msg2 "Key: $GPG_KEY_ID"
printf '\nInstall packages with:\n  pacman -S <package-name>\n\n'
