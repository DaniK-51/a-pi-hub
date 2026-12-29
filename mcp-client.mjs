// mcp-client.mjs — общий MCP-клиент к a-pi-hub/mcp.mjs (переиспользуется оркестраторами).
import { spawn } from "node:child_process";

const DEFAULT_TIMEOUT_MS = Number(process.env.MCP_TIMEOUT_MS) || 150000;
const PROTOCOL_VERSION = "2025-06-18";

export class McpClient {
  constructor(mcpPath, { timeoutMs = DEFAULT_TIMEOUT_MS } = {}) {
    if (!mcpPath) throw new Error("McpClient: mcpPath is required");
    this.timeoutMs = timeoutMs;
    this.child = spawn("node", [mcpPath], { stdio: ["pipe", "pipe", "ignore"] });
    this.child.on("error", (e) => {
      for (const [id, res] of this.pending) {
        this.pending.delete(id);
        res({ error: `mcp spawn error: ${e.message}` });
      }
    });
    this.pending = new Map(); this.buf = ""; this.id = 0;
    this.child.stdout.on("data", (c) => {
      this.buf += c; let i;
      while ((i = this.buf.indexOf("\n")) >= 0) {
        const line = this.buf.slice(0, i); this.buf = this.buf.slice(i + 1);
        if (!line.trim()) continue;
        try { const d = JSON.parse(line); const p = this.pending.get(d.id); if (p) { this.pending.delete(d.id); p(d); } } catch {}
      }
    });
    // Настоящий MCP handshake: initialize (JSON-RPC method, не tools/call) + notifications/initialized.
    this.ready = this.request("initialize", {
      protocolVersion: PROTOCOL_VERSION,
      capabilities: {},
      clientInfo: { name: "a-pi-hub-orchestrator", version: "0.1.0" },
    }, "initialize").then(() => {
      this.notify("notifications/initialized", {});
    });
  }
  notify(method, params) {
    try {
      this.child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method, params: params || {} }) + "\n");
    } catch {}
  }
  request(method, params, label) {
    const id = ++this.id;
    const callName = label || method;
    return new Promise((res) => {
      // The timeout timer must not hold the process open (a finished one-shot
      // client would linger for the full timeout): cleared on answer, unref'd.
      const timer = setTimeout(() => {
        const pending = this.pending.get(id);
        if (pending) {
          this.pending.delete(id);
          pending({ error: `timeout: ${callName}`, call: callName });
        }
      }, this.timeoutMs);
      timer.unref?.();
      this.pending.set(id, (value) => { clearTimeout(timer); res(value); });
      const payload = { jsonrpc: "2.0", id, method, params: params || {} };
      try {
        this.child.stdin.write(JSON.stringify(payload) + "\n");
      } catch (e) {
        this.pending.delete(id);
        clearTimeout(timer);
        res({ error: `write failed: ${e.message}`, call: callName });
        return;
      }
    });
  }
  call(name, args) {
    return this.request("tools/call", { name, arguments: args || {} }, name);
  }
  async tool(name, args) {
    await this.ready.catch(() => {});
    const r = await this.call(name, args);
    if (r?.error) return { error: r.error, call: r.call || name };
    try { return JSON.parse(r.result.content[0].text); }
    catch { return { error: r.error || "bad response", call: name }; }
  }
  close() { try { this.child.kill(); } catch {} }
}

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Опрос до idle: первые WARMUP_POLLS опросов не считаем завершением (агент ещё стартует).
const WARMUP_POLLS = 3;
const POLL_INTERVAL_MS = 15000;
const IDLE_SETTLE_MS = 6000;

// параллельный мониторинг набора сессий до idle
export async function monitorParallel(mcp, tasks, live, log, maxMin = 20) {
  const done = new Set();
  for (let i = 0; i < maxMin * 4 && done.size < tasks.length; i++) {
    const states = await Promise.all(tasks.map((t) => live[t.name] ? mcp.tool("session_state", { id: live[t.name] }) : Promise.resolve({})));
    const line = tasks.map((t, k) => { const s = (states[k] || {}).state || {}; return `${t.name}: idle=${s.idle} tok=${(s.usage || {}).tokens}`; }).join("  |  ");
    log(line);
    tasks.forEach((t, k) => { const s = (states[k] || {}).state || {}; if (s.idle === true && i >= WARMUP_POLLS) done.add(t.name); });
    if (done.size < tasks.length) await sleep(POLL_INTERVAL_MS); else await sleep(IDLE_SETTLE_MS);
  }
}
