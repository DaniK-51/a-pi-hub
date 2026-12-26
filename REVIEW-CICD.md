# REVIEW-CICD — independent review of a-pi-hub CI/CD

Date: 2026-12-26 · Reviewer: independent agent (second half of the "implement → review" loop)
Subject: PR #1 (`base: main` ← `head: ci/cd`, head `b94f683`), branch `ci/cd`,
implementer's report `IMPL-CICD.md`. All checks were run by the reviewer independently
(local runs + GitHub API/Actions); the implementer's claims were not taken on trust.

## Verdict

**LGTM** — with non-blocking follow-ups (see "Issues"/"Recommendations"; all of them are
repo-settings level and minor doc fixes, the workflow code is correct and safe).

Rationale: CI broken — no (all runs are green, the tests really execute);
no security holes found (minimal permissions, no secrets, no
`pull_request_target`, no self-hosted runners, fork guard on release, SHA pins);
the release logic was verified E2E and with 8/8 version-check cases. The remaining findings are
`environment: release` without protection rules and missing branch/tag protection
(both are manual repo settings, declared by the implementer as "what remains"), plus
the incomplete comment/instructions for bringing the macOS leg back.

## What was checked (with facts/runs)

### 1. Workflow correctness

- **YAML/actionlint validity**: actionlint **v1.7.7** (with the
  shellcheck rule enabled) on `ci.yml` + `release.yml` — **0 errors**; PyYAML parsing
  of `ci.yml`, `release.yml`, `dependabot.yml` — OK.
- **Action pins**: `actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09`
  == tag v5.1.0; `actions/setup-node@a0853c24544627f65ddf259abe73b1d18a591444`
  == tag v5.0.0 — verified via GitHub API (the tag SHAs match the pins).
- **ci.yml**: `lint` (node --check ×4 + bash -n ×2 + shellcheck advisory),
  `test` (matrix node 22/24 × ubuntu-latest, `./test-hub.sh`), `install-smoke`
  (`install.sh` into an isolated `$HOME=$RUNNER_TEMP/home` → probes for `/health`,
  `/`, `/ui/app.js`, `/ui/styles.css`). Triggers: `pull_request`, `push`→`main`,
  `workflow_call` (reused by the release — confirmed: in run 51970970174
  the jobs are named `ci / …`). `concurrency` with `cancel-in-progress: true`,
  `timeout-minutes` on all jobs.
- **release.yml**: tag `v*` → full `ci` (reusable) → verify tag ↔
  `SERVER_INFO.version` from `mcp.mjs` → `gh release create --verify-tag
  --generate-notes` **only if** `github.ref_type == 'tag'`; prerelease tags
  `vX.Y.Z-*` are checked by base and published with `--prerelease`; `workflow_dispatch`
  with `simulate_tag` — a dry-run without publishing (the create step is under `if:`).
- **Version-check logic** (script extracted from YAML, run locally):
  **8/8 cases PASS** — final match / final mismatch (forgotten bump → exit 1) /
  prerelease match by base / prerelease mismatch → exit 1 / dry-run match /
  dry-run mismatch → exit 1 / dry-run prerelease / skip (not a tag and no simulate).
  The forgotten-bump guard works; regex parsing fails loudly (`::error::`, exit 1)
  if `SERVER_INFO.version` is not found — fail-safe.
- **Reviewer's local runs**:
  - `./test-hub.sh` — **26/26 PASS**, `ALL HUB SMOKE TESTS PASSED` (exit 0).
  - install-smoke reproduced locally step by step: `install.sh` into a fresh
    isolated `$HOME` succeeds (the install.sh fix with `systemctl --user` works —
    it does not fail in a headless environment), the installed hub started, all 4 probes — **200**.
  - `shellcheck` 0.10.0 (`test-hub.sh install.sh`) — **0 findings**.

### 2. Security (public repo)

- **Minimal permissions**: workflow-level `permissions: contents: read` in both;
  `contents: write` — **only** on the `release` job (confirmed by the runner log:
  "GITHUB_TOKEN Permissions: Contents: write, Metadata: read" — and nowhere else).
- **No secrets at all**: `secrets.*` is never used; the only token is
  the built-in `github.token` in the release job, masked in the log (`GH_TOKEN: ***`).
- **Fork PRs are safe**: only `pull_request` (no `pull_request_target`/
  `workflow_run`), no secrets in CI jobs, GITHUB_TOKEN is read-only for fork PRs —
  running CI from forks is allowed and safe.
- **No self-hosted runners** (only mentioned in a comment about a future plan).
- **Fork guard on release**: `if: github.repository == 'DaniK-51/a-pi-hub'` on the
  `release` job — a fork with a tag will not publish a release.
- **Checkout**: `persist-credentials: false` everywhere; submodules are not checked out.
- **Injection**: `SIMULATE_TAG` is passed via `env` (not via interpolation into the
  script), all shell variables are quoted; `$GITHUB_REPOSITORY` in the notes is a repo
  name (characters limited by GitHub), backticks are escaped.
- **Leaks**: tests only talk to `127.0.0.1`, sessions/temp files — `mktemp`;
  install-smoke isolates `$HOME` (does not touch runner configs, no garbage leaks);
  tokens in tests are locally generated (not real), `hub.log` is printed
  only on failure; no PII found in workflows/logs.
- **Environment `release`**: exists, but `protection_rules: []` (verified via API) —
  see "Issues" #1.

### 3. Tests in CI

- `test-hub.sh` **really runs in CI**: in the runner log of run 51970845786
  (job `test (22, ubuntu-latest)`) all `ok - …` lines and `ALL HUB SMOKE TESTS PASSED` are visible.
- **The fake spoke is correct**: generated by the script in `mktemp`, spawned by the hub via
  `A_PI_SPOKE_BIN`; registers with a token, handles `echo`/`emit_event`/
  `message`/`get_state`, SIGUSR1 (WS pause)/SIGUSR2 (reconnect)/SIGTERM; covers
  token bindings, DNS-rebinding/Host validation, FIN/SIGKILL disconnects, UTF-8 across
  chunk boundaries, spawn error, pagination. For smoke-level coverage it is honest enough.
- **install-smoke is isolated**: `HOME=$RUNNER_TEMP/home` + `PI_SESSIONS_DIR` —
  installation, launch of the installed hub, and 4 probes in a clean environment.

### 4. Real CI runs (verified via gh API)

| Run | Event | Commit | Jobs | Result |
|---|---|---|---|---|
| 51970845786 (`ci`) | `pull_request` (PR #1) | `b94f683` (= PR head) | lint 5s, test(22) 10s, test(24) 6s, install-smoke 6s | **success** |
| 51970970174 (`release`) | `push` of tag `v0.1.0-ci.1` | `b94f683` | ci/lint, ci/test(22), ci/test(24), ci/install-smoke, release | **success, 5/5** |

- Log of the `release` job (real runner): `SERVER_INFO.version = 0.1.0` →
  `OK: prerelease v0.1.0-ci.1 — base 0.1.0 == SERVER_INFO.version (0.1.0)` →
  `https://github.com/DaniK-51/a-pi-hub/releases/tag/v0.1.0-ci.1` — the release
  **was actually created**.
- Traces were cleaned up: `gh release list` is empty, `git ls-remote --tags` shows only
  `v0.1.0` — a **pre-existing** tag from 2026-12-25 (a commit on `main`, long before
  the CI/CD work), i.e. it is NOT a leftover from the test; tag `v0.1.0-ci.1` was deleted, as claimed.

### 5. macOS — temporary ignore

- The reason is confirmed by facts: runs 51963435752 and 51965685048 (`macos-latest`) and
  51967617258 (`macos-13`) — the macOS jobs were **cancelled with not a single log line**
  (the runner did not pick them up; "not acquired by Runner of type hosted"), while **all
  ubuntu legs are green**. This is a runner capacity problem, not a test bug.
- The arrangement is correct: the leg is completely removed from the matrix (nothing is broken —
  the matrix is ubuntu only), and `ci.yml` keeps a commented-out block with the reason,
  date (2026-12), and plan to return via self-hosted darwin (advisory). Marked
  as "TEMPORARY IGNORE". The only rough edge — see "Issues" #3.

## AC (met? with facts)

- [x] **Verified release CI** — **YES**. Run **51970970174** (`push` of tag
  `v0.1.0-ci.1`) — the entire workflow is green (5/5 jobs, `conclusion: success`);
  `gh release create` actually ran (release URL in the log). The release workflow
  is valid: actionlint 0 errors, 8/8 version-logic cases (including a fail on a
  forgotten bump), the dry-run step is correctly guarded by `if: github.ref_type == 'tag'`.
- [x] **Working PR CI** — **YES**. Run **51970845786** (`pull_request`, head `b94f683`
  == PR #1 head) — `lint`, `test (22, ubuntu-latest)`, `test (24, ubuntu-latest)`,
  `install-smoke` — all `success` (verified both by the run and by `gh pr checks`).
- [x] **PR created, NOT merged** — **YES**. `gh pr view 1 --repo DaniK-51/a-pi-hub
  --json state,mergedAt` → `{"state":"OPEN","mergedAt":null}`;
  base `main` ← head `ci/cd`, head `b94f683` (local HEAD == PR head).

## Issues

1. **(medium) Environment `release` has no protection rules** — API:
   `protection_rules: []`. Anyone with write access (or compromised
   credentials) can push a `v*` tag and publish a release **without manual approval**.
   The workflow correctly references `environment: release`, but there is no protection in it.
   Declared by the implementer in "What remains" #2 — still relevant.
2. **(low) No branch protection on `main` and no tag protection on `v*`** — the commit
   a tag points to does not have to be on `main`/green before tagging
   (`needs: ci` runs tests on the tag itself — the tests run, but there is no "review passed" gate).
   Also declared as "what remains".
3. **(low) The comment with instructions for returning macOS in `ci.yml` is incomplete**:
   in the commented-out `include` block there is `advisory: true`, but the
   job-level line `continue-on-error: ${{ matrix.advisory == true }}` is missing
   (it was in commit `ef9e382`). Naively uncommenting the block would make the macOS leg
   **gating** — a direct contradiction of the comment "Never block gating/release on macOS".
4. **(micro) shellcheck step**: `sudo apt-get install -y shellcheck` without
   `apt-get update` — potentially flaky on an image without a preinstalled
   shellcheck; on ubuntu-latest it is already there, the step is advisory — zero impact.
5. **(micro) `workflow_dispatch` dry-run was not verified E2E** — before merge, dispatch is
   unavailable (GitHub resolves the workflow for dispatch from the default branch);
   the logic is covered by local 8/8 cases, but the live run should be repeated
   after merge.

## Recommendations

1. **Configure `environment: release`**: required reviewers (+ optionally
   a wait timer) — manually in the repo settings (the only significant open
   security item).
2. **Branch protection on `main`**: required checks — `lint`,
   `test (22, ubuntu-latest)`, `test (24, ubuntu-latest)`, `install-smoke`,
   linear history; plus tag protection rules for `v*` (forbid force-push/deletion).
3. **Fix the commented-out macOS block** in `ci.yml`: add a commented-out
   `continue-on-error: ${{ matrix.advisory == true }}` line at the job level there too —
   so that bringing the leg back does not make it gating.
4. After merge: **run the `workflow_dispatch` dry-run** with `simulate_tag=v0.1.0`
   as a final check; then, per the plan, tighten shellcheck to required
   after a clean run, and Biome/tsc as a separate step.
5. RELEASING.md already honestly warns about the submodule in source tarballs —
   good; it is also worth recording the rule "tag only from a commit on
   `main`" there once branch protection is in place.
