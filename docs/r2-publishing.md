# R2 publishing

## Bucket layout

Object keys under the development bucket `curio-alpha`:

```
curio/<arch>/<pkg>-<ver>-<rel>-<arch>.pkg.tar.zst
curio/<arch>/curio.db.tar.gz
curio/<arch>/curio.files.tar.gz
```

`<arch>` is one of `aarch64`, `arm`, `x86_64`, `i686`. Only arches
with built packages are published.

## Public URL

Development:

```
https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev/curio/<arch>/
```

The `r2.dev` subdomain has no Cloudflare cache or WAF. It is for
development only. Production moves to a custom domain with cache rules
that treat metadata as no-cache and package archives as long-lived.

## Client configuration

Import the repo public key:

```bash
curl -O https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev/curio/curio-dev.pub.asc
pacman-key --add curio-dev.pub.asc
pacman-key --lsign-key 16644DAA03DD07BC
```

Add to `pacman.conf`:

```ini
[curio-alpha]
Server = https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev/$repo/$arch
SigLevel = DatabaseRequired PackageOptional
```

`$repo` is substituted with the section name (`curio-alpha`). `$arch`
is substituted with the `Architecture` value from `[options]`.

`SigLevel = DatabaseRequired PackageOptional` requires a signed
repository database but does not require individual package
signatures. The database is signed during the publish step; clients
verify it against the key installed by `curio-keyring`.

## GitHub Actions configuration

Variables (non-sensitive):

| Variable            | Value                                                              |
|---------------------|-------------------------------------------------------------------|
| `R2_ACCOUNT_ID`     | `42fe0ac41cb91cb6808a69d65dd89761`                                |
| `R2_BUCKET`         | `curio-alpha`                                                     |
| `R2_ENDPOINT`       | `https://42fe0ac41cb91cb6808a69d65dd89761.r2.cloudflarestorage.com` |
| `R2_PUBLIC_URL`     | `https://pub-16e17398c78d4116b7b9c32824128bc9.r2.dev`             |
| `CURIO_GPG_KEY_ID`  | `16644DAA03DD07BC` (Curio Dev key id, 2048-bit RSA)               |

Secrets:

| Secret                | Purpose                       |
|----------------------|-------------------------------|
| `R2_ACCESS_KEY_ID`   | S3 access key for the bucket. |
| `R2_SECRET_ACCESS_KEY` | S3 secret for the bucket.   |
| `R2_API_TOKEN`       | Cloudflare API token. Not used by the publish workflow; kept for future bucket-lifecycle operations. |
| `CURIO_GPG_KEY`      | ASCII-armored private key used by makepkg `--sign` and `repo-add -s`. |
| `CURIO_GPG_PUBKEY`   | ASCII-armored public key, uploaded to R2 as `curio/curio-dev.pub.asc` for client download. |

The publish workflow reads `vars.R2_*` and `vars.CURIO_GPG_KEY_ID`
into `CURIO_*` env vars, and `secrets.R2_ACCESS_KEY_ID` /
`secrets.R2_SECRET_ACCESS_KEY` into the standard `AWS_*` env vars.
The broader API token is intentionally not passed to the publish job:
S3 credentials are sufficient for object upload.

## Upload order

R2 has no atomic multi-key upload. To keep the public database from
referencing packages that have not yet been uploaded, `curio-builder
publish` uploads in this order per arch:

1. Package archives.
2. `curio.files.tar.gz`.
3. `curio.db.tar.gz`.

If any step fails before the `.db` upload, the previous database
remains live. Re-running `publish` is idempotent.

## Cache headers

- Package archives: `Cache-Control: public, max-age=86400`.
- Database and files tarballs: `Cache-Control: no-cache, no-store, max-age=0, must-revalidate`.

The dev `r2.dev` URL does not honor cache rules, but setting them now
means moving to a custom domain later requires no code changes.

## Verification

The publish workflow fetches the database through the public URL after
upload and verifies it is a valid gzip tarball with at least one
`/desc` entry (one per published package). A failure exits non-zero
before the workflow is marked green.

## Credential cleanup

The credentials in this document and in the GitHub secrets are
temporary development credentials. After development:

1. Remove `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, and `R2_API_TOKEN`
   from repository secrets.
2. Remove `R2_ACCOUNT_ID`, `R2_BUCKET`, `R2_ENDPOINT`, `R2_PUBLIC_URL`
   from repository variables if no longer used.
3. Confirm the development bucket `curio-alpha` can be purged.
4. Rotate or revoke the Cloudflare API token and the R2 access key
   pair.

Do not purge the bucket or revoke credentials without explicit
authorization.
