# Curio Repository — Status Report

## Current State

| Component | Status |
|---|---|
| Packages | 2 (`arm-none-eabi-binutils`, `curio-keyring`) |
| Architectures | aarch64, x86_64 |
| Hosting | Cloudflare R2 + Cloudflare Pages worker |
| Signing | Detached `.sig` files via `gpg --detach-sign` (termux-pacman pattern) |
| Pipeline | Decoupled: build → staging → merge → publish |
| Cron | Every 30 minutes (merge + index sync) |
| Failure rate (last 30 runs) | ~27% (all from pre-decoupling regressions) |
| Pre-commit hook | Active — auto-fixes file permissions |

## What Works Well

1. **Decoupled pipeline** — build and publish are separate. Build failures
   don't corrupt the public repo. Merge job retries on 30-min cron.
2. **Detached signatures** — no `%PGPSIG%` injection needed. `pacman -Si`
   shows "Validated By: SHA-256 Sum Signature" via sidecar `.sig` files.
3. **Symlink-based hardlink avoidance** (new) — replaces hard-linked
   duplicate binaries with relative symlinks. Saves ~1.8 MB per arch,
   works on Termux, no "Can't create" warnings.
4. **Repo consistency checker** — compares GitHub PKGBUILD vs R2 database
   vs index page.
5. **Pre-commit hook** — prevents file permission regressions.
6. **DEPLOYED_SHA** — change detection backbone on R2.

## Remaining Improvements

### 1. Coverage verification gate (not yet implemented)

**What**: After merge, verify every PKGBUILD has exactly one corresponding
entry in the database. `diff -u expected.tsv actual.tsv` — hard failure
on mismatch.

**Why**: Catches missing packages, duplicate versions, and stale entries
before they reach users. Would have caught the x86_64/aarch64 version
mismatch (2.47-12 vs 2.47-11).

**Where to add**: `scripts/dev/merge-repo.sh`, after the repo-add step.

**Complexity**: Low.

### 2. Staging cleanup on failed merge

**What**: If the merge job fails mid-way, staging objects remain on R2.
The next cron run will pick them up, but stale objects from failed runs
could accumulate.

**Why**: Prevents staging prefix from growing unboundedly.

**Where to add**: `scripts/dev/merge-repo.sh`, in a trap/cleanup function.

**Complexity**: Low.

### 3. `CURIO_DOMAIN` repo variable not set

**What**: The `CURIO_DOMAIN` GitHub Actions variable is not configured.
`check-repo.sh` skips the index page check when it's empty.

**Fix**: Add `CURIO_DOMAIN` as a repository variable in GitHub Settings.

**Complexity**: Trivial (user action, no code change).

### 4. `bump-pkgrel.sh` .SRCINFO generation

**What**: The `bump-pkgrel.sh` script regenerates `.SRCINFO` by sourcing
the PKGBUILD and printing fields manually. It doesn't handle split
packages, epoch, or `xdata` fields.

**Why**: Could produce malformed `.SRCINFO` for complex packages.

**Fix**: Use `makepkg --printsrcinfo` if available, falling back to the
manual method.

**Complexity**: Low.

### 5. `test-in-container.sh` references `.db` not `.db.tar.gz`

**What**: The test script reads `repo/$ARCH/$REPO_NAME.db` (bare form).
This is correct for our setup, but if someone changes the repo format,
the test would break silently.

**Fix**: Add a check that the database file exists and is a valid tarball.

**Complexity**: Low.

### 6. Index page version source

**What**: The Go index generator fetches the x86_64 database to get
package versions. If x86_64 and aarch64 databases have different
versions (cross-arch drift), the index page shows the x86_64 version.

**Why**: The decoupled merge job processes both arches, but if one fails,
the databases can diverge.

**Fix**: The merge job should fail if any arch fails (`fail-fast: true`
or check all arches before publishing any).

**Complexity**: Low.

## Outstanding Issues

### 1. `pacman-actions` external dependency

The merge job uses `termux-pacman/pacman-actions@v2.7` to install
`repo-add` on Ubuntu. If that action is removed or changed, the merge
job breaks.

**Mitigation**: Pin to a specific version (already done: `v2.7`).
**Long-term**: Vendor the pacman installation or use an archlinux Docker
container for the merge job.

### 2. No rollback mechanism

If a bad package is published, there's no automatic rollback. The old
package is pruned by `merge-repo.sh` during the next merge.

**Mitigation**: The 30-minute cron means a bad package is live for at
most 30 minutes before the next merge corrects it. But if the bad
package is the one being merged, it stays until the next push.

**Fix**: Keep the last N package versions on R2 (like termux-pacman's
6-hour TTL) instead of pruning immediately.

### 3. `cancel-in-progress: false` can queue long runs

With `cancel-in-progress: false`, overlapping repo-update runs queue
instead of cancelling. If a merge takes 5 minutes and cron fires every
30 minutes, this is fine. But if multiple builds trigger repo-update
simultaneously, runs can pile up.

**Mitigation**: The merge job is fast (<2 minutes). Queue depth should
stay at 1-2 max.

### 4. No integration test for the merge job

The merge job (`merge-repo.sh`) has no test coverage beyond manual
verification. If the R2 API changes or `repo-add` behaves differently,
the merge could fail silently.

**Fix**: Add a dry-run mode to `merge-repo.sh` that lists what would be
merged without actually uploading.

### 5. Cloudflare Pages worker hardcoded `INSTALL_SCRIPT_URL`

`pages/_worker.js` has a hardcoded GitHub raw URL for the install script:
```js
const INSTALL_SCRIPT_URL = 'https://github.com/ancientcatz/curio-repository/raw/refs/heads/alpha/scripts/install.sh';
```

This breaks if the repo is renamed or the branch changes.

**Fix**: Read from a `CURIO_INSTALL_URL` environment variable (like
`R2_PUBLIC_URL`), or derive from `github.repository`.

## Areas That Need Further Investigation

### 1. QEMU cross-compilation (dropped)

The original plan included `arm` and `i686` builds via QEMU. These were
dropped because QEMU was too slow. The `arch=('arm' 'i686')` entries in
the PKGBUILD are vestigial — no builds produce these architectures.

**Decision needed**: Remove `arm` and `i686` from the arch array, or
implement cross-compilation properly (like TUR's `smallerc` approach).

### 2. `curio-keyring` package staleness

The `curio-keyring` package was built once and hasn't been updated. If
the GPG key is rotated, users need to re-run the install script. There's
no automatic key rotation procedure.

### 3. nvchecker integration

nvchecker runs in the repo-update workflow but the Go code also calls
nvchecker independently (`runNvchecker` in `main.go`). This is
redundant — nvchecker runs twice per repo-update cycle.

**Fix**: Remove nvchecker from the Go code and use only the shell script
result (passed via environment variable or file).

### 4. `build-in-container.sh` GPG key handling

The build script imports the GPG key into an isolated `GNUPGHOME` and
cleans it up after the build. Since we no longer sign during build
(`makepkg` runs without `--sign`), the GPG key import is unnecessary in
the build step. It's still needed for the integration test (which
imports the public key for `pacman-key --add`), but the private key
import can be removed.

**Fix**: Remove the private key import from `build-in-container.sh`.
Keep only the public key import for the test step.
