// mcp.mjs — MCP (stdio) thin client for A-Pi-Hub: lets agents (pi/a-pi, Claude,
// IDEs) drive pi sessions through the manager. This is the "MCP layer" — the
// daily-work tool surface (sessions, spawn/resume, notifications, search,
// wait); a-pi itself stays a minimal harness and none of this is visible to
// anyone who does not enable the server.
//
// Registration (the entry carries no secrets — tokens are resolved at startup):
//   ~/.a-pi/agent/mcp.json (or ~/.pi/agent/mcp.json):
//   { "mcpServers": { "a-pi-hub": { "command": "node", "args": ["/path/a-pi-hub/mcp.mjs"] } } }
// Requires a running hub: node hub.mjs
//
// Configuration resolution — environment wins over the hub config file,
// dotenv-style parsing, the same contract as the built-in a-pi spoke
// (a-pi extensions/spoke/config.ts):
//   A_PI_HUB_URL_HTTP      HTTP base (else derived from A_PI_HUB_URL, else default)
//   A_PI_HUB_API_TOKEN     API bearer (else ~/.config/a-pi-hub/env, else legacy A_PI_HUB_TOKEN)
//                          — the static master key; at startup it is swapped
//                          for a temporary token (POST /auth/tokens) and only
//                          that temporary rides the requests (issue #16)
//   A_PI_HUB_TOKEN         spoke binding token when hub-spawned: the caller
//                          identity for session_notify parent routing and the
//                          session_spawn parent link — never the API bearer
//                          while hub coordinates (A_PI_HUB_URL) are set
//   A_PI_HUB_PARENT_ID     this process's parent session (fallback hint)

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const SERVER_INFO = { name: "a-pi-hub", version: "0.1.3" };

// --- hub config file (~/.config/a-pi-hub/env): KEY=value lines, `#` comments,
// optional `export ` prefix, one layer of matching quotes stripped — the same
// parsing as the built-in spoke, so both read the file identically. ---
function parseHubEnvFile(text) {
  const entries = {};
  for (const line of text.split("\n")) {
    const trimmed = line.trim();
    if (trimmed === "" || trimmed.startsWith("#")) continue;
    const entry = trimmed.replace(/^export\s+/, "");
    const separator = entry.indexOf("=");
    if (separator <= 0) continue;
    let value = entry.slice(separator + 1).trim();
    const quote = value[0];
    if ((quote === '"' || quote === "'") && value.length >= 2 && value.endsWith(quote)) {
      value = value.slice(1, -1);
    }
    entries[entry.slice(0, separator).trim()] = value;
  }
  return entries;
}

function loadHubEnvFile() {
  try {
    return parseHubEnvFile(fs.readFileSync(path.join(os.homedir(), ".config", "a-pi-hub", "env"), "utf8"));
  } catch {
    return {}; // no file: the environment alone decides (as before the file existed)
  }
}

const HUB_ENV = loadHubEnvFile();
const firstNonEmpty = (...values) => values.find((v) => v !== undefined && v !== null && v !== "");

// Hub coordinates in the environment mean this process is a hub-spawned spoke:
// A_PI_HUB_TOKEN is then BY CONTRACT its per-process registration token, and
// presenting it as an API bearer would only earn a 401 (or worse, lockout).
const SPOKE_MODE = process.env.A_PI_HUB_URL !== undefined || process.env.PIHUB_URL !== undefined;
const API_TOKEN = firstNonEmpty(
  process.env.A_PI_HUB_API_TOKEN,
  ...(SPOKE_MODE ? [] : [process.env.A_PI_HUB_TOKEN]), // legacy manual alias
  HUB_ENV.A_PI_HUB_API_TOKEN,
  HUB_ENV.A_PI_HUB_TOKEN,
);
const SPOKE_TOKEN = firstNonEmpty(process.env.A_PI_HUB_TOKEN, process.env.PI_SPOKE_TOKEN) || null;
const PARENT_HINT = firstNonEmpty(process.env.A_PI_HUB_PARENT_ID) || null;

function httpBaseFromWs(url) {
  try {
    const u = new URL(url);
    u.protocol = u.protocol === "wss:" ? "https:" : "http:";
    u.pathname = "/";
    u.search = "";
    u.hash = "";
    return u.origin;
  } catch {
    return null;
  }
}

const BASE = firstNonEmpty(
  process.env.A_PI_HUB_URL_HTTP,
  httpBaseFromWs(firstNonEmpty(process.env.A_PI_HUB_URL, process.env.PIHUB_URL) || ""),
  httpBaseFromWs(HUB_ENV.A_PI_HUB_URL || ""),
) || "http://127.0.0.1:8788";

// --- temporary bearer (issue #16): at startup the static token mints a
// temporary one (POST /auth/tokens) and every request carries that; if the
// mint fails we honestly fall back to the static token and say why on stderr
// (stdout speaks JSON-RPC only). A temporary that expires or dies mid-run is
// re-minted once per request with the static key (a temporary can never mint),
// falling back to the static when even that fails. No auth tools in the
// dictionary — this layer only keeps its own credentials short-lived. ---
let tempToken = null;
async function mintTempToken() {
  if (!API_TOKEN) return { ok: false, reason: "no static API token configured" };
  let r;
  try {
    r = await fetch(`${BASE}/auth/tokens`, {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${API_TOKEN}` },
      body: "{}",
    });
  } catch {
    return { ok: false, reason: "the hub is unreachable" };
  }
  const d = await r.json().catch(() => null);
  if (r.ok && d && typeof d.token === "string") return { ok: true, minted: d };
  return { ok: false, reason: `mint refused (HTTP ${r.status})` };
}
const mintReady = (async () => {
  if (!API_TOKEN) return;
  const res = await mintTempToken();
  if (res.ok) tempToken = res.minted.token;
  else console.error(`[a-pi-hub-mcp] temporary token mint failed: ${res.reason} — falling back to the static API token`);
})();
mintReady.catch(() => {});

async function rawApi(method, path, body, token) {
  const opt = { method, headers: { "Content-Type": "application/json" } };
  if (token) opt.headers["Authorization"] = `Bearer ${token}`;
  if (body) opt.body = JSON.stringify(body);
  return fetch(BASE + path, opt);
}

async function api(method, path, body) {
  await mintReady.catch(() => {});
  try {
    let r = await rawApi(method, path, body, tempToken || API_TOKEN);
    if (r.status === 401 && tempToken) {
      // The temporary is gone (expired/revoked) — re-mint with the static key
      // and retry once; if even that fails, the static token carries the call.
      await r.json().catch(() => null);
      const res = await mintTempToken();
      if (res.ok) {
        tempToken = res.minted.token;
        return await (await rawApi(method, path, body, tempToken)).json();
      }
      console.error(`[a-pi-hub-mcp] temporary token re-mint failed: ${res.reason} — falling back to the static API token`);
      return await (await rawApi(method, path, body, API_TOKEN)).json();
    }
    return await r.json();
  } catch (e) {
    return { ok: false, error: String(e) + ". Is the hub running? (node hub.mjs)" };
  }
}

const A = { type: "object", properties: { id: { type: "string" } }, required: ["id"] };
const TOOLS = [
  { name: "sessions_list", description: "List pi sessions with their state (source, status: connected/disconnected/dead/unknown/disk, queuedMessages).", inputSchema: { type: "object", properties: {} } },
  { name: "hub_status", description: "Hub health and counters: live sessions by status, queue sizes, spawned processes, notification feed totals, uptime.", inputSchema: { type: "object", properties: {} } },
  { name: "session_state", description: "Session state: idle, model, thinking, usage/context.", inputSchema: A },
  { name: "session_messages", description: "Session transcript (history). For disk sessions read from the .jsonl; optional limit/offset.", inputSchema: { type: "object", properties: { id: { type: "string" }, limit: { type: "integer", minimum: 0 }, offset: { type: "integer", minimum: 0 } }, required: ["id"] } },
  { name: "session_events", description: "Session event feed (snapshot of the live spoke event buffer; empty for disk sessions).", inputSchema: { type: "object", properties: { id: { type: "string" }, limit: { type: "integer", minimum: 0 } }, required: ["id"] } },
  { name: "sessions_status", description: "Batch status of several sessions by a list of ids.", inputSchema: { type: "object", properties: { ids: { type: "array", items: { type: "string" } } }, required: ["ids"] } },
  { name: "sessions_search", description: "Search session history by name/id/cwd substring (name), transcript text (text), and dates (since/until: ISO date, epoch ms, or 10-digit epoch seconds). Returns matching sessions with hit previews.", inputSchema: { type: "object", properties: { name: { type: "string" }, text: { type: "string" }, since: { type: "string" }, until: { type: "string" }, limit: { type: "integer", minimum: 1, maximum: 100 }, offset: { type: "integer", minimum: 0 } } } },
  { name: "session_send", description: "Send a message (prompt) — starts a turn. queue:true — enqueue if the session is dead (delivered on its next connect/resume).", inputSchema: { type: "object", properties: { id: { type: "string" }, message: { type: "string" }, queue: { type: "boolean" } }, required: ["id", "message"] } },
  { name: "session_steer", description: "Steer a running session.", inputSchema: { type: "object", properties: { id: { type: "string" }, message: { type: "string" } }, required: ["id", "message"] } },
  { name: "session_follow_up", description: "Message delivered after the current turn finishes (pi follow_up). queue:true — enqueue if the session is dead (delivered on its next connect/resume).", inputSchema: { type: "object", properties: { id: { type: "string" }, message: { type: "string" }, queue: { type: "boolean" } }, required: ["id", "message"] } },
  { name: "session_notify", description: "Gentle notification to another session: never interrupts the recipient's current turn, marked [notify], queued by default (delivered on connect/resume). Without id it goes to the parent session (the one that spawned the caller) — no id needed.", inputSchema: { type: "object", properties: { id: { type: "string" }, message: { type: "string" } }, required: ["message"] } },
  { name: "session_wait", description: "Wait for a condition with a timeout (seconds, default 60): turn_done (id; the session is idle after its turn), event (id; a new matching event, optional event substring), session_up (session; it is running), session_dead (session; it stopped). Blocks the call until satisfied or timed out.", inputSchema: { type: "object", properties: { wait: { type: "string", enum: ["turn_done", "event", "session_up", "session_dead"] }, id: { type: "string" }, session: { type: "string" }, event: { type: "string" }, timeout: { type: "number", minimum: 1 } }, required: ["wait"] } },
  { name: "session_abort", description: "Abort the current operation.", inputSchema: A },
  { name: "session_spawn", description: "Create a new pi session (spoke). workdir — working directory; optional model, name (auto-named from the prompt's first line when omitted), system_prompt, prompt (first message after registration), resume ('continue' | session id | path to .jsonl — resume an existing session instead of a new one), resume_flags (restrictive flags replayed on resume: --tools, --no-tools, --system-prompt etc.). The hub links the new session to the caller as its parent.", inputSchema: { type: "object", properties: { workdir: { type: "string" }, model: { type: "string" }, name: { type: "string" }, system_prompt: { type: "string" }, prompt: { type: "string" }, resume: { type: "string" }, resume_flags: { type: "array", items: { type: "string" } } }, required: ["workdir"] } },
  { name: "session_resume", description: "Resume a dead session by id (respawn the spoke with --session <session file>). Optional workdir (defaults to the session cwd), model, name, system_prompt, prompt, resume_flags. Refused if the session is alive/connected.", inputSchema: { type: "object", properties: { id: { type: "string" }, workdir: { type: "string" }, model: { type: "string" }, name: { type: "string" }, system_prompt: { type: "string" }, prompt: { type: "string" }, resume_flags: { type: "array", items: { type: "string" } } }, required: ["id"] } },
  { name: "session_stop", description: "Stop a hub-created session (kill the process).", inputSchema: A },
  { name: "session_compact", description: "Compact the session context.", inputSchema: A },
  { name: "session_set_name", description: "Set the session name.", inputSchema: { type: "object", properties: { id: { type: "string" }, name: { type: "string" } }, required: ["id", "name"] } },
];

const ok = (p) => ({ content: [{ type: "text", text: JSON.stringify(p, null, 2) }] });

async function callTool(name, a, rawParams) {
  switch (name) {
    case "sessions_list": return ok(await api("GET", "/sessions"));
    case "hub_status": return ok(await api("GET", "/status"));
    case "sessions_status": return ok(await api("POST", "/sessions/status", { ids: a.ids }));
    case "sessions_search": return ok(await api("POST", "/sessions/search", {
      name: a.name, text: a.text, since: a.since, until: a.until, limit: a.limit, offset: a.offset,
    }));
    case "session_state": return ok(await api("GET", `/sessions/${encodeURIComponent(a.id)}/state`));
    case "session_messages": {
      const q = new URLSearchParams();
      if (a.limit !== undefined) q.set("limit", String(a.limit));
      if (a.offset !== undefined) q.set("offset", String(a.offset));
      const qs = q.toString();
      return ok(await api("POST", `/sessions/${encodeURIComponent(a.id)}/get_messages${qs ? `?${qs}` : ""}`));
    }
    case "session_events": {
      const q = new URLSearchParams({ format: "json" });
      if (a.limit !== undefined) q.set("limit", String(a.limit));
      return ok(await api("GET", `/sessions/${encodeURIComponent(a.id)}/events?${q}`));
    }
    case "session_send": return ok(await api("POST", `/sessions/${encodeURIComponent(a.id)}/message`, { message: a.message, ...(a.queue ? { queue: true } : {}) }));
    case "session_steer": return ok(await api("POST", `/sessions/${encodeURIComponent(a.id)}/steer`, { message: a.message }));
    case "session_follow_up": return ok(await api("POST", `/sessions/${encodeURIComponent(a.id)}/follow_up`, { message: a.message, ...(a.queue ? { queue: true } : {}) }));
    case "session_notify": return ok(await api("POST", "/notify", {
      ...(a.id ? { id: a.id } : {}),
      message: a.message,
      ...(SPOKE_TOKEN ? { from_token: SPOKE_TOKEN } : {}),
      ...(PARENT_HINT ? { parent_hint: PARENT_HINT } : {}),
    }));
    case "session_wait": {
      // Long wait: pi's MCP client times idle requests out at 60s, but progress
      // notifications keep resetting it — tick while the hub holds the poll.
      const progressToken = rawParams?._meta?.progressToken;
      let tick = 0;
      const timer = progressToken !== undefined ? setInterval(() => {
        try {
          process.stdout.write(JSON.stringify({
            jsonrpc: "2.0", method: "notifications/progress",
            params: { progressToken, progress: ++tick, message: "waiting" },
          }) + "\n");
        } catch {}
      }, 10000) : null;
      timer?.unref?.();
      try {
        return ok(await api("POST", "/wait", {
          wait: a.wait, id: a.id, session: a.session, event: a.event, timeout: a.timeout,
        }));
      } finally {
        if (timer) clearInterval(timer);
      }
    }
    case "session_abort": return ok(await api("POST", `/sessions/${encodeURIComponent(a.id)}/abort`));
    case "session_spawn": return ok(await api("POST", "/sessions", {
      workdir: a.workdir, model: a.model, name: a.name, system_prompt: a.system_prompt, prompt: a.prompt,
      resume: a.resume, resume_flags: a.resume_flags,
      ...(SPOKE_TOKEN ? { from_token: SPOKE_TOKEN } : {}),
      ...(PARENT_HINT ? { parent_hint: PARENT_HINT } : {}),
    }));
    case "session_resume": return ok(await api("POST", `/sessions/${encodeURIComponent(a.id)}/resume`, { workdir: a.workdir, model: a.model, name: a.name, system_prompt: a.system_prompt, prompt: a.prompt, resume_flags: a.resume_flags }));
    case "session_stop": return ok(await api("POST", `/sessions/${encodeURIComponent(a.id)}/stop`));
    case "session_compact": return ok(await api("POST", `/sessions/${encodeURIComponent(a.id)}/compact`));
    case "session_set_name": return ok(await api("POST", `/sessions/${encodeURIComponent(a.id)}/set_name`, { name: a.name }));
    default: return { content: [{ type: "text", text: JSON.stringify({ error: "unknown tool" }) }], isError: true };
  }
}

function handle(req) {
  const { method, id, params } = req;
  if (id == null) return null;
  if (method === "initialize") return { jsonrpc: "2.0", id, result: { protocolVersion: params?.protocolVersion || "2024-11-05", capabilities: { tools: {} }, serverInfo: SERVER_INFO } };
  if (method === "ping") return { jsonrpc: "2.0", id, result: {} };
  if (method === "tools/list") return { jsonrpc: "2.0", id, result: { tools: TOOLS } };
  if (method === "tools/call") return callTool(params?.name, params?.arguments || {}, params).then((result) => ({ jsonrpc: "2.0", id, result }));
  return { jsonrpc: "2.0", id, error: { code: -32601, message: "method not found" } };
}

let buf = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  buf += chunk;
  let idx;
  while ((idx = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, idx).trim(); buf = buf.slice(idx + 1);
    if (!line) continue;
    let resp;
    try { resp = handle(JSON.parse(line)); } catch { resp = { jsonrpc: "2.0", id: null, error: { code: -32700, message: "parse error" } }; }
    if (resp) Promise.resolve(resp).then((r) => { process.stdout.write(JSON.stringify(r) + "\n"); });
  }
});
