# Architecture

## Overview

Curio is a PKGBUILD-based package repository for Termux's pacman
implementation. It does not introduce a new package format. Packages
are standard PKGBUILDs, built by `makepkg`, indexed by `repo-add`, and
served from Cloudflare R2 over plain HTTPS.

The system has four moving parts:

1. The builder (`builder/curio-builder`): a bash CLI that discovers
   packages, sources their PKGBUILDs to read metadata, installs
   makedepends, invokes `makepkg`, runs `repo-add`, and syncs the
   result to R2.
2. The package definitions (`packages/<name>/PKGBUILD`): one PKGBUILD
   per package, maintained independently.
3. The CI pipeline (`.github/workflows/`): validate, build, test,
   publish. Builds run inside `termux/termux-docker-pacman` so the
   build environment matches Termux exactly.
4. The R2 bucket: serves packages and databases to pacman clients.

## Build pipeline

```
PKGBUILD                  curio-builder          makepkg
packages/<name>/PKGBUILD  ──> sources metadata  ──> runs prepare/build/package
                               installs makedepends
                               collects *.pkg.tar.zst
                                                          │
                                                          ▼
                                              curio-builder repo
                                              ──> stages packages per arch
                                              ──> repo-add generates
                                                  curio.db.tar.gz
                                                  curio.files.tar.gz
                                                          │
                                                          ▼
                                              curio-builder publish
                                              ──> aws s3api put-object
                                                  to R2 (packages, then
                                                  .files, then .db)
                                                  verify public URL
```

The builder never reimplements `makepkg` internals. It sources the
PKGBUILD only to read variables (`pkgname`, `arch`, `makedepends`, and
similar), then delegates construction to `makepkg`. This matches the
posture of `aurutils`, `repoctl`, and the deploy layer of Chaotic-AUR.

## R2 layout

Object keys under the development bucket:

```
curio/<arch>/<pkg>-<ver>-<rel>-<arch>.pkg.tar.zst
curio/<arch>/curio.db.tar.gz
curio/<arch>/curio.files.tar.gz
```

`$repo/$arch` is the convention termux-pacman uses for its `main`,
`gpkg`, and `x11` repositories. It lets one bucket host multiple repos.

The bare `curio.db` and `curio.files` symlinks are produced locally by
the builder for clients that fetch the unsuffixed form. R2 does not
need them: pacman falls back from `<repo>.db` to `<repo>.db.tar.gz`
automatically.

## Consistency on publish

R2 has no atomic multi-key upload. To prevent the public database from
referencing packages that have not yet been uploaded, the publish step
uploads in this order:

1. All package archives for the arch.
2. `curio.files.tar.gz`.
3. `curio.db.tar.gz`.

If any step fails before the `.db` upload, the previous database
remains live. A re-run of `curio-builder publish` is idempotent because
`aws s3api put-object` overwrites keys with identical content.

## Workflow chaining

`build.yml` triggers `test.yml` through GitHub Actions reusable
workflows (`workflow_call`). `test.yml` can also be invoked directly
with `workflow_dispatch` to re-test a specific build run id without
rebuilding. `publish.yml` is independent: it takes a build run id,
downloads the repo-metadata artifact from that run, and publishes.

```
validate.yml                build.yml                test.yml              publish.yml
  on: push/PR                 on: push                  workflow_call         workflow_dispatch
  to packages/,               to feat/curio-builder     from build.yml
  builder/                    or workflow_dispatch      workflow_dispatch
  runs: check                 runs: docker build        runs: docker test     runs: aws-cli sync
                              calls test.yml            uploads repo-metadata downloads repo-metadata
```

## Architecture decisions

The `docs/sessions` branch holds the full decision log in DECISIONS.md.
The non-obvious ones:

- **Bash, not Python.** PKGBUILDs are bash. `makepkg`, `repo-add`, and
  `repo-remove` are bash. A Python wrapper would only exec bash.
- **`.tar.gz` for databases.** termux-pacman uses gzip for low-CPU
  decompression on Android. We match. Packages themselves use
  `.pkg.tar.zst`.
- **No GPG signing in development.** The dev bucket is temporary and
  will be purged. Signing is added later without changing the builder
  or the layout; only the publish step and the client `SigLevel`
  change.
- **`$repo/$arch` R2 keys, not `$arch` alone.** One bucket can host
  multiple repos (`curio`, later `curio-extra`). The client config is
  one segment longer; clarity wins.
- **Manual publish only.** Auto-publishing on every push would push
  unreviewed packages to a public URL during development.

See DECISIONS.md on `docs/sessions` for the rest.
