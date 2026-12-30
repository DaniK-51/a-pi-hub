#!/usr/bin/env bash
# Smoke-тесты A-Pi-Hub: регистрация, action-роутинг, привязка токена к sessionId,
# обрывы (FIN/kill), UTF-8 на границе чанков, устойчивость к битому Host и spawn error.
# Spawn contract: the hub runs plain `a-pi` (env contract A_PI_HUB_*, arguments,
# resume --session, A_PI_BIN override / legacy A_PI_SPOKE_BIN).
# Плюс сетевая безопасность: bearer-авторизация REST, редактирование данных без
# токена, allowlist публичных имён/X-Forwarded-Host (туннель), токены WS-регистрации,
# rate-limit и lockout (второй хаб с жёсткими лимитами).
# Temporary API tokens (issue #16): mint/use/rotation/expiry/revoke, restart
# persistence, mint brute-force lockout, MCP mint + fallback (fourth hub).
set -euo pipefail

# Clean environment: the suite can be run from under a hub-spawned agent session
# (agents carry A_PI_HUB_TOKEN/PIHUB_* etc.). The test stack must not inherit
# foreign tokens/addresses: mcp.mjs and the fake spoke read them as their own
# (mcp.mjs would present a foreign bearer to the tokenless test hub ->
# 401 invalid token). Every node of the suite sets its own values explicitly.
unset A_PI_HUB_URL A_PI_HUB_TOKEN A_PI_HUB_API_TOKEN A_PI_HUB_SPOKE_TOKEN \
      A_PI_HUB_PUBLIC_HOSTS A_PI_HUB_HOST A_PI_HUB_PORT A_PI_HUB_UI_DIR \
      A_PI_SPOKE_NAME A_PI_BIN A_PI_SPOKE_BIN A_PI_SPOKE_CONNECT_DELAY_MS \
      NODE_BIN PIHUB_URL PI_SPOKE_TOKEN PI_SPOKE_NAME

HUB_DIR="$(cd "$(dirname "$0")" && pwd)"
HUB="$HUB_DIR/hub.mjs"
TMP="$(mktemp -d)"
HUB_PID=""
STRICT_PID=""
NET_PID=""
ORPHAN_PID=""
AUTH_PID=""
CONTRACT_PID=""
CONTRACT2_PID=""
CONTRACT3_PID=""
CONTRACT4_PID=""
cleanup() {
  if [ -n "$HUB_PID" ]; then kill "$HUB_PID" 2>/dev/null || true; fi
  if [ -n "$STRICT_PID" ]; then kill "$STRICT_PID" 2>/dev/null || true; fi
  if [ -n "$NET_PID" ]; then kill "$NET_PID" 2>/dev/null || true; fi
  if [ -n "$CONTRACT_PID" ]; then kill "$CONTRACT_PID" 2>/dev/null || true; fi
  if [ -n "$CONTRACT2_PID" ]; then kill "$CONTRACT2_PID" 2>/dev/null || true; fi
  if [ -n "$CONTRACT3_PID" ]; then kill "$CONTRACT3_PID" 2>/dev/null || true; fi
  if [ -n "$CONTRACT4_PID" ]; then kill "$CONTRACT4_PID" 2>/dev/null || true; fi
  if [ -n "$ORPHAN_PID" ]; then kill "$ORPHAN_PID" 2>/dev/null || true; fi
  if [ -n "$AUTH_PID" ]; then kill "$AUTH_PID" 2>/dev/null || true; fi
  # A3 leftovers: the orphan-restart hub (spawned by the test) and any fake
  # spokes the keep-mode hubs left running.
  if [ -f "$TMP/orphan-hub2.pid" ]; then kill "$(cat "$TMP/orphan-hub2.pid")" 2>/dev/null || true; fi
  # The temporary-token restart hub (spawned by the test).
  if [ -f "$TMP/auth-hub.pid" ]; then kill "$(cat "$TMP/auth-hub.pid")" 2>/dev/null || true; fi
  if [ -f "$TMP/orphan-pids" ]; then
    while read -r p; do kill "$p" 2>/dev/null || true; done < "$TMP/orphan-pids"
  fi
  wait 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

free_port() {
  node -e 'const net=require("node:net");const s=net.createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close();});'
}

PORT="$(free_port)"
STRICT_PORT="$(free_port)"
NET_PORT="$(free_port)"
CONTRACT_PORT="$(free_port)"
CONTRACT2_PORT="$(free_port)"
CONTRACT3_PORT="$(free_port)"
CONTRACT4_PORT="$(free_port)"
mkdir -p "$TMP/sessions" "$TMP/strict-sessions" "$TMP/net-sessions" "$TMP/work"
FAKE_SPOKE="$TMP/fake-spoke.mjs"

# Тестовые токены — только для тестового хаба, генерируются на каждый запуск.
TEST_API_TOKEN="$(node -e 'process.stdout.write(require("node:crypto").randomBytes(16).toString("hex"))')"
TEST_SPOKE_TOKEN="$(node -e 'process.stdout.write(require("node:crypto").randomBytes(16).toString("hex"))')"
export TEST_API_TOKEN TEST_SPOKE_TOKEN

cat > "$FAKE_SPOKE" <<'FAKE_SPOKE_EOF'
#!/usr/bin/env node
// Фейковый hub-created spoke: регистрируется с A_PI_HUB_TOKEN, отвечает на actions,
// по SIGUSR1 отключает WS (не завершая процесс), по SIGUSR2 переподключается.
// Resume semantics: --session <file> -> registers under the id from the file header.
import fs from "node:fs";
const url = process.env.A_PI_HUB_URL;
const argv = process.argv.slice(2);
let sid = process.env.A_PI_SPOKE_NAME || `fake-${process.pid}`;
const sessIdx = argv.indexOf("--session");
if (sessIdx >= 0 && argv[sessIdx + 1]) {
  try {
    const header = JSON.parse(fs.readFileSync(argv[sessIdx + 1], "utf8").split("\n")[0]);
    if (header && typeof header.id === "string") sid = header.id;
  } catch {}
}
let ws = null;
let paused = false;
let reconnectTimer = null;
let lastPrompt = null;
let lastFollowUp = null;
let registered = false;

function connect() {
  if (paused) return;
  ws = new WebSocket(url);
  ws.onopen = () => {
    ws.send(JSON.stringify({
      kind: "register",
      sessionId: sid,
      name: "fake-spoke",
      cwd: process.cwd(),
      model: "fake/model",
      pid: process.pid,
      token: process.env.A_PI_HUB_TOKEN || undefined,
      state: { model: "fake/model", idle: true },
    }));
  };
  ws.onmessage = (ev) => {
    let msg;
    try { msg = JSON.parse(ev.data); } catch { return; }
    if (msg.kind === "ping") {
      try { ws.send(JSON.stringify({ kind: "pong", t: msg.t })); } catch {}
      return;
    }
    if (msg.kind === "registered") { registered = true; return; }
    if (msg.kind !== "action") return;
    const p = msg.params && typeof msg.params === "object" && !Array.isArray(msg.params) ? msg.params : {};
    let result;
    if (msg.action === "echo") result = { ok: true, echo: p };
    else if (msg.action === "emit_event") {
      try { ws.send(JSON.stringify({ kind: "event", event: { kind: "test_event", data: p } })); } catch {}
      result = { ok: true };
    } else if (msg.action === "message") {
      lastPrompt = p?.message ?? p?.text ?? null;
      result = { ok: true };
      try { ws.send(JSON.stringify({ kind: "state", state: { model: "fake/model", idle: true, lastPrompt } })); } catch {}
    } else if (msg.action === "follow_up") {
      lastFollowUp = p?.message ?? p?.text ?? null;
      result = { ok: true };
      try { ws.send(JSON.stringify({ kind: "state", state: { model: "fake/model", idle: true, lastPrompt, lastFollowUp } })); } catch {}
    } else if (msg.action === "get_state") result = {
      ok: true,
      state: { idle: true, model: "fake/model", pid: process.pid, lastPrompt, lastFollowUp, token: process.env.A_PI_HUB_TOKEN || null, args: argv, registered },
    };
    else result = { ok: false, error: `unknown action: ${msg.action}` };
    try { ws.send(JSON.stringify({ kind: "ack", aid: msg.aid, result })); } catch {}
  };
  ws.onclose = () => {
    if (paused) return;
    clearTimeout(reconnectTimer);
    reconnectTimer = setTimeout(connect, 300);
  };
  ws.onerror = () => {};
}

process.on("SIGUSR1", () => {
  paused = true;
  clearTimeout(reconnectTimer);
  try { ws?.close(); } catch {}
});
process.on("SIGUSR2", () => {
  paused = false;
  connect();
});
process.on("SIGTERM", () => process.exit(0));
process.on("SIGINT", () => process.exit(0));

// Держим процесс живым между отключениями сокета.
setInterval(() => {}, 1000);
// Initial connect delay (A_PI_SPOKE_CONNECT_DELAY_MS) — the "process spawned but
// not yet registered" window for the resume race tests.
const CONNECT_DELAY = Number(process.env.A_PI_SPOKE_CONNECT_DELAY_MS || 0);
if (CONNECT_DELAY > 0) setTimeout(connect, CONNECT_DELAY); else connect();
FAKE_SPOKE_EOF
chmod +x "$FAKE_SPOKE"

# Основной хаб: чистый локальный режим (без токенов/allowlist из окружения запуска).
# PI_CODING_AGENT_DIR points at a fixture "user" agent dir: foreign MCP servers
# from its mcp.json must never connect to hub-created processes.
env -u A_PI_HUB_TOKEN -u A_PI_HUB_API_TOKEN -u A_PI_HUB_SPOKE_TOKEN -u A_PI_HUB_PUBLIC_HOSTS \
A_PI_SPOKE_BIN="$FAKE_SPOKE" \
PI_CODING_AGENT_DIR="$TMP/agent-src" \
PI_SESSIONS_DIR="$TMP/sessions" \
A_PI_HUB_ORPHANS=kill \
A_PI_HUB_STATE_FILE="$TMP/state-main.json" \
A_PI_HUB_PORT="$PORT" \
A_PI_SPOKE_CONNECT_DELAY_MS=300 \
node "$HUB" >"$TMP/hub.log" 2>&1 &
HUB_PID=$!

# Строгий хаб: сетевой режим (публичное имя), bearer-токен, общий токен spokes,
# жёсткие rate-limit/lockout и лимиты спавна.
env -u A_PI_HUB_TOKEN \
A_PI_SPOKE_BIN="$FAKE_SPOKE" \
PI_CODING_AGENT_DIR="$TMP/agent-src" \
PI_SESSIONS_DIR="$TMP/strict-sessions" \
A_PI_HUB_ORPHANS=kill \
A_PI_HUB_STATE_FILE="$TMP/state-strict.json" \
A_PI_HUB_PORT="$STRICT_PORT" \
A_PI_HUB_API_TOKEN="$TEST_API_TOKEN" \
A_PI_HUB_SPOKE_TOKEN="$TEST_SPOKE_TOKEN" \
A_PI_HUB_PUBLIC_HOSTS="hub.example.com" \
A_PI_HUB_RATE_BURST=30 \
A_PI_HUB_RATE_PER_SEC=10 \
A_PI_HUB_AUTH_FAIL_MAX=3 \
A_PI_HUB_MAX_CHILDREN=2 \
A_PI_HUB_SPAWN_MAX=3 \
node "$HUB" >"$TMP/hub-strict.log" 2>&1 &
STRICT_PID=$!

# Сетевой хаб: локальный режим (без токена), но слушает все интерфейсы —
# проверка, что не-loopback пир без токена получает 401 даже с Host: localhost.
env -u A_PI_HUB_TOKEN -u A_PI_HUB_API_TOKEN -u A_PI_HUB_SPOKE_TOKEN -u A_PI_HUB_PUBLIC_HOSTS \
A_PI_SPOKE_BIN="$FAKE_SPOKE" \
PI_SESSIONS_DIR="$TMP/net-sessions" \
A_PI_HUB_HOST=0.0.0.0 \
A_PI_HUB_ORPHANS=kill \
A_PI_HUB_STATE_FILE="$TMP/state-net.json" \
A_PI_HUB_PORT="$NET_PORT" \
node "$HUB" >"$TMP/hub-net.log" 2>&1 &
NET_PID=$!

# Contract hub (default): spawns plain `a-pi` from PATH (no A_PI_BIN/
# A_PI_SPOKE_BIN) — the recorder snapshots the env contract, argv, and what the
# child sees of the hub-owned agent profile (selective MCP). Secrets and stale
# legacy PIHUB_* deliberately hang on the hub's own env: they must never reach
# the spawned process.
mkdir -p "$TMP/fakebin" "$TMP/contract-sessions" "$TMP/contract2-sessions"
# "User" agent dir fixture: foreign MCP servers + config the profile must mirror.
mkdir -p "$TMP/agent-src"
cat > "$TMP/agent-src/models.json" <<'MODELS_FIXTURE_EOF'
{ "providers": { "fixture": { "name": "Fixture", "baseUrl": "http://127.0.0.1:1/v1", "api": "openai-completions", "apiKey": "x", "models": [{ "id": "m", "name": "M", "contextWindow": 1000, "maxTokens": 100 }] } } }
MODELS_FIXTURE_EOF
cat > "$TMP/agent-src/mcp.json" <<'MCP_FIXTURE_EOF'
{ "mcpServers": { "figma": { "command": "decoy-figma" }, "colab": { "url": "https://decoy.invalid/mcp" } } }
MCP_FIXTURE_EOF
echo "fixture" > "$TMP/agent-src/decoy.txt"
cat > "$TMP/fakebin/a-pi" <<'RECORDER_EOF'
#!/usr/bin/env node
// Spawn-contract recorder: appends {argv, env, execPath, profile} as one JSON
// line, exits. `profile` is what the child sees of the hub-owned agent dir:
// its entries and the effective mcp.json (selective MCP proof).
const fs = require("node:fs");
const path = require("node:path");
const snap = { argv: process.argv.slice(2), execPath: process.argv[1], env: {} };
for (const k of ["A_PI_HUB_URL", "A_PI_HUB_TOKEN", "A_PI_SPOKE_NAME", "A_PI_HUB_PARENT_ID",
                 "A_PI_HUB_API_TOKEN", "A_PI_HUB_SPOKE_TOKEN", "PI_CODING_AGENT_DIR",
                 "PIHUB_URL", "PI_SPOKE_TOKEN", "PI_SPOKE_NAME"]) {
  if (k in process.env) snap.env[k] = process.env[k];
}
if (process.env.PI_CODING_AGENT_DIR) {
  snap.profile = { dir: process.env.PI_CODING_AGENT_DIR, entries: [], mcp: null };
  try {
    snap.profile.entries = fs.readdirSync(snap.profile.dir).sort();
    snap.profile.mcp = JSON.parse(fs.readFileSync(path.join(snap.profile.dir, "mcp.json"), "utf8"));
  } catch (e) { snap.profile.error = String(e); }
}
fs.appendFileSync(process.env.SPOKE_RECORDER_OUT, JSON.stringify(snap) + "\n");
process.exit(0);
RECORDER_EOF
chmod +x "$TMP/fakebin/a-pi"
cp "$TMP/fakebin/a-pi" "$TMP/recorder-alt"
# Decoy for the deprecated override: must never run when A_PI_BIN is set.
cat > "$TMP/must-not-run" <<'DECOY_EOF'
#!/usr/bin/env node
const fs = require("node:fs");
fs.writeFileSync(process.env.SPOKE_DECOY_MARK, "ran");
process.exit(1);
DECOY_EOF
chmod +x "$TMP/must-not-run"

env -u A_PI_HUB_TOKEN -u A_PI_HUB_PUBLIC_HOSTS \
PATH="$TMP/fakebin:$PATH" \
SPOKE_RECORDER_OUT="$TMP/contract.jsonl" \
PI_CODING_AGENT_DIR="$TMP/agent-src" \
PIHUB_URL="ws://stale.invalid:1/spoke" \
PI_SPOKE_TOKEN="stale-token" \
PI_SPOKE_NAME="stale-name" \
A_PI_SPOKE_NAME="stale-name" \
PI_SESSIONS_DIR="$TMP/contract-sessions" \
A_PI_HUB_ORPHANS=kill \
A_PI_HUB_STATE_FILE="$TMP/state-contract.json" \
A_PI_HUB_PORT="$CONTRACT_PORT" \
A_PI_HUB_API_TOKEN="$TEST_API_TOKEN" \
A_PI_HUB_SPOKE_TOKEN="$TEST_SPOKE_TOKEN" \
node "$HUB" >"$TMP/hub-contract.log" 2>&1 &
CONTRACT_PID=$!

# Contract hub 2 (override): A_PI_BIN is the spawn target; the deprecated
# A_PI_SPOKE_BIN (decoy) must be ignored. A_PI_HUB_SPAWN_MCP=off keeps the
# pre-MCP-layer spawn contract (--no-mcp, no agent profile).
env -u A_PI_HUB_TOKEN -u A_PI_HUB_PUBLIC_HOSTS \
A_PI_BIN="$TMP/recorder-alt" \
A_PI_SPOKE_BIN="$TMP/must-not-run" \
SPOKE_RECORDER_OUT="$TMP/contract2.jsonl" \
SPOKE_DECOY_MARK="$TMP/decoy-ran" \
A_PI_HUB_SPAWN_MCP=off \
PI_CODING_AGENT_DIR="$TMP/agent-src" \
PI_SESSIONS_DIR="$TMP/contract2-sessions" \
A_PI_HUB_ORPHANS=kill \
A_PI_HUB_STATE_FILE="$TMP/state-contract2.json" \
A_PI_HUB_PORT="$CONTRACT2_PORT" \
node "$HUB" >"$TMP/hub-contract2.log" 2>&1 &
CONTRACT2_PID=$!

# Contract hub 3 (all): A_PI_HUB_SPAWN_MCP=all — the child keeps the user's own
# agent dir and mcp.json: no hub profile, no --no-mcp.
mkdir -p "$TMP/contract3-sessions"
env -u A_PI_HUB_TOKEN -u A_PI_HUB_PUBLIC_HOSTS \
PATH="$TMP/fakebin:$PATH" \
SPOKE_RECORDER_OUT="$TMP/contract3.jsonl" \
A_PI_HUB_SPAWN_MCP=all \
PI_CODING_AGENT_DIR="$TMP/agent-src" \
PI_SESSIONS_DIR="$TMP/contract3-sessions" \
A_PI_HUB_ORPHANS=kill \
A_PI_HUB_STATE_FILE="$TMP/state-contract3.json" \
A_PI_HUB_PORT="$CONTRACT3_PORT" \
node "$HUB" >"$TMP/hub-contract3.log" 2>&1 &
CONTRACT3_PID=$!

# Contract hub 4 (fail-closed): the profile cannot be built (TMPDIR is a file,
# so nothing can be created under it) — the hub must fall back to --no-mcp
# rather than expose the user's mcp.json to a hub-created process.
mkdir -p "$TMP/contract4-sessions"
env -u A_PI_HUB_TOKEN -u A_PI_HUB_PUBLIC_HOSTS \
PATH="$TMP/fakebin:$PATH" \
SPOKE_RECORDER_OUT="$TMP/contract4.jsonl" \
TMPDIR="$TMP/agent-src/models.json" \
PI_CODING_AGENT_DIR="$TMP/agent-src" \
PI_SESSIONS_DIR="$TMP/contract4-sessions" \
A_PI_HUB_ORPHANS=kill \
A_PI_HUB_STATE_FILE="$TMP/state-contract4.json" \
A_PI_HUB_PORT="$CONTRACT4_PORT" \
node "$HUB" >"$TMP/hub-contract4.log" 2>&1 &
CONTRACT4_PID=$!

# Orphans hub: A3 — the DEFAULT posture (A_PI_HUB_ORPHANS=keep): a hub restart
# must not kill hub-created agents. The state file carries their tokens so the
# next hub adopts reconnecting orphans and auto-resumes the ones that died.
ORPHAN_PORT="$(free_port)"
mkdir -p "$TMP/orphan-sessions"
env -u A_PI_HUB_TOKEN -u A_PI_HUB_API_TOKEN -u A_PI_HUB_SPOKE_TOKEN -u A_PI_HUB_PUBLIC_HOSTS \
A_PI_SPOKE_BIN="$FAKE_SPOKE" \
PI_CODING_AGENT_DIR="$TMP/agent-src" \
PI_SESSIONS_DIR="$TMP/orphan-sessions" \
A_PI_HUB_STATE_FILE="$TMP/state-orphan.json" \
A_PI_HUB_PORT="$ORPHAN_PORT" \
node "$HUB" >"$TMP/hub-orphan.log" 2>&1 &
ORPHAN_PID=$!

# Auth hub: temporary API tokens (issue #16) — a static master token, the 30m
# env TTL (string parsing), strict lockout over the mint endpoint, its own
# state file for the restart-persistence check. Exposed mode: every request
# needs a bearer, so what a temporary token grants is directly observable.
AUTH_PORT="$(free_port)"
mkdir -p "$TMP/auth-sessions"
env -u A_PI_HUB_TOKEN -u A_PI_HUB_SPOKE_TOKEN \
A_PI_SPOKE_BIN="$FAKE_SPOKE" \
PI_CODING_AGENT_DIR="$TMP/agent-src" \
PI_SESSIONS_DIR="$TMP/auth-sessions" \
A_PI_HUB_ORPHANS=kill \
A_PI_HUB_STATE_FILE="$TMP/state-auth.json" \
A_PI_HUB_PORT="$AUTH_PORT" \
A_PI_HUB_API_TOKEN="$TEST_API_TOKEN" \
A_PI_HUB_PUBLIC_HOSTS="hub.example.com" \
A_PI_HUB_TOKEN_TTL=30m \
A_PI_HUB_AUTH_FAIL_MAX=3 \
node "$HUB" >"$TMP/hub-auth.log" 2>&1 &
AUTH_PID=$!

for _ in $(seq 1 100); do
  if curl -sf "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
if ! curl -sf "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then
  echo "FAIL: hub did not start" >&2
  cat "$TMP/hub.log" >&2
  exit 1
fi
for _ in $(seq 1 100); do
  if curl -sf "http://127.0.0.1:$STRICT_PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
if ! curl -sf "http://127.0.0.1:$STRICT_PORT/health" >/dev/null 2>&1; then
  echo "FAIL: strict hub did not start" >&2
  cat "$TMP/hub-strict.log" >&2
  exit 1
fi
for _ in $(seq 1 100); do
  if curl -sf "http://127.0.0.1:$NET_PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
if ! curl -sf "http://127.0.0.1:$NET_PORT/health" >/dev/null 2>&1; then
  echo "FAIL: net hub did not start" >&2
  cat "$TMP/hub-net.log" >&2
  exit 1
fi
for _ in $(seq 1 100); do
  if curl -sf "http://127.0.0.1:$CONTRACT_PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
if ! curl -sf "http://127.0.0.1:$CONTRACT_PORT/health" >/dev/null 2>&1; then
  echo "FAIL: contract hub did not start" >&2
  cat "$TMP/hub-contract.log" >&2
  exit 1
fi
for _ in $(seq 1 100); do
  if curl -sf "http://127.0.0.1:$CONTRACT2_PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
if ! curl -sf "http://127.0.0.1:$CONTRACT2_PORT/health" >/dev/null 2>&1; then
  echo "FAIL: contract2 hub did not start" >&2
  cat "$TMP/hub-contract2.log" >&2
  exit 1
fi
for _ in $(seq 1 100); do
  if curl -sf "http://127.0.0.1:$CONTRACT3_PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
if ! curl -sf "http://127.0.0.1:$CONTRACT3_PORT/health" >/dev/null 2>&1; then
  echo "FAIL: contract3 hub did not start" >&2
  cat "$TMP/hub-contract3.log" >&2
  exit 1
fi
for _ in $(seq 1 100); do
  if curl -sf "http://127.0.0.1:$CONTRACT4_PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
if ! curl -sf "http://127.0.0.1:$CONTRACT4_PORT/health" >/dev/null 2>&1; then
  echo "FAIL: contract4 hub did not start" >&2
  cat "$TMP/hub-contract4.log" >&2
  exit 1
fi
for _ in $(seq 1 100); do
  if curl -sf "http://127.0.0.1:$ORPHAN_PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
if ! curl -sf "http://127.0.0.1:$ORPHAN_PORT/health" >/dev/null 2>&1; then
  echo "FAIL: orphan hub did not start" >&2
  cat "$TMP/hub-orphan.log" >&2
  exit 1
fi
for _ in $(seq 1 100); do
  if curl -sf "http://127.0.0.1:$AUTH_PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
if ! curl -sf "http://127.0.0.1:$AUTH_PORT/health" >/dev/null 2>&1; then
  echo "FAIL: auth hub did not start" >&2
  cat "$TMP/hub-auth.log" >&2
  exit 1
fi

node --input-type=module - "$PORT" "$TMP" "$FAKE_SPOKE" "$HUB_DIR" "$STRICT_PORT" "$NET_PORT" "$CONTRACT_PORT" "$CONTRACT2_PORT" "$CONTRACT3_PORT" "$CONTRACT4_PORT" "$ORPHAN_PID" "$ORPHAN_PORT" "$AUTH_PID" "$AUTH_PORT" <<'TEST_EOF'
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import { pathToFileURL } from "node:url";
import { spawn } from "node:child_process";
import os from "node:os";

const PORT = Number(process.argv[2]);
const TMP = process.argv[3];
const FAKE_SPOKE = process.argv[4];
const HUB_DIR = process.argv[5];
const STRICT_PORT = Number(process.argv[6]);
const NET_PORT = Number(process.argv[7]);
const CONTRACT_PORT = Number(process.argv[8]);
const CONTRACT2_PORT = Number(process.argv[9]);
const CONTRACT3_PORT = Number(process.argv[10]);
const CONTRACT4_PORT = Number(process.argv[11]);
const ORPHAN_PID = Number(process.argv[12]);
const ORPHAN_PORT = Number(process.argv[13]);
const AUTH_PID = Number(process.argv[14]);
const AUTH_PORT = Number(process.argv[15]);
const BASE = `http://127.0.0.1:${PORT}`;
const API_TOKEN = process.env.TEST_API_TOKEN || "";
const SPOKE_TOKEN = process.env.TEST_SPOKE_TOKEN || "";
// Не-loopback адрес для проверки «удалённый пир -> 401» (если есть).
const LAN_IP = Object.values(os.networkInterfaces()).flat()
  .find((i) => i && i.family === "IPv4" && !i.internal)?.address || null;

const pass = (name) => console.log(`ok - ${name}`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function req(method, path, body, opts = {}) {
  const headers = { ...(opts.headers || {}) };
  if (opts.jsonContentType !== false && method !== "GET" && method !== "HEAD" &&
      !Object.keys(headers).some((k) => k.toLowerCase() === "content-type")) {
    headers["content-type"] = "application/json";
  }
  const res = await fetch(BASE + path, {
    method,
    headers: Object.keys(headers).length ? headers : undefined,
    body: body !== undefined ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch {}
  return { status: res.status, json, text };
}

async function waitFor(fn, { timeout = 10000, interval = 25, label = "condition" } = {}) {
  const start = Date.now();
  for (;;) {
    const v = await fn();
    if (v) return v;
    if (Date.now() - start > timeout) throw new Error(`timeout waiting for ${label}`);
    await sleep(interval);
  }
}

function connectSpoke({ sessionId, token, name = null, model = "test/model", state = null, pid = process.pid, port = PORT }) {
  return new Promise((resolve, reject) => {
    let ws;
    try { ws = new WebSocket(`ws://127.0.0.1:${port}/spoke`); } catch (e) { return reject(e); }
    let settled = false;
    const handle = {
      ws,
      errors: [],
      closed: false,
      received: [],
      get lastError() { return this.errors[this.errors.length - 1]; },
      close() { try { ws.close(); } catch {} },
    };
    ws.onopen = () => {
      ws.send(JSON.stringify({
        kind: "register",
        sessionId,
        name,
        cwd: TMP,
        model,
        ...(pid !== null ? { pid } : {}),
        token,
        state: state || { idle: true, model },
      }));
      if (!settled) { settled = true; resolve(handle); }
    };
    ws.onmessage = (ev) => {
      let msg;
      try { msg = JSON.parse(ev.data); } catch { return; }
      if (msg.kind === "error") handle.errors.push(msg.error);
      if (msg.kind === "ping") {
        try { ws.send(JSON.stringify({ kind: "pong", t: msg.t })); } catch {}
        return;
      }
      if (msg.kind !== "action") return;
      const p = msg.params && typeof msg.params === "object" && !Array.isArray(msg.params) ? msg.params : {};
      handle.received.push({ action: msg.action, params: p });
      let result;
      if (msg.action === "echo") result = { ok: true, echo: p };
      else if (msg.action === "emit_event") {
        try { ws.send(JSON.stringify({ kind: "event", event: { kind: "test_event", data: p } })); } catch {}
        result = { ok: true };
      } else if (msg.action === "message" || msg.action === "follow_up") result = { ok: true };
      else if (msg.action === "get_state") result = { ok: true, state: { idle: true, model: "test/model" } };
      else result = { ok: false, error: `unknown action: ${msg.action}` };
      try { ws.send(JSON.stringify({ kind: "ack", aid: msg.aid, result })); } catch {}
    };
    ws.onerror = () => {};
    ws.onclose = () => { handle.closed = true; };
    setTimeout(() => {
      if (!settled) { settled = true; reject(new Error("ws connect timeout")); }
    }, 2000).unref?.();
  });
}

async function sessionInfo(id) {
  const r = await req("GET", `/sessions/${encodeURIComponent(id)}`);
  return r.json;
}

// Запрос к строгому хабу: свой Host/Origin/Authorization/X-Forwarded-*.
function strictReq(method, path, body, opts = {}) {
  return new Promise((resolve, reject) => {
    const data = body !== undefined ? JSON.stringify(body) : null;
    const headers = { ...(opts.headers || {}) };
    headers["Host"] = opts.host || "hub.example.com";
    if (method !== "GET" && method !== "HEAD" &&
        !Object.keys(headers).some((k) => k.toLowerCase() === "content-type")) {
      headers["Content-Type"] = "application/json";
    }
    if (data) {
      headers["Content-Length"] = Buffer.byteLength(data);
    } else if (method !== "GET" && method !== "HEAD") {
      headers["Content-Length"] = 0;
    }
    if (opts.token) headers["Authorization"] = `Bearer ${opts.token}`;
    if (opts.origin) headers["Origin"] = opts.origin;
    if (opts.xff) headers["X-Forwarded-For"] = opts.xff;
    const request = http.request({ host: "127.0.0.1", port: STRICT_PORT, path, method, headers }, (res) => {
      const chunks = [];
      res.on("data", (c) => chunks.push(c));
      res.on("end", () => {
        const text = Buffer.concat(chunks).toString("utf8");
        let json = null;
        try { json = JSON.parse(text); } catch {}
        resolve({ status: res.statusCode, json, text });
      });
    });
    request.on("error", reject);
    if (data) request.write(data);
    request.end();
  });
}

async function strictSessionInfo(id) {
  const r = await strictReq("GET", `/sessions/${encodeURIComponent(id)}`, undefined, { token: API_TOKEN });
  return r.json;
}

// Request to the auth hub (temporary API tokens): own Host/Authorization/XFF.
function authReq(method, path, body, opts = {}) {
  return new Promise((resolve, reject) => {
    const data = body !== undefined ? JSON.stringify(body) : null;
    const headers = { ...(opts.headers || {}) };
    headers["Host"] = opts.host || "hub.example.com";
    if (method !== "GET" && method !== "HEAD" && opts.jsonContentType !== false &&
        !Object.keys(headers).some((k) => k.toLowerCase() === "content-type")) {
      headers["Content-Type"] = "application/json";
    }
    if (data) headers["Content-Length"] = Buffer.byteLength(data);
    else if (method !== "GET" && method !== "HEAD") headers["Content-Length"] = 0;
    if (opts.token) headers["Authorization"] = `Bearer ${opts.token}`;
    if (opts.origin) headers["Origin"] = opts.origin;
    if (opts.xff) headers["X-Forwarded-For"] = opts.xff;
    const request = http.request({ host: "127.0.0.1", port: AUTH_PORT, path, method, headers }, (res) => {
      const chunks = [];
      res.on("data", (c) => chunks.push(c));
      res.on("end", () => {
        const text = Buffer.concat(chunks).toString("utf8");
        let json = null;
        try { json = JSON.parse(text); } catch {}
        resolve({ status: res.statusCode, json, text });
      });
    });
    request.on("error", reject);
    if (data) request.write(data);
    request.end();
  });
}

function clientWsFrame(opcode, payload) {
  const data = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
  const mask = crypto.randomBytes(4);
  const len = data.length;
  let h;
  if (len < 126) { h = Buffer.alloc(2); h[1] = 0x80 | len; }
  else if (len < 65536) { h = Buffer.alloc(4); h[1] = 0x80 | 126; h.writeUInt16BE(len, 2); }
  else { h = Buffer.alloc(10); h[1] = 0x80 | 127; h.writeBigUInt64BE(BigInt(len), 2); }
  h[0] = 0x80 | opcode;
  const masked = Buffer.alloc(len);
  for (let i = 0; i < len; i++) masked[i] = data[i] ^ mask[i & 3];
  return Buffer.concat([h, mask, masked]);
}

// Прочитать один не-замаскированный серверный WS-текстовый кадр (JSON).
function wsReadJson(sock, timeoutMs = 3000) {
  return new Promise((resolve, reject) => {
    let buf = Buffer.alloc(0);
    const onData = (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      if (buf.length < 2) return;
      let len = buf[1] & 0x7f, off = 2;
      if (len === 126) { if (buf.length < 4) return; len = buf.readUInt16BE(2); off = 4; }
      else if (len === 127) { if (buf.length < 10) return; len = Number(buf.readBigUInt64BE(2)); off = 10; }
      if (buf.length < off + len) return;
      sock.off("data", onData);
      try { resolve(JSON.parse(buf.subarray(off, off + len).toString("utf8"))); } catch (e) { reject(e); }
    };
    sock.on("data", onData);
    setTimeout(() => { sock.off("data", onData); reject(new Error("ws read timeout")); }, timeoutMs).unref?.();
  });
}

function rawWsUpgrade(extraHeaders = "Host: localhost\r\n", path = "/spoke", port = PORT) {
  return new Promise((resolve, reject) => {
    const key = crypto.randomBytes(16).toString("base64");
    const sock = net.connect(port, "127.0.0.1", () => {
      sock.write(
        `GET ${path} HTTP/1.1\r\n${extraHeaders}Upgrade: websocket\r\nConnection: Upgrade\r\n` +
        `Sec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\n\r\n`,
      );
    });
    let buf = Buffer.alloc(0);
    const onData = (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      const idx = buf.indexOf("\r\n\r\n");
      if (idx < 0) return;
      const head = buf.subarray(0, idx).toString("utf8");
      sock.off("data", onData);
      const match = /^HTTP\/1\.1 (\d+)/.exec(head);
      if (!match) return reject(new Error(`bad response: ${head}`));
      resolve({ sock, status: Number(match[1]) });
    };
    sock.on("data", onData);
    sock.on("error", reject);
    sock.setTimeout(2000, () => { sock.destroy(); reject(new Error("raw ws timeout")); });
  });
}

async function rawWsRegister(port, sessionId) {
  const { sock, status } = await rawWsUpgrade();
  assert.equal(status, 101);
  sock.write(clientWsFrame(0x1, JSON.stringify({
    kind: "register", sessionId, name: "raw", cwd: TMP, model: "raw/model", pid: process.pid, state: { idle: true },
  })));
  await waitFor(async () => (await sessionInfo(sessionId))?.connected === true, { label: `${sessionId} registered` });
  return sock;
}

// Minimal MCP (stdio) client for the mcp.mjs smoke checks.
// HOME points at an empty scratch dir: mcp.mjs reads ~/.config/a-pi-hub/env
// (the hub token file) and must not present the real machine's bearer to the
// tokenless test hub.
function mcpSession(extraEnv = {}, { captureStderr = null } = {}) {
  const child = spawn("node", [`${HUB_DIR}/mcp.mjs`], {
    env: { ...process.env, A_PI_HUB_URL_HTTP: BASE, HOME: `${TMP}/home`, ...extraEnv },
    stdio: ["pipe", "pipe", captureStderr ? "pipe" : "ignore"],
  });
  if (captureStderr) child.stderr.on("data", (c) => captureStderr.push(c.toString()));
  let buf = "";
  let id = 0;
  const pending = new Map();
  child.stdout.on("data", (c) => {
    buf += c;
    let i;
    while ((i = buf.indexOf("\n")) >= 0) {
      const line = buf.slice(0, i);
      buf = buf.slice(i + 1);
      if (!line.trim()) continue;
      try {
        const d = JSON.parse(line);
        const p = pending.get(d.id);
        if (p) { pending.delete(d.id); p(d); }
      } catch {}
    }
  });
  const request = (method, params) => new Promise((res) => {
    const rid = ++id;
    pending.set(rid, res);
    child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: rid, method, params: params || {} }) + "\n");
    const t = setTimeout(() => { if (pending.delete(rid)) res({ error: `timeout: ${method}` }); }, 10000);
    t.unref?.();
  });
  return {
    request,
    async handshake() {
      await request("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test-hub", version: "0" } });
      child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized", params: {} }) + "\n");
    },
    async call(name, args) {
      const r = await request("tools/call", { name, arguments: args || {} });
      if (r.error) return r;
      try { return JSON.parse(r.result.content[0].text); } catch { return r; }
    },
    close() { try { child.kill(); } catch {} },
  };
}

// Дисковая сессия (фикстура .jsonl) для проверки полного транскрипта.
const DISK_ID = "disk-sess";
const diskDir = `${TMP}/sessions/--test-disk--`;
fs.mkdirSync(diskDir, { recursive: true });
const diskLines = [
  { type: "session", id: DISK_ID, cwd: TMP, timestamp: "2026-01-01T00:00:00.000Z" },
  { type: "model_change", provider: "prov", modelId: "disk-model" },
  { type: "thinking_level_change", thinkingLevel: "high" },
  { type: "message", id: "m1", message: { role: "system", content: "" } },
  { type: "message", id: "m2", message: { role: "user", content: [{ type: "text", text: "hello disk" }] } },
  { type: "message", id: "m3", message: { role: "assistant", content: [{ type: "thinking", thinking: "hmm" }, { type: "toolCall", toolName: "read" }, { type: "text", text: "x".repeat(400) }] } },
  { type: "message", id: "m4", message: { role: "toolResult", content: [{ type: "text", text: "tool out" }] } },
];
fs.writeFileSync(`${diskDir}/2026-01-01T00-00-00-000Z_${DISK_ID}.jsonl`, diskLines.map((l) => JSON.stringify(l)).join("\n") + "\n");

// Fixtures for resume/queue: queue-sess (cwd TMP), resume-old/resume-new (cwd work2),
// overflow-sess (queue limits), no-pid (a spoke that reports no pid).
const RESUME_DIR = `${TMP}/sessions/--test-resume--`;
fs.mkdirSync(RESUME_DIR, { recursive: true });
fs.mkdirSync(`${TMP}/work2`, { recursive: true });
fs.mkdirSync(`${TMP}/work-empty`, { recursive: true });
const mkFixture = (id, cwd, file) => {
  const lines = [
    { type: "session", id, cwd, timestamp: "2026-01-01T00:00:00.000Z" },
    { type: "message", id: "m1", message: { role: "user", content: [{ type: "text", text: `fixture ${id}` }] } },
  ];
  fs.writeFileSync(file, lines.map((l) => JSON.stringify(l)).join("\n") + "\n");
};
const QUEUE_FILE = `${RESUME_DIR}/2026-01-01T00-00-00-000Z_queue-sess.jsonl`;
const OLD_FILE = `${RESUME_DIR}/2026-01-01T00-00-00-000Z_resume-old.jsonl`;
const NEW_FILE = `${RESUME_DIR}/2026-01-02T00-00-00-000Z_resume-new.jsonl`;
const OVERFLOW_FILE = `${RESUME_DIR}/2026-01-01T00-00-00-000Z_overflow-sess.jsonl`;
const NOPID_FILE = `${RESUME_DIR}/2026-01-03T00-00-00-000Z_no-pid.jsonl`;
mkFixture("queue-sess", TMP, QUEUE_FILE);
mkFixture("resume-old", `${TMP}/work2`, OLD_FILE);
mkFixture("resume-new", `${TMP}/work2`, NEW_FILE);
mkFixture("overflow-sess", TMP, OVERFLOW_FILE);
mkFixture("no-pid", TMP, NOPID_FILE);
// resume-new is the freshest session of the work2 directory (resume:"continue").
fs.utimesSync(OLD_FILE, new Date(Date.now() - 60000), new Date(Date.now() - 60000));

try {
  // --- 1. Регистрация и action-роутинг ---
  const basic = await connectSpoke({ sessionId: "basic-sess", name: "basic" });
  await waitFor(async () => (await sessionInfo("basic-sess"))?.connected === true, { label: "basic-sess connected" });
  const list = await req("GET", "/sessions");
  assert.equal(list.status, 200);
  assert.ok(list.json.sessions.some((s) => s.id === "basic-sess" && s.connected === true));
  pass("spoke registration visible in /sessions");

  let r = await req("POST", "/sessions/basic-sess/echo", { text: "привет", n: 1 });
  assert.equal(r.status, 200);
  assert.deepEqual(r.json, { ok: true, echo: { text: "привет", n: 1 } });
  pass("action routing and ack");

  // Дубль без токена отклоняется, первая сессия остаётся живой.
  const dup = await connectSpoke({ sessionId: "basic-sess" });
  await waitFor(() => dup.errors[0], { label: "duplicate rejected" });
  assert.match(dup.lastError, /already connected/);
  assert.equal((await sessionInfo("basic-sess"))?.connected, true);
  r = await req("POST", "/sessions/basic-sess/echo", { text: "still-alive" });
  assert.equal(r.json.ok, true);
  pass("duplicate sessionId rejected without kicking live spoke");

  // Невалидный sessionId и неизвестный токен.
  const badId = await connectSpoke({ sessionId: "bad id!!" });
  await waitFor(() => badId.errors[0], { label: "bad id rejected" });
  assert.equal(badId.lastError, "invalid sessionId");
  const badTok = await connectSpoke({ sessionId: "tok-bogus", token: "bogus" });
  await waitFor(() => badTok.errors[0], { label: "bad token rejected" });
  assert.equal(badTok.lastError, "unknown token");
  pass("registration validation (bad sessionId / unknown token)");

  // --- 2. UTF-8 не рвётся на границе TCP-чанков ---
  const text = "я".repeat(32) + "🙂";
  const bodyStr = JSON.stringify({ text });
  const bodyBuf = Buffer.from(bodyStr, "utf8");
  const prefixLen = Buffer.byteLength('{"text":"', "utf8");
  const splitAt = prefixLen + 1; // между 0xD1 и 0x8F у первой «я»
  const splitResult = await new Promise((resolve, reject) => {
    const sock = net.connect(PORT, "127.0.0.1", () => {
      sock.write(
        `POST /sessions/basic-sess/echo HTTP/1.1\r\nHost: localhost\r\n` +
        `Content-Type: application/json\r\nContent-Length: ${bodyBuf.length}\r\nConnection: close\r\n\r\n`,
      );
      sock.write(bodyBuf.subarray(0, splitAt));
      setTimeout(() => sock.write(bodyBuf.subarray(splitAt)), 30);
    });
    const chunks = [];
    sock.on("data", (c) => chunks.push(c));
    sock.on("end", () => {
      try {
        const raw = Buffer.concat(chunks).toString("utf8");
        const idx = raw.indexOf("\r\n\r\n");
        resolve(JSON.parse(raw.slice(idx + 4)));
      } catch (e) { reject(e); }
    });
    sock.on("error", reject);
  });
  assert.equal(splitResult.ok, true);
  assert.equal(splitResult.echo.text, text);
  pass("multibyte UTF-8 survives TCP chunk boundary");

  // --- 3. Привязка sessionId -> token ---
  r = await req("POST", "/sessions", { name: "tok-sess", workdir: TMP });
  assert.equal(r.status, 200, JSON.stringify(r));
  const tokPid = r.json.pid;
  assert.ok(tokPid > 0);
  await waitFor(async () => {
    const i = await sessionInfo("tok-sess");
    return i?.connected === true && i?.source === "hub-created";
  }, { label: "hub-created tok-sess connected" });
  pass("hub-created fake spoke registered with token");

  // Легитимный spoke отключает WS (процесс жив, токен валиден).
  process.kill(tokPid, "SIGUSR1");
  await waitFor(async () => (await sessionInfo("tok-sess"))?.connected === false, { label: "tok-sess disconnected" });
  // Rogue без токена пытается занять id — отклонён, привязка сохраняется.
  const rogue = await connectSpoke({ sessionId: "tok-sess", name: "rogue" });
  await waitFor(() => rogue.errors[0], { label: "rogue rejected by token binding" });
  assert.match(rogue.lastError, /requires token|does not match/);
  assert.equal((await sessionInfo("tok-sess"))?.connected, false);
  // Легитимный spoke переподключается с валидным токеном.
  process.kill(tokPid, "SIGUSR2");
  await waitFor(async () => (await sessionInfo("tok-sess"))?.connected === true, { label: "tok-sess reconnected" });
  const tokInfo = await sessionInfo("tok-sess");
  assert.equal(tokInfo.source, "hub-created");
  assert.equal(tokInfo.pid, tokPid);
  pass("token-bound sessionId rejects tokenless rogue and accepts token holder");

  // Токен-держатель выигрывает у уже подключённой безтокенной регистрации.
  const raceRogue = await connectSpoke({ sessionId: "race-sess", name: "race-rogue" });
  await waitFor(async () => (await sessionInfo("race-sess"))?.connected === true, { label: "race rogue connected" });
  r = await req("POST", "/sessions", { name: "race-sess", workdir: TMP });
  assert.equal(r.status, 200, JSON.stringify(r));
  await waitFor(async () => {
    const i = await sessionInfo("race-sess");
    return i?.connected === true && i?.source === "hub-created";
  }, { label: "token holder replaced tokenless spoke" });
  await waitFor(() => raceRogue.closed === true, { label: "race rogue socket closed" });
  pass("token holder wins over tokenless registration");

  // --- 4. FIN/обрыв: pending отклоняется мгновенно, connected=false ---
  const finSock = await rawWsRegister(PORT, "fin-sess");
  const pendingPromise = req("POST", "/sessions/fin-sess/echo", { text: "never-answered" });
  await sleep(60);
  const finStart = Date.now();
  finSock.end(); // FIN от клиента, без WS close-frame
  const pendingResp = await pendingPromise;
  const finElapsed = Date.now() - finStart;
  assert.equal(pendingResp.json.ok, false);
  assert.equal(pendingResp.json.error, "disconnected");
  assert.ok(finElapsed < 1500, `pending rejected too slowly after FIN: ${finElapsed}ms`);
  assert.equal((await sessionInfo("fin-sess"))?.connected, false);
  pass(`FIN detected immediately (pending rejected in ${finElapsed}ms)`);

  // kill -9 hub-created spoke → connected:false быстро.
  const killStart = Date.now();
  process.kill(tokPid, "SIGKILL");
  await waitFor(async () => (await sessionInfo("tok-sess"))?.connected === false, {
    timeout: 1500, interval: 20, label: "tok-sess disconnected after SIGKILL",
  });
  const killElapsed = Date.now() - killStart;
  assert.ok(killElapsed < 1500, `kill detected too slowly: ${killElapsed}ms`);
  pass(`SIGKILL of spoke detected immediately (${killElapsed}ms)`);

  // --- 5. Краши от битого Host / spawn error ---
  await new Promise((resolve, reject) => {
    const request = http.request({
      host: "127.0.0.1", port: PORT, path: "/health", method: "GET", headers: { Host: "[" },
    }, (res) => {
      res.resume();
      res.on("end", () => {
        try { assert.equal(res.statusCode, 200); resolve(); } catch (e) { reject(e); }
      });
    });
    request.on("error", reject);
    request.end();
  });
  r = await req("GET", "/health");
  assert.equal(r.status, 200);
  pass("HTTP with malformed Host does not crash hub");

  const badUpgrade = await rawWsUpgrade("Host: [\r\n");
  assert.equal(badUpgrade.status, 101);
  badUpgrade.sock.destroy();
  r = await req("GET", "/health");
  assert.equal(r.status, 200);
  pass("WS upgrade with malformed Host does not crash hub");

  // --- 5b. Защита HTTP API: Origin/Host + JSON Content-Type (CSRF) ---
  r = await req("POST", "/sessions", { name: "csrf-sess", workdir: TMP }, { headers: { origin: "http://evil.example" } });
  assert.equal(r.status, 403, JSON.stringify(r));
  assert.equal((await sessionInfo("csrf-sess")).ok, false, "cross-origin spawn must not create session");
  r = await req("GET", "/sessions", undefined, { headers: { origin: "http://evil.example" } });
  assert.equal(r.status, 403);
  const rebindingStatus = await new Promise((resolve, reject) => {
    const data = JSON.stringify({ name: "rebind-sess", workdir: TMP });
    const request = http.request({
      host: "127.0.0.1", port: PORT, path: "/sessions", method: "POST",
      headers: {
        Host: "evil.example", Origin: "http://evil.example",
        "Content-Type": "application/json", "Content-Length": Buffer.byteLength(data),
      },
    }, (res) => {
      res.resume();
      res.on("end", () => resolve(res.statusCode));
    });
    request.on("error", reject);
    request.end(data);
  });
  assert.equal(rebindingStatus, 403, "DNS-rebinding style Host must be rejected");
  const readRebindingStatus = await new Promise((resolve, reject) => {
    const request = http.request({
      host: "127.0.0.1", port: PORT, path: "/sessions", method: "GET",
      headers: { Host: "evil.example" },
    }, (res) => {
      res.resume();
      res.on("end", () => resolve(res.statusCode));
    });
    request.on("error", reject);
    request.end();
  });
  assert.equal(readRebindingStatus, 403, "DNS-rebinding style Host must be rejected for GET reads");
  const localHostReadStatus = await new Promise((resolve, reject) => {
    const request = http.request({
      host: "127.0.0.1", port: PORT, path: "/sessions", method: "GET",
      headers: { Host: "localhost" },
    }, (res) => {
      res.resume();
      res.on("end", () => resolve(res.statusCode));
    });
    request.on("error", reject);
    request.end();
  });
  assert.equal(localHostReadStatus, 200, "GET with localhost Host must still be accepted");
  r = await req("POST", "/sessions", { name: "ct-sess", workdir: TMP },
    { headers: { "content-type": "text/plain" }, jsonContentType: false });
  assert.equal(r.status, 415, JSON.stringify(r));
  r = await req("POST", "/sessions/basic-sess/echo", { text: "no-ct" }, { jsonContentType: false });
  assert.equal(r.status, 415, JSON.stringify(r));
  r = await req("POST", "/sessions/basic-sess/echo", { text: "bad-origin" }, { headers: { origin: "null" } });
  assert.equal(r.status, 403, JSON.stringify(r));
  r = await req("POST", "/sessions/status", { ids: ["basic-sess"] }, { headers: { origin: BASE } });
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.equal(r.json.count, 1);
  const evilWs = await rawWsUpgrade("Host: localhost\r\nOrigin: http://evil.example\r\n");
  assert.equal(evilWs.status, 403);
  evilWs.sock.destroy();
  const sameWs = await rawWsUpgrade(`Host: 127.0.0.1:${PORT}\r\nOrigin: ${BASE}\r\n`);
  assert.equal(sameWs.status, 101);
  sameWs.sock.destroy();
  pass("HTTP API rejects cross-origin/non-JSON mutations and accepts same-origin local clients");

  const backup = FAKE_SPOKE + ".bak";
  fs.renameSync(FAKE_SPOKE, backup);
  try {
    r = await req("POST", "/sessions", { workdir: TMP, name: "spawn-fail" });
    assert.equal(r.status, 400, JSON.stringify(r));
    assert.match(r.json.error, /^spawn failed: /);
  } finally {
    fs.renameSync(backup, FAKE_SPOKE);
  }
  r = await req("GET", "/health");
  assert.equal(r.status, 200);
  pass("spawn error returns 400 and hub stays alive");

  // --- 6. Полный транскрипт disk-сессии + пагинация ---
  r = await req("GET", "/sessions");
  assert.equal(r.status, 200);
  const diskListItem = r.json.sessions.find((s) => s.id === DISK_ID);
  assert.ok(diskListItem, "disk session listed");
  assert.equal(diskListItem.source, "disk");
  assert.equal(diskListItem.model, "prov/disk-model");
  assert.equal("entries" in diskListItem, false, "transcript must not leak into /sessions list");

  r = await req("GET", `/sessions/${DISK_ID}/messages`);
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.equal(r.json.ok, true);
  assert.equal(r.json.count, 4);
  assert.equal(r.json.entries.length, 4);
  // Контракт entry: {type, role, id, preview (<=200), text}; артефакты зачищены.
  assert.deepEqual(r.json.entries[1], {
    type: "message", role: "user", id: "m2", preview: "hello disk", text: "hello disk",
  });
  assert.equal(r.json.entries[2].preview, "x".repeat(200));
  assert.equal(r.json.entries[2].text, "x".repeat(400));
  assert.equal(r.json.entries[3].role, "toolResult");
  pass("disk /messages returns full transcript in live entry shape");

  r = await req("GET", `/sessions/${DISK_ID}/messages?limit=2&offset=1`);
  assert.equal(r.status, 200);
  assert.equal(r.json.count, 4);
  assert.equal(r.json.total, 4);
  assert.equal(r.json.limit, 2);
  assert.equal(r.json.offset, 1);
  assert.deepEqual(r.json.entries.map((e) => e.id), ["m2", "m3"]);
  r = await req("GET", `/sessions/${DISK_ID}/messages?limit=abc`);
  assert.equal(r.status, 400);
  pass("disk /messages supports limit/offset pagination and validates paging");

  r = await req("GET", `/sessions/${DISK_ID}/state`);
  assert.equal(r.status, 200);
  assert.equal(r.json.state.model, "prov/disk-model");
  r = await req("GET", `/sessions/${DISK_ID}/events?format=json`);
  assert.equal(r.status, 200);
  assert.deepEqual(r.json.events, []);
  pass("disk state.model is provider/id and disk events snapshot is honest");

  // --- 7. prompt при создании сессии ---
  r = await req("POST", "/sessions", { workdir: TMP, prompt: 123 });
  assert.equal(r.status, 400);
  assert.match(r.json.error, /prompt must be a string/);
  r = await req("POST", "/sessions", { workdir: TMP, prompt: "   " });
  assert.equal(r.status, 400);
  assert.match(r.json.error, /prompt must be a non-empty string/);

  r = await req("POST", "/sessions", { name: "prompt-sess", workdir: TMP, prompt: "hello prompt" });
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.equal(r.json.promptQueued, true);
  await waitFor(async () => (await sessionInfo("prompt-sess"))?.connected === true, { label: "prompt-sess connected" });
  await waitFor(async () => {
    const st = await req("GET", "/sessions/prompt-sess/state");
    return st.json?.state?.lastPrompt === "hello prompt";
  }, { label: "prompt delivered as message action" });
  pass("POST /sessions prompt delivered as first message after registration");

  // --- 8. Лимит msg.state при регистрации и в обновлениях ---
  const bigState = await connectSpoke({
    sessionId: "big-state",
    state: { idle: true, model: "test/model", blob: "x".repeat(70 * 1024) },
  });
  await waitFor(() => bigState.errors[0], { label: "oversized state rejected" });
  assert.equal(bigState.lastError, "state too large");
  assert.equal((await sessionInfo("big-state")).ok, false);
  bigState.close();
  pass("oversized msg.state at registration rejected");

  const stateLimit = await connectSpoke({ sessionId: "state-limit", model: "prov/model", state: { idle: true, model: "model" } });
  await waitFor(async () => (await sessionInfo("state-limit"))?.connected === true, { label: "state-limit connected" });
  let sl = await sessionInfo("state-limit");
  assert.equal(sl.model, "prov/model");
  assert.equal(sl.state.model, "prov/model");
  stateLimit.ws.send(JSON.stringify({ kind: "state", state: { idle: false, model: "model", blob: "x".repeat(70 * 1024) } }));
  await sleep(80);
  sl = await sessionInfo("state-limit");
  assert.equal(sl.state.idle, true, "oversized state update ignored");
  stateLimit.ws.send(JSON.stringify({ kind: "state", state: { idle: false, model: "model" } }));
  await waitFor(async () => (await sessionInfo("state-limit"))?.state?.idle === false, { label: "valid state update applied" });
  sl = await sessionInfo("state-limit");
  assert.equal(sl.state.model, "prov/model");
  stateLimit.close();
  pass("state.model normalized to provider/id and oversized state updates ignored");

  // --- 9. События (JSON-снимок) и batch-статус ---
  r = await req("POST", "/sessions/basic-sess/emit_event", { n: 1 });
  assert.equal(r.status, 200);
  assert.equal(r.json.ok, true);
  r = await req("GET", "/sessions/basic-sess/events?format=json&limit=10");
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.ok(r.json.events.some((e) => e.kind === "test_event" && e.data?.n === 1));
  assert.equal(typeof r.json.total, "number");
  pass("GET events?format=json returns buffered session events");

  r = await req("GET", `/sessions/status?ids=basic-sess,${DISK_ID},ghost`);
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.equal(r.json.count, 2);
  assert.deepEqual(r.json.missing, ["ghost"]);
  assert.equal(r.json.sessions.length, 2);
  r = await req("POST", "/sessions/status", { ids: ["basic-sess", "basic-sess"] });
  assert.equal(r.status, 200);
  assert.equal(r.json.count, 1);
  r = await req("POST", "/sessions/status", { ids: "basic-sess" });
  assert.equal(r.status, 400);
  pass("batch /sessions/status reports found and missing ids");

  // --- 10. Честный /stop ---
  r = await req("POST", "/sessions/no-such-id/stop");
  assert.equal(r.status, 404);
  assert.equal(r.json.ok, false);
  r = await req("POST", "/sessions/basic-sess/stop");
  assert.equal(r.status, 400);
  assert.equal(r.json.ok, false);
  r = await req("POST", `/sessions/${DISK_ID}/stop`);
  assert.equal(r.status, 400);
  assert.equal(r.json.ok, false);
  r = await req("POST", "/sessions/basic-sess/echo", { text: "still-alive" });
  assert.equal(r.json.ok, true);
  pass("/stop honest: unknown 404, non-hub-created ok:false");

  r = await req("POST", "/sessions/prompt-sess/stop");
  assert.equal(r.status, 200);
  assert.equal(r.json.ok, true);
  assert.equal(r.json.stopped, true);
  await waitFor(async () => (await sessionInfo("prompt-sess"))?.connected === false, { label: "prompt-sess stopped" });
  pass("hub-created /stop kills child and returns ok:true");

  // --- 11. снятие привязок токена после выхода child ---
  r = await req("POST", "/sessions", { name: "leak-sess", workdir: TMP });
  assert.equal(r.status, 200, JSON.stringify(r));
  const leakPid = r.json.pid;
  await waitFor(async () => (await sessionInfo("leak-sess"))?.connected === true, { label: "leak-sess connected" });
  process.kill(leakPid, "SIGKILL");
  await waitFor(async () => {
    try { process.kill(leakPid, 0); return false; } catch { return true; }
  }, { label: "leak-sess process dead" });
  await sleep(100);
  const leakAgain = await connectSpoke({ sessionId: "leak-sess", name: "leak-again" });
  await waitFor(async () => (await sessionInfo("leak-sess"))?.connected === true, { label: "leak-sess re-registered tokenless" });
  assert.equal(leakAgain.errors.length, 0);
  assert.equal((await sessionInfo("leak-sess")).source, "spoke");
  pass("token bindings released after hub-created child exit");

  // --- 12. привязанный токен не перехватывает чужой живой id ---
  r = await req("POST", "/sessions", { name: "bound-sess", workdir: TMP });
  assert.equal(r.status, 200, JSON.stringify(r));
  await waitFor(async () => (await sessionInfo("bound-sess"))?.connected === true, { label: "bound-sess connected" });
  r = await req("GET", "/sessions/bound-sess/state");
  const stolenToken = r.json?.state?.token;
  assert.ok(typeof stolenToken === "string" && stolenToken.length > 0, "token exposed by test fake spoke");
  const cross = await connectSpoke({ sessionId: "basic-sess", token: stolenToken, name: "cross-id" });
  await waitFor(() => cross.errors[0], { label: "cross-id token capture rejected" });
  assert.match(cross.lastError, /does not match|already connected/);
  assert.equal((await sessionInfo("basic-sess"))?.connected, true);
  r = await req("POST", "/sessions/basic-sess/echo", { text: "intact" });
  assert.equal(r.json.ok, true);
  cross.close();
  pass("bound token cannot capture another live session id");

  // --- 13. Message queue for dead sessions (queue:true) ---
  r = await req("POST", "/sessions/queue-sess/message", { message: "queued hello" });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /not connected/);
  r = await req("POST", "/sessions/queue-sess/message", { message: "queued hello", queue: true });
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.deepEqual(r.json, { ok: true, queued: true, queueLength: 1 });
  r = await req("POST", "/sessions/queue-sess/follow_up", { message: "queued bye", queue: true });
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.deepEqual(r.json, { ok: true, queued: true, queueLength: 2 });
  const qInfo = await sessionInfo("queue-sess");
  assert.equal(qInfo.status, "disk");
  assert.equal(qInfo.queuedMessages, 2);
  r = await req("POST", "/sessions/queue-sess/steer", { message: "no", queue: true });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /queue is only supported for: message, follow_up/);
  pass("queue:true accepted for message/follow_up on a dead session; other actions rejected");

  // --- 13b. Queue limits are honest HTTP errors ---
  for (let i = 0; i < 32; i++) {
    r = await req("POST", "/sessions/overflow-sess/message", { message: `m${i}`, queue: true });
    assert.equal(r.status, 200, JSON.stringify(r));
    assert.equal(r.json.queueLength, i + 1);
  }
  r = await req("POST", "/sessions/overflow-sess/message", { message: "overflow", queue: true });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /queue full \(max 32 items\)/);
  assert.equal((await sessionInfo("overflow-sess")).queuedMessages, 32);
  pass("queue overflow returns 400 and queuedMessages reflects the cap");

  // --- 14. Resume by id: respawn with --session <file>, the queue drains first ---
  r = await req("POST", "/sessions/queue-sess/resume", { resume_flags: ["--tools", "read,bash"], system_prompt: "SYS" });
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.equal(r.json.resumed, true);
  assert.equal(r.json.resumedFrom, "queue-sess");
  assert.equal(r.json.sessionFile, QUEUE_FILE);
  const queuePid = r.json.pid;
  await waitFor(async () => (await sessionInfo("queue-sess"))?.connected === true, { label: "queue-sess resumed" });
  await waitFor(async () => {
    const st = await req("GET", "/sessions/queue-sess/state");
    return st.json?.state?.lastPrompt === "queued hello";
  }, { label: "queued message delivered on registration" });
  await waitFor(async () => {
    const st = await req("GET", "/sessions/queue-sess/state");
    return st.json?.state?.lastFollowUp === "queued bye";
  }, { label: "queued follow_up delivered in FIFO order" });
  const qst = (await req("GET", "/sessions/queue-sess/state")).json.state;
  assert.deepEqual(qst.args, [
    "--mode", "rpc", "--session", QUEUE_FILE,
    "--tools", "read,bash", "--append-system-prompt", "SYS",
  ]);
  assert.equal(qst.registered, true, "hub must confirm registration (kind:registered)");
  assert.equal((await sessionInfo("queue-sess")).queuedMessages, 0);
  pass("resume by id spawns with --session <file>, replays resume_flags and drains the queue first");

  r = await req("POST", "/sessions/resume-old/resume", { workdir: TMP });
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.equal(r.json.resumed, true);
  assert.equal(r.json.resumedFrom, "resume-old");
  assert.equal(r.json.sessionFile, OLD_FILE);
  await waitFor(async () => (await sessionInfo("resume-old"))?.connected === true, { label: "resume-old resumed" });
  const oldArgs = (await req("GET", "/sessions/resume-old/state")).json.state.args;
  assert.equal(oldArgs[oldArgs.indexOf("--session") + 1], OLD_FILE);
  assert.ok(!oldArgs.includes("--resume"), "interactive --resume must not be used in rpc mode");
  assert.ok(!oldArgs.includes("--name"), "resume must not rename the session");
  pass("POST /sessions/:id/resume restores session by file path without --resume/--name");

  // --- 15. resume:"continue" — the freshest session of the workdir ---
  r = await req("POST", "/sessions", { workdir: `${TMP}/work2`, resume: "continue" });
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.equal(r.json.resumedFrom, "resume-new");
  const newPid = r.json.pid;
  await waitFor(async () => (await sessionInfo("resume-new"))?.connected === true, { label: "resume-new continued" });
  pass("resume:continue picks the most recent session of the workdir");

  // --- 16. Resume refuses live sessions (double writer on one .jsonl) ---
  r = await req("POST", "/sessions/resume-old/resume", { workdir: TMP });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /refusing to resume/);
  process.kill(newPid, "SIGUSR1");
  await waitFor(async () => (await sessionInfo("resume-new"))?.connected === false, { label: "resume-new disconnected" });
  assert.equal((await sessionInfo("resume-new")).status, "disconnected");
  r = await req("POST", "/sessions/resume-new/resume", { workdir: `${TMP}/work2` });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /still running/);
  process.kill(newPid, "SIGKILL");
  await waitFor(async () => (await sessionInfo("resume-new"))?.status === "dead", { label: "resume-new dead" });
  pass("resume refused for connected and for alive-but-disconnected sessions; status is honest");

  // --- 17. resume/resume_flags validation ---
  r = await req("POST", "/sessions", { workdir: TMP, resume: "ghost" });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /no such session on disk/);
  r = await req("POST", "/sessions/no-such-id/resume", {});
  assert.equal(r.status, 404, JSON.stringify(r));
  r = await req("POST", "/sessions", { workdir: `${TMP}/work-empty`, resume: "continue" });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /no session to continue/);
  r = await req("POST", "/sessions", { workdir: TMP, resume: "resume-" });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /ambiguous/);
  r = await req("POST", "/sessions", { workdir: TMP, resume: "" });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /non-empty/);
  r = await req("POST", "/sessions", { workdir: TMP, resume: 5 });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /resume must be a string/);
  r = await req("POST", "/sessions", { workdir: TMP, resume: "resume-old", resume_flags: ["--no-mcp"] });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /flag not allowed: --no-mcp/);
  r = await req("POST", "/sessions", { workdir: TMP, resume: "resume-old", resume_flags: ["--tools"] });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /--tools requires a value/);
  r = await req("POST", "/sessions", { workdir: TMP, resume: "resume-old", resume_flags: ["--bogus"] });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /flag not allowed: --bogus/);
  pass("resume and resume_flags validation (unknown id/continue/prefix/types/flags)");

  // --- 18. Queue for a live but offline spoke: delivery on reconnect ---
  process.kill(queuePid, "SIGUSR1");
  await waitFor(async () => (await sessionInfo("queue-sess"))?.connected === false, { label: "queue-sess offline" });
  r = await req("POST", "/sessions/queue-sess/message", { message: "queued back", queue: true });
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.equal(r.json.queued, true);
  process.kill(queuePid, "SIGUSR2");
  await waitFor(async () => {
    const st = await req("GET", "/sessions/queue-sess/state");
    return st.json?.state?.lastPrompt === "queued back";
  }, { label: "queued message delivered on reconnect" });
  pass("queue for offline spoke delivers on reconnect");

  // --- 19. Session statuses ---
  assert.equal((await sessionInfo("basic-sess")).status, "connected");
  assert.equal((await sessionInfo(DISK_ID)).status, "disk");
  const stBatch = await req("GET", `/sessions/status?ids=basic-sess,${DISK_ID}`);
  assert.equal(stBatch.json.sessions.map((s) => s.status).join(","), "connected,disk");
  assert.ok(stBatch.json.sessions.every((s) => typeof s.queuedMessages === "number"));
  pass("session status: connected / disconnected / dead / disk, consistent in batch");

  // A spoke without a pid: liveness unknown — status unknown, resume refused.
  const noPid = await connectSpoke({ sessionId: "no-pid", pid: null });
  await waitFor(async () => (await sessionInfo("no-pid"))?.connected === true, { label: "no-pid connected" });
  noPid.close();
  await waitFor(async () => (await sessionInfo("no-pid"))?.connected === false, { label: "no-pid disconnected" });
  assert.equal((await sessionInfo("no-pid")).status, "unknown");
  r = await req("POST", "/sessions/no-pid/resume", { workdir: TMP });
  assert.equal(r.status, 400, JSON.stringify(r));
  assert.match(r.json.error, /no pid reported/);
  pass("pid-less spoke: status unknown and resume refused");

  // --- 20. Double resume race: the second request is rejected (in-flight reservation) ---
  const [d1, d2] = await Promise.all([
    req("POST", "/sessions/resume-new/resume", { workdir: `${TMP}/work2` }),
    req("POST", "/sessions/resume-new/resume", { workdir: `${TMP}/work2` }),
  ]);
  const okRes = [d1, d2].find((x) => x.status === 200);
  const badRes = [d1, d2].find((x) => x.status === 400);
  assert.ok(okRes && badRes, `double resume: expected one 200 and one 400, got ${d1.status}/${d2.status}`);
  // Strictly "already in progress": the reservation holds until the process exits,
  // so the loser must get exactly it (not a weaker refusal).
  assert.match(badRes.json.error, /already in progress/);
  const winnerPid = okRes.json.pid;
  pass("double resume race: second request rejected (no second writer on one .jsonl)");

  // /stop kills an in-flight respawn, before registration too.
  r = await req("POST", "/sessions/resume-new/stop");
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.equal(r.json.stopped, true);
  await waitFor(async () => {
    try { process.kill(winnerPid, 0); return false; } catch { return true; }
  }, { label: "in-flight resume stopped" });
  await sleep(100); // let the hub exit handler run (drop the reservation)
  pass("stop kills an in-flight respawn before registration");

  // The reservation is released after the process exits: resume works again.
  r = await req("POST", "/sessions/resume-new/resume", { workdir: `${TMP}/work2` });
  assert.equal(r.status, 200, JSON.stringify(r));
  assert.equal(r.json.resumedFrom, "resume-new");
  pass("resume reservation released after process exit");

  // --- 20b. Spawn contract: bare a-pi from PATH, env contract, args, resume ---
  const CONTRACT_BASE = `http://127.0.0.1:${CONTRACT_PORT}`;
  const creq = async (method, path, body) => {
    const res = await fetch(CONTRACT_BASE + path, {
      method,
      headers: { "content-type": "application/json", Authorization: `Bearer ${API_TOKEN}` },
      body: body !== undefined ? JSON.stringify(body) : undefined,
    });
    const text = await res.text();
    let json = null;
    try { json = JSON.parse(text); } catch {}
    return { status: res.status, json, text };
  };
  const readSnaps = (file) => {
    try { return fs.readFileSync(file, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)); }
    catch { return []; }
  };

  // Fixture for the resume leg of the contract.
  const CRES_DIR = `${TMP}/contract-sessions/--contract--`;
  fs.mkdirSync(CRES_DIR, { recursive: true });
  const CRES_FILE = `${CRES_DIR}/2026-01-01T00-00-00-000Z_contract-resume.jsonl`;
  fs.writeFileSync(CRES_FILE, [
    JSON.stringify({ type: "session", id: "contract-resume", cwd: TMP, timestamp: "2026-01-01T00:00:00.000Z" }),
    JSON.stringify({ type: "message", id: "m1", message: { role: "user", content: [{ type: "text", text: "contract fixture" }] } }),
  ].join("\n") + "\n");

  let contractRes = await creq("POST", "/sessions", { name: "contract-fresh", workdir: TMP, model: "prov/contract", system_prompt: "CONTRACT-SYS" });
  assert.equal(contractRes.status, 200, JSON.stringify(contractRes));
  assert.equal(contractRes.json.ok, true);
  await waitFor(() => readSnaps(`${TMP}/contract.jsonl`).length >= 1, { label: "contract recorder ran" });
  const freshSnap = readSnaps(`${TMP}/contract.jsonl`)[0];
  assert.equal(freshSnap.execPath, `${TMP}/fakebin/a-pi`,
    `hub must spawn bare a-pi resolved from PATH, got: ${freshSnap.execPath}`);
  assert.deepEqual(freshSnap.argv, [
    "--mode", "rpc",
    "--append-system-prompt", "CONTRACT-SYS",
    "--model", "prov/contract",
    "--name", "contract-fresh",
  ]);
  pass("hub spawns bare a-pi from PATH (no launcher, no overrides)");

  // Selective MCP: the child runs with a hub-owned agent profile whose mcp.json
  // exposes exactly the a-pi-hub server — foreign user servers never connect.
  assert.ok(freshSnap.env.PI_CODING_AGENT_DIR, "the child must run under the hub-owned agent profile");
  assert.equal(freshSnap.profile.error, undefined, `profile must be readable: ${freshSnap.profile.error}`);
  assert.deepEqual(Object.keys(freshSnap.profile.mcp.mcpServers), ["a-pi-hub"],
    `hub-created processes must see only the a-pi-hub MCP server, got: ${Object.keys(freshSnap.profile.mcp.mcpServers).join(",")}`);
  const hubServer = freshSnap.profile.mcp.mcpServers["a-pi-hub"];
  assert.ok(/mcp\.mjs$/.test(hubServer.args?.[0] || ""), `a-pi-hub must run mcp.mjs, got: ${JSON.stringify(hubServer)}`);
  assert.equal(hubServer.exposure, "direct", "hub tools must be declared to the model (exposure: direct)");
  for (const entry of ["models.json", "decoy.txt"]) {
    assert.ok(freshSnap.profile.entries.includes(entry), `the profile must mirror the user's agent dir (${entry})`);
  }
  assert.ok(!freshSnap.argv.includes("--no-mcp"), "default spawn posture keeps MCP on (only the a-pi-hub server)");
  assert.ok(!("A_PI_HUB_PARENT_ID" in freshSnap.env), "a spawn without a caller has no parent id");
  pass("selective MCP: hub-created processes get only the a-pi-hub server (profile mirrors the user's config)");

  assert.equal(freshSnap.env.A_PI_HUB_URL, `ws://127.0.0.1:${CONTRACT_PORT}/spoke`);
  assert.match(freshSnap.env.A_PI_HUB_TOKEN, /^[0-9a-f]{32}$/);
  assert.ok(freshSnap.env.A_PI_HUB_TOKEN !== API_TOKEN && freshSnap.env.A_PI_HUB_TOKEN !== SPOKE_TOKEN,
    "A_PI_HUB_TOKEN must be the per-process registration token, not a hub secret");
  assert.equal(freshSnap.env.A_PI_SPOKE_NAME, "contract-fresh");
  for (const k of ["A_PI_HUB_API_TOKEN", "A_PI_HUB_SPOKE_TOKEN", "PIHUB_URL", "PI_SPOKE_TOKEN", "PI_SPOKE_NAME"]) {
    assert.ok(!(k in freshSnap.env), `${k} must not reach the spawned a-pi (secrets scrubbed, stale legacy names replaced by the contract)`);
  }
  pass("spawn env contract: A_PI_HUB_URL/A_PI_HUB_TOKEN/A_PI_SPOKE_NAME only; secrets and stale legacy vars scrubbed");

  contractRes = await creq("POST", "/sessions", { resume: "contract-resume", workdir: TMP });
  assert.equal(contractRes.status, 200, JSON.stringify(contractRes));
  assert.equal(contractRes.json.resumed, true);
  assert.equal(contractRes.json.resumedFrom, "contract-resume");
  assert.equal(contractRes.json.sessionFile, CRES_FILE);
  await waitFor(() => readSnaps(`${TMP}/contract.jsonl`).length >= 2, { label: "contract resume recorder ran" });
  const resumedSnap = readSnaps(`${TMP}/contract.jsonl`)[1];
  assert.notEqual(resumedSnap.env.A_PI_HUB_TOKEN, freshSnap.env.A_PI_HUB_TOKEN,
    "each spawn must get a fresh registration token");
  assert.deepEqual(resumedSnap.argv, ["--mode", "rpc", "--session", CRES_FILE]);
  assert.ok(resumedSnap.profile && resumedSnap.profile.mcp && Object.keys(resumedSnap.profile.mcp.mcpServers).length === 1,
    "a resumed spawn gets the same selective MCP profile");
  assert.ok(!("A_PI_SPOKE_NAME" in resumedSnap.env), "resume without a name must not pass A_PI_SPOKE_NAME (stale hub env scrubbed)");
  pass("resume spawn passes a deterministic --session <file>; spawn args unchanged");

  // --- 20c. A_PI_BIN wins: the deprecated A_PI_SPOKE_BIN override is ignored ---
  const c2res = await fetch(`http://127.0.0.1:${CONTRACT2_PORT}/sessions`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ name: "contract-alt", workdir: TMP }),
  });
  const c2body = await c2res.text();
  assert.equal(c2res.status, 200, c2body);
  await waitFor(() => readSnaps(`${TMP}/contract2.jsonl`).length >= 1, { label: "A_PI_BIN recorder ran" });
  const altSnap = readSnaps(`${TMP}/contract2.jsonl`)[0];
  assert.equal(altSnap.execPath, `${TMP}/recorder-alt`, `A_PI_BIN must be the spawn target, got: ${altSnap.execPath}`);
  assert.ok(!fs.existsSync(`${TMP}/decoy-ran`), "deprecated A_PI_SPOKE_BIN must be ignored when A_PI_BIN is set");
  assert.deepEqual(altSnap.argv, ["--mode", "rpc", "--no-mcp", "--name", "contract-alt"],
    "A_PI_HUB_SPAWN_MCP=off keeps the pre-MCP-layer spawn contract");
  assert.ok(!("PI_CODING_AGENT_DIR" in altSnap.env) || altSnap.env.PI_CODING_AGENT_DIR === `${TMP}/agent-src`,
    "A_PI_HUB_SPAWN_MCP=off must not install an agent profile");
  pass("A_PI_BIN overrides the spawn target; deprecated A_PI_SPOKE_BIN ignored when A_PI_BIN is set");

  // --- 20d. A_PI_HUB_SPAWN_MCP=all: the user's own config, no profile, no --no-mcp ---
  const c3res = await fetch(`http://127.0.0.1:${CONTRACT3_PORT}/sessions`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ name: "contract-all", workdir: TMP }),
  });
  const c3body = await c3res.text();
  assert.equal(c3res.status, 200, c3body);
  await waitFor(() => readSnaps(`${TMP}/contract3.jsonl`).length >= 1, { label: "all-mode recorder ran" });
  const allSnap = readSnaps(`${TMP}/contract3.jsonl`)[0];
  assert.deepEqual(allSnap.argv, ["--mode", "rpc", "--name", "contract-all"],
    "A_PI_HUB_SPAWN_MCP=all must not pass --no-mcp and must not install a profile");
  assert.equal(allSnap.env.PI_CODING_AGENT_DIR, `${TMP}/agent-src`,
    "A_PI_HUB_SPAWN_MCP=all keeps the user's own agent dir");
  assert.ok(allSnap.profile && allSnap.profile.mcp &&
    Object.keys(allSnap.profile.mcp.mcpServers).includes("figma"),
  "A_PI_HUB_SPAWN_MCP=all: the child sees the user's own mcp.json unchanged");
  pass("A_PI_HUB_SPAWN_MCP=all keeps the user's own mcp.json (no profile, no --no-mcp)");

  // --- 20f. auto-name: a fresh spawn with a prompt and no name is named after it ---
  contractRes = await creq("POST", "/sessions", { workdir: TMP, prompt: "Auto Name Line\nsecond line" });
  assert.equal(contractRes.status, 200, JSON.stringify(contractRes));
  await waitFor(() => readSnaps(`${TMP}/contract.jsonl`).length >= 3, { label: "auto-name recorder ran" });
  const autoSnap = readSnaps(`${TMP}/contract.jsonl`)[2];
  const nameIdx = autoSnap.argv.indexOf("--name");
  assert.ok(nameIdx >= 0, "auto-name must pass --name, argv: " + JSON.stringify(autoSnap.argv));
  assert.equal(autoSnap.argv[nameIdx + 1], "Auto Name Line", "the name comes from the prompt's first line");
  assert.equal(autoSnap.env.A_PI_SPOKE_NAME, "Auto Name Line");
  pass("session_spawn without a name gets an auto-name from the prompt's first line");

  // --- 20e. fail-closed: an unbuildable profile falls back to --no-mcp ---
  const c4res = await fetch(`http://127.0.0.1:${CONTRACT4_PORT}/sessions`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ name: "contract-noprofile", workdir: TMP }),
  });
  const c4body = await c4res.text();
  assert.equal(c4res.status, 200, c4body);
  await waitFor(() => readSnaps(`${TMP}/contract4.jsonl`).length >= 1, { label: "fail-closed recorder ran" });
  const closedSnap = readSnaps(`${TMP}/contract4.jsonl`)[0];
  assert.ok(closedSnap.argv.includes("--no-mcp"),
    "a profile that cannot be built must fall back to --no-mcp (fail closed), got: " + JSON.stringify(closedSnap.argv));
  assert.equal(closedSnap.env.PI_CODING_AGENT_DIR, `${TMP}/agent-src`,
    "the fail-closed spawn must not install a partial agent profile");
  pass("unbuildable agent profile falls back to --no-mcp (fail closed)");

  // --- 21. MCP vocabulary: resume + queue exposed end-to-end ---
  const mcp = mcpSession();
  await mcp.handshake();
  const tools = await mcp.request("tools/list", {});
  const names = tools.result.tools.map((t) => t.name);
  assert.ok(names.includes("session_resume"), "tools/list must expose session_resume");
  const sendTool = tools.result.tools.find((t) => t.name === "session_send");
  const followTool = tools.result.tools.find((t) => t.name === "session_follow_up");
  assert.equal(sendTool.inputSchema.properties.queue?.type, "boolean", "session_send must expose queue");
  assert.equal(followTool.inputSchema.properties.queue?.type, "boolean", "session_follow_up must expose queue");
  const spawnTool = tools.result.tools.find((t) => t.name === "session_spawn");
  assert.ok(spawnTool.inputSchema.properties.resume && spawnTool.inputSchema.properties.resume_flags,
    "session_spawn must expose resume/resume_flags");
  let m = await mcp.call("session_send", { id: DISK_ID, message: "mcp queued", queue: true });
  assert.deepEqual(m, { ok: true, queued: true, queueLength: 1 });
  m = await mcp.call("session_follow_up", { id: DISK_ID, message: "mcp follow", queue: true });
  assert.deepEqual(m, { ok: true, queued: true, queueLength: 2 });
  m = await mcp.call("session_send", { id: DISK_ID, message: "mcp plain" });
  assert.equal(m.ok, false);
  assert.match(m.error, /not connected/);
  m = await mcp.call("session_resume", { id: "ghost-mcp-id" });
  assert.deepEqual(m, { ok: false, error: "no such session" });
  m = await mcp.call("sessions_status", { ids: [DISK_ID] });
  assert.equal(m.sessions[0].status, "disk");
  assert.equal(m.sessions[0].queuedMessages, 2);
  mcp.close();
  pass("MCP tools expose session_resume/queue and route to the hub");

  // --- 21b. MCP layer: the exact tool dictionary ---
  {
    const mcp = mcpSession();
    await mcp.handshake();
    const tools = await mcp.request("tools/list", {});
    const names = tools.result.tools.map((t) => t.name).sort();
    assert.deepEqual(names, [
      "hub_status", "session_abort", "session_compact", "session_events", "session_follow_up",
      "session_messages", "session_notify", "session_resume", "session_send", "session_set_name",
      "session_spawn", "session_state", "session_steer", "session_stop", "session_wait",
      "sessions_list", "sessions_search", "sessions_status",
    ], `unexpected MCP dictionary: ${names.join(",")}`);
    const notifyTool = tools.result.tools.find((t) => t.name === "session_notify");
    assert.deepEqual(notifyTool.inputSchema.required, ["message"],
      "session_notify must not require an id (parent routing by default)");
    const waitTool = tools.result.tools.find((t) => t.name === "session_wait");
    assert.deepEqual(waitTool.inputSchema.properties.wait.enum, ["turn_done", "event", "session_up", "session_dead"]);
    mcp.close();
    pass("MCP dictionary is exactly the documented tool set (notify without id, wait conditions)");
  }

  // --- 21c. hub_status + sessions_search through the MCP layer ---
  {
    const mcp = mcpSession();
    await mcp.handshake();
    let m = await mcp.call("hub_status", {});
    assert.equal(m.ok, true, JSON.stringify(m));
    assert.equal(m.service, "a-pi-hub");
    assert.ok(m.sessions && typeof m.sessions.total === "number", "hub_status must count sessions");
    assert.ok(m.queues && typeof m.queues.items === "number", "hub_status must count queue items");
    assert.ok(m.notifications && typeof m.notifications.unread === "number", "hub_status must count notifications");
    m = await mcp.call("sessions_search", { text: "hello disk" });
    assert.equal(m.ok, true, JSON.stringify(m));
    assert.ok(m.matches.some((x) => x.id === DISK_ID), "sessions_search must find disk transcript text");
    m = await mcp.call("sessions_search", { name: "disk-sess" });
    assert.ok(m.matches.some((x) => x.id === DISK_ID), "sessions_search must match by name/id");
    m = await mcp.call("sessions_search", { name: "disk-sess", until: "2000-01-01" });
    assert.equal(m.matches.length, 0, "date bounds must filter by last activity");
    m = await mcp.call("sessions_search", { name: "disk-sess", since: "2000-01-01" });
    assert.ok(m.matches.some((x) => x.id === DISK_ID), "since must keep recent sessions");
    // 10-digit epoch seconds are seconds (not ms); 13-digit values are ms —
    // for JSON strings and numbers alike.
    const secAgo = String(Math.floor(Date.now() / 1000) - 86400);
    m = await mcp.call("sessions_search", { name: "disk-sess", since: secAgo });
    assert.ok(m.matches.some((x) => x.id === DISK_ID), "10-digit epoch seconds must be read as seconds");
    m = await mcp.call("sessions_search", { name: "disk-sess", until: secAgo });
    assert.equal(m.matches.length, 0, "10-digit until must filter out fresh sessions");
    const numRes = await req("POST", "/sessions/search", { name: "disk-sess", since: Number(secAgo) });
    assert.ok((numRes.json.matches || []).some((x) => x.id === DISK_ID),
      "numeric epoch seconds must parse exactly like the string form");
    const badRes = await req("POST", "/sessions/search", { name: "disk-sess", since: 12345678901 });
    assert.equal(badRes.status, 400, "an 11-digit number must be an honest 400, not a silent ms read");
    const fracRes = await req("POST", "/sessions/search", { name: "disk-sess", since: 0.5 });
    assert.equal(fracRes.status, 400, "fractional input must be an honest 400, not a Date.parse accident");
    // custom_message entries (notify deliveries land as these) are projected
    // with their text and participate in search.
    fs.writeFileSync(`${TMP}/sessions/--test-disk--/2026-01-01T00-00-00-000Z_disk-notify.jsonl`, [
      JSON.stringify({ type: "session", id: "disk-notify", cwd: TMP, timestamp: "2026-01-01T00:00:00.000Z" }),
      JSON.stringify({ type: "custom_message", id: "c1", customType: "pi-spoke", content: "[notify] from a to b: hidden gem text" }),
    ].join("\n") + "\n");
    m = await mcp.call("session_messages", { id: "disk-notify" });
    assert.ok((m.entries || []).some((e) => e.type === "custom_message" && e.role === "custom" &&
      (e.text || "").includes("hidden gem text")),
    "custom_message entries must be projected with their text (notify is visible in the transcript)");
    m = await mcp.call("sessions_search", { text: "hidden gem" });
    assert.ok(m.matches.some((x) => x.id === "disk-notify"), "notify records must be searchable");
    mcp.close();
    pass("hub_status and sessions_search work end-to-end through MCP");
  }

  // --- 21d. session_notify: parent routing, gentle delivery, the feed ---
  let parentToken = null;
  let childToken = null;
  {
    let r = await req("POST", "/sessions", { workdir: `${TMP}/work`, name: "notify-parent" });
    assert.equal(r.status, 200, JSON.stringify(r));
    await waitFor(async () => (await sessionInfo("notify-parent"))?.connected === true, { label: "notify-parent registered" });
    parentToken = (await req("GET", "/sessions/notify-parent/state")).json.state.token;
    assert.ok(parentToken, "the fake spoke exposes its binding token for the test");
    // The child spawn carries the caller's binding token: the hub records the hierarchy.
    r = await req("POST", "/sessions", { workdir: `${TMP}/work`, name: "notify-child", from_token: parentToken });
    assert.equal(r.status, 200, JSON.stringify(r));
    await waitFor(async () => (await sessionInfo("notify-child"))?.connected === true, { label: "notify-child registered" });
    assert.equal((await sessionInfo("notify-child")).parentId, "notify-parent", "the hub must record who spawned whom");
    childToken = (await req("GET", "/sessions/notify-child/state")).json.state.token;

    // Notify WITHOUT an id: routed to the parent — the agent never needs an id.
    r = await req("POST", "/notify", { from_token: childToken, message: "child done" });
    assert.equal(r.status, 200, JSON.stringify(r));
    assert.deepEqual({ from: r.json.from, to: r.json.to, delivered: r.json.delivered },
      { from: "notify-child", to: "notify-parent", delivered: "live" });
    // Gentle delivery: a marked follow_up on the parent's spoke (never a prompt/turn).
    await waitFor(async () => {
      const st = await req("GET", "/sessions/notify-parent/state");
      return String(st.json?.state?.lastFollowUp || "").includes("[notify]") &&
        String(st.json.state.lastFollowUp).includes("child done");
    }, { label: "notify delivered as a [notify] follow_up" });
    // The feed (web console panel): records + unread counter + read marking.
    r = await req("GET", "/notifications");
    const rec = r.json.notifications.find((n) => n.message === "child done");
    assert.ok(rec, "the notification feed must record the message");
    assert.equal(rec.from, "notify-child");
    assert.equal(rec.to, "notify-parent");
    assert.ok(r.json.unread >= 1, "unread counter must count it");
    r = await req("POST", "/notifications/read", { all: true });
    assert.equal(r.json.unread, 0, "reading the feed clears the counter");
    // limit=0 means "count only" — never the whole feed.
    r = await req("GET", "/notifications?limit=0");
    assert.equal(r.json.notifications.length, 0, "limit=0 must return no records");
    assert.ok(r.json.count >= 1, "limit=0 still reports the count");
    // Unknown caller without a parent: honest error, not a silent drop.
    r = await req("POST", "/notify", { from_token: "no-such-token", message: "x" });
    assert.equal(r.status, 400, JSON.stringify(r));
    assert.match(r.json.error, /no parent/);
    // parent_hint fallback (a hub that lost the hierarchy) still routes.
    r = await req("POST", "/notify", { from_token: "no-such-token", parent_hint: "notify-parent", message: "hint routed" });
    assert.equal(r.json.to, "notify-parent");
    pass("session_notify: parent routing by binding token, [notify] follow_up, feed + unread counter");
  }

  // --- 21e. session_notify: queued by default, delivered on reconnect ---
  {
    const s = await connectSpoke({ sessionId: "notify-queued", name: "notify-queued" });
    await waitFor(async () => (await sessionInfo("notify-queued"))?.connected === true, { label: "notify-queued connected" });
    s.close();
    await waitFor(async () => (await sessionInfo("notify-queued"))?.connected !== true, { label: "notify-queued offline" });
    const r = await req("POST", "/notify", { id: "notify-queued", message: "late note" });
    assert.equal(r.status, 200, JSON.stringify(r));
    assert.equal(r.json.delivered, "queued", "a session with no live spoke gets the notification queued");
    assert.equal(r.json.queueLength, 1);
    // Reconnect: the queue drains and the marked follow_up arrives.
    const s2 = await connectSpoke({ sessionId: "notify-queued", name: "notify-queued" });
    await waitFor(() => s2.received.some((x) => x.action === "follow_up" &&
      String(x.params.message || "").includes("[notify]") && String(x.params.message).includes("late note")),
    { label: "queued notify delivered on reconnect" });
    s2.close();
    pass("session_notify: queued by default, delivered through the queue on reconnect");
  }

  // --- 21f. session_wait: conditions over the hub, no client polling ---
  {
    // turn_done is immediate for an idle live session
    let w = await req("POST", "/wait", { wait: "turn_done", id: "notify-parent", timeout: 5 });
    assert.equal(w.json.satisfied, true, JSON.stringify(w.json));
    assert.ok(w.json.waitedMs < 1000, "an already-satisfied condition must not burn the timeout");
    // an impossible condition fails fast instead of burning the timeout
    w = await req("POST", "/wait", { wait: "turn_done", id: DISK_ID, timeout: 30 });
    assert.equal(w.status, 400, JSON.stringify(w.json));
    assert.match(w.json.error, /requires a session with a running process/);
    // a registered session whose process is dead can never stream again either
    const corpse = await connectSpoke({ sessionId: "wait-corpse", name: "wait-corpse", pid: 2147483647 });
    await waitFor(async () => (await sessionInfo("wait-corpse"))?.connected === true, { label: "wait-corpse connected" });
    corpse.close();
    await waitFor(async () => (await sessionInfo("wait-corpse"))?.status === "dead", { label: "wait-corpse dead" });
    w = await req("POST", "/wait", { wait: "turn_done", id: "wait-corpse", timeout: 30 });
    assert.equal(w.status, 400, JSON.stringify(w.json));
    // dying MID-wait resolves honestly instead of burning the timeout
    const dying = await connectSpoke({ sessionId: "wait-dying", name: "wait-dying", pid: 2147483647, state: { idle: false, model: "test/model" } });
    await waitFor(async () => (await sessionInfo("wait-dying"))?.connected === true, { label: "wait-dying connected" });
    const startedAt = Date.now();
    const midWait = req("POST", "/wait", { wait: "turn_done", id: "wait-dying", timeout: 30 });
    await sleep(100);
    dying.close();
    w = await midWait;
    assert.equal(w.status, 409, JSON.stringify(w.json));
    assert.match(w.json.error, /stopped while waiting/);
    assert.ok(Date.now() - startedAt < 5000, "a mid-wait death must resolve fast, not after the timeout");

    // a busy session: the timeout says so honestly
    const busy = await connectSpoke({ sessionId: "wait-busy", name: "wait-busy", state: { idle: false, model: "test/model" } });
    await waitFor(async () => (await sessionInfo("wait-busy"))?.connected === true, { label: "wait-busy connected" });
    w = await req("POST", "/wait", { wait: "turn_done", id: "wait-busy", timeout: 1 });
    assert.equal(w.json.satisfied, false, JSON.stringify(w.json));
    assert.equal(w.json.timedOut, true);
    // the turn finishes (a state update from the spoke) -> a new wait succeeds
    busy.ws.send(JSON.stringify({ kind: "state", state: { idle: true, model: "test/model" } }));
    w = await req("POST", "/wait", { wait: "turn_done", id: "wait-busy", timeout: 5 });
    assert.equal(w.json.satisfied, true, JSON.stringify(w.json));

    // event: woken by the matching event, not by polling
    const evWait = req("POST", "/wait", { wait: "event", id: "wait-busy", event: "test_event", timeout: 5 });
    await sleep(100);
    const er = await req("POST", "/sessions/wait-busy/emit_event", {});
    assert.equal(er.json.ok, true, JSON.stringify(er.json));
    w = await evWait;
    assert.equal(w.json.satisfied, true, JSON.stringify(w.json));
    busy.close();

    // session_up / session_dead around a spawn and a stop
    const upWait = req("POST", "/wait", { wait: "session_up", session: "wait-target", timeout: 10 });
    const sr = await req("POST", "/sessions", { workdir: `${TMP}/work`, name: "wait-target" });
    assert.equal(sr.status, 200, JSON.stringify(sr));
    w = await upWait;
    assert.equal(w.json.satisfied, true, JSON.stringify(w.json));
    const deadWait = req("POST", "/wait", { wait: "session_dead", session: "wait-target", timeout: 10 });
    const stopRes = await req("POST", "/sessions/wait-target/stop");
    assert.equal(stopRes.json.stopped, true, JSON.stringify(stopRes.json));
    w = await deadWait;
    assert.equal(w.json.satisfied, true, JSON.stringify(w.json));
    pass("session_wait: turn_done/event/session_up/session_dead without client polling");
  }

  // --- 21g. MCP session_notify: the caller identity comes from the env ---
  {
    // A hub-spawned agent's MCP server: binding token + parent hint in env,
    // hub coordinates set (so the token is identity, never an API bearer).
    const mcp = mcpSession({
      A_PI_HUB_URL: "ws://127.0.0.1:9/spoke",
      A_PI_HUB_TOKEN: childToken,
      A_PI_HUB_PARENT_ID: "notify-parent",
    });
    await mcp.handshake();
    const m = await mcp.call("session_notify", { message: "via mcp" });
    assert.equal(m.ok, true, JSON.stringify(m));
    assert.equal(m.to, "notify-parent", "session_notify without an id must reach the parent");
    assert.equal(m.from, "notify-child");
    mcp.close();
    const mcp2 = mcpSession();
    await mcp2.handshake();
    const w = await mcp2.call("session_wait", { wait: "session_up", session: "notify-child", timeout: 5 });
    assert.equal(w.satisfied, true, JSON.stringify(w));
    mcp2.close();
    pass("MCP session_notify routes to the parent from the binding token; session_wait works through MCP");
  }

  // --- 21h. A3: a hub restart does not kill agents (orphans + auto-resume) ---
  {
    // fixture history for the orphan that must come back through resume
    const oDir = `${TMP}/orphan-sessions/--test-orphan--`;
    fs.mkdirSync(oDir, { recursive: true });
    fs.writeFileSync(`${oDir}/2026-01-01T00-00-00-000Z_orphan-resume.jsonl`, [
      JSON.stringify({ type: "session", id: "orphan-resume", cwd: TMP, timestamp: "2026-01-01T00:00:00.000Z" }),
      JSON.stringify({ type: "message", id: "m1", message: { role: "user", content: [{ type: "text", text: "orphan work" }] } }),
    ].join("\n") + "\n");

    const OBASE = `http://127.0.0.1:${ORPHAN_PORT}`;
    const oreq = async (method, path, body) => {
      const res = await fetch(OBASE + path, {
        method,
        headers: { "content-type": "application/json" },
        body: body !== undefined ? JSON.stringify(body) : undefined,
      });
      const text = await res.text();
      let json = null;
      try { json = JSON.parse(text); } catch {}
      return { status: res.status, json, text };
    };
    const oinfo = async (id) => (await oreq("GET", `/sessions/${encodeURIComponent(id)}`)).json;
    const alive = (pid) => { try { process.kill(pid, 0); return true; } catch (e) { return e?.code === "EPERM"; } };

    const r1 = await oreq("POST", "/sessions", { workdir: `${TMP}/work`, name: "orphan-keep" });
    assert.equal(r1.status, 200, JSON.stringify(r1));
    const p1 = r1.json.pid;
    const r2 = await oreq("POST", "/sessions", { workdir: `${TMP}/work`, name: "orphan-resume" });
    assert.equal(r2.status, 200, JSON.stringify(r2));
    const p2 = r2.json.pid;
    await waitFor(async () => (await oinfo("orphan-keep"))?.connected === true, { label: "orphan-keep connected" });
    await waitFor(async () => (await oinfo("orphan-resume"))?.connected === true, { label: "orphan-resume connected" });
    fs.appendFileSync(`${TMP}/orphan-pids`, `${p1}\n${p2}\n`);

    // restart: SIGTERM the hub — its children must survive (default orphans=keep)
    process.kill(ORPHAN_PID, "SIGTERM");
    await waitFor(() => !alive(ORPHAN_PID), { label: "orphan hub exited" });
    assert.ok(alive(p1), "orphan-keep must survive the hub shutdown");
    assert.ok(alive(p2), "orphan-resume must survive the hub shutdown");
    // one of them dies during the downtime
    process.kill(p2, "SIGKILL");
    await waitFor(() => !alive(p2), { label: "p2 dead" });

    // the next hub on the same port/state: adopt the reconnecting orphan,
    // auto-resume the dead one
    const startOrphanHub = () => {
      const log = fs.openSync(`${TMP}/hub-orphan${startOrphanHub.n++}.log`, "a");
      const hub = spawn("node", [`${HUB_DIR}/hub.mjs`, "--port", String(ORPHAN_PORT)], {
        env: {
          ...process.env,
          A_PI_SPOKE_BIN: FAKE_SPOKE,
          PI_CODING_AGENT_DIR: `${TMP}/agent-src`,
          PI_SESSIONS_DIR: `${TMP}/orphan-sessions`,
          A_PI_HUB_STATE_FILE: `${TMP}/state-orphan.json`,
          A_PI_HUB_PORT: String(ORPHAN_PORT),
        },
        stdio: ["ignore", log, log],
      });
      fs.writeFileSync(`${TMP}/orphan-hub2.pid`, String(hub.pid));
      return hub;
    };
    startOrphanHub.n = 2;
    const hub2 = startOrphanHub();
    await waitFor(async () => {
      try { return (await fetch(`${OBASE}/health`)).ok; } catch { return false; }
    }, { label: "orphan hub 2 up", timeout: 15000 });

    // adoption: the orphan re-registers with its persisted token
    await waitFor(async () => {
      const s = await oinfo("orphan-keep");
      return s?.connected === true && s?.source === "hub-created" && s?.pid === p1;
    }, { label: "orphan-keep adopted after restart", timeout: 15000 });
    // auto-resume: the dead one is respawned through the existing resume path
    await waitFor(async () => {
      const s = await oinfo("orphan-resume");
      return s?.connected === true && s?.pid && s.pid !== p2;
    }, { label: "orphan-resume auto-resumed after restart", timeout: 15000 });

    // adoption is not open registration: a random token is still rejected
    const rogue = await connectSpoke({ sessionId: "orphan-rogue", name: "orphan-rogue", token: "f".repeat(32), port: ORPHAN_PORT });
    await waitFor(() => rogue.errors.length > 0, { label: "rogue rejected" });
    assert.equal(rogue.lastError, "unknown token");
    rogue.close();

    // credential hygiene: the state file is private and no token reaches logs
    assert.equal(fs.statSync(`${TMP}/state-orphan.json`).mode & 0o777, 0o600, "the spawn state file must be 0600");
    const stateRecs = JSON.parse(fs.readFileSync(`${TMP}/state-orphan.json`, "utf8")).records || [];
    assert.ok(stateRecs.length >= 2, "both orphans are recorded");
    const hubLogs = fs.readdirSync(TMP).filter((f) => f.startsWith("hub-orphan"))
      .map((f) => fs.readFileSync(`${TMP}/${f}`, "utf8")).join("\n");
    for (const rec of stateRecs) {
      assert.ok(!hubLogs.includes(rec.token), "registration tokens must never reach hub logs");
    }

    // a recorded token is bound to its session id: a takeover of a different id
    // after a restart is rejected like an unknown token (F1 hardening), while
    // its own recorded id adopts fine. The synthetic record (no real process,
    // live pid so auto-resume skips it) makes the check deterministic.
    process.kill(hub2.pid, "SIGTERM");
    await waitFor(() => !alive(hub2.pid), { label: "orphan hub 2 exited" });
    const statePath = `${TMP}/state-orphan.json`;
    const st2 = JSON.parse(fs.readFileSync(statePath, "utf8"));
    const fakeTok = "b".repeat(32);
    st2.records.push({ token: fakeTok, pid: process.pid, sessionId: "victim-keep", parentSessionId: null,
      workdir: TMP, model: null, name: null, sessionFile: null, profile: null, startedAt: Date.now() });
    fs.writeFileSync(statePath, JSON.stringify(st2, null, 2), { mode: 0o600 });
    const hub3 = startOrphanHub();
    await waitFor(async () => {
      try { return (await fetch(`${OBASE}/health`)).ok; } catch { return false; }
    }, { label: "orphan hub 3 up", timeout: 15000 });
    await waitFor(async () => {
      const s = await oinfo("orphan-keep");
      return s?.connected === true && s?.pid === p1;
    }, { label: "orphan-keep adopted again", timeout: 15000 });
    const hijack = await connectSpoke({ sessionId: "hijack-target", name: "hijack", token: fakeTok, port: ORPHAN_PORT });
    await waitFor(() => hijack.errors.length > 0, { label: "hijack rejected" });
    assert.equal(hijack.lastError, "unknown token");
    hijack.close();
    const victim = await connectSpoke({ sessionId: "victim-keep", name: "victim-keep", token: fakeTok, port: ORPHAN_PORT });
    await waitFor(async () => (await oinfo("victim-keep"))?.connected === true, { label: "recorded id adopts" });
    victim.close();

    // /stop works for adopted orphans too (recorded pid) and for the respawn —
    // and reaps the agent profile (nothing else would)
    const keepRec = (JSON.parse(fs.readFileSync(`${TMP}/state-orphan.json`, "utf8")).records || [])
      .find((r) => r.sessionId === "orphan-keep");
    assert.ok(keepRec && keepRec.profile, "the adopted orphan keeps its profile in the record");
    let s = await oreq("POST", "/sessions/orphan-keep/stop");
    assert.equal(s.json.stopped, true, JSON.stringify(s.json));
    await waitFor(() => !alive(p1), { label: "adopted orphan stopped" });
    assert.ok(!fs.existsSync(keepRec.profile), "a stopped orphan's agent profile must be reaped");
    s = await oreq("POST", "/sessions/orphan-resume/stop");
    assert.equal(s.json.stopped, true, JSON.stringify(s.json));

    process.kill(hub3.pid, "SIGTERM");
    await waitFor(() => !alive(hub3.pid), { label: "orphan hub 3 exited" });
    pass("hub restart keeps agents alive: orphans adopted, dead ones auto-resumed, tokens bound, /stop works");
  }

  // --- 21i. 401 bodies carry the token-file hint (UX C4) ---
  {
    let r = await strictReq("GET", "/sessions", undefined, { token: "wrong-token-hint", xff: "203.0.113.50" });
    assert.equal(r.status, 401);
    assert.match(r.json.error, /invalid token/);
    assert.match(r.json.error, /\.config\/a-pi-hub\/env/, "the 401 body must say where the token lives");
    r = await strictReq("GET", "/sessions", undefined, { xff: "203.0.113.50" });
    assert.equal(r.status, 401);
    assert.match(r.json.error, /authentication required/);
    assert.match(r.json.error, /\.config\/a-pi-hub\/env/);
    pass("401 bodies point at ~/.config/a-pi-hub/env (invalid token + authentication required)");
  }

  // --- 22. UI: full console + Ctrl+K command palette are served and wired ---
  const idx = await req("GET", "/");
  assert.equal(idx.status, 200, JSON.stringify(idx));
  assert.ok(idx.text.includes('id="palette-dialog"'), "index must contain the palette dialog");
  assert.ok(idx.text.includes('type="module" src="/ui/app.js'), "app.js must load as a module (palette-logic import)");
  for (const marker of ['id="act-abort"', 'id="act-compact"', 'id="act-rename"', 'id="act-resume"', 'id="chat-status"',
    'id="seg-running"', 'id="seg-history"', 'id="token-reset"', 'id="token-expiry"']) {
    assert.ok(idx.text.includes(marker), `index must contain ${marker}`);
  }
  const appJs = await req("GET", "/ui/app.js");
  assert.equal(appJs.status, 200);
  for (const marker of ["renderPalette", "openPalette", "runPaletteEntry",
    "onPaletteKey", "palette.stage", "postAction", "deliverMessage", "updateStatusChip", "resumeSession",
    "aria-activedescendant", "ArrowDown", "KeyK",
    "localStorage", "resetApiToken", "setSeg", "sessions/search",
    "mintApiToken", "updateTokenExpiry", "aPiHubTokenExpires", "auth/tokens"]) {
    assert.ok(appJs.text.includes(marker), `app.js must contain ${marker}`);
  }
  assert.ok(/ctrlKey/.test(appJs.text) && appJs.text.includes('"k"'), "app.js must bind the Ctrl+K palette");
  // app.js is the thin DOM layer over the pure logic module
  assert.ok(appJs.text.includes('from "./palette-logic.js"'), "app.js must import ui/palette-logic.js");
  assert.ok(appJs.text.includes("handlePaletteKey(palette") && appJs.text.includes("setPaletteQuery(palette"),
    "app.js must drive the palette through the pure state machine");
  // action panel buttons must really post their actions
  assert.match(appJs.text, /\$\("act-abort"\)\.addEventListener\("click",\s*\(\)\s*=>\s*postAction\("abort"\)\)/,
    "act-abort must call postAction(\"abort\")");
  assert.match(appJs.text, /\$\("act-compact"\)\.addEventListener\("click",\s*\(\)\s*=>\s*postAction\("compact"\)\)/,
    "act-compact must call postAction(\"compact\")");
  assert.match(appJs.text, /\$\("act-rename"\)\.addEventListener\("click", renameCurrent\)/,
    "act-rename must call renameCurrent");
  assert.match(appJs.text, /renameCurrent[\s\S]{0,800}?postAction\("set_name"/,
    "renameCurrent must post the set_name action");
  const logicJs = await req("GET", "/ui/palette-logic.js");
  assert.equal(logicJs.status, 200, "ui/palette-logic.js must be served");
  for (const marker of ["PALETTE_ACTIONS", "paletteFilter", "initialPaletteState", "setPaletteQuery",
    "buildRequest", "handlePaletteKey"]) {
    assert.ok(logicJs.text.includes(marker), `palette-logic.js must contain ${marker}`);
  }
  assert.equal(logicJs.text, fs.readFileSync(`${HUB_DIR}/ui/palette-logic.js`, "utf8"),
    "the served palette-logic.js must be the exact file the behavior tests exercise");
  const css = await req("GET", "/ui/styles.css");
  assert.equal(css.status, 200);
  assert.ok(css.text.includes("dialog.palette") && css.text.includes(".palette-item"), "styles must carry the palette");
  pass("UI serves the full console (action panel, status) and the Ctrl+K palette");

  // --- 23. UI palette logic: behavior (pure state machine, no DOM) ---
  const logic = await import(pathToFileURL(`${HUB_DIR}/ui/palette-logic.js`).href);
  const { PALETTE_ACTIONS, paletteFilter, initialPaletteState, setPaletteQuery, buildRequest, handlePaletteKey } = logic;
  const ctx = { sessionId: "sess-1" };
  const byName = (name) => PALETTE_ACTIONS.find((e) => e.name === name);

  // vocabulary + filtering
  for (const name of ["send message", "steer", "follow up", "abort", "compact context", "rename session",
    "resume session", "set model", "slash command"]) {
    assert.ok(byName(name), `palette vocabulary must include "${name}"`);
  }
  assert.equal(paletteFilter("").length, PALETTE_ACTIONS.length, "empty query lists the whole vocabulary");
  assert.equal(paletteFilter("  SEND  ")[0].name, "send message", "query is trimmed and case-insensitive");
  assert.equal(paletteFilter("sen")[0].name, "send message", "a name prefix outranks description matches");
  assert.deepEqual(paletteFilter("session").map((e) => e.name),
    ["session state", "session events", "session history", "rename session", "resume session",
      "pick session", "new session", "fork session", "steer", "compact context"],
    "ranking: name prefix > name substring > description; ties keep the vocabulary order");
  assert.deepEqual(paletteFilter("steer").map((e) => e.name), ["steer"], "exact name match");
  assert.ok(paletteFilter("transcript").some((e) => e.name === "session history"), "description matches count");
  assert.deepEqual(paletteFilter("zzz-nothing"), [], "no matches -> empty list");
  pass("palette logic: action vocabulary and filtering (pure, no DOM)");

  // key state machine: selection stage
  const fresh = initialPaletteState();
  assert.equal(fresh.sel, 0, "a fresh palette starts at the first entry");
  assert.equal(fresh.stage, null, "a fresh palette has no staged entry");
  r = handlePaletteKey(fresh, "ArrowDown", "", ctx);
  assert.equal(r.state.sel, 1, "ArrowDown moves the selection down");
  assert.equal(r.effect.type, "none", "arrows only move the selection");
  assert.equal(handlePaletteKey(r.state, "ArrowUp", "", ctx).state.sel, 0, "ArrowUp moves the selection up");
  assert.equal(handlePaletteKey(fresh, "ArrowUp", "", ctx).state.sel, PALETTE_ACTIONS.length - 1,
    "ArrowUp wraps to the last entry");
  r = handlePaletteKey(fresh, "Escape", "", ctx);
  assert.equal(r.effect.type, "close", "Escape closes the palette");
  assert.equal(handlePaletteKey({ ...fresh, sel: PALETTE_ACTIONS.length - 1 }, "ArrowDown", "", ctx).state.sel, 0,
    "ArrowDown wraps to the first entry");
  assert.equal(handlePaletteKey(fresh, "Tab", "", ctx).effect.type, "focus-input",
    "Tab keeps the focus on the input (focus trap)");
  assert.equal(handlePaletteKey(fresh, "q", "", ctx).effect.type, "none", "plain keys are ignored");

  // Enter: no-arg entries run at once, argument entries are staged
  r = handlePaletteKey(setPaletteQuery(initialPaletteState(), "abort"), "Enter", "", ctx);
  assert.equal(r.effect.type, "run", "Enter runs a no-arg entry");
  assert.equal(r.state.stage, null, "a no-arg run leaves no stage");
  assert.deepEqual(r.effect.command, { type: "postAction", id: "sess-1", action: "abort" },
    "the run carries the postAction request");
  r = handlePaletteKey(setPaletteQuery(initialPaletteState(), "rename session"), "Enter", "", ctx);
  assert.equal(r.effect.type, "stage", "Enter stages an entry that takes an argument");
  assert.equal(r.state.stage.name, "rename session", "the staged entry is remembered");
  const staged = r.state;

  // argument stage: Enter runs the STAGED entry with the typed argument
  assert.deepEqual(handlePaletteKey(staged, "Enter", "  New name  ", ctx), {
    state: { ...staged, stage: null },
    effect: { type: "run", command: { type: "postAction", id: "sess-1", action: "set_name", body: { name: "New name" } } },
  }, "Enter runs the staged entry with the trimmed argument");

  // regression: typing in the argument stage must not retarget the run
  const retargeted = setPaletteQuery(staged, "send message");
  assert.equal(retargeted.items.map((e) => e.name).join(","), staged.items.map((e) => e.name).join(","),
    "the argument stage must not refilter the list");
  assert.equal(handlePaletteKey(retargeted, "ArrowDown", "", ctx).effect.type, "none",
    "arrows are inert in the argument stage");
  r = handlePaletteKey(retargeted, "Enter", "send message", ctx);
  assert.deepEqual(r.effect.command, { type: "postAction", id: "sess-1", action: "set_name", body: { name: "send message" } },
    "Enter runs the staged entry even when the argument looks like another query");

  // argument required + Esc cancel
  r = handlePaletteKey(staged, "Enter", "   ", ctx);
  assert.equal(r.effect.type, "require-arg", "an empty argument is refused");
  assert.equal(r.state.stage.name, "rename session", "the stage survives the refusal");
  r = handlePaletteKey(staged, "Escape", "half-typed", ctx);
  assert.deepEqual([r.state.stage, r.effect.type], [null, "close"], "Esc cancels the argument stage");

  // argument prompts build the right requests (send/steer/follow up/slash commands)
  const stageRun = (query, arg) => {
    const s = handlePaletteKey(setPaletteQuery(initialPaletteState(), query), "Enter", "", ctx);
    assert.equal(s.effect.type, "stage", `"${query}" must enter the argument stage`);
    return handlePaletteKey(s.state, "Enter", arg, ctx).effect.command;
  };
  assert.deepEqual(stageRun("send message", "hello"),
    { type: "deliverMessage", id: "sess-1", mode: "message", message: "hello" });
  assert.deepEqual(stageRun("steer", "do X"),
    { type: "deliverMessage", id: "sess-1", mode: "steer", message: "do X" });
  assert.deepEqual(stageRun("follow up", "then Y"),
    { type: "deliverMessage", id: "sess-1", mode: "follow_up", message: "then Y" });
  assert.deepEqual(stageRun("set model", "gpt-5"),
    { type: "runCommand", id: "sess-1", command: "/model gpt-5" });
  assert.deepEqual(stageRun("slash command", "compact"),
    { type: "runCommand", id: "sess-1", command: "/compact" });
  pass("palette logic: key state machine — selection, argument stage, Esc/arrows/Enter");

  // request building + edge cases
  assert.deepEqual(buildRequest(byName("resume session"), undefined, ctx), { type: "resumeSession", id: "sess-1" });
  assert.deepEqual(buildRequest(byName("rename session"), "Name", ctx),
    { type: "postAction", id: "sess-1", action: "set_name", body: { name: "Name" } }, "rename builds a set_name payload");
  assert.deepEqual(buildRequest(byName("toggle theme"), undefined, {}), { type: "toggleTheme" },
    "toggle theme needs no session");
  assert.deepEqual(buildRequest(byName("abort"), undefined, {}), { type: "error", message: "No open session" },
    "session-bound actions are refused without an open session");
  assert.deepEqual(buildRequest(undefined, "x", ctx), { type: "error", message: "unknown action: ?" },
    "an unknown action is an error request, not a crash");
  assert.deepEqual(buildRequest({ name: "teleport" }, "x", ctx), { type: "error", message: "unknown action: teleport" },
    "an entry without a build is refused");
  r = handlePaletteKey(setPaletteQuery(initialPaletteState(), "zzz-nothing"), "Enter", "", ctx);
  assert.equal(r.effect.type, "none", "Enter on an empty result does nothing");
  r = handlePaletteKey(setPaletteQuery(initialPaletteState(), "zzz-nothing"), "ArrowDown", "", ctx);
  assert.equal(r.effect.type, "none", "arrows on an empty result do nothing");
  pass("palette logic: request building (postAction/payload) and edge cases");

  // --- 13. Утечка данных: без авторизации cwd/file/lastMessage редактируются ---
  const anonList = await req("GET", "/sessions");
  assert.equal(anonList.status, 200);
  const anonLive = anonList.json.sessions.find((s) => s.id === "basic-sess");
  assert.ok(anonLive, "live session listed for anonymous local client");
  const anonDisk = anonList.json.sessions.find((s) => s.id === DISK_ID);
  assert.ok(anonDisk, "disk session listed for anonymous local client");
  for (const item of [anonLive, anonDisk]) {
    for (const f of ["cwd", "file", "lastMessage"]) {
      assert.equal(f in item, false, `${f} must be redacted without authorization`);
    }
  }
  const anonOne = await req("GET", `/sessions/${DISK_ID}`);
  assert.equal(anonOne.status, 200);
  for (const f of ["cwd", "file", "lastMessage"]) assert.equal(f in anonOne.json, false, `${f} redacted in single view`);
  // Анти-оракул (REST): невалидный и неизвестный токен неразличимы.
  const badAuth1 = await req("GET", "/sessions", undefined, { headers: { authorization: "Bearer bogus-token" } });
  assert.equal(badAuth1.status, 401, JSON.stringify(badAuth1));
  const badAuth2 = await req("GET", "/sessions", undefined, { headers: { authorization: "Basic abc" } });
  assert.equal(badAuth2.status, 401, JSON.stringify(badAuth2));
  assert.equal(badAuth2.json.error, badAuth1.json.error, "malformed and unknown bearer tokens must be indistinguishable");
  // Анти-оракул (WS): невалидный токен регистрации = неизвестный токен.
  const badTokMalformed = await connectSpoke({ sessionId: "tok-malformed", token: "" });
  await waitFor(() => badTokMalformed.errors[0], { label: "malformed token rejected" });
  assert.equal(badTokMalformed.lastError, "unknown token");
  assert.equal(badTokMalformed.lastError, badTok.lastError, "malformed and unknown register tokens must be indistinguishable");
  badTokMalformed.close();
  // Локальная работа без токена сохраняется: чтение и мутации работают.
  r = await req("POST", "/sessions/status", { ids: ["basic-sess"] });
  assert.equal(r.status, 200);
  assert.equal(r.json.count, 1);
  r = await req("POST", "/sessions/basic-sess/echo", { text: "local-no-token" });
  assert.equal(r.json.ok, true);
  pass("sensitive fields (cwd/file/lastMessage) redacted without authorization; local work unbroken");

  // --- 14. Сетевой режим (строгий хаб): авторизация, allowlist, WS-токены, лимиты ---
  // Дисковая фикстура для строгого хаба (проверка полных данных с токеном).
  const S_DISK_ID = "strict-disk";
  const sDiskDir = `${TMP}/strict-sessions/--test-strict--`;
  fs.mkdirSync(sDiskDir, { recursive: true });
  fs.writeFileSync(`${sDiskDir}/2026-01-01T00-00-00-000Z_${S_DISK_ID}.jsonl`, [
    { type: "session", id: S_DISK_ID, cwd: "/home/secret/project", timestamp: "2026-01-01T00:00:00.000Z" },
    { type: "message", id: "m1", message: { role: "user", content: [{ type: "text", text: "top secret" }] } },
  ].map((l) => JSON.stringify(l)).join("\n") + "\n");

  // 14a. bearer-токен: полный доступ, чувствительные поля видны.
  let sr = await strictReq("GET", "/sessions", undefined, { token: API_TOKEN, xff: "203.0.113.1" });
  assert.equal(sr.status, 200, JSON.stringify(sr));
  const sDiskItem = sr.json.sessions.find((s) => s.id === S_DISK_ID);
  assert.ok(sDiskItem, "strict disk session listed");
  assert.equal(typeof sDiskItem.file, "string");
  assert.equal(typeof sDiskItem.cwd, "string");
  assert.ok(sDiskItem.lastMessage && typeof sDiskItem.lastMessage.text === "string");
  pass("bearer token grants full session data (cwd/file/lastMessage present)");

  // 14b. без токена / с чужим токеном — 401 (даже локально: сетевой режим).
  sr = await strictReq("GET", "/sessions", undefined, { xff: "203.0.113.2" });
  assert.equal(sr.status, 401, JSON.stringify(sr));
  sr = await strictReq("GET", "/sessions", undefined, { token: "wrong-token", xff: "203.0.113.3" });
  assert.equal(sr.status, 401, JSON.stringify(sr));
  sr = await strictReq("GET", "/sessions", undefined, { host: `127.0.0.1:${STRICT_PORT}`, xff: "203.0.113.4" });
  assert.equal(sr.status, 401, JSON.stringify(sr));
  pass("exposed hub requires bearer everywhere: 401 without/with wrong token (even loopback)");

  // 14c. DNS-rebinding Host — по-прежнему 403 (даже с валидным токеном).
  sr = await strictReq("GET", "/sessions", undefined, { host: "evil.example", token: API_TOKEN, xff: "203.0.113.5" });
  assert.equal(sr.status, 403, JSON.stringify(sr));
  pass("DNS-rebinding Host rejected even with a valid token");

  // 14d. мутации: same-origin через публичное имя, чужой Origin — 403.
  sr = await strictReq("POST", "/sessions/status", { ids: [S_DISK_ID] }, {
    token: API_TOKEN, origin: "https://hub.example.com", xff: "203.0.113.6",
  });
  assert.equal(sr.status, 200, JSON.stringify(sr));
  assert.equal(sr.json.count, 1);
  sr = await strictReq("POST", "/sessions/status", { ids: [S_DISK_ID] }, {
    token: API_TOKEN, origin: "https://evil.example", xff: "203.0.113.7",
  });
  assert.equal(sr.status, 403, JSON.stringify(sr));
  pass("public-host same-origin mutation allowed; foreign Origin rejected");

  // 14e. Cloudflare rewrite Host: Origin с публичным именем и X-Forwarded-Host.
  sr = await strictReq("POST", "/sessions/status", { ids: [S_DISK_ID] }, {
    token: API_TOKEN, host: `127.0.0.1:${STRICT_PORT}`, origin: "https://hub.example.com", xff: "203.0.113.8",
  });
  assert.equal(sr.status, 200, JSON.stringify(sr));
  sr = await strictReq("GET", "/sessions", undefined, {
    token: API_TOKEN, host: `127.0.0.1:${STRICT_PORT}`, headers: { "X-Forwarded-Host": "hub.example.com" }, xff: "203.0.113.9",
  });
  assert.equal(sr.status, 200, JSON.stringify(sr));
  sr = await strictReq("GET", "/sessions", undefined, {
    token: API_TOKEN, host: `127.0.0.1:${STRICT_PORT}`, headers: { "X-Forwarded-Host": "evil.example" }, xff: "203.0.113.10",
  });
  assert.equal(sr.status, 403, JSON.stringify(sr));
  pass("tunnel Host rewrite works via public Origin/X-Forwarded-Host; foreign forwarded host rejected");

  // 14f. WS /spoke: публичное имя закрыто; анонимная регистрация запрещена.
  const pubWs = await rawWsUpgrade("Host: hub.example.com\r\n", "/spoke", STRICT_PORT);
  assert.equal(pubWs.status, 403);
  pubWs.sock.destroy();
  const anonSpoke = await connectSpoke({ sessionId: "strict-anon", port: STRICT_PORT });
  await waitFor(() => anonSpoke.errors[0], { label: "anonymous register rejected" });
  assert.equal(anonSpoke.lastError, "token required");
  const wrongSpoke = await connectSpoke({ sessionId: "strict-wrong", token: "not-the-token", port: STRICT_PORT });
  await waitFor(() => wrongSpoke.errors[0], { label: "wrong spoke token rejected" });
  assert.equal(wrongSpoke.lastError, "unknown token");
  const okSpoke = await connectSpoke({ sessionId: "strict-ok", token: SPOKE_TOKEN, name: "manual", port: STRICT_PORT });
  await waitFor(async () => (await strictSessionInfo("strict-ok"))?.connected === true, { label: "strict-ok registered" });
  pass("WS /spoke: public Host closed, tokenless/unknown-token registration rejected, shared token accepted");

  // 14g. Лимиты спавна: максимум живых процессов и скорость спавнов на клиента.
  sr = await strictReq("POST", "/sessions", { name: "s-lim-1", workdir: TMP }, { token: API_TOKEN, xff: "203.0.113.20" });
  assert.equal(sr.status, 200, JSON.stringify(sr));
  sr = await strictReq("POST", "/sessions", { name: "s-lim-2", workdir: TMP }, { token: API_TOKEN, xff: "203.0.113.20" });
  assert.equal(sr.status, 200, JSON.stringify(sr));
  sr = await strictReq("POST", "/sessions", { name: "s-lim-3", workdir: TMP }, { token: API_TOKEN, xff: "203.0.113.20" });
  assert.equal(sr.status, 429, JSON.stringify(sr));
  assert.match(sr.json.error, /too many running/);
  await waitFor(async () => (await strictSessionInfo("s-lim-2"))?.connected === true, { label: "s-lim-2 registered" });
  sr = await strictReq("POST", "/sessions/s-lim-2/stop", undefined, { token: API_TOKEN, xff: "203.0.113.20" });
  assert.equal(sr.status, 200, JSON.stringify(sr));
  sr = await strictReq("POST", "/sessions", { name: "s-lim-4", workdir: TMP }, { token: API_TOKEN, xff: "203.0.113.20" });
  assert.equal(sr.status, 200, JSON.stringify(sr));
  for (const id of ["s-lim-1", "s-lim-4"]) {
    await waitFor(async () => (await strictSessionInfo(id))?.connected === true, { label: `${id} registered` });
    const st = await strictReq("POST", `/sessions/${id}/stop`, undefined, { token: API_TOKEN, xff: "203.0.113.20" });
    assert.equal(st.status, 200, JSON.stringify(st));
  }
  pass("hub-created children capped (429 when full, slot freed by /stop)");

  // Скорость спавнов на клиента: спавним и сразу останавливаем (слоты свободны).
  for (let i = 1; i <= 3; i++) {
    sr = await strictReq("POST", "/sessions", { name: `s-rate-${i}`, workdir: TMP }, { token: API_TOKEN, xff: "203.0.113.21" });
    assert.equal(sr.status, 200, JSON.stringify(sr));
    await waitFor(async () => (await strictSessionInfo(`s-rate-${i}`))?.connected === true, { label: `s-rate-${i} registered` });
    const st = await strictReq("POST", `/sessions/s-rate-${i}/stop`, undefined, { token: API_TOKEN, xff: "203.0.113.21" });
    assert.equal(st.status, 200, JSON.stringify(st));
  }
  sr = await strictReq("POST", "/sessions", { name: "s-rate-4", workdir: TMP }, { token: API_TOKEN, xff: "203.0.113.21" });
  assert.equal(sr.status, 429, JSON.stringify(sr));
  assert.match(sr.json.error, /spawn rate limit/);
  pass("spawn rate per client limited (429)");

  // 14h. Rate-limit: частые запросы получают 429.
  let limited = 0;
  for (let i = 0; i < 80; i++) {
    const rr = await strictReq("GET", "/health", undefined, { xff: "203.0.113.30" });
    if (rr.status === 429) limited++;
  }
  assert.ok(limited > 10, `rate limit must trigger 429 (got ${limited})`);
  pass(`rate limit kicks in (${limited}/80 requests rejected with 429)`);

  // 14i. Brute-force lockout: после N неудач — 429 даже с верным токеном.
  for (let i = 0; i < 3; i++) {
    const rr = await strictReq("GET", "/sessions", undefined, { token: "brute-force", xff: "203.0.113.31" });
    assert.equal(rr.status, 401, JSON.stringify(rr));
  }
  sr = await strictReq("GET", "/sessions", undefined, { token: API_TOKEN, xff: "203.0.113.31" });
  assert.equal(sr.status, 429, JSON.stringify(sr));
  assert.match(sr.json.error, /too many failed authentication attempts/);
  pass("auth brute force locked out (429 even with a valid token)");

  // 14j. WS-регистрация в том же brute-force lockout (изолированный ключ XFF).
  for (let i = 0; i < 3; i++) {
    const w = await rawWsUpgrade(`Host: localhost\r\nX-Forwarded-For: 203.0.113.40\r\n`, "/spoke", STRICT_PORT);
    assert.equal(w.status, 101, JSON.stringify(w));
    w.sock.write(clientWsFrame(0x1, JSON.stringify({ kind: "register", sessionId: `lock-${i}`, token: "bad-token", state: {} })));
    const err = await wsReadJson(w.sock);
    assert.equal(err.kind, "error");
    assert.equal(err.error, "unknown token");
    w.sock.destroy();
  }
  const lockedWs = await rawWsUpgrade(`Host: localhost\r\nX-Forwarded-For: 203.0.113.40\r\n`, "/spoke", STRICT_PORT);
  assert.equal(lockedWs.status, 429, "WS handshake must be locked out after repeated register failures");
  lockedWs.sock.destroy();
  pass("WS registration is covered by the auth brute-force lockout");

  // --- 15. Не-loopback пир: без токена — 401 (обход через Host: localhost закрыт) ---
  if (!LAN_IP) {
    pass("SKIP: no non-loopback IPv4 on this host — remote-peer auth check not run");
  } else {
    const netReq = (method, path, body, opts = {}) => new Promise((resolve, reject) => {
      const data = body !== undefined ? JSON.stringify(body) : null;
      const headers = { Host: opts.host || "localhost" };
      if (method !== "GET" && method !== "HEAD") headers["Content-Type"] = "application/json";
      if (data) headers["Content-Length"] = Buffer.byteLength(data);
      else if (method !== "GET" && method !== "HEAD") headers["Content-Length"] = 0;
      const request = http.request({ host: opts.addr || LAN_IP, port: NET_PORT, path, method, headers }, (res) => {
        const chunks = [];
        res.on("data", (c) => chunks.push(c));
        res.on("end", () => {
          const text = Buffer.concat(chunks).toString("utf8");
          let json = null;
          try { json = JSON.parse(text); } catch {}
          resolve({ status: res.statusCode, json, text });
        });
      });
      request.on("error", reject);
      if (data) request.write(data);
      request.end();
    });

    // Удалённый пир + Host: localhost — без токена полный отказ (401),
    // включая мутации (спавн агентов) и чтение транскриптов.
    let nr = await netReq("GET", "/sessions");
    assert.equal(nr.status, 401, JSON.stringify(nr));
    nr = await netReq("GET", "/sessions/any-id/messages");
    assert.equal(nr.status, 401, JSON.stringify(nr));
    nr = await netReq("POST", "/sessions", { name: "net-rogue", workdir: TMP });
    assert.equal(nr.status, 401, JSON.stringify(nr));
    // Публичный /health доступен без токена.
    nr = await netReq("GET", "/health");
    assert.equal(nr.status, 200, JSON.stringify(nr));
    // Мутация ничего не создала (проверка по loopback), локальный клиент без
    // токена работает как раньше (с редактированием чувствительных полей).
    nr = await netReq("GET", "/sessions", undefined, { addr: "127.0.0.1" });
    assert.equal(nr.status, 200, JSON.stringify(nr));
    assert.ok(!(nr.json.sessions || []).some((s) => s.name === "net-rogue" || s.id === "net-rogue"), "remote 401 must not create sessions");
    for (const s of nr.json.sessions) {
      for (const f of ["cwd", "file", "lastMessage"]) assert.equal(f in s, false, `${f} redacted for local unauthenticated client`);
    }
    pass("remote peer without token gets 401 even with Host: localhost (local = real peer address)");
  }

  // --- 24. Temporary API tokens (issue #16): mint/use/expire/revoke/persist ---
  {
    const pAlive = (pid) => { try { process.kill(pid, 0); return true; } catch (e) { return e?.code === "EPERM"; } };
    const AUTH_HUB_ENV = () => ({
      ...process.env,
      A_PI_SPOKE_BIN: FAKE_SPOKE,
      PI_CODING_AGENT_DIR: `${TMP}/agent-src`,
      PI_SESSIONS_DIR: `${TMP}/auth-sessions`,
      A_PI_HUB_STATE_FILE: `${TMP}/state-auth.json`,
      A_PI_HUB_PORT: String(AUTH_PORT),
      A_PI_HUB_API_TOKEN: API_TOKEN,
      A_PI_HUB_PUBLIC_HOSTS: "hub.example.com",
      A_PI_HUB_TOKEN_TTL: "30m",
      A_PI_HUB_AUTH_FAIL_MAX: "3",
    });

    // 24a. mint with the static master key: shape + the env TTL (30m) applied.
    let r = await authReq("POST", "/auth/tokens", {}, { token: API_TOKEN, xff: "203.0.113.70" });
    assert.equal(r.status, 200, JSON.stringify(r));
    const t1 = r.json;
    assert.match(t1.token, /^[0-9a-f]{64}$/, "the token is 32 random bytes as hex");
    assert.match(t1.id, /^[0-9a-f]{12}$/, "the id is a short list identifier");
    assert.equal(t1.expiresAt - t1.createdAt, 30 * 60, "A_PI_HUB_TOKEN_TTL=30m is parsed and applied (1800s)");
    pass("POST /auth/tokens mints a temporary token with the env TTL (30m)");

    // 24b. the temporary bearer grants API access; the list is metadata only.
    r = await authReq("GET", "/sessions", undefined, { token: t1.token, xff: "203.0.113.71" });
    assert.equal(r.status, 200, JSON.stringify(r));
    r = await authReq("GET", "/auth/tokens", undefined, { token: API_TOKEN, xff: "203.0.113.71" });
    assert.equal(r.status, 200, JSON.stringify(r));
    assert.equal(r.json.count, 1);
    const m1 = r.json.tokens.find((x) => x.id === t1.id);
    assert.ok(m1, "the minted token is listed by id");
    assert.equal(m1.expired, false);
    assert.ok(m1.lastUsedAt >= m1.createdAt, "lastUsedAt is tracked on use");
    assert.ok(!("hash" in m1) && !("token" in m1), "the list carries metadata only");
    assert.ok(!/"(hash|token)"/.test(r.text), "no token material in the list response");
    pass("a temporary bearer grants API access; GET /auth/tokens is metadata only");

    // 24c. mint authority: only the static master key may mint — a temporary
    // can never extend its own life (a leaked one dies with its TTL).
    r = await authReq("POST", "/auth/tokens", {}, { token: t1.token, xff: "203.0.113.72" });
    assert.equal(r.status, 401, JSON.stringify(r));
    assert.match(r.json.error, /minting requires the static API token/);
    r = await authReq("POST", "/auth/tokens", { ttl: 3600 }, { token: API_TOKEN, xff: "203.0.113.72" });
    assert.equal(r.status, 200, JSON.stringify(r));
    const t2 = r.json;
    assert.notEqual(t2.token, t1.token);
    assert.equal(t2.expiresAt - t2.createdAt, 3600, "a per-mint ttl override applies (3600s)");
    pass("only the static key mints: a temporary cannot extend its own life");

    // 24d. expiry: a short-lived token dies on schedule with the honest hint.
    r = await authReq("POST", "/auth/tokens", { ttl: "2s" }, { token: API_TOKEN, xff: "203.0.113.73" });
    assert.equal(r.status, 200, JSON.stringify(r));
    const t3 = r.json;
    assert.equal(t3.expiresAt - t3.createdAt, 2, "ttl: \"2s\" is parsed (2s)");
    r = await authReq("GET", "/sessions", undefined, { token: t3.token, xff: "203.0.113.73" });
    assert.equal(r.status, 200, JSON.stringify(r));
    await sleep(2500);
    r = await authReq("GET", "/sessions", undefined, { token: t3.token, xff: "203.0.113.73" });
    assert.equal(r.status, 401, JSON.stringify(r));
    assert.match(r.json.error, /token expired — mint a new one/);
    pass("expired temporary token: 401 with the \"token expired — mint a new one\" hint");

    // 24e. the mint ttl contract is loud and exact: createdAt/expiresAt are
    // unix SECONDS, so their diff is the ttl in seconds - 90s -> 90, 30m ->
    // 1800, 2h -> 7200 - and typos / out-of-range values / query params are
    // 400, never a silent default-TTL mint.
    for (const [ttl, secs] of [["90s", 90], ["30m", 1800], ["2h", 7200]]) {
      const rr = await authReq("POST", "/auth/tokens", { ttl }, { token: API_TOKEN, xff: "203.0.113.74" });
      assert.equal(rr.status, 200, JSON.stringify(rr));
      assert.equal(rr.json.expiresAt - rr.json.createdAt, secs, `ttl ${ttl} must be exactly ${secs}s`);
      await authReq("DELETE", `/auth/tokens/${rr.json.id}`, undefined, { token: API_TOKEN, xff: "203.0.113.74" });
    }
    // The range is checked on the CONVERTED seconds: 30d = 2592000s passes,
    // anything above is refused (no silent clamp).
    r = await authReq("POST", "/auth/tokens", { ttl: "720h" }, { token: API_TOKEN, xff: "203.0.113.74" });
    assert.equal(r.status, 200, JSON.stringify(r));
    assert.equal(r.json.expiresAt - r.json.createdAt, 2592000, "30d is exactly 2592000s");
    await authReq("DELETE", `/auth/tokens/${r.json.id}`, undefined, { token: API_TOKEN, xff: "203.0.113.74" });
    for (const over of ["721h", 2592001, 0, -5]) {
      r = await authReq("POST", "/auth/tokens", { ttl: over }, { token: API_TOKEN, xff: "203.0.113.74" });
      assert.equal(r.status, 400, `ttl ${over} must be refused: ${JSON.stringify(r)}`);
    }
    r = await authReq("POST", "/auth/tokens", { ttl: "30m" }, { token: API_TOKEN, xff: "203.0.113.74" });
    assert.equal(r.status, 200, JSON.stringify(r));
    assert.equal(r.json.expiresAt - r.json.createdAt, 30 * 60, "ttl \"30m\" must apply exactly (not the default)");
    const t30m = r.json;
    r = await authReq("POST", "/auth/tokens", { tll: "30m" }, { token: API_TOKEN, xff: "203.0.113.74" });
    assert.equal(r.status, 400, JSON.stringify(r));
    assert.match(r.json.error, /unknown field: tll/);
    r = await authReq("POST", "/auth/tokens", { ttl: "31d" }, { token: API_TOKEN, xff: "203.0.113.74" });
    assert.equal(r.status, 400, JSON.stringify(r));
    assert.match(r.json.error, /ttl must be/);
    r = await authReq("POST", "/auth/tokens?ttl=30m", {}, { token: API_TOKEN, xff: "203.0.113.74" });
    assert.equal(r.status, 400, JSON.stringify(r));
    assert.match(r.json.error, /unknown query parameter: ttl/);
    r = await authReq("POST", "/auth/tokens", { ttl: "forever" }, { token: API_TOKEN, xff: "203.0.113.74" });
    assert.equal(r.status, 400, JSON.stringify(r));
    r = await authReq("POST", "/auth/tokens", {}, { token: "not-the-master", xff: "203.0.113.74" });
    assert.equal(r.status, 401, JSON.stringify(r));
    assert.match(r.json.error, /invalid token/);
    r = await authReq("POST", "/auth/tokens", {}, { xff: "203.0.113.74" });
    assert.equal(r.status, 401, JSON.stringify(r));
    await authReq("DELETE", `/auth/tokens/${t30m.id}`, undefined, { token: API_TOKEN, xff: "203.0.113.74" });
    pass("mint ttl contract: unix-seconds diff = ttl (90/1800/7200 exact); typos/out-of-range/query are loud 400s");

    // 24f. revoke one, revoke all: temporary tokens die, the static stays.
    // A bare DELETE (no Content-Type at all) is a supported curl case.
    r = await authReq("DELETE", `/auth/tokens/${t2.id}`, undefined, { token: t1.token, xff: "203.0.113.75", jsonContentType: false });
    assert.equal(r.status, 200, JSON.stringify(r));
    assert.equal(r.json.revoked, 1);
    r = await authReq("DELETE", "/auth/tokens/deadbeef0000", undefined, { token: API_TOKEN, xff: "203.0.113.75", jsonContentType: false });
    assert.equal(r.status, 404, JSON.stringify(r));
    // The content-type belt still covers body-bearing non-POST mutations:
    // only a BODILESS DELETE is exempt.
    r = await authReq("DELETE", "/auth/tokens", { stray: 1 }, {
      token: API_TOKEN, xff: "203.0.113.75", jsonContentType: false, headers: { "Content-Type": "text/plain" },
    });
    assert.equal(r.status, 415, JSON.stringify(r));
    r = await authReq("GET", "/sessions", undefined, { token: t1.token, xff: "203.0.113.75" });
    assert.equal(r.status, 200, "a body-bearing bad-content-type DELETE must not revoke anything");
    r = await authReq("DELETE", "/auth/tokens", undefined, { token: API_TOKEN, xff: "203.0.113.75", jsonContentType: false });
    assert.equal(r.status, 200, JSON.stringify(r));
    assert.ok(r.json.revoked >= 1, JSON.stringify(r.json));
    r = await authReq("GET", "/sessions", undefined, { token: t1.token, xff: "203.0.113.75" });
    assert.equal(r.status, 401, "a revoked token is dead");
    r = await authReq("GET", "/sessions", undefined, { token: t2.token, xff: "203.0.113.75" });
    assert.equal(r.status, 401, "revoke-all kills the rotation too");
    r = await authReq("GET", "/sessions", undefined, { token: API_TOKEN, xff: "203.0.113.75" });
    assert.equal(r.status, 200, "the static master key keeps working after revoke-all");
    pass("bare DELETE (no Content-Type) revokes one/all; body-bearing DELETE with a bad content type stays 415");

    // 24g. restart persistence: hashes in a 0600 state file, tokens survive.
    r = await authReq("POST", "/auth/tokens", {}, { token: API_TOKEN, xff: "203.0.113.76" });
    assert.equal(r.status, 200, JSON.stringify(r));
    const t4 = r.json;
    r = await authReq("GET", "/sessions", undefined, { token: t4.token, xff: "203.0.113.76" });
    assert.equal(r.status, 200, JSON.stringify(r));
    process.kill(AUTH_PID, "SIGTERM");
    await waitFor(() => !pAlive(AUTH_PID), { label: "auth hub exited" });
    const authLog = fs.openSync(`${TMP}/hub-auth2.log`, "a");
    const authHub = spawn("node", [`${HUB_DIR}/hub.mjs`, "--port", String(AUTH_PORT)], {
      env: AUTH_HUB_ENV(),
      stdio: ["ignore", authLog, authLog],
    });
    authHub.unref(); // the test must never hang on the restart hub (bash reaps it)
    fs.writeFileSync(`${TMP}/auth-hub.pid`, String(authHub.pid));
    await waitFor(async () => {
      try { return (await fetch(`http://127.0.0.1:${AUTH_PORT}/health`)).ok; } catch { return false; }
    }, { label: "auth hub 2 up", timeout: 15000 });
    r = await authReq("GET", "/sessions", undefined, { token: t4.token, xff: "203.0.113.77" });
    assert.equal(r.status, 200, "the temporary token survives a hub restart");
    r = await authReq("GET", "/auth/tokens", undefined, { token: API_TOKEN, xff: "203.0.113.77" });
    const m4 = r.json.tokens.find((x) => x.id === t4.id);
    assert.ok(m4, "metadata survives the restart");
    assert.ok(m4.lastUsedAt >= m4.createdAt, "lastUsedAt survives the restart");
    const authStatePath = `${TMP}/auth-tokens-${AUTH_PORT}.json`;
    assert.equal(fs.statSync(authStatePath).mode & 0o777, 0o600, "the auth state file must be 0600");
    const authState = fs.readFileSync(authStatePath, "utf8");
    assert.ok(!authState.includes(t4.token), "only hashes are persisted, never the tokens");
    const authLogs = fs.readFileSync(`${TMP}/hub-auth.log`, "utf8") + fs.readFileSync(`${TMP}/hub-auth2.log`, "utf8");
    assert.ok(!authLogs.includes(t1.token) && !authLogs.includes(t4.token), "tokens must never reach hub logs");
    pass("temporary tokens survive a hub restart; the state file is 0600 and hash-only");

    // 24h. the mint endpoint rides the brute-force lockout (per client key).
    for (let i = 0; i < 3; i++) {
      const rr = await authReq("POST", "/auth/tokens", {}, { token: `wrong-${i}`, xff: "203.0.113.78" });
      assert.equal(rr.status, 401, JSON.stringify(rr));
    }
    r = await authReq("POST", "/auth/tokens", {}, { token: API_TOKEN, xff: "203.0.113.78" });
    assert.equal(r.status, 429, JSON.stringify(r));
    assert.match(r.json.error, /too many failed authentication attempts/);
    r = await authReq("POST", "/auth/tokens", {}, { token: API_TOKEN, xff: "203.0.113.79" });
    assert.equal(r.status, 200, "the lockout is per client key, not global");
    const t5 = r.json;
    pass("repeated failed mints trip the brute-force lockout (429, per client)");

    // 24i. the MCP layer swaps the static for a temporary at startup.
    await authReq("DELETE", "/auth/tokens", undefined, { token: t5.token, xff: "203.0.113.80" }); // clean slate
    const mcpAuth = mcpSession({
      A_PI_HUB_URL_HTTP: `http://127.0.0.1:${AUTH_PORT}`,
      A_PI_HUB_API_TOKEN: API_TOKEN,
    });
    await mcpAuth.handshake();
    const st = await mcpAuth.call("hub_status", {});
    assert.equal(st.ok, true, JSON.stringify(st));
    mcpAuth.close();
    r = await authReq("GET", "/auth/tokens", undefined, { token: API_TOKEN, xff: "203.0.113.80" });
    assert.equal(r.json.count, 1, "the MCP server minted exactly one temporary token");
    const mm = r.json.tokens[0];
    assert.ok(mm.lastUsedAt >= mm.createdAt, "MCP requests carry the temporary token (lastUsedAt touched)");
    pass("MCP layer mints a temporary token at startup and works on it");

    // 24j. refused mint: honest fallback to the static token + a warning.
    const errBuf = [];
    const mcpBad = mcpSession({
      A_PI_HUB_URL_HTTP: `http://127.0.0.1:${AUTH_PORT}`,
      A_PI_HUB_API_TOKEN: "wrong-static-key",
    }, { captureStderr: errBuf });
    await mcpBad.handshake();
    const stBad = await mcpBad.call("hub_status", {});
    assert.equal(stBad.ok, false, JSON.stringify(stBad));
    assert.match(String(stBad.error), /invalid token/);
    mcpBad.close();
    await waitFor(() => errBuf.join("").includes("falling back to the static API token"),
      { label: "mint refusal warning on stderr" });
    r = await authReq("GET", "/auth/tokens", undefined, { token: API_TOKEN, xff: "203.0.113.81" });
    assert.equal(r.json.count, 1, "a refused mint creates no token");
    pass("MCP mint refusal falls back to the static token with a stderr warning");

    // 24k. UI smoke: the console stores temporary tokens only, never the static.
    const uiApp = await req("GET", "/ui/app.js");
    assert.equal(uiApp.status, 200);
    assert.ok(!uiApp.text.includes('localStorage.setItem("aPiHubToken", t.trim())'),
      "the static token must never be stored");
    assert.ok(uiApp.text.includes('localStorage.setItem("aPiHubToken", minted.token)'),
      "only the minted temporary is stored");
    assert.match(uiApp.text, /resetApiToken[\s\S]{0,900}?DELETE[\s\S]{0,900}?mintApiToken/,
      "the reset button must revoke and re-issue");
    const uiIdx = await req("GET", "/");
    assert.ok(uiIdx.text.includes('id="token-expiry"'), "index must carry the expiry chip");
    pass("UI smoke: temporary-only storage, reset = revoke + re-issue, expiry chip");

    // 24l. a pre-release v1 (ms) state file migrates to unix seconds on load:
    // ms stamps are never trusted as seconds (they would outlive millennia).
    // The hub must be stopped first - its shutdown flush would overwrite the
    // seeded file with the in-memory v2 state.
    const legacyTok = "d".repeat(64);
    const legacyHash = crypto.createHash("sha256").update(legacyTok).digest("hex");
    process.kill(authHub.pid, "SIGTERM");
    await waitFor(() => !pAlive(authHub.pid), { label: "auth hub 2 stopped" });
    const nowMs = Date.now();
    const legacyExpiresMs = nowMs + 3600000; // still valid for an hour
    fs.writeFileSync(authStatePath, JSON.stringify({ version: 1, tokens: [
      { id: "abcdefabcdef", hash: legacyHash, createdAt: legacyExpiresMs - 90000, expiresAt: legacyExpiresMs, lastUsedAt: null },
    ] }, null, 2), { mode: 0o600 });
    const authLog3 = fs.openSync(`${TMP}/hub-auth3.log`, "a");
    const authHub3 = spawn("node", [`${HUB_DIR}/hub.mjs`, "--port", String(AUTH_PORT)], {
      env: AUTH_HUB_ENV(),
      stdio: ["ignore", authLog3, authLog3],
    });
    authHub3.unref(); // the test must never hang on the restart hub (bash reaps it)
    fs.writeFileSync(`${TMP}/auth-hub.pid`, String(authHub3.pid));
    await waitFor(async () => {
      try { return (await fetch(`http://127.0.0.1:${AUTH_PORT}/health`)).ok; } catch { return false; }
    }, { label: "auth hub 3 up", timeout: 15000 });
    r = await authReq("GET", "/auth/tokens", undefined, { token: API_TOKEN, xff: "203.0.113.82" });
    const lm = (r.json.tokens || []).find((x) => x.id === "abcdefabcdef");
    assert.ok(lm, "the v1 record is loaded");
    assert.equal(lm.expiresAt - lm.createdAt, 90, "ms stamps migrate to seconds (the 90s ttl survives)");
    assert.ok(lm.createdAt > 1e9 && lm.createdAt < 2e9, "migrated stamps are unix seconds, not ms");
    r = await authReq("GET", "/sessions", undefined, { token: legacyTok, xff: "203.0.113.82" });
    assert.equal(r.status, 200, "the migrated token still authenticates");
    pass("a pre-release v1 (ms) state file migrates to unix seconds on load");

    // nothing left running: the restart hub is stopped like every test process
    process.kill(authHub3.pid, "SIGTERM");
    await waitFor(() => !pAlive(authHub3.pid), { label: "auth hub 3 stopped" });
  }

  basic.close();
  leakAgain.close();
  bigState.close();
  stateLimit.close();
  dup.close();
  badId.close();
  badTok.close();
  rogue.close();
  raceRogue.close();
  okSpoke.close();
  anonSpoke.close();
  wrongSpoke.close();

  console.log("ALL HUB SMOKE TESTS PASSED");
} catch (e) {
  console.error("TEST FAILURE:", e?.stack || e);
  process.exit(1);
}
TEST_EOF
