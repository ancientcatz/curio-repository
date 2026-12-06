#!/bin/sh
# Curio repository installation script.
#
# Sets up the Curio pacman repository on a Termux system by:
#   1. Verifying the Termux environment
#   2. Asking for user confirmation
#   3. Adding the repository to pacman.conf
#   4. Downloading and verifying the curio-keyring package
#   5. Installing the keyring
#   6. Synchronizing package databases
#   7. Cleaning up temporary files
#
# Usage:
#   curl -fsSL <url>/install.sh | sh
#
# Or download and run locally:
#   sh install.sh

set -eu

# --- Configuration ---------------------------------------------------

REPO_NAME="curio-alpha"
REPO_URL="https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev"
KEYRING_PKG="curio-keyring"
KEYRING_VER="20261205"
KEYRING_REL="0"
GPG_KEY_ID="16644DAA03DD07BC"

# --- Helpers ---------------------------------------------------------

msg()  { printf '==> %s\n' "$*"; }
msg2() { printf '  -> %s\n' "$*"; }
err()  { printf '==> ERROR: %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

cleanup() {
    if [ -n "${TMPDIR:-}" ] && [ -d "$TMPDIR" ]; then
        rm -f "$TMPDIR"/curio-keyring-*.pkg.tar.* \
              "$TMPDIR"/curio-keyring-*.pkg.tar.*.sig \
              "$TMPDIR"/curio-dev.pub.asc 2>/dev/null || true
    fi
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

if ! command -v pacman >/dev/null 2>&1; then
    die "pacman not found on PATH. Install pacman first: pkg install pacman"
fi

if ! command -v pacman-key >/dev/null 2>&1; then
    die "pacman-key not found on PATH. Install pacman first: pkg install pacman"
fi

if ! command -v gpg >/dev/null 2>&1; then
    die "gpg not found on PATH. Install gnupg first: pkg install gnupg"
fi

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64|aarch64) ;;
    *) die "unsupported architecture: $ARCH (only x86_64 and aarch64 are supported)" ;;
esac

msg2 "Termux environment confirmed (PREFIX=$PREFIX, ARCH=$ARCH)"

# --- Step 2: Request confirmation -----------------------------------

msg "This script will:"
msg2 "  - Add the [$REPO_NAME] repository to pacman.conf"
msg2 "  - Download and install the $KEYRING_PKG package"
msg2 "  - Synchronize package databases"
printf 'Proceed? [Y/n] '
read -r ANSWER
case "$ANSWER" in
    ''|[Yy]*) ;;
    *) die "Aborted by user." ;;
esac

# --- Step 3: Configure repository -----------------------------------

CONF="$PREFIX/etc/pacman.conf"

if grep -q "^\[$REPO_NAME\]" "$CONF"; then
    msg "Repository [$REPO_NAME] already exists in pacman.conf"
else
    msg "Adding repository [$REPO_NAME] to pacman.conf..."
    {
        printf '\n[%s]\n' "$REPO_NAME"
        printf 'Server = %s/$repo/$arch\n' "$REPO_URL"
        printf 'SigLevel = Required DatabaseOptional\n'
    } >> "$CONF"
    msg2 "Repository added."
fi

# --- Step 4: Download keyring package -------------------------------

PKG_FILE="${KEYRING_PKG}-${KEYRING_VER}-${KEYRING_REL}-any.pkg.tar.xz"
PKG_URL="${REPO_URL}/${REPO_NAME}/${ARCH}/${PKG_FILE}"
SIG_URL="${PKG_URL}.sig"
PUBKEY_URL="${REPO_URL}/${REPO_NAME}/curio-dev.pub.asc"

DOWNLOAD_DIR="${TMPDIR:-$PREFIX/tmp}"
mkdir -p "$DOWNLOAD_DIR"

msg "Downloading $KEYRING_PKG package..."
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

# --- Step 5: Verify authenticity ------------------------------------

msg "Verifying package authenticity..."

GNUPGHOME="$DOWNLOAD_DIR/.gnupg-curio"
mkdir -p "$GNUPGHOME"
chmod 700 "$GNUPGHOME"
export GNUPGHOME

if ! gpg --batch --import "$DOWNLOAD_DIR/curio-dev.pub.asc" 2>/dev/null; then
    die "Failed to import the Curio public key"
fi

# Trust the key ultimately for verification.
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

# Clean up the temporary GPG home.
rm -rf "$GNUPGHOME" 2>/dev/null || true

# --- Step 6: Install keyring ----------------------------------------

msg "Installing $KEYRING_PKG..."
if ! pacman -U --noconfirm --overwrite '*' "$DOWNLOAD_DIR/$PKG_FILE"; then
    die "Failed to install $KEYRING_PKG"
fi
msg2 "Keyring installed."

# --- Step 7: Synchronize databases ----------------------------------

msg "Synchronizing package databases..."
if ! pacman -Sy; then
    err "pacman -Sy failed, but the keyring was installed."
    err "You may need to run 'pacman -Sy' manually."
    die "Synchronization failed."
fi
msg2 "Databases synchronized."

# --- Done ------------------------------------------------------------

msg "Curio repository setup complete."
msg2 "Repository: [$REPO_NAME]"
msg2 "Server:     $REPO_URL/\$repo/\$arch"
msg2 "Keyring:    $KEYRING_PKG ($GPG_KEY_ID)"
printf '\nYou can now install packages with:\n'
printf '  pacman -S <package-name>\n\n'
exit 0
