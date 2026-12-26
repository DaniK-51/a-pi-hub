# CI/CD-PLAN — a-pi-hub

Status: **plan** (document). Nothing described here is implemented — this is
a design for future CI/CD for the [`DaniK-51/a-pi-hub`](https://github.com/DaniK-51/a-pi-hub) repository.
Plan date: 2026-12-25. Current state: tag `v0.1.0` is published, there are no workflows in
`.github/`.

All commands and names below have been verified against the actual repository code (see "What this is").

---

## What this is (project + how it is tested)

### Project

A local pi session manager (hub-and-spoke). Repository contents (no dependencies —
plain Node.js with no `package.json`):

| File | Role |
|---|---|
| `hub.mjs` (~1090 lines) | the hub: REST + custom WS server (`/spoke`) + SSE + UI static files. Imports only `node:*` modules. Spawns spoke processes (`spawn(A_PI_SPOKE_BIN, ["--mode","rpc","--no-mcp",…], {detached:true})`) with the env contract `A_PI_HUB_URL`/`A_PI_HUB_TOKEN`/`A_PI_SPOKE_NAME` |
| `mcp.mjs` | stdio MCP server on top of the hub HTTP API; `SERVER_INFO = {version: "0.1.0"}` — **the version is hardcoded** |
| `mcp-client.mjs` | shared MCP client (for external automation) |
| `ui/` (`app.js`, `index.html`, `styles.css`) | web console, served by the hub itself (`/`); browser JS without modules and without tests |
| `test-hub.sh` (686 lines) | hub↔spoke smoke tests (see below) |
| `install.sh` | installs into `~/.local/…`, registers MCP, sets up a systemd user service; mutates `$HOME` |
| `a-pi/` (submodule, `shallow=true`, pinned at `f925ebc`) | fork of pi; the spoke binary is supposed to come from here. It has its own build/test system (TS monorepo, biome, vitest) — **not part** of a-pi-hub CI |

### How it is tested today

From the README (the only documented procedure):

```bash
node --check hub.mjs      # syntax
node --check mcp.mjs
./test-hub.sh             # → ALL HUB SMOKE TESTS PASSED
```

`test-hub.sh` is a **self-contained** smoke suite (verified by running it: 26 checks,
**~1.2 s**, green):

- **Fake spoke**: the script generates `$TMP/fake-spoke.mjs` (a real WS client process
  with the `register/event/state/ack/ping` protocol), and the hub spawns it via
  `A_PI_SPOKE_BIN` — so the hub's `spawn` path is covered, including spawn failure
  (the test renames the binary and expects `400 spawn failed`).
- **Network**: only `127.0.0.1`, a free port is picked via `node:net`;
  no external network is needed. The hub starts as `node hub.mjs` with `PI_SESSIONS_DIR=$TMP`.
- **Processes/signals**: `SIGUSR1/2` (WS disconnect/reconnect without the process dying),
  `SIGKILL`, FIN socket disconnect — **Linux/macOS**, not Windows.
- **What is covered** (26 `ok -` lines): registration/action routing/ack; duplicates and
  sessionId/token validation; UTF-8 across TCP chunk boundaries (raw socket); hub-created +
  token binding to sessionId (rogue/race); instant FIN/SIGKILL detection
  (assert `< 1500ms`); malformed `Host` without crashes; CSRF/Origin/DNS-rebinding/JSON
  Content-Type (403/415); spawn error; disk transcripts + `limit/offset` pagination;
  prompt-at-creation; `msg.state` limits; events + batch `/sessions/status`;
  honest `/stop`; token-binding cleanup after the child exits.
- **Test dependencies**: `bash`, `node` (≥22: global `fetch` and `WebSocket`
  inside the built-in node test), `curl` (only for `/health` probes), `mktemp`.
  The `a-pi` submodule is **not needed** for the tests.
- The disk-session fixture is a `.jsonl` placed in `$TMP/sessions` (written by the test itself).

### What is missing

There is no linting/typechecking at the root (`a-pi` has biome/tsc, but it is a subrepo with its own
setup). There are no UI tests. There is no E2E with a **real** a-pi-spoke — and it is currently
blocked: the pinned `a-pi` commit (`f925ebc`) has no spoke shim
(`grep A_PI_HUB_URL` in the submodule is empty), even though the README links to it.

---

## CI (tests/lint/typechecking, workflow)

Principle: **fast, free, no secrets, no submodule**. The main CI
runs in seconds and requires nothing but Node + bash + curl.

### Jobs of the main workflow `.github/workflows/ci.yml`

**`lint`** (ubuntu-latest, ~30 s):
```bash
node --check hub.mjs
node --check mcp.mjs
node --check mcp-client.mjs
node --check ui/app.js        # browser script without import/export — parses fine
bash -n test-hub.sh
bash -n install.sh
shellcheck test-hub.sh install.sh   # installed via: sudo apt-get install -y shellcheck
```
`shellcheck` is new but cheap; initially it can be marked
`continue-on-error: true` (warnings may surface in the scripts), then tightened.

**`test`** (matrix, ~1 min):
```yaml
strategy:
  fail-fast: false
  matrix:
    node: [22, 24]        # 22 — the declared floor (README: Node 22+), 24 — current LTS
    os: [ubuntu-latest]
    include:
      - { os: macos-latest, node: 24 }   # signal logic (SIGUSR1/2) on BSD signals
```
Each combination:
```bash
./test-hub.sh
```
Checkout **without** submodules (the fake spoke is self-contained), `setup-node` without cache
(there are no dependencies).

**`install-smoke`** (ubuntu-latest, optional, ~30 s) — `install.sh` mutates
`$HOME`, so isolate HOME:
```bash
export HOME="$RUNNER_TEMP/home" && mkdir -p "$HOME"
./install.sh                          # systemctl --user is unavailable — the else branch runs
test -x "$HOME/.local/bin/a-pi-hub"
"$HOME/.local/bin/a-pi-hub" --port 0 &   # or a short /health probe via a test-like free_port
```
The point: catch install.sh breakage (for example, when file names are refactored) —
today nothing checks that.

### Lint/typechecking (what applies and what does not)

- **Syntax**: `node --check` ×4 + `bash -n` ×2 — already part of the repo's culture, the baseline.
- **Best candidate for "real" root linting**: Biome (the same one as in `a-pi`) —
  a single binary without node_modules, `npx @biomejs/biome check hub.mjs mcp*.mjs ui/app.js`.
  The "enable or not" decision is a separate step; the plan recommends enabling it
  **after** the first green CI (otherwise lint noise mixes with CI setup).
- **Typechecking**: the code is plain JS without JSDoc; `tsc --checkJs` would currently produce more
  noise than value. Future prospect (not for the first stage): JSDoc on public
  functions + `tsc --noEmit --allowJs --checkJs`. A TypeScript conversion is not needed.
- We **do not** pull `a-pi`'s own lint/tests into our CI — the fork has its own setup; our
  responsibility is the gitlink pin and integration.

### Node matrix and platforms

- Node: **22.x** (floor: global `WebSocket`/`fetch` in the test; `server.closeAllConnections` in the hub) and **24.x** (LTS).
- OS: ubuntu-latest (primary) + macos-latest (one combination, for signals/TTY semantics).
- **Windows — out**: bash tests with `SIGUSR1/2`/`SIGKILL` are irrelevant there; this is
  honest and matches the README ("Linux/macOS").

### Timeouts/smoke checks

- `timeout-minutes` on every job: `lint`/`install-smoke` — 5, `test` — 10
  (normal runtime ~1.2 s; headroom for a slow runner).
- Inside `test-hub.sh`, timeouts already exist (`waitFor` 3s, WS-connect 2s, raw-socket 2s,
  FIN/SIGKILL assert `< 1500ms`); `trap cleanup EXIT` kills the hub and cleans tmp —
  no hanging processes are left in CI.
- `concurrency: { group: ci-${{ github.ref }}, cancel-in-progress: true }` —
  redundant runs are cancelled.

---

## CD (releases/publishing/deployment)

### Publishing model

The project is **not an npm package** (there is no `package.json`; `install.sh` installs from the repo
directory). So CD = **GitHub Releases + git tags**, and "deployment" = the user running
`./install.sh` (the README already documents `git clone --recurse-submodules`). There is no separate
server-side deployment and none is needed (the hub is a local tool on 127.0.0.1).

### Versioning (SemVer)

- Tags `vMAJOR.MINOR.PATCH` (there is already `v0.1.0` → `8deb7f9`; the style is established).
- **Single source of truth is currently smeared**: the version lives in the tag and in
  `mcp.mjs` (`SERVER_INFO.version = "0.1.0"`). The release checklist must update
  `SERVER_INFO` (minor/patch — manually; in the future — read from a `VERSION` file
  or `git describe`, but that is a code change — outside this plan).
- Policy: 0.x — breaking changes are allowed in minor; from 1.0.0 — strict SemVer
  for REST and the `/spoke` protocol and the entry contract (`{type,role,id,preview,text}`).
  Breaking the spoke↔hub protocol = major (or minor with an explicit changelog entry in 0.x).

### Changelog

- Introduce `CHANGELOG.md` (Keep a Changelog) — manually for each release.
- The commit history is already conventional (`feat:`, `fix:`, `refactor:`, `docs:`…),
  so release notes can be generated with
  `gh release create … --generate-notes` (or git-cliff from conventional commits)
  and supplemented with a changelog section. Recommendation: `--generate-notes` + a manually
  edited `CHANGELOG.md` — minimal infrastructure.

### What goes into a release

- A GitHub Release for the tag: notes + GitHub's automatic source tarballs.
- **Caveat**: GitHub tarballs **do not contain the submodule contents**. Release notes
  must repeat the `git clone --recurse-submodules` instructions (the README already
  warns about this; duplicate it in the notes because the tarball is tempting to download).
- Optional (not the first stage): attach an artifact
  `a-pi-hub-<ver>.tar.gz` with the manager files (`hub.mjs mcp*.mjs ui/ LICENSE README.md`)
  to the Release — then `install.sh` could be adapted to install from the artifact without a
  git clone (that is already an install.sh change — a separate task).
- npm publishing is **not needed now** (no `package.json`). If the hub is later
  installed via `npm i -g`: add a minimal `package.json`
  (`bin: {a-pi-hub, a-pi-spoke}`, `files`, `engines.node >=22`) and a `publish` job
  with an `NPM_TOKEN` secret in a protected `release` environment. In this plan it is a
  reserve, not a step.

### Deploy check

"Deploy" = `install.sh`; it is checked by the `install-smoke` CI job (see above). That is
enough: the user has one production system, and changing it from CI is neither possible nor needed.

---

## GitHub Actions workflows (triggers/jobs/permissions/secrets)

General security principles (the repo is **public**):

- Every workflow has top-level `permissions: contents: read`; privilege escalation
  only per specific job.
- **Never** `pull_request_target` + checkout of PR code. Only `pull_request`
  (a fork PR event runs with a read-only `GITHUB_TOKEN` and sees no secrets —
  that is exactly what we want: there are no secrets in test/lint at all).
- Checkout in test jobs: `persist-credentials: false`.
- Pin actions to **full commit SHAs** (supply chain) + Dependabot
  (`package-ecosystem: github-actions`) to keep them updated.
- No self-hosted runners (especially on pull_request).
- `timeout-minutes` on all jobs. In publish/release — `if: github.repository == 'DaniK-51/a-pi-hub'`.

### 1. `.github/workflows/ci.yml`

```yaml
name: ci
on:
  pull_request:            # any branch, including forks — no secrets, read-only
  push: { branches: [main] }
permissions:
  contents: read
concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: true
```
Jobs:
| job | runner | what it does | permissions | timeout |
|---|---|---|---|---|
| `lint` | ubuntu-latest | `node --check` ×4, `bash -n` ×2, `shellcheck` | `contents: read` | 5 min |
| `test` (matrix node 22/24 × os) | ubuntu/macos | `./test-hub.sh` | `contents: read` | 10 min |
| `install-smoke` | ubuntu-latest | `install.sh` into an isolated `$HOME` | `contents: read` | 5 min |

No secrets. The submodule is not checked out.

### 2. `.github/workflows/release.yml`

```yaml
name: release
on:
  push: { tags: ['v*'] }   # tags only; fork PRs never trigger it
permissions:
  contents: read           # escalation — per the release job
```
Jobs:
| job | needs | what it does | permissions |
|---|---|---|---|
| `test` | — | full `./test-hub.sh` run (node 22 + 24) — a release never ships with red tests | `contents: read` |
| `lint` | — | the same set as in ci.yml (can be moved to a reusable `workflow_call`) | `contents: read` |
| `release` | test, lint | `gh release create "$GITHUB_REF_NAME" --generate-notes` (verify the tag against `SERVER_INFO.version` in `mcp.mjs` — fail if it does not match: that is the guard against a forgotten bump) | `contents: write` |

- Secrets: only the built-in `GITHUB_TOKEN` (`contents: write` on the `release` job).
  No other secrets exist or are needed.
- Environment `release` (optional, but recommended): protection rules +
  required reviewers — release publishing is approved manually.
- `if: github.repository == 'DaniK-51/a-pi-hub'` on the `release` job — protects against
  running on forks (there are no secrets there anyway, but we should not publish releases from them).

### 3. Optional, later: `.github/workflows/e2e-spoke.yml`

`on: { workflow_dispatch, schedule: ['0 4 * * 1'] }` (nightly/manual — not on every
push: it is heavy). Jobs: checkout `--recurse-submodules` → `npm ci && npm run build`
in `a-pi/` → start the hub with a real `A_PI_SPOKE_BIN` → check
`POST /sessions` → spoke registration in `/sessions` → `get_state` → `/stop`.
**Blocked**: the pinned `a-pi` (`f925ebc`) has no spoke shim
(`A_PI_HUB_URL` is not found in the submodule) — add the job only after the
spoke extension lands in the `a-pi` fork and the pin is updated. Test requirements:
work **without model keys** (registration/state/stop only, no `message`).

### Triggers — summary

| Event | workflow | secrets | permissions |
|---|---|---|---|
| PR (including from a fork) | ci.yml | none | `contents: read` |
| push to main | ci.yml | none | `contents: read` |
| push of tag `v*` | release.yml | `GITHUB_TOKEN` (write on 1 job) | `contents: write` only on `release` |
| cron / manual | e2e-spoke.yml (later) | none | `contents: read` |

---

## Hub↔spoke tests in CI

How exactly to bring up the pair in CI — based on the facts in the code:

1. **The spoke is fake, but a live process.** `test-hub.sh` generates
   `$TMP/fake-spoke.mjs` itself and passes it to the hub via `A_PI_SPOKE_BIN`; the hub actually
   spawns it (`spawn(..., {detached:true})`) with `A_PI_HUB_URL`/`A_PI_HUB_TOKEN`.
   Covered: register/ack/event/state, token binding, race/rogue, reconnect
   by signals, process killing, honest `/stop`, spawn failure. This is **not
   a mock of calls**, but a mock of the external binary only (`a-pi`) — the protocol and processes are real.
2. **Headless and no network**: the hub listens on `127.0.0.1` (default `A_PI_HUB_HOST`), the port is
   a free random one (via `node:net`), sessions are in `mktemp -d`
   (`PI_SESSIONS_DIR`), there are no external requests. Nothing needs to be masked/proxied;
   the runner firewall does not get in the way.
3. **The submodule is not needed** — `actions/checkout` without `submodules`. This keeps CI
   fast (a-pi is ~230 MB) and independent of fork availability.
4. **Processes and signals**: the ubuntu/macos units handle
   `SIGUSR1/2`, `SIGKILL`, FIN correctly; `trap cleanup EXIT` guarantees cleanup. No zombies or
   listening ports remain after a run.
5. **Smoke checks**: every run is already a smoke suite (26 checks in ~1.2 s) +
   a separate `install-smoke` job. An extra "start hub and hit /health"
   job is not needed — it is inside test-hub.sh.
6. **What is NOT covered** (and is honestly marked): a real `a-pi` spoke (see e2e above),
   the browser UI (see risks), the `mcp.mjs` MCP transport end-to-end (today
   only `node --check` is used; a future prospect is a mini-test via
   `mcp-client.mjs` against a running hub: `initialize` + `sessions_list`).

---

## Step-by-step rollout

Order — from "almost free already" to "when needed":

1. **`.github/workflows/ci.yml`**: `lint` + `test` jobs (matrix node 22/24,
   ubuntu; macos — one combination). No secrets, no submodule.
   Verify green on PR and push to main.
2. **`install-smoke` job** in ci.yml (isolated `$HOME`).
3. **shellcheck** in `lint` (first `continue-on-error`, then hard-fail).
4. **`main` branch protection**: required checks = `lint`, `test (22, ubuntu-latest)`,
   `test (24, ubuntu-latest)`; linear history (the history is already conventional).
5. **`CHANGELOG.md`** (Keep a Changelog) + a short `RELEASING.md` checklist:
   update `SERVER_INFO.version` in `mcp.mjs` → changelog → `git tag vX.Y.Z` → push the tag.
6. **`.github/workflows/release.yml`**: `test` → `lint` → `release`
   (`gh release create --generate-notes`, verify tag ↔ `SERVER_INFO.version`,
   environment `release`).
7. **Dependabot for github-actions** (keeps action pins up to date).
8. **(later)** Biome lint for the root; **(later)** e2e-spoke.yml after the
   spoke shim appears in `a-pi`; **(later)** UI tests; **(optional)** npm packaging.

Steps 1–2 can be done in one PR; 5–6 in a second one (with an example tag).

---

## Risks/caveats

1. **Timing asserts may flake on loaded runners**: `FIN detected < 1500ms`
   and `SIGKILL detected < 1500ms` (1–23 ms locally — plenty of headroom, but CI runners
   can be noisy neighbors). Mitigation: `timeout-minutes`, do not schedule heavy
   jobs in parallel; if flakes do occur, allow a single-step retry
   (careful: it masks regressions) or make the threshold configurable via env
   (a test-code change — a separate task).
2. **Fake spoke ≠ real a-pi**: the tests cover the hub side of the protocol and
   spawning, but not the fork itself. Worse: the pinned `a-pi` (`f925ebc`) has **no**
   spoke extension (`A_PI_HUB_URL` is absent), even though the README
   says it "lives in a-pi". Until that is clarified (a spoke shim in the fork + a pin
   update), E2E with real spawning is impossible. Separately: e2e must work without
   model keys.
3. **Submodule**: `shallow=true` in `.gitmodules` — checkout with
   `submodules: true` works, but a-pi is ~230 MB; therefore check out the submodule
   **only** in e2e. GitHub source tarballs do not include submodules — mention this in
   the release notes. Updating the a-pi pin is a normal PR
   (`git submodule update --remote` + run ci.yml).
4. **Version in two places**: tag vs `mcp.mjs` `SERVER_INFO`. The release workflow
   fails on a mismatch (see release.yml) — that is the safeguard against a forgotten bump.
5. **`install.sh` mutates `$HOME` and systemd** — in CI only in an isolated
   `$HOME=$RUNNER_TEMP/home`; `systemctl --user` is unavailable on the runner — the script
   already has an `else` branch, and the test accounts for it.
6. **Windows users**: the tests are irrelevant there (bash + POSIX signals) —
   we do not promise support and do not run them in CI; macOS is covered by one combination.
7. **UI without tests**: risk of web console regressions; minimum — extend
   `test-hub.sh`/`install-smoke` with a check that the hub serves `/`, `/app.js`,
   `/styles.css` (curl statuses), maximum — a Playwright job later (push to main/manual only,
   not on every PR: expensive).
8. **Public repo = attacks via PRs/actions**: SHA pins, `contents: read` by
   default, secrets only in the tag-triggered release.yml (unreachable from PRs), no
   self-hosted runners, `persist-credentials: false` in checkout.
9. **Cost/quotas**: for a public repo, standard runners are free;
   macOS runners have strict concurrent-run limits — hence only
   one macos combination and `cancel-in-progress`.
10. **`mcp.mjs`/`mcp-client.mjs` are barely tested** (syntax only) —
    the least covered code after the UI; a candidate for a mini integration test
    (initialize + tools/list against a running hub) within `test-hub.sh` or
    a separate `test-mcp.sh`.
