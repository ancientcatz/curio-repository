# Cross-Compilation Audit Report

## Current Architecture

### How builds work today

The CI pipeline uses **native builds only** — no cross-compilation occurs.

```
Matrix:
  x86_64  → runner: ubuntu-24.04      → Docker platform: linux/amd64  → native
  aarch64 → runner: ubuntu-24.04-arm  → Docker platform: linux/arm64 → native
```

Each arch builds on its own matching runner, inside a Docker container
whose `--platform` matches the runner's native architecture. Inside the
container, `uname -m` returns the native arch, so `build-in-container.sh`'s
cross-compilation check (`ARCH != HOST_ARCH`) is always false. The
`setup-cross.sh` script is never invoked.

### Cross-compilation infrastructure (exists but unused)

| Component | Status | Purpose |
|---|---|---|
| `scripts/dev/setup-cross.sh` | Present, never called | Downloads target arch's ndk-sysroot, exports CC/CXX/CFLAGS with `--target` and `--sysroot` |
| `config/cross-compile.conf` | Present, never sourced | Fallback CFLAGS for arm and i686 targets |
| `build-in-container.sh` cross section | Present, dead code | Calls `setup-cross.sh` when `ARCH != HOST_ARCH` |
| Docker multi-arch manifest | Working | `linux/amd64` + `linux/arm64` images exist on GHCR |

### Why cross-compilation was originally added

The original design (before the prepare/build split) included arm and
i686 via QEMU emulation. This was dropped because QEMU was too slow.
The matrix was simplified to aarch64 + x86_64, each on native runners.

### Package-specific compilation

| Package | Language | Cross-compilation approach |
|---|---|---|
| arm-none-eabi-binutils | C (makepkg + clang) | Uses `CC=clang CXX=clang++` with `--target=arm-none-eabi`. This is already a cross-compiler (target is ARM bare-metal, not Android). Would need `--target=<triple> --sysroot=<path>` for Android cross. |
| xmloxide | Rust (cargo) | `cargo build --release` with no `--target`. Always builds natively. |
| soulseek-rs | Rust (cargo) | Same — `cargo build --release` with no `--target`. |
| uwu-colors | Rust (cargo) | Same. |
| curio-keyring | Shell (no compilation) | `arch=('any')` — architecture-independent. |

## Findings

### 1. No cross-compilation happens today

Both arches build natively on matching runners. This is correct and
optimal — native builds are faster and produce correct code without
sysroot mismatch risks.

### 2. Cross-compilation infrastructure is dead code

`setup-cross.sh`, `cross-compile.conf`, and the cross-compilation
section of `build-in-container.sh` are never executed. They add
complexity without value. They could be removed, or kept as
documentation for a future single-runner scenario.

### 3. Rust packages cannot cross-compile without changes

Rust cross-compilation requires:
- `cargo build --release --target <triple>` (the `--target` flag)
- The target's Rust standard library (`rustup target add <triple>` or
  `pacman -S rust-std-<triple>`)
- A linker for the target (`clang --target=<triple>` or `ld.lld`)

None of our Rust PKGBUILDs pass `--target` to cargo. They would build
for the host arch even if cross-compilation env vars were set.

### 4. The C/C++ package (arm-none-eabi-binutils) has special handling

This package is itself a cross-compiler (it targets `arm-none-eabi`,
not the host arch). It uses `CC=clang CXX=clang++` with
`--target=arm-none-eabi`. This is orthogonal to our aarch64/x86_64
cross-compilation — the package produces ARM bare-metal binaries
regardless of which Android arch it's built on.

### 5. Two-runner approach is more reliable than cross-compilation

Using `ubuntu-24.04` for x86_64 and `ubuntu-24.04-arm` for aarch64
eliminates the entire class of cross-compilation bugs:
- No sysroot mismatches
- No missing target libraries
- No Rust target stdlib installation
- No linker configuration
- Native compilation speed

The tradeoff is cost: two runner types instead of one. GitHub Actions
provides both at the same per-minute rate.

## Improvement Plan

### Option A: Keep dual native runners (recommended)

**Status quo, no changes needed.**

The current approach is already optimal:
- Both arches build natively on matching runners
- No cross-compilation bugs possible
- Docker multi-arch manifest provides the correct image for each runner
- The `prepare` job ensures both arches build the same pkgrel

**Cleanup**: Remove the dead cross-compilation code:
- Delete `scripts/dev/setup-cross.sh`
- Delete `config/cross-compile.conf`
- Remove the cross-compilation section from `build-in-container.sh`
- Remove `config/cross-compile.conf` references from docs

**Benefit**: Reduces code surface area, eliminates confusion about
whether cross-compilation is active.

### Option B: Single runner with true cross-compilation

**Use case**: If GitHub Actions removes arm64 runners, or if we want
to build all arches on a single runner to reduce cost.

**For C/C++ packages** (arm-none-eabi-binutils):
1. Keep the Docker container running natively (e.g., x86_64)
2. Export `CC="clang --target=aarch64-linux-android --sysroot=<path>"`
3. Download aarch64 ndk-sysroot via `setup-cross.sh`
4. makepkg builds with the cross-compiler
5. Result: aarch64 binary built on x86_64 runner

**For Rust packages** (xmloxide, soulseek-rs, uwu-colors):
1. Install the target Rust stdlib: `rustup target add aarch64-linux-android`
   (or `pacman -S rust-std-aarch64` if Termux ships it)
2. Add `--target` to the build command in each PKGBUILD:
   ```
   cargo build --release --target ${CARGO_TARGET:-}
   ```
3. Set `CARGO_TARGET=aarch64-linux-android` via env var
4. Configure the linker for the target via `.cargo/config.toml`:
   ```toml
   [target.aarch64-linux-android]
   linker = "clang"
   rustflags = ["-C", "link-arg=--target=aarch64-linux-android",
                "-C", "link-arg=--sysroot=/path/to/sysroot"]
   ```

**Complexity**: High. Each package needs Rust target support, linker
configuration, and sysroot management. The Termux Rust package may not
ship cross-target stdlibs. Would need testing.

**Bit-identical output**: Not possible. Cross-compiled binaries differ
from native binaries due to different code paths in the compiler backend
(different instruction scheduling, different default alignment, etc.).
This is expected and acceptable.

### Option C: Single runner with QEMU emulation

**Use case**: Simplest path to single-runner, but slowest.

1. Use `ubuntu-24.04` (x86_64) for both arches
2. For aarch64, run Docker with `--platform=linux/arm64`
3. Docker uses QEMU to emulate arm64 instructions
4. Everything inside the container runs as if on aarch64

**Problem**: QEMU is 5-20x slower than native. Rust compilation of
soulseek-rs (which has many dependencies) could take 30+ minutes under
QEMU vs 2 minutes native. This was the reason QEMU was dropped originally.

**Not recommended** unless native arm64 runners become unavailable.

## Recommendation

**Option A**: Keep the current dual-native-runner approach. Remove the
dead cross-compilation code to reduce confusion. The infrastructure is
already correct — both arches build natively on matching runners, the
`prepare` job eliminates version drift, and the merge job's cross-arch
consistency check catches any remaining issues.

If arm64 runners become unavailable in the future, implement Option B
(Rust cross-compilation) at that time. The `setup-cross.sh` script
provides a starting point for C/C++ cross-compilation; Rust would need
additional work (target stdlibs, `.cargo/config.toml`, PKGBUILD changes).
