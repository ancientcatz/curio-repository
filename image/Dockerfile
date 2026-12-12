# Curio builder image
#
# Extends termux/termux-docker-pacman with the host-tool packages
# needed to build PKGBUILDs natively for the Termux pacman repository.
# The base image already ships pacman, pacman-key, makepkg, repo-add,
# gnupg, and core utilities. This layer adds the compilers, build
# tools, compression utilities, and the NDK sysroot needed for both
# native builds and cross-compilation to other Termux arches.
#
# Build (native, multi-arch manifest):
#   docker buildx build \
#     --platform linux/amd64,linux/arm64 \
#     -t ghcr.io/ancientcatz/curio-builder:latest \
#     --push \
#     -f image/Dockerfile .
#
# The base image's multi-arch manifest maps linux/amd64 to the x86_64
# variant and linux/arm64 to the aarch64 variant, so no per-arch tag
# selection is needed here.

FROM termux/termux-docker-pacman:latest

# The base image sets USER 1000:1000, but Docker BuildKit may execute
# RUN instructions as root during multi-platform builds. Explicitly
# switch to the Termux system user so pacman does not refuse with
# "operation blocked, you may not use pacman as root".
USER 1000:1000

# Sync the package database and install the host-tool set in one
# transaction. --needed skips packages already installed by the
# bootstrap. --noconfirm avoids interactive prompts.
#
# Package selection:
#   clang         C/C++/ObjC compiler (Termux has no gcc; clang is a
#                 universal cross-compiler via --target=<triple>)
#   make          GNU Make, runs Makefiles
#   cmake         CMake build-system generator
#   ninja         fast build backend for CMake
#   pkg-config    reports compile/link flags for libraries
#   binutils      ar, ranlib, strip, objdump, nm; also produces the
#                 binutils-cross subpackage for host-side cross tools
#   autoconf      generates configure scripts
#   automake      generates Makefile.in from Makefile.am
#   libtool       shared-library abstraction layer
#   bison         parser generator (yacc-compatible)
#   flex          lexical analyser generator (lex-compatible)
#   gperf         perfect-hash-function generator
#   file          identifies file types via magic; makepkg uses it
#   bsdtar        libarchive tar; makepkg and repo-add use it
#   zstd          Zstandard compression for .tar.zst
#   ccache        compiler cache for faster rebuilds
#   ndk-sysroot   Android NDK headers and runtime stubs for the host
#                 arch; needed by clang for compilation and as the
#                 base for cross-compilation to other arches
#
# xz-utils and gnupg are already in the bootstrap image.
RUN pacman -Sy --noconfirm --needed \
      clang \
      make \
      cmake \
      ninja \
      pkg-config \
      binutils \
      autoconf \
      automake \
      libtool \
      bison \
      flex \
      gperf \
      file \
      bsdtar \
      zstd \
      ccache \
      ndk-sysroot \
      awscli \
      rust \
 && pacman -Scc --noconfirm \
 && rm -rf /data/data/com.termux/files/usr/var/cache/pacman/pkg/*

# pacman -Scc clears the sync databases but does not always remove
# every downloaded .pkg.tar.* from the package cache. The rm -rf
# fallback ensures no cached packages bloat the image layer.

# The base image sets USER 1000:1000 (the Termux system user), PATH,
# HOME, TMPDIR, ANDROID_DATA, ANDROID_ROOT. No override needed.

# Default working directory for bind-mounted builds.
WORKDIR /work

# The base image's entrypoint drops root and execs the command as the
# Termux system user. No entrypoint override needed.
