# PUBLISH-REPORT — publishing pihub → a-pi-hub

Date: 2026-12-25 · Repository: https://github.com/DaniK-51/a-pi-hub (public, MIT, `main`)
Tag: `v0.1.0` → `8deb7f9` · Working directory: `~/a-pi-hub`
Submodule: `a-pi` @ `f925ebc` (https://github.com/DaniK-51/a-pi.git, main).

*Note: in this report, sensitive literals are kept neutral — the private source
repo is "the source repo", the home-directory path is `~`, model identifiers are
"model identifiers", and internal tooling is named generically. That mirrors the
scrub applied to the published history.*

## What was done

### 1. Extraction with history (git filter-repo)
- Cloned the source repo into a fresh `a-pi-hub` directory and ran
  `git filter-repo --path pihub` → the pihub history is preserved (31 → 26
  commits after cleanup; empty ones died out).
- Removed from history (invert-paths): the nine internal orchestrator/review
  scripts (eight orchestrators plus `re-review.mjs`).
- `--replace-text` as prescribed by the plan: absolute home paths → `REDACTED`,
  the internal repo name → `a-pi-hub`, model identifiers → `MODEL`.
- **Extra passes** (the plan-literal run left crumbs, see "Decisions"):
  `…/MODEL` → `MODEL`; dropped the README row about the orchestrator scripts;
  `--replace-message` rewrote the messages of internal commits (orchestrators,
  quality loop tooling, internal review codes) into meaningful ones; review
  codes scrubbed from texts.
- `git log`: 26 meaningful conventional commits of history + 6 new ones; nothing
  internal left.

### 2. Layout + submodule
- `pihub/*` → repo root (`git mv`): `hub.mjs`, `mcp.mjs`, `mcp-client.mjs`,
  `ui/`, `test-hub.sh`, `README.md`.
- `git submodule add https://github.com/DaniK-51/a-pi.git a-pi`
  (gitlink 160000 @ f925ebc).
- `.gitmodules`: `shallow = true` (the fork is ~230 MB pinned to one commit —
  full clones kept failing).

### 3. Full rebrand (hub↔spoke kept in sync; test-hub.sh green afterwards)
| Was | Became | Where |
|---|---|---|
| `PIHUB_URL` | `A_PI_HUB_URL` | hub.mjs (spawned children), test-hub.sh |
| `PIHUB_HOST` / `PIHUB_PORT` / `PIHUB_UI_DIR` / `PIHUB_URL_HTTP` | `A_PI_HUB_*` | hub.mjs, mcp.mjs |
| `PI_SPOKE_TOKEN` | `A_PI_HUB_TOKEN` | registration token env (hub→children) |
| `PI_SPOKE_BIN` (`~/.local/bin/pi-spoke`) | `A_PI_SPOKE_BIN` (`~/.local/bin/a-pi-spoke`) | hub.mjs, install.sh |
| `PI_SPOKE_NAME` | `A_PI_SPOKE_NAME` | hub.mjs → children |
| `[pihub]` | `[a-pi-hub]` | hub.mjs logs |
| `service: "pihub"`, `SERVER_INFO "pihub"` | `"a-pi-hub"` | /health, mcp.mjs |
| `piHub` | `A-Pi-Hub` | headings/comments |
| `~/.local/share/pihub`, `pihub.service` | `~/.local/share/a-pi-hub`, `a-pi-hub.service` | install.sh |
| `pi-spoke` (UI/brand) | `a-pi` / `spoke` | ui/, comments |
| `pihub-theme` (localStorage) | `a-pi-hub-theme` | ui/app.js |

Untouched (per the rules): JS identifiers (`PI_SPOKE`, functions), external
URLs/domains (github.com/DaniK-51/a-pi, OpenChatUI, Google Fonts),
`PI_SESSIONS_DIR`, `NODE_BIN`.

### 4. Cleanup for publication
- `ui/index.html`: dropped the `/home/...` workdir defaults (empty value — the
  hub falls back to `process.cwd()`) and the model defaults (placeholders).
- Portability: the spoke path is only via `A_PI_SPOKE_BIN`/the launcher, no
  hardcoding.
- Final grep: no secrets/PII/emails/tokens in the tree (false positives were
  `disk-sess`/identifiers). Personal data is limited to git authorship (as in
  the original history).

### 5. Documentation & presentation
- **README.md** (rewritten): what it is, the hub-and-spoke diagram, quick start
  with `git clone --recurse-submodules`, the `a-pi` dependency, install.sh, the
  REST API (`/spoke` WS, `/sessions`, `/sessions/:id/message`, SSE `/events`,
  state/messages/stop), the entry contract, security, the spoke↔hub protocol,
  MCP (`mcp.mjs`), the UI, an env reference, tests. No references to the source
  repo, model names or the internal quality loop.
- **LICENSE** — MIT, Copyright (c) 2026 DaniK-51.
- **install.sh** — hub install: `~/.local/share/a-pi-hub`, `a-pi-hub` and
  `a-pi-spoke` launchers (the latter delegates to `a-pi`/`A_PI_BIN`), MCP
  `a-pi-hub`, systemd `a-pi-hub.service`.
- GitHub: public, plan-specified description, topics
  `pi,hub,orchestration,mcp,ai-agent,sessions,tui`,
  homepage → https://github.com/DaniK-51/a-pi.

### 6. Tests
- `test-hub.sh` is self-contained (repo files + node + curl only), run on a
  clean tree export and on a fresh clone from GitHub:
  **ALL HUB SMOKE TESTS PASSED**.

### 7. Publication
- `gh repo create DaniK-51/a-pi-hub --public --source . --push` → `main` pushed.
- `git tag v0.1.0` → pushed (points at `8deb7f9`).
- Verification from GitHub: `git clone --recurse-submodules` (submodule
  fetches) → `node --check` → `./test-hub.sh` (green) → `install.sh` (in a
  sandboxed `HOME`) → running the installed hub: `/health` →
  `{"service":"a-pi-hub"}`, the UI serves, cross-origin POST → 403; MCP
  `mcp.mjs`: initialize + tools/list respond with `serverInfo: a-pi-hub`.

## Verification

- History: 32 commits; grep over all blobs+messages: no orchestrator scripts,
  no home-directory paths, no source-repo name, no model identifiers, no
  quality loop references, no review codes.
- Tree: 10 entries — `.gitmodules LICENSE README.md a-pi/ hub.mjs install.sh
  mcp-client.mjs mcp.mjs test-hub.sh ui/` (exactly the scope + LICENSE +
  install.sh).
- Rebrand: `test-hub.sh` green; live hub start; spawned children receive
  `A_PI_HUB_URL`/`A_PI_HUB_TOKEN`/`A_PI_SPOKE_NAME` (the fake spoke in the tests
  registers with them); the spoke contract is in sync between hub.mjs and
  test-hub.sh (hub↔spoke not desynced).
- README/LICENSE in place (MIT); `install.sh` exits 0 (systemd honestly skipped
  in the sandbox).
- The source repo was not modified (read-only); nothing was pushed to any other
  repository.

## Decisions (deliberate deviations from the plan)

1. **Directory**: `~/a-pi-hub` (per the task bounds), not the plan's
   `a-pi-hub-src`.
2. **Token env**: the plan's row `PIHUB_TOKEN → A_PI_HUB_TOKEN` had no matching
   variable in the code; the actual registration token env `PI_SPOKE_TOKEN` was
   renamed to `A_PI_HUB_TOKEN` (the row's target). `PI_SPOKE_NAME` →
   `A_PI_SPOKE_NAME` (following `PI_SPOKE_BIN` → `A_PI_SPOKE_BIN`).
   `PIHUB_HOST/PORT/UI_DIR/URL_HTTP` → `A_PI_HUB_*` — a full prefix rebrand
   (hub-internal, does not affect the coupling).
3. **Extra history cleanup**: the plan's replace-text left `…/MODEL` remnants
   and mentions of the internal tooling in commit messages (replace-text does
   not touch messages) — added regex `--replace-text`/`--replace-message`
   passes; some messages were rewritten (the plan allows: "rewrite individual
   ugly messages if needed"). `REDACTED/…` remains in old ui revisions as the
   plan's mask (scrubbed from the current tree).
4. **install.sh** is included in the repo (the plan's table rows
   `~/.local/share/pihub`/`pihub.service` and the README "install" imply it);
   the plan's scope list did not mention it.
5. **README** — kept in the structure of the original (now translated to
   English). The plan's line "Dependencies: a-pi + pi-spoke (bundle)" names a
   `pi-spoke` that does not exist — per the decision "there is no separate
   pi-spoke", only `a-pi` is listed as a dependency.
6. **shallow submodule + tag move**: `v0.1.0` moved from `865a57e` to
   `8deb7f9` (added `.gitmodules shallow = true`; the repository had been
   created minutes earlier).
7. **install.sh was verified in a sandboxed `HOME=/tmp/fake-home`** — the real
   system/services were not touched (per the task bounds).

## Remaining work

- **Align the env contract with the a-pi side** (spoke): `A_PI_HUB_URL`,
  `A_PI_HUB_TOKEN`, `A_PI_SPOKE_NAME`. a-pi has no spoke code yet (search for
  the old URL env in the a-pi tree: 0 matches), so a live hub↔a-pi-spoke check
  becomes possible once the spoke lands in a-pi.
- The real end-to-end spawn via `A_PI_SPOKE_BIN` is verified with a fake spoke
  (test-hub.sh); a live `a-pi-spoke` requires a built a-pi (the install.sh
  launcher delegates to `a-pi`/`A_PI_BIN`).
- The GitHub homepage points at https://github.com/DaniK-51/a-pi — change it if
  a different URL is wanted.
- Tests require Node 22+ (the fake spoke uses the global `WebSocket`) — noted in
  the README.
- This report is published in the repository (translated to English).
