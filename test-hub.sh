#!/usr/bin/env bash
# Smoke-тесты A-Pi-Hub: регистрация, action-роутинг, привязка токена к sessionId,
# обрывы (FIN/kill), UTF-8 на границе чанков, устойчивость к битому Host и spawn error.
# Плюс сетевая безопасность: bearer-авторизация REST, редактирование данных без
# токена, allowlist публичных имён/X-Forwarded-Host (туннель), токены WS-регистрации,
# rate-limit и lockout (второй хаб с жёсткими лимитами).
set -euo pipefail

HUB_DIR="$(cd "$(dirname "$0")" && pwd)"
HUB="$HUB_DIR/hub.mjs"
TMP="$(mktemp -d)"
HUB_PID=""
STRICT_PID=""
NET_PID=""
cleanup() {
  if [ -n "$HUB_PID" ]; then kill "$HUB_PID" 2>/dev/null || true; fi
  if [ -n "$STRICT_PID" ]; then kill "$STRICT_PID" 2>/dev/null || true; fi
  if [ -n "$NET_PID" ]; then kill "$NET_PID" 2>/dev/null || true; fi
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
const url = process.env.A_PI_HUB_URL;
const sid = process.env.A_PI_SPOKE_NAME || `fake-${process.pid}`;
let ws = null;
let paused = false;
let reconnectTimer = null;
let lastPrompt = null;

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
    } else if (msg.action === "get_state") result = {
      ok: true,
      state: { idle: true, model: "fake/model", pid: process.pid, lastPrompt, token: process.env.A_PI_HUB_TOKEN || null },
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
connect();
FAKE_SPOKE_EOF
chmod +x "$FAKE_SPOKE"

# Основной хаб: чистый локальный режим (без токенов/allowlist из окружения запуска).
env -u A_PI_HUB_TOKEN -u A_PI_HUB_API_TOKEN -u A_PI_HUB_SPOKE_TOKEN -u A_PI_HUB_PUBLIC_HOSTS \
A_PI_SPOKE_BIN="$FAKE_SPOKE" \
PI_SESSIONS_DIR="$TMP/sessions" \
A_PI_HUB_PORT="$PORT" \
node "$HUB" >"$TMP/hub.log" 2>&1 &
HUB_PID=$!

# Строгий хаб: сетевой режим (публичное имя), bearer-токен, общий токен spokes,
# жёсткие rate-limit/lockout и лимиты спавна.
env -u A_PI_HUB_TOKEN \
A_PI_SPOKE_BIN="$FAKE_SPOKE" \
PI_SESSIONS_DIR="$TMP/strict-sessions" \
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
A_PI_HUB_PORT="$NET_PORT" \
node "$HUB" >"$TMP/hub-net.log" 2>&1 &
NET_PID=$!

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

node --input-type=module - "$PORT" "$TMP" "$FAKE_SPOKE" "$STRICT_PORT" "$NET_PORT" <<'TEST_EOF'
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";

const PORT = Number(process.argv[2]);
const TMP = process.argv[3];
const FAKE_SPOKE = process.argv[4];
const STRICT_PORT = Number(process.argv[5]);
const NET_PORT = Number(process.argv[6]);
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

async function waitFor(fn, { timeout = 3000, interval = 25, label = "condition" } = {}) {
  const start = Date.now();
  for (;;) {
    const v = await fn();
    if (v) return v;
    if (Date.now() - start > timeout) throw new Error(`timeout waiting for ${label}`);
    await sleep(interval);
  }
}

function connectSpoke({ sessionId, token, name = null, model = "test/model", state = null, port = PORT }) {
  return new Promise((resolve, reject) => {
    let ws;
    try { ws = new WebSocket(`ws://127.0.0.1:${port}/spoke`); } catch (e) { return reject(e); }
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
        model,
        pid: process.pid,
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
      let result;
      if (msg.action === "echo") result = { ok: true, echo: p };
      else if (msg.action === "emit_event") {
        try { ws.send(JSON.stringify({ kind: "event", event: { kind: "test_event", data: p } })); } catch {}
        result = { ok: true };
      } else if (msg.action === "message") result = { ok: true };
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
