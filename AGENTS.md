# AGENTS.md — a-pi-hub

Guidance for humans and agents working in this repository.

**a-pi-hub** is a local session manager for pi (hub-and-spoke): the hub (`hub.mjs`)
registers pi sessions, routes actions, fans out sensors, spawns and stops pi
processes; a web console and an MCP server are included. The `a-pi` submodule is
the pi fork (the agent the hub manages). The hub spawns **bare `a-pi`** — its
builtin spoke dials the hub back (env contract `A_PI_HUB_URL` /
`A_PI_HUB_TOKEN` / `A_PI_SPOKE_NAME`, see README “Spoke env contract”); there
is **no spoke launcher** (`a-pi-spoke` is deprecated, `A_PI_SPOKE_BIN` is a
legacy override only). This is a **public** repository. The
web console is a full alternative interface to the API (session cards, button
actions, session history, and a Ctrl+K command palette); the input line and
slash commands remain available.

---

## Language

**English.** All text — docs, code comments, PR descriptions, commit messages —
is written in English. Keep it idiomatic and clear (not machine-translated).
Code identifiers, paths, and commands stay as they are.

## Commits

We follow [Conventional Commits](https://www.conventionalcommits.org/).

**Format:**
```
type(scope): subject

body

footer
```

**Types:**
- `feat` — a new feature
- `fix` — a bug fix
- `docs` — documentation only
- `style` — formatting/whitespace (no logic change)
- `refactor` — a code change that neither fixes a bug nor adds a feature
- `perf` — a performance improvement
- `test` — adding or correcting tests
- `build` — the build system or external dependencies
- `ci` — CI configuration and scripts
- `chore` — routine maintenance (no src/test change)
- `revert` — reverting a commit

**Scope** (optional): the section of the codebase in parentheses — `(hub)`,
`(mcp)`, `(ui)`, `(release)`, `(install)`.

**Subject:** short description — **imperative mood**, lowercase, no trailing
period, ≤ 72 chars ("add", "fix", "remove" — not "added"/"fixes").

**Body** (optional): explain **why** (not just what), wrapped at ~72 chars,
separated from the subject by a blank line.

**Footer** (optional):
- `BREAKING CHANGE: <description>` — for breaking changes (also mark the
  subject with `!` after the type/scope: `feat!:`, `feat(api)!:`).
- `Refs #123` / `Closes #456` — reference issues/PRs.

**Rules:**
- One logical change per commit; do not mix unrelated changes.
- English. No secrets, tokens, or PII.
- A reader should understand the change from the subject + body without the diff.

**Examples:**
```
feat(hub): add session compaction support

fix(install): no longer fail without a systemd user session

ci(release): drop the release environment so releases don't create deployments

docs: translate CI/CD docs and workflow comments to English

feat(api)!: change the session message payload

BREAKING CHANGE: the message payload now uses { type, role, id, text }.
```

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
- `./test-integration.sh` — the real end-to-end test (real `a-pi` ↔ hub:
  spawn, registration, prompt, assistant reply, `session_stop`, token flow;
  self-contained, free ports, no leftover processes). Interface for automation:
  `A_PI_BIN`, `HUB_MJS`, `--quick`; exit codes 0/1/2; `ok`/`fail` per step.
- `install-smoke` — installs into an isolated `$HOME` and probes `/health`, `/`,
  `/ui/app.js`, `/ui/styles.css`.

### Review evidence: a real run, not just the diff

**Evidence = a real run.** For any user-facing change (install, scripts, docs,
CI), the reviewer must execute the user path themselves — `install.sh` in an
isolated `$HOME`, `./test-integration.sh`, the documented commands — and check
the actual output, not only the diff. PR bodies state Evidence as concrete
commands + their real output (no “should work”); a reviewer repeats those runs
before LGTM. If a claim cannot be demonstrated by a run, it is not evidence.

## The `a-pi` submodule

- `a-pi` is a submodule (the pi fork, the agent the hub manages). Clone with
  `git clone --recurse-submodules`. GitHub's automatic source tarballs do **not**
  include it — release assets must bundle it. Don't modify the submodule's
  content here; change it in its own repository.

## Agents & orchestration

- Subagents notify the orchestrator of completion **via the MCP** (a-pi-hub
  `session_notify` — parent routing, no id needed; `session_send` with
  `queue:true` for plain prompts), not just by writing a file.
- The MCP vocabulary mirrors the REST API: for dead sessions use
  `session_resume` and `queue:true` on `session_send`/`session_follow_up` (see
  README: “Resuming dead sessions”, “Message queue”); for waiting on outcomes
  use `session_wait` instead of sleep loops.
- Quality loop: **implementation + an independent review**. Routine tasks → a
  fast model; review and bug analysis → a stronger model.
- Keep changes scoped; verify with `./test-hub.sh` and the CI before finishing.

## MCP layer

The design law: **`a-pi` is a minimal harness and never grows; every functional
“trick” of ours lives in the MCP layer** (`mcp.mjs` over the hub's REST), which
is invisible to anyone who does not register the server. New daily-work
features go into the MCP layer, not into a-pi and not into one-off scripts.

- Daily orchestration runs on the native tools — `hub_status`,
  `sessions_list`/`sessions_status`/`sessions_search`,
  `session_state`/`session_messages`/`session_events`,
  `session_send`/`session_steer`/`session_follow_up`, `session_notify`,
  `session_wait`, `session_spawn`/`session_resume`/`session_stop`,
  `session_compact`/`session_set_name` (README: “MCP layer” for mechanics and
  configuration). REST/curl stays the transport underneath, not the workflow.
- `session_notify` is the report channel: without an id it reaches the caller's
  parent (the hub tracks who spawned whom), never interrupts the recipient's
  turn, and queues for dead sessions. `session_wait` replaces sleep loops
  (`turn_done`/`event`/`session_up`/`session_dead`).
- Hub-created agents get exactly the `a-pi-hub` MCP server (selective spawn,
  `A_PI_HUB_SPAWN_MCP=only`) — foreign user servers never connect to them.
- Tests: `./test-hub.sh` covers the dictionary and notify/wait mechanics;
  `./test-integration.sh` runs the real agent chain (spawn over MCP → notify →
  delivery) — extend both when the layer grows.

## Resource & launch control (mandatory for agents)

An agent **monitors what it launches** and **never acts mindlessly**:
- **Control sub-processes** — every tool call is a process (grep over a monorepo, builds, `test.sh`
  with tens of thousands of tests). Don't blindly spawn heavy/parallel runs; run the full test suite
  once at the end, not every iteration.
- **Self-manage flash agents** — if orchestrating subagents, control their count, lifecycle, and
  don't leave them running; keep 1–2 parallel at most.
- **Think gigabytes, not tokens** — RAM/disk are eaten by artifacts (`node_modules`, cargo `target`,
  caches, clones, parallel test workers). Clean up after yourself; split long work into small batches.
- **Nothing mindlessly** — before launching anything heavy, consider if it's needed and watch the result.
