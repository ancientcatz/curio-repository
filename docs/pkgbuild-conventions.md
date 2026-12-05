# PKGBUILD conventions

Curio uses standard Arch Linux PKGBUILDs. The Termux docker image
ships `makepkg`, `repo-add`, and `pacman` configured for the Termux
prefix (`/data/data/com.termux/files/usr`).

## Required metadata

Every PKGBUILD must declare:

- `pkgname`: matches the directory name (or the first split-package
  name if `pkgname` is an array).
- `pkgver`: version string, no dashes (use underscores for upstream
  versions with dashes).
- `pkgrel`: integer, bump on each republish of the same upstream
  version.
- `pkgdesc`: short description.
- `arch`: array. Must include at least one Termux target
  (`aarch64`, `arm`, `x86_64`, `i686`) or `any`.

## Termux-specific notes

### Prefix

`$PREFIX` defaults to `/data/data/com.termux/files/usr` inside the
docker image. PKGBUILDs that hardcode `/usr` will not work. Either read
`$PREFIX` from the environment or default it:

```bash
local prefix="${PREFIX:-/data/data/com.termux/files/usr}"
```

### Compiler

Termux ships clang, not gcc. Set `CC=clang CXX=clang++` in `build()`
if the upstream configure script defaults to gcc.

### Position-independent code

Android requires `-fPIC` everywhere. Pass it through `CFLAGS`,
`CXXFLAGS`, and `LDFLAGS`.

### Shell

There is no `/bin/sh` on Android. `$PREFIX/bin/sh` is dash,
`$PREFIX/bin/bash` is bash. Autoconf scripts have `#!/bin/sh` shebangs
that fail; set `CONFIG_SHELL` and `SHELL` to `$PREFIX/bin/bash` and
run `configure` through it explicitly.

### Dependencies

Runtime dependencies must use Termux package names: `libc++` (not
`gcc-libs`), `zlib`, `zstd`. Build dependencies follow the same
convention. `clang`, `make`, `bison`, `flex`, `file`, `binutils`, and
`bsdtar` are common.

### Conflicts with the host package

If the package installs files the host binutils or another system
package already owns, `pacman -U` fails with `exists in filesystem`.
Either remove the conflicting files in `package()` or declare a
`conflicts=` entry.

## Sums

Use `sha256sums`. Bump them after a version bump with `updpkgsums` or
`makepkg -g >> PKGBUILD` followed by manual cleanup.

## Functions

Standard Arch functions: `prepare()`, `build()`, `check()`, `package()`.
For split packages, add `package_<sub>()` per subpackage.

`check()` is not run by default. To enable it for a single build:

```bash
./builder/curio-builder build PKG -- --check
```

## Smoke tests in `package()`

Running the just-installed binary from `$pkgdir` is good practice when
the binary has no runtime deps beyond libc. See the
`arm-none-eabi-binutils` PKGBUILD for an example: it assembles a tiny
Thumb-1 stub and verifies `arm-none-eabi-as` produced a non-empty
object. Use `mktemp -t` so the temp files honor `$TMPDIR`, because
Termux has no `/tmp`.

## Worked example

See `packages/arm-none-eabi-binutils/PKGBUILD`. It is a non-trivial
package (large autotools build, multi-stage `prepare()` patching
libiberty for Bionic, a smoke test in `package()`) and serves as the
integration test case for the builder.
