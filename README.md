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
entry `a-pi-hub` -> `a-pi-hub-mcp`, which loads the hub tokens automatically).
Manual registration:
`{ "mcpServers": { "a-pi-hub": { "command": "/home/you/.local/bin/a-pi-hub-mcp" } } }`.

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
GET  /sessions                          all sessions (spoke/hub-created/disk)
POST /sessions                          spawn a spoke (a-pi) {workdir, model?, name?, system_prompt?, prompt?, resume?, resume_flags?}
GET  /sessions/:id                      session summary (status: connected/disconnected/dead/unknown/disk, queuedMessages)
GET  /sessions/:id/state                full status (sensors)
GET  /sessions/:id/messages             transcript (+ limit/offset)
POST /sessions/:id/message              send a message (prompt) to a session {message}
POST /sessions/:id/get_messages         transcript (same, for MCP; + limit/offset)
GET  /sessions/:id/events               SSE live events (live spokes only); ?format=json — event buffer snapshot
GET|POST /sessions/status               batch status (?ids=a,b or {ids:[...]})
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

### HTTP API security

- Binds to `127.0.0.1` by default (`A_PI_HUB_HOST`/`A_PI_HUB_PORT`).
- **Bearer auth for the REST API** (`Authorization: Bearer <A_PI_HUB_API_TOKEN>`):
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
- Mutations (`POST` etc.) require `Content-Type: application/json`.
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

## MCP (`mcp.mjs`)

A thin stdio MCP client for the hub: lets agents (pi/Claude/IDEs) drive pi
sessions. The vocabulary (mirrors the REST API):

- `sessions_list` — all sessions with state (source, `status`, `queuedMessages`)
- `sessions_status` — batch status by a list of ids
- `session_state` / `session_messages` / `session_events` — sensors (state,
  transcript with `limit`/`offset`, event feed)
- `session_send` / `session_steer` / `session_follow_up` / `session_abort` —
  actions; `session_send` and `session_follow_up` accept `queue:true` for dead
  sessions
- `session_spawn` — create a session (`workdir`, `model`, `name`,
  `system_prompt`, `prompt`, `resume`, `resume_flags`)
- `session_resume` — resume a dead session by id
- `session_stop` — stop a hub-created process
- `session_compact` / `session_set_name` — context compaction, naming

Register it in `~/.pi/agent/mcp.json` (see the quick start). `mcp-client.mjs` is
a shared client on top of `mcp.mjs` for external automation.

## UI (`ui/`)

A web console served by the hub itself (`/`) and a **full alternative interface**
to the API — driving sessions never requires typing slash commands:

- **session list** — running `a-pi` processes in the sidebar plus every session
  with its history in the picker (searchable; status chip, queued-message
  badge, “resume” / “take into a process” on each card);
- **session card** — status (`connected`/`disconnected`/`dead`/`unknown`/`disk`),
  pid, model, cwd, queued messages, the transcript and live events (SSE);
- **action panel** — buttons for `send`/`steer`/`follow_up` (composer modes),
  `abort`, `compact`, `rename` (`set_name`), `resume`, `stop`;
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
| `A_PI_HUB_SPOKE_TOKEN` | shared secret for WS registration of manually launched spokes | — |
| `A_PI_HUB_PUBLIC_HOSTS` | comma-separated public host allowlist for `Host`/`Origin` (tunnel mode; `domain` or `domain:port`) | — |
| `A_PI_HUB_RATE_BURST` / `A_PI_HUB_RATE_PER_SEC` | per-client request rate limit (token bucket) | `500` / `50` |
| `A_PI_HUB_AUTH_FAIL_MAX` / `A_PI_HUB_AUTH_FAIL_WINDOW_MS` / `A_PI_HUB_AUTH_FAIL_LOCKOUT_MS` | brute-force lockout for failed auth attempts | `10` / `60000` / `60000` |
| `A_PI_HUB_MAX_CHILDREN` | max concurrently running hub-created processes | `32` |
| `A_PI_HUB_SPAWN_MAX` / `A_PI_HUB_SPAWN_WINDOW_MS` | spawn rate limit per client | `30` / `60000` |
| `A_PI_BIN` | the `a-pi` binary the hub spawns | `a-pi` (looked up on the hub's `PATH`, then next to the hub's node) |
| `A_PI_SPOKE_BIN` | **deprecated** legacy override (the old `a-pi-spoke` launcher); ignored when `A_PI_BIN` is set | — |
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

`a-pi` also accepts the legacy names `PIHUB_URL` / `PI_SPOKE_TOKEN` /
`PI_SPOKE_NAME` (fallbacks). The hub scrubs the legacy names and its own
secrets (`A_PI_HUB_API_TOKEN`, `A_PI_HUB_SPOKE_TOKEN`) from the spawned child's
environment, so the values above are authoritative.

Spawn arguments (unchanged): `a-pi --mode rpc --no-mcp` (+ `--session <file>`
on resume) plus `--model <model>`, `--name <name>` and
`--append-system-prompt <text>` when the request carries them.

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
`session_stop`, plus the token flow (401 without a token, 200 with). It is
self-contained (free ports, throwaway temp dir, no leftover processes) and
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
arguments, the resume `--session <file>` path, `A_PI_BIN` and the legacy
override), disk transcripts and pagination, prompt-on-create, state limits,
events and batch status, honest `/stop`, the message queue (limits, FIFO
delivery on resume/reconnect), session resume (double-resume race, in-flight
stop, validation) and honest statuses, an MCP vocabulary smoke, and a console
UI smoke (action panel, status chips, the Ctrl+K palette). Plus network security:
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
