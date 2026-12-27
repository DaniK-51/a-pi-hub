// mcp.mjs — MCP (stdio) тонкий клиент к A-Pi-Hub. Чтобы агенты (pi/Claude/IDE)
// управляли pi-сессиями через менеджер.
//
// Регистрация: добавить в ~/.pi/agent/mcp.json:
//   { "a-pi-hub": { "command": "node", "args": ["/path/a-pi-hub/mcp.mjs"] } }
// Требуется запущенный хаб: node hub.mjs

const BASE = process.env.A_PI_HUB_URL_HTTP || "http://127.0.0.1:8788";
// Bearer-токен API хаба (для сетевого режима): A_PI_HUB_API_TOKEN или
// A_PI_HUB_TOKEN. Локальный хаб пускает и без токена.
const API_TOKEN = process.env.A_PI_HUB_API_TOKEN || process.env.A_PI_HUB_TOKEN || null;
const SERVER_INFO = { name: "a-pi-hub", version: "0.1.0" };

async function api(method, path, body) {
  const opt = { method, headers: { "Content-Type": "application/json" } };
  if (API_TOKEN) opt.headers["Authorization"] = `Bearer ${API_TOKEN}`;
  if (body) opt.body = JSON.stringify(body);
  try {
    const r = await fetch(BASE + path, opt);
    return await r.json();
  } catch (e) {
    return { ok: false, error: String(e) + ". Is the hub running? (node hub.mjs)" };
  }
}

const A = { type: "object", properties: { id: { type: "string" } }, required: ["id"] };
const TOOLS = [
  { name: "sessions_list", description: "List pi sessions with their state (source, status: connected/disconnected/dead/unknown/disk, queuedMessages).", inputSchema: { type: "object", properties: {} } },
  { name: "session_state", description: "Session state: idle, model, thinking, usage/context.", inputSchema: A },
  { name: "session_messages", description: "Session transcript (history). For disk sessions read from the .jsonl; optional limit/offset.", inputSchema: { type: "object", properties: { id: { type: "string" }, limit: { type: "integer", minimum: 0 }, offset: { type: "integer", minimum: 0 } }, required: ["id"] } },
  { name: "session_events", description: "Session event feed (snapshot of the live spoke event buffer; empty for disk sessions).", inputSchema: { type: "object", properties: { id: { type: "string" }, limit: { type: "integer", minimum: 0 } }, required: ["id"] } },
  { name: "sessions_status", description: "Batch status of several sessions by a list of ids.", inputSchema: { type: "object", properties: { ids: { type: "array", items: { type: "string" } } }, required: ["ids"] } },
  { name: "session_send", description: "Send a message (prompt) — starts a turn. queue:true — enqueue if the session is dead (delivered on its next connect/resume).", inputSchema: { type: "object", properties: { id: { type: "string" }, message: { type: "string" }, queue: { type: "boolean" } }, required: ["id", "message"] } },
  { name: "session_steer", description: "Steer a running session.", inputSchema: { type: "object", properties: { id: { type: "string" }, message: { type: "string" } }, required: ["id", "message"] } },
  { name: "session_follow_up", description: "Message delivered after the current turn finishes (pi follow_up). queue:true — enqueue if the session is dead (delivered on its next connect/resume).", inputSchema: { type: "object", properties: { id: { type: "string" }, message: { type: "string" }, queue: { type: "boolean" } }, required: ["id", "message"] } },
  { name: "session_abort", description: "Abort the current operation.", inputSchema: A },
  { name: "session_spawn", description: "Create a new pi session (spoke). workdir — working directory; optional model, name, system_prompt, prompt (first message after registration), resume ('continue' | session id | path to .jsonl — resume an existing session instead of a new one), resume_flags (restrictive flags replayed on resume: --tools, --no-tools, --system-prompt etc.).", inputSchema: { type: "object", properties: { workdir: { type: "string" }, model: { type: "string" }, name: { type: "string" }, system_prompt: { type: "string" }, prompt: { type: "string" }, resume: { type: "string" }, resume_flags: { type: "array", items: { type: "string" } } }, required: ["workdir"] } },
  { name: "session_resume", description: "Resume a dead session by id (respawn the spoke with --session <session file>). Optional workdir (defaults to the session cwd), model, name, system_prompt, prompt, resume_flags. Refused if the session is alive/connected.", inputSchema: { type: "object", properties: { id: { type: "string" }, workdir: { type: "string" }, model: { type: "string" }, name: { type: "string" }, system_prompt: { type: "string" }, prompt: { type: "string" }, resume_flags: { type: "array", items: { type: "string" } } }, required: ["id"] } },
  { name: "session_stop", description: "Stop a hub-created session (kill the process).", inputSchema: A },
  { name: "session_compact", description: "Compact the session context.", inputSchema: A },
  { name: "session_set_name", description: "Set the session name.", inputSchema: { type: "object", properties: { id: { type: "string" }, name: { type: "string" } }, required: ["id", "name"] } },
];

const ok = (p) => ({ content: [{ type: "text", text: JSON.stringify(p, null, 2) }] });

async function callTool(name, a) {
  switch (name) {
    case "sessions_list": return ok(await api("GET", "/sessions"));
    case "sessions_status": return ok(await api("POST", "/sessions/status", { ids: a.ids }));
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
    case "session_abort": return ok(await api("POST", `/sessions/${encodeURIComponent(a.id)}/abort`));
    case "session_spawn": return ok(await api("POST", "/sessions", { workdir: a.workdir, model: a.model, name: a.name, system_prompt: a.system_prompt, prompt: a.prompt, resume: a.resume, resume_flags: a.resume_flags }));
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
  if (method === "tools/call") return callTool(params?.name, params?.arguments || {}).then((result) => ({ jsonrpc: "2.0", id, result }));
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
