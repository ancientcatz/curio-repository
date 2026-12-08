# GitHub Actions workflows

## Workflows

| File | Name | Purpose |
| --- | --- | --- |
| `packages.yml` | Packages | Build, test, and upload changed packages. Triggered on push to `alpha`/`main` (paths: `packages/**`), PRs, and manual dispatch. Matrix: `aarch64`, `x86_64`. |
| `repo-update.yml` | Update repo | Periodic (every 6h) repo consistency check + nvchecker + index page regeneration. Deployed to Cloudflare Pages. Triggered after each successful upload. |
| `image.yml` | Build image | Build and publish the `curio-builder` Docker image to GHCR. Triggered on `image/**` changes. |

## Naming conventions

Workflow files and job/step names follow the termux-pacman/tur organization:

- Workflow files: lowercase, hyphenated (`packages.yml`, `repo-update.yml`).
- Workflow `name:` field: Title Case (`Packages`, `Update repo`).
- Job names: lowercase, single word where possible (`build`, `upload`, `check-repo`, `update-index`).
- Step names: imperative verb phrase (`Clone repository`, `Build packages`, `Generate build artifacts`, `Store *.pkg.* files`, `Uploading packages to R2`).

## Pipeline overview

```
push/PR/dispatch
       |
       v
  [packages.yml]
   build (matrix aarch64/x86_64)
     - lint
     - build
     - integration test
     - generate repo DB
       |
       v
   upload
     - assemble repo tree
     - sign DBs with GPG
     - publish to R2
     - verify public URL
     - run check-repo.sh
     - trigger repo-update
       |
       v
  [repo-update.yml]
   check-repo (consistency check)
   update-index
     - nvchecker
     - regenerate index HTML from live R2
     - deploy to Cloudflare Pages
     - verify index matches DB
```
