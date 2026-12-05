# Curio

A custom Termux package repository built around standard PKGBUILD files.
Packages are built with `makepkg` inside `termux/termux-docker-pacman`
on GitHub Actions, published to Cloudflare R2, and consumed through a
normal pacman configuration.

## Status

Development. The repository currently builds one package
(`arm-none-eabi-binutils`) for `x86_64` as an end-to-end integration
test. Multi-architecture builds, GPG signing, and additional packages
are tracked on the `docs/sessions` branch under TODO.md.

## Repository URL

Development bucket (temporary, will be purged):

    https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev/curio/<arch>/

## Client configuration

Add this to `$PREFIX/etc/pacman.conf` (Termux) or `/etc/pacman.conf`
(host Arch):

```ini
[curio]
Server = https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev/$repo/$arch
SigLevel = Optional
```

`SigLevel = Optional` because the development repository is not GPG
signed. Production will require a published repo key.

Then:

```bash
pacman -Sy
pacman -S arm-none-eabi-binutils
```

## Repository layout

```
packages/<name>/PKGBUILD         One PKGBUILD per package.
builder/                         Bash CLI that wraps makepkg + repo-add.
config/curio.conf                Repo name, arches, R2 endpoints, paths.
.github/workflows/               validate, build, test, publish.
docs/                            User-facing documentation.
```

## Builder

`builder/curio-builder` is the entry point. See
[docs/builder-cli.md](docs/builder-cli.md) for the full reference.

Quick reference:

```
curio-builder list                       List discovered packages.
curio-builder check [PKG]                Validate PKGBUILD(s).
curio-builder build PKG [-- makepkg-args]  Build one package.
curio-builder build-all                  Build every package for host arch.
curio-builder clean [PKG]                Remove build artifacts.
curio-builder repo [ARCH]                Stage packages, generate repo dbs.
curio-builder publish [ARCH]             Sync to R2 and verify the URL.
```

## Adding a package

See [docs/adding-packages.md](docs/adding-packages.md). Summary:

1. Create `packages/<name>/PKGBUILD`.
2. Run `./builder/curio-builder check <name>` locally.
3. Push to `feat/curio-builder`. The `validate` and `build` workflows
   fire automatically.
4. After the `build` workflow succeeds, run `publish` manually with the
   build run id.

## Branch model

- `main`: release branch. No commits until the system is end-to-end
  functional.
- `feat/curio-builder`: implementation branch.
- `docs/sessions`: orphan branch holding session notes, research,
  architecture decisions, and test results. Separate from the
  implementation to keep the implementation tree clean.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
