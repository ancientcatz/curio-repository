# Pipeline Decoupling Plan

## Current Architecture (Coupled)

```
push to alpha
    │
    ▼
packages.yml
    ├── build (matrix x86_64, aarch64)
    │     ├── lint
    │     ├── makepkg (build + test)
    │     └── repo-add (merge into downloaded R2 db)
    │
    └── upload
          ├── sign packages + db
          ├── publish to R2 (public bucket)
          └── trigger repo-update via API
                │
                ▼
          repo-update.yml
                ├── check-repo
                └── generate index → deploy to Cloudflare Pages
```

**Problem**: Build and publish are in the same workflow. If the upload
step fails (R2 network error, GPG agent issue, API trigger failure), the
build artifacts are lost. The next run rebuilds from scratch. Cross-arch
builds publish to the same R2 prefix concurrently, causing version drift.

## Target Architecture (Decoupled)

Based on the termux-pacman pattern: build jobs push to a staging bucket,
a separate cron job merges from staging into the public bucket.

```
push to alpha
    │
    ▼
packages.yml (build only)
    ├── build (matrix x86_64, aarch64)
    │     ├── lint
    │     ├── makepkg (build + test)
    │     └── upload to R2 staging prefix: staging/<repo>/<arch>/
    │
    └── (no publish, no repo-add, no signing)

repo-update.yml (cron every 30 min)
    ├── merge
    │     ├── download existing public .db from R2
    │     ├── list staging/ for new packages
    │     ├── repo-add new packages into the public .db
    │     ├── sign packages + db with gpg --detach-sign
    │     ├── upload to R2 public prefix
    │     └── clean up staging/
    │
    ├── check-repo (consistency verification)
    └── generate index → deploy to Cloudflare Pages
```

## Key Design Decisions

### 1. Staging prefix on the same R2 bucket

Use `staging/<repo>/<arch>/` as the staging prefix on the existing R2
bucket. No new bucket needed. The staging prefix is cleaned up after
each merge.

**Why**: Avoids creating a second bucket or using a different storage
service. R2 already supports listing objects via `s3api list-objects-v2`.

### 2. Build uploads unsigned packages to staging

The build job runs `makepkg` (no `--sign`) and uploads the `.pkg.tar.xz`
to `staging/<repo>/<arch>/`. No `.sig` files, no database generation.

**Why**: Signing requires the GPG private key. The build job runs in a
Docker container where the key is available but shouldn't persist. The
merge job (which has the key in the GitHub Actions runner, not Docker)
does all signing.

### 3. Merge job runs on the GitHub Actions runner (not Docker)

The merge job runs directly on `ubuntu-24.04`, not inside the
`curio-builder` Docker container. It uses `aws-cli` and `gpg` directly.

**Why**: The merge job needs access to both the R2 bucket (via aws-cli)
and the GPG private key (via gpg). Running in Docker adds complexity
for no benefit here — no compilation happens.

### 4. Merge job downloads the existing public database

Same as current `repo_generate()`: download the existing `.db` from R2,
run `repo-add` to merge new packages, upload the updated `.db`.

**Why**: Incremental merge preserves packages not rebuilt in this run.
This is exactly what termux-pacman does in `tp-update-db/main.sh`.

### 5. Cron every 30 minutes

The merge job runs on a 30-minute cron schedule, same as termux-pacman.
Also triggered immediately after a successful build (via API dispatch).

**Why**: Packages appear in the public repo within 30 minutes of a
push. The API trigger makes it near-instant for the common case.

### 6. Stale staging cleanup

After merging, the merge job deletes the staging prefix contents.

**Why**: Prevents stale packages from accumulating. If a build pushes
version N, then another build pushes version N+1 before the merge runs,
the merge job sees both — but `repo-add` replaces the old entry (same
pkgname, different version). The old `.pkg.tar.xz` is pruned by
`publish_prune_old()`.

## Migration Steps

### Phase 1: Split packages.yml (no behavior change)

1. Add a "Upload to staging" step to the build job (after integration test)
2. Keep the existing "upload" job publishing to the public bucket
3. Both steps run — staging upload is additive, no behavior change
4. Verify staging uploads work

**Files changed**: `.github/workflows/packages.yml` (add staging upload step)
**Risk**: None — existing publish flow is untouched

### Phase 2: Add merge job to repo-update.yml

1. Add a "merge" job to `repo-update.yml` that:
   - Lists staging objects on R2
   - Downloads them to a local directory
   - Downloads the existing public `.db`
   - Runs `repo-add` to merge
   - Signs packages + db with `gpg --detach-sign`
   - Uploads to the public prefix
   - Deletes staging objects
2. Keep the existing packages.yml upload job (both run in parallel)
3. Verify the merge job produces the same result as the direct upload

**Files changed**: `.github/workflows/repo-update.yml` (add merge job)
**Risk**: Low — duplicate publish, but both write the same data

### Phase 3: Remove upload job from packages.yml

1. Remove the "upload" job from packages.yml
2. The build job only uploads to staging
3. repo-update.yml's merge job is the sole publisher
4. Verify end-to-end: push → build → staging → cron merge → public

**Files changed**: `.github/workflows/packages.yml` (remove upload job)
**Risk**: Medium — if the merge job is broken, packages don't publish.
Mitigated by the 30-minute cron retry.

### Phase 4: Add staging cleanup and oldpkgs TTL

1. Add `oldpkgs.db` tracking (like termux-pacman) for 6-hour TTL cleanup
2. Add `DEPLOYED_SHA` file on R2 for change detection
3. Add coverage verification gate (`diff expected actual`)

**Files changed**: `repo-update.yml`, new script `scripts/dev/merge-repo.sh`
**Risk**: Low — additive safety features

## What NOT to change

- **Keep R2 as the hosting backend**: R2 is faster than GitHub Pages for
  binary files. The staging/public split works fine on the same bucket.
- **Keep the Cloudflare Pages worker**: Routing and HKP keyserver stay.
- **Keep the Go index generator**: Index page generation stays in
  repo-update.yml.
- **Keep incremental merge**: Full regeneration is unnecessary for 2
  packages. termux-pacman also uses incremental merge.
- **Keep the builder Docker image**: Used for compilation (Phase 1-2).
  The merge job doesn't need Docker, but the build job does.

## Expected failure reduction

| Current failure mode | Fixed by decoupling? |
|---|---|
| Cross-arch version drift (x86_64 publishes before aarch64) | Yes — merge job processes both arches atomically |
| API trigger failure (packages → repo-update) | Yes — cron is the primary trigger, API is best-effort |
| Upload job fails after successful build | Yes — build artifacts persist in staging, merge retries |
| Stale R2 database entries | Partially — merge job can verify coverage before publishing |
| Force-push breaks change detection | Yes — staging has the actual built artifacts, not git diff |

**Estimated failure rate after decoupling**: <5% (down from 27%)
The remaining failures would be build failures (compilation errors) and
R2 network issues (transient, retried by cron).
