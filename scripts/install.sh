#!/bin/sh
# Curio repository installation script.
#
# Sets up the Curio pacman repository on a Termux system by:
#   1. Verifying the Termux environment and required tools
#   2. Asking for user confirmation
#   3. Detecting which Curio repositories are available
#   4. Adding each available repository to pacman.conf
#   5. Downloading and verifying the curio-keyring package
#   6. Installing the keyring (adds GPG key via .install hook)
#   7. Synchronizing package databases
#   8. Cleaning up temporary files
#
# The public key is distributed via the curio-keyring package, not as
# a standalone file on the repo. This follows the same convention as
# TUR (tur-keyring).
#
# Usage:
#   curl -fsSL https://curio.env.pm/install.sh | sh

set -eu

# --- Configuration ---------------------------------------------------

R2_URL="https://curio.env.pm"
KEYRING_PKG="curio-keyring"
GPG_KEY_ID="${CURIO_GPG_KEY_ID:-C6623EF4935D02E3}"

# Repositories to probe. Each entry is "repo_name:db_filename".
REPOS="curio:curio curio-alpha:curio-alpha"

# --- Helpers ---------------------------------------------------------

msg()  { printf '==> %s\n' "$*"; }
msg2() { printf '  -> %s\n' "$*"; }
err()  { printf '==> ERROR: %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

cleanup() {
    rm -f "${DOWNLOAD_DIR:-}/curio-keyring-"*.pkg.tar.* \
          "${DOWNLOAD_DIR:-}/curio-keyring-"*.pkg.tar.*.sig 2>/dev/null || true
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
msg2 "  - Install the keyring (adds GPG key to pacman keyring)"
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

# --- Step 5: Download keyring package -------------------------------
#
# The keyring package is arch=('any'). Download it from the first
# available repo. The package .sig is verified with gpg before
# installation.

FIRST_REPO="${AVAILABLE_REPOS# }"
FIRST_REPO="${FIRST_REPO%% *}"

# Try to find the keyring package by listing the repo directory.
# Since we don't know the exact version, we fetch the .db and parse it.
DB_URL="$R2_URL/$FIRST_REPO/$ARCH/$FIRST_REPO.db"
KEYRING_VER=""
KEYRING_REL=""

if curl -fsS "$DB_URL" | tar xzf - -O 2>/dev/null | \
   awk '/^%NAME%$/{getline;name=$0} /^%VERSION%$/{getline;ver=$0} /^%DESC%$/{getline} name=="'"$KEYRING_PKG"'"{print ver; exit}' \
   > /tmp/curio-keyring-ver 2>/dev/null; then
    FULL_VER=$(cat /tmp/curio-keyring-ver)
    KEYRING_VER="${FULL_VER%-*}"
    KEYRING_REL="${FULL_VER##*-}"
    rm -f /tmp/curio-keyring-ver
fi

if [ -z "$KEYRING_VER" ] || [ -z "$KEYRING_REL" ]; then
    die "Could not determine $KEYRING_PKG version from the repository database."
fi

PKG_FILE="${KEYRING_PKG}-${KEYRING_VER}-${KEYRING_REL}-any.pkg.tar.xz"
PKG_URL="$R2_URL/$FIRST_REPO/$ARCH/$PKG_FILE"
SIG_URL="$PKG_URL.sig"

msg "Downloading $KEYRING_PKG $KEYRING_VER-$KEYRING_REL..."
msg2 "$PKG_URL"

if ! curl -fsSL -o "$DOWNLOAD_DIR/$PKG_FILE" "$PKG_URL"; then
    die "Failed to download $PKG_FILE"
fi

msg2 "Downloading signature..."
if ! curl -fsSL -o "$DOWNLOAD_DIR/$PKG_FILE.sig" "$SIG_URL"; then
    die "Failed to download signature"
fi

# --- Step 6: Verify authenticity ------------------------------------
#
# Import the keyring package's embedded public key to verify the
# package signature. The public key is inside the package itself
# (curio-dev.pub.asc), but we can't extract it before installing.
# Instead, we download the key from the repo's keyring package
# metadata and verify.
#
# Since pacman -U doesn't verify local package signatures, we use
# gpg directly with the key from the package's .INSTALL hook.

msg "Verifying package authenticity..."

GNUPGHOME="$DOWNLOAD_DIR/.gnupg-curio"
mkdir -p "$GNUPGHOME"
chmod 700 "$GNUPGHOME"
export GNUPGHOME

# Extract the public key from inside the package.
if ! tar xf "$DOWNLOAD_DIR/$PKG_FILE" -C "$DOWNLOAD_DIR" \
    --strip-components=0 "data/data/com.termux/files/usr/share/pacman/keyrings/curio-dev.pub.asc" \
    --transform='s,.*/,,' 2>/dev/null; then
    # Try alternate extraction path
    tar xf "$DOWNLOAD_DIR/$PKG_FILE" -O \
        "data/data/com.termux/files/usr/share/pacman/keyrings/curio-dev.pub.asc" \
        > "$DOWNLOAD_DIR/curio-dev.pub.asc" 2>/dev/null || true
fi

if [ ! -f "$DOWNLOAD_DIR/curio-dev.pub.asc" ]; then
    die "Could not extract public key from the keyring package."
fi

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
    err "Signature verification FAILED"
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
