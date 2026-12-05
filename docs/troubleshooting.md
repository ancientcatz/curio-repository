# Troubleshooting

## `makepkg: command not found`

The host runner does not have makepkg. Builds must run inside
`termux/termux-docker-pacman`. The `build` and `test` workflows handle
this automatically. To reproduce locally:

```
docker run --rm -v "$PWD:/work" -w /work \
  termux/termux-docker-pacman:latest bash -lc '
    pacman -Syu --noconfirm llvm binutils
    ./builder/curio-builder build <pkg>
  '
```

## `pacman -S` fails with `exists in filesystem`

The package installs files another package already owns. Either remove
the conflicting files in `package()` (see the `arm-none-eabi-binutils`
PKGBUILD's `rm -rf "$pkgdir$prefix/lib/bfd-plugins"` line) or declare
`conflicts=` in the PKGBUILD.

In CI, add `--overwrite '*'` to the `pacman -S` invocation. The test
workflow already does this.

## `pacman -Sy` reports a 404 for `curio.db`

Causes, in rough order of likelihood:

1. The publish step did not run. Check the publish workflow status.
2. The arch directory was not uploaded. The publish workflow only
   uploads arches with staged packages; if no package was built for
   the arch you are querying, the database does not exist on R2.
3. The public URL in `pacman.conf` is wrong. The correct form for the
   dev bucket is `https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev/$repo/$arch`.
4. R2 eventually-consistent read. Rare; retry after a few seconds.

## `repo-add: command not found`

`repo-add` ships with the `pacman` package in Termux. If it is missing
inside the container, install it:

```
pacman -S --noconfirm pacman
```

## Build fails with `cannot create regular file: Permission denied`

The container's Termux user (uid 1000) cannot write to the bind-mounted
workspace. The build workflow handles this by chowning the workspace to
1000:1000 before `docker run` and restoring ownership after. If you are
running locally, do the same:

```
sudo chown -R 1000:1000 "$PWD"
docker run ...
sudo chown -R "$(id -u):$(id -g)" "$PWD"
```

## `makepkg` refuses to run as root

The Termux docker image runs as the Termux user (uid 1000), not root.
If you override `--user root`, makepkg may refuse. Run without
`--user` and let the image's default apply.

## Build artifacts not uploaded

The build workflow's `Collect build artifacts` step expects files under
`build/output/`. If `PKGDEST` was overridden to a different location,
the upload step finds nothing and fails with `if-no-files-found: error`.
Either restore the default `PKGDEST` or pass `--pkgdest` to every
builder invocation and update the workflow to match.

## Workflow does not trigger on push

The `build` workflow only fires on pushes that change files under
`packages/`, `builder/`, `config/`, `.github/workflows/build.yml`, or
`.github/workflows/test.yml`. A documentation-only commit does not
trigger a build. Use `workflow_dispatch` from the Actions UI or
`gh workflow run build.yml` to force a build.

## `download-artifact` errors with `no artifacts found`

The `run_id` passed to `test.yml` or `publish.yml` does not have the
expected artifact. Verify the run id with `gh run list --workflow=build.yml`
and confirm the `build-output` (for test) or `repo-metadata` (for
publish) artifact exists.

## `publish.yml` cannot find `./builder/curio-builder`

The publish workflow ran against the default branch (`docs/sessions`)
rather than `feat/curio-builder`. The orphan notes branch does not
contain the builder. Trigger with `--ref feat/curio-builder`:

```
gh workflow run publish.yml --ref feat/curio-builder -f run_id=<id>
```

This requirement goes away once `main` holds the implementation and
is the default branch.
