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
      <span class="st-chip st-${esc(s.status || "disk")}">${esc(s.status || "disk")}</span>
      ${s.queuedMessages ? `<span class="st-chip">+${s.queuedMessages} queued</span>` : ""}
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

// ---------- session card: status + action panel over the REST API ----------
function updateStatusChip(s) {
  const el = $("chat-status");
  const status = s?.status || (s?.connected ? "connected" : s?.source === "disk" ? "disk" : "unknown");
  el.textContent = status;
  el.className = `st-chip st-${status}`;
}
function setSessionActions(enabled) {
  for (const b of ["act-abort", "act-compact", "act-rename", "act-resume", "stop-proc"]) $(b).disabled = !enabled;
}
async function postAction(action, body) {
  if (!state.current) { alert("No open session"); return null; }
  const r = await api(`/sessions/${encodeURIComponent(state.current)}/${action}`, { method: "POST", body: JSON.stringify(body || {}) });
  if (r && r.ok === false) alert(`${action}: ${r.error || "?"}`);
  else if (r) addMsg("system", `action: ${action}${body?.message ? " — " + body.message : ""}`);
  loadProcs();
  return r;
}
async function showState() {
  const r = await api(`/sessions/${encodeURIComponent(state.current)}/state`);
  expand("session state", JSON.stringify(r.state ?? r, null, 2));
}
async function showEvents() {
  const r = await api(`/sessions/${encodeURIComponent(state.current)}/events?format=json`);
  expand("session events", JSON.stringify(r.events ?? r, null, 2));
}
async function renameCurrent() {
  const s = await api(`/sessions/${encodeURIComponent(state.current)}`);
  const name = prompt("Session name:", s.name || "");
  if (name === null) return;
  await postAction("set_name", { name: name.trim() });
  const t = await api(`/sessions/${encodeURIComponent(state.current)}`);
  $("chat-title").textContent = t.name || state.current.slice(0, 12);
}
async function stopCurrent() {
  if (!state.current) return;
  const r = await api(`/sessions/${encodeURIComponent(state.current)}/stop`, { method: "POST", body: "{}" });
  if (r && (r.ok === false || r.stopped !== true)) {
    alert("stop: " + (r.error || "?"));
    return;
  }
  state.current = null;
  setSessionActions(false);
  show("launch");
  loadProcs();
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
  updateStatusChip(s);
  $("chat-sub").textContent = `pid ${s.pid || "—"} · ${s.model || ""} · ${id.slice(0, 8)}` +
    (s.cwd ? ` · ${s.cwd}` : "") + (s.queuedMessages ? ` · ${s.queuedMessages} queued` : "");
  $("act-abort").disabled = s.connected !== true;
  $("act-compact").disabled = s.connected !== true;
  $("act-rename").disabled = s.connected !== true;
  $("act-resume").disabled = s.connected === true;
  $("stop-proc").disabled = s.source !== "hub-created";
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
async function deliverMessage(action, text) {
  if (!state.current) { alert("No open session"); return null; }
  // Оптимистично показываем user-сообщение; SSE его не перерисовывает (без дубля).
  addMsg("user", text);
  const d = await api(`/sessions/${encodeURIComponent(state.current)}/${action}`, { method: "POST", body: JSON.stringify({ message: text }) });
  if (d && d.ok === false) alert(`${action}: ${d.error || "?"}`);
  else if (action === "message") {
    const el = addMsg("assistant", "", "assistant");
    el.querySelector(".bubble").innerHTML = `<span class="spin"></span> <span class="muted">думает</span>`;
    if (state.spinner) state.spinner.remove();
    state.spinner = el;
  }
  loadProcs();
  return d;
}
async function send() {
  const text = $("input").value.trim();
  if (!text || !state.current) return;
  if (state.cmdMode) { $("input").value = ""; await runCommand(text); return; }
  $("input").value = "";
  await deliverMessage(state.mode, text);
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

// ---------- command palette (Ctrl+K) ----------
// Overlay with search over the whole action/command vocabulary. Enter runs the
// selected entry (with an argument prompt for send/steer/rename/…), Esc closes,
// arrows navigate. Accessibility: the input is a combobox over a listbox
// (aria-activedescendant) and the single focus stop of the overlay (focus trap).
const palette = { items: [], sel: 0, stage: null, prevFocus: null };

function paletteEntries() {
  const id = state.current;
  const need = (fn) => (...args) => { if (!id) { alert("No open session"); return; } return fn(...args); };
  return [
    { name: "send message", desc: "start a turn with a message", args: "message", run: need((a) => deliverMessage("message", a)) },
    { name: "steer", desc: "steer the running session", args: "message", run: need((a) => deliverMessage("steer", a)) },
    { name: "follow up", desc: "deliver after the current turn", args: "message", run: need((a) => deliverMessage("follow_up", a)) },
    { name: "abort", desc: "abort the current operation", run: need(() => postAction("abort")) },
    { name: "compact context", desc: "compact the session context", run: need(() => postAction("compact")) },
    { name: "rename session", desc: "set the session name (set_name)", args: "name", run: (a) => postAction("set_name", { name: a }) },
    { name: "resume session", desc: "resume this session in a new process", run: need(() => resumeSession(id)) },
    { name: "stop process", desc: "stop the hub-created process", run: need(stopCurrent) },
    { name: "session state", desc: "show the session state (sensors)", run: need(showState) },
    { name: "session events", desc: "show the live event feed snapshot", run: need(showEvents) },
    { name: "session history", desc: "open the session transcript", run: need(() => openSession(id)) },
    { name: "pick session", desc: "browse all sessions with history", run: showPicker },
    { name: "new session", desc: "new session in the running process", run: need(newSession) },
    { name: "fork session", desc: "fork the current session", run: need(forkSession) },
    { name: "launch process", desc: "launch a new a-pi process", run: () => $("launch-dialog").showModal() },
    { name: "set model", desc: "slash command /model", args: "model", run: need((a) => runCommand("/model " + a)) },
    { name: "set thinking level", desc: "slash command /thinking", args: "off | low | medium | high", run: need((a) => runCommand("/thinking " + a)) },
    { name: "slash command", desc: "run any pi slash command", args: "command", run: need((a) => runCommand(a)) },
    { name: "toggle theme", desc: "switch light/dark theme", run: () => $("theme-toggle").click() },
  ];
}

function paletteFilter(q) {
  const s = (q || "").trim().toLowerCase();
  const items = paletteEntries();
  if (!s) return items;
  const score = (it) => {
    const n = it.name.toLowerCase();
    const d = (it.desc || "").toLowerCase();
    if (n.startsWith(s)) return 0;
    if (n.includes(s)) return 1;
    if (d.includes(s)) return 2;
    return -1;
  };
  return items.map((it, i) => ({ it, sc: score(it), i }))
    .filter((x) => x.sc >= 0)
    .sort((a, b) => a.sc - b.sc || a.i - b.i)
    .map((x) => x.it);
}

function renderPalette() {
  const list = $("palette-list");
  const input = $("palette-input");
  if (palette.stage) {
    // Argument stage: the list is inert (no active option to announce), the
    // staged entry is what Enter will run.
    list.innerHTML = `<li class="palette-item stage" role="presentation">argument for <b>${esc(palette.stage.name)}</b> — Enter runs it, Esc closes</li>`;
    input.removeAttribute("aria-activedescendant");
    input.setAttribute("aria-expanded", "false");
    return;
  }
  input.setAttribute("aria-expanded", "true");
  if (!palette.items.length) {
    list.innerHTML = `<li class="palette-item muted" role="presentation">no matches</li>`;
    input.removeAttribute("aria-activedescendant");
    return;
  }
  list.innerHTML = palette.items.map((it, i) => `
    <li class="palette-item${i === palette.sel ? " sel" : ""}" role="option" id="pal-opt-${i}"
        aria-selected="${i === palette.sel}">
      <span class="pname">${esc(it.name)}</span><span class="pdesc">${esc(it.desc || "")}</span>
    </li>`).join("");
  list.querySelectorAll(".palette-item").forEach((el, i) => el.addEventListener("click", () => {
    if (palette.stage || i >= palette.items.length) return;
    palette.sel = i;
    runPaletteEntry();
  }));
  input.setAttribute("aria-activedescendant", `pal-opt-${palette.sel}`);
  const sel = list.querySelector(".sel");
  if (sel) sel.scrollIntoView({ block: "nearest" });
}

function openPalette() {
  const dlg = $("palette-dialog");
  palette.prevFocus = document.activeElement;
  palette.stage = null;
  palette.sel = 0;
  palette.items = paletteFilter("");
  $("palette-input").value = "";
  $("palette-input").placeholder = "Search actions and commands…";
  renderPalette();
  if (!dlg.open) dlg.showModal();
  $("palette-input").focus();
}
function closePalette() {
  const dlg = $("palette-dialog");
  if (dlg.open) dlg.close();
}
function runPaletteEntry() {
  const it = palette.stage || palette.items[palette.sel];
  if (!it) return;
  if (palette.stage) {
    // The staged entry runs — never the current list selection.
    const arg = $("palette-input").value.trim();
    if (!arg) {
      $("palette-input").placeholder = `${it.name} — ${it.args}: (an argument is required)`;
      return;
    }
    palette.stage = null;
    closePalette();
    it.run(arg);
    return;
  }
  if (it.args) {
    palette.stage = it;
    $("palette-input").value = "";
    $("palette-input").placeholder = `${it.name} — ${it.args}:`;
    renderPalette();
    $("palette-input").focus();
    return;
  }
  closePalette();
  it.run();
}
function onPaletteKey(e) {
  // Focus trap: the input is the single focus stop — Tab never leaves the overlay.
  if (e.key === "Tab") { e.preventDefault(); $("palette-input").focus(); return; }
  if (e.key === "Escape") { e.preventDefault(); closePalette(); return; }
  if (e.key === "ArrowDown") {
    e.preventDefault();
    if (!palette.stage && palette.items.length) { palette.sel = (palette.sel + 1) % palette.items.length; renderPalette(); }
    return;
  }
  if (e.key === "ArrowUp") {
    e.preventDefault();
    if (!palette.stage && palette.items.length) { palette.sel = (palette.sel - 1 + palette.items.length) % palette.items.length; renderPalette(); }
    return;
  }
  if (e.key === "Enter") { e.preventDefault(); runPaletteEntry(); return; }
}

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

  $("stop-proc").addEventListener("click", stopCurrent);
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
  // action panel
  $("act-abort").addEventListener("click", () => postAction("abort"));
  $("act-compact").addEventListener("click", () => postAction("compact"));
  $("act-rename").addEventListener("click", renameCurrent);
  $("act-resume").addEventListener("click", () => { if (state.current) resumeSession(state.current); });
  // command palette (Ctrl+K)
  $("palette-input").addEventListener("keydown", onPaletteKey);
  $("palette-input").addEventListener("input", () => {
    if (palette.stage) return;
    palette.items = paletteFilter($("palette-input").value);
    palette.sel = 0;
    renderPalette();
  });
  $("palette-dialog").addEventListener("close", () => {
    palette.stage = null;
    if (palette.prevFocus && palette.prevFocus.focus) palette.prevFocus.focus();
    palette.prevFocus = null;
  });
  document.addEventListener("keydown", (e) => {
    // e.code keeps the shortcut working on non-Latin keyboard layouts.
    if ((e.ctrlKey || e.metaKey) && !e.altKey && !e.shiftKey && !e.repeat &&
        (e.code === "KeyK" || String(e.key).toLowerCase() === "k")) {
      e.preventDefault();
      if ($("palette-dialog").open) closePalette(); else openPalette();
    }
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
