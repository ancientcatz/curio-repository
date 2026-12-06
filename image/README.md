# Curio builder image

A Docker image that extends `termux/termux-docker-pacman` with the
host-tool packages needed to build PKGBUILDs natively for the Curio
Termux pacman repository.

Published to `ghcr.io/ancientcatz/curio-builder` for two architectures:

| Termux arch | Docker platform | Runner            |
|-------------|-----------------|-------------------|
| x86_64      | linux/amd64     | ubuntu-24.04      |
| aarch64     | linux/arm64     | ubuntu-24.04-arm  |

arm and i686 are not built. They require QEMU emulation on x86_64
runners, which is too slow for large C codebases.

## What the image adds

The base `termux/termux-docker-pacman` image already includes pacman,
pacman-key, makepkg, repo-add, repo-remove, gnupg, and core utilities
(bash, coreutils, curl, dash, grep, gzip, sed, tar, xz-utils, etc.).

This image layers on the compilers and build tools that PKGBUILDs
commonly declare as `makedepends`:

| Package    | Purpose                                      |
|------------|----------------------------------------------|
| clang      | C/C++/ObjC compiler (Termux has no gcc)      |
| make       | GNU Make                                     |
| cmake      | CMake build-system generator                 |
| ninja      | fast build backend for CMake                 |
| pkg-config | compile/link flag lookup for libraries       |
| binutils   | ar, ranlib, strip, objdump, nm               |
| autoconf   | generates configure scripts                  |
| automake   | generates Makefile.in from Makefile.am       |
| libtool    | shared-library abstraction                   |
| bison      | parser generator (yacc-compatible)           |
| flex       | lexical analyser generator (lex-compatible)  |
| gperf      | perfect-hash-function generator              |
| file       | file type identification; makepkg uses it    |
| bsdtar     | libarchive tar; makepkg and repo-add use it  |
| zstd       | Zstandard compression for .tar.zst           |
| ccache     | compiler cache for faster rebuilds           |

## Usage

```bash
docker run --rm \
  -v "$PWD:/work" \
  -w /work \
  ghcr.io/ancientcatz/curio-builder:latest \
  bash -c 'pacman -Syu --noconfirm llvm binutils && ./builder/curio-builder build-all'
```

The container runs as the Termux system user (uid 1000:1000). Bind-mount
your workspace and chown it to 1000:1000 before invoking makepkg:

```bash
sudo chown -R 1000:1000 "$PWD"
docker run --rm -v "$PWD:/work" -w /work ghcr.io/ancientcatz/curio-builder:latest ...
sudo chown -R "$(id -u):$(id -g)" "$PWD"
```

## Building locally

```bash
docker buildx build \
  --platform linux/amd64 \
  -t curio-builder:local \
  -f image/Dockerfile \
  .
```

For aarch64, use `--platform linux/arm64` on an arm64 host or with
QEMU emulation.

## Image build workflow

`.github/workflows/image.yml` builds and publishes the image to GHCR
on push to `feat/curio-builder-image` when `image/` changes, and on
manual dispatch. Tags:

- `ghcr.io/ancientcatz/curio-builder:latest` (multi-arch manifest)
- `ghcr.io/ancientcatz/curio-builder:<sha>` (per-commit, multi-arch)

Authentication uses `GITHUB_TOKEN` via `packages: write` permission;
no separate registry token needed.
