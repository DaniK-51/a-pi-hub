// pihub console — фронтенд. Вся логика ходит в pihub REST/SSE API.
const API = "";  // тот же origin (pihub serves /ui + /api)
let current = null;      // выбранная сессия (id)
let events = null;       // EventSource
let mode = "message";    // message | steer | follow_up

const $ = (id) => document.getElementById(id);
const esc = (s) => (s ?? "").toString().replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

async function api(path, opts = {}) {
  const r = await fetch(API + path, { headers: { "Content-Type": "application/json" }, ...opts });
  try { return await r.json(); } catch { return { ok: false, error: "bad response" }; }
}

// ---------- sidebar ----------
function statusClass(s) {
  if (s.connected && s.state && s.state.idle === false) return "running";
  if (s.connected) return "idle";
  return "stopped";
}
function statusLabel(s) {
  if (s.connected && s.state && s.state.idle === false) return "работает";
  if (s.connected) return "готова";
  return "остановлена";
}
async function loadSessions() {
  const d = await api("/sessions");
  const list = $("session-list");
  const sessions = (d.sessions || []).slice().sort((a, b) => (b.lastActivity || 0) - (a.lastActivity || 0));
  list.innerHTML = sessions.map((s) => `
    <button class="session ${s.id === current ? "active" : ""}" data-id="${esc(s.id)}">
      <div class="top">
        <span class="status ${statusClass(s)}"></span>
        <span class="name">${esc(s.name || s.sessionName || s.id.slice(0, 12))}</span>
      </div>
      <div class="meta">
        <span class="tag">${esc(s.source || "disk")}</span>
        <span>${esc(s.model || "")}</span>
        <span style="margin-left:auto">${statusLabel(s)}</span>
      </div>
    </button>`).join("") || `<div class="muted" style="padding:12px">нет сессий</div>`;
  list.querySelectorAll(".session").forEach((b) => b.addEventListener("click", () => openSession(b.dataset.id)));
}

// ---------- chat ----------
function addMsg(kind, text, who) {
  const inner = $("stream-inner");
  if (inner.querySelector(".empty")) inner.innerHTML = "";
  const el = document.createElement("div");
  el.className = `msg ${kind}`;
  el.innerHTML = `${who ? `<div class="who">${esc(who)}</div>` : ""}<div class="bubble">${esc(text)}</div>`;
  inner.appendChild(el);
  $("stream").scrollTop = $("stream").streamHeight || 1e9;
  $("stream").scrollTo({ top: $("stream").scrollHeight, behavior: "smooth" });
  return el;
}

async function openSession(id) {
  current = id;
  await loadSessions();
  const s = await api(`/sessions/${id}`);
  $("chat-title").textContent = s.name || s.sessionName || id.slice(0, 12);
  $("chat-sub").textContent = `${s.model || ""} · ${s.source || ""} · ${id.slice(0, 8)}`;
  $("stop-session").disabled = false;
  $("stream-inner").innerHTML = "";
  // транскрипт
  const m = await api(`/sessions/${id}/messages`, { method: "POST", body: "{}" });
  const entries = m.entries || [];
  if (!entries.length) addMsg("system", "Пустая сессия. Напишите сообщение ниже.");
  for (const e of entries) {
    const role = e.role || (e.type === "message" ? "assistant" : "system");
    const kind = role === "user" ? "user" : role === "assistant" ? "assistant" : role === "tool" ? "tool" : "system";
    addMsg(kind, e.preview || e.text || JSON.stringify(e).slice(0, 200), role === "assistant" ? "assistant" : null);
  }
  // живые события
  if (events) events.close();
  events = new EventSource(`/sessions/${id}/events`);
  events.onmessage = (ev) => {
    try {
      const d = JSON.parse(ev.data);
      if (d.kind === "event" && d.event) {
        const e = d.event;
        if (e.event === "message_end" && e.message) {
          const role = e.message.role;
          if (role === "assistant") addMsg("assistant", e.message.text || "", "assistant");
          else if (role === "user") addMsg("user", e.message.text || "");
        } else if (e.event === "agent_settled") {
          loadSessions();
        }
      }
    } catch {}
  };
}

// ---------- send ----------
async function send() {
  const text = $("input").value.trim();
  if (!text || !current) return;
  const action = mode;
  addMsg("user", text);
  $("input").value = "";
  const body = JSON.stringify(action === "message" ? { message: text } : action === "steer" ? { message: text } : { message: text });
  await api(`/sessions/${current}/${action}`, { method: "POST", body });
  if (action === "message") {
    const el = addMsg("assistant", "…", "assistant");
    el.querySelector(".bubble").innerHTML = `<span class="spin"></span> <span class="muted">думает</span>`;
  }
  loadSessions();
}

// ---------- spawn ----------
async function createSession() {
  const workdir = $("nw-workdir").value.trim();
  const model = $("nw-model").value.trim();
  const name = $("nw-name").value.trim() || undefined;
  const d = await api("/sessions", { method: "POST", body: JSON.stringify({ workdir, model, name }) });
  if (d.ok) { await loadSessions(); setTimeout(() => { if (d.pid) { api("/sessions").then(() => loadSessions()); } }, 1500); }
  else alert("Ошибка: " + (d.error || "неизвестно"));
}

// ---------- init ----------
function initTheme() {
  const saved = localStorage.getItem("pihub-theme");
  if (saved === "dark") document.documentElement.classList.add("dark");
  $("theme-toggle").addEventListener("click", () => {
    document.documentElement.classList.toggle("dark");
    localStorage.setItem("pihub-theme", document.documentElement.classList.contains("dark") ? "dark" : "light");
  });
}
function init() {
  initTheme();
  loadSessions();
  setInterval(loadSessions, 5000);
  $("refresh").addEventListener("click", loadSessions);
  $("stop-session").addEventListener("click", async () => {
    if (!current) return;
    await api(`/sessions/${current}/stop`, { method: "POST" });
    loadSessions();
  });
  $("new-session").addEventListener("click", () => $("new-dialog").showModal());
  $("new-dialog").addEventListener("close", (e) => { if ($("new-dialog").returnValue === "create") createSession(); });
  $("send").addEventListener("click", send);
  $("input").addEventListener("keydown", (e) => {
    if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); send(); }
    else { const el = e.target; el.style.height = "auto"; el.style.height = Math.min(el.scrollHeight, 180) + "px"; }
  });
  for (const m of ["message", "steer", "followup"]) {
    const real = m === "followup" ? "follow_up" : m;
    $(`mode-${m}`).addEventListener("click", () => {
      mode = real;
      for (const x of ["message", "steer", "followup"]) $(`mode-${x}`).style.borderColor = "";
      $(`mode-${m}`).style.borderColor = "var(--primary)";
    });
  }
  $("mode-message").style.borderColor = "var(--primary)";
}
init();
