# MCP/API parity audit — resume, message queue, honest statuses

Scope: bring the hub's MCP/REST surface to parity with the internal pre-rename
codebase (resume of dead sessions, message queue for offline spokes, honest
session statuses) and audit the documented surface (README: REST/WS/SSE/MCP)
against the implementation. Everything below is implemented on this branch and
covered by `test-hub.sh`.

## Ported functionality

1. **Resume of dead sessions** — MCP `session_resume`, REST
   `POST /sessions/:id/resume`, `resume`/`resume_flags` options on
   `POST /sessions` (MCP `session_spawn`). The hub resolves the target
   (id/prefix/path/`"continue"`) itself and respawns the spoke with a
   deterministic `--session <file>`; `RESUME_FLAGS` whitelist (extension/MCP
   flags rejected — the spoke channel belongs to the hub); refusal for
   connected/alive/unknown-liveness sessions and for an already in-flight
   respawn (no second writer on one `.jsonl`, safe against HTTP retries).
2. **Message queue** for sessions without a live spoke — `queue:true` on
   `message`/`follow_up`, FIFO delivery on the next registration (resume,
   reconnect, spawn), limits 32 items / 1M chars / 24h TTL, `queuedMessages`
   visible in every session view.
3. **Honest statuses** — `connected` / `disconnected` / `dead` / `unknown` /
   `disk` in `sessions_list`, `GET /sessions/:id` and batch
   `/sessions/status`; registration ack `kind:"registered"` hub→spoke (the
   spoke-side reconnect backoff resets on it).

## Own audit findings (fixed here)

- **`queue` was inconsistent with `follow_up`**: the hub queues both `message`
  and `follow_up`, but the MCP vocabulary exposed `queue` on neither;
  `session_follow_up` now carries `queue` too. The pi `follow_up` semantics
  ("deliver after the current turn") stay; the hub queue is orthogonal — the
  tool descriptions and README now say so explicitly.
- **REST error codes**: queue overflow returned `200 {ok:false}`; it is a
  client error and now returns `400` (like every other queue refusal).
- **MCP schemas/descriptions**: `session_spawn` exposes `resume`/
  `resume_flags`, `session_resume` is a first-class tool; descriptions were
  reworded (English, aligned with the public docs).
- **README gaps**: the MCP section listed only part of the tool vocabulary
  (now all 15 tools); the REST table lacked `POST /sessions/:id/resume`,
  `queue:true` and the `status`/`queuedMessages` fields, and did not say that
  SSE is live-spoke only; the spoke↔hub protocol block was missing
  `kind:"registered"` and `kind:"error"` hub→spoke messages. All added, plus
  "Resuming dead sessions", "Message queue" and "Session statuses" sections.
- **UI had no resume path** for dead sessions (only pi's `/resume` slash
  command inside a live process): the session picker now offers **▶ resume**
  (spawns a new process via `POST /sessions/:id/resume`); the console's `send()`
  surfaces API errors instead of silently dropping them.
- The spawn `note` field is now English (it was the only Russian user-facing
  string left in the API payloads).

## Backlog (discovered, deliberately out of this change)

- **Spoke-side reconnect backoff + hub-error log**: the internal spoke
  implementation backed off 3→30s (reset by `kind:"registered"`) and logged
  `kind:"error"` messages. The spoke lives in the `a-pi` submodule, which this
  repository must not modify — the change belongs to the `a-pi` repository.
  The hub-side `kind:"registered"` ack shipped here is the protocol half of it
  and is backward compatible (older spokes ignore unknown message kinds).
- **Queue durability**: the queue lives in hub memory and does not survive a
  restart; delivery is best-effort (no exactly-once). Making it durable would
  need on-disk state; also note `queuedMessages` resets on restart.
- **Liveness is pid-based and hub-local**: an external process writing the same
  `.jsonl` is not detected; resume safety for foreign processes is best-effort
  by design (documented in README).
- **No auto-resume after a reboot**: an external trigger (MCP `session_resume`
  or `session_spawn` with `resume`) is required; automatic re-spawn policy is
  orchestrator-level.
- **`resume_flags` are caller-supplied**: pi does not persist the restrictive
  flags with a session (see `resumeFlags` in a-pi `cli/args.ts`); a hub state
  file with spawn metadata (and token bookkeeping) would remove the manual step.
- **Web console language**: the UI text is still Russian while docs are
  English; a translation pass is a separate task.

## Verification

- `node --check hub.mjs`, `node --check mcp.mjs`, `node --check ui/app.js` — OK.
- `./test-hub.sh` — ALL HUB SMOKE TESTS PASSED (41 checks), including the new
  ones: queue acceptance/limits (`400` on overflow), FIFO delivery on resume
  and reconnect, resume by id/path/`continue`, resume refusals (connected,
  alive-but-disconnected, pid-less), double-resume race (one `200`, one
  `400 "already in progress"`), in-flight respawn stop, reservation release,
  status consistency in batch views, and an end-to-end MCP vocabulary smoke
  (`session_resume`, `queue` on `session_send`/`session_follow_up`).
