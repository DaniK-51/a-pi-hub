// a-pi-hub console — процессо-центричный UX (как стандартный pi).
// Показывает запущенные a-pi (spoke) (независимо от того, кто их запустил).
// Поток: запуск процесса → выбор сессии/новая → чат. Всё ходит в a-pi-hub API.
const API = "";
const state = { view: "launch", procs: [], current: null, pid: null, mode: "message", events: null, cmdMode: false, spinner: null };

const $ = (id) => document.getElementById(id);
const esc = (s) => (s ?? "").toString().replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

// ---- markdown -> безопасный HTML (сначала экранируем, потом разметка) ----
function mdInline(s) {
  return s
    .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
    .replace(/(^|[^*\w])\*([^*\n]+)\*/g, "$1<em>$2</em>")
    .replace(/~~([^~]+)~~/g, "<del>$1</del>")
    .replace(/\[([^\]]+)\]\((https?:\/\/[^)\s]+)\)/g, '<a href="$2" target="_blank" rel="noopener">$1</a>')
    .replace(/(^|[\s(])(https?:\/\/[^\s<)]+)/g, '$1<a href="$2" target="_blank" rel="noopener">$2</a>');
}
function md(src) {
  if (src == null) return "";
  let t = esc(String(src));
  const blocks = [], ics = [];
  t = t.replace(/```(\w*)\n?([\s\S]*?)```/g, (m, lang, code) => {
    blocks.push(`<pre class="md-pre"><code>${code.replace(/\n$/, "")}</code></pre>`);
    return `\u0000B${blocks.length - 1}\u0000`;
  });
  t = t.replace(/`([^`\n]+)`/g, (m, c) => { ics.push(`<code class="md-code">${c}</code>`); return `\u0000I${ics.length - 1}\u0000`; });
  const lines = t.split("\n");
  let html = "", inUl = false, inOl = false;
  const close = () => { if (inUl) { html += "</ul>"; inUl = false; } if (inOl) { html += "</ol>"; inOl = false; } };
  for (const raw of lines) {
    const line = raw.trimEnd();
    if (/^\s*#{1,6}\s+/.test(line)) { close(); html += `<div class="md-h">${mdInline(line.replace(/^\s*#{1,6}\s+/, ""))}</div>`; continue; }
    if (/^\s*(---+|\*\*\*+)\s*$/.test(line)) { close(); html += "<hr>"; continue; }
    if (/^\s*&gt;\s?/.test(line)) { close(); html += `<blockquote>${mdInline(line.replace(/^\s*&gt;\s?/, ""))}</blockquote>`; continue; }
    if (/^\s*[-*+]\s+/.test(line)) { if (!inUl) { close(); html += "<ul>"; inUl = true; } html += `<li>${mdInline(line.replace(/^\s*[-*+]\s+/, ""))}</li>`; continue; }
    if (/^\s*\d+[.)]\s+/.test(line)) { if (!inOl) { close(); html += "<ol>"; inOl = true; } html += `<li>${mdInline(line.replace(/^\s*\d+[.)]\s+/, ""))}</li>`; continue; }
    if (!line.trim()) { close(); continue; }
    close(); html += `<div>${mdInline(line)}</div>`;
  }
  close();
  html = html.replace(/\u0000I(\d+)\u0000/g, (m, i) => ics[+i]);
  html = html.replace(/\u0000B(\d+)\u0000/g, (m, i) => blocks[+i]);
  return html;
}
async function api(path, opts = {}) {
  try { const r = await fetch(API + path, { headers: { "Content-Type": "application/json" }, ...opts }); return await r.json(); }
  catch (e) { return { ok: false, error: String(e) }; }
}

// ---------- views ----------
function show(view) {
  state.view = view;
  for (const v of ["launch", "picker", "chat"]) $(`view-${v}`).classList.toggle("hidden", v !== view);
}

// ---------- sidebar: запущенные процессы a-pi (spoke) ----------
function procStatus(s) {
  if (s.state && s.state.idle === false) return ["running", "работает"];
  return ["idle", "готов"];
}
async function loadProcs() {
  const d = await api("/sessions");
  state.procs = (d.sessions || []).filter((s) => s.connected); // все живые spoke
  const list = $("proc-list");
  list.innerHTML = state.procs.map((s) => {
    const [cls, label] = procStatus(s);
    return `<button class="session ${s.id === state.current ? "active" : ""}" data-id="${esc(s.id)}" data-pid="${esc(s.pid || "")}">
      <div class="top"><span class="status ${cls}"></span><span class="name">${esc(s.name || s.id.slice(0, 12))}</span></div>
      <div class="meta"><span class="tag">${esc(s.source || "spoke")}</span><span>${esc(s.model || "")}</span>
      <span class="pid">pid ${esc(String(s.pid || "—"))}</span></div>
    </button>`;
  }).join("") || `<div class="muted" style="padding:12px 16px">нет запущенных процессов<br><br>Нажмите <b>+</b> чтобы запустить a-pi.</div>`;
  $("proc-count").textContent = `${state.procs.length} запущено`;
  list.querySelectorAll(".session").forEach((b) => b.addEventListener("click", () => openSession(b.dataset.id, b.dataset.pid)));
}

// ---------- launch ----------
async function launchProcess(workdir, model, name) {
  const d = await api("/sessions", { method: "POST", body: JSON.stringify({ workdir, model, name }) });
  if (!d.ok) { alert("Ошибка: " + (d.error || "?")); return null; }
  await sleep(1200); await loadProcs();
  // найти процесс по pid (стабильный идентификатор процесса)
  const p = state.procs.find((x) => String(x.pid) === String(d.pid)) || state.procs[state.procs.length - 1];
  return p;
}

// ---------- picker (выбор сессии / новая) ----------
async function showPicker() {
  show("picker");
  const d = await api("/sessions");
  const disks = (d.sessions || []).filter((s) => s.source === "disk").sort((a, b) => (b.lastActivity || 0) - (a.lastActivity || 0));
  state.diskSessions = disks;
  renderSessCards(disks);
}
function renderSessCards(disks) {
  const q = ($("p-search").value || "").toLowerCase();
  const cards = disks.filter((s) => !q || (s.id + (s.cwd || "") + (s.model || "")).toLowerCase().includes(q));
  $("sess-cards").innerHTML = cards.map((s) => `
    <button class="sess-card" data-id="${esc(s.id)}" data-file="${esc(s.file || "")}">
      <div class="t">${esc((s.lastMessage && s.lastMessage.text) || s.id.slice(0, 16))}</div>
      <div class="m"><span>${esc((s.cwd || "").split("/").pop())}</span><span>${esc(s.model || "")}</span>
      <span>${s.messageCount || 0} сообщ.</span><span>${esc(s.id.slice(0, 8))}</span>
      <span class="take resume" data-id="${esc(s.id)}" title="Resume this session in a new process">▶ resume</span>
      <span class="take" data-file="${esc(s.file || "")}" title="Взять в запущенный процесс">↗ в процесс</span></div>
    </button>`).join("") || `<div class="muted" style="padding:12px">сессий не найдено</div>`;
  // клик по карточке — ПОКАЗАТЬ чат (просмотр транскрипта)
  $("sess-cards").querySelectorAll(".sess-card").forEach((b) =>
    b.addEventListener("click", (e) => {
      if (e.target.classList.contains("resume")) { resumeSession(e.target.dataset.id); return; }
      if (e.target.classList.contains("take")) { switchToSession(e.target.dataset.file); return; }
      openSession(b.dataset.id);
    }));
}

// ---------- session ops на текущем процессе ----------
function currentProcId() { return state.current; }
// Hub-level resume: respawn a new a-pi process for a dead session (POST /sessions/:id/resume).
async function resumeSession(id) {
  const r = await api(`/sessions/${encodeURIComponent(id)}/resume`, { method: "POST", body: "{}" });
  if (r.ok) {
    await sleep(1200); await loadProcs();
    await openSession(r.resumedFrom || id, r.pid);
  } else alert("resume: " + (r.error || "?"));
}
async function switchToSession(file) {
  if (!state.current) { alert("Сначала запустите процесс"); return; }
  const r = await api(`/sessions/${state.current}/switch_session`, { method: "POST", body: JSON.stringify({ path: file }) });
  if (r.ok && r.session && r.session.sessionId) { await sleep(800); await loadProcs(); await openSession(r.session.sessionId, state.pid); }
  else alert("Не удалось: " + (r.error || r.result && JSON.stringify(r.result) || "?"));
}
async function newSession() {
  if (!state.current) { alert("Сначала запустите процесс"); return; }
  const r = await api(`/sessions/${state.current}/new_session`, { method: "POST", body: "{}" });
  if (r.ok && r.session && r.session.sessionId) { await sleep(800); await loadProcs(); await openSession(r.session.sessionId, state.pid); }
  else alert("Не удалось: " + (r.error || "?"));
}
async function forkSession() {
  if (!state.current) return;
  const r = await api(`/sessions/${state.current}/fork`, { method: "POST", body: "{}" });
  if (r.ok && r.session && r.session.sessionId) { await sleep(800); await loadProcs(); await openSession(r.session.sessionId, state.pid); }
  else alert("fork: " + (r.error || "?"));
}

function classify(role, text) {
  const isActivity = /^\s*(→|…)/.test(text || "");
  if (role === "user") return { kind: "user", expand: false };
  if (role === "toolResult" || role === "tool") return { kind: "tool", expand: true };
  if (role === "assistant") return isActivity ? { kind: "tool", expand: true } : { kind: "assistant", who: "assistant", expand: (text || "").length > 240 };
  return { kind: "system", expand: false };
}

// ---------- chat ----------
function addMsg(kind, text, who, expandable) {
  const inner = $("stream-inner");
  const el = document.createElement("div");
  el.className = `msg ${kind}`;
  let bodyHtml;
  if (kind === "tool") {
    const shown = text || "";
    const cut = shown.length > 2000;
    bodyHtml = esc(cut ? shown.slice(0, 2000) : shown) + (cut ? "\n…" : "");
    expandable = expandable || cut;
  } else {
    bodyHtml = md(text);
  }
  el.innerHTML = `${who ? `<div class="who">${esc(who)}</div>` : ""}<div class="bubble">${bodyHtml}</div>${expandable ? `<div class="expand">▸ раскрыть</div>` : ""}`;
  if (expandable) el.addEventListener("click", () => expand(who || kind, text));
  inner.appendChild(el);
  $("stream").scrollTo({ top: $("stream").scrollHeight, behavior: "smooth" });
  return el;
}
async function openSession(id, pid) {
  state.current = id; if (pid) state.pid = pid;
  show("chat");
  await loadProcs();
  const s = await api(`/sessions/${id}`);
  $("chat-title").textContent = s.name || id.slice(0, 12);
  $("chat-sub").textContent = `pid ${s.pid || "—"} · ${s.model || ""} · ${id.slice(0, 8)}`;
  $("stop-proc").disabled = false;
  if (state.spinner) { state.spinner.remove(); state.spinner = null; }
  $("stream-inner").innerHTML = "";
  const m = await api(`/sessions/${id}/messages`);
  const entries = m.entries || [];
  if (!entries.length) addMsg("system", "Пустая сессия. Напишите сообщение или выполните команду.");
  for (const e of entries) {
    const role = e.role || "system";
    const text = e.text || e.preview || "";
    const c = classify(role, text);
    if (!text) continue;
    addMsg(c.kind, text, c.who, c.expand);
  }
  if (state.events) { try { state.events.close(); } catch {} }
  if (s && s.connected) { try { state.events = new EventSource(`/sessions/${id}/events`); } catch { state.events = null; } }
  else state.events = null;
  if (state.events) state.events.onmessage = (ev) => {
    try {
      const d = JSON.parse(ev.data);
      if (d.kind === "event" && d.event) {
        const e = d.event;
        if (e.event === "message_end" && e.message) {
          const role = e.message.role;
          if (role === "user") return; // показано оптимистично в send() — не дублируем
          const c = classify(role, e.message.text || "");
          if (role === "assistant") {
            if (state.spinner) { state.spinner.remove(); state.spinner = null; }
            addMsg("assistant", e.message.text || "", "assistant", c.expand);
          } else {
            addMsg(c.kind, e.message.text || "", c.who, c.expand);
          }
        } else if (e.event === "tool_execution_end") {
          addMsg("tool", `[tool] ${e.toolName || ""}`, null, true);
        } else if (e.event === "agent_settled") loadProcs();
      }
    } catch {}
  };
}

// ---------- send / command ----------
async function send() {
  const text = $("input").value.trim();
  if (!text || !state.current) return;
  if (state.cmdMode) { $("input").value = ""; await runCommand(text); return; }
  // Оптимистично показываем user-сообщение; SSE его не перерисовывает (без дубля).
  addMsg("user", text); $("input").value = "";
  const d = await api(`/sessions/${state.current}/${state.mode}`, { method: "POST", body: JSON.stringify({ message: text }) });
  if (d && d.ok === false) alert("send: " + (d.error || "?"));
  if (state.mode === "message") {
    const el = addMsg("assistant", "", "assistant");
    el.querySelector(".bubble").innerHTML = `<span class="spin"></span> <span class="muted">думает</span>`;
    if (state.spinner) state.spinner.remove();
    state.spinner = el;
  }
  loadProcs();
}
async function runCommand(cmd) {
  if (!state.current) return;
  if (!cmd.startsWith("/")) cmd = "/" + cmd;
  addMsg("system", `команда: ${cmd}`);
  await api(`/sessions/${state.current}/command`, { method: "POST", body: JSON.stringify({ command: cmd }) });
  loadProcs();
}

// ---------- expansion window ----------
function expand(title, body) {
  $("expand-title").textContent = title || "Раскрытие";
  $("expand-body").textContent = body || "";
  $("expand-dialog").showModal();
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---------- init ----------
function initTheme() {
  if (localStorage.getItem("a-pi-hub-theme") === "dark") document.documentElement.classList.add("dark");
  $("theme-toggle").addEventListener("click", () => {
    document.documentElement.classList.toggle("dark");
    localStorage.setItem("a-pi-hub-theme", document.documentElement.classList.contains("dark") ? "dark" : "light");
  });
}
function initCmdDialog() {
  const cmds = ["/new", "/resume", "/compact", "/model", "/name", "/thinking", "/help"];
  $("cmd-list").innerHTML = cmds.map((c) => `<span class="chip mono">${c}</span>`).join("");
  $("cmd-list").querySelectorAll(".chip").forEach((c) => c.addEventListener("click", () => { $("cmd-input").value = c.textContent + " "; $("cmd-input").focus(); }));
  $("cmd-run").addEventListener("click", async () => { const v = $("cmd-input").value.trim(); if (v) await runCommand(v); $("cmd-dialog").close(); });
}
async function init() {
  initTheme(); initCmdDialog();
  setInterval(loadProcs, 4000);
  // старт: если есть живой процесс — в чат, иначе запуск
  await loadProcs();
  if (state.procs.length) { const p = state.procs[0]; openSession(p.id, p.pid); } else show("launch");

  $("launch-go").addEventListener("click", async () => {
    const p = await launchProcess($("lw-workdir").value.trim(), $("lw-model").value.trim(), $("lw-name").value.trim() || undefined);
    if (p) { state.pid = p.pid; state.current = p.id; showPicker(); }
  });
  $("launch-btn").addEventListener("click", () => $("launch-dialog").showModal());
  $("ld-go").addEventListener("click", async () => {
    const p = await launchProcess($("ld-workdir").value.trim(), $("ld-model").value.trim(), $("ld-name").value.trim() || undefined);
    $("launch-dialog").close();
    if (p) { state.pid = p.pid; state.current = p.id; showPicker(); }
  });

  $("pick-session").addEventListener("click", showPicker);
  $("to-picker").addEventListener("click", showPicker);
  $("p-new").addEventListener("click", newSession);
  $("p-fork").addEventListener("click", forkSession);
  $("p-search").addEventListener("input", () => renderSessCards(state.diskSessions || []));

  $("stop-proc").addEventListener("click", async () => { if (state.current) { await api(`/sessions/${state.current}/stop`, { method: "POST" }); state.current = null; show("launch"); loadProcs(); } });
  $("refresh") && $("refresh").addEventListener("click", loadProcs);

  $("send").addEventListener("click", send);
  $("cmd-toggle").addEventListener("click", () => {
    state.cmdMode = !state.cmdMode;
    $("cmd-toggle").classList.toggle("on", state.cmdMode);
    $("input").placeholder = state.cmdMode ? "команда, напр. /compact" : "Сообщение агенту…";
    if (state.cmdMode) $("cmd-dialog").showModal();
  });
  $("input").addEventListener("keydown", (e) => {
    if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); send(); }
  });
  document.querySelectorAll("[data-mode]").forEach((c) => c.addEventListener("click", () => {
    state.mode = c.dataset.mode;
    document.querySelectorAll("[data-mode]").forEach((x) => x.classList.remove("active"));
    c.classList.add("active");
  }));
  // закрытие окон
  $("expand-close").addEventListener("click", () => $("expand-dialog").close());
  $("cmd-close").addEventListener("click", () => $("cmd-dialog").close());
  $("ld-close").addEventListener("click", () => $("launch-dialog").close());
}
init();
