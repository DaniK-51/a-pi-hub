#!/usr/bin/env bash
# Smoke-тесты piHub: регистрация, action-роутинг, привязка токена к sessionId,
# обрывы (FIN/kill), UTF-8 на границе чанков, устойчивость к битому Host и spawn error.
set -euo pipefail

HUB_DIR="$(cd "$(dirname "$0")" && pwd)"
HUB="$HUB_DIR/hub.mjs"
TMP="$(mktemp -d)"
HUB_PID=""
cleanup() {
  if [ -n "$HUB_PID" ]; then kill "$HUB_PID" 2>/dev/null || true; fi
  wait 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

free_port() {
  node -e 'const net=require("node:net");const s=net.createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close();});'
}

PORT="$(free_port)"
mkdir -p "$TMP/sessions" "$TMP/work"
FAKE_SPOKE="$TMP/fake-spoke.mjs"

cat > "$FAKE_SPOKE" <<'FAKE_SPOKE_EOF'
#!/usr/bin/env node
// Фейковый hub-created spoke: регистрируется с PI_SPOKE_TOKEN, отвечает на actions,
// по SIGUSR1 отключает WS (не завершая процесс), по SIGUSR2 переподключается.
const url = process.env.PIHUB_URL;
const sid = process.env.PI_SPOKE_NAME || `fake-${process.pid}`;
let ws = null;
let paused = false;
let reconnectTimer = null;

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
      token: process.env.PI_SPOKE_TOKEN || undefined,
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
    if (msg.kind !== "action") return;
    const p = msg.params && typeof msg.params === "object" && !Array.isArray(msg.params) ? msg.params : {};
    let result;
    if (msg.action === "echo") result = { ok: true, echo: p };
    else if (msg.action === "get_state") result = { ok: true, state: { idle: true, model: "fake/model", pid: process.pid } };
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
connect();
FAKE_SPOKE_EOF
chmod +x "$FAKE_SPOKE"

PI_SPOKE_BIN="$FAKE_SPOKE" \
PI_SESSIONS_DIR="$TMP/sessions" \
PIHUB_PORT="$PORT" \
node "$HUB" >"$TMP/hub.log" 2>&1 &
HUB_PID=$!

for _ in $(seq 1 100); do
  if curl -sf "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
if ! curl -sf "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then
  echo "FAIL: hub did not start" >&2
  cat "$TMP/hub.log" >&2
  exit 1
fi

node --input-type=module - "$PORT" "$TMP" "$FAKE_SPOKE" <<'TEST_EOF'
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";

const PORT = Number(process.argv[2]);
const TMP = process.argv[3];
const FAKE_SPOKE = process.argv[4];
const BASE = `http://127.0.0.1:${PORT}`;

const pass = (name) => console.log(`ok - ${name}`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function req(method, path, body) {
  const res = await fetch(BASE + path, {
    method,
    headers: body !== undefined ? { "content-type": "application/json" } : undefined,
    body: body !== undefined ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch {}
  return { status: res.status, json, text };
}

async function waitFor(fn, { timeout = 3000, interval = 25, label = "condition" } = {}) {
  const start = Date.now();
  for (;;) {
    const v = await fn();
    if (v) return v;
    if (Date.now() - start > timeout) throw new Error(`timeout waiting for ${label}`);
    await sleep(interval);
  }
}

function connectSpoke({ sessionId, token, name = null }) {
  return new Promise((resolve, reject) => {
    let ws;
    try { ws = new WebSocket(`ws://127.0.0.1:${PORT}/spoke`); } catch (e) { return reject(e); }
    let settled = false;
    const handle = {
      ws,
      errors: [],
      closed: false,
      get lastError() { return this.errors[this.errors.length - 1]; },
      close() { try { ws.close(); } catch {} },
    };
    ws.onopen = () => {
      ws.send(JSON.stringify({
        kind: "register",
        sessionId,
        name,
        cwd: TMP,
        model: "test/model",
        pid: process.pid,
        token,
        state: { idle: true, model: "test/model" },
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
      let result;
      if (msg.action === "echo") result = { ok: true, echo: p };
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

function rawWsUpgrade(extraHeaders = "Host: localhost\r\n", path = "/spoke") {
  return new Promise((resolve, reject) => {
    const key = crypto.randomBytes(16).toString("base64");
    const sock = net.connect(PORT, "127.0.0.1", () => {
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

  basic.close();
  dup.close();
  badId.close();
  badTok.close();
  rogue.close();
  raceRogue.close();

  console.log("ALL HUB SMOKE TESTS PASSED");
} catch (e) {
  console.error("TEST FAILURE:", e?.stack || e);
  process.exit(1);
}
TEST_EOF
