// mcp-client.mjs — общий MCP-клиент к pihub/mcp.mjs (переиспользуется оркестраторами).
import { spawn } from "node:child_process";

export class McpClient {
  constructor(mcpPath) {
    this.child = spawn("node", [mcpPath], { stdio: ["pipe", "pipe", "ignore"] });
    this.pending = new Map(); this.buf = ""; this.id = 0;
    this.child.stdout.on("data", (c) => {
      this.buf += c; let i;
      while ((i = this.buf.indexOf("\n")) >= 0) {
        const line = this.buf.slice(0, i); this.buf = this.buf.slice(i + 1);
        if (!line.trim()) continue;
        try { const d = JSON.parse(line); const p = this.pending.get(d.id); if (p) { this.pending.delete(d.id); p(d); } } catch {}
      }
    });
    this.call("initialize", { protocolVersion: "2025-06-18" });
  }
  call(name, args) {
    const id = ++this.id;
    return new Promise((res) => {
      this.pending.set(id, res);
      this.child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method: "tools/call", params: { name, arguments: args || {} } }) + "\n");
      setTimeout(() => { if (this.pending.has(id)) { this.pending.delete(id); res({ error: "timeout" }); } }, 150000);
    });
  }
  async tool(name, args) { const r = await this.call(name, args); try { return JSON.parse(r.result.content[0].text); } catch { return { error: r.error || "bad" }; } }
  close() { try { this.child.kill(); } catch {} }
}

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// параллельный мониторинг набора сессий до idle
export async function monitorParallel(mcp, tasks, live, log, maxMin = 20) {
  const done = new Set();
  for (let i = 0; i < maxMin * 4 && done.size < tasks.length; i++) {
    const states = await Promise.all(tasks.map((t) => live[t.name] ? mcp.tool("session_state", { id: live[t.name] }) : Promise.resolve({})));
    const line = tasks.map((t, k) => { const s = (states[k] || {}).state || {}; return `${t.name}: idle=${s.idle} tok=${(s.usage || {}).tokens}`; }).join("  |  ");
    log(line);
    tasks.forEach((t, k) => { const s = (states[k] || {}).state || {}; if (s.idle === true && i > 2) done.add(t.name); });
    if (done.size < tasks.length) await sleep(15000); else await sleep(6000);
  }
}
