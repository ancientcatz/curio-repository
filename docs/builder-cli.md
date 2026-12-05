# Builder CLI reference

`builder/curio-builder` is a bash CLI. Run it from the repository root.

## Synopsis

```
curio-builder [--arch ARCH] [--repo-name NAME] [--packages-dir DIR]
              [--pkgdest DIR] [--repodest DIR]
              <command> [args]
```

Global options must precede the command. Environment variables `CURIO_*`
override `config/curio.conf` and the global options.

## Commands

### `list`

Print the name of every directory under `packages/` that contains a
`PKGBUILD`. One name per line, sorted.

```
$ ./builder/curio-builder list
arm-none-eabi-binutils
```

### `check [PKG ...]`

Validate one or more PKGBUILDs by sourcing each in a clean subshell and
checking that `pkgname`, `pkgver`, `pkgrel`, `pkgdesc`, and `arch` are
present, and that `arch` contains at least one Termux target
(`aarch64`, `arm`, `x86_64`, `i686`, or `any`).

With no argument, validates every discovered package.

Exits non-zero if any package fails validation.

```
$ ./builder/curio-builder check
==> checking arm-none-eabi-binutils
==> all PKGBUILDs valid
```

### `build PKG [-- makepkg-args]`

Build a single package for the host architecture (or the arch passed
via `--arch`).

Steps:

1. Source the PKGBUILD, verify the arch array includes the target.
2. Install `makedepends` via `pacman -S --needed --noconfirm`.
3. Run `makepkg --syncdeps --noconfirm --skippgpcheck -f --holdver`
   inside the package directory, with `PKGDEST`, `LOGDEST`, `BUILDDIR`,
   `PACKAGER`, `PKGEXT`, and `CARCH` exported.
4. Verify at least one `*-<arch>.pkg.tar.*` was produced under
   `PKGDEST`.

Arguments after `--` are passed through to `makepkg`. To run the
`check()` function: `curio-builder build PKG -- --check`.

On failure, build logs remain under `$CURIO_LOGDEST` (default
`build/logs/`). The builder exits non-zero without cleaning up so the
logs can be inspected.

### `build-all`

Build every package whose `arch` array includes the target arch, in
discovery order. Continues past failures so a single broken package
does not hide the state of the rest. Exits non-zero if any build
failed.

### `clean [PKG]`

Remove build artifacts. With a package name, removes only that
package's files from `PKGDEST`. Without, removes everything in
`PKGDEST` and `BUILDDIR`.

### `repo [ARCH]`

Stage built packages into `$CURIO_REPODEST/<arch>/` and run `repo-add`
to generate `curio.db.tar.gz` and `curio.files.tar.gz`.

With an `ARCH` argument, processes only that arch. Without, processes
every arch listed in `CURIO_ARCHES`.

`repo-add` produces both the package database and the files database
in one call. The builder also creates `curio.db` and `curio.files`
symlinks pointing at the `.tar.gz` files, for clients that fetch the
unsuffixed form.

### `publish [ARCH]`

Upload `$CURIO_REPODEST/<arch>/` to Cloudflare R2 via the AWS CLI.
Upload order per arch: package archives, then `curio.files.tar.gz`,
then `curio.db.tar.gz`. After upload, fetches each metadata object
through the public URL and verifies HTTP 200.

Requires these environment variables (set by the publish workflow from
GitHub secrets and variables):

- `AWS_ACCESS_KEY_ID`
- `AWS_SECRET_ACCESS_KEY`
- `AWS_DEFAULT_REGION` (use `auto` for R2)
- `CURIO_R2_BUCKET`
- `CURIO_R2_ENDPOINT`
- `CURIO_R2_PUBLIC_URL`

### `help`

Print the usage summary.

## Configuration

`config/curio.conf` is sourced as bash. Every variable can be
overridden by a `CURIO_*` environment variable of the same name.

Key variables:

| Variable              | Default                              | Purpose                              |
|-----------------------|--------------------------------------|-------------------------------------|
| `CURIO_REPO_NAME`     | `curio`                              | Repo name, pacman.conf section name |
| `CURIO_ARCHES`        | `aarch64 arm x86_64 i686`            | Target architectures                |
| `CURIO_PKGDEST`       | `<root>/build/output`                | makepkg PKGDEST                     |
| `CURIO_LOGDEST`       | `<root>/build/logs`                  | makepkg LOGDEST                     |
| `CURIO_BUILDDIR`      | `<root>/build/src`                   | makepkg BUILDDIR                    |
| `CURIO_REPODEST`      | `<root>/repo`                        | Repo staging dir                    |
| `CURIO_PACKAGER`      | `Curio <noreply@curio.invalid>`      | PACKAGER string                     |
| `CURIO_PKGEXT`        | `.pkg.tar.zst`                       | makepkg PKGEXT                      |
| `CURIO_R2_BUCKET`     | empty                                | R2 bucket name                      |
| `CURIO_R2_ENDPOINT`   | empty                                | R2 S3 endpoint URL                  |
| `CURIO_R2_PUBLIC_URL` | empty                                | R2 public dev URL                   |

## Per-arch makepkg overrides

If `config/makepkg.<arch>.conf` exists, the builder sources it before
invoking `makepkg` for that arch. Use it to set `CFLAGS`, `CXXFLAGS`,
`LDFLAGS`, or any other makepkg variable. If no per-arch file exists,
`config/makepkg.conf` is used as a fallback.
