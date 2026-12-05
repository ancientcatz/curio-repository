# Adding a package

## 1. Create the directory

```
packages/<name>/
└── PKGBUILD
```

The directory name must match `pkgname` (or the first entry of the
`pkgname` array, for split packages).

## 2. Write the PKGBUILD

Follow [pkgbuild-conventions.md](pkgbuild-conventions.md). Start from
the `arm-none-eabi-binutils` PKGBUILD or the Arch Linux wiki PKGBUILD
template.

## 3. Validate locally

The `check` command sources the PKGBUILD in a clean subshell and
verifies required metadata. It does not require makepkg or docker:

```
./builder/curio-builder check <name>
```

## 4. Push to the implementation branch

The `validate` workflow runs automatically on push to `feat/curio-builder`
when files under `packages/`, `builder/`, or `config/` change. The
`build` workflow also fires; it builds inside
`termux/termux-docker-pacman` and uploads the package archives as a
workflow artifact.

## 5. Test

The `build` workflow calls `test.yml` as a reusable workflow. The test
job generates repository metadata, registers the local repo in
`pacman.conf`, and verifies `pacman -Sy`, `-Ss`, `-Si`, `-S`, and the
installed binary work.

To re-run the test against an existing build run without rebuilding:

```
gh workflow run test.yml -f run_id=<build-run-id>
```

## 6. Publish

Publish is manual. After a build run succeeds:

```
gh workflow run publish.yml --ref feat/curio-builder -f run_id=<build-run-id>
```

The `--ref feat/curio-builder` is required during development because
the repository default branch is `docs/sessions` (an orphan notes
branch that does not contain the builder). Once `main` becomes the
default branch and holds the implementation, `--ref` can be dropped.

The publish workflow downloads the `repo-metadata` artifact from the
build run, uploads it to R2 in the order packages-then-files-then-db,
and verifies the public URL returns the database with at least one
package entry.

## Directory layout after adding a package

```
packages/
├── arm-none-eabi-binutils/
│   └── PKGBUILD
└── <new-package>/
    └── PKGBUILD
```

The builder discovers every subdirectory of `packages/` that contains
a `PKGBUILD`. No central index needs updating.
