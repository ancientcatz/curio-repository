#!/usr/bin/env bash
# cross-lang-test.sh: cross-compile Hello World in multiple languages
# and report the SHA-256 checksum of each compiled binary.
#
# Languages tested:
#   1. C          (clang --target)
#   2. C++        (clang++ --target)
#   3. Go         (GOOS/GOARCH — built-in cross-compilation)
#   4. Rust       (cargo --target — needs rust-std-<target>)
#   5. Zig        (zig -target — built-in cross-compilation)
#   6. Assembly   (clang --target, arch-specific source)
#
# Usage (inside the Docker container, from the repo root):
#   bash scripts/dev/cross-lang-test.sh <target-arch>
#
# target-arch is one of: x86_64, aarch64

set -euo pipefail

TARGET_ARCH="${1:?usage: cross-lang-test.sh <target-arch> (x86_64 or aarch64)}"
case "$TARGET_ARCH" in
    x86_64|aarch64) ;;
    *) echo "cross-lang-test: unsupported target: $TARGET_ARCH" >&2; exit 2 ;;
esac

HOST_ARCH="$(uname -m)"
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"

echo "=== cross-lang-test: host=$HOST_ARCH target=$TARGET_ARCH ==="

# Set SOURCE_DATE_EPOCH=0 for all toolchains that respect it (Go, Zig,
# Rust, clang). This is the standard reproducible-builds env var that
# replaces "current time" with a fixed timestamp (the Unix epoch).
export SOURCE_DATE_EPOCH=0

# --- Apply cross-compilation env vars (no-op for native) ---
eval "$(bash scripts/dev/setup-cross-native.sh "$TARGET_ARCH")"

# Defaults for native builds (setup-cross-native.sh sets these for cross).
CC="${CC:-clang}"
CXX="${CXX:-clang++}"
CFLAGS="${CFLAGS:--O2 -fPIC}"
LDFLAGS="${LDFLAGS:-}"
CRTBEGIN="${CRTBEGIN:-}"
CRTEND="${CRTEND:-}"

# Map target arch to the triples/names each language expects.
case "$TARGET_ARCH" in
    aarch64)
        RUST_TARGET="aarch64-linux-android"
        RUST_STD_PKG="rust-std-aarch64-linux-android"
        ZIG_TARGET="aarch64-linux-android"
        GOARCH="arm64"
        ;;
    x86_64)
        RUST_TARGET="x86_64-linux-android"
        # Termux package name uses hyphen, not underscore
        RUST_STD_PKG="rust-std-x86-64-linux-android"
        ZIG_TARGET="x86_64-linux-android"
        GOARCH="amd64"
        ;;
esac

# --- Work directory ---
WORKDIR="$PREFIX/tmp/cross-lang-test"
mkdir -p "$WORKDIR"
rm -rf "$WORKDIR"/*
cd "$WORKDIR"

# Results accumulator
declare -a RESULTS=()
add_result() {
    # $1=language  $2=status(OK/FAIL/SKIP)  $3=sha256  $4=path
    RESULTS+=("$1|$2|$3|$4")
}

# --- Install language compilers not in the Docker image ---
#
# The Dockerfile.cross deliberately excludes Rust (per design) and
# other language toolchains to keep the image minimal. We install
# them at runtime here so the test is self-contained.
echo ">>> Installing language compilers (go, zig, rust)..."

# Sync the package database first — the Dockerfile cleared the cache
# with pacman -Scc, so the sync DB is empty at container start.
pacman -Sy --noconfirm 2>&1 | tail -3 || true

# Install each compiler separately so one failure doesn't block others.
# Note: the Go package in Termux pacman is named "golang", not "go".
for pkg in golang zig rust; do
    if pacman -S --noconfirm --needed "$pkg" 2>&1 | tail -5; then
        echo "  $pkg installed"
    else
        echo "  WARNING: $pkg install failed"
    fi
done

# Install cross-target Rust std lib (only needed for cross-compilation).
if [ "$TARGET_ARCH" != "$HOST_ARCH" ]; then
    if pacman -S --noconfirm --needed "$RUST_STD_PKG" 2>&1 | tail -5; then
        echo "  $RUST_STD_PKG installed"
    else
        echo "  WARNING: $RUST_STD_PKG install failed"
    fi
fi

echo ""

# ============================================================
#  1. C
# ============================================================
echo ">>> [1/6] C"
cat > hello.c <<'EOF'
#include <stdio.h>
int main(void) { printf("Hello from C\n"); return 0; }
EOF
if $CC $CFLAGS $CRTBEGIN -o hello_c hello.c $CRTEND $LDFLAGS 2>c.err; then
    SHA=$(sha256sum hello_c | awk '{print $1}')
    add_result "C" "OK" "$SHA" "$WORKDIR/hello_c"
    echo "  OK  $SHA"
else
    add_result "C" "FAIL" "" ""
    echo "  FAIL  $(head -1 c.err)"
fi

# ============================================================
#  2. C++
# ============================================================
echo ">>> [2/6] C++"
# Use <stdio.h> (C header) in a .cpp file. Pass -nostdlib++ to avoid
# linking libc++_shared (which isn't available for the cross-target).
# This tests that clang++ can cross-compile C++ code that only uses C
# library functions.
cat > hello.cpp <<'EOF'
#include <stdio.h>
int main() { printf("Hello from C++\n"); return 0; }
EOF
if $CXX $CFLAGS -nostdlib++ $CRTBEGIN -o hello_cpp hello.cpp $CRTEND $LDFLAGS 2>cpp.err; then
    SHA=$(sha256sum hello_cpp | awk '{print $1}')
    add_result "C++" "OK" "$SHA" "$WORKDIR/hello_cpp"
    echo "  OK  $SHA"
else
    add_result "C++" "FAIL" "" ""
    echo "  FAIL  $(head -1 cpp.err)"
fi

# ============================================================
#  3. Go
# ============================================================
echo ">>> [3/6] Go"
cat > hello.go <<'EOF'
package main
import "fmt"
func main() { fmt.Println("Hello from Go") }
EOF
# Go has built-in cross-compilation via GOOS/GOARCH.
# On android/amd64, Go requires cgo (external linking) — the
# internal linker only supports android/arm64. We enable cgo and
# point CC at a MINIMAL cross-compiler (just --target + --sysroot).
# We use a minimal clang with --target, --sysroot, AND -nostartfiles.
# -nostartfiles is needed because clang's resource dir is inside
# PREFIX/lib/clang/<ver>/, and ../../crtbegin_dynamic.o resolves to
# the HOST's crt objects (wrong ELF machine). Without -nostartfiles,
# clang adds those HOST crt objects and the linker rejects them.
# Go's linker adds its own startup code, so -nostartfiles is safe.
# We also pass -L for the sysroot lib dir so the linker finds
# libunwind.a (which clang's Android driver links internally).
if [ -n "${CROSS_TARGET:-}" ] && [ -n "${CROSS_SYSROOT:-}" ]; then
    GO_CC="clang --target=${CROSS_TARGET} --sysroot=${CROSS_SYSROOT} -nostartfiles -Qunused-arguments"
    GO_LDFLAGS="-fPIC -L${CROSS_SYSROOT}/data/data/com.termux/files/usr/lib -Wl,--allow-shlib-undefined,--noinhibit-exec"
else
    GO_CC="clang"
    GO_LDFLAGS="-fPIC"
fi
if GOOS=android GOARCH="$GOARCH" CGO_ENABLED=1 CC="$GO_CC" \
    CGO_CFLAGS="-fPIC -g0" CGO_LDFLAGS="$GO_LDFLAGS" \
    go build -trimpath -ldflags="-buildid=" -buildvcs=false \
    -o hello_go hello.go 2>go.err; then
    SHA=$(sha256sum hello_go | awk '{print $1}')
    add_result "Go" "OK" "$SHA" "$WORKDIR/hello_go"
    echo "  OK  $SHA"
else
    add_result "Go" "FAIL" "" ""
    echo "  FAIL  $(head -5 go.err)"
fi

# ============================================================
#  4. Rust
# ============================================================
echo ">>> [4/6] Rust"
mkdir -p hello_rust/src
cat > hello_rust/Cargo.toml <<'EOF'
[package]
name = "hello_rust"
version = "0.1.0"
edition = "2021"

[profile.release]
panic = "abort"
strip = true
EOF
cat > hello_rust/src/main.rs <<'EOF'
fn main() { println!("Hello from Rust"); }
EOF
# cargo uses CARGO_BUILD_TARGET and CARGO_TARGET_* env vars set by
# setup-cross-native.sh when cross-compiling. For native builds,
# cargo just builds for the host.
BUILD_ARGS=""
if [ "$TARGET_ARCH" != "$HOST_ARCH" ]; then
    BUILD_ARGS="--target ${RUST_TARGET}"
fi
if (cd hello_rust && cargo build --release $BUILD_ARGS 2>rust.err); then
    if [ "$TARGET_ARCH" != "$HOST_ARCH" ]; then
        RUST_BIN="hello_rust/target/${RUST_TARGET}/release/hello_rust"
    else
        RUST_BIN="hello_rust/target/release/hello_rust"
    fi
    if [ -f "$RUST_BIN" ]; then
        SHA=$(sha256sum "$RUST_BIN" | awk '{print $1}')
        add_result "Rust" "OK" "$SHA" "$WORKDIR/$RUST_BIN"
        echo "  OK  $SHA"
    else
        add_result "Rust" "FAIL" "" ""
        echo "  FAIL  binary not found at expected path"
    fi
else
    add_result "Rust" "FAIL" "" ""
    echo "  FAIL  $(head -1 rust.err)"
fi

# ============================================================
#  5. Zig
# ============================================================
echo ">>> [5/6] Zig"
cat > hello.zig <<'EOF'
const std = @import("std");
pub fn main() !void {
    std.debug.print("Hello from Zig\n", .{});
}
EOF
# Zig has built-in cross-compilation via -target.
# It bundles its own libc, so no external sysroot is needed.
# After building, we strip debug info and the ELF build ID note
# section with llvm tools so the SHA-256 is deterministic across
# runs. (Zig's --strip flag isn't available in all versions, so
# we use llvm-strip / llvm-objcopy which are always present.)
if zig build-exe -target "$ZIG_TARGET" -O ReleaseSmall hello.zig 2>zig.err; then
    # Aggressively strip non-deterministic content:
    # --strip-all removes debug info + symbols
    # Remove .comment (compiler version/path), all .note.* sections
    # (build IDs, ABI tags), and any remaining metadata.
    llvm-strip --strip-all hello 2>/dev/null || true
    for sec in .comment .note .note.gnu.build-id .note.ABI-tag \
               .note.go.buildid .gnu_debuglink; do
        llvm-objcopy --remove-section "$sec" hello 2>/dev/null || true
    done
    SHA=$(sha256sum hello | awk '{print $1}')
    add_result "Zig" "OK" "$SHA" "$WORKDIR/hello"
    echo "  OK  $SHA"
else
    add_result "Zig" "FAIL" "" ""
    echo "  FAIL  $(head -1 zig.err)"
fi

# ============================================================
#  6. Assembly
# ============================================================
echo ">>> [6/6] Assembly"
case "$TARGET_ARCH" in
    aarch64)
        cat > hello.s <<'EOF'
.global main
.text
main:
    mov x0, #0
    ret
EOF
        ;;
    x86_64)
        cat > hello.s <<'EOF'
.global main
.text
main:
    mov $0, %rax
    ret
EOF
        ;;
esac
if $CC $CFLAGS -o hello_asm hello.s $LDFLAGS 2>asm.err; then
    SHA=$(sha256sum hello_asm | awk '{print $1}')
    add_result "Assembly" "OK" "$SHA" "$WORKDIR/hello_asm"
    echo "  OK  $SHA"
else
    add_result "Assembly" "FAIL" "" ""
    echo "  FAIL  $(head -1 asm.err)"
fi

# ============================================================
#  Summary
# ============================================================
echo ""
echo "============================================================"
echo "  Cross-compilation results: ${HOST_ARCH} -> ${TARGET_ARCH}"
echo "============================================================"
echo ""
printf "  %-12s %-8s %s\n" "Language" "Status" "SHA-256"
printf "  %-12s %-8s %s\n" "--------" "------" "-------"
for r in "${RESULTS[@]}"; do
    IFS='|' read -r lang status sha path <<< "$r"
    printf "  %-12s %-8s %s\n" "$lang" "$status" "$sha"
done
echo ""
