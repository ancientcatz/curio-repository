#!/usr/bin/env bash
# Inside-container entry point for the integration test workflow.
# Invoked by .github/workflows/packages.yml as:
#   docker run ... ghcr.io/ancientcatz/curio-builder:latest \
#     bash scripts/dev/test-in-container.sh <arch>
#
# Expects built package archives to be present under build/output/.
# Generates repository metadata, registers the repo in pacman.conf,
# then exercises pacman -Sy, -Ss, -Si, -S, and verifies the
# installed packages work. The test is package-agnostic: it detects
# which packages are in the local repo and tests those.

set -euxo pipefail

ARCH="${1:-x86_64}"
PREFIX=/data/data/com.termux/files/usr
CONF="$PREFIX/etc/pacman.conf"

# repo-add uses bsdtar to read package archives. bsdtar and xz-utils
# both ship with the builder image — only install them if missing.
#
# NEVER upgrade them here. The live Termux repo drifts ahead of the
# image (e.g. a newer openssl with a bumped soname, libcrypto.so.4),
# so a targeted upgrade installs a bsdtar linked against libraries
# the image doesn't have:
#   CANNOT LINK EXECUTABLE "bsdtar": library "libcrypto.so.4" not found
# A full `pacman -Syu` fails the same way, just earlier:
#   error: failed to prepare transaction (could not satisfy dependencies)
if ! command -v bsdtar >/dev/null 2>&1 || ! command -v xz >/dev/null 2>&1; then
    pacman -Sy --noconfirm --needed bsdtar xz-utils
fi

# Import the repo public key into the pacman keyring if available.
# SigLevel is always Optional during testing — packages are unsigned
# at this stage (signing happens in the upload job with gpg --detach-sign,
# not during makepkg). Requiring signatures here would fail the test.
SIGLEVEL="Optional"
if [ -n "${CURIO_GPG_KEY_ID:-}" ] && [ -f /tmp/curio.pub.asc ]; then
    pacman-key --add /tmp/curio.pub.asc
    pacman-key --lsign-key "$CURIO_GPG_KEY_ID"
fi

# 1. Generate repository metadata for the target arch.
bash ./builder/curio-builder --arch "$ARCH" repo "$ARCH"

# Validate the generated database is a readable tarball.
DB_FILE="repo/$ARCH/${CURIO_REPO_NAME:-curio}.db"
if [ ! -f "$DB_FILE" ]; then
    echo "ERROR: database file not found: $DB_FILE" >&2
    exit 1
fi
if ! tar tzf "$DB_FILE" >/dev/null 2>&1; then
    echo "ERROR: database is not a valid gzip tarball: $DB_FILE" >&2
    exit 1
fi
echo "--- database validated: $(tar tzf "$DB_FILE" | grep -c '/desc$') entries ---"

echo "--- generated repo tree ---"
find repo -maxdepth 3 \( -type f -o -type l \) -printf "%p\n" | sort

# 2. Register the repository in pacman.conf.
REPO_NAME="${CURIO_REPO_NAME:-curio}"
if ! grep -q "^\[$REPO_NAME\]" "$CONF"; then
    {
        echo ""
        echo "[$REPO_NAME]"
        echo 'Server = file:///work/repo/$arch'
        echo "SigLevel = $SIGLEVEL"
    } >> "$CONF"
fi

# 3. Synchronize the repository database.
pacman -Sy

# 4. Detect which packages are in the local repo AND have their
# .pkg.tar.* file present locally.
#
# The repo DB is merged with the existing R2 database (see
# repo_generate in builder/lib/repo.sh), so it may contain entries
# for packages that were NOT built in this run — their .pkg.tar.*
# files exist on R2 but not in the local /work/repo/$ARCH/ directory.
# Installing those would fail with "Could not open file".
#
# We only test packages whose .pkg.tar.* archive is present locally.
# Parse the %NAME% and %FILENAME% fields from each desc file.
# We publish the bare .db form (no .db.tar.gz variant).
PKG_NAMES=""
while IFS= read -r desc_path; do
    [ -z "$desc_path" ] && continue
    desc_content="$(tar xOf "repo/$ARCH/$REPO_NAME.db" "$desc_path" 2>/dev/null)"
    [ -z "$desc_content" ] && continue
    name="$(echo "$desc_content" | awk '/^%NAME%$/{getline; print; exit}')"
    filename="$(echo "$desc_content" | awk '/^%FILENAME%$/{getline; print; exit}')"
    [ -z "$name" ] || [ -z "$filename" ] && continue
    # Only include packages whose .pkg.tar.* file exists locally.
    if [ -f "repo/$ARCH/$filename" ]; then
        PKG_NAMES="$PKG_NAMES $name"
    else
        echo "--- skipping $name (file $filename not built in this run, only on R2) ---"
    fi
done < <(tar tzf "repo/$ARCH/$REPO_NAME.db" 2>/dev/null | grep '/desc$' | sort -u)

if [ -z "$PKG_NAMES" ]; then
    echo "ERROR: no locally-built packages found in repo database" >&2
    exit 1
fi

PKG_COUNT=$(echo "$PKG_NAMES" | wc -w)
echo "--- found $PKG_COUNT locally-built package(s) to test ---"

# 5. Search and show info for each package.
for pkg in $PKG_NAMES; do
    echo "--- searching for $pkg ---"
    pacman -Ss "$pkg" || true
    echo "--- info for $pkg ---"
    pacman -Si "$pkg" || true
done

# 6. Install all packages from the repo.
for pkg in $PKG_NAMES; do
    echo "--- installing $pkg ---"
    pacman -S --noconfirm --overwrite "*" "$pkg"
done

# 7. Verify installed packages.
for pkg in $PKG_NAMES; do
    echo "--- verifying $pkg ---"
    pacman -Q "$pkg"
done

echo "--- all tests passed ---"

# 8. Package-specific verifications.
#
# For musikcube: verify that plugins are installed at the correct path
# (share/musikcube/plugins/), that the PulseAudio plugin links against
# libpulse, and that the binary is in the right place for plugin
# discovery.
#
# musikcube discovers plugins relative to the executable's directory
# (via /proc/self/exe). The binary at share/musikcube/musikcube looks
# for share/musikcube/plugins/. If plugins are elsewhere, musikcube
# shows "NoOutput" as the only audio driver and the library stays empty.
if pacman -Q musikcube >/dev/null 2>&1; then
    echo "--- musikcube: verifying plugin layout ---"
    MC_DIR="$PREFIX/share/musikcube"

    # The binary must be in share/musikcube/ so it can find plugins/,
    # themes/, and locales/ relative to itself.
    BIN="$MC_DIR/musikcube"
    if [ ! -f "$BIN" ]; then
        echo "ERROR: binary not found at $BIN" >&2
        echo "  musikcube uses /proc/self/exe to find its plugin directory." >&2
        echo "  The binary must be in share/musikcube/ alongside plugins/." >&2
        exit 1
    fi
    echo "  binary: $BIN"

    # libmusikcore.so must be in the same directory (RPATH is $ORIGIN)
    if [ ! -f "$MC_DIR/libmusikcore.so" ]; then
        echo "ERROR: libmusikcore.so not found at $MC_DIR/" >&2
        echo "  The binary's RPATH is \$ORIGIN — it needs libmusikcore.so" >&2
        echo "  in the same directory." >&2
        exit 1
    fi
    echo "  libmusikcore.so: found"

    # Plugins must be in share/musikcube/plugins/
    PLUGIN_DIR="$MC_DIR/plugins"
    if [ ! -d "$PLUGIN_DIR" ]; then
        echo "ERROR: plugin directory not found at $PLUGIN_DIR" >&2
        exit 1
    fi

    PLUGIN_COUNT=$(find "$PLUGIN_DIR" -name "*.so" -type f | wc -l)
    echo "  plugins installed: $PLUGIN_COUNT"
    find "$PLUGIN_DIR" -name "*.so" -type f -printf "    %f\n" | sort

    if [ "$PLUGIN_COUNT" -eq 0 ]; then
        echo "ERROR: no plugins found — musikcube will show NoOutput only" >&2
        exit 1
    fi

    # Verify the PulseAudio plugin exists and links against libpulse
    PULSE_PLUGIN="$PLUGIN_DIR/libpulseout.so"
    if [ ! -f "$PULSE_PLUGIN" ]; then
        echo "ERROR: libpulseout.so not found — PulseAudio output unavailable" >&2
        exit 1
    fi
    echo "  libpulseout.so: found"

    PULSE_LINKS=$(readelf -d "$PULSE_PLUGIN" 2>/dev/null | grep -i "NEEDED" | grep -iE "libpulse|pulse-simple" || true)
    if [ -z "$PULSE_LINKS" ]; then
        echo "ERROR: libpulseout.so does not link against any PulseAudio library" >&2
        readelf -d "$PULSE_PLUGIN" 2>/dev/null | grep "NEEDED" >&2 || true
        exit 1
    fi
    echo "  PulseAudio library links:"
    echo "$PULSE_LINKS" | while read -r line; do echo "    $line"; done

    # Verify the null output plugin exists (basic sanity)
    if [ ! -f "$PLUGIN_DIR/libnullout.so" ]; then
        echo "WARNING: libnullout.so not found — null output unavailable" >&2
    else
        echo "  libnullout.so: found"
    fi

    # Verify no ALSA/PipeWire/PortAudio/sndio plugins were built
    for unwanted in libalsaout.so libpipewireout.so libportaudioout.so libsndioout.so; do
        if [ -f "$PLUGIN_DIR/$unwanted" ]; then
            echo "WARNING: $unwanted was built but should have been disabled" >&2
        fi
    done

    # Verify themes and locales are in the right place
    if [ -d "$MC_DIR/themes" ]; then
        echo "  themes: $(find "$MC_DIR/themes" -name "*.json" | wc -l) files"
    else
        echo "ERROR: themes directory not found at $MC_DIR/themes/" >&2
        exit 1
    fi
    if [ -d "$MC_DIR/locales" ]; then
        echo "  locales: $(find "$MC_DIR/locales" -name "*.json" | wc -l) files"
    else
        echo "ERROR: locales directory not found at $MC_DIR/locales/" >&2
        exit 1
    fi

    # Verify the wrapper script exists and is a script (not raw binary)
    WRAPPER="$PREFIX/bin/musikcube"
    if [ -f "$WRAPPER" ]; then
        echo "  wrapper: $WRAPPER"
        if head -1 "$WRAPPER" | grep -q "^#!"; then
            echo "  wrapper is a script: OK"
        else
            echo "ERROR: $WRAPPER is not a script — should be a wrapper" >&2
            exit 1
        fi
    fi

    # Verify that musikcubed doesn't have hardcoded /tmp paths
    # (patched in prepare() to use GetDataDirectory() instead)
    DAEMON_WRAPPER="$PREFIX/bin/musikcubed"
    if [ -f "$DAEMON_WRAPPER" ]; then
        echo "  daemon wrapper: $DAEMON_WRAPPER"
    fi

    # Check that musikcubed --help runs without crashing (it prints
    # the lockfile path, which should use $TMPDIR or $PREFIX/tmp,
    # not /tmp or ~/.config)
    if [ -f "$MC_DIR/musikcubed" ]; then
        DAEMON_OUTPUT=$(LD_LIBRARY_PATH="$MC_DIR:$PREFIX/lib" "$MC_DIR/musikcubed" --help 2>&1 || true)
        # Check for the old hardcoded /tmp/ path (must be at start of path,
        # not a substring like usr/tmp/)
        if echo "$DAEMON_OUTPUT" | grep -q 'lockfile at: /tmp/'; then
            echo "ERROR: musikcubed still uses hardcoded /tmp/ path" >&2
            echo "  The /tmp path patch was not applied correctly." >&2
            exit 1
        fi
        if echo "$DAEMON_OUTPUT" | grep -q "\.config/musikcube"; then
            echo "ERROR: musikcubed lockfile/log should use \$TMPDIR, not ~/.config" >&2
            exit 1
        fi
        # Verify it uses $TMPDIR or the Termux tmp path
        if echo "$DAEMON_OUTPUT" | grep -qE "usr/tmp|TMPDIR"; then
            echo "  musikcubed lockfile path: uses \$TMPDIR (OK)"
        else
            echo "WARNING: could not verify lockfile uses \$TMPDIR" >&2
            echo "  daemon output: $DAEMON_OUTPUT" >&2
        fi
    fi

    echo "--- musikcube: plugin layout verified ---"
fi
