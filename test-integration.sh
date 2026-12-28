#!/usr/bin/env bash
# test-integration.sh — real end-to-end integration test: real `a-pi` (spoke)
# against a freshly started `hub.mjs`. Unlike test-hub.sh (fake spoke), this
# suite exercises the actual a-pi <-> hub integration: spawn over REST, spoke
# registration, prompt delivery, an assistant reply in the transcript, and
# session_stop — plus the bearer-token flow (401 without a token, 200 with).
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
STUB_PORT="$(free_port)"
if [ "$QUICK" != "1" ]; then
  mkdir -p "$TMP/agent" "$TMP/work" "$TMP/sessions"
  cat > "$TMP/stub.mjs" <<'STUB_EOF'
// Minimal OpenAI-compatible stub: POST <any>/chat/completions -> SSE stream.
import http from "node:http";
const marker = process.env.E2E_REPLY_MARKER || "e2e-reply";
const port = Number(process.argv[2]);
const server = http.createServer((req, res) => {
  if (req.method !== "POST" || !req.url.endsWith("/chat/completions")) {
    res.writeHead(404).end();
    return;
  }
  req.on("data", () => {});
  req.on("end", () => {
    res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache", Connection: "keep-alive" });
    const chunk = (delta, finish) => JSON.stringify({
      id: "cmpl-e2e", object: "chat.completion.chunk", created: Math.floor(Date.now() / 1000),
      model: "e2e-stub", choices: [{ index: 0, delta, finish_reason: finish }],
    });
    res.write(`data: ${chunk({ role: "assistant", content: marker }, null)}\n\n`);
    res.write(`data: ${chunk({}, "stop")}\n\n`);
    res.write("data: [DONE]\n\n");
    res.end();
  });
});
server.listen(port, "127.0.0.1", () => console.log("stub ready"));
STUB_EOF
  E2E_REPLY_MARKER="$REPLY_MARKER" node "$TMP/stub.mjs" "$STUB_PORT" &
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
else
  mkdir -p "$TMP/work" "$TMP/sessions" "$TMP/agent"
fi

# --- start the hub under test ----------------------------------------------
# Network mode (A_PI_HUB_PUBLIC_HOSTS set): the bearer token is mandatory for
# every private request — the same posture a tunneled deployment has, so the
# token flow below is the real one. Spokes still dial in over loopback with
# their per-process registration tokens.
PORT="$(free_port)"
BASE="http://127.0.0.1:$PORT"
A_PI_HUB_PORT="$PORT" \
A_PI_HUB_HOST=127.0.0.1 \
A_PI_HUB_PUBLIC_HOSTS=a-pi-e2e.invalid \
A_PI_HUB_API_TOKEN="$TOKEN" \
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

echo "ALL INTEGRATION TESTS PASSED"
