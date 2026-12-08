#!/bin/sh
# Curio repository installation script.
#
# Sets up the Curio pacman repository on a Termux system by:
#   1. Verifying the Termux environment and required tools
#   2. Asking for user confirmation
#   3. Detecting which Curio repositories are available
#   4. Adding each available repository to pacman.conf
#   5. Receiving the GPG key via HKP keyserver (pacman-key --recv-key)
#   6. Locally signing the key (pacman-key --lsign-key)
#   7. Synchronizing package databases
#
# The public key is fetched from the Curio HKP keyserver at
# https://curio.env.pm/pks/lookup. GPG auto-appends /pks/lookup to
# the keyserver URL, so we pass just the domain.
#
# Usage:
#   curl -fsSL https://curio.env.pm/install.sh | sh

set -eu

# --- Configuration ---------------------------------------------------

R2_URL="https://curio.env.pm"
GPG_KEY_ID="${CURIO_GPG_KEY_ID:-C6623EF4935D02E3}"

# Repositories to probe.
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
    err "pacman.conf not found at $PREFIX/etc/pacman.conf"
    err "This script must be run inside a Termux environment with pacman installed."
    die "Environment verification failed."
fi

for cmd in pacman pacman-key curl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        die "$cmd not found on PATH. Install it with: pkg install pacman"
    fi
done

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64|aarch64) ;;
    *) die "unsupported architecture: $ARCH (only x86_64 and aarch64 are supported)" ;;
esac

msg2 "Termux environment confirmed (PREFIX=$PREFIX, ARCH=$ARCH)"

# --- Step 2: Request confirmation -----------------------------------

msg "This script will:"
msg2 "  - Detect available Curio repositories"
msg2 "  - Add them to pacman.conf"
msg2 "  - Receive and sign the GPG key via HKP keyserver"
msg2 "  - Synchronize package databases"
printf 'Proceed? [Y/n] '
read -r ANSWER
case "$ANSWER" in
    ''|[Yy]*) ;;
    *) die "Aborted by user." ;;
esac

# --- Step 3: Detect available repositories --------------------------

CONF="$PREFIX/etc/pacman.conf"
AVAILABLE_REPOS=""

msg "Detecting available repositories..."

for entry in $REPOS; do
    repo_name="${entry%%:*}"
    db_name="${entry##*:}"
    # Check for the bare .db file (what pacman fetches first).
    db_url="$R2_URL/$repo_name/$ARCH/$db_name.db"
    http_code=$(curl -sS -o /dev/null -w '%{http_code}' "$db_url" || true)
    if [ "$http_code" = "200" ]; then
        msg2 "Found: [$repo_name]"
        AVAILABLE_REPOS="$AVAILABLE_REPOS $repo_name"
    else
        msg2 "Not found: [$repo_name] (HTTP $http_code)"
    fi
done

if [ -z "$AVAILABLE_REPOS" ]; then
    die "No Curio repositories are available for arch=$ARCH"
fi

# --- Step 4: Configure repositories in pacman.conf ------------------

for repo_name in $AVAILABLE_REPOS; do
    if grep -q "^\[$repo_name\]" "$CONF"; then
        msg "Repository [$repo_name] already exists in pacman.conf"
    else
        msg "Adding repository [$repo_name] to pacman.conf..."
        {
            printf '\n[%s]\n' "$repo_name"
            printf 'Server = %s/$repo/$arch\n' "$R2_URL"
        } >> "$CONF"
        msg2 "Repository added."
    fi
done

# --- Step 5: Receive GPG key via HKP keyserver ----------------------
#
# pacman-key --recv-key fetches the key from the HKP keyserver.
# GPG auto-appends /pks/lookup to the keyserver URL, so we pass
# just the domain. The keyserver is implemented as a Cloudflare
# Pages function at /pks/lookup.

msg "Receiving GPG key $GPG_KEY_ID via HKP keyserver..."

if ! pacman-key --recv-key "$GPG_KEY_ID" "hkps://curio.env.pm"; then
    err "pacman-key --recv-key failed."
    err "The HKP keyserver at hkps://curio.env.pm may be unavailable."
    die "Could not receive the GPG key."
fi
msg2 "Key received."

# --- Step 6: Locally sign the key -----------------------------------
#
# Local signing marks the key as trusted so pacman accepts packages
# signed by it.

msg "Locally signing key $GPG_KEY_ID..."

if ! pacman-key --lsign-key "$GPG_KEY_ID"; then
    err "pacman-key --lsign-key failed."
    die "Could not locally sign the GPG key."
fi
msg2 "Key signed and trusted."

# --- Step 7: Synchronize package databases --------------------------

msg "Synchronizing package databases..."
if ! pacman -Sy; then
    err "pacman -Sy failed."
    err "You may need to run 'pacman -Sy' manually."
    die "Synchronization failed."
fi
msg2 "Databases synchronized."

# --- Done ------------------------------------------------------------

msg "Curio repository setup complete."
for repo_name in $AVAILABLE_REPOS; do
    msg2 "Repository: [$repo_name] -> $R2_URL/\$repo/\$arch"
done
msg2 "Key:        $GPG_KEY_ID (received via HKP and locally signed)"
printf '\nYou can now install packages with:\n'
printf '  pacman -S <package-name>\n\n'
exit 0
