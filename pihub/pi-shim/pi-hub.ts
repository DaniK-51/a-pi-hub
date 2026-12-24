// pi-hub.ts — тонкий шим pi (минимальное изменение): подключает pi-сессию к piHub.
//
// Загрузка:  pi --extension /path/to/pi-hub.ts
// (env: PIHUB_URL, по умолчанию ws://127.0.0.1:8788/spoke)
//
// Сессия сама дозванивается до хаба (hub-and-spoke), регистрируется, стримит
// sensors (события/состояние) и исполняет actions (message/steer/follow_up/
// abort/compact/set_name/get_state/get_messages) — то же, что пользователь в TUI.
// Переподключается при обрыве.

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const HUB_URL = process.env.PIHUB_URL || "ws://127.0.0.1:8788/spoke";

export default function (pi: ExtensionAPI) {
  let ctx: any = null;
  let ws: any = null;
  let sessionId: string | null = null;

  const capture = (_e: any, c: any) => { if (c) ctx = c; };

  const snapshotState = () => {
    const sm = ctx?.sessionManager;
    let usage: any = null;
    try { usage = ctx?.getContextUsage?.() ?? null; } catch { /* ignore */ }
    return {
      idle: ctx?.isIdle?.() ?? null,
      pending: ctx?.hasPendingMessages?.() ?? null,
      model: ctx?.model?.id ?? ctx?.model ?? null,
      thinkingLevel: ctx?.thinkingLevel ?? null,
      usage,
      sessionId: sm?.getSessionId?.() ?? sessionId,
      sessionName: sm?.getSessionName?.() ?? null,
      cwd: sm?.getCwd?.() ?? null,
    };
  };

  const send = (obj: any) => { try { ws?.readyState === 1 && ws.send(JSON.stringify(obj)); } catch { /* ignore */ } };

  const connect = () => {
    try {
      ws = new WebSocket(HUB_URL);
    } catch (e) {
      setTimeout(connect, 3000); return;
    }
    ws.onopen = () => {
      const sm = ctx?.sessionManager;
      sessionId = sm?.getSessionId?.() ?? `pid-${process.pid}`;
      send({
        kind: "register", sessionId,
        name: sm?.getSessionName?.() ?? null, cwd: sm?.getCwd?.() ?? process.cwd(),
        model: ctx?.model?.id ?? ctx?.model ?? null, pid: process.pid,
        state: snapshotState(),
      });
      // синхронизируем текущее состояние
      send({ kind: "state", state: snapshotState() });
    };
    ws.onmessage = async (ev: any) => {
      let msg: any; try { msg = JSON.parse(ev.data); } catch { return; }
      if (msg.kind !== "action") return;
      const result = await runAction(msg.action, msg.params || {});
      send({ kind: "ack", aid: msg.aid, result });
    };
    ws.onclose = () => { ws = null; setTimeout(connect, 3000); };
    ws.onerror = () => { try { ws?.close(); } catch {} };
  };

  const runAction = async (action: string, p: any): Promise<any> => {
    try {
      switch (action) {
        case "message": await pi.sendUserMessage(p.message ?? ""); return { ok: true };
        case "steer":
          pi.sendMessage({ customType: "pihub", content: p.message ?? "", display: true }, { deliverAs: "steer", triggerTurn: true });
          return { ok: true };
        case "follow_up":
          pi.sendMessage({ customType: "pihub", content: p.message ?? "", display: true }, { deliverAs: "followUp", triggerTurn: true });
          return { ok: true };
        case "abort": ctx?.abort?.(); return { ok: true };
        case "compact": await ctx?.compact?.(); return { ok: true };
        case "set_name": await (pi as any).setSessionName?.(p.name ?? ""); return { ok: true };
        case "get_state": return { ok: true, state: snapshotState() };
        case "get_messages": {
          const sm = ctx?.sessionManager;
          const entries = sm?.buildContextEntries?.() ?? sm?.getEntries?.() ?? [];
          return { ok: true, count: entries.length, entries: entries.map(summarizeEntry) };
        }
        default: return { ok: false, error: `unknown action: ${action}` };
      }
    } catch (e) {
      return { ok: false, error: String(e) };
    }
  };

  // ---- sensors: события pi -> хаб ----
  const forward = (name: string) => (event: any, c: any) => {
    capture(null, c);
    try {
      const { message, ...rest } = event || {};
      send({ kind: "event", event: { event: name, ...rest, message: message ? summarize(message) : undefined } });
    } catch { /* ignore */ }
    send({ kind: "state", state: snapshotState() });
  };
  for (const name of [
    "message_start", "message_end", "turn_start", "turn_end",
    "tool_execution_start", "tool_execution_end", "agent_start", "agent_settled",
  ]) {
    pi.on(name as any, forward(name) as any);
  }

  pi.on("session_start", async (_e, c) => {
    capture(null, c);
    if (!ws) connect();
    else send({ kind: "state", state: snapshotState() });
  });
  pi.on("session_shutdown" as any, async () => { try { ws?.close(); } catch {} ws = null; });
}

function summarize(m: any) {
  if (!m) return undefined;
  const content = m.content;
  let text = "";
  if (typeof content === "string") text = content;
  else if (Array.isArray(content)) {
    text = content.map((b: any) => (b?.type === "text" ? b.text : b?.type === "toolcall" ? `[tool:${b.toolName}]` : b?.type === "thinking" ? "[think]" : "")).join("");
  }
  return { role: m.role, text: text.slice(0, 800), stopReason: m.stopReason };
}
function summarizeEntry(e: any) {
  return { type: e?.type, role: e?.message?.role ?? e?.role, id: e?.id, preview: summarize(e?.message)?.text?.slice(0, 300) };
}
