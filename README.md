# A-Pi-Hub — session manager for pi (hub-and-spoke)

`A-Pi-Hub` (`a-pi-hub`) is a local session manager for pi: a session registry,
action routing, fan-out sensors, plus **spawning and stopping** pi processes.
Comes with a web console and MCP out of the box.

Sessions connect to the manager as **spokes**. The spoke functionality lives
inside [`a-pi`](https://github.com/DaniK-51/a-pi) — a fork of pi (vendored here
as a submodule): the hub spawns plain `a-pi`, and `a-pi` dials back into the hub
over WS (builtin spoke — no launcher in between).

```
              (a-pi)             (a-pi)            (a-pi)
                 │                  │                 │
                 └──────────────►  A-Pi-Hub  ◄────────┘
   curl/MCP/UI ──────────────────────►  REST · WS · SSE
```

Three sources of sessions:

- **Spokes** — pi sessions that dial in themselves (`WS /spoke`): full control
  (actions) plus live sensors.
- **Disk** — existing pi `.jsonl` sessions on disk (`PI_SESSIONS_DIR`, defaults
  to `~/.pi/agent/sessions`): transcript/state read straight from the file, plus
  **resume** (bringing the session back via a respawned spoke, see below).
- **Hub-created** — the hub spawns new `a-pi` processes itself via
  `POST /sessions` (with an `A_PI_HUB_TOKEN` bound to the `sessionId`) and owns
  their processes.

## Install & quick start

Two commands:

```bash
npm install -g --ignore-scripts @danik-51/a-pi-coding-agent   # a-pi (agent + builtin spoke)
git clone --recurse-submodules https://github.com/DaniK-51/a-pi-hub && cd a-pi-hub && ./install.sh
```

`install.sh` does everything local, unattended and idempotent (re-runs keep
existing tokens):

- manager files -> `~/.local/share/a-pi-hub`, commands -> `~/.local/bin`
  (`a-pi-hub`, `a-pi-hub-mcp`);
- generates the hub tokens `A_PI_HUB_API_TOKEN` / `A_PI_HUB_SPOKE_TOKEN` into
  `~/.config/a-pi-hub/env` (mode 0600 — never printed, only the file path);
- registers the MCP server in `~/.pi/agent/mcp.json`, installs and starts the
  systemd user service `a-pi-hub.service` (with `EnvironmentFile=` the token
  file);
- ends with a **self-check**: the installed hub starts on a free port and a
  real `a-pi` is spawned through it — `SELF-CHECK PASSED` means the whole path
  works (a missing `a-pi` is reported honestly instead).

Then drive it (loopback requests need no token; remote ones always do):

```bash
# sessions: let the hub spawn one (the hub runs plain `a-pi`)
curl -s -X POST http://127.0.0.1:8788/sessions \
  -H 'Content-Type: application/json' \
  -d '{"workdir":"/tmp","name":"demo","prompt":"hello"}'

# inspect and drive
curl -s http://127.0.0.1:8788/sessions
curl -s -X POST http://127.0.0.1:8788/sessions/<id>/message \
  -H 'Content-Type: application/json' -d '{"message":"hello"}'
curl -s -N http://127.0.0.1:8788/sessions/<id>/events   # live SSE stream

# web console
open http://127.0.0.1:8788/
```

For agents: the MCP server is registered by `install.sh` (`~/.pi/agent/mcp.json`,
entry `a-pi-hub` -> `a-pi-hub-mcp`). Tokens are **not** part of the entry:
`mcp.mjs` reads them from `~/.config/a-pi-hub/env` itself (environment first,
then the file), so a plain entry works out of the box:
`{ "mcpServers": { "a-pi-hub": { "command": "node", "args": ["/path/a-pi-hub/mcp.mjs"], "exposure": "direct" } } }`.
See “MCP layer” for the tool dictionary and the notify/parent mechanics.

`install.sh` also unifies the data worlds when it can (UX B1): if the old
`~/.pi/agent` exists and `~/.a-pi/agent` does not, it links
`~/.a-pi/agent -> ~/.pi/agent` so pi and a-pi share one data set. An existing
`~/.a-pi/agent` is never touched; `A_PI_HUB_NO_DATA_LINK=1` opts out.

Requirements: **Node.js 22+** and [`a-pi`](https://github.com/DaniK-51/a-pi)
(submodule; carries its own license). The hub runs fine without a built `a-pi`:
disk sessions and the UI work; spawning runs plain **`a-pi`** — it needs the
a-pi release **with builtin spoke** (the spoke dials the hub itself; any a-pi
that reads `A_PI_HUB_URL` on its own qualifies — the first such version is
**a-pi 1.11.3**; see [Spoke env contract](#spoke-env-contract) below).

> **Transition note.** a-pi releases before builtin spoke do not dial the hub
> on their own. Until the first builtin-spoke a-pi release is out, the system
> keeps working on the legacy `a-pi-spoke` launcher (deprecated): point
> `A_PI_SPOKE_BIN` at it (or at anything that wraps the old a-pi). The hub
> defaults to bare `a-pi`; `A_PI_SPOKE_BIN` is a compatibility override only
> and will be removed later. `install.sh` no longer installs the `a-pi-spoke`
> launcher: an existing one is kept and flagged as deprecated — remove it (and
> any `A_PI_SPOKE_BIN` setting) once a-pi with builtin spoke is installed.

## Expose over the internet

To reach the hub from anywhere (still protected), put it behind a Cloudflare
Tunnel — two commands on your side, and the Cloudflare-account steps stay
yours (no script here ever touches your Cloudflare account):

```bash
./tunnel.sh setup --host <host>          # or: a-pi-hub tunnel setup --host <host>
./tunnel.sh setup --host <host> --start  # after the Cloudflare-side steps
```

Local setup: installs `cloudflared`, writes `~/.cloudflared/config.yml` and a
`cloudflared.service` unit (not started without `--start`), and switches the
hub into network mode (`A_PI_HUB_PUBLIC_HOSTS=<host>` drop-in) where **every**
private API request requires a bearer token. Protection is two layers:
Cloudflare Access (login/MFA at the edge) + the hub's bearer tokens
(`~/.config/a-pi-hub/env`). Spokes stay local-only.

The step-by-step Cloudflare guide (Access, one-time PIN, service tokens,
verification, rollback) is [TUNNEL.md](TUNNEL.md) — written for someone who
has never configured Cloudflare.

## Session control (actions) & sensors

Actions on a live spoke: `message`, `steer`, `follow_up`, `stop`, `abort`,
`set_thinking`, `set_tools`, `command` (slash commands), `new_session`,
`switch_session`, `fork`, `get_messages`. `ui_response` honestly returns
`ok:false`: the pi extension API does not allow answering `ctx.ui.*` dialogs.

Sensors: `get_state` (idle/streaming, model, thinking, usage/context),
`get_usage`, `get_messages` (transcript), live events (`GET .../events`).

## API (REST)

```
GET  /health
GET  /status                         hub health + counters (sessions/queues/notifications; see "MCP layer")
POST /auth/tokens                      mint a temporary bearer token {ttl?} -> {id, token, createdAt, expiresAt} (see "Auth: the static key and temporary tokens")
GET  /auth/tokens                      temporary token metadata (id/createdAt/expiresAt/lastUsedAt; never the tokens)
DELETE /auth/tokens/:id                revoke one temporary token
DELETE /auth/tokens                    revoke all temporary tokens
GET  /sessions                          all sessions (spoke/hub-created/disk)
POST /sessions                          spawn a spoke (a-pi) {workdir, model?, name?, system_prompt?, prompt?, resume?, resume_flags?, from_token?, parent_hint?}
GET  /sessions/:id                      session summary (status: connected/disconnected/dead/unknown/disk, queuedMessages, parentId)
GET  /sessions/:id/state                full status (sensors)
GET  /sessions/:id/messages             transcript (+ limit/offset)
POST /sessions/:id/message              send a message (prompt) to a session {message}
POST /sessions/:id/get_messages         transcript (same, for MCP; + limit/offset)
GET  /sessions/:id/events               SSE live events (live spokes only); ?format=json — event buffer snapshot
GET|POST /sessions/status               batch status (?ids=a,b or {ids:[...]})
GET|POST /sessions/search               history search {name?, text?, since?, until?, limit?, offset?}
POST /notify                            session_notify: gentle notification {id?, message, from_token?, parent_hint?}
GET  /notifications                     the notification feed (?session=&unread=1&limit=)
POST /notifications/read                mark read {all:true} or {ids:[...]}
POST /wait                              session_wait: {wait, id?/session?, event?, timeout?} (long-poll)
POST /sessions/:id/resume               resume a dead session {workdir?, model?, name?, system_prompt?, prompt?, resume_flags?}
POST /sessions/:id/stop                 stop a hub-created process (honest 404/400 for foreign ones)
POST /sessions/:id/<action>             actions on a live spoke (see above);
                                        message/follow_up + {queue:true} — also for dead sessions (see "Message queue")
WS   /spoke                             spoke connections (protocol below)
```

### Entry contract (`/messages`)

A live spoke (`a-pi`) and the disk parser (`hub.mjs`) emit one shared format:

```json
{ "type": "message", "role": "user", "id": "m2", "preview": "…", "text": "…" }
```

- `text` — full text up to 200000 characters, `preview` — first 200 characters;
- `[think]` / `[tool…]` stream artifacts are stripped;
- the response carries `count` (total), and with `limit`/`offset` — `total`,
  `limit`, `offset` and a page of `entries`.
- `custom_message` rows (role `custom`) are pi custom entries — among them
  `session_notify` deliveries (marked `[notify]`): incoming records, not user
  turns. pi's own projection returns them without text; the hub restores it
  from the session file so the transcript and search show what was delivered.

### Resuming dead sessions

After a reboot/crash a session survives only as a `.jsonl` on disk. `POST
/sessions` (with `resume`) and `POST /sessions/:id/resume` bring it back: the hub
respawns the spoke with `--session <session file>`, the process reopens the old
transcript and connects under the previous id.

- `resume` accepts:
  - an **id** (exact or unique prefix) — a specific session;
  - a **path** to a `.jsonl` file — used as is;
  - **`"continue"`** — the freshest (by mtime) session of the `workdir` directory.
- CLI choices (`a-pi` `packages/coding-agent/src/cli/args.ts`): interactive
  `--resume` (picker) hangs in `--mode rpc`, so it is not used; `--continue` opens
  “its own” latest session, which may differ from the session the hub checked for
  a live process — so the hub resolves the file itself and passes a deterministic
  `--session <file>`; `--session-id` silently creates a new session for an
  unknown id — also not used.
- **Safety:** resume is refused (`400`) if the session is currently connected,
  its process is still alive, liveness is unknown (a spoke without a pid), or a
  respawn for that id is already in flight and has not registered yet (a second
  writer on one `.jsonl` is impossible even on an HTTP retry). For processes
  outside the hub the check is best-effort (pids of known sessions). An in-flight
  respawn can be stopped: `POST /sessions/:id/stop` kills it before registration
  too.
- **`resume_flags`** — restrictive flags replayed on resume (a subset of
  `RESUME_FLAGS` from args.ts: `--tools`, `--no-tools`, `--system-prompt`,
  `--append-system-prompt`, `--skill`, `--models`, …): without them the resumed
  session would get a different set of access than the original run. Extension/
  MCP flags are rejected — the spoke channel belongs to the hub (`--extension`,
  `--no-mcp`). The flags are not stored in the pi session (see `resumeFlags` in
  args.ts), so the caller passes them explicitly; `system_prompt`/`model`/`name`
  from the request are replayed too (`name` only when given explicitly: resume
  does not rename). Caveat: `--no-extensions`/`-ne` and `--extension` are not
  replayed — the hub always loads its own extension channel, so a session started
  with `--no-extensions` will get extensions from the pi settings on resume.
  Note: `resume_flags` are accepted on plain (non-resume) `POST /sessions` spawns
  too — there they are simply restrictive CLI flags for the new process.
- Response: `{ok, pid, resumed: true, resumedFrom: <id>, sessionFile, …}`.

### Message queue (dead/offline sessions)

`message`/`follow_up` with `queue:true` are queued when no live spoke exists
(disk session or disconnected): `{ok:true, queued:true, queueLength}`. The queue
is delivered strictly FIFO on the next registration (resume or reconnect),
before the `prompt` from `POST /sessions`. Limits: 32 messages / 1M chars per
session, TTL 24h; overflow returns `400`. The queue lives in hub memory (it does
not survive a restart) and is visible as `queuedMessages` in `sessions_list`/
`GET /sessions/:id`. Delivery is best-effort: on a socket drop or a failed write
the unsent rest goes back to the queue, on other errors the item is dropped with
a log line.

### Restarts and orphans (a hub restart must not kill agents)

A restart of the hub — deploy, upgrade, crash — leaves hub-created agents
running (`A_PI_HUB_ORPHANS=keep`, the default; `kill` restores the old
SIGTERM-everyone behavior). Every spawn is recorded in the state file
(`A_PI_HUB_STATE_FILE`, mode 0600: registration tokens, pids, resume data), so
the next hub picks the pieces up:

- **orphans adopt themselves** — a surviving agent reconnects with its
  registration token and the hub re-establishes the session bindings and the
  parent link (random tokens are still rejected — adoption is not open
  registration);
- **auto-resume** — records whose process died while the hub was down are
  respawned through the regular resume path (`A_PI_HUB_AUTO_RESUME=off` to
  disable); a process that exits while the hub is up drops its record —
  deliberate exits are never resurrected;
- `POST /sessions/:id/stop` works for adopted orphans too (by the recorded pid).

`install.sh` restarts an active `a-pi-hub.service` on upgrade (or prints the
command), so refreshed files actually serve.

### Session statuses

Every session view (`sessions_list`, `GET /sessions/:id`, batch
`/sessions/status`) carries a `status` field:

| status | meaning |
|---|---|
| `connected` | live spoke, WS is up |
| `disconnected` | process alive, spoke offline (it will reconnect) |
| `dead` | the process the hub knew about has exited — a resume candidate |
| `unknown` | the spoke reported no pid; liveness unknown (resume is refused) |
| `disk` | only a `.jsonl` on disk |

### Auth: the static key and temporary tokens

Two layers (issue #16): the **static** `A_PI_HUB_API_TOKEN` is the master key
(mint-only authority for browsers/scripts), and short-lived **temporary**
tokens do the daily work:

```
static A_PI_HUB_API_TOKEN ──POST /auth/tokens──► temporary bearer (TTL, default 24h)
  (master key; never in                │
   browsers or scripts)        every request: Bearer <temporary>
                               (list metadata, revoke, re-issue)
```

- **Mint**: `POST /auth/tokens` `{ttl?}` → `{id, token, createdAt, expiresAt}`.
  The token is 32 random bytes (hex) and is returned exactly once; `id` is the
  short identifier used for listing and revocation. `createdAt`/`expiresAt`
  (and `lastUsedAt` in the list) are unix time in **seconds** —
  `expiresAt - createdAt` is exactly the ttl in seconds (`30m` → `1800`). **Only the static key
  mints** — the initiation and every re-issue alike: a temporary token can
  never extend its own life, so a leaked one dies with its TTL and
  `DELETE /auth/tokens` stays the kill switch. Minting is never anonymous: a
  local client without a bearer cannot create persistent credentials. The
  console's reset button re-prompts for the static key for its re-issue.
- **TTL**: `A_PI_HUB_TOKEN_TTL` — a bare number is seconds, or `<n>s`/`<n>m`/
  `<n>h` (`12h`, `30m`, `900`), always converted to seconds; default 24h, and
  the range check runs on the **converted** seconds (60s..30d) — an invalid
  env value falls back to the default with a warning (the env is policy). A
  per-mint body override (`{"ttl":"30m"}`) is an explicit request: the same
  syntax, 1s..30d, and it is **never silently ignored** — an unknown body
  field, an unknown query parameter or a malformed or out-of-range value is a
  loud `400`, never a default-TTL mint.
- **Use**: `Authorization: Bearer <temporary>` authenticates every private API
  request exactly like the static key — which stays valid everywhere (local
  tooling, backward compatibility). An expired token gets an honest
  `401 token expired — mint a new one`; a revoked one is plain `invalid token`.
  Expired tokens never count toward the brute-force lockout (the holder once
  had a valid credential); failed mints do — the endpoint is covered by
  `A_PI_HUB_AUTH_FAIL_*` like every other auth surface.
- **List & revoke**: `GET /auth/tokens` returns metadata only
  (`id/createdAt/expiresAt/lastUsedAt/expired`) — never the tokens and never
  their hashes; `DELETE /auth/tokens/:id` revokes one, `DELETE /auth/tokens`
  revokes all temporaries (the static key is never touched). Both DELETEs work
  bare: no body, no `Content-Type` needed.
- **Persistence**: temporary tokens survive a hub restart. Only their **sha256
  hashes** are stored — in `auth-tokens-<port>.json` next to the spawn state
  (mode 0600, atomic writes). The hub verifies tokens; it can never reproduce
  one, so a leaked state file grants nothing. Token plaintext exists only in
  the mint response and never reaches logs.
- **Web console**: on `401` it prompts for the *static* token, exchanges it for
  a temporary one and stores only that (plus `id` and expiry) in
  `localStorage` — the static token is never persisted. The sidebar shows the
  remaining lifetime («сессия истекает через Nч»); the 🔑 button revokes the
  stored token and re-issues a fresh one.
- **MCP layer**: `mcp.mjs` swaps the static token for a temporary at startup
  and runs on it (re-minting with the static key when it expires mid-run; if
  even that fails, the call falls back to the static token); if the hub
  refuses the initial mint it falls back to the static token with a warning on
  stderr. No auth tools join the MCP dictionary.

### HTTP API security

- Binds to `127.0.0.1` by default (`A_PI_HUB_HOST`/`A_PI_HUB_PORT`).
- **Bearer auth for the REST API** (`Authorization: Bearer <token>` — the
  static `A_PI_HUB_API_TOKEN` or a temporary token minted from it, see "Auth:
  the static key and temporary tokens" above):
  mutations and private GETs (`/sessions`, transcripts, events) return `401`
  without a valid token from the network. "Local" means the real TCP peer
  address is loopback — the `Host` header never grants access — and the request
  carries no proxy headers (`X-Forwarded-*`, `CF-Connecting-IP`, `Forwarded`);
  such clients keep working without a token in local mode. Once
  `A_PI_HUB_PUBLIC_HOSTS` is set (network mode) the token is required
  everywhere. Malformed and unknown tokens get one indistinguishable `401`
  (`invalid token`, constant-time compare).
- **Data redaction**: responses to clients without a token never carry `cwd`,
  `file` (absolute paths) or `lastMessage` (message previews).
- Mutations require `Content-Type: application/json` when they carry a body —
  and `POST` always (it is the only mutation method a browser page can forge
  without a preflight). A bodiless `DELETE` needs no extra headers (curl and
  scripts just send `Authorization`).
- Requests carrying an `Origin` must be same-origin (`Host` must match); foreign
  origins and `Origin: null` are rejected (`403`).
- DNS-rebinding `Host` headers are rejected (`403`) for both mutations and reads
  (GET with a parseable, valid, non-loopback `Host`); a broken/unparseable
  `Host` on GET does not crash the hub (kept working for `/health` and
  diagnostics).

- **Tunnel-friendly host policy**: `A_PI_HUB_PUBLIC_HOSTS=hub.example.com`
  allows that name in `Host`/`Origin` (Cloudflare Tunnel works without
  `httpHostHeader` rewrite; a rewrite is also supported via
  `X-Forwarded-Host`, trusted only from a loopback proxy and only for
  allowlisted names). Foreign hosts stay `403` — DNS-rebinding protection is
  intact.
- Cross-origin WS upgrades (`/spoke` with a foreign `Origin`) are rejected too;
  `/spoke` is additionally closed for public host names (spokes dial in over
  loopback only).
- **WS registration tokens**: `sessionId<->token` binding for hub-created
  processes (below) plus an optional shared secret `A_PI_HUB_SPOKE_TOKEN` for
  manually launched spokes. In network mode (`A_PI_HUB_PUBLIC_HOSTS` set) or
  for non-loopback peers, tokenless registration is refused (`token required`).
- **Rate limiting & brute-force lockout**: per-client request budget
  (`A_PI_HUB_RATE_*`), lockout after repeated failed auth attempts
  (`A_PI_HUB_AUTH_FAIL_*`) — covering REST auth and WS registrations alike —
  and spawn caps (`A_PI_HUB_MAX_CHILDREN`, `A_PI_HUB_SPAWN_*`) against
  fork-bombs. Rate-limit keys use the rightmost `X-Forwarded-For` entry from
  loopback (trusted proxy) clients only.
- Cross-origin WS upgrades (`/spoke` with a foreign `Origin`) are rejected too.
- The message queue is a deferred-delivery path: a queued item for an id with no
  token binding is delivered to whichever spoke registers that id next
  (hub-created ids stay protected by their token binding) — another reason to
  keep untrusted clients away from the API.

- Local non-browser clients (curl/scripts/MCP) without an `Origin` work as
  before; exposing the hub externally requires a token and/or a proxy
  (e.g. Cloudflare Access in front).

## Spoke↔hub protocol (JSON over WS)

```
spoke->hub: {kind:"register",sessionId,name,cwd,model,pid,token?,state}
            {kind:"event",event}       sensors
            {kind:"state",state}       sensors
            {kind:"ack",aid,result}    action result
            {kind:"ping"|"pong"}       heartbeat
hub->spoke: {kind:"action",aid,action,params}   actions
            {kind:"registered",sessionId}       registration ack (resets the reconnect backoff)
            {kind:"error",error}                registration/protocol errors
            {kind:"ping",t}                     heartbeat
```

`sessionId <-> token` is bound when a hub-created session registers: without the
matching token nobody can hijack another live session id; the binding is
released once the process exits.

## MCP layer (`mcp.mjs`)

**The design law: `a-pi` is a minimal harness; every functional “trick” of ours
lives in the MCP layer.** Don't use the MCP server — and none of it exists for
you: no extra tools, no extra processes, no behavior changes. The hub, its REST
API and the web console work the same with or without it.

A thin stdio MCP server for the hub: agents (pi/a-pi, Claude, IDEs) drive pi
sessions through the manager — the daily-work surface that replaces ad-hoc
scripts over REST. Registration is secret-less and works out of the box:

```json
{ "mcpServers": { "a-pi-hub": { "command": "node", "args": ["/path/a-pi-hub/mcp.mjs"], "exposure": "direct" } } }
```

(`~/.a-pi/agent/mcp.json` for pi; `exposure: "direct"` declares the tools to
the model instead of the default codemode-only access. `install.sh` registers
the entry as the `a-pi-hub-mcp` wrapper — both forms are equivalent.)

### Tool dictionary

- `sessions_list` — all sessions with state (source, `status`, `queuedMessages`)
- `hub_status` — hub health and counters: sessions by status, queue sizes,
  spawned processes, notification totals, uptime (`GET /status`)
- `session_state` / `session_messages` / `session_events` — sensors (state,
  transcript with `limit`/`offset`, event feed)
- `sessions_status` — batch status by a list of ids
- `sessions_search` — history search by name/id/cwd (`name`), transcript text
  (`text`) and dates (`since`/`until` — ISO date, epoch ms, or 10-digit epoch
  seconds); the old python-over-jsonl workflow, native
- `session_send` / `session_steer` / `session_follow_up` / `session_abort` —
  actions; `session_send` and `session_follow_up` accept `queue:true` for dead
  sessions
- `session_notify` — gentle notification to another session (below)
- `session_wait` — wait for a condition with a timeout (below)
- `session_spawn` — create a session (`workdir`, `model`, `name`,
  `system_prompt`, `prompt`, `resume`, `resume_flags`); without a `name` a
  fresh spawn with a prompt is named after the prompt's first line
- `session_resume` — resume a dead session by id
- `session_stop` — stop a hub-created process
- `session_compact` / `session_set_name` — context compaction, naming

### session_notify: notifications and parent routing

`session_notify({id?, message})` delivers a **gentle notification**: it never
interrupts the recipient's current turn. Without `id` it goes to the caller's
**parent** — the session that spawned it — so an agent reports upwards without
knowing any ids.

- **Parent routing** is hub-side: the hub records who spawned whom (the
  spawning agent's MCP server passes its own spoke binding token as
  `from_token`; the hub maps token → session → parent). The child also gets
  `A_PI_HUB_PARENT_ID` in its environment — a fallback hint for a hub that lost
  the in-memory hierarchy (restart). `session_spawn` from an agent links the
  new session to the caller automatically.
- **Delivery form** (the deliberate choice): the notification is delivered as a
  pi `follow_up` message marked `[notify]`. `follow_up` waits for the current
  turn to finish (never interrupts it) and pi records it as a `custom_message`
  entry (customType `pi-spoke`) — an *incoming record*, not a user prompt/turn.
  a-pi is frozen and its spoke action table has no “append without turn”
  primitive, so `follow_up` is the gentlest delivery available; delivery
  happens after the current turn — an idle recipient reacts right away (a turn
  is triggered), which is what report-style notifications are for. The hub
  additionally keeps its own notification record regardless of delivery.
- **Queue by default**: with no live spoke (dead/disconnected session) the
  notification goes into the existing message queue and is delivered on the
  next connect/resume (same FIFO, limits and TTL as `queue:true`).
- **The feed**: every notification is recorded hub-side (`GET /notifications`)
  with `from`, `to`, `delivered` (`live`/`queued`) and a read flag. The web
  console shows a notifications panel with an unread counter
  (`POST /notifications/read` marks it read). The records are also searchable
  (`sessions_search` finds the delivered text in the transcript).

### session_wait: conditions, not sleep loops

`session_wait({wait, id?/session?, event?, timeout?})` blocks until a condition
holds (or the timeout — default 60s, max 600s — runs out) and answers
`{ok, satisfied, timedOut, waitedMs}`:

| wait | condition |
|---|---|
| `turn_done` | the session's turn is over (it is idle) |
| `event` | a new matching event arrived (optional `event` substring match) |
| `session_up` | the session is running (connected/disconnected) |
| `session_dead` | the session stopped (dead/unknown/disk) |

The hub answers it event-driven (hub events wake the waiters, plus one shared
lazy sweep for disk-side changes) — no polling loops on either side.

### Configuration and identity

`mcp.mjs` resolves its settings like the built-in a-pi spoke: **environment
first, then `~/.config/a-pi-hub/env`** (dotenv-style `KEY=value`, `#` comments)
— the same file `install.sh` generates, so the `mcp.json` entry needs no
secrets and no wrapper.

| Variable | Meaning |
|---|---|
| `A_PI_HUB_URL_HTTP` | HTTP base (else derived from `A_PI_HUB_URL`, else default) |
| `A_PI_HUB_API_TOKEN` | API bearer (else the env file, else legacy `A_PI_HUB_TOKEN`) |
| `A_PI_HUB_TOKEN` | the caller identity: with hub coordinates set (`A_PI_HUB_URL`) this is the per-process spoke registration token — used for notify parent routing and the spawn parent link, never as the API bearer |
| `A_PI_HUB_PARENT_ID` | this process's parent session (fallback hint only; the hub hierarchy wins) |

To turn everything off — just don't register the server (or remove the entry):
nothing else in the system depends on it.

### Hub-created agents get the a-pi-hub tools

Processes the hub spawns come up with MCP **limited to this one server**: the
hub hands the child a private agent profile (`PI_CODING_AGENT_DIR`) whose
`mcp.json` defines exactly `a-pi-hub` (`exposure: "direct"`), while the user's
agent dir is mirrored in as-is (auth, settings, models, skills, sessions…).
Heavy or foreign user servers (figma/colab/browser/…) **never connect** to
hub-created processes. `A_PI_HUB_SPAWN_MCP` selects the posture:

| Value | Behavior |
|---|---|
| `only` (default) | only the `a-pi-hub` server connects (hub-owned profile) |
| `off` | `--no-mcp`, no MCP at all (the pre-MCP-layer contract) |
| `all` | the child sees the user's own `mcp.json` unchanged |

`mcp-client.mjs` is a shared client on top of `mcp.mjs` for external automation.

## UI (`ui/`)

A web console served by the hub itself (`/`) and a **full alternative interface**
to the API — driving sessions never requires typing slash commands:

- **session list** — running `a-pi` processes in the sidebar plus a picker
  split into **Running** and **History** segments with counters in the
  headers; History searches names and transcript text (via
  `sessions_search`); status chip, queued-message badge, “resume” / “take
  into a process” on each card;
- **session card** — status (`connected`/`disconnected`/`dead`/`unknown`/`disk`),
  pid, model, cwd, queued messages, the transcript and live events (SSE);
- **action panel** — buttons for `send`/`steer`/`follow_up` (composer modes),
  `abort`, `compact`, `rename` (`set_name`), `resume`, `stop`;
- **notifications feed** — `session_notify` records with an unread counter
  (a bell in the sidebar; reading the feed marks it read);
- **API token** — kept in `localStorage` (one prompt per browser, not per tab),
  with a reset button in the sidebar (🔑);
- **command palette (Ctrl+K)** — search actions and commands by
  name/description over the same REST API; Enter runs the entry (with an
  argument prompt for `send`/`steer`/`rename`/…), Esc closes, arrows navigate;
  keyboard-only: the overlay traps focus (combobox + listbox,
  `aria-activedescendant`);
- **the input line and slash commands remain** (`/new`, `/resume`, `/compact`,
  `/model …`) as the power-user path — the two ways are equivalent views of the
  same actions.

Everything goes through the same REST API the MCP and curl clients use.
Light/dark theme included.

## Environment variables

`install.sh` generates `A_PI_HUB_API_TOKEN` and `A_PI_HUB_SPOKE_TOKEN` into
`~/.config/a-pi-hub/env` (mode 0600). The systemd unit loads the file via
`EnvironmentFile=`, and the `a-pi-hub` / `a-pi-hub-mcp` commands load it when
started by hand — so tokens are configured once and never typed or printed.

| Variable | Meaning | Default |
|---|---|---|
| `A_PI_HUB_HOST` / `A_PI_HUB_PORT` | manager bind address | `127.0.0.1:8788` |
| `A_PI_HUB_URL` | `ws://…/spoke` for spokes (passed to spawned children) | `ws://<host>:<port>/spoke` |
| `A_PI_HUB_TOKEN` | spoke registration token (generated by the hub, passed to children); accepted as a REST API token alias when set on the hub itself | — |
| `A_PI_HUB_API_TOKEN` | REST API bearer token (preferred name; env/config only — never hardcode) | — |
| `A_PI_HUB_TOKEN_TTL` | lifetime of minted temporary API tokens (bare seconds or `<n>s`/`<n>m`/`<n>h`; see "Auth: the static key and temporary tokens") | `24h` |
| `A_PI_HUB_AUTH_TOKENS_FILE` | temporary-token state (sha256 hashes + metadata, mode 0600) | `auth-tokens-<port>.json` next to the spawn state |
| `A_PI_HUB_SPOKE_TOKEN` | shared secret for WS registration of manually launched spokes | — |
| `A_PI_HUB_PUBLIC_HOSTS` | comma-separated public host allowlist for `Host`/`Origin` (tunnel mode; `domain` or `domain:port`) | — |
| `A_PI_HUB_RATE_BURST` / `A_PI_HUB_RATE_PER_SEC` | per-client request rate limit (token bucket) | `500` / `50` |
| `A_PI_HUB_AUTH_FAIL_MAX` / `A_PI_HUB_AUTH_FAIL_WINDOW_MS` / `A_PI_HUB_AUTH_FAIL_LOCKOUT_MS` | brute-force lockout for failed auth attempts | `10` / `60000` / `60000` |
| `A_PI_HUB_MAX_CHILDREN` | max concurrently running hub-created processes | `32` |
| `A_PI_HUB_SPAWN_MAX` / `A_PI_HUB_SPAWN_WINDOW_MS` | spawn rate limit per client | `30` / `60000` |
| `A_PI_BIN` | the `a-pi` binary the hub spawns | `a-pi` (looked up on the hub's `PATH`, then next to the hub's node) |
| `A_PI_SPOKE_BIN` | **deprecated** legacy override (the old `a-pi-spoke` launcher); ignored when `A_PI_BIN` is set | — |
| `A_PI_HUB_SPAWN_MCP` | MCP posture for hub-created processes: `only` (just the a-pi-hub server), `off` (`--no-mcp`), `all` (the user's own mcp.json) — see “MCP layer” | `only` |
| `A_PI_HUB_ORPHANS` | hub shutdown vs agents: `keep` (children outlive the hub and are adopted by the next one), `kill` (SIGTERM everyone) | `keep` |
| `A_PI_HUB_AUTO_RESUME` | respawn hub-created sessions that died while the hub was down (`on`/`off`) | `on` |
| `A_PI_HUB_STATE_FILE` | hub state (spawn records with registration tokens, mode 0600) | `~/.config/a-pi-hub/spawn-state-<port>.json` |
| `A_PI_SPOKE_NAME` | session name passed to spawned children when the spawn request carries `name` (`A_PI_SPOKE_NAME` env + `--name`); not a hub input | — |
| `A_PI_HUB_UI_DIR` | web console directory | `ui/` next to `hub.mjs` |
| `A_PI_HUB_URL_HTTP` | HTTP base for `mcp.mjs` | `http://127.0.0.1:8788` |
| `PI_SESSIONS_DIR` | on-disk pi sessions directory (pi variable) | `~/.pi/agent/sessions` |
| `NODE_BIN` | node used for spawned children | the hub's own node |

### Spoke env contract

The hub spawns plain `a-pi` (no launcher) and passes the spoke contract as
environment variables:

| Variable | Meaning |
|---|---|
| `A_PI_HUB_URL` | hub WS endpoint, `ws://<host>:<port>/spoke` (a-pi's own default: `ws://127.0.0.1:8788/spoke`) |
| `A_PI_HUB_TOKEN` | per-process session-binding registration token (generated by the hub) |
| `A_PI_SPOKE_NAME` | session name (optional; set only when the spawn carries `name`) |
| `A_PI_HUB_PARENT_ID` | the parent session id (who spawned this session; set when known — used by `session_notify` parent routing as a fallback hint) |

`a-pi` also accepts the legacy names `PIHUB_URL` / `PI_SPOKE_TOKEN` /
`PI_SPOKE_NAME` (fallbacks). The hub scrubs the legacy names and its own
secrets (`A_PI_HUB_API_TOKEN`, `A_PI_HUB_SPOKE_TOKEN`) from the spawned child's
environment, so the values above are authoritative.

Spawn arguments: `a-pi --mode rpc` (+ `--session <file>` on resume) plus
`--model <model>`, `--name <name>` and `--append-system-prompt <text>` when the
request carries them. MCP: `--no-mcp` only with `A_PI_HUB_SPAWN_MCP=off`; the
default posture gives the child the hub-owned agent profile with just the
`a-pi-hub` MCP server (see “MCP layer”).

## Testing

```bash
node --check hub.mjs
node --check mcp.mjs
./test-hub.sh          # ALL HUB SMOKE TESTS PASSED (fake spoke, protocol-level)
./test-integration.sh  # ALL INTEGRATION TESTS PASSED (real a-pi end-to-end)
```

`test-integration.sh` is the **real** end-to-end test: a fresh `hub.mjs` on a
free port, a real `a-pi` spawned through the REST API, spoke registration,
prompt delivery, an assistant reply in the transcript (against a local
OpenAI-compatible model stub — no API keys, no network beyond 127.0.0.1) and
`session_stop`, plus the token flow (401 without a token, 200 with). Full mode
also runs the MCP-layer scenario: an agent-parent spawns an agent-child over
MCP and the child's `session_notify` is delivered to the parent's transcript
and the hub feed — with real tool calls, proof of the selective-MCP posture
(a-pi-hub tools in, foreign servers out) and of token-from-file resolution. It
is self-contained (free ports, throwaway temp dir, no leftover processes) and
never touches a running hub. Its interface is stable for automation
(`install.sh` self-check, CI, release gates):

- env: `A_PI_BIN` (a-pi binary, path or name — default `a-pi` on PATH),
  `HUB_MJS` (default: `hub.mjs` next to the script), `A_PI_E2E_QUICK=1` or
  `--quick` (reduced run: hub + token flow + spawn + registration + stop, no
  model stub);
- output: one `ok <step>` / `fail <step>: <detail>` line per step, then a final
  verdict line;
- exit codes: `0` all steps passed, `1` a step failed, `2` usage/environment
  error (missing node/curl/a-pi, bad arguments).

`test-hub.sh` is a self-contained smoke suite for the hub and the spoke
protocol using fake clients: registration/routing/ack, duplicates and
validation, UTF-8 across chunk boundaries, hub-created + token binding,
FIN/SIGKILL, broken `Host`, CSRF/Origin and JSON `Content-Type`, spawn errors,
the spawn contract (bare `a-pi` from `PATH`, the spoke env variables, spawn
arguments with the selective-MCP agent profile, the resume `--session <file>`
path, `A_PI_BIN` and the legacy override), disk transcripts and pagination,
prompt-on-create, state limits, events and batch status, honest `/stop`, the
message queue (limits, FIFO delivery on resume/reconnect), session resume
(double-resume race, in-flight stop, validation) and honest statuses, hub
restarts (orphans adopted after a restart, dead ones auto-resumed — agents
outlive the hub), the MCP
layer (the exact tool dictionary, `session_notify` parent routing + queue
delivery + feed, `session_wait` conditions, `hub_status`/`sessions_search`),
and a console UI smoke (action panel, status chips, the Ctrl+K palette). Plus
network security:
bearer auth and data redaction, public-host allowlist and `X-Forwarded-Host`
(tunnel), WS registration tokens, rate limits, spawn caps and brute-force
lockout (a second hub instance with tight limits). Linux/macOS,
needs Node.js 22+ and curl.

## Boundaries

- Binds to `127.0.0.1`; `send` grants full access to the agent — exposing the
  hub externally requires auth/a proxy.
- The spoke side of the protocol lives in [`a-pi`](https://github.com/DaniK-51/a-pi);
  the hub side is covered by the fake spoke in `test-hub.sh`.

## License

[MIT](LICENSE).
