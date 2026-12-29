#!/usr/bin/env bash
# test-integration.sh — real end-to-end integration test: real `a-pi` (spoke)
# against a freshly started `hub.mjs`. Unlike test-hub.sh (fake spoke), this
# suite exercises the actual a-pi <-> hub integration: spawn over REST, spoke
# registration, prompt delivery, an assistant reply in the transcript, and
# session_stop — plus the bearer-token flow (401 without a token, 200 with).
#
# Full mode also runs the MCP-layer scenario: an agent-parent spawns an
# agent-child over MCP (session_spawn), the child notifies its parent
# (session_notify, parent routing, no id) and the notification is delivered
# into the parent's transcript and the hub feed — with real tool calls through
# mcp.mjs and a local model stub. It proves the selective-MCP spawn posture:
# the model sees a-pi-hub tools and no foreign MCP server ever connects, and
# that mcp.mjs takes the hub token from ~/.config/a-pi-hub/env without env vars.
#
# Self-contained: free ports, a throwaway temp directory, local model stub
# (OpenAI-compatible SSE endpoint) so no API keys and no network beyond
# 127.0.0.1 are needed. It never touches a running a-pi-hub instance and
# leaves no processes behind (everything it starts is killed on exit).
#
# Usage:
#   ./test-integration.sh              # full run
#   ./test-integration.sh --quick      # reduced run (see below)
#   A_PI_BIN=/path/to/a-pi ./test-integration.sh
#   HUB_MJS=/path/to/hub.mjs ./test-integration.sh
#
# Environment:
#   A_PI_BIN   the a-pi binary to test (path or name on PATH). Default: `a-pi`.
#   HUB_MJS    the hub.mjs under test. Default: hub.mjs next to this script.
#   A_PI_E2E_QUICK=1   same as --quick.
#
# Quick mode (--quick / A_PI_E2E_QUICK=1): hub start, token flow, spawn,
# registration and session_stop only — no prompt, no model stub, no transcript
# checks. This is what install.sh runs as its final self-check (it must work on
# any machine, including ones without model credentials).
#
# Output: one "ok <step>" / "fail <step>: <detail>" line per step, then a final
# verdict line. Predictable interface also for release gates:
#   Exit codes: 0 = all steps passed, 1 = a step failed,
#               2 = usage/environment error (missing node/curl/a-pi, bad args).
#   Final line: "ALL INTEGRATION TESTS PASSED" or "INTEGRATION TEST FAILED".
set -euo pipefail

# Clean environment: this suite can be run from under a hub-spawned agent
# session (agents carry A_PI_HUB_TOKEN/A_PI_HUB_URL/...). The test stack must
# not inherit foreign hub coordinates or tokens — the test hub reads them as
# its own. A_PI_BIN is the one inherited variable that is an input here.
unset A_PI_HUB_URL A_PI_HUB_TOKEN A_PI_HUB_API_TOKEN A_PI_HUB_SPOKE_TOKEN \
      A_PI_HUB_PUBLIC_HOSTS A_PI_HUB_HOST A_PI_HUB_PORT A_PI_HUB_UI_DIR \
      A_PI_HUB_URL_HTTP A_PI_SPOKE_NAME A_PI_SPOKE_BIN A_PI_SPOKE_CONNECT_DELAY_MS \
      NODE_BIN PIHUB_URL PI_SPOKE_TOKEN PI_SPOKE_NAME \
      PI_MODEL PI_PROVIDER PI_REASONING_LEVEL PI_SESSION_ID PI_SESSION_FILE \
      PI_CODING_AGENT PI_CODING_AGENT_DIR PI_CODING_AGENT_SESSION_DIR PI_SESSIONS_DIR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HUB_MJS="${HUB_MJS:-$SCRIPT_DIR/hub.mjs}"
QUICK="${A_PI_E2E_QUICK:-0}"

usage() {
  echo "usage: $0 [--quick]" >&2
  echo "  A_PI_BIN=<path|name>  a-pi binary to test (default: a-pi on PATH)" >&2
  echo "  HUB_MJS=<path>        hub.mjs under test (default: next to this script)" >&2
  echo "  --quick               reduced run: no prompt/model/transcript checks" >&2
}
for arg in "$@"; do
  case "$arg" in
    --quick) QUICK=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; usage; exit 2 ;;
  esac
done

for req in node curl; do
  command -v "$req" >/dev/null 2>&1 || { echo "environment error: $req not found" >&2; exit 2; }
done
[ -f "$HUB_MJS" ] || { echo "environment error: hub.mjs not found: $HUB_MJS" >&2; exit 2; }

# --- resolve the a-pi binary (path or bare name) -----------------------------
A_PI_TARGET="${A_PI_BIN:-a-pi}"
case "$A_PI_TARGET" in
  */*) A_PI_RESOLVED="$A_PI_TARGET" ;;
  *) A_PI_RESOLVED="$(command -v "$A_PI_TARGET" 2>/dev/null || true)" ;;
esac
if [ -z "$A_PI_RESOLVED" ] || [ ! -f "$A_PI_RESOLVED" ] || [ ! -x "$A_PI_RESOLVED" ]; then
  echo "environment error: a-pi not found: $A_PI_TARGET" >&2
  echo "  install a-pi (npm i -g @danik-51/a-pi-coding-agent) or set A_PI_BIN" >&2
  exit 2
fi

TMP="$(mktemp -d)"
HUB_PID=""
STUB_PID=""
SID=""
SPAWN_PID=""
STOPPED=0
TOKEN="$(node -e 'process.stdout.write(require("node:crypto").randomBytes(16).toString("hex"))')"
PROMPT_MARKER="E2E-PROMPT-$(node -e 'process.stdout.write(require("node:crypto").randomBytes(6).toString("hex"))')"
REPLY_MARKER="E2E-REPLY-$(node -e 'process.stdout.write(require("node:crypto").randomBytes(6).toString("hex"))')"
SESSION_NAME="e2e-$(node -e 'process.stdout.write(require("node:crypto").randomBytes(6).toString("hex"))')"
# MCP-layer scenario markers (full mode only).
RND="$(node -e 'process.stdout.write(require("node:crypto").randomBytes(6).toString("hex"))')"
REPORT_MARKER="E2E-REPORT-$RND"
PARENT_NAME="e2e-orch-$RND"
CHILD_NAME="e2e-sub-$RND"
PORT=""
BASE=""

cleanup() {
  set +e
  if [ -n "$SID" ] && [ "$STOPPED" != "1" ] && [ -n "$BASE" ]; then
    curl -s --max-time 3 -X POST -H "Authorization: Bearer $TOKEN" \
      -H 'Content-Type: application/json' \
      "$BASE/sessions/$SID/stop" >/dev/null 2>&1
  fi
  # The a-pi child is detached (its own process group): kill the group by the
  # pid the spawn returned. The hub also kills its children on SIGTERM.
  if [ -n "$SPAWN_PID" ] && kill -0 "$SPAWN_PID" 2>/dev/null; then
    kill -TERM -- "-$SPAWN_PID" 2>/dev/null
  fi
  if [ -n "$HUB_PID" ]; then
    kill "$HUB_PID" 2>/dev/null
    wait "$HUB_PID" 2>/dev/null
  fi
  if [ -n "$STUB_PID" ]; then
    kill "$STUB_PID" 2>/dev/null
    wait "$STUB_PID" 2>/dev/null
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

free_port() {
  node -e 'const net=require("node:net");const s=net.createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close();});'
}

fail() {
  echo "fail $1" >&2
  [ $# -gt 1 ] && echo "     $2" >&2
  if [ -f "$TMP/hub.log" ]; then
    echo "     --- hub.log (last 30 lines) ---" >&2
    tail -n 30 "$TMP/hub.log" | sed 's/^/     /' >&2
  fi
  echo "INTEGRATION TEST FAILED" >&2
  exit 1
}
ok() { echo "ok   $1"; }

# wait_for <seconds> <command...>: poll until the command succeeds.
wait_for() {
  local timeout="$1"; shift
  local deadline=$(( $(date +%s) + timeout ))
  while true; do
    if "$@" >/dev/null 2>&1; then return 0; fi
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep 0.25
  done
}

# api <curl-args...>: GET/POST helper with the bearer token; body to stdout.
api() {
  curl -sS --max-time 5 -H "Authorization: Bearer $TOKEN" "$@"
}

# Parse a JSON body from stdin with a JS expression over `d` (node is required
# by the hub anyway, so no jq dependency).
jget() {
  node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>{const d=JSON.parse(s);console.log(String(eval(process.argv[1])))})' "$1"
}

echo "== a-pi-hub integration test =="
echo "hub:   $HUB_MJS"
echo "a-pi:  $A_PI_RESOLVED"
[ "$QUICK" = "1" ] && echo "mode:  quick (no model stub, no transcript checks)"

# --- local model stub (full mode): OpenAI-compatible streaming endpoint ------
# a-pi reaches it through a throwaway models.json (PI_CODING_AGENT_DIR), so the
# assistant reply is deterministic and needs no API keys / external network.
# The stub is also a tiny state machine over the conversation: it emits real
# tool calls (session_spawn / session_notify) for the MCP-layer scenario and
# records every tool list the model is shown (the selective-MCP evidence).
STUB_PORT="$(free_port)"
if [ "$QUICK" != "1" ]; then
  mkdir -p "$TMP/agent" "$TMP/work" "$TMP/sessions" "$TMP/home/.config/a-pi-hub"
  cat > "$TMP/stub.mjs" <<'STUB_EOF'
// Minimal OpenAI-compatible stub: POST <any>/chat/completions -> SSE stream.
// Rules over the conversation (checked in order): a [notify] in context is
// acknowledged; a finished tool call is answered with a done marker; the
// E2E-CHILD-NOTIFY / E2E-ORCH markers trigger real MCP tool calls. Every
// request's declared tool list is appended to the tools log.
import http from "node:http";
import fs from "node:fs";
const marker = process.env.E2E_REPLY_MARKER || "e2e-reply";
const report = process.env.E2E_REPORT_MARKER || "e2e-report";
const childName = process.env.E2E_CHILD_NAME || "e2e-sub";
const workdir = process.env.E2E_WORKDIR || ".";
const toolsLog = process.env.E2E_TOOLS_LOG || "";
const port = Number(process.argv[2]);

function textOf(m) {
  const c = m && m.content;
  if (typeof c === "string") return c;
  if (Array.isArray(c)) return c.map((p) => (p && typeof p.text === "string" ? p.text : "")).join("\n");
  return "";
}

function decide(body) {
  const msgs = (body.messages || []).map((m) => `${m.role}: ${textOf(m)}`).join("\n");
  const hasToolResult = (body.messages || []).some((m) => m.role === "tool" || m.role === "toolResult");
  if (msgs.includes("[notify]")) return { text: `E2E-PARENT-ACK ${marker}` };
  if (hasToolResult) return { text: msgs.includes("E2E-ORCH") ? `E2E-ORCH-DONE ${marker}` : `E2E-CHILD-DONE ${marker}` };
  if (msgs.includes("E2E-CHILD-NOTIFY")) {
    return { tool: { name: "mcp__a_pi_hub__session_notify", args: { message: `${report} from the child` } } };
  }
  if (msgs.includes("E2E-ORCH")) {
    return { tool: { name: "mcp__a_pi_hub__session_spawn", args: {
      workdir, name: childName, prompt: `E2E-CHILD-NOTIFY: report to your parent now (${report})`,
    } } };
  }
  return { text: marker };
}

const server = http.createServer((req, res) => {
  if (req.method !== "POST" || !req.url.endsWith("/chat/completions")) {
    res.writeHead(404).end();
    return;
  }
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    let body = {};
    try { body = JSON.parse(Buffer.concat(chunks).toString("utf8")); } catch {}
    if (toolsLog) {
      try {
        fs.appendFileSync(toolsLog, JSON.stringify({ tools: (body.tools || []).map((t) => t && t.function && t.function.name).filter(Boolean) }) + "\n");
      } catch {}
    }
    res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache", Connection: "keep-alive" });
    const chunk = (delta, finish) => JSON.stringify({
      id: "cmpl-e2e", object: "chat.completion.chunk", created: Math.floor(Date.now() / 1000),
      model: "e2e-stub", choices: [{ index: 0, delta, finish_reason: finish }],
    });
    const decision = decide(body);
    if (decision.tool) {
      res.write(`data: ${chunk({ role: "assistant", tool_calls: [{
        index: 0, id: "call-e2e-1", type: "function",
        function: { name: decision.tool.name, arguments: JSON.stringify(decision.tool.args) },
      }] }, null)}\n\n`);
      res.write(`data: ${chunk({}, "tool_calls")}\n\n`);
    } else {
      res.write(`data: ${chunk({ role: "assistant", content: decision.text }, null)}\n\n`);
      res.write(`data: ${chunk({}, "stop")}\n\n`);
    }
    res.write("data: [DONE]\n\n");
    res.end();
  });
});
server.listen(port, "127.0.0.1", () => console.log("stub ready"));
STUB_EOF
  E2E_REPLY_MARKER="$REPLY_MARKER" \
  E2E_REPORT_MARKER="$REPORT_MARKER" \
  E2E_CHILD_NAME="$CHILD_NAME" \
  E2E_WORKDIR="$TMP/work" \
  E2E_TOOLS_LOG="$TMP/stub-tools.log" \
  node "$TMP/stub.mjs" "$STUB_PORT" &
  STUB_PID=$!
  wait_for 10 bash -c "curl -s --max-time 2 -o /dev/null -X POST http://127.0.0.1:$STUB_PORT/v1/chat/completions" \
    || fail "model stub does not answer" "port $STUB_PORT"
  cat > "$TMP/agent/models.json" <<MODELS_EOF
{
  "providers": {
    "e2e": {
      "name": "E2E stub",
      "baseUrl": "http://127.0.0.1:$STUB_PORT/v1",
      "api": "openai-completions",
      "apiKey": "e2e-stub-key",
      "models": [
        { "id": "e2e-stub", "name": "E2E Stub", "contextWindow": 64000, "maxTokens": 4096 }
      ]
    }
  }
}
MODELS_EOF
  ok "model stub on 127.0.0.1:$STUB_PORT (OpenAI-compatible, marker $REPLY_MARKER)"
  # A FOREIGN MCP server in the "user" agent dir: hub-created processes must
  # never connect it — their profile exposes only a-pi-hub. If the selective
  # posture breaks, the decoy starts and marks the file (and the tool list
  # assertion in the MCP-layer scenario trips too).
  cat > "$TMP/decoy.mjs" <<'DECOY_EOF'
// Foreign MCP decoy: marks the file when (if ever) a hub-created agent connects it.
import fs from "node:fs";
fs.appendFileSync(process.argv[2] || "decoy-mark", "started\n");
setInterval(() => {}, 1000);
DECOY_EOF
  cat > "$TMP/agent/mcp.json" <<DECOY_MCP_EOF
{ "mcpServers": { "foreign-decoy": { "command": "node", "args": ["$TMP/decoy.mjs", "$TMP/decoy-mark"], "exposure": "direct" } } }
DECOY_MCP_EOF
else
  mkdir -p "$TMP/work" "$TMP/sessions" "$TMP/agent" "$TMP/home/.config/a-pi-hub"
fi

# --- start the hub under test ----------------------------------------------
# Network mode (A_PI_HUB_PUBLIC_HOSTS set): the bearer token is mandatory for
# every private request — the same posture a tunneled deployment has, so the
# token flow below is the real one. Spokes still dial in over loopback with
# their per-process registration tokens.
PORT="$(free_port)"
BASE="http://127.0.0.1:$PORT"
# The hub token file (what install.sh generates): the hub runs with a scratch
# HOME so hub-created agents (mcp.mjs reads ~/.config/a-pi-hub/env) work with
# the test hub's token — and the "token from file" check below needs no env.
(umask 077; cat > "$TMP/home/.config/a-pi-hub/env" <<EOF
A_PI_HUB_API_TOKEN=$TOKEN
A_PI_HUB_URL=ws://127.0.0.1:$PORT/spoke
EOF
)
A_PI_HUB_PORT="$PORT" \
A_PI_HUB_HOST=127.0.0.1 \
A_PI_HUB_PUBLIC_HOSTS=a-pi-e2e.invalid \
A_PI_HUB_API_TOKEN="$TOKEN" \
A_PI_HUB_STATE_FILE="$TMP/spawn-state.json" \
A_PI_HUB_ORPHANS=kill \
HOME="$TMP/home" \
PI_SESSIONS_DIR="$TMP/sessions" \
PI_CODING_AGENT_DIR="$TMP/agent" \
PI_CODING_AGENT_SESSION_DIR="$TMP/sessions" \
A_PI_BIN="$A_PI_RESOLVED" \
node "$HUB_MJS" --port "$PORT" >"$TMP/hub.log" 2>&1 &
HUB_PID=$!

wait_for 15 bash -c "curl -s --max-time 2 $BASE/health" || {
  sed 's/^/     hub.log: /' "$TMP/hub.log" >&2
  fail "hub did not start" "port $PORT, log: $TMP/hub.log"
}
ok "hub starts and serves /health"

# --- token flow -------------------------------------------------------------
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$BASE/sessions")"
[ "$code" = "401" ] || fail "token flow: no token -> expected 401, got $code"
ok "token flow: request without a token -> 401"

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H 'Authorization: Bearer wrong-token' "$BASE/sessions")"
[ "$code" = "401" ] || fail "token flow: wrong token -> expected 401, got $code"
ok "token flow: wrong token -> 401"

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Authorization: Bearer $TOKEN" "$BASE/sessions")"
[ "$code" = "200" ] || fail "token flow: bearer token -> expected 200, got $code"
ok "token flow: bearer token -> 200"

# --- spawn a session (real a-pi) -------------------------------------------
if [ "$QUICK" = "1" ]; then
  spawn_body="{\"workdir\":\"$TMP/work\",\"name\":\"$SESSION_NAME\"}"
else
  spawn_body="{\"workdir\":\"$TMP/work\",\"name\":\"$SESSION_NAME\",\"model\":\"e2e/e2e-stub\",\"prompt\":\"$PROMPT_MARKER\"}"
fi
resp="$(api -X POST -H 'Content-Type: application/json' -d "$spawn_body" "$BASE/sessions")" \
  || fail "spawn: POST /sessions request failed"
echo "$resp" | jget 'd.ok === true' | grep -qx true \
  || fail "spawn: POST /sessions returned error" "$(echo "$resp" | head -c 300)"
SPAWN_PID="$(echo "$resp" | jget 'd.pid')"
[ -n "$SPAWN_PID" ] && [ "$SPAWN_PID" != "undefined" ] || fail "spawn: no pid in response" "$resp"
ok "spawn: POST /sessions -> pid $SPAWN_PID (name $SESSION_NAME)"

# --- registration: the spoke dials in and reports connected -----------------
# Echoes the session id on stdout; succeeds only when a connected session with
# this run's unique name exists (so it can be polled with wait_for).
session_id_for_name() {
  local id
  id="$(api "$BASE/sessions" | jget "(d.sessions||[]).find(x => x.name === '$SESSION_NAME' && x.connected === true)?.id || ''")"
  [ -n "$id" ] && [ "$id" != "undefined" ] && printf '%s' "$id"
}
SID=""
reg_deadline=$(( $(date +%s) + 40 ))
while [ -z "$SID" ]; do
  SID="$(session_id_for_name || true)"
  if [ -z "$SID" ]; then
    if [ "$(date +%s)" -ge "$reg_deadline" ]; then
      api "$BASE/sessions" | head -c 600 >&2; echo >&2
      fail "registration: session never connected" "name $SESSION_NAME, pid $SPAWN_PID"
    fi
    sleep 0.25
  fi
done
ok "registration: connected via API (id $SID)"

# --- sensors ---------------------------------------------------------------
if [ "$QUICK" != "1" ]; then
  state="$(api "$BASE/sessions/$SID/state")"
  echo "$state" | jget 'd.ok === true' | grep -qx true \
    || fail "state sensor: GET /sessions/:id/state returned error" "$(echo "$state" | head -c 300)"
  ok "state sensor: get_state over the real spoke"
fi

# --- prompt delivery + assistant reply in the transcript --------------------
if [ "$QUICK" != "1" ]; then
  user_msg_seen() {
    api "$BASE/sessions/$SID/messages" | jget "(d.entries||[]).some(e => e.role === 'user' && (e.text||'').includes('$PROMPT_MARKER'))" | grep -qx true
  }
  wait_for 40 user_msg_seen || fail "prompt delivery: user message never reached the transcript" "marker $PROMPT_MARKER"
  ok "prompt delivered: user message in the transcript"

  assistant_msg_seen() {
    api "$BASE/sessions/$SID/messages" | jget "(d.entries||[]).some(e => e.role === 'assistant' && (e.text||'').includes('$REPLY_MARKER'))" | grep -qx true
  }
  wait_for 90 assistant_msg_seen || {
    api "$BASE/sessions/$SID/messages" | head -c 600 >&2; echo >&2
    fail "assistant reply: no assistant message in the transcript" "marker $REPLY_MARKER"
  }
  ok "assistant reply in the transcript"
fi

# --- session_stop ----------------------------------------------------------
stop_resp="$(api -X POST -H 'Content-Type: application/json' -d '{}' "$BASE/sessions/$SID/stop")"
echo "$stop_resp" | jget 'd.ok === true && d.stopped === true' | grep -qx true \
  || fail "session_stop: POST /sessions/:id/stop returned error" "$stop_resp"
STOPPED=1
ok "session_stop: hub-created process stopped"

gone() { ! kill -0 "$SPAWN_PID" 2>/dev/null; }
wait_for 10 gone || fail "session_stop: process $SPAWN_PID still alive after stop"
ok "session_stop: process exited"

# --- MCP layer scenario: spawn over MCP + notify to the parent ---------------
# Chain (all real: a-pi agents, mcp.mjs, the hub): the model stub makes the
# parent call session_spawn over MCP; the child's stub turn calls
# session_notify (no id — parent routing); the notification must show up in
# the hub feed and in the parent's transcript, and the parent must process it.
if [ "$QUICK" != "1" ]; then
  session_id_for() {
    api "$BASE/sessions" | jget "(d.sessions||[]).find(x => x.name === '$1' && x.connected === true)?.id || ''"
  }
  parent_spawn="$(api -X POST -H 'Content-Type: application/json' \
    -d "{\"workdir\":\"$TMP/work\",\"name\":\"$PARENT_NAME\",\"model\":\"e2e/e2e-stub\",\"prompt\":\"E2E-ORCH: you are the orchestrator; spawn a child agent and handle its report.\"}" \
    "$BASE/sessions")"
  echo "$parent_spawn" | jget 'd.ok === true' | grep -qx true \
    || fail "notify scenario: parent spawn failed" "$(echo "$parent_spawn" | head -c 300)"
  ok "notify scenario: parent spawned (pid $(echo "$parent_spawn" | jget 'd.pid'))"

  parent_id=""
  child_id=""
  reg_deadline=$(( $(date +%s) + 60 ))
  while [ -z "$child_id" ]; do
    parent_id="$(session_id_for "$PARENT_NAME" || true)"
    child_id="$(session_id_for "$CHILD_NAME" || true)"
    if [ -z "$child_id" ]; then
      if [ "$(date +%s)" -ge "$reg_deadline" ]; then
        api "$BASE/sessions" | head -c 600 >&2; echo >&2
        fail "notify scenario: the child (spawned over MCP) never connected" "parent=$parent_id"
      fi
      sleep 0.5
    fi
  done
  ok "notify scenario: the parent spawned the child over MCP (parent $parent_id, child $child_id)"

  notif_seen() {
    api "$BASE/notifications" | jget "(d.notifications||[]).some(n => (n.message||'').includes('$REPORT_MARKER'))" | grep -qx true
  }
  wait_for 60 notif_seen || fail "notify scenario: no notification in the hub feed" "marker $REPORT_MARKER"
  ok "notify scenario: session_notify reached the hub feed (child -> parent)"

  parent_notif_seen() {
    api "$BASE/sessions/$parent_id/messages" | jget "(d.entries||[]).some(e => (e.text||'').includes('[notify]') && (e.text||'').includes('$REPORT_MARKER'))" | grep -qx true
  }
  wait_for 60 parent_notif_seen || {
    api "$BASE/sessions/$parent_id/messages" | head -c 600 >&2; echo >&2
    fail "notify scenario: the parent transcript has no [notify] entry"
  }
  ok "notify scenario: [notify] delivered into the parent transcript"

  parent_ack_seen() {
    api "$BASE/sessions/$parent_id/messages" | jget "(d.entries||[]).some(e => e.role === 'assistant' && (e.text||'').includes('E2E-PARENT-ACK'))" | grep -qx true
  }
  wait_for 90 parent_ack_seen || fail "notify scenario: the parent agent never processed the notification"
  ok "notify scenario: the parent agent processed the notification (E2E-PARENT-ACK)"

  # Selective MCP: the model's tool list carries a-pi-hub tools and NO foreign ones.
  grep -q "mcp__a_pi_hub__session_notify" "$TMP/stub-tools.log" \
    || fail "spawn with MCP: a-pi-hub session_notify is not declared to the model"
  grep -q "mcp__a_pi_hub__session_spawn" "$TMP/stub-tools.log" \
    || fail "spawn with MCP: a-pi-hub session_spawn is not declared to the model"
  if grep -q "foreign.decoy" "$TMP/stub-tools.log"; then
    fail "spawn with MCP: foreign MCP tools leaked into the model's tool list"
  fi
  [ ! -e "$TMP/decoy-mark" ] || fail "spawn with MCP: the foreign MCP server was started"
  ok "spawn with MCP: a-pi-hub tools in, foreign MCP servers out (tool list + decoy never started)"

  # The token comes from ~/.config/a-pi-hub/env — no environment at all.
  mcp_file_out="$(env -i HOME="$TMP/home" PATH="$PATH" node --input-type=module -e "
import { McpClient } from 'file://$SCRIPT_DIR/mcp-client.mjs';
const c = new McpClient('$SCRIPT_DIR/mcp.mjs');
const r = await c.tool('hub_status', {});
c.close();
process.stdout.write(JSON.stringify(r));
")"
  echo "$mcp_file_out" | jget 'd.ok === true && d.service === "a-pi-hub"' | grep -qx true \
    || fail "token from file: hub_status failed without env tokens" "$mcp_file_out"
  ok "mcp.mjs takes the hub token from ~/.config/a-pi-hub/env (no env vars)"

  for id in "$child_id" "$parent_id"; do
    api -X POST -H 'Content-Type: application/json' -d '{}' "$BASE/sessions/$id/stop" >/dev/null 2>&1 || true
  done
fi

echo "ALL INTEGRATION TESTS PASSED"
