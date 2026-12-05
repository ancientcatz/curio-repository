#!/usr/bin/env bash
# Inside-container entry point for the build workflow.
# Invoked by .github/workflows/build.yml as:
#   docker run ... termux/termux-docker-pacman bash scripts/dev/build-in-container.sh <build-cmd...>
#
# The workflow handles workspace ownership (chown to uid 1000 before
# docker run, restore after). This script just runs the build.

set -euxo pipefail

# Task requirement: install llvm and binutils before makepkg. Some
# PKGBUILDs need llvm-config or a fresh ld. --overwrite avoids spurious
# conflicts with files shipped by the base image.
pacman -Syu --noconfirm --overwrite "*" llvm binutils

# Curio builder is invoked via `bash` rather than ./builder/curio-builder
# because the shebang #!/usr/bin/env bash does not resolve inside Termux
# (Termux has no /usr/bin/env; it lives at $PREFIX/bin/env).
if [ "$#" -gt 0 ]; then
    bash ./builder/curio-builder "$@"
else
    bash ./builder/curio-builder build-all
fi
