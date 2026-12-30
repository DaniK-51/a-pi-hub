// hub.mjs — A-Pi-Hub: менеджер pi-сессий (hub-and-spoke).
//
// Умеет ДВА источника сессий:
//   1. Spokes  — pi-сессии с шимом, что сами подключились (WS /spoke): полное
//      управление (actions) + живые sensors.
//   2. Disk    — существующие pi-сессии на диске (~/.pi/agent/sessions/**): мониторинг
//      (транскрипт/состояние чтением файла).
//   3. Hub-created — a-pi-hub САМ спавнит новые pi-сессии (spoke на базе a-pi), они подключаются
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
// What the hub spawns: bare `a-pi` (the pi fork with builtin spoke — it dials
// the hub back over WS on its own; no launcher in between). A_PI_BIN points at
// the a-pi binary; A_PI_SPOKE_BIN is a deprecated legacy override kept only for
// setups still running the old `a-pi-spoke` launcher (pre-builtin-spoke a-pi).
// A bare target name is looked up on the hub's PATH first (as the contract says:
// "a-pi from PATH"), with one fallback — the directory of the hub's own node
// (npm global installs live next to it; a systemd PATH may not carry it).
// Unresolvable names are passed to spawn as-is (ENOENT surfaces as an honest
// "spawn failed" with a hint).
function resolveSpawnTarget() {
  const target = process.env.A_PI_BIN || process.env.A_PI_SPOKE_BIN || "a-pi";
  if (target.includes("/") || target.includes("\\")) return target;
  const dirs = (process.env.PATH || "").split(path.delimiter).filter(Boolean);
  dirs.push(path.dirname(process.execPath));
  for (const dir of dirs) {
    const candidate = path.join(dir, target);
    try {
      if (!fs.statSync(candidate).isFile()) continue;
      fs.accessSync(candidate, fs.constants.X_OK);
      return candidate;
    } catch { /* not here / not executable — try the next directory */ }
  }
  return target;
}
const NODE_BIN = process.env.NODE_BIN || "node";

const MAX_BODY_BYTES = 1024 * 1024;          // 1 MiB на HTTP-тело
const MAX_WS_FRAME_BYTES = 8 * 1024 * 1024;  // 8 MiB на WS-кадр
const MAX_WS_MESSAGE_BYTES = 8 * 1024 * 1024;
const HEARTBEAT_INTERVAL_MS = 15000;
const HEARTBEAT_TIMEOUT_MS = 45000;
const MAX_EVENT_BYTES = 64 * 1024;
// Message queue for sessions with no live spoke (queue:true on message/follow_up):
// delivered on the next registration (e.g. after resume).
const QUEUE_MAX_ITEMS = 32;
const QUEUE_MAX_TOTAL_CHARS = 1000000;
const QUEUE_TTL_MS = 24 * 60 * 60 * 1000;
const QUEUEABLE_ACTIONS = new Set(["message", "follow_up"]);
// Notifications (session_notify): a gentle, marked message to another session.
// Delivery reuses the queue above and the follow_up spoke action, which never
// interrupts the recipient's current turn (see deliverNotification).
const NOTIFY_MARKER = "[notify]";
const NOTIFY_MAX_CHARS = 8000;
const NOTIFICATIONS_MAX = 500;
// session_wait (POST /wait): a bounded long-poll woken by hub events plus one
// shared lazy sweep (for disk-side changes) — no per-waiter busy polling.
const WAIT_DEFAULT_MS = 60000;
const WAIT_MAX_MS = 600000;
const WAITERS_MAX = 64;
// Spawn MCP posture for hub-created processes (A_PI_HUB_SPAWN_MCP):
//   "only" (default) — only the a-pi-hub server connects: the hub hands the
//     child a private agent profile (PI_CODING_AGENT_DIR) whose mcp.json
//     defines exactly one server; the user's other servers (figma/colab/...)
//     never connect to hub-created processes.
//   "off"  — --no-mcp (no MCP at all, the pre-MCP-layer behavior).
//   "all"  — the child sees the user's own mcp.json unchanged.
const SPAWN_MCP_MODES = new Set(["only", "off", "all"]);
const SPAWN_MCP = (() => {
  const v = String(process.env.A_PI_HUB_SPAWN_MCP || "only").toLowerCase();
  if (!SPAWN_MCP_MODES.has(v)) {
    console.warn(`[a-pi-hub] ignoring invalid A_PI_HUB_SPAWN_MCP=${safeLog(v)} (using "only")`);
    return "only";
  }
  return v;
})();
// Kept in sync with SERVER_INFO.version in mcp.mjs (the release tag matches both).
const HUB_VERSION = "0.1.3";
const MCP_MJS = path.join(path.dirname(new URL(import.meta.url).pathname), "mcp.mjs");
// Orphans & auto-resume (a hub restart must not kill agents):
//   A_PI_HUB_ORPHANS=keep (default) — children outlive the hub; the spawn
//     state file keeps their registration tokens, so the next hub adopts
//     reconnecting orphans (and auto-resumes the ones that died meanwhile).
//   A_PI_HUB_ORPHANS=kill — the old behavior: SIGTERM to every child at
//     shutdown (and the state records are dropped).
//   A_PI_HUB_AUTO_RESUME=off — do not respawn dead hub-created sessions at
//     startup (orphans that died while the hub was down).
const ORPHANS_MODES = new Set(["keep", "kill"]);
const ORPHANS = (() => {
  const v = String(process.env.A_PI_HUB_ORPHANS || "keep").toLowerCase();
  if (!ORPHANS_MODES.has(v)) {
    console.warn(`[a-pi-hub] ignoring invalid A_PI_HUB_ORPHANS=${safeLog(v)} (using "keep")`);
    return "keep";
  }
  return v;
})();
const AUTO_RESUME = String(process.env.A_PI_HUB_AUTO_RESUME || "on").toLowerCase() !== "off";
// Hub state (spawn records with registration tokens -> mode 0600, never logged).
// One file per port: a restart on the same port finds its own records, and two
// hubs on different ports never clobber each other's state.
const STATE_FILE = process.env.A_PI_HUB_STATE_FILE || path.join(os.homedir(), ".config", "a-pi-hub", `spawn-state-${resolveStatePort()}.json`);
function resolveStatePort() {
  const i = process.argv.indexOf("--port");
  const raw = i >= 0 ? process.argv[i + 1] : (process.env.A_PI_HUB_PORT || "8788");
  const n = Number(raw);
  return Number.isInteger(n) && n >= 1 && n <= 65535 ? n : 8788;
}
// Restrictive flags replayed on resume (a subset of RESUME_FLAGS from a-pi
// cli/args.ts): without them a resumed session would get a different set of
// tools/system prompt than the one it ran with. Extension/MCP flags are
// excluded: the spoke channel (--extension, --no-mcp) belongs to the hub.
const RESUME_VALUE_FLAGS = new Set([
  "--tools", "-t", "--exclude-tools", "-xt", "--skill", "--prompt-template",
  "--theme", "--system-prompt", "--append-system-prompt", "--models",
]);
const RESUME_BOOL_FLAGS = new Set([
  "--no-tools", "-nt", "--no-builtin-tools", "-nbt", "--no-skills", "-ns",
  "--no-prompt-templates", "-np", "--no-themes", "--no-context-files", "-nc",
  "--approve", "-a", "--no-approve", "-na",
]);
const MAX_RESUME_FLAGS = 32;
const MAX_RESUME_FLAG_CHARS = 4096;
// Контракт entry для /messages (общий с a-pi/spoke summarizeEntry):
// {type, role, id, preview (<=200), text (<=200000)}; артефакты [think]/[tool:*] зачищены.
const ENTRY_PREVIEW_CHARS = 200;
const ENTRY_MAX_TEXT_CHARS = 200000;

class HttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

const safeLog = (v) => String(v ?? "").replace(/[\r\n\t]/g, " ").slice(0, 200);

// 401s carry the hint a newcomer needs and log it once (UX audit C4).
const AUTH_TOKEN_HINT = " (the API token is A_PI_HUB_API_TOKEN in ~/.config/a-pi-hub/env)";
let authHintLogged = false;
function auth401(message) {
  if (!authHintLogged) {
    authHintLogged = true;
    console.warn(`[a-pi-hub] 401 ${safeLog(message)} — the API token lives in ~/.config/a-pi-hub/env (A_PI_HUB_API_TOKEN)`);
  }
  throw new HttpError(401, message + AUTH_TOKEN_HINT);
}

// ---------- сеть/безопасность: bearer-авторизация REST, allowlist публичных
// имён (туннель), rate-limit/lockout, токены WS-регистрации ----------
function intEnv(name, def, min = 0) {
  const raw = process.env[name];
  if (raw === undefined || raw === "") return def;
  const n = Number(raw);
  if (!Number.isSafeInteger(n) || n < min) {
    console.warn(`[a-pi-hub] ignoring invalid ${name}=${safeLog(raw)} (using ${def})`);
    return def;
  }
  return n;
}

// REST-токен хаба. A_PI_HUB_API_TOKEN — предпочтительное имя; A_PI_HUB_TOKEN
// принимается как псевдоним (у spoke это имя — токен регистрации, у хаба —
// токен API; это РАЗНЫЕ процессы, но для ручных spokes используйте
// A_PI_HUB_SPOKE_TOKEN, чтобы не путать). Токен ТОЛЬКО из env/конфига.
const AUTH_TOKEN = process.env.A_PI_HUB_API_TOKEN || process.env.A_PI_HUB_TOKEN || null;
// Заглушка для constant-time сравнения, когда токен не сконфигурирован
// (анти-оракул: путь проверки не зависит от наличия токена).
const NO_TOKEN_PLACEHOLDER = "\u0000no-token-configured";
// Общий секрет для WS-регистрации вручную запущенных spokes.
const SHARED_SPOKE_TOKEN = process.env.A_PI_HUB_SPOKE_TOKEN || null;
// Публичные имена (домен[, домен:порт]) — allowlist для Host/Origin за туннелем
// (Cloudflare rewrite ломает loopback-allowlist без этого).
const PUBLIC_HOSTS = (() => {
  const out = [];
  for (const part of String(process.env.A_PI_HUB_PUBLIC_HOSTS || "").split(",")) {
    const s = part.trim().toLowerCase().replace(/\.$/, "");
    if (!s) continue;
    if (!/^[a-z0-9._-]+(:\d{1,5})?$/.test(s)) {
      console.warn(`[a-pi-hub] ignoring invalid A_PI_HUB_PUBLIC_HOSTS entry: ${safeLog(part)}`);
      continue;
    }
    out.push(s);
  }
  return out;
})();

// Rate-limit: корзина токенов на клиента; brute-force: локдаун после N
// неудачных попыток авторизации; лимиты спавна процессов.
const RATE_BURST = intEnv("A_PI_HUB_RATE_BURST", 500, 1);
const RATE_PER_SEC = intEnv("A_PI_HUB_RATE_PER_SEC", 50, 1);
const AUTH_FAIL_MAX = intEnv("A_PI_HUB_AUTH_FAIL_MAX", 10, 1);
const AUTH_FAIL_WINDOW_MS = intEnv("A_PI_HUB_AUTH_FAIL_WINDOW_MS", 60000, 1000);
const AUTH_FAIL_LOCKOUT_MS = intEnv("A_PI_HUB_AUTH_FAIL_LOCKOUT_MS", 60000, 1000);
const MAX_CHILDREN = intEnv("A_PI_HUB_MAX_CHILDREN", 32, 1);
const SPAWN_MAX = intEnv("A_PI_HUB_SPAWN_MAX", 30, 1);
const SPAWN_WINDOW_MS = intEnv("A_PI_HUB_SPAWN_WINDOW_MS", 60000, 1000);

// Сравнение секретов в constant-time (через sha256 — без утечки по длине).
// Хеши считаются всегда (равномерное время), но пустая строка не совпадает никогда.
function timingSafeEqualStr(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const ha = crypto.createHash("sha256").update(a).digest();
  const hb = crypto.createHash("sha256").update(b).digest();
  return crypto.timingSafeEqual(ha, hb) && a.length > 0 && b.length > 0;
}

function parseBearer(header) {
  if (typeof header !== "string") return null;
  const m = /^Bearer +([^\s]+)$/i.exec(header.trim());
  return m ? m[1] : null;
}

function isLoopbackAddress(addr) {
  const a = String(addr || "").toLowerCase().replace(/^::ffff:/, "");
  return a === "localhost" || a === "::1" || /^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(a);
}

// Ключ клиента для rate-limit/lockout: для запросов через локальный доверенный
// прокси (cloudflared) — последний (добавленный прокси) адрес X-Forwarded-For;
// для прямых запросов — адрес пира. XFF от НЕ-loopback пиров игнорируется
// (иначе атакующий обходил бы лимиты подменой заголовка).
function clientKey(req) {
  const peer = req.socket?.remoteAddress || "unknown";
  if (isLoopbackAddress(peer)) {
    const xff = req.headers["x-forwarded-for"];
    const last = typeof xff === "string" ? xff.split(",").map((s) => s.trim()).filter(Boolean).pop() : null;
    if (last && last.length <= 64 && !/[\s,]/.test(last)) return `xff:${last.toLowerCase()}`;
  }
  return `peer:${String(peer).toLowerCase()}`;
}

const rateBuckets = new Map();   // key -> {tokens, ts}
const authFails = new Map();     // key -> {windowStart, count, lockedUntil}
const spawnMarks = new Map();    // key -> [timestamps]

function rateAllow(key, burst, perSec) {
  const now = Date.now();
  let b = rateBuckets.get(key);
  if (!b) { b = { tokens: burst, ts: now }; rateBuckets.set(key, b); }
  b.tokens = Math.min(burst, b.tokens + ((now - b.ts) / 1000) * perSec);
  b.ts = now;
  if (b.tokens < 1) return false;
  b.tokens -= 1;
  return true;
}

function authFailRecord(key) {
  const now = Date.now();
  let e = authFails.get(key);
  if (!e || now - e.windowStart > AUTH_FAIL_WINDOW_MS) e = { windowStart: now, count: 0, lockedUntil: 0 };
  e.count += 1;
  if (e.count >= AUTH_FAIL_MAX) e.lockedUntil = now + AUTH_FAIL_LOCKOUT_MS;
  authFails.set(key, e);
}
function authLocked(key) {
  const e = authFails.get(key);
  return !!(e && e.lockedUntil > Date.now());
}
function authFailClear(key) { authFails.delete(key); }

function spawnRateAllow(key) {
  const now = Date.now();
  let arr = (spawnMarks.get(key) || []).filter((t) => now - t < SPAWN_WINDOW_MS);
  if (arr.length >= SPAWN_MAX) { spawnMarks.set(key, arr); return false; }
  arr.push(now);
  spawnMarks.set(key, arr);
  return true;
}

// Уборка служебных map (не даём им расти неограниченно).
const pruneTimer = setInterval(() => {
  const now = Date.now();
  for (const [k, b] of rateBuckets) if (now - b.ts > 600000) rateBuckets.delete(k);
  for (const [k, e] of authFails) if (e.lockedUntil < now && now - e.windowStart > AUTH_FAIL_WINDOW_MS) authFails.delete(k);
  for (const [k, arr] of spawnMarks) if (arr.length === 0 || now - arr[arr.length - 1] > SPAWN_WINDOW_MS) spawnMarks.delete(k);
  // Expired records linger a day (the "token expired" hint needs them), then
  // they are just clutter — the list and the file stay small.
  for (const [hash, rec] of tempTokens) if (rec.expiresAt < unixSec() - 86400) { tempTokens.delete(hash); authTokensDirty = true; }
  // lastUsedAt touches are cheap and frequent — flush them lazily.
  if (authTokensDirty) saveAuthTokens();
}, 60000);
pruneTimer.unref?.();

// Соответствие записи allowlist: «домен» — hostname (любой порт),
// «домен:порт» — точное host:port.
function publicHostMatch(host) {
  if (!host) return false;
  const hostname = String(host.hostname || "").replace(/^\[|\]$/g, "").replace(/\.$/, "");
  const hostport = String(host.host || "").toLowerCase();
  for (const entry of PUBLIC_HOSTS) {
    const idx = entry.lastIndexOf(":");
    const hasPort = idx > 0 && /^\d{1,5}$/.test(entry.slice(idx + 1));
    if (hasPort ? entry === hostport : entry === hostname) return true;
  }
  return false;
}

// Локальность клиента — ТОЛЬКО по реальному адресу пира (req.socket.remoteAddress):
// Host-заголовок на авторизацию НЕ влияет, иначе удалённый атакующий с
// Host: localhost получал бы полный API без токена. Прокси-заголовки
// (X-Forwarded-*, CF-Connecting-IP, Forwarded) означают запрос через туннель/
// прокси — такой запрос считается удалённым даже от loopback-пира
// (cloudflared всегда добавляет X-Forwarded-For).
function hasProxyHeaders(req) {
  return req.headers["x-forwarded-for"] !== undefined ||
    req.headers["x-forwarded-host"] !== undefined ||
    req.headers["x-forwarded-proto"] !== undefined ||
    req.headers["forwarded"] !== undefined ||
    req.headers["cf-connecting-ip"] !== undefined;
}
function isLocalPeer(req) {
  return isLoopbackAddress(req.socket?.remoteAddress) && !hasProxyHeaders(req);
}

// Разбор Host и X-Forwarded-Host. X-Forwarded-Host доверяем только от
// loopback-прокси (cloudflared/локальный nginx) и только для имён из
// allowlist — это даёт работу за туннелем с rewrite Host, НЕ ослабляя
// DNS-rebinding защиту для прямого доступа (чужое имя — 403).
function requestHostInfo(req) {
  const raw = parseHostHeader(req.headers.host);
  const xfValue = req.headers["x-forwarded-host"];
  const xfRaw = typeof xfValue === "string" ? xfValue.split(",")[0].trim() : "";
  let forwarded = null;
  if (xfRaw) {
    if (!isLoopbackAddress(req.socket?.remoteAddress) || PUBLIC_HOSTS.length === 0) {
      throw new HttpError(403, "forwarded host not trusted");
    }
    forwarded = parseHostHeader(xfRaw);
    if (!forwarded) throw new HttpError(403, "invalid X-Forwarded-Host");
    assertHostAllowed(forwarded);
  }
  return { raw, forwarded, effective: forwarded || raw };
}

// ---------- temporary API tokens (issue #16) ----------
// Two-layer auth: the static A_PI_HUB_API_TOKEN is the master key (it never
// reaches browsers or scripts) and mints temporary bearer tokens
// (POST /auth/tokens) that carry every other request. Temporary tokens survive
// a hub restart: only their sha256 hashes are persisted, in a state file next
// to the spawn state (mode 0600) — a leaked file grants nothing, while the
// metadata (id/createdAt/expiresAt/lastUsedAt) is plain.
const TOKEN_TTL_DEFAULT_S = 24 * 60 * 60;   // 24h
const TOKEN_TTL_MIN_S = 60;                 // a standing TTL below a minute expires mid-use
const TOKEN_TTL_MAX_S = 30 * 24 * 60 * 60;  // beyond 30 days "temporary" stops meaning anything
// TTL format: a bare number is seconds, or <n>s / <n>m / <n>h ("12h", "30m", "900").
function parseTtlSeconds(raw, min) {
  const m = /^(\d+)\s*([smh])?$/i.exec(String(raw ?? "").trim());
  const mult = m ? { s: 1, m: 60, h: 3600 }[(m[2] || "s").toLowerCase()] : 0;
  const secs = m ? Number(m[1]) * mult : NaN;
  return Number.isSafeInteger(secs) && secs >= min && secs <= TOKEN_TTL_MAX_S ? secs : null;
}
const TOKEN_TTL_S = (() => {
  const raw = process.env.A_PI_HUB_TOKEN_TTL;
  if (raw === undefined || raw === "") return TOKEN_TTL_DEFAULT_S;
  const secs = parseTtlSeconds(raw, TOKEN_TTL_MIN_S);
  if (secs === null) {
    console.warn(`[a-pi-hub] ignoring invalid A_PI_HUB_TOKEN_TTL=${safeLog(raw)} (using ${TOKEN_TTL_DEFAULT_S}s)`);
    return TOKEN_TTL_DEFAULT_S;
  }
  return secs;
})();
const AUTH_TOKENS_FILE = process.env.A_PI_HUB_AUTH_TOKENS_FILE
  || path.join(path.dirname(STATE_FILE), `auth-tokens-${resolveStatePort()}.json`);
const tempTokens = new Map(); // sha256(token) -> {id, hash, createdAt, expiresAt, lastUsedAt}
let authTokensDirty = false;
// Auth-token timestamps are unix time in SECONDS: the ttl unit is seconds and
// expiresAt - createdAt is exactly the ttl (unlike the ms epoch of the session
// APIs). Records read from a pre-release state file (version < 2) carried ms
// and are converted on load.
const unixSec = () => Math.floor(Date.now() / 1000);

function hashToken(token) {
  return crypto.createHash("sha256").update(String(token)).digest("hex");
}

// Tokens are credentials: like the spawn state, the file is written 0600,
// atomically, and never logged — and only as hashes, never as tokens.
function saveAuthTokens() {
  try {
    fs.mkdirSync(path.dirname(AUTH_TOKENS_FILE), { recursive: true });
    const tmp = AUTH_TOKENS_FILE + ".tmp";
    fs.writeFileSync(tmp, JSON.stringify({ version: 2, tokens: [...tempTokens.values()] }, null, 2), { mode: 0o600 });
    fs.renameSync(tmp, AUTH_TOKENS_FILE);
    authTokensDirty = false;
  } catch (e) {
    console.error(`[a-pi-hub] cannot persist auth tokens: ${safeLog(e?.message || e)}`);
  }
}

function loadAuthTokens() {
  try {
    const d = JSON.parse(fs.readFileSync(AUTH_TOKENS_FILE, "utf8"));
    const legacyMs = (d.version || 1) < 2; // pre-release files stored ms epoch
    const cutoff = unixSec() - TOKEN_TTL_MAX_S; // records dead for a month are clutter
    const num = (v) => (Number.isSafeInteger(v) ? (legacyMs ? Math.floor(v / 1000) : v) : null);
    for (const r of d.tokens || []) {
      if (!r || typeof r.id !== "string" || !/^[0-9a-f]{12}$/.test(r.id)) continue;
      if (typeof r.hash !== "string" || !/^[0-9a-f]{64}$/.test(r.hash)) continue;
      const expiresAt = num(r.expiresAt);
      if (expiresAt === null || expiresAt < cutoff) continue;
      tempTokens.set(r.hash, {
        id: r.id, hash: r.hash,
        createdAt: num(r.createdAt) ?? unixSec(),
        expiresAt,
        lastUsedAt: num(r.lastUsedAt),
      });
    }
  } catch { /* no state yet (first run) */ }
}

// The plaintext token exists only in this response; the file keeps its hash.
function mintTempToken(ttlSeconds) {
  const token = crypto.randomBytes(32).toString("hex");
  const now = unixSec();
  const rec = {
    id: crypto.randomBytes(6).toString("hex"),
    hash: hashToken(token),
    createdAt: now,
    expiresAt: now + ttlSeconds,
    lastUsedAt: null,
  };
  tempTokens.set(rec.hash, rec);
  saveAuthTokens();
  return { ok: true, id: rec.id, token, createdAt: rec.createdAt, expiresAt: rec.expiresAt };
}

function tempTokenView(rec) {
  return {
    id: rec.id, createdAt: rec.createdAt, expiresAt: rec.expiresAt,
    lastUsedAt: rec.lastUsedAt, expired: rec.expiresAt <= unixSec(),
  };
}

function revokeTempToken(id) {
  for (const [hash, rec] of tempTokens) {
    if (rec.id === id) {
      tempTokens.delete(hash);
      saveAuthTokens();
      return true;
    }
  }
  return false;
}

function revokeAllTempTokens() {
  const n = tempTokens.size;
  tempTokens.clear();
  if (n) saveAuthTokens();
  return n;
}

// Политика доступа к REST API: мутации и приватные GET требуют bearer-токен
// либо локального клиента. «Локальность» — по реальному адресу пира, а НЕ по
// Host-заголовку. Сетевой режим (A_PI_HUB_PUBLIC_HOSTS) требует токен ВСЕГДА:
// Cloudflare rewrite делает туннельные запросы неотличимыми от локальных.
// `via` tells which credential authenticated: "static", "temporary" or
// "local" (bearerless loopback convenience) — the mint door checks it.
function requireApiAccess(req) {
  const key = clientKey(req);
  const header = req.headers.authorization;
  let authenticated = false;
  let via = "local";
  if (header !== undefined) {
    // Анти-оракул: невалидный и неизвестный токен ведут себя одинаково
    // (одинаковый ответ и одинаковый путь проверки).
    const bearer = parseBearer(header) || "";
    const match = timingSafeEqualStr(bearer, AUTH_TOKEN || NO_TOKEN_PLACEHOLDER);
    if (match && AUTH_TOKEN) {
      authFailClear(key);
      authenticated = true;
      via = "static";
    } else {
      // Not the static key — a temporary one minted from it (issue #16).
      const rec = bearer ? tempTokens.get(hashToken(bearer)) : null;
      if (rec && rec.expiresAt > unixSec()) {
        rec.lastUsedAt = unixSec();
        authTokensDirty = true;
        authFailClear(key);
        authenticated = true;
        via = "temporary";
      } else if (rec) {
        // Expired is not a brute-force signal (the holder once had a valid
        // credential) — no lockout accounting, just an honest 401.
        auth401("token expired — mint a new one");
      } else {
        authFailRecord(key);
        auth401("invalid token");
      }
    }
  }
  const exposed = PUBLIC_HOSTS.length > 0;
  const local = isLocalPeer(req);
  if (!authenticated && (exposed || !local)) {
    authFailRecord(key);
    auth401("authentication required");
  }
  return { authenticated, via };
}

// Удаление чувствительных полей из ответов для неавторизованных клиентов:
// cwd/file (абсолютные пути) и lastMessage (превью переписки) — только с токеном.
const SENSITIVE_KEYS = new Set(["cwd", "file", "lastMessage"]);
function sanitizeSensitive(value) {
  if (Array.isArray(value)) return value.map(sanitizeSensitive);
  if (value && typeof value === "object") {
    const out = {};
    for (const [k, v] of Object.entries(value)) {
      if (SENSITIVE_KEYS.has(k)) continue;
      out[k] = sanitizeSensitive(v);
    }
    return out;
  }
  return value;
}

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
const queues = new Map();     // sessionId -> [{action, params, queuedAt, size}] — for dead sessions
const resumeInFlight = new Map(); // resumeTargetId -> {token, file}: respawn spawned, not yet registered
const spawned = new Map();    // pid -> {child, workdir, model, token, pendingPrompt?, resume?}
const tokenToPid = new Map(); // token -> pid (только для hub-created процессов)
const sessionTokens = new Map(); // sessionId -> token (привязка при первой регистрации)
const tokenSessions = new Map(); // token -> Set<sessionId> (обратный индекс для снятия утечек)
const diskCache = new Map();  // file -> {mtimeMs, size, data}
const sessionParents = new Map(); // childSessionId -> parentSessionId (spawn hierarchy)
const tokenParents = new Map();   // registration token -> parentSessionId (applied at registration)
const tokenProfiles = new Map();  // registration token -> hub-owned agent profile dir (removed with the process)
const spawnRecords = new Map();   // registration token -> spawn record (persisted: tokens, pids, resume data)
const notifications = [];         // notification feed (hub-side records, newest last)
const waiters = new Set();        // pending POST /wait long-polls
let notifySeq = 0;
const BUF = 500;
const MAX_PROMPT_CHARS = 200000;
let aidSeq = 0;

function rejectPending(s, reason) {
  if (!s || !s.pending) return;
  for (const [aid, entry] of s.pending) {
    try { clearTimeout(entry.timer); } catch {}
    s.pending.delete(aid);
    try { entry.resolve({ ok: false, error: reason }); } catch {}
  }
}

function tooLargeJson(obj, limit = MAX_EVENT_BYTES) {
  try { return Buffer.byteLength(JSON.stringify(obj), "utf8") > limit; } catch { return true; }
}

function pidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try { process.kill(pid, 0); return true; } catch (e) { return e?.code === "EPERM"; }
}

// --- persisted spawn state (orphans & auto-resume) ---
// One record per hub-created process, keyed by its registration token: the
// token is what an orphan proves its identity with after a hub restart, and
// the record is what the next hub auto-resumes when the process is gone.
// Tokens are credentials: the file is written 0600 and never logged.
function saveSpawnState() {
  try {
    fs.mkdirSync(path.dirname(STATE_FILE), { recursive: true });
    const tmp = STATE_FILE + ".tmp";
    fs.writeFileSync(tmp, JSON.stringify({ version: 1, records: [...spawnRecords.values()] }, null, 2), { mode: 0o600 });
    fs.renameSync(tmp, STATE_FILE);
  } catch (e) {
    console.error(`[a-pi-hub] cannot persist spawn state: ${safeLog(e?.message || e)}`);
  }
}

function loadSpawnState() {
  try {
    const d = JSON.parse(fs.readFileSync(STATE_FILE, "utf8"));
    for (const r of d.records || []) {
      if (r && typeof r.token === "string" && r.token.length > 0 && r.token.length <= 128) spawnRecords.set(r.token, r);
    }
  } catch { /* no state yet (first run) */ }
}

function dropSpawnRecord(token, { reapProfile = false } = {}) {
  const rec = token ? spawnRecords.get(token) : null;
  if (!rec || !spawnRecords.delete(token)) return;
  // The hub-owned agent profile dies with its record (adopted orphans have no
  // exit handler to clean up after them) — but never under a process that is
  // still running: a stale duplicate record must not rip the profile out from
  // its live user. A deliberate kill (reapProfile) always reaps it.
  if (rec.profile && (reapProfile || !(rec.pid && pidAlive(rec.pid)))) {
    try { fs.rmSync(rec.profile, { recursive: true, force: true }); } catch {}
  }
  saveSpawnState();
}

function adoptedRecordForSession(id) {
  for (const r of spawnRecords.values()) {
    if (r.sessionId === id && r.pid) return r;
  }
  return null;
}

// Messages "to nowhere": while a session is dead (disk or disconnected),
// message/follow_up with queue:true pile up here and are delivered on registration.
function pruneQueue(sid) {
  const q = queues.get(sid);
  if (!q) return;
  const fresh = q.filter((it) => Date.now() - it.queuedAt <= QUEUE_TTL_MS);
  if (fresh.length === 0) queues.delete(sid);
  else queues.set(sid, fresh);
}
function queueCount(sid) {
  pruneQueue(sid);
  return (queues.get(sid) || []).length;
}
function enqueueAction(sid, action, params, extra = {}) {
  pruneQueue(sid);
  const q = queues.get(sid) || [];
  let size;
  try { size = JSON.stringify(params).length; } catch { return { ok: false, error: "params not serializable" }; }
  const total = q.reduce((n, it) => n + it.size, 0);
  if (q.length >= QUEUE_MAX_ITEMS) return { ok: false, error: `queue full (max ${QUEUE_MAX_ITEMS} items)` };
  if (total + size > QUEUE_MAX_TOTAL_CHARS) return { ok: false, error: `queue full (max ${QUEUE_MAX_TOTAL_CHARS} chars total)` };
  q.push({ action, params, queuedAt: Date.now(), size, ...extra });
  queues.set(sid, q);
  return { ok: true, queued: true, queueLength: q.length };
}
async function drainQueue(s) {
  pruneQueue(s.id);
  const q = queues.get(s.id);
  if (!q || q.length === 0) return;
  queues.delete(s.id);
  for (let i = 0; i < q.length; i++) {
    const res = await sendAction(s, q[i].action, q[i].params);
    if (res?.ok === false && (res.error === "disconnected" || res.error === "replaced" || res.error === "send failed")) {
      // Socket died mid-drain: the current item and the rest go back to the
      // front of the queue without clobbering items enqueued during the drain.
      const rest = q.slice(i);
      queues.set(s.id, [...rest, ...(queues.get(s.id) || [])]);
      console.log(`[a-pi-hub] queue delivery paused for ${safeLog(s.id)}: ${safeLog(res.error)} (${rest.length} left)`);
      return;
    }
    if (res?.ok === false) {
      console.error(`[a-pi-hub] queued ${safeLog(q[i].action)} failed for ${safeLog(s.id)}: ${safeLog(res.error)}`);
      if (q[i].notifyId) markNotificationFailed(q[i].notifyId);
    } else if (q[i].notifyId) {
      markNotificationDelivered(q[i].notifyId);
    }
  }
}

// --- resume: bring a dead session back (id/file/directory target) ---
// Returns {id, file, cwd} of the target session or an error. "continue" is
// resolved here (the newest session of the workdir by mtime) and pi gets a
// deterministic --session <file>: interactive --resume hangs in rpc mode, and
// --continue could open a different session than the one checked for a live
// process.
function resolveResumeTarget(resume, baseDir) {
  const isPath = resume.includes("/") || resume.includes("\\") || resume.endsWith(".jsonl");
  if (isPath) {
    const file = path.isAbsolute(resume) ? resume : path.resolve(baseDir, resume);
    const parsed = parseSessionFile(file);
    if (!parsed) return { ok: false, error: `resume: session file not found or unreadable: ${file}` };
    return { ok: true, id: parsed.id, file, cwd: parsed.cwd };
  }
  const all = discoverDiskSessions();
  if (resume === "continue") {
    const sameCwd = (p) => {
      if (!p) return false;
      try { return fs.realpathSync(p) === fs.realpathSync(baseDir); } catch { return path.resolve(p) === path.resolve(baseDir); }
    };
    // discoverDiskSessions is sorted by lastActivity (newest first).
    const target = all.find((s) => sameCwd(s.cwd));
    if (!target) return { ok: false, error: `resume: no session to continue in ${baseDir}` };
    return { ok: true, id: target.id, file: target.file, cwd: target.cwd, continued: true };
  }
  const exact = all.find((s) => s.id === resume);
  const prefixed = exact ? [] : all.filter((s) => s.id.startsWith(resume));
  const target = exact || (prefixed.length === 1 ? prefixed[0] : null);
  if (!target) {
    return {
      ok: false,
      error: prefixed.length > 1
        ? `resume: ambiguous session id prefix: ${resume}`
        : `resume: no such session on disk: ${resume}`,
    };
  }
  return { ok: true, id: target.id, file: target.file, cwd: target.cwd };
}

// A session whose process may still be alive must not be resumed: that would
// put a second writer on the same .jsonl.
function resumableError(id) {
  const live = sessions.get(id);
  if (live?.connected) return `session is connected (live spoke); refusing to resume: ${id}`;
  if (pidAlive(live?.pid)) return `session process is still running (pid ${live.pid}); refusing to resume: ${id}`;
  if (live && !live.pid) return `session process state unknown (no pid reported); refusing to resume: ${id}`;
  return null;
}

// Respawn reservation: between spawn and registration a second resume of the
// same id would create a second writer on one .jsonl.
function releaseResume(id, token) {
  const r = resumeInFlight.get(id);
  if (r && (token == null || r.token === token)) resumeInFlight.delete(id);
}
function spawnedByResume(id) {
  for (const sp of spawned.values()) {
    if (sp.resume?.id === id) return sp;
  }
  return null;
}

function validateResumeFlags(value) {
  if (value === undefined) return { ok: true, args: [] };
  if (!Array.isArray(value)) return { ok: false, error: "resume_flags must be an array of strings" };
  const args = [];
  for (let i = 0; i < value.length; i++) {
    const v = value[i];
    if (typeof v !== "string" || v.length === 0 || v.length > MAX_RESUME_FLAG_CHARS) {
      return { ok: false, error: "resume_flags entries must be non-empty strings (max 4096 chars)" };
    }
    if (RESUME_VALUE_FLAGS.has(v)) {
      const next = value[i + 1];
      if (typeof next !== "string" || next.length === 0 || next.length > MAX_RESUME_FLAG_CHARS) {
        return { ok: false, error: `resume_flags: ${v} requires a value` };
      }
      args.push(v, next);
      i++;
    } else if (RESUME_BOOL_FLAGS.has(v)) {
      args.push(v);
    } else {
      return { ok: false, error: `resume_flags: flag not allowed: ${v}` };
    }
    if (args.length > MAX_RESUME_FLAGS) return { ok: false, error: `resume_flags too many entries (max ${MAX_RESUME_FLAGS})` };
  }
  return { ok: true, args };
}

// ---------- единый формат модели: provider/id, где провайдер известен ----------
function normalizeModelValue(v) {
  if (typeof v !== "string") return null;
  const s = v.trim();
  return s ? s.slice(0, 200) : null;
}
function reconcileModel(current, candidate) {
  const cur = normalizeModelValue(current);
  const cand = normalizeModelValue(candidate);
  if (!cand) return cur;
  if (!cur) return cand;
  if (cur === cand) return cur;
  if (!cur.includes("/") && cand.includes("/") && cand.endsWith("/" + cur)) return cand;
  if (cur.includes("/") && !cand.includes("/") && cur.endsWith("/" + cand)) return cur;
  if (!cur.includes("/") && cand.includes("/")) return cand;
  if (cur.includes("/") && !cand.includes("/")) return cur;
  return cand;
}
function withNormalizedState(r, s) {
  if (!r || typeof r !== "object" || r.ok !== true) return r;
  const st = r.state;
  if (!st || typeof st !== "object" || Array.isArray(st)) return r;
  const model = reconcileModel(s?.model, st.model);
  if (!model) return r;
  if (s && s.model !== model) s.model = model;
  if (st.model === model) return r;
  return { ...r, state: { ...st, model } };
}

// ---------- привязка sessionId <-> token ----------
function bindToken(token, sid) {
  sessionTokens.set(sid, token);
  let set = tokenSessions.get(token);
  if (!set) { set = new Set(); tokenSessions.set(token, set); }
  set.add(sid);
}
function unbindToken(token) {
  if (!token) return;
  const set = tokenSessions.get(token);
  if (!set) return;
  for (const sid of set) {
    if (sessionTokens.get(sid) === token) sessionTokens.delete(sid);
  }
  tokenSessions.delete(token);
}

// ---------- разбор сессий на диске ----------
function summarizeMessageText(m) {
  const c = m?.content;
  if (typeof c === "string") return c;
  if (!Array.isArray(c)) return "";
  // Читаемый текст: text-блоки. Если текста нет — краткая сводка активности
  // (имя инструмента в toolCall-блоке лежит в `name`, не `toolName`).
  // Зачищаем артефакты вида [think]/[tool:...], если просочились из потоковой записи.
  const clean = (s) => s.replace(/\[think\]/gi, "").replace(/\[(?:tool|toolCall)[^\]]*\]/gi, "").trim();
  const text = clean(c.filter((b) => b?.type === "text").map((b) => b.text || "").join(""));
  if (text) return text;
  const acts = c.map((b) =>
    b?.type === "toolCall" || b?.type === "toolcall" ? `→ ${b.name || b.toolName || "tool"}` :
    b?.type === "thinking" ? "" : "").filter(Boolean).join(" ");
  return acts || (c.some((b) => b?.type === "thinking") ? "…" : "");
}

function parseSessionFile(file) {
  let st;
  try { st = fs.statSync(file); } catch { return null; }
  const cached = diskCache.get(file);
  if (cached && cached.mtimeMs === st.mtimeMs && cached.size === st.size) return cached.data;

  let raw;
  try { raw = fs.readFileSync(file, "utf8"); } catch { return null; }
  const lines = raw.split("\n");
  let header = null, model = null, thinking = null;
  const entries = [];
  let lastMessage = null;
  for (const line of lines) {
    if (!line) continue;
    let d; try { d = JSON.parse(line); } catch { continue; }
    if (d.type === "session" && !header) header = { id: d.id, cwd: d.cwd, timestamp: d.timestamp };
    else if (d.type === "model_change") model = d.modelId ? `${d.provider}/${d.modelId}` : model;
    else if (d.type === "thinking_level_change") thinking = d.thinkingLevel;
    else if (d.type === "custom_message") {
      // Custom entries (session_notify deliveries land here as pi-spoke
      // messages): an incoming record, not a user turn. pi's own projection
      // returns them without text, so the hub restores it from the file.
      const content = typeof d.content === "string"
        ? d.content
        : Array.isArray(d.content) ? d.content.map((b) => (typeof b?.text === "string" ? b.text : "")).join("") : "";
      const full = content.slice(0, ENTRY_MAX_TEXT_CHARS);
      entries.push({ type: "custom_message", role: "custom", id: d.id ?? null, preview: full.slice(0, ENTRY_PREVIEW_CHARS), text: full });
    }
    else if (d.type === "message" && d.message) {
      const m = d.message;
      const full = summarizeMessageText(m).slice(0, ENTRY_MAX_TEXT_CHARS);
      const preview = full.slice(0, ENTRY_PREVIEW_CHARS);
      // Полный текст (text) + превью; формат совпадает с live get_messages.
      entries.push({ type: "message", role: m.role, id: d.id ?? null, preview, text: full });
      lastMessage = { role: m.role, text: preview };
    }
  }
  const data = {
    id: header?.id || path.basename(file).replace(/\.jsonl$/, "").split("_").pop(),
    cwd: header?.cwd || null,
    model, thinking,
    messageCount: entries.length,
    lastMessage,
    entries,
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
    source: s.child || s.adopted ? "hub-created" : "spoke",
    connected: s.connected,
    // connected — WS alive; disconnected — process alive but the spoke is
    // offline (it will reconnect); dead — the process the hub knew about has
    // exited (a resume candidate); unknown — the spoke reported no pid.
    status: s.connected ? "connected" : s.pid ? (pidAlive(s.pid) ? "disconnected" : "dead") : "unknown",
    queuedMessages: queueCount(s.id),
    id: s.id, name: s.name, cwd: s.cwd, model: s.model, pid: s.pid,
    parentId: sessionParents.get(s.id) || null,
    state,
    lastActivity: s.lastActivity || Date.now(),
  };
}

function diskView(s) {
  return {
    source: "disk", connected: false, status: "disk",
    queuedMessages: queueCount(s.id),
    id: s.id, cwd: s.cwd, model: s.model, thinking: s.thinking,
    parentId: sessionParents.get(s.id) || null,
    messageCount: s.messageCount, lastMessage: s.lastMessage,
    file: s.file, lastActivity: s.lastActivity,
  };
}

function mergedSessions() {
  const byId = new Map();
  for (const s of discoverDiskSessions()) {
    byId.set(s.id, diskView(s));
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

// The live spoke projection (a-pi is frozen) returns custom entries — notify
// deliveries among them — with empty text. Restore it from the session file so
// the transcript shows what was delivered. Ids are stable across both views.
function fillTranscriptGaps(entries, file) {
  if (!file || !Array.isArray(entries) || entries.length === 0) return entries;
  const p = parseSessionFile(file);
  if (!p) return entries;
  const byId = new Map(p.entries.filter((e) => e.text).map((e) => [e.id, e]));
  return entries.map((e) => {
    if (e.text || e.id === undefined || e.id === null) return e;
    const src = byId.get(e.id);
    return src ? { ...e, role: e.role ?? src.role, preview: src.preview, text: src.text } : e;
  });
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

// ---------- notifications (session_notify) ----------
// The hub-side feed is the source of truth for the web console panel and the
// unread counter. Delivery into the session is gentle: a follow_up carrying the
// NOTIFY_MARKER prefix — follow_up waits for the recipient's current turn to
// finish (never interrupts it), and pi records it as an incoming custom entry,
// not as a user prompt/turn. Sessions with no live spoke get it through the
// existing queue (delivered on the next connect/resume).
function addNotification({ from, to, message }) {
  const rec = {
    id: `n${++notifySeq}`,
    ts: Date.now(),
    from: from || null,
    to,
    message,
    wire: `${NOTIFY_MARKER} from ${from || "unknown"} to ${to}: ${message}`,
    delivered: "pending",
    read: false,
  };
  notifications.push(rec);
  while (notifications.length > NOTIFICATIONS_MAX) notifications.shift();
  return rec;
}

function markNotificationDelivered(notifyId) {
  const rec = notifications.find((n) => n.id === notifyId);
  if (rec && rec.delivered === "queued") rec.delivered = "live";
}

function markNotificationFailed(notifyId) {
  const rec = notifications.find((n) => n.id === notifyId);
  if (rec && rec.delivered !== "live") rec.delivered = "failed";
}

async function deliverNotification(rec) {
  const f = findSession(rec.to);
  if (f?.kind === "live") {
    const r = await sendAction(f.s, "follow_up", { message: rec.wire });
    if (r?.ok !== false) {
      rec.delivered = "live";
      return;
    }
  }
  const eq = enqueueAction(rec.to, "follow_up", { message: rec.wire }, { notifyId: rec.id });
  rec.delivered = eq.ok ? "queued" : "failed";
  if (!eq.ok) console.error(`[a-pi-hub] notify queue failed for ${safeLog(rec.to)}: ${safeLog(eq.error)}`);
}

// Caller identity: the spoke binding token (A_PI_HUB_TOKEN of the calling
// process) resolves to its current session id. Target without an explicit id:
// the caller's parent (spawn hierarchy), with the caller's own
// A_PI_HUB_PARENT_ID as a fallback hint for a hub that lost the hierarchy
// (restart) — the hub stays the source of truth when it knows better.
function currentSessionOfToken(token) {
  if (typeof token !== "string" || !token) return null;
  const set = tokenSessions.get(token);
  if (!set) return null;
  let sid = null;
  for (const s of set) sid = s;
  return sid;
}

function notifyTargetFor(body) {
  if (typeof body.id === "string" && body.id) {
    const f = findSession(body.id);
    return f ? { ok: true, to: body.id, from: currentSessionOfToken(body.from_token) }
      : { ok: false, status: 404, error: `no such session: ${body.id}` };
  }
  const callerSid = currentSessionOfToken(body.from_token);
  let parent = callerSid ? sessionParents.get(callerSid) || null : null;
  if (!parent && typeof body.parent_hint === "string" && validateSessionId(body.parent_hint)) {
    if (findSession(body.parent_hint)) parent = body.parent_hint;
  }
  if (!parent) {
    return {
      ok: false,
      status: 400,
      error: "session_notify: no parent session for the caller (spawn hierarchy unknown) — pass an explicit id",
    };
  }
  return { ok: true, to: parent, from: callerSid };
}

// ---------- session_wait (POST /wait): event-driven long-poll ----------
function findSessionByRef(ref) {
  const direct = findSession(ref);
  if (direct) return direct;
  const all = mergedSessions();
  const pick = (list) => (list.length === 1 ? findSession(list[0].id) : null);
  return pick(all.filter((s) => (s.name || "") === ref))
    || pick(all.filter((s) => s.id.startsWith(ref)))
    || pick(all.filter((s) => (s.name || "").toLowerCase() === String(ref).toLowerCase()))
    || pick(all.filter((s) => (s.name || "").toLowerCase().includes(String(ref).toLowerCase())));
}

// One check for every session_wait condition. `ref` is a session id (or a
// name/prefix reference); `needle`/`baseline` shape the event condition.
function waiterSatisfied(kind, ref, needle, baseline) {
  const f = findSessionByRef(ref);
  if (!f) return false;
  const view = f.kind === "live" ? liveView(f.s) : diskView(f.s);
  switch (kind) {
    case "turn_done":
      return f.kind === "live" && f.s.connected && view.state?.idle === true && !view.state?.pending;
    case "event": {
      if (f.kind !== "live") return false;
      const evs = f.s.events;
      for (let i = baseline; i < evs.length; i++) {
        if (!needle || JSON.stringify(evs[i]).toLowerCase().includes(needle)) return true;
      }
      return false;
    }
    case "session_up":
      return view.status === "connected" || view.status === "disconnected";
    case "session_dead":
      return view.status === "dead" || view.status === "unknown" || view.status === "disk";
    default:
      return false;
  }
}

// sessions_search date bounds: epoch ms (13 digits), epoch seconds (10
// digits), or an ISO date (YYYY-MM-DD…). The digit rule applies to JSON
// strings and numbers alike — the same digits never parse two ways.
function parseWhen(v, field) {
  if (v === undefined || v === null || v === "") return null;
  const s = String(v).trim();
  if (/^\d+$/.test(s)) {
    if (/^\d{10}$/.test(s)) return Number(s) * 1000; // epoch seconds
    if (/^\d{13}$/.test(s)) return Number(s);        // epoch ms
    throw new HttpError(400, `${field}: use epoch seconds (10 digits), epoch ms (13 digits), or an ISO date`);
  }
  if (!/^\d{4}-\d{2}/.test(s)) {
    throw new HttpError(400, `${field} must be an ISO date (YYYY-MM-DD…), epoch ms (13 digits) or epoch seconds (10 digits)`);
  }
  const t = Date.parse(s);
  if (!Number.isFinite(t)) throw new HttpError(400, `${field} must be an ISO date (YYYY-MM-DD…), epoch ms (13 digits) or epoch seconds (10 digits)`);
  return t;
}

// sessions_search: name/id/cwd substring, transcript text substring (disk
// history), date bounds on last activity. Live sessions contribute their
// metadata and, when their .jsonl is in the sessions dir, their history too.
function searchSessions(q) {
  const diskById = new Map(discoverDiskSessions().map((d) => [d.id, d]));
  const out = [];
  for (const id of new Set([...diskById.keys(), ...sessions.keys()])) {
    const d = diskById.get(id) || null;
    const s = sessions.get(id) || null;
    const view = s ? liveView(s) : diskView(d);
    const hay = `${id} ${view.name || ""} ${view.cwd || ""}`.toLowerCase();
    if (q.name && !hay.includes(q.name)) continue;
    const matches = [];
    if (q.text) {
      for (const e of d?.entries || []) {
        if (String(e.text || "").toLowerCase().includes(q.text)) {
          matches.push({ role: e.role, id: e.id, preview: e.preview });
          if (matches.length >= 3) break;
        }
      }
      if (matches.length === 0) continue;
    }
    const ts = view.lastActivity || 0;
    if (q.since !== null && ts < q.since) continue;
    if (q.until !== null && ts > q.until) continue;
    out.push({
      id, name: view.name || null, cwd: view.cwd || null, model: view.model || null,
      source: view.source, status: view.status, lastActivity: ts,
      ...(d ? { messageCount: d.messageCount, file: d.file || null, lastMessage: d.lastMessage || null } : {}),
      ...(matches.length ? { matches } : {}),
    });
  }
  out.sort((a, b) => b.lastActivity - a.lastActivity);
  return out;
}

function addWaiter(check, timeoutMs, onDone, giveUp = null) {
  if (waiters.size >= WAITERS_MAX) return { ok: false, error: `too many waiting requests (max ${WAITERS_MAX})` };
  const w = { check, giveUp, onDone, startedAt: Date.now(), timer: null, done: false };
  w.finish = (result) => {
    if (w.done) return;
    w.done = true;
    clearTimeout(w.timer);
    waiters.delete(w);
    try { onDone({ ...result, waitedMs: Date.now() - w.startedAt }); } catch {}
  };
  w.timer = setTimeout(() => w.finish({ satisfied: false, timedOut: true }), timeoutMs);
  w.timer.unref?.();
  waiters.add(w);
  return { ok: true, waiter: w };
}

function wakeWaiters() {
  if (waiters.size === 0) return;
  for (const w of [...waiters]) {
    let hit = false;
    try { hit = w.check(); } catch {}
    if (hit) { w.finish({ satisfied: true }); continue; }
    // A condition that can never become true resolves honestly instead of
    // burning the timeout (e.g. the target session stopped mid-wait).
    if (w.giveUp) {
      let dead = false;
      try { dead = w.giveUp(); } catch {}
      if (dead) w.finish({ satisfied: false, error: "the target session stopped while waiting", status: 409 });
    }
  }
}
// Safety net for conditions the hub cannot observe directly (a session file
// appearing on disk, a status flipping without an event). One shared lazy
// sweep for all waiters — cheap even at the cap.
const waitSweep = setInterval(wakeWaiters, 1000);
waitSweep.unref?.();

// ---------- создание сессии хабом ----------
function cleanupChild(child, token) {
  let tok = token || null;
  if (child?.pid !== undefined) {
    const sp = spawned.get(child.pid);
    if (!tok && sp?.token) tok = sp.token;
    if (sp?.resume?.id) releaseResume(sp.resume.id, tok);
    spawned.delete(child.pid);
  }
  if (tok) {
    // Снимаем ВСЕ привязки токена (включая старые id после new_session/switch_session/fork).
    unbindToken(tok);
    tokenToPid.delete(tok);
    tokenParents.delete(tok);
    dropSpawnRecord(tok);
    const profile = tokenProfiles.get(tok);
    if (profile) {
      tokenProfiles.delete(tok);
      try { fs.rmSync(profile, { recursive: true, force: true }); } catch {}
    }
  }
  wakeWaiters();
}

function parsePaging(searchParams) {
  const out = {};
  for (const key of ["limit", "offset"]) {
    const raw = searchParams.get(key);
    if (raw === null || raw === "") continue;
    if (!/^\d+$/.test(raw)) throw new HttpError(400, `${key} must be a non-negative integer`);
    const n = Number(raw);
    if (!Number.isSafeInteger(n) || n > 100000) throw new HttpError(400, `${key} out of range`);
    out[key] = n;
  }
  return out;
}

function pageEntries(entries, paging) {
  const total = entries.length;
  const offset = paging.offset ?? 0;
  const page = paging.limit === undefined
    ? entries.slice(offset)
    : entries.slice(offset, offset + paging.limit);
  const extra = {};
  if (paging.limit !== undefined) extra.limit = paging.limit;
  if (paging.offset !== undefined) extra.offset = paging.offset;
  return { total, page, extra };
}

function pageActionResult(r, paging) {
  if (paging.limit === undefined && paging.offset === undefined) return r;
  if (!r || typeof r !== "object" || r.ok !== true || !Array.isArray(r.entries)) return r;
  const { total, page, extra } = pageEntries(r.entries, paging);
  return { ...r, count: total, total, entries: page, ...extra };
}

function killChildGroup(child) {
  if (!child || child.pid === undefined) return;
  try { process.kill(-child.pid); } catch {
    try { child.kill(); } catch {}
  }
}

// Hub-managed agent profile for selective MCP (SPAWN_MCP === "only"): the
// standard pi configuration surface — an agent dir (PI_CODING_AGENT_DIR) with
// an mcp.json. Everything from the user's agent dir is linked in as-is (auth,
// settings, models, skills, sessions...), except mcp.json: the hub owns that
// one and exposes exactly the a-pi-hub server, so heavy user servers
// (figma/colab/browser/...) never connect to hub-created processes. The
// profile is per-spawn and removed with the child (cleanupChild).
function buildAgentProfile() {
  const source = process.env.PI_CODING_AGENT_DIR || path.join(os.homedir(), ".a-pi", "agent");
  // Directory names under the shared tmpdir are world-listable: the name must
  // carry no secret (the registration token is a credential), and the mode
  // keeps the profile contents private.
  const dir = path.join(os.tmpdir(), `a-pi-hub-profile-${crypto.randomBytes(8).toString("hex")}`);
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  let entries = [];
  try { entries = fs.readdirSync(source); } catch { entries = []; }
  for (const e of entries) {
    if (e === "mcp.json") continue;
    const target = path.join(source, e);
    const link = path.join(dir, e);
    try {
      fs.symlinkSync(target, link);
    } catch {
      // No symlink support: copy small config instead. Never copy the sessions
      // tree — session files must stay in the real sessions dir.
      try {
        if (e !== "sessions") fs.cpSync(target, link, { recursive: true });
      } catch {}
    }
  }
  // Sessions must land in the real sessions dir even when the source has none
  // yet (the hub reads them from there).
  if (!entries.includes("sessions")) {
    try {
      fs.mkdirSync(path.join(source, "sessions"), { recursive: true });
      fs.symlinkSync(path.join(source, "sessions"), path.join(dir, "sessions"));
    } catch {}
  }
  fs.writeFileSync(path.join(dir, "mcp.json"), JSON.stringify({
    mcpServers: {
      "a-pi-hub": {
        command: process.execPath,
        args: [MCP_MJS],
        description: "A-Pi-Hub session manager: sessions, spawn/resume, notifications, search, wait.",
        exposure: "direct",
      },
    },
  }, null, 2) + "\n");
  return dir;
}

function spawnSession(opts = {}, ctx = {}) {
  if (!opts || typeof opts !== "object" || Array.isArray(opts)) {
    return Promise.resolve({ ok: false, error: "options must be a JSON object" });
  }
  // Лимиты спавна: максимум живых процессов + скорость спавнов на клиента
  // (анти fork-бомба).
  if (spawned.size >= MAX_CHILDREN) {
    return Promise.resolve({ ok: false, httpStatus: 429, error: `too many running hub-created sessions (max ${MAX_CHILDREN})` });
  }
  const spawnKey = `spawn:${typeof ctx.clientKey === "string" && ctx.clientKey ? ctx.clientKey : "peer:unknown"}`;
  if (!spawnRateAllow(spawnKey)) {
    return Promise.resolve({ ok: false, httpStatus: 429, error: `spawn rate limit exceeded (max ${SPAWN_MAX} per ${Math.round(SPAWN_WINDOW_MS / 1000)}s)` });
  }
  for (const key of ["workdir", "system_prompt", "model", "name", "resume"]) {
    if (opts[key] !== undefined && typeof opts[key] !== "string") {
      return Promise.resolve({ ok: false, error: `${key} must be a string` });
    }
  }
  if (opts.from_token !== undefined && (typeof opts.from_token !== "string" || opts.from_token.length === 0 || opts.from_token.length > 128)) {
    return Promise.resolve({ ok: false, error: "from_token must be a non-empty string (max 128 chars)" });
  }
  if (opts.parent_hint !== undefined && (typeof opts.parent_hint !== "string" || !validateSessionId(opts.parent_hint))) {
    return Promise.resolve({ ok: false, error: "parent_hint must be a session id" });
  }
  const resumeFlagsCheck = validateResumeFlags(opts.resume_flags);
  if (!resumeFlagsCheck.ok) return Promise.resolve(resumeFlagsCheck);
  if (opts.resume !== undefined && opts.resume.trim().length === 0) {
    return Promise.resolve({ ok: false, error: "resume must be a non-empty string" });
  }
  let pendingPrompt = null;
  if (opts.prompt !== undefined) {
    if (typeof opts.prompt !== "string") return Promise.resolve({ ok: false, error: "prompt must be a string" });
    if (opts.prompt.trim().length === 0) return Promise.resolve({ ok: false, error: "prompt must be a non-empty string" });
    if (opts.prompt.length > MAX_PROMPT_CHARS) {
      return Promise.resolve({ ok: false, error: `prompt too long (max ${MAX_PROMPT_CHARS} chars)` });
    }
    pendingPrompt = opts.prompt;
  }
  // Display name: a fresh spawn with a prompt and no explicit name is named
  // after the prompt's first line (empty names in lists are noise). Resume
  // spawns never rename (the name lives in the session).
  const autoName = (!opts.name && !opts.resume && pendingPrompt)
    ? pendingPrompt.split("\n").map((l) => l.trim()).find(Boolean)?.replace(/[\x00-\x1f\x7f]/g, " ").replace(/\s+/g, " ").slice(0, 60) || null
    : null;
  const displayName = opts.name || autoName;
  // Resume: resolve the target session (id/prefix/path/"continue") before
  // picking the workdir.
  let resumeTarget = null;
  if (opts.resume !== undefined) {
    const base = opts.workdir || process.cwd();
    const resolved = resolveResumeTarget(opts.resume.trim(), base);
    if (!resolved.ok) return Promise.resolve(resolved);
    const blocked = resumableError(resolved.id);
    if (blocked) return Promise.resolve({ ok: false, error: blocked });
    // Reservation: until this respawn registers, a second resume would be a
    // second writer on the same .jsonl (check and set are synchronous — no race).
    if (spawnedByResume(resolved.id) || resumeInFlight.has(resolved.id)) {
      return Promise.resolve({ ok: false, error: `resume already in progress: ${resolved.id}` });
    }
    resumeTarget = resolved;
  }
  // Parent routing (session_notify): who spawned this session. A resumed
  // session keeps its original parent; else the caller's binding token
  // (from_token) names the parent; parent_hint (the caller's own
  // A_PI_HUB_PARENT_ID) is the fallback when the in-memory hierarchy is gone
  // (hub restart) — the hub stays authoritative whenever it knows better.
  let parentSessionId = null;
  if (resumeTarget && sessionParents.has(resumeTarget.id)) parentSessionId = sessionParents.get(resumeTarget.id);
  else {
    const callerSid = currentSessionOfToken(opts.from_token);
    if (callerSid) parentSessionId = callerSid;
    else if (opts.parent_hint && findSession(opts.parent_hint)) parentSessionId = opts.parent_hint;
  }
  const workdir = opts.workdir || resumeTarget?.cwd || process.cwd();
  try {
    if (!fs.statSync(workdir).isDirectory()) {
      return Promise.resolve({ ok: false, error: `workdir is not a directory: ${workdir}` });
    }
  } catch {
    return Promise.resolve({ ok: false, error: `workdir does not exist: ${workdir}` });
  }
  // headless --mode rpc: no TTY, stays alive and manageable; the spoke dials
  // the hub in over WS.
  // MCP: SPAWN_MCP === "only" keeps just the a-pi-hub server (hub-owned agent
  // profile, see buildAgentProfile); "off" disables MCP; "all" leaves the
  // user's own mcp.json untouched.
  const args = ["--mode", "rpc"];
  if (SPAWN_MCP === "off") args.push("--no-mcp"); // "only" installs the profile below; "all" keeps the user's mcp.json
  if (resumeTarget) args.push("--session", resumeTarget.file);
  args.push(...resumeFlagsCheck.args);
  if (opts.system_prompt) args.push("--append-system-prompt", opts.system_prompt);
  if (opts.model) args.push("--model", opts.model);
  if (displayName) args.push("--name", displayName);
  // child env: гарантируем свежий node (хаб может работать под systemd с минимальным PATH,
  // где системный node слишком стар для pi). Кладём в PATH директорию node самого хаба.
  const nodeDir = path.dirname(process.execPath);
  const hubHost = HOST === "0.0.0.0" || HOST === "::" ? "127.0.0.1" : HOST;
  const token = crypto.randomBytes(16).toString("hex");
  if (resumeTarget) resumeInFlight.set(resumeTarget.id, { token, file: resumeTarget.file });
  if (parentSessionId) tokenParents.set(token, parentSessionId);
  const env = {
    ...process.env,
    PATH: nodeDir + ":" + (process.env.PATH || ""),
    HOME: process.env.HOME || os.homedir(),
    A_PI_HUB_URL: `ws://${hubHost}:${PORT}/spoke`,
    A_PI_HUB_TOKEN: token,
  };
  // Секреты хаба не должны доставаться запускаемым агентам:
  // токен API и общий токен spokes вычищаем из окружения ребёнка
  // (A_PI_HUB_TOKEN перезаписан выше per-process токеном регистрации).
  delete env.A_PI_HUB_API_TOKEN;
  delete env.A_PI_HUB_SPOKE_TOKEN;
  // Spoke env contract: the hub passes A_PI_HUB_URL / A_PI_HUB_TOKEN /
  // A_PI_SPOKE_NAME (optional, only when the spawn carries a name). a-pi also
  // accepts the legacy PIHUB_URL / PI_SPOKE_TOKEN / PI_SPOKE_NAME names as
  // fallbacks — scrub any stale legacy values from the child env so the
  // contract values above are authoritative.
  delete env.PIHUB_URL;
  delete env.PI_SPOKE_TOKEN;
  delete env.PI_SPOKE_NAME;
  if (displayName) env.A_PI_SPOKE_NAME = displayName;
  else delete env.A_PI_SPOKE_NAME;
  // Parent routing for session_notify: the child learns its parent id (its MCP
  // server passes it back only as a fallback hint); the hub keeps the
  // hierarchy itself (sessionParents/tokenParents).
  if (parentSessionId) env.A_PI_HUB_PARENT_ID = parentSessionId;
  else delete env.A_PI_HUB_PARENT_ID;

  if (SPAWN_MCP === "only") {
    try {
      tokenProfiles.set(token, buildAgentProfile());
      env.PI_CODING_AGENT_DIR = tokenProfiles.get(token);
    } catch (e) {
      // Fail closed: no profile means no MCP at all rather than the user's
      // whole mcp.json connecting to a hub-created process.
      console.error(`[a-pi-hub] agent profile failed, spawning with --no-mcp: ${safeLog(e?.message || e)}`);
      tokenProfiles.delete(token);
      if (!args.includes("--no-mcp")) args.push("--no-mcp");
    }
  }

  let child;
  try {
    child = spawn(resolveSpawnTarget(), args, { cwd: workdir, env, detached: true, stdio: ["pipe", "ignore", "ignore"] });
  } catch (e) {
    if (resumeTarget) releaseResume(resumeTarget.id, token);
    cleanupChild(null, token);
    return Promise.resolve({ ok: false, error: `spawn failed: ${e?.message || String(e)}` });
  }
  child.stdin?.on("error", () => {}); // EPIPE при выходе ребёнка — не ронять хаб

  return new Promise((resolve) => {
    let settled = false;
    child.on("error", (err) => {
      const msg = err?.message || String(err);
      // Honest hint when the spawn target itself is missing.
      const hint = err?.code === "ENOENT" && !process.env.A_PI_BIN && !process.env.A_PI_SPOKE_BIN
        ? " (a-pi not found on PATH: install a-pi with builtin spoke, or set A_PI_BIN)"
        : "";
      if (resumeTarget) releaseResume(resumeTarget.id, token);
      cleanupChild(child, token);
      if (!settled) {
        settled = true;
        resolve({ ok: false, error: `spawn failed: ${msg}${hint}` });
      } else {
        console.error(`[a-pi-hub] child error: ${safeLog(msg)}`);
      }
    });
    child.once("spawn", () => {
      if (settled) { cleanupChild(child, token); return; }
      settled = true;
      spawned.set(child.pid, { child, workdir, model: opts.model || null, token, pendingPrompt, resume: resumeTarget });
      tokenToPid.set(token, child.pid);
      // Persisted spawn record: orphan adoption and auto-resume survive a hub
      // restart through it (see loadSpawnState).
      spawnRecords.set(token, {
        token, pid: child.pid,
        sessionId: resumeTarget?.id || null,
        parentSessionId: parentSessionId || null,
        workdir, model: opts.model || null, name: displayName || null,
        sessionFile: resumeTarget?.file || null,
        profile: tokenProfiles.get(token) || null,
        startedAt: Date.now(),
      });
      saveSpawnState();
      // A resumed session replaces its old records (a manual resume must not
      // leave a stale one for a later auto-resume to double-spawn).
      if (resumeTarget) {
        for (const [tok, other] of [...spawnRecords]) {
          if (tok !== token && other.sessionId === resumeTarget.id) dropSpawnRecord(tok);
        }
      }
      resolve({
        ok: true,
        pid: child.pid,
        workdir,
        model: opts.model || null,
        ...(resumeTarget ? { resumed: true, resumedFrom: resumeTarget.id, sessionFile: resumeTarget.file } : {}),
        ...(pendingPrompt ? { promptQueued: true } : {}),
        note: resumeTarget
          ? "resumed session will connect to the hub as a spoke (resume: --session <file>)"
          : "session will connect to the hub as a spoke",
      });
    });
    child.on("exit", (code, signal) => {
      console.log(`[a-pi-hub] child exit pid=${safeLog(child.pid)} code=${safeLog(code)} signal=${safeLog(signal)}`);
      if (resumeTarget) releaseResume(resumeTarget.id, token);
      cleanupChild(child, token);
    });
  });
}

// ---------- HTTP (клиенты) ----------
function parseHostHeader(raw) {
  if (typeof raw !== "string") return null;
  const value = raw.trim();
  if (!value) return null;
  try {
    const u = new URL(`http://${value}`);
    if (u.username || u.password || u.pathname !== "/" || u.search || u.hash) return null;
    return { hostname: u.hostname.toLowerCase(), host: u.host.toLowerCase() };
  } catch {
    return null;
  }
}

function isLoopbackHostname(hostname) {
  const h = String(hostname || "").toLowerCase().replace(/^\[|\]$/g, "").replace(/\.$/, "");
  if (h === "localhost" || h === "::1") return true;
  const parts = h.split(".");
  return parts.length === 4 && parts[0] === "127" &&
    parts.every((p) => /^\d{1,3}$/.test(p) && Number(p) <= 255);
}

function assertHostAllowed(host) {
  const allowAnyHost = HOST === "0.0.0.0" || HOST === "::";
  const configuredHost = allowAnyHost ? null : String(HOST || "").toLowerCase().replace(/^\[|\]$/g, "").replace(/\.$/, "");
  const hostname = host.hostname.replace(/^\[|\]$/g, "").replace(/\.$/, "");
  if (allowAnyHost || isLoopbackHostname(hostname) || hostname === configuredHost) return;
  if (publicHostMatch(host)) return; // имя из allowlist (туннель, P1)
  throw new HttpError(403, "host not allowed");
}

function assertOriginMatchesHost(originHeader, hostInfo) {
  if (typeof originHeader !== "string" || originHeader === "null") {
    throw new HttpError(403, "cross-origin request rejected");
  }
  let origin;
  try { origin = new URL(originHeader); } catch { throw new HttpError(403, "invalid Origin header"); }
  if (origin.protocol !== "http:" && origin.protocol !== "https:") {
    throw new HttpError(403, "cross-origin request rejected");
  }
  const originHost = origin.host.toLowerCase();
  // same-origin: Origin совпадает с Host (или с X-Forwarded-Host за туннелем).
  for (const h of [hostInfo.raw, hostInfo.forwarded]) {
    if (h && h.host === originHost) return;
  }
  // Cloudflare rewrite Host: Origin несёт публичное имя из allowlist.
  if (publicHostMatch({ hostname: origin.hostname, host: originHost })) return;
  throw new HttpError(403, "cross-origin request rejected");
}

// CSRF/DNS-rebinding защита: мутации только с локального Host, same-origin либо
// без Origin (не-браузерные клиенты), и только с JSON Content-Type. Для чтения
// Host-allowlist проверяется всегда, когда Host разбираем (закрывает
// DNS-rebinding read-дыру); битый Host в GET не ломаем (нужно для /health и
// диагностики).
function checkRequestPolicy(req, hostInfo) {
  const method = String(req.method || "GET").toUpperCase();
  const isMutation = method !== "GET" && method !== "HEAD" && method !== "OPTIONS";
  const originHeader = req.headers.origin;
  const { raw } = hostInfo;
  if (!isMutation) {
    if (raw) assertHostAllowed(raw);
    if (originHeader === undefined) return;
    if (!raw && !hostInfo.forwarded) throw new HttpError(403, "invalid or missing Host header");
    assertOriginMatchesHost(originHeader, hostInfo);
    return;
  }
  if (!raw) throw new HttpError(400, "invalid or missing Host header");
  assertHostAllowed(raw);
  if (originHeader !== undefined) assertOriginMatchesHost(originHeader, hostInfo);
  // CSRF: only "simple" requests (GET/HEAD/POST with form content types)
  // cross the origin boundary without a preflight, so the JSON content-type
  // belt applies to POST always, and to other mutation methods only when they
  // carry a body — a bare DELETE (curl, scripts) is never browser-forgeable
  // and needs no extra headers.
  const contentLength = Number(req.headers["content-length"]);
  const hasBody = req.headers["transfer-encoding"] !== undefined || (Number.isFinite(contentLength) && contentLength > 0);
  if (method === "POST" || hasBody) {
    const contentType = String(req.headers["content-type"] || "").split(";")[0].trim().toLowerCase();
    if (contentType !== "application/json") throw new HttpError(415, "Content-Type must be application/json");
  }
}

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

const UI_DIR = process.env.A_PI_HUB_UI_DIR || path.join(path.dirname(new URL(import.meta.url).pathname), "ui");
const MIME = { ".html": "text/html; charset=utf-8", ".css": "text/css; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".svg": "image/svg+xml", ".png": "image/png", ".ico": "image/x-icon", ".json": "application/json" };
function serveStatic(res, pathname) {
  let rel = pathname === "/" || pathname === "/ui" || pathname === "/ui/" ? "index.html" : pathname.replace(/^\/ui\/?/, "");
  rel = path.normalize(rel).replace(/^(\.\.[/\\])+/, "");
  const file = path.join(UI_DIR, rel);
  if (!file.startsWith(UI_DIR) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
    res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" }); res.end("not found"); return;
  }
  res.writeHead(200, { "Content-Type": MIME[path.extname(file)] || "application/octet-stream", "Cache-Control": "no-cache" });
  res.end(fs.readFileSync(file));
}

const server = http.createServer(async (req, res) => {
  let authed = false; // ответы неавторизованных клиентов редактируются (sanitizeSensitive)
  const json = (code, obj, extraHeaders = {}) => {
    if (res.writableEnded) return;
    const b = JSON.stringify(authed ? obj : sanitizeSensitive(obj));
    res.writeHead(code, { "Content-Type": "application/json; charset=utf-8", "Content-Length": Buffer.byteLength(b), "Cache-Control": "no-store", ...extraHeaders });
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

  // Rate-limit / brute-force lockout — до какой-либо обработки.
  const client = clientKey(req);
  if (authLocked(client)) {
    return json(429, { ok: false, error: "too many failed authentication attempts" }, { "Retry-After": String(Math.ceil(AUTH_FAIL_LOCKOUT_MS / 1000)) });
  }
  if (!rateAllow(`req:${client}`, RATE_BURST, RATE_PER_SEC)) {
    return json(429, { ok: false, error: "too many requests" }, { "Retry-After": "1" });
  }

  try {
    const hostInfo = requestHostInfo(req);
    checkRequestPolicy(req, hostInfo);
    if (req.method === "GET" && (url.pathname === "/" || url.pathname === "/ui" || url.pathname.startsWith("/ui/"))) return serveStatic(res, url.pathname);
    if (req.method === "GET" && url.pathname === "/health") return json(200, { ok: true, service: "a-pi-hub", live: sessions.size });

    // Всё остальное — приватный API: требуется bearer-токен либо локальный клиент.
    const access = requireApiAccess(req);
    authed = access.authenticated;

    // --- temporary API tokens (issue #16): mint / list / revoke ---
    // Minting is the STATIC master key's authority alone (the initiation and
    // every re-issue): a temporary token must never extend its own life, so a
    // leaked one dies with its TTL and revoke stays the kill switch. A wrong
    // or absent credential is a brute-force signal and rides the lockout; a
    // valid temporary hitting the mint door is a policy refusal, not a guess.
    if (parts[0] === "auth" && parts[1] === "tokens") {
      if (req.method === "POST" && !parts[2]) {
        if (access.via !== "static") {
          auth401("minting requires the static API token (a temporary token cannot mint)");
        }
        const body = await readJsonBody(req);
        // The ttl contract is loud on purpose: an unknown field or query
        // parameter is a typo, and silently minting with the default TTL
        // (instead of the requested one) is exactly the surprise we refuse.
        for (const key of Object.keys(body)) {
          if (key !== "ttl") {
            return json(400, { ok: false, error: `unknown field: ${key} (the mint body takes {ttl?})` });
          }
        }
        for (const key of url.searchParams.keys()) {
          return json(400, { ok: false, error: `unknown query parameter: ${key} (ttl goes in the JSON body as {"ttl":"<n>s|<n>m|<n>h|<seconds>"})` });
        }
        const ttlSeconds = body.ttl === undefined ? TOKEN_TTL_S : parseTtlSeconds(body.ttl, 1);
        if (ttlSeconds === null) {
          return json(400, { ok: false, error: "ttl must be 1..2592000 seconds (a number or <n>s/<n>m/<n>h)" });
        }
        return json(200, mintTempToken(ttlSeconds));
      }
      if (req.method === "GET" && !parts[2]) {
        const tokens = [...tempTokens.values()]
          .sort((a, b) => a.createdAt - b.createdAt)
          .map(tempTokenView);
        return json(200, { ok: true, count: tokens.length, ttlSeconds: TOKEN_TTL_S, tokens });
      }
      if (req.method === "DELETE" && parts[2]) {
        const id = parts[2];
        if (!/^[0-9a-f]{12}$/.test(id) || !revokeTempToken(id)) {
          return json(404, { ok: false, error: "no such token" });
        }
        return json(200, { ok: true, revoked: 1, id });
      }
      if (req.method === "DELETE" && !parts[2]) {
        return json(200, { ok: true, revoked: revokeAllTempTokens() });
      }
    }

    // --- MCP layer: health counters, notifications, history search, wait ---
    if (req.method === "GET" && url.pathname === "/status") {
      const all = mergedSessions();
      const counts = {};
      for (const s of all) counts[s.status] = (counts[s.status] || 0) + 1;
      let queuedItems = 0;
      for (const sid of [...queues.keys()]) queuedItems += queueCount(sid);
      return json(200, {
        ok: true, service: "a-pi-hub", version: HUB_VERSION,
        uptimeMs: Math.round(process.uptime() * 1000),
        sessions: { total: all.length, live: sessions.size, ...counts },
        queues: { sessions: queues.size, items: queuedItems },
        spawned: spawned.size, childrenMax: MAX_CHILDREN,
        notifications: { total: notifications.length, unread: notifications.filter((n) => !n.read).length },
        waiters: waiters.size,
      });
    }

    // session_notify: gentle notification to another session. Without an id
    // the target is the caller's parent (the session that spawned it); the
    // caller is identified by its spoke binding token (from_token).
    if (req.method === "POST" && url.pathname === "/notify") {
      const body = await readJsonBody(req);
      const message = typeof body.message === "string" ? body.message.trim() : "";
      if (!message) return json(400, { ok: false, error: "message must be a non-empty string" });
      if (message.length > NOTIFY_MAX_CHARS) return json(400, { ok: false, error: `message too long (max ${NOTIFY_MAX_CHARS} chars)` });
      if (body.id !== undefined && (typeof body.id !== "string" || !body.id)) {
        return json(400, { ok: false, error: "id must be a non-empty string" });
      }
      const target = notifyTargetFor(body);
      if (!target.ok) return json(target.status || 404, { ok: false, error: target.error });
      const rec = addNotification({ from: target.from, to: target.to, message });
      await deliverNotification(rec);
      return json(200, {
        ok: true, id: rec.id, from: rec.from, to: rec.to,
        delivered: rec.delivered, queueLength: queueCount(rec.to),
      });
    }

    // The notification feed: reading the list and the unread counter.
    if (req.method === "GET" && url.pathname === "/notifications") {
      const rawLimit = url.searchParams.get("limit");
      let limit = 50;
      if (rawLimit !== null && rawLimit !== "") {
        if (!/^\d+$/.test(rawLimit)) throw new HttpError(400, "limit must be a non-negative integer");
        limit = Math.min(Number(rawLimit), NOTIFICATIONS_MAX);
      }
      const session = url.searchParams.get("session") || null;
      const unreadOnly = url.searchParams.get("unread") === "1";
      let list = notifications;
      if (session) list = list.filter((n) => n.to === session || n.from === session);
      if (unreadOnly) list = list.filter((n) => !n.read);
      return json(200, {
        ok: true,
        unread: notifications.filter((n) => !n.read).length,
        count: list.length,
        notifications: limit > 0 ? list.slice(-limit).reverse() : [],
      });
    }

    // Mark notifications read (the web console does this as the feed is read).
    if (req.method === "POST" && url.pathname === "/notifications/read") {
      const body = await readJsonBody(req);
      const all = body.all === true;
      const ids = Array.isArray(body.ids) ? body.ids.filter((v) => typeof v === "string") : null;
      if (!all && (!ids || ids.length === 0)) {
        return json(400, { ok: false, error: "pass {all: true} or {ids: [...]}" });
      }
      const session = typeof body.session === "string" ? body.session : null;
      let marked = 0;
      for (const n of notifications) {
        if (n.read) continue;
        if (session && n.to !== session && n.from !== session) continue;
        if (all || ids.includes(n.id)) { n.read = true; marked++; }
      }
      return json(200, { ok: true, marked, unread: notifications.filter((n) => !n.read).length });
    }

    // sessions_search: history search by name/id/cwd, transcript text, date.
    if ((req.method === "GET" || req.method === "POST") && url.pathname === "/sessions/search") {
      const raw = req.method === "POST" ? await readJsonBody(req) : Object.fromEntries(url.searchParams);
      const str = (v) => (v !== undefined && v !== null && String(v) !== "" ? String(v).toLowerCase() : null);
      const name = str(raw.name);
      const text = str(raw.text);
      const since = parseWhen(raw.since, "since");
      const until = parseWhen(raw.until, "until");
      let limit = 20, offset = 0;
      if (raw.limit !== undefined) {
        if (!/^\d+$/.test(String(raw.limit)) || Number(raw.limit) < 1 || Number(raw.limit) > 100) {
          return json(400, { ok: false, error: "limit must be an integer in 1..100" });
        }
        limit = Number(raw.limit);
      }
      if (raw.offset !== undefined) {
        if (!/^\d+$/.test(String(raw.offset))) return json(400, { ok: false, error: "offset must be a non-negative integer" });
        offset = Number(raw.offset);
      }
      const found = searchSessions({ name, text, since, until });
      return json(200, { ok: true, count: found.length, offset, limit, matches: found.slice(offset, offset + limit) });
    }

    // session_wait: block until a condition (or timeout). Event-driven (hub
    // events wake the waiters) with one shared lazy sweep for disk-side
    // changes — no polling loops on the client side, no busy waiting here.
    if (req.method === "POST" && url.pathname === "/wait") {
      const body = await readJsonBody(req);
      const kind = body.wait;
      const KINDS = new Set(["turn_done", "event", "session_up", "session_dead"]);
      if (!KINDS.has(kind)) {
        return json(400, { ok: false, error: `wait must be one of: ${[...KINDS].join(", ")}` });
      }
      let timeoutMs = WAIT_DEFAULT_MS;
      if (body.timeout !== undefined) {
        const t = Number(body.timeout);
        if (!Number.isFinite(t) || t <= 0) return json(400, { ok: false, error: "timeout must be a positive number of seconds" });
        timeoutMs = Math.min(Math.round(t * 1000), WAIT_MAX_MS);
      }
      const needsId = kind === "turn_done" || kind === "event";
      const ref = needsId ? body.id : (body.session ?? body.id);
      if (typeof ref !== "string" || !ref) {
        return json(400, { ok: false, error: needsId ? "id is required" : "session is required" });
      }
      if (needsId && !findSession(ref)) return json(400, { ok: false, error: `no such session: ${ref}` });
      if (kind === "turn_done") {
        // Fast-fail anything that can never stream again: a dead process or a
        // disk-only record would otherwise burn the whole timeout.
        const f = findSession(ref);
        const v = f.kind === "live" ? liveView(f.s) : diskView(f.s);
        if (v.status === "dead" || v.status === "unknown" || v.status === "disk") {
          return json(400, { ok: false, error: "wait=turn_done requires a session with a running process" });
        }
      }
      let needle = null;
      let baseline = 0;
      if (kind === "event") {
        const f = findSession(ref);
        if (f.kind !== "live") return json(400, { ok: false, error: "wait=event requires a live session" });
        baseline = f.s.events.length;
        needle = typeof body.event === "string" && body.event ? body.event.toLowerCase() : null;
      }
      const check = () => waiterSatisfied(kind, ref, needle, baseline);
      // What makes the condition impossible: the wait target can never stream
      // again (turn_done) or its live session died (event).
      const giveUp = (kind === "turn_done" || kind === "event") ? () => {
        const f = findSessionByRef(ref);
        if (!f) return false;
        const v = f.kind === "live" ? liveView(f.s) : diskView(f.s);
        return v.status === "dead" || v.status === "unknown" || v.status === "disk";
      } : null;
      const result = await new Promise((resolve) => {
        const add = addWaiter(check, timeoutMs, resolve, giveUp);
        if (!add.ok) return resolve({ error: add.error, status: 429 });
        let hit = false;
        try { hit = check(); } catch {}
        if (hit) add.waiter.finish({ satisfied: true });
      });
      if (result.error) return json(result.status || 400, { ok: false, error: result.error });
      return json(200, {
        ok: true, wait: kind,
        satisfied: result.satisfied === true,
        timedOut: result.timedOut === true,
        waitedMs: result.waitedMs,
      });
    }

    if (req.method === "GET" && url.pathname === "/sessions") return json(200, { ok: true, sessions: mergedSessions() });

    // batch-статус нескольких сессий: GET ?ids=a,b или POST {ids:[...]}
    if ((req.method === "GET" || req.method === "POST") && url.pathname === "/sessions/status") {
      let rawIds;
      if (req.method === "GET") {
        if (!url.searchParams.has("ids")) return json(400, { ok: false, error: "ids query parameter required" });
        rawIds = url.searchParams.get("ids").split(",").map((v) => v.trim()).filter(Boolean);
      } else {
        const body = await readJsonBody(req);
        rawIds = body.ids;
      }
      if (!Array.isArray(rawIds)) return json(400, { ok: false, error: "ids must be an array of strings" });
      if (rawIds.length > 200) return json(400, { ok: false, error: "too many ids (max 200)" });
      const ids = [];
      const seenIds = new Set();
      for (const v of rawIds) {
        if (typeof v !== "string" || !v || v.length > 128) return json(400, { ok: false, error: "invalid id in ids" });
        if (!seenIds.has(v)) { seenIds.add(v); ids.push(v); }
      }
      const results = [];
      const missing = [];
      for (const sid of ids) {
        const f = findSession(sid);
        if (!f) { missing.push(sid); continue; }
        results.push(f.kind === "live" ? { ok: true, ...liveView(f.s) } : { ok: true, ...diskView(f.s) });
      }
      return json(200, { ok: true, count: results.length, sessions: results, missing });
    }

    // создать сессию
    if (req.method === "POST" && url.pathname === "/sessions") {
      const body = await readJsonBody(req);
      const r = await spawnSession(body, { clientKey: client });
      return json(r.ok ? 200 : (r.httpStatus || 400), r);
    }

    if (parts[0] === "sessions" && parts[1]) {
      const id = parts[1];
      // hub-created stop (including a respawn that has not registered yet)
      if (req.method === "POST" && parts[2] === "stop") {
        const live = sessions.get(id);
        const sp = live?.child ? spawned.get(live.child.pid) : null;
        const target = sp || spawnedByResume(id);
        if (target) {
          killChildGroup(target.child);
          cleanupChild(target.child, target.token);
          return json(200, { ok: true, stopped: true, id });
        }
        // Orphans adopted after a hub restart are hub-created too: the spawn
        // record proves this hub family started them — stop by the recorded pid.
        const adopted = adoptedRecordForSession(id);
        if (adopted) {
          const killed = pidAlive(adopted.pid);
          if (killed) killChildGroup({ pid: adopted.pid });
          // A deliberate kill reaps the profile too — nothing else will.
          dropSpawnRecord(adopted.token, { reapProfile: true });
          return json(200, { ok: true, stopped: killed, id, ...(killed ? {} : { note: "record dropped; the process was not running" }) });
        }
        const any = findSession(id);
        if (!any) return json(404, { ok: false, error: "no such session" });
        return json(400, { ok: false, error: "session is not hub-created (stop only kills hub-spawned processes)" });
      }

      const found = findSession(id);
      if (!found) return json(404, { ok: false, error: "no such session" });

      // resume: bring a dead session back — respawn the spoke with --session <file>
      if (req.method === "POST" && parts[2] === "resume") {
        const body = await readJsonBody(req);
        const r = await spawnSession({ ...body, resume: id });
        return json(r.ok ? 200 : 400, r);
      }

      // События: по умолчанию SSE для живых spokes; ?format=json (или Accept: application/json) — снимок ленты.
      if (req.method === "GET" && parts[2] === "events") {
        const accept = String(req.headers.accept || "");
        const wantsJson = url.searchParams.get("format") === "json" || url.searchParams.get("json") === "1" || accept.includes("application/json");
        if (wantsJson) {
          const rawLimit = url.searchParams.get("limit");
          let limit = 50;
          if (rawLimit !== null && rawLimit !== "") {
            if (!/^\d+$/.test(rawLimit)) throw new HttpError(400, "limit must be a non-negative integer");
            limit = Math.min(Number(rawLimit), BUF);
          }
          if (found.kind === "live") {
            const s = found.s;
            const events = limit === 0 ? [] : s.events.slice(-limit);
            return json(200, { ok: true, id: s.id, source: liveView(s).source, connected: s.connected, count: events.length, total: s.events.length, events });
          }
          return json(200, { ok: true, id, source: "disk", connected: false, count: 0, total: 0, events: [] });
        }
        if (found.kind !== "live") {
          return json(405, { ok: false, error: "live events stream requires a live spoke; use ?format=json for a snapshot" });
        }
        const s = found.s;
        res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache", Connection: "keep-alive" });
        res.write(`data: ${JSON.stringify({ kind: "hello", id: s.id })}\n\n`);
        // Не реплеим историю: транскрипт (get_messages) уже отдаёт её — реплей
        // дублировал бы сообщения при перезагрузке. SSE несёт только новые события.
        s.sse.add(res);
        req.on("close", () => s.sse.delete(res));
        return;
      }

      if (req.method === "GET" && !parts[2]) {
        if (found.kind === "live") return json(200, { ok: true, ...liveView(found.s) });
        return json(200, { ok: true, ...diskView(found.s) });
      }

      if (req.method === "GET" && parts[2] === "state") {
        if (found.kind === "live") {
          const r = await sendAction(found.s, "get_state");
          return json(200, withNormalizedState(r, found.s));
        }
        return json(200, { ok: true, state: { model: found.s.model, thinkingLevel: found.s.thinking, cwd: found.s.cwd, messageCount: found.s.messageCount, idle: null } });
      }
      if ((req.method === "GET" && parts[2] === "messages") || (req.method === "POST" && parts[2] === "get_messages")) {
        const paging = parsePaging(url.searchParams);
        // Живой spoke — источник сам: его get_messages (a-pi) отдаёт транскрипт.
        // Дисковая сессия — читаем файл (единственный источник).
        if (found.kind === "live") {
          const r = await sendAction(found.s, "get_messages");
          const file = found.s.state?.sessionFile
            || discoverDiskSessions().find((x) => x.id === id)?.file || null;
          if (r && r.ok !== false && Array.isArray(r.entries)) {
            return json(200, pageActionResult({ ...r, entries: fillTranscriptGaps(r.entries, file) }, paging));
          }
          return json(200, pageActionResult(r, paging));
        }
        const p = parseSessionFile(found.s.file);
        if (!p) return json(404, { ok: false, error: "session file not readable" });
        const { total, page, extra } = pageEntries(Array.isArray(p.entries) ? p.entries : [], paging);
        return json(200, { ok: true, count: total, ...(Object.keys(extra).length ? { total, ...extra } : {}), entries: page });
      }
      // actions — for live spokes; message/follow_up with queue:true — also for dead sessions
      if (req.method === "POST" && parts[2]) {
        const action = parts[2];
        if (!/^[a-z][a-z0-9_]{0,63}$/.test(action)) return json(400, { ok: false, error: "invalid action name" });
        const body = await readJsonBody(req);
        const wantsQueue = body.queue === true;
        const params = { ...body };
        delete params.queue;
        if (wantsQueue && !QUEUEABLE_ACTIONS.has(action)) {
          return json(400, { ok: false, error: `queue is only supported for: ${[...QUEUEABLE_ACTIONS].join(", ")}` });
        }
        const enq = () => {
          const eq = enqueueAction(id, action, params);
          return json(eq.ok ? 200 : 400, eq);
        };
        if (found.kind !== "live") {
          if (wantsQueue) return enq();
          return json(400, { ok: false, error: "session not connected (disk-only); actions require a live spoke" });
        }
        const r = await sendAction(found.s, action, params);
        if (wantsQueue && r?.ok === false && (r.error === "not connected" || r.error === "disconnected" || r.error === "send failed")) {
          return enq();
        }
        return json(200, r);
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
  const reason = status === 426 ? "Upgrade Required" : status === 400 ? "Bad Request" : status === 403 ? "Forbidden" : status === 429 ? "Too Many Requests" : "Error";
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
  // Rate-limit и локдаун на рукопожатие тоже (брутфорс токена регистрации).
  const client = clientKey(req);
  if (authLocked(client)) return rejectUpgrade(socket, 429, "Retry-After: 60\r\n");
  if (!rateAllow(`req:${client}`, RATE_BURST, RATE_PER_SEC)) return rejectUpgrade(socket, 429, "Retry-After: 1\r\n");
  // Требование токена при регистрации: общий секрет, сетевой режим (allowlist)
  // или не-локальный пир — анонимная регистрация запрещена.
  let requireRegisterToken = true;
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
    let hostInfo;
    try {
      hostInfo = requestHostInfo(req);
    } catch {
      return rejectUpgrade(socket, 403);
    }
    if (hostInfo.raw) {
      try {
        assertHostAllowed(hostInfo.raw);
      } catch {
        return rejectUpgrade(socket, 403);
      }
    }
    // Spokes дозваниваются только по локальному/настроенному имени:
    // публичное имя (туннель) для /spoke закрыто всегда.
    if (publicHostMatch(hostInfo.effective)) return rejectUpgrade(socket, 403);
    // Браузерный cross-origin WS (CSWSH): Origin всегда проверяем, если он прислан.
    if (req.headers.origin !== undefined) {
      if (!hostInfo.raw && !hostInfo.forwarded) return rejectUpgrade(socket, 403);
      try {
        assertOriginMatchesHost(req.headers.origin, hostInfo);
      } catch {
        return rejectUpgrade(socket, 403);
      }
    }
    requireRegisterToken = !!SHARED_SPOKE_TOKEN || PUBLIC_HOSTS.length > 0 || !isLocalPeer(req);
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
        // A process that is gone will not come back to this registration: drop
        // its record so no later restart resurrects it. The pid may be missing
        // (a spoke that reported none) — fall back to the recorded one.
        if (mySession.token) {
          const pid = mySession.pid || spawnRecords.get(mySession.token)?.pid;
          if (pid && !pidAlive(pid)) dropSpawnRecord(mySession.token);
        }
        console.log(`[a-pi-hub] disconnected: ${safeLog(mySession.id)}`);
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
      // Brute-force lockout действует и на WS-регистрацию.
      if (authLocked(client)) {
        send({ kind: "error", error: "too many failed authentication attempts" });
        try { socket.end(); } catch {}
        return;
      }
      if (sid) { send({ kind: "error", error: "already registered" }); return; }
      if (!validateSessionId(msg.sessionId)) {
        send({ kind: "error", error: "invalid sessionId" });
        try { socket.end(); } catch {}
        return;
      }
      let sp = null;
      let token = null;
      let adoptedRec = null;
      let sharedAuth = false;
      if (msg.token !== undefined) {
        // Анти-оракул: невалидный (не-строка/пустой/длинный) и неизвестный токен
        // дают одинаковый ответ и одинаковый путь проверки.
        const cand = typeof msg.token === "string" && msg.token.length > 0 && msg.token.length <= 128 ? msg.token : "";
        const pid = tokenToPid.get(cand);
        sp = pid !== undefined ? spawned.get(pid) || null : null;
        const sharedMatch = timingSafeEqualStr(cand, SHARED_SPOKE_TOKEN || NO_TOKEN_PLACEHOLDER);
        const knownBinding = tokenSessions.has(cand);
        if (sp) {
          token = cand;
        } else if (knownBinding) {
          // Already ours in this hub's lifetime (an adopted orphan reconnecting
          // or changing session): the normal binding rules below apply.
          token = cand;
        } else if ((adoptedRec = spawnRecords.get(cand) || null)) {
          // Orphan adoption: the hub issued this token (persisted spawn state)
          // and the process outlived a hub restart — rebind instead of
          // rejecting it as unknown. Bound to the recorded session id: a
          // holder of one spawn token must not take over an arbitrary id (its
          // queue, its notifications) after a restart. Random tokens and
          // mismatched ids share the one anti-oracle rejection.
          if (adoptedRec.sessionId && adoptedRec.sessionId !== msg.sessionId) {
            authFailRecord(client);
            send({ kind: "error", error: "unknown token" });
            try { socket.end(); } catch {}
            return;
          }
          token = cand;
        } else if (SHARED_SPOKE_TOKEN && sharedMatch) {
          // Общий секрет (A_PI_HUB_SPOKE_TOKEN): аутентифицированный вручную
          // запущенный spoke — без привязки к hub-created процессу.
          sharedAuth = true;
        } else {
          authFailRecord(client);
          send({ kind: "error", error: "unknown token" });
          try { socket.end(); } catch {}
          return;
        }
        authFailClear(client);
      }
      if (!token && !sharedAuth && requireRegisterToken) {
        // Анонимная (tokenless) регистрация запрещена в сетевом режиме.
        authFailRecord(client);
        send({ kind: "error", error: "token required" });
        try { socket.end(); } catch {}
        return;
      }
      const newSid = msg.sessionId;
      const boundToken = sessionTokens.get(newSid) || null;
      // Для sessionId, уже привязанного к токену (hub-created), требуется тот же токен.
      if (boundToken && token !== boundToken) {
        send({ kind: "error", error: token ? "token does not match session id" : "session id requires token" });
        try { socket.end(); } catch {}
        return;
      }
      if (token) {
        const tokenBound = tokenSessions.get(token);
        const otherIds = tokenBound ? [...tokenBound].filter((x) => x !== newSid) : [];
        if (otherIds.length > 0) {
          // Токен уже привязан к своей сессии: перехватывать чужой живой безтокенный id нельзя.
          const target = sessions.get(newSid);
          if (target && target.connected && target.socket && target.socket !== socket && !target.token) {
            send({ kind: "error", error: "token does not match session id" });
            try { socket.end(); } catch {}
            return;
          }
          // Легитимная смена id процессом (new_session/switch_session/fork): снимаем старые привязки.
          unbindToken(token);
        }
      }
      const rawState = msg.state && typeof msg.state === "object" && !Array.isArray(msg.state) ? msg.state : {};
      if (tooLargeJson(rawState)) {
        send({ kind: "error", error: "state too large" });
        try { socket.end(); } catch {}
        return;
      }
      let model = normalizeModelValue(sp?.model);
      model = reconcileModel(model, msg.model);
      model = reconcileModel(model, rawState.model);
      const state = { ...rawState };
      if (model) state.model = model;
      if (tooLargeJson(state)) {
        send({ kind: "error", error: "state too large" });
        try { socket.end(); } catch {}
        return;
      }
      const existing = sessions.get(newSid);
      if (existing) {
        // Совпадающий токен (переподключение) или свежий токен-держатель против безтокенной
        // регистрации выигрывает; иначе занятый id не перехватываем.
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
      if (token) {
        bindToken(token, newSid);
        const rec = adoptedRec || spawnRecords.get(token) || null;
        const parent = tokenParents.get(token) || rec?.parentSessionId || null;
        if (parent) {
          sessionParents.set(newSid, parent);
          tokenParents.set(token, parent);
        } else {
          sessionParents.delete(newSid);
        }
        if (rec && rec.sessionId !== newSid) {
          rec.sessionId = newSid;
          saveSpawnState();
        }
        if (adoptedRec?.profile) tokenProfiles.set(token, adoptedRec.profile);
      }

      const reportedPid = Number.isInteger(msg.pid) && msg.pid > 0 ? msg.pid : null;
      const session = {
        id: newSid,
        name: typeof msg.name === "string" ? msg.name.slice(0, 200) : null,
        cwd: typeof msg.cwd === "string" ? msg.cwd.slice(0, 1024) : null,
        model,
        pid: sp?.child?.pid ?? reportedPid,
        connected: true,
        state,
        events: [], sse: new Set(), pending: new Map(), send, socket,
        child: sp?.child || null,
        adopted: !sp && !!adoptedRec,
        token,
        lastActivity: Date.now(),
      };
      sid = newSid;
      mySession = session;
      sessions.set(sid, session);
      if (sp) sp.sessionId = sid;
      console.log(`[a-pi-hub] registered: ${safeLog(sid)} (${safeLog(session.name || "-")}) ${safeLog(session.model || "-")}${sp ? " [hub-created]" : adoptedRec ? " [hub-created, adopted]" : ""}`);
      // Registration ack: the spoke resets its reconnect backoff.
      send({ kind: "registered", sessionId: sid });
      wakeWaiters();
      // Deliver the backlog: first the queue (sent while the session was dead),
      // then the prompt from POST /sessions — strictly in arrival order.
      const queued = queues.get(sid);
      if ((queued && queued.length > 0) || sp?.pendingPrompt) {
        void (async () => {
          await drainQueue(session);
          if (sp?.pendingPrompt) {
            const prompt = sp.pendingPrompt;
            sp.pendingPrompt = null;
            const res = await sendAction(session, "message", { message: prompt });
            if (!res?.ok) console.error(`[a-pi-hub] prompt delivery failed for ${safeLog(sid)}: ${safeLog(res?.error || "unknown")}`);
          }
        })();
      }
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
      wakeWaiters();
    } else if (msg.kind === "state") {
      if (!msg.state || typeof msg.state !== "object" || Array.isArray(msg.state)) return;
      if (tooLargeJson(msg.state)) return;
      let state = msg.state;
      if (state.model !== undefined) {
        const model = reconcileModel(s.model, state.model);
        if (model && state.model !== model) state = { ...state, model };
        if (model) s.model = model;
      }
      if (tooLargeJson(state)) return;
      s.state = state;
      s.lastActivity = Date.now();
      broadcastSse(s, { kind: "state", state });
      wakeWaiters();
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
    console.error("[a-pi-hub] --port requires a numeric value");
    process.exit(1);
  }
} else {
  rawPort = process.env.A_PI_HUB_PORT || "8788";
}
const PORT = Number(rawPort);
if (!Number.isInteger(PORT) || PORT < 1 || PORT > 65535) {
  console.error(`[a-pi-hub] invalid port: ${safeLog(rawPort)}`);
  process.exit(1);
}
const HOST = process.env.A_PI_HUB_HOST || "127.0.0.1";

let shuttingDown = false;
function shutdown() {
  if (shuttingDown) return;
  shuttingDown = true;
  if (authTokensDirty) saveAuthTokens();
  if (ORPHANS === "kill") {
    for (const sp of spawned.values()) killChildGroup(sp.child);
    for (const rec of spawnRecords.values()) {
      if (rec.pid && pidAlive(rec.pid)) killChildGroup({ pid: rec.pid });
      if (rec.profile) { try { fs.rmSync(rec.profile, { recursive: true, force: true }); } catch {} }
    }
    spawnRecords.clear();
    saveSpawnState();
    for (const profile of tokenProfiles.values()) {
      try { fs.rmSync(profile, { recursive: true, force: true }); } catch {}
    }
  } else {
    // Orphans: hub-created processes keep running (they carry their own
    // profiles) and keep their tokens in the state file — the next hub adopts
    // them on reconnect, or auto-resumes the ones that died in the meantime.
    const known = spawned.size + spawnRecords.size;
    if (known > 0) console.log(`[a-pi-hub] ${known} hub-created process(es) left running as orphans (A_PI_HUB_ORPHANS=keep)`);
  }
  spawned.clear();
  tokenProfiles.clear();
  for (const w of [...waiters]) w.finish({ satisfied: false, error: "hub shutting down", status: 503 });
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

// Auto-resume at startup: records that survived the previous hub describe
// processes that were running when that hub went away. Live ones are orphans
// (they re-register and are adopted); dead ones are respawned through the
// existing resume path — the work that a restart used to lose.
async function autoResumeOrphans() {
  if (!AUTO_RESUME || spawnRecords.size === 0) return;
  // Group by session id: a second writer on one .jsonl is corruption, so a
  // session is resumed at most once and never while any process for it lives.
  const groups = new Map();
  for (const rec of spawnRecords.values()) {
    if (!rec.sessionId) { dropSpawnRecord(rec.token); continue; }
    const g = groups.get(rec.sessionId) || [];
    g.push(rec);
    groups.set(rec.sessionId, g);
  }
  const newest = (a, b) => ((b.startedAt || 0) >= (a.startedAt || 0) ? b : a);
  for (const [sid, group] of groups) {
    const aliveRecs = group.filter((r) => r.pid && pidAlive(r.pid));
    const keep = (aliveRecs.length > 0 ? aliveRecs : group).reduce(newest);
    for (const rec of group) if (rec !== keep) dropSpawnRecord(rec.token); // stale duplicates
    if (aliveRecs.length > 0) continue; // an orphan owns the session — adoption path
    const rec = keep;
    const live = sessions.get(sid);
    if (live?.connected && live.token !== rec.token) {
      dropSpawnRecord(rec.token); // the id belongs to someone else now
      continue;
    }
    if (live?.connected) continue; // already adopted back — keep the record
    const r = await spawnSession({
      resume: sid,
      ...(rec.workdir && fs.existsSync(rec.workdir) ? { workdir: rec.workdir } : {}),
      ...(rec.parentSessionId ? { parent_hint: rec.parentSessionId } : {}),
    }, {});
    if (r.ok) {
      dropSpawnRecord(rec.token); // the respawn wrote its own record
      console.log(`[a-pi-hub] auto-resumed ${safeLog(sid)} (new pid ${safeLog(r.pid)})`);
    } else if (r.httpStatus === 429 || /workdir|spawn failed|refusing to resume|still running|state unknown|already in progress/.test(String(r.error))) {
      // Transient or contested (throttle, unmounted workdir, missing binary,
      // another live claim on the session): keep the record and try again at
      // the next start — dropping it would destroy a live process's adoption
      // credential.
      console.warn(`[a-pi-hub] auto-resume deferred for ${safeLog(sid)}: ${safeLog(r.error)} (kept for the next start)`);
    } else {
      dropSpawnRecord(rec.token); // definitive: unresolvable or already running
      console.warn(`[a-pi-hub] auto-resume dropped for ${safeLog(sid)}: ${safeLog(r.error)}`);
    }
  }
}

loadSpawnState();
loadAuthTokens();

server.listen(PORT, HOST, () => {
  console.log(`[a-pi-hub] manager on http://${HOST}:${PORT}`);
  console.log(`[a-pi-hub] spokes connect: ws://${HOST}:${PORT}/spoke`);
  console.log(`[a-pi-hub] sessions dir: ${SESS_DIR}`);
  if (ORPHANS === "keep") console.log(`[a-pi-hub] orphans: keep (state: ${STATE_FILE})`);
  void autoResumeOrphans();
  if (PUBLIC_HOSTS.length) console.log(`[a-pi-hub] public hosts allowed: ${PUBLIC_HOSTS.join(", ")}`);
  if (HOST === "0.0.0.0" || HOST === "::") {
    console.warn("[a-pi-hub] WARNING: listening on ALL interfaces — keep it behind a firewall/tunnel (DNS-rebinding host checks are relaxed for bind 0.0.0.0)");
  }
  if (!AUTH_TOKEN && (PUBLIC_HOSTS.length > 0 || HOST === "0.0.0.0" || HOST === "::")) {
    console.warn("[a-pi-hub] WARNING: HTTP API is exposed WITHOUT authentication — set A_PI_HUB_API_TOKEN before exposing the hub");
  }
  if (PUBLIC_HOSTS.length > 0 && !SHARED_SPOKE_TOKEN) {
    console.warn("[a-pi-hub] WARNING: exposed hub requires tokens for WS /spoke registration — manual spokes need A_PI_HUB_SPOKE_TOKEN");
  }
});
