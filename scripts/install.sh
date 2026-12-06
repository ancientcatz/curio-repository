#!/bin/sh
# Curio repository installation script.
#
# Sets up the Curio pacman repository on a Termux system by:
#   1. Verifying the Termux environment and required tools
#   2. Asking for user confirmation
#   3. Detecting which Curio repositories are available on R2
#   4. Adding each available repository to pacman.conf
#   5. Downloading and verifying the curio-keyring package
#   6. Installing the keyring
#   7. Synchronizing package databases
#   8. Cleaning up temporary files
#
# Usage:
#   curl -fsSL <url>/install.sh | sh
#
# Or download and run locally:
#   sh install.sh

set -eu

# --- Configuration ---------------------------------------------------

R2_URL="https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev"
KEYRING_PKG="curio-keyring"
KEYRING_VER="20261206"
KEYRING_REL="0"
GPG_KEY_ID="${CURIO_GPG_KEY_ID:-C6623EF4935D02E3}"

# Repositories to probe. Each entry is "repo_name:db_filename".
# The db filename is what pacman fetches from the Server URL.
REPOS="curio:curio curio-alpha:curio-alpha"

# --- Helpers ---------------------------------------------------------

msg()  { printf '==> %s\n' "$*"; }
msg2() { printf '  -> %s\n' "$*"; }
err()  { printf '==> ERROR: %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

cleanup() {
    rm -f "${DOWNLOAD_DIR:-}/curio-keyring-"*.pkg.tar.* \
          "${DOWNLOAD_DIR:-}/curio-keyring-"*.pkg.tar.*.sig \
          "${DOWNLOAD_DIR:-}/curio-dev.pub.asc" 2>/dev/null || true
    rm -rf "${DOWNLOAD_DIR:-}/.gnupg-curio" 2>/dev/null || true
}
trap cleanup EXIT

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

for cmd in pacman pacman-key gpg curl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        die "$cmd not found on PATH. Install it with: pkg install pacman gnupg curl"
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
msg2 "  - Download and verify the $KEYRING_PKG package"
msg2 "  - Install the keyring (adds GPG key $GPG_KEY_ID)"
msg2 "  - Synchronize package databases"
printf 'Proceed? [Y/n] '
read -r ANSWER
case "$ANSWER" in
    ''|[Yy]*) ;;
    *) die "Aborted by user." ;;
esac

# --- Step 3: Detect available repositories --------------------------

DOWNLOAD_DIR="${TMPDIR:-$PREFIX/tmp}"
mkdir -p "$DOWNLOAD_DIR"

CONF="$PREFIX/etc/pacman.conf"
AVAILABLE_REPOS=""

msg "Detecting available repositories..."

for entry in $REPOS; do
    repo_name="${entry%%:*}"
    db_name="${entry##*:}"
    db_url="$R2_URL/$repo_name/$ARCH/$db_name.db.tar.gz"
    http_code=$(curl -sS -o /dev/null -w '%{http_code}' "$db_url" || true)
    if [ "$http_code" = "200" ]; then
        msg2 "Found: [$repo_name] ($db_url)"
        AVAILABLE_REPOS="$AVAILABLE_REPOS $repo_name"
    else
        msg2 "Not found: [$repo_name] (HTTP $http_code)"
    fi
done

if [ -z "$AVAILABLE_REPOS" ]; then
    die "No Curio repositories are available for arch=$ARCH"
fi

# --- Step 4: Configure repositories in pacman.conf ------------------
#
# SigLevel is not specified per-repo; pacman.conf already has a
# default SigLevel in [options] that applies to all repositories.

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

# --- Step 5: Download keyring package -------------------------------
#
# The keyring package is arch=('any') so it is published to every
# arch directory. Download from the first available repo.

FIRST_REPO="${AVAILABLE_REPOS# }"
FIRST_REPO="${FIRST_REPO%% *}"

PKG_FILE="${KEYRING_PKG}-${KEYRING_VER}-${KEYRING_REL}-any.pkg.tar.xz"
PKG_URL="$R2_URL/$FIRST_REPO/$ARCH/$PKG_FILE"
SIG_URL="$PKG_URL.sig"
PUBKEY_URL="$R2_URL/$FIRST_REPO/curio-dev.pub.asc"

msg "Downloading $KEYRING_PKG package from [$FIRST_REPO]..."
msg2 "$PKG_URL"

if ! curl -fsSL -o "$DOWNLOAD_DIR/$PKG_FILE" "$PKG_URL"; then
    die "Failed to download $PKG_FILE from $PKG_URL"
fi

msg2 "Downloading signature..."
if ! curl -fsSL -o "$DOWNLOAD_DIR/$PKG_FILE.sig" "$SIG_URL"; then
    die "Failed to download signature from $SIG_URL"
fi

msg2 "Downloading public key..."
if ! curl -fsSL -o "$DOWNLOAD_DIR/curio-dev.pub.asc" "$PUBKEY_URL"; then
    die "Failed to download public key from $PUBKEY_URL"
fi

# --- Step 6: Verify authenticity ------------------------------------

msg "Verifying package authenticity..."

GNUPGHOME="$DOWNLOAD_DIR/.gnupg-curio"
mkdir -p "$GNUPGHOME"
chmod 700 "$GNUPGHOME"
export GNUPGHOME

if ! gpg --batch --import "$DOWNLOAD_DIR/curio-dev.pub.asc" 2>/dev/null; then
    die "Failed to import the Curio public key"
fi

gpg --batch --yes --command-fd 0 --edit-key "$GPG_KEY_ID" <<EOF 2>/dev/null
trust
5
y
quit
EOF

if ! gpg --batch --verify "$DOWNLOAD_DIR/$PKG_FILE.sig" "$DOWNLOAD_DIR/$PKG_FILE" 2>/dev/null; then
    err "Signature verification FAILED for $PKG_FILE"
    err "The downloaded package may be corrupted or tampered with."
    die "Refusing to install an unverified package."
fi

msg2 "Signature verified successfully."

rm -rf "$GNUPGHOME" 2>/dev/null || true

# --- Step 7: Install keyring ----------------------------------------

msg "Installing $KEYRING_PKG..."
if ! pacman -U --noconfirm --overwrite '*' "$DOWNLOAD_DIR/$PKG_FILE"; then
    die "Failed to install $KEYRING_PKG"
fi
msg2 "Keyring installed. GPG key $GPG_KEY_ID added to pacman keyring."

# --- Step 8: Synchronize databases ----------------------------------

msg "Synchronizing package databases..."
if ! pacman -Sy; then
    err "pacman -Sy failed, but the keyring was installed."
    err "You may need to run 'pacman -Sy' manually."
    die "Synchronization failed."
fi
msg2 "Databases synchronized."

# --- Done ------------------------------------------------------------

msg "Curio repository setup complete."
for repo_name in $AVAILABLE_REPOS; do
    msg2 "Repository: [$repo_name] -> $R2_URL/\$repo/\$arch"
done
msg2 "Keyring:     $KEYRING_PKG (key $GPG_KEY_ID)"
printf '\nYou can now install packages with:\n'
printf '  pacman -S <package-name>\n\n'
exit 0
