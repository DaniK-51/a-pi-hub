# AGENTS.md — a-pi-hub

Guidance for humans and agents working in this repository.

**a-pi-hub** is a local session manager for pi (hub-and-spoke): the hub (`hub.mjs`)
registers pi sessions, routes actions, fans out sensors, spawns and stops pi
processes; a web console and an MCP server are included. The `a-pi` submodule is
the pi fork (the agent the hub manages). This is a **public** repository.

---

## Language

**English.** All text — docs, code comments, PR descriptions, commit messages —
is written in English. Keep it idiomatic and clear (not machine-translated).
Code identifiers, paths, and commands stay as they are.

## Commits

- **Conventional Commits**: `type(scope): subject`, with an optional body.
  Types: `feat`, `fix`, `ci`, `docs`, `chore`, `refactor`, `test`, `build`,
  `perf`, `style`.
- English, **imperative mood** ("add", "fix", "remove" — not "added"/"fixes").
- Subject ≤ 72 chars; the body explains **why** (not just what). Reference
  issues/PRs when relevant.
- One logical change per commit; do not mix unrelated changes.
- Do not commit secrets, tokens, or PII.

## Branches & pull requests

- Work on **feature branches**; open a PR into `main`. The PR title and body in
  English (Summary + how it was tested).
- **Independent review** before the merge — a reviewer who did not write the
  change. Fix review findings before merging.
- Merge with a **merge commit** (preserve the history); do not squash away
  meaningful commits.

## Pushes & releases

- Push feature branches (which open a PR). `main` is updated **via merges** —
  no direct pushes to `main`.
- **Release tags (`vX.Y.Z`) are created on `main` only** — never on a
  development branch. The tag must match `SERVER_INFO.version` in `mcp.mjs`;
  prerelease tags use `vX.Y.Z-*` (checked against the base version).
- Release flow: push the tag `vX.Y.Z` → `release.yml` runs the CI, verifies the
  version, then `gh release create --generate-notes`. See `RELEASING.md`.
- **Release assets**: a complete source tarball (bundling the `a-pi` submodule)
  plus `SHA256SUMS`. GitHub's automatic source tarballs do **not** include the
  submodule — the release asset must.
- **No deployment records**: the release workflow must not use a GitHub
  `environment` (it creates unwanted deploy records; there is no real deploy).

## CI/CD

- `ci.yml` runs on `pull_request` and `push` to `main`: lint + tests
  (`test-hub.sh`, hub↔spoke with a fake spoke) + `install-smoke`. Keep it green.
- `release.yml` runs on tags `v*`: full CI → version check → GitHub Release.
- **macOS is temporarily ignored**: the GitHub macOS runners are flaky (capacity,
  "job was not acquired by Runner of type hosted"), which is not a test bug. The
  macOS leg is out of the required matrix (advisory only). Bring it back via a
  self-hosted darwin runner when available.

## Security (public repository)

- No secrets, tokens, or PII in code, commits, docs, or logs.
- **Fork PRs must never receive secrets or self-hosted runners.** Minimal
  workflow `permissions`; guards against forks.
- Actions pinned to full commit SHAs (dependabot keeps them updated).
- The hub spawns and controls pi agents (it executes code) — treat any
  remote-access/auth surface as high risk.

## Testing

- `./test-hub.sh` — the hub↔spoke integration tests (a fake spoke, no network
  beyond `127.0.0.1`, no secrets). Run it before pushing.
- `install-smoke` — installs into an isolated `$HOME` and probes `/health`, `/`,
  `/ui/app.js`, `/ui/styles.css`.

## The `a-pi` submodule

- `a-pi` is a submodule (the pi fork, the agent the hub manages). Clone with
  `git clone --recurse-submodules`. GitHub's automatic source tarballs do **not**
  include it — release assets must bundle it. Don't modify the submodule's
  content here; change it in its own repository.

## Agents & orchestration

- Subagents notify the orchestrator of completion **via the MCP** (pihub
  `session_send`), not just by writing a file.
- Quality loop: **implementation + an independent review**. Routine tasks → a
  fast model; review and bug analysis → a stronger model.
- Keep changes scoped; verify with `./test-hub.sh` and the CI before finishing.
