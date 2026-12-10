# Contributing to Curio

## Setup

After cloning, enable the pre-commit hook:

```bash
git config core.hooksPath .githooks
```

The hook auto-fixes file permissions before each commit. Regular files
are forced to `0644`; only `.sh` files and `builder/curio-builder` are
`0755`.

## Branch model

- `alpha` — development branch (default).
- `main` — release branch.

## Adding a package

See [docs/adding-packages.md](docs/adding-packages.md).

## Pipeline overview

See [docs/decoupling-plan.md](docs/decoupling-plan.md) and
[docs/audit-report.md](docs/audit-report.md).
