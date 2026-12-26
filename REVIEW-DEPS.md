# Dependabot review — GitHub Actions bumps

Date: 2026-12-26 · Repo: `DaniK-51/a-pi-hub` · Scope: dependency-update PRs only
(check + `gh api`; no merges, no code changes).

## PR and what they contain

### PR #2 — `ci: bump actions/checkout from 5.1.0 to 7.0.1`
- Branch: `dependabot/github_actions/actions/checkout-7.0.1`, author: `app/dependabot`
- Files: `.github/workflows/ci.yml` (3 occurrences), `.github/workflows/release.yml` (1 occurrence)
- Change: `actions/checkout@fbc6f39… # v5.1.0` → `actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1`

### PR #3 — `ci: bump actions/setup-node from 5.0.0 to 7.2.0`
- Branch: `dependabot/github_actions/actions/setup-node-7.2.0`, author: `app/dependabot`
- Files: `.github/workflows/ci.yml` (3 occurrences), `.github/workflows/release.yml` (1 occurrence)
- Change: `actions/setup-node@a0853c2… # v5.0.0` → `actions/setup-node@8fccf151e3ba8038c300f83b40c8fd1e94f9c5ce # v7.2.0`

Both PRs touch **only** the `uses:` lines (version token + SHA pin + comment).
No other lines changed — no code, no permissions, no triggers, no steps added/removed.
Verified against the full `gh pr diff` for each PR.

## Checks

### SHA pins (supply-chain)
Verified with `git ls-remote` against the upstream repos and confirmed by cloning
at the pinned SHAs:

| Pin in PR | Upstream tag | Tag SHA | Match |
|---|---|---|---|
| `actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1` | `v7.0.1` | `3d3c42e5aac5ba805825da76410c181273ba90b1` | ✅ |
| `actions/setup-node@8fccf151e3ba8038c300f83b40c8fd1e94f9c5ce` | `v7.2.0` | `8fccf151e3ba8038c300f83b40c8fd1e94f9c5ce` | ✅ |

Old pins (for reference) also match their tags: checkout `v5.1.0` = `fbc6f39…`,
setup-node `v5.0.0` = `a0853c2…`. Both new tags are lightweight tags pointing
directly at the pinned commits (no tag-object indirection).

### Security
- **Official sources**: both actions live in the GitHub-owned `actions` org
  (`github.com/actions/checkout`, `github.com/actions/setup-node`). No typosquat.
- **PR authorship**: both PRs are authored by `app/dependabot` and only touch the
  two workflow files; diffs contain no foreign changes (no script edits, no
  exfiltration patterns, no permission changes).
- **Version reputation**: `v7.0.1` (checkout) and `v7.2.0` (setup-node) are real,
  recent upstream releases with normal changelogs (see Compatibility below). No
  evidence of compromised releases; no known vulnerabilities in these versions.
  Notable: checkout v7.0.1 itself is a *hardening* release (escape values passed
  to `git config --unset`, stricter whitespace handling).

### CI
`gh pr checks` on both PRs — all green:

| Check | PR #2 | PR #3 |
|---|---|---|
| lint | pass | pass |
| test (22, ubuntu-latest) | pass | pass |
| test (24, ubuntu-latest) | pass | pass |
| install-smoke | pass | pass |

Both PRs are `MERGEABLE` / `CLEAN` against `main`. They touch different lines
(checkout vs setup-node `uses:`), so they do not conflict with each other.

### Compatibility (our workflows: ci.yml, release.yml)
Inputs we use: checkout — `persist-credentials: false`; setup-node — `node-version`.
All remain supported in the new majors (verified in `action.yml` at the pinned SHAs).

- **actions/checkout v6.0.0**: creds persisted to a separate file (irrelevant —
  we set `persist-credentials: false`); action runtime moved to Node 24 (fine on
  `ubuntu-latest`).
- **actions/checkout v7.0.0**: **blocks checking out fork PRs for
  `pull_request_target` and `workflow_run`** events (new `allow-unsafe-pr-checkout`
  input). **We use neither trigger** — ci.yml runs on `pull_request`/`push`/
  `workflow_call`, release.yml on tag push/`workflow_dispatch` — so no behavior
  change for us. This is a security improvement anyway.
- **actions/setup-node v6.0.0** (breaking): automatic caching limited to npm. We
  don't use `cache:` — no impact.
- **actions/setup-node v7.x**: `NODE_AUTH_TOKEN` export behavior change (we don't
  use `registry-url`/npm auth), new `allow-alpha`/`mirror` inputs (additive),
  Node manifest rate-limit fix (v7.2.0) — all irrelevant or beneficial to us.

No breaking change affects our configuration.

## Verdict

| PR | Verdict | Rationale |
|---|---|---|
| #2 actions/checkout 5.1.0 → 7.0.1 | **LGTM** | Clean diff, SHA matches upstream `v7.0.1`, official action, CI green, no breaking change affects our triggers/inputs (we don't use `pull_request_target`/`workflow_run`). |
| #3 actions/setup-node 5.0.0 → 7.2.0 | **LGTM** | Clean diff, SHA matches upstream `v7.2.0`, official action, CI green, we only use `node-version` which is unchanged; v6 caching break and v7 auth change don't apply. |

Both can be merged. Merge order doesn't matter (no overlapping hunks); merge the
second one after GitHub re-runs checks on the updated base (or as-is — the diffs
are disjoint).

## Recommendations
- Merge PR #3 first, then PR #2 (or vice versa) — whichever lands second stays
  clean because the changed lines are disjoint.
- Keep SHA-pinning with version comments (current practice) — dependabot updates
  both correctly, and it's the right supply-chain posture.
- Optional: extend `dependabot.yml` (if not already) with `groups` for
  github-actions to batch action bumps into a single PR — fewer review cycles.
- Note for future reviews: checkout v7 blocks fork-PR checkout under
  `pull_request_target`/`workflow_run`. If such triggers are ever added, either
  keep same-repo only or deliberately opt in via `allow-unsafe-pr-checkout`.
