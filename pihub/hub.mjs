// hub.mjs — piHub: менеджер pi-сессий (hub-and-spoke).
//
// Умеет ДВА источника сессий:
//   1. Spokes  — pi-сессии с шимом, что сами подключились (WS /spoke): полное
//      управление (actions) + живые sensors.
//   2. Disk    — существующие pi-сессии на диске (~/.pi/agent/sessions/**): мониторинг
//      (транскрипт/состояние чтением файла).
//   3. Hub-created — pihub САМ спавнит новые pi-сессии (pi-spoke), они подключаются
//      как spokes; хаб держит их процессы.
//
// Доступ: HTTP REST (клиенты) + MCP (агенты). Actions/sensors = как в TUI pi.
//
// Протокол spoke<->hub: см. README.
// Запуск: node hub.mjs [--port 8788]

import http from "node:http";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import { spawn } from "node:child_process";

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const SESS_DIR = process.env.PI_SESSIONS_DIR || path.join(os.homedir(), ".pi/agent/sessions");
const PI_SPOKE = process.env.PI_SPOKE_BIN || path.join(os.homedir(), ".local/bin/pi-spoke");
const NODE_BIN = process.env.NODE_BIN || "node";

const MAX_BODY_BYTES = 1024 * 1024;          // 1 MiB на HTTP-тело
const MAX_WS_FRAME_BYTES = 8 * 1024 * 1024;  // 8 MiB на WS-кадр
const MAX_WS_MESSAGE_BYTES = 8 * 1024 * 1024;
const HEARTBEAT_INTERVAL_MS = 15000;
const HEARTBEAT_TIMEOUT_MS = 45000;
const MAX_EVENT_BYTES = 64 * 1024;

class HttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

const safeLog = (v) => String(v ?? "").replace(/[\r\n\t]/g, " ").slice(0, 200);

// ---------- минимальный WebSocket (серверная часть) ----------
const wsAccept = (k) => crypto.createHash("sha1").update(k + WS_GUID).digest("base64");
function wsEncode(opcode, payload = Buffer.alloc(0)) {
  const len = payload.length;
  let h;
  if (len < 126) { h = Buffer.alloc(2); h[1] = len; }
  else if (len < 65536) { h = Buffer.alloc(4); h[1] = 126; h.writeUInt16BE(len, 2); }
  else { h = Buffer.alloc(10); h[1] = 127; h.writeBigUInt64BE(BigInt(len), 2); }
  h[0] = 0x80 | opcode;
  return Buffer.concat([h, payload]);
}
class WsDecoder {
  constructor() { this.buf = Buffer.alloc(0); }
  push(chunk) {
    this.buf = this.buf.length ? Buffer.concat([this.buf, chunk]) : chunk;
    const frames = [];
    for (;;) {
      const b = this.buf;
      if (b.length < 2) break;
      const fin = (b[0] & 0x80) !== 0;
      if ((b[0] & 0x70) !== 0) throw new Error("ws: RSV bits set");
      const opcode = b[0] & 0x0f;
      const masked = (b[1] & 0x80) !== 0;
      let len = b[1] & 0x7f, off = 2;
      if (len === 126) {
        if (b.length < 4) break;
        len = b.readUInt16BE(2);
        off = 4;
      } else if (len === 127) {
        if (b.length < 10) break;
        const big = b.readBigUInt64BE(2);
        if (big > BigInt(MAX_WS_FRAME_BYTES)) throw new Error("ws: frame too large");
        len = Number(big);
        off = 10;
      }
      if (len > MAX_WS_FRAME_BYTES) throw new Error("ws: frame too large");
      if (opcode >= 0x8) {
        if (!fin) throw new Error("ws: fragmented control frame");
        if (len > 125) throw new Error("ws: control frame too large");
      }
      // Клиентские кадры по RFC 6455 обязаны быть замаскированы.
      if (!masked) throw new Error("ws: client frame not masked");
      const maskLen = 4;
      if (b.length < off + maskLen + len) break;
      const mask = b.subarray(off, off + 4);
      let payload = b.subarray(off + maskLen, off + maskLen + len);
      if (len > 0) {
        const out = Buffer.allocUnsafe(len);
        for (let i = 0; i < len; i++) out[i] = payload[i] ^ mask[i & 3];
        payload = out;
      } else {
        payload = Buffer.alloc(0);
      }
      frames.push({ fin, opcode, payload });
      this.buf = b.subarray(off + maskLen + len);
    }
    return frames;
  }
}

// ---------- состояние ----------
const sessions = new Map();   // sessionId -> live spoke {…, send, events, sse, pending, child?, socket?}
const spawned = new Map();    // pid -> {child, workdir, model, token}
const tokenToPid = new Map(); // token -> pid (только для hub-created процессов)
const sessionTokens = new Map(); // sessionId -> token (привязка при первой регистрации)
const diskCache = new Map();  // file -> {mtimeMs, size, data}
const BUF = 500;
let aidSeq = 0;

function rejectPending(s, reason) {
  if (!s || !s.pending) return;
  for (const [aid, entry] of s.pending) {
    try { clearTimeout(entry.timer); } catch {}
    s.pending.delete(aid);
    try { entry.resolve({ ok: false, error: reason }); } catch {}
  }
}

// ---------- разбор сессий на диске ----------
function parseSessionFile(file) {
  let st;
  try { st = fs.statSync(file); } catch { return null; }
  const cached = diskCache.get(file);
  if (cached && cached.mtimeMs === st.mtimeMs && cached.size === st.size) return cached.data;

  let raw;
  try { raw = fs.readFileSync(file, "utf8"); } catch { return null; }
  const lines = raw.split("\n");
  let header = null, model = null, thinking = null;
  const msgs = [];
  for (const line of lines) {
    if (!line) continue;
    let d; try { d = JSON.parse(line); } catch { continue; }
    if (d.type === "session" && !header) header = { id: d.id, cwd: d.cwd, timestamp: d.timestamp };
    else if (d.type === "model_change") model = d.modelId ? `${d.provider}/${d.modelId}` : model;
    else if (d.type === "thinking_level_change") thinking = d.thinkingLevel;
    else if (d.type === "message" && d.message) {
      const m = d.message;
      let text = "";
      const c = m.content;
      if (typeof c === "string") text = c;
      else if (Array.isArray(c)) text = c.map((b) => (b?.type === "text" ? b.text : b?.type === "toolcall" ? `[tool:${b.toolName}]` : b?.type === "thinking" ? "[think]" : "")).join("");
      msgs.push({ role: m.role, text: (text || "").slice(0, 300) });
    }
  }
  const data = {
    id: header?.id || path.basename(file).replace(/\.jsonl$/, "").split("_").pop(),
    cwd: header?.cwd || null,
    model, thinking,
    messageCount: msgs.length,
    lastMessage: msgs[msgs.length - 1] || null,
    file, lastActivity: st.mtimeMs,
  };
  diskCache.set(file, { mtimeMs: st.mtimeMs, size: st.size, data });
  return data;
}

function discoverDiskSessions() {
  const out = [];
  const seen = new Set();
  if (!fs.existsSync(SESS_DIR)) return out;
  for (const dir of fs.readdirSync(SESS_DIR)) {
    const full = path.join(SESS_DIR, dir);
    let entries; try { entries = fs.readdirSync(full); } catch { continue; }
    for (const f of entries) {
      if (!f.endsWith(".jsonl")) continue;
      const file = path.join(full, f);
      seen.add(file);
      const s = parseSessionFile(file);
      if (s) out.push(s);
    }
  }
  for (const key of diskCache.keys()) {
    if (!seen.has(key)) diskCache.delete(key);
  }
  out.sort((a, b) => b.lastActivity - a.lastActivity);
  return out;
}

function liveView(s) {
  const state = s.state || {};
  return {
    source: s.child ? "hub-created" : "spoke",
    connected: s.connected,
    id: s.id, name: s.name, cwd: s.cwd, model: s.model, pid: s.pid,
    state,
    lastActivity: s.lastActivity || Date.now(),
  };
}

function mergedSessions() {
  const byId = new Map();
  for (const s of discoverDiskSessions()) {
    byId.set(s.id, { source: "disk", connected: false, ...s });
  }
  for (const s of sessions.values()) {
    byId.set(s.id, liveView(s));
  }
  return [...byId.values()].sort((a, b) => (b.lastActivity || 0) - (a.lastActivity || 0));
}

function findSession(id) {
  const live = sessions.get(id);
  if (live) return { kind: "live", s: live };
  const disk = discoverDiskSessions().find((x) => x.id === id);
  if (disk) return { kind: "disk", s: disk };
  return null;
}

function sendAction(s, action, params = {}) {
  return new Promise((resolve) => {
    if (!s || typeof s.send !== "function" || !s.connected) return resolve({ ok: false, error: "not connected" });
    const aid = `a${++aidSeq}`;
    const timer = setTimeout(() => {
      const entry = s.pending.get(aid);
      if (entry) {
        s.pending.delete(aid);
        entry.resolve({ ok: false, error: "timeout" });
      }
    }, 120000);
    timer.unref?.();
    s.pending.set(aid, { resolve, timer });
    try {
      s.send({ kind: "action", aid, action, params });
    } catch {
      clearTimeout(timer);
      s.pending.delete(aid);
      resolve({ ok: false, error: "send failed" });
    }
  });
}
function broadcastSse(s, obj) {
  const line = `data: ${JSON.stringify(obj)}\n\n`;
  for (const res of s.sse) {
    try {
      if (res.writableEnded) { s.sse.delete(res); continue; }
      res.write(line);
    } catch {
      s.sse.delete(res);
    }
  }
}

// ---------- создание сессии хабом ----------
function cleanupChild(child, token) {
  if (child?.pid !== undefined) {
    const sp = spawned.get(child.pid);
    if (sp?.sessionId && sp.token && sessionTokens.get(sp.sessionId) === sp.token) {
      sessionTokens.delete(sp.sessionId);
    }
    spawned.delete(child.pid);
  }
  if (token) tokenToPid.delete(token);
}

function killChildGroup(child) {
  if (!child || child.pid === undefined) return;
  try { process.kill(-child.pid); } catch {
    try { child.kill(); } catch {}
  }
}

function spawnSession(opts = {}) {
  if (!opts || typeof opts !== "object" || Array.isArray(opts)) {
    return Promise.resolve({ ok: false, error: "options must be a JSON object" });
  }
  for (const key of ["workdir", "system_prompt", "model", "name"]) {
    if (opts[key] !== undefined && typeof opts[key] !== "string") {
      return Promise.resolve({ ok: false, error: `${key} must be a string` });
    }
  }
  const workdir = opts.workdir || process.cwd();
  try {
    if (!fs.statSync(workdir).isDirectory()) {
      return Promise.resolve({ ok: false, error: `workdir is not a directory: ${workdir}` });
    }
  } catch {
    return Promise.resolve({ ok: false, error: `workdir does not exist: ${workdir}` });
  }
  // headless-режим --mode rpc: без TTY, живёт и управляем; расширение подключается по WS
  const args = ["--mode", "rpc", "--no-mcp"];
  if (opts.system_prompt) args.push("--append-system-prompt", opts.system_prompt);
  if (opts.model) args.push("--model", opts.model);
  if (opts.name) args.push("--name", opts.name);
  // child env: гарантируем свежий node (хаб может работать под systemd с минимальным PATH,
  // где системный node слишком стар для pi). Кладём в PATH директорию node самого хаба.
  const nodeDir = path.dirname(process.execPath);
  const hubHost = HOST === "0.0.0.0" || HOST === "::" ? "127.0.0.1" : HOST;
  const token = crypto.randomBytes(16).toString("hex");
  const env = {
    ...process.env,
    PATH: nodeDir + ":" + (process.env.PATH || ""),
    HOME: process.env.HOME || os.homedir(),
    PIHUB_URL: `ws://${hubHost}:${PORT}/spoke`,
    PI_SPOKE_TOKEN: token,
  };
  if (opts.name) env.PI_SPOKE_NAME = opts.name;

  let child;
  try {
    child = spawn(PI_SPOKE, args, { cwd: workdir, env, detached: true, stdio: ["pipe", "ignore", "ignore"] });
  } catch (e) {
    return Promise.resolve({ ok: false, error: `spawn failed: ${e?.message || String(e)}` });
  }
  child.stdin?.on("error", () => {}); // EPIPE при выходе ребёнка — не ронять хаб

  return new Promise((resolve) => {
    let settled = false;
    child.on("error", (err) => {
      const msg = err?.message || String(err);
      cleanupChild(child, token);
      if (!settled) {
        settled = true;
        resolve({ ok: false, error: `spawn failed: ${msg}` });
      } else {
        console.error(`[pihub] child error: ${safeLog(msg)}`);
      }
    });
    child.once("spawn", () => {
      if (settled) { cleanupChild(child, token); return; }
      settled = true;
      spawned.set(child.pid, { child, workdir, model: opts.model || null, token });
      tokenToPid.set(token, child.pid);
      resolve({
        ok: true,
        pid: child.pid,
        workdir,
        model: opts.model || null,
        note: "сессия подключится к хабу как spoke",
      });
    });
    child.on("exit", (code, signal) => {
      console.log(`[pihub] child exit pid=${safeLog(child.pid)} code=${safeLog(code)} signal=${safeLog(signal)}`);
      cleanupChild(child, token);
    });
  });
}

// ---------- HTTP (клиенты) ----------
function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    let done = false;
    const fail = (status, message) => {
      if (done) return;
      done = true;
      reject(new HttpError(status, message));
    };
    const onData = (chunk) => {
      if (done) return;
      size += chunk.length;
      if (size > MAX_BODY_BYTES) {
        fail(413, "request body too large");
        try { req.resume(); } catch {}
        return;
      }
      chunks.push(chunk);
    };
    const onEnd = () => {
      if (done) return;
      done = true;
      const s = Buffer.concat(chunks).toString("utf8").trim();
      if (!s) return resolve({});
      let parsed;
      try { parsed = JSON.parse(s); } catch { return reject(new HttpError(400, "invalid JSON body")); }
      if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
        return reject(new HttpError(400, "JSON body must be an object"));
      }
      resolve(parsed);
    };
    req.on("data", onData);
    req.on("end", onEnd);
    req.on("error", () => fail(400, "request error"));
    req.on("aborted", () => fail(400, "request aborted"));
  });
}

const server = http.createServer(async (req, res) => {
  const json = (code, obj) => {
    if (res.writableEnded) return;
    const b = JSON.stringify(obj);
    res.writeHead(code, { "Content-Type": "application/json; charset=utf-8", "Content-Length": Buffer.byteLength(b) });
    res.end(b);
  };
  let url, parts;
  try {
    // Фиксированный base: заголовок Host контролируется клиентом и не должен ломать разбор URL.
    url = new URL(req.url || "/", "http://localhost");
    parts = url.pathname.split("/").filter(Boolean).map(decodeURIComponent);
  } catch {
    return json(400, { ok: false, error: "bad request url" });
  }

  try {
    if (req.method === "GET" && url.pathname === "/health") return json(200, { ok: true, service: "pihub", live: sessions.size });
    if (req.method === "GET" && url.pathname === "/sessions") return json(200, { ok: true, sessions: mergedSessions() });

    // создать сессию
    if (req.method === "POST" && url.pathname === "/sessions") {
      const body = await readJsonBody(req);
      const r = await spawnSession(body);
      return json(r.ok ? 200 : 400, r);
    }

    if (parts[0] === "sessions" && parts[1]) {
      const id = parts[1];
      // hub-created stop
      if (req.method === "POST" && parts[2] === "stop") {
        const live = sessions.get(id);
        const sp = live?.child ? spawned.get(live.child.pid) : null;
        if (sp) {
          killChildGroup(sp.child);
          cleanupChild(sp.child, sp.token);
        }
        return json(200, { ok: true, stopped: !!sp, id });
      }

      const found = findSession(id);
      if (!found) return json(404, { ok: false, error: "no such session" });

      // SSE для живых spokes
      if (req.method === "GET" && parts[2] === "events" && found.kind === "live") {
        const s = found.s;
        res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache", Connection: "keep-alive" });
        res.write(`data: ${JSON.stringify({ kind: "hello", id: s.id })}\n\n`);
        for (const e of s.events.slice(-50)) res.write(`data: ${JSON.stringify({ kind: "event", event: e })}\n\n`);
        s.sse.add(res);
        req.on("close", () => s.sse.delete(res));
        return;
      }

      if (req.method === "GET" && !parts[2]) {
        if (found.kind === "live") return json(200, { ok: true, ...liveView(found.s) });
        return json(200, { ok: true, source: "disk", connected: false, ...found.s });
      }

      if (req.method === "GET" && parts[2] === "state") {
        if (found.kind === "live") return json(200, await sendAction(found.s, "get_state"));
        return json(200, { ok: true, state: { model: found.s.model, thinkingLevel: found.s.thinking, cwd: found.s.cwd, messageCount: found.s.messageCount, idle: null } });
      }
      if ((req.method === "GET" && parts[2] === "messages") || (req.method === "POST" && parts[2] === "get_messages")) {
        if (found.kind === "live") return json(200, await sendAction(found.s, "get_messages"));
        const p = parseSessionFile(found.s.file);
        if (!p) return json(404, { ok: false, error: "session file not readable" });
        return json(200, { ok: true, count: p.messageCount, entries: p.lastMessage ? [p.lastMessage] : [] });
      }
      // actions — только для живых spokes
      if (req.method === "POST" && parts[2]) {
        if (found.kind !== "live") return json(400, { ok: false, error: "session not connected (disk-only); actions require a live spoke" });
        if (!/^[a-z][a-z0-9_]{0,63}$/.test(parts[2])) return json(400, { ok: false, error: "invalid action name" });
        const body = await readJsonBody(req);
        return json(200, await sendAction(found.s, parts[2], body));
      }
    }
    return json(404, { ok: false, error: "not found" });
  } catch (e) {
    if (e instanceof HttpError) return json(e.status, { ok: false, error: e.message });
    return json(500, { ok: false, error: safeLog(e?.message || String(e)) });
  }
});

// ---------- WS (spokes: pi-сессии дозваниваются) ----------
function rejectUpgrade(socket, status = 400, extraHeaders = "") {
  const reason = status === 426 ? "Upgrade Required" : status === 400 ? "Bad Request" : "Error";
  try {
    socket.end(`HTTP/1.1 ${status} ${reason}\r\nConnection: close\r\n${extraHeaders}Content-Length: 0\r\n\r\n`);
  } catch {
    try { socket.destroy(); } catch {}
  }
}

function validateSessionId(v) {
  return typeof v === "string" && /^[A-Za-z0-9._:@-]{1,128}$/.test(v);
}

server.on("upgrade", (req, socket) => {
  socket.on("error", () => {});
  try {
    // Как и в HTTP-обработчике: не используем клиентский Host для base URL.
    const url = new URL(req.url || "/", "http://localhost");
    const key = req.headers["sec-websocket-key"];
    const upgrade = String(req.headers.upgrade || "").toLowerCase();
    const connection = String(req.headers.connection || "").toLowerCase();
    const version = String(req.headers["sec-websocket-version"] || "");
    if (url.pathname !== "/spoke" || typeof key !== "string" || !key || key.length > 200) {
      return rejectUpgrade(socket, 400);
    }
    if (upgrade !== "websocket" || !connection.split(/\s*,\s*/).includes("upgrade")) {
      return rejectUpgrade(socket, 400);
    }
    if (version !== "13") {
      return rejectUpgrade(socket, 426, "Sec-WebSocket-Version: 13\r\n");
    }
    socket.write(
      "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
      `Sec-WebSocket-Accept: ${wsAccept(key)}\r\n\r\n`,
    );
  } catch {
    return rejectUpgrade(socket, 400);
  }

  const dec = new WsDecoder();
  let sid = null;
  let mySession = null;
  let closed = false;
  let lastActivity = Date.now();
  let fragOpcode = 0;
  let fragments = [];
  let fragBytes = 0;

  const sendRawFrame = (buf) => {
    if (socket.destroyed) return;
    try { socket.write(buf); } catch { try { socket.destroy(); } catch {} }
  };
  const send = (obj) => {
    if (socket.destroyed) return;
    try { socket.write(wsEncode(0x1, Buffer.from(JSON.stringify(obj)))); } catch { try { socket.destroy(); } catch {} }
  };
  const closeProto = (code = 1002) => {
    try { socket.write(wsEncode(0x8, Buffer.from([(code >> 8) & 0xff, code & 0xff]))); } catch {}
    try { socket.destroy(); } catch {}
  };

  const cleanup = () => {
    if (closed) return;
    closed = true;
    clearInterval(heartbeat);
    try { socket.setTimeout(0); } catch {}
    if (mySession) {
      rejectPending(mySession, "disconnected");
      if (sessions.get(mySession.id) === mySession) {
        mySession.connected = false;
        mySession.socket = null;
        console.log(`[pihub] disconnected: ${safeLog(mySession.id)}`);
      }
    }
  };

  const heartbeat = setInterval(() => {
    if (socket.destroyed) return;
    if (Date.now() - lastActivity > HEARTBEAT_TIMEOUT_MS) {
      try { socket.destroy(); } catch {}
      return;
    }
    send({ kind: "ping", t: Date.now() });
  }, HEARTBEAT_INTERVAL_MS);
  heartbeat.unref?.();
  socket.setTimeout(HEARTBEAT_TIMEOUT_MS, () => { try { socket.destroy(); } catch {} });

  const handleMessage = (msg) => {
    if (!msg || typeof msg !== "object" || Array.isArray(msg)) return;
    if (msg.kind === "ping") { send({ kind: "pong", t: msg.t }); return; }
    if (msg.kind === "pong") return;

    if (msg.kind === "register") {
      if (sid) { send({ kind: "error", error: "already registered" }); return; }
      if (!validateSessionId(msg.sessionId)) {
        send({ kind: "error", error: "invalid sessionId" });
        try { socket.end(); } catch {}
        return;
      }
      let sp = null;
      let token = null;
      if (msg.token !== undefined) {
        if (typeof msg.token !== "string" || !msg.token || msg.token.length > 128) {
          send({ kind: "error", error: "invalid token" });
          try { socket.end(); } catch {}
          return;
        }
        token = msg.token;
        const pid = tokenToPid.get(token);
        sp = pid !== undefined ? spawned.get(pid) || null : null;
        if (!sp) {
          send({ kind: "error", error: "unknown token" });
          try { socket.end(); } catch {}
          return;
        }
      }
      const newSid = msg.sessionId;
      const boundToken = sessionTokens.get(newSid) || null;
      // Для sessionId, уже привязанного к токену (hub-created), требуется тот же токен.
      if (boundToken && token !== boundToken) {
        send({ kind: "error", error: token ? "token does not match session id" : "session id requires token" });
        try { socket.end(); } catch {}
        return;
      }
      const existing = sessions.get(newSid);
      if (existing) {
        // Совпадающий токен (переподключение) или токен-держатель против безтокенной
        // регистрации всегда выигрывает; иначе занятый id не перехватываем.
        const sameToken = !!token && existing.token === token;
        const tokenWins = !!token && !existing.token;
        if (existing.connected && existing.socket && existing.socket !== socket && !sameToken && !tokenWins) {
          send({ kind: "error", error: "session id already connected" });
          try { socket.end(); } catch {}
          return;
        }
        rejectPending(existing, "replaced");
        for (const sseRes of existing.sse) { try { sseRes.end(); } catch {} }
        existing.sse.clear();
        try { existing.socket?.destroy(); } catch {}
      }
      if (token) sessionTokens.set(newSid, token);

      const reportedPid = Number.isInteger(msg.pid) && msg.pid > 0 ? msg.pid : null;
      const session = {
        id: newSid,
        name: typeof msg.name === "string" ? msg.name.slice(0, 200) : null,
        cwd: typeof msg.cwd === "string" ? msg.cwd.slice(0, 1024) : null,
        model: typeof msg.model === "string" ? msg.model.slice(0, 200) : null,
        pid: sp?.child?.pid ?? reportedPid,
        connected: true,
        state: msg.state && typeof msg.state === "object" && !Array.isArray(msg.state) ? msg.state : {},
        events: [], sse: new Set(), pending: new Map(), send, socket,
        child: sp?.child || null,
        token,
        lastActivity: Date.now(),
      };
      sid = newSid;
      mySession = session;
      sessions.set(sid, session);
      if (sp) sp.sessionId = sid;
      console.log(`[pihub] registered: ${safeLog(sid)} (${safeLog(session.name || "-")}) ${safeLog(session.model || "-")}${sp ? " [hub-created]" : ""}`);
      return;
    }

    if (!sid) return;
    const s = sessions.get(sid);
    if (!s || s !== mySession) return;

    if (msg.kind === "event") {
      if (!msg.event || typeof msg.event !== "object") return;
      let eventSize;
      try { eventSize = JSON.stringify(msg.event).length; } catch { return; }
      if (eventSize > MAX_EVENT_BYTES) return;
      s.events.push(msg.event);
      if (s.events.length > BUF) s.events.shift();
      s.lastActivity = Date.now();
      broadcastSse(s, { kind: "event", event: msg.event });
    } else if (msg.kind === "state") {
      if (!msg.state || typeof msg.state !== "object" || Array.isArray(msg.state)) return;
      s.state = msg.state;
      s.lastActivity = Date.now();
      broadcastSse(s, { kind: "state", state: msg.state });
    } else if (msg.kind === "ack") {
      const entry = typeof msg.aid === "string" ? s.pending.get(msg.aid) : null;
      if (!entry) return;
      clearTimeout(entry.timer);
      s.pending.delete(msg.aid);
      s.lastActivity = Date.now();
      const result = msg.result && typeof msg.result === "object" && !Array.isArray(msg.result)
        ? msg.result
        : { ok: false, error: "malformed action ack" };
      entry.resolve(result);
    }
  };

  const handleText = (payload) => {
    let msg;
    try { msg = JSON.parse(payload.toString("utf8")); } catch { return; }
    handleMessage(msg);
  };

  socket.on("data", (chunk) => {
    lastActivity = Date.now();
    let frames;
    try {
      frames = dec.push(chunk);
    } catch {
      closeProto(1002);
      return;
    }
    for (const f of frames) {
      if (f.opcode === 0x8) { try { socket.write(wsEncode(0x8)); } catch {} socket.destroy(); return; }
      if (f.opcode === 0x9) { sendRawFrame(wsEncode(0xa, f.payload)); continue; }
      if (f.opcode === 0xa) continue;
      if (f.opcode === 0x0) {
        if (!fragOpcode) { closeProto(1002); return; }
        fragBytes += f.payload.length;
        if (fragBytes > MAX_WS_MESSAGE_BYTES) { closeProto(1009); return; }
        fragments.push(f.payload);
        if (f.fin) {
          const op = fragOpcode;
          const full = Buffer.concat(fragments);
          fragOpcode = 0; fragments = []; fragBytes = 0;
          if (op === 0x1) handleText(full);
        }
        continue;
      }
      if (f.opcode === 0x1 || f.opcode === 0x2) {
        if (fragOpcode) { closeProto(1002); return; }
        if (f.fin) {
          if (f.opcode === 0x1) handleText(f.payload);
        } else {
          fragOpcode = f.opcode;
          fragments = [f.payload];
          fragBytes = f.payload.length;
          if (fragBytes > MAX_WS_MESSAGE_BYTES) { closeProto(1009); return; }
        }
        continue;
      }
      closeProto(1002);
      return;
    }
  });
  socket.on("close", cleanup);
  // На upgrade-сокете после FIN/краша close может не прийти, а end приходит сразу.
  socket.on("end", () => { cleanup(); try { socket.destroy(); } catch {} });
  socket.on("error", () => { cleanup(); try { socket.destroy(); } catch {} });
});

// ---------- старт ----------
const args = process.argv.slice(2);
const portArg = args.indexOf("--port");
let rawPort;
if (portArg >= 0) {
  rawPort = args[portArg + 1];
  if (rawPort === undefined || rawPort.startsWith("--")) {
    console.error("[pihub] --port requires a numeric value");
    process.exit(1);
  }
} else {
  rawPort = process.env.PIHUB_PORT || "8788";
}
const PORT = Number(rawPort);
if (!Number.isInteger(PORT) || PORT < 1 || PORT > 65535) {
  console.error(`[pihub] invalid port: ${safeLog(rawPort)}`);
  process.exit(1);
}
const HOST = process.env.PIHUB_HOST || "127.0.0.1";

let shuttingDown = false;
function shutdown() {
  if (shuttingDown) return;
  shuttingDown = true;
  for (const sp of spawned.values()) killChildGroup(sp.child);
  spawned.clear();
  tokenToPid.clear();
  for (const s of sessions.values()) {
    rejectPending(s, "hub shutting down");
    try { s.socket?.destroy(); } catch {}
    for (const res of s.sse) { try { res.end(); } catch {} }
  }
  try { server.close(); } catch {}
  try { server.closeAllConnections?.(); } catch {}
  setTimeout(() => process.exit(0), 300).unref?.();
  // Если таймер unref'нут, а сервер уже закрыт — выходим сразу после закрытия.
  server.once("close", () => process.exit(0));
}
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);

server.listen(PORT, HOST, () => {
  console.log(`[pihub] manager on http://${HOST}:${PORT}`);
  console.log(`[pihub] spokes connect: ws://${HOST}:${PORT}/spoke`);
  console.log(`[pihub] sessions dir: ${SESS_DIR}`);
});
