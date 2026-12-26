# RELEASING — how to ship a release of a-pi-hub

A release = a git tag `vMAJOR.MINOR.PATCH` + a GitHub Release (created automatically
by the `.github/workflows/release.yml` workflow). This project is not an npm package;
users install it with `git clone --recurse-submodules` + `./install.sh`.

## Release checklist

1. **Bump the version in the code**: `SERVER_INFO = { …, version: "X.Y.Z" }` in `mcp.mjs`.
   This is the only place in the code that stores the version; the release workflow
   **will fail** if the tag and `SERVER_INFO.version` do not match (a guard against
   forgetting the bump).
2. **Update `CHANGELOG.md`** (Keep a Changelog) — once it has been introduced (see CI-CD-PLAN.md).
3. **Commit and merge into `main`** (PR → green CI → merge).
4. **Tag and push**:
   ```bash
   git checkout main && git pull
   git tag -a vX.Y.Z -m "vX.Y.Z"
   git push origin vX.Y.Z
   ```
   Prerelease tags `vX.Y.Z-rc.N` are allowed: the check uses the base version `X.Y.Z`,
   and the release is published with the prerelease flag.
5. **Check Actions**: the `release` workflow runs `ci` (lint + test + install-smoke),
   verifies the tag against `SERVER_INFO.version`, and creates the GitHub Release
   (`gh release create --generate-notes`). Add to the notes by hand if needed.

## Dry-run without publishing

Actions → `release` → Run workflow (`workflow_dispatch`, on the branch that contains the workflow),
enter `simulate_tag` (for example `v0.1.0`) — the same version-check path runs
without creating a release. Useful before the first real tag.

## What goes into a release

- A GitHub Release with auto-generated notes (from conventional commits) and GitHub's
  standard source tarballs.
- **Important**: GitHub source tarballs **do not contain the `a-pi` submodule**. The release notes
  say so as well; the honest installation path is `git clone --recurse-submodules`.
- Artifacts (a tar.gz with the manager files) are not attached (an optional
  extension, see CI-CD-PLAN.md).

## Rollback

```bash
gh release delete vX.Y.Z --yes
git push origin :refs/tags/vX.Y.Z
git tag -d vX.Y.Z
```

## SemVer (brief)

- 0.x: breaking changes are allowed in minor releases (documented in the changelog/notes).
- Breaking the `/spoke` protocol or the entry contract (`{type,role,id,preview,text}`) is a major change.
- From 1.0.0 onward — strict SemVer for REST and the `/spoke` protocol.
