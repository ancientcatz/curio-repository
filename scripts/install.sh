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

# Termux does not have /tmp at the root by default. Ensure TMPDIR
# points to $PREFIX/tmp so mktemp creates files in the right place.
TMPDIR="${TMPDIR:-$PREFIX/tmp}"
export TMPDIR
mkdir -p "$TMPDIR" 2>/dev/null || true

# --- Step 2: Confirm ------------------------------------------------
#
# When piped (curl | sh), stdin is the script itself, so read must
# use /dev/tty. If /dev/tty is unavailable (CI, no terminal), default
# to proceeding. Set CURIO_ASSUME_YES=1 to skip the prompt entirely.

msg "This script will:"
msg2 "  - Detect and add Curio repositories to pacman.conf"
msg2 "  - Receive and sign the GPG key via HKP keyserver"
msg2 "  - Synchronize package databases"

# Default: show the confirmation prompt.
# Set CURIO_ASSUME_YES=1 to skip it (non-interactive installs).
if [ "${CURIO_ASSUME_YES:-0}" != "1" ]; then
    printf 'Proceed? [Y/n] '
    if [ -t 0 ]; then
        # stdin is a terminal (direct run, not piped)
        read -r ANSWER
    elif [ -c /dev/tty ] && { read -r ANSWER < /dev/tty; } 2>/dev/null; then
        # stdin is piped but /dev/tty is available (curl | sh in a terminal)
        :
    else
        # no tty available (CI, background, etc.) — proceed with default
        ANSWER="y"
        printf 'y\n'
    fi
    case "$ANSWER" in
        ''|[Yy]*) ;;
        *) die "Aborted." ;;
    esac
fi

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

# --- Step 5: Receive GPG key via HKP --------------------------------
#
# pacman-key --recv-key takes the key ID as a positional argument
# and the keyserver via --keyserver. GPG's dirmngr uses the hkps://
# scheme (not https://) and auto-appends /pks/lookup.
#
# FALLBACK: some Termux/Android environments cannot reach the HKP
# keyserver through dirmngr ("No route to host" errors caused by
# DNS/TLS/IPv6 quirks on mobile networks), even though the same URL
# works from a desktop curl. When that happens, download the key
# directly with curl and import it with pacman-key --add. This is the
# same approach Arch's own archlinux-keyring-install uses.

msg "Receiving GPG key $GPG_KEY_ID..."

KEY_RECEIVED=false
RECVKEY_LOG="$(mktemp "$TMPDIR/curio-recvkey.XXXXXX")"
if pacman-key --recv-key "$GPG_KEY_ID" --keyserver "hkps://$CURIO_DOMAIN" 2>"$RECVKEY_LOG"; then
    KEY_RECEIVED=true
    msg2 "Key received via HKP."
else
    err "HKP recv failed (dirmngr log follows):"
    sed 's/^/    /' "$RECVKEY_LOG" >&2 || true
    msg2 "Falling back to direct curl + pacman-key --add..."
    KEY_URL="https://$CURIO_DOMAIN/pks/lookup?op=get&options=mr&search=0x$GPG_KEY_ID"
    KEY_FILE="$(mktemp "$TMPDIR/curio-key.XXXXXX.asc")"
    if curl -fsSL --max-time 30 "$KEY_URL" -o "$KEY_FILE"; then
        if pacman-key --add "$KEY_FILE"; then
            KEY_RECEIVED=true
            msg2 "Key imported via curl fallback."
        else
            err "pacman-key --add rejected the downloaded key."
        fi
        rm -f "$KEY_FILE"
    else
        err "curl fallback also failed: $KEY_URL"
        rm -f "$KEY_FILE"
    fi
fi
rm -f "$RECVKEY_LOG"

[ "$KEY_RECEIVED" = "true" ] || die "Key reception failed. Manual recovery:"
if [ "$KEY_RECEIVED" != "true" ]; then
    printf '  curl -fsSL %s/pks/lookup?op=get&options=mr&search=0x%s | pacman-key --add -\n' \
        "$CURIO_DOMAIN" "$GPG_KEY_ID" >&2
    exit 1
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
