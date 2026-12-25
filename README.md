# A-Pi-Hub — session manager for pi (hub-and-spoke)

`A-Pi-Hub` (`a-pi-hub`) is a local session manager for pi: a session registry,
action routing, fan-out sensors, plus **spawning and stopping** pi processes.
Comes with a web console and MCP out of the box.

Sessions connect to the manager as **spokes**. The spoke functionality lives in
[`a-pi`](https://github.com/DaniK-51/a-pi) — a fork of pi (vendored here as a
submodule): the hub spawns `a-pi`, and `a-pi` dials back into the hub over WS.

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
  to `~/.pi/agent/sessions`): transcript/state read straight from the file.
- **Hub-created** — the hub spawns new `a-pi` processes itself via
  `POST /sessions` (with an `A_PI_HUB_TOKEN` bound to the `sessionId`) and owns
  their processes.

## Install & quick start

```bash
# 0. clone with the a-pi submodule (spoke)
git clone --recurse-submodules https://github.com/DaniK-51/a-pi-hub.git
cd a-pi-hub

# 1. (optional) system install
./install.sh
#   ~/.local/share/a-pi-hub    manager files (hub.mjs, mcp.mjs, ui/)
#   ~/.local/bin/a-pi-hub      manager command
#   ~/.local/bin/a-pi-spoke    spoke launcher (delegates to a-pi / A_PI_BIN)
#   MCP "a-pi-hub" in ~/.pi/agent/mcp.json
#   systemd user service a-pi-hub.service (auto-start)

# 2. run the manager
node hub.mjs --port 8788        # or: a-pi-hub (after install.sh)

# 3. sessions: let the hub spawn one (needs a working a-pi-spoke, see A_PI_SPOKE_BIN)
curl -s -X POST http://127.0.0.1:8788/sessions \
  -H 'Content-Type: application/json' \
  -d '{"workdir":"/tmp","name":"demo","prompt":"hello"}'

# 4. inspect and drive
curl -s http://127.0.0.1:8788/sessions
curl -s -X POST http://127.0.0.1:8788/sessions/<id>/message \
  -H 'Content-Type: application/json' -d '{"message":"hello"}'
curl -s -N http://127.0.0.1:8788/sessions/<id>/events   # live SSE stream

# 5. web console
open http://127.0.0.1:8788/

# 6. for agents — MCP (~/.pi/agent/mcp.json)
#   { "mcpServers": { "a-pi-hub": { "command": "node", "args": ["/path/a-pi-hub/mcp.mjs"] } } }
```

Requirements: **Node.js 22+** and [`a-pi`](https://github.com/DaniK-51/a-pi)
(submodule; carries its own license). The hub runs fine without a built `a-pi`:
disk sessions and the UI work; spawning needs the spoke binary
(`A_PI_SPOKE_BIN`).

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
POST /sessions                          spawn a spoke (a-pi) {workdir, model?, name?, system_prompt?, prompt?}
GET  /sessions/:id                      session summary
GET  /sessions/:id/state                full status (sensors)
GET  /sessions/:id/messages             transcript (+ limit/offset)
POST /sessions/:id/message              send a message (prompt) to a session {message}
POST /sessions/:id/get_messages         transcript (same, for MCP; + limit/offset)
GET  /sessions/:id/events               SSE live events; ?format=json — event buffer snapshot
GET|POST /sessions/status               batch status (?ids=a,b or {ids:[...]})
POST /sessions/:id/stop                 stop a hub-created process (honest 404/400 for foreign ones)
POST /sessions/:id/<action>             actions on a live spoke (see above)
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

### HTTP API security

- Binds to `127.0.0.1` by default (`A_PI_HUB_HOST`/`A_PI_HUB_PORT`).
- Mutations (`POST` etc.) require `Content-Type: application/json`.
- Requests carrying an `Origin` must be same-origin (`Host` must match); foreign
  origins and `Origin: null` are rejected (`403`).
- DNS-rebinding `Host` headers are rejected (`403`) for both mutations and reads
  (GET with a parseable, valid, non-loopback `Host`); a broken/unparseable
  `Host` on GET does not crash the hub (kept working for `/health` and
  diagnostics).
- Cross-origin WS upgrades (`/spoke` with a foreign `Origin`) are rejected too.
- Local non-browser clients (curl/scripts/MCP) without an `Origin` work as
  before; exposing the hub externally requires auth/a proxy.

## Spoke↔hub protocol (JSON over WS)

```
spoke->hub: {kind:"register",sessionId,name,cwd,model,pid,token?,state}
            {kind:"event",event}       sensors
            {kind:"state",state}       sensors
            {kind:"ack",aid,result}    action result
            {kind:"ping"|"pong"}       heartbeat
hub->spoke: {kind:"action",aid,action,params}   actions
            {kind:"ping",t}                   heartbeat
```

`sessionId <-> token` is bound when a hub-created session registers: without the
matching token nobody can hijack another live session id; the binding is
released once the process exits.

## MCP (`mcp.mjs`)

A thin stdio MCP client for the hub: lets agents (pi/Claude/IDEs) drive pi
sessions — `sessions_list`, `session_state`, `session_messages`,
`session_events`, `sessions_status`, `session_send`, `session_steer`, plus
spawn/stop and actions. Register it in `~/.pi/agent/mcp.json` (see the quick
start). `mcp-client.mjs` is a shared client on top of `mcp.mjs` for external
automation.

## UI (`ui/`)

A web console served by the hub itself (`/`): launch `a-pi` processes, pick or
create sessions (resume/new/fork), chat with markdown rendering, live SSE,
actions and slash commands, light/dark theme.

## Environment variables

| Variable | Meaning | Default |
|---|---|---|
| `A_PI_HUB_HOST` / `A_PI_HUB_PORT` | manager bind address | `127.0.0.1:8788` |
| `A_PI_HUB_URL` | `ws://…/spoke` for spokes (passed to spawned children) | `ws://<host>:<port>/spoke` |
| `A_PI_HUB_TOKEN` | spoke registration token (generated by the hub, passed to children) | — |
| `A_PI_SPOKE_BIN` | spoke binary to spawn | `~/.local/bin/a-pi-spoke` |
| `A_PI_SPOKE_NAME` | process name (passed to children) | — |
| `A_PI_HUB_UI_DIR` | web console directory | `ui/` next to `hub.mjs` |
| `A_PI_HUB_URL_HTTP` | HTTP base for `mcp.mjs` | `http://127.0.0.1:8788` |
| `PI_SESSIONS_DIR` | on-disk pi sessions directory (pi variable) | `~/.pi/agent/sessions` |
| `NODE_BIN` | node used for spawned children | the hub's own node |

When connecting, a spoke (`a-pi`) reads `A_PI_HUB_URL`, `A_PI_HUB_TOKEN` and
`A_PI_SPOKE_NAME` — the same contract the hub passes to spawned children.

## Testing

```bash
node --check hub.mjs
node --check mcp.mjs
./test-hub.sh    # ALL HUB SMOKE TESTS PASSED
```

`test-hub.sh` is a self-contained smoke suite for the hub and the spoke
protocol using fake clients: registration/routing/ack, duplicates and
validation, UTF-8 across chunk boundaries, hub-created + token binding,
FIN/SIGKILL, broken `Host`, CSRF/Origin and JSON `Content-Type`, spawn errors,
disk transcripts and pagination, prompt-on-create, state limits, events and
batch status, honest `/stop`. Linux/macOS, needs Node.js 22+ and curl.

## Boundaries

- Binds to `127.0.0.1`; `send` grants full access to the agent — exposing the
  hub externally requires auth/a proxy.
- The spoke side of the protocol lives in [`a-pi`](https://github.com/DaniK-51/a-pi);
  the hub side is covered by the fake spoke in `test-hub.sh`.

## License

[MIT](LICENSE).
