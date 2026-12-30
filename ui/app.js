// a-pi-hub console — процессо-центричный UX (как стандартный pi).
// Показывает запущенные a-pi (spoke) (независимо от того, кто их запустил).
// Поток: запуск процесса → выбор сессии/новая → чат. Всё ходит в a-pi-hub API.
import { initialPaletteState, setPaletteQuery, handlePaletteKey } from "./palette-logic.js";
const API = "";
const state = { view: "launch", procs: [], current: null, pid: null, mode: "message", events: null, cmdMode: false, spinner: null, notifications: [], seg: "running", searchResults: null };
let searchTimer = null;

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
// ---------- API tokens: only temporaries in storage (issue #16) ----------
// The browser keeps ONLY a temporary token (plus its id and expiry) — the
// static A_PI_HUB_API_TOKEN is entered in the dialog, exchanged for a
// temporary one (POST /auth/tokens) and never persisted anywhere afterwards.
const TOKEN_KEYS = ["aPiHubToken", "aPiHubTokenId", "aPiHubTokenExpires"];

// Expiry in ms for Date.now() comparisons: the API speaks unix seconds; a
// legacy ms stamp from a pre-release build is normalized, not trusted.
function tokenExpiryMs() {
  let exp = Number(localStorage.getItem("aPiHubTokenExpires") || 0); // unix seconds
  if (exp > 4e9) exp = Math.floor(exp / 1000); // legacy ms epoch
  return exp * 1000;
}

function apiToken() {
  try {
    const t = localStorage.getItem("aPiHubToken") || "";
    if (t && tokenExpiryMs() > Date.now()) return t;
    if (t) clearApiToken(); // expired, or legacy format without an expiry — exchange again
  } catch {}
  return "";
}

function clearApiToken() {
  try {
    for (const k of TOKEN_KEYS) { localStorage.removeItem(k); sessionStorage.removeItem(k); }
  } catch {}
  updateTokenExpiry();
}

function storeApiToken(minted) {
  try {
    localStorage.setItem("aPiHubToken", minted.token);
    localStorage.setItem("aPiHubTokenId", minted.id || "");
    localStorage.setItem("aPiHubTokenExpires", String(minted.expiresAt || 0));
    sessionStorage.removeItem("aPiHubToken");
  } catch {}
  updateTokenExpiry();
}

// «Сессия истекает через Nч» — the temporary token's lifetime, shown in the sidebar.
function updateTokenExpiry() {
  const el = $("token-expiry");
  if (!el) return;
  const t = localStorage.getItem("aPiHubToken") || "";
  const expMs = tokenExpiryMs();
  if (!t || !expMs) { el.textContent = ""; el.title = ""; return; }
  const left = expMs - Date.now();
  if (left <= 0) { el.textContent = "сессия истекла"; el.title = ""; return; }
  el.textContent = left >= 3600000
    ? `сессия истекает через ${(left / 3600000).toFixed(left >= 36000000 ? 0 : 1)}ч`
    : `сессия истекает через ${Math.max(1, Math.round(left / 60000))}м`;
  el.title = `временный токен действителен до ${new Date(expMs).toLocaleString()}`;
}

// Exchange the static token for a temporary one: the static goes into this
// call only and afterwards lives neither in memory nor in storage.
async function mintApiToken(staticToken) {
  try {
    const r = await fetch(API + "/auth/tokens", {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${staticToken}` },
      body: "{}",
    });
    const d = await r.json().catch(() => null);
    if (r.ok && d && typeof d.token === "string") { storeApiToken(d); return d; }
  } catch {}
  return null;
}

async function api(path, opts = {}) {
  // Bearer-token API: localStorage holds only the temporary (no re-prompt per
  // tab — UX C3); on 401 a dialog asks for the STATIC token, which is minted
  // into a temporary; the 🔑 button is revoke + re-issue.
  const token = apiToken();
  const headers = { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) };
  try {
    let r = await fetch(API + path, { ...opts, headers });
    if (r.status === 401) {
      const t = window.prompt("Статический A-Pi-Hub API token (A_PI_HUB_API_TOKEN из ~/.config/a-pi-hub/env) — обменяется на временный:", "");
      if (t && t.trim()) {
        const minted = await mintApiToken(t.trim());
        if (minted) {
          headers.Authorization = `Bearer ${minted.token}`;
          r = await fetch(API + path, { ...opts, headers });
        } else {
          alert("Не удалось получить временный токен — проверьте статический токен.");
        }
      }
    }
    return await r.json();
  }
  catch (e) { return { ok: false, error: String(e) }; }
}

// Reset button: revoke the current temporary token and re-issue a fresh one.
// The static token is re-prompted for the re-issue and is again not stored.
async function resetApiToken() {
  const oldId = (localStorage.getItem("aPiHubTokenId") || "").trim();
  const oldToken = apiToken();
  if (oldToken && oldId) {
    try {
      await fetch(API + "/auth/tokens/" + encodeURIComponent(oldId), {
        method: "DELETE",
        headers: { "Content-Type": "application/json", Authorization: `Bearer ${oldToken}` },
      });
    } catch {}
  }
  clearApiToken();
  const t = window.prompt("Сброс: введите СТАТИЧЕСКИЙ токен (A_PI_HUB_API_TOKEN) для перевыпуска:", "");
  if (t && t.trim()) {
    const minted = await mintApiToken(t.trim());
    alert(minted ? "Отзыв выполнен — выдан новый временный токен." : "Перевыпуск не удался — проверьте статический токен.");
  } else {
    alert("Токен отозван — следующий запрос спросит его заново.");
  }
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

// ---------- picker: Running / History (UX E3) ----------
async function showPicker() {
  show("picker");
  const d = await api("/sessions");
  const all = d.sessions || [];
  state.runningSessions = all.filter((s) => s.source !== "disk").sort((a, b) => (b.lastActivity || 0) - (a.lastActivity || 0));
  state.diskSessions = all.filter((s) => s.source === "disk").sort((a, b) => (b.lastActivity || 0) - (a.lastActivity || 0));
  $("seg-running-n").textContent = String(state.runningSessions.length);
  $("seg-history-n").textContent = String(state.diskSessions.length);
  renderSessCards();
}
function setSeg(seg) {
  state.seg = seg;
  state.searchResults = null;
  $("p-search").value = "";
  $("seg-running").classList.toggle("active", seg === "running");
  $("seg-history").classList.toggle("active", seg === "history");
  renderSessCards();
}
function renderSessCards() {
  const seg = state.seg || "running";
  const q = ($("p-search").value || "").toLowerCase();
  let cards;
  if (seg === "history") {
    // с поиском по тексту — через sessions_search; без него — весь список
    cards = (q && state.searchResults) ? state.searchResults
      : (state.diskSessions || []).filter((s) => !q || (s.id + (s.cwd || "") + (s.model || "")).toLowerCase().includes(q));
  } else {
    cards = (state.runningSessions || []).filter((s) => !q || (s.id + (s.name || "") + (s.cwd || "")).toLowerCase().includes(q));
  }
  $("sess-cards").innerHTML = cards.map((s) => {
    const isDisk = s.source === "disk";
    const title = (s.lastMessage && s.lastMessage.text) || s.name || s.id.slice(0, 16);
    const hit = (s.matches && s.matches[0] && s.matches[0].preview)
      ? `<div class="hit">${esc(s.matches[0].preview)}</div>` : "";
    return `<button class="sess-card" data-id="${esc(s.id)}" data-file="${esc(s.file || "")}">
      <div class="t">${esc(title)}</div>${hit}
      <div class="m"><span>${esc((s.cwd || "").split("/").pop())}</span><span>${esc(s.model || "")}</span>
      <span>${s.messageCount || 0} сообщ.</span><span>${esc(s.id.slice(0, 8))}</span>
      <span class="st-chip st-${esc(s.status || "disk")}">${esc(s.status || "disk")}</span>
      ${s.queuedMessages ? `<span class="st-chip">+${s.queuedMessages} queued</span>` : ""}
      ${isDisk || s.status === "dead" ? `<span class="take resume" data-id="${esc(s.id)}" title="Resume this session in a new process">▶ resume</span>` : ""}
      ${isDisk ? `<span class="take" data-file="${esc(s.file || "")}" title="Взять в запущенный процесс">↗ в процесс</span>` : ""}</div>
    </button>`;
  }).join("") || `<div class="muted" style="padding:12px">${seg === "history" ? (q ? "по тексту ничего не найдено" : "история пуста") : "нет запущенных процессов"}</div>`;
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

// ---------- notifications feed (MCP layer: session_notify) ----------
// Minimal surface: reading the feed and the unread counter. Opening the feed
// marks everything read (the counter is "what I have not seen yet").
async function loadNotifications() {
  const d = await api("/notifications?limit=50");
  if (!d || d.ok === false) return;
  state.notifications = d.notifications || [];
  const unread = d.unread || 0;
  const badge = $("notif-count");
  if (badge) {
    badge.textContent = String(unread);
    badge.classList.toggle("hidden", unread === 0);
  }
  if ($("notif-dialog").open) renderNotifications();
}
function renderNotifications() {
  const items = state.notifications || [];
  $("notif-list").innerHTML = items.map((n) => {
    const st = n.delivered === "live" ? "connected" : n.delivered === "queued" ? "disconnected" : "unknown";
    return `<div class="notif ${n.read ? "" : "unread"}">
      <div class="m"><span class="st-chip st-${st}">${esc(n.delivered)}</span>
        <span>${esc(n.from || "api")} → ${esc(n.to)}</span>
        <span>${new Date(n.ts).toLocaleString()}</span></div>
      <div class="t">${esc(n.message)}</div>
    </div>`;
  }).join("") || `<div class="muted" style="padding:12px">нет уведомлений</div>`;
}
async function markNotificationsRead() {
  await api("/notifications/read", { method: "POST", body: JSON.stringify({ all: true }) });
  await loadNotifications();
}

// ---------- command palette (Ctrl+K) ----------
// Overlay with search over the whole action/command vocabulary. Enter runs the
// selected entry (with an argument prompt for send/steer/rename/…), Esc closes,
// arrows navigate. Accessibility: the input is a combobox over a listbox
// (aria-activedescendant) and the single focus stop of the overlay (focus trap).
// The pure model — entries, filtering, stages, keys, request building — lives
// in ui/palette-logic.js (covered by behavioral tests); this file only renders,
// focuses and executes the command request descriptors it builds.
const palette = Object.assign(initialPaletteState(), { prevFocus: null });

// Execute a command request built by ui/palette-logic.js.
function executeCommand(cmd) {
  switch (cmd.type) {
    case "deliverMessage": return deliverMessage(cmd.mode, cmd.message);
    case "postAction": return postAction(cmd.action, cmd.body);
    case "runCommand": return runCommand(cmd.command);
    case "resumeSession": return resumeSession(cmd.id);
    case "openSession": return openSession(cmd.id);
    case "stopProcess": return stopCurrent();
    case "showState": return showState();
    case "showEvents": return showEvents();
    case "newSession": return newSession();
    case "forkSession": return forkSession();
    case "pickSession": return showPicker();
    case "launchProcess": return $("launch-dialog").showModal();
    case "toggleTheme": return $("theme-toggle").click();
    default: alert(cmd.message || `unknown action: ${cmd.type}`);
  }
}

// Run one palette key through the pure state machine and apply its effect.
function runPaletteKey(key, inputValue) {
  const r = handlePaletteKey(palette, key, inputValue, { sessionId: state.current });
  Object.assign(palette, r.state);
  const e = r.effect;
  if (e.type === "run") { closePalette(); executeCommand(e.command); return; }
  if (e.type === "close") { closePalette(); return; }
  renderPalette();
  if (e.type === "focus-input") $("palette-input").focus();
  else if (e.type === "require-arg") $("palette-input").placeholder = `${e.entry.name} — ${e.entry.args}: (an argument is required)`;
  else if (e.type === "stage") {
    $("palette-input").value = "";
    $("palette-input").placeholder = `${e.entry.name} — ${e.entry.args}:`;
    $("palette-input").focus();
  }
}
function runPaletteEntry() { runPaletteKey("Enter", $("palette-input").value); }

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
  Object.assign(palette, initialPaletteState());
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
function onPaletteKey(e) {
  // Focus trap and navigation: Tab never leaves the overlay. Which keys the
  // palette owns is a DOM concern (preventDefault); what they do is the pure
  // state machine in ui/palette-logic.js.
  if (!["Tab", "Escape", "ArrowDown", "ArrowUp", "Enter"].includes(e.key)) return;
  e.preventDefault();
  runPaletteKey(e.key, $("palette-input").value);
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
  updateTokenExpiry();
  setInterval(loadProcs, 4000);
  // старт: если есть живой процесс — в чат, иначе запуск
  await loadProcs();
  setInterval(loadNotifications, 4000);
  await loadNotifications();
  $("notif-btn").addEventListener("click", async () => {
    $("notif-dialog").showModal();
    renderNotifications();
    await markNotificationsRead();
  });
  $("notif-close").addEventListener("click", () => $("notif-dialog").close());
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
  $("p-search").addEventListener("input", () => {
    clearTimeout(searchTimer);
    searchTimer = setTimeout(async () => {
      const q = ($("p-search").value || "").trim();
      if (state.seg === "history" && q) {
        // поиск по тексту транскрипта — нативный sessions_search (MCP-слой)
        const r = await api("/sessions/search", { method: "POST", body: JSON.stringify({ text: q, limit: 50 }) });
        state.searchResults = r.ok ? (r.matches || []) : null;
      } else {
        state.searchResults = null;
      }
      renderSessCards();
    }, 300);
  });
  for (const b of document.querySelectorAll("#p-seg .seg-btn")) {
    b.addEventListener("click", () => setSeg(b.dataset.seg));
  }
  $("token-reset").addEventListener("click", resetApiToken);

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
    const next = setPaletteQuery(palette, $("palette-input").value);
    if (next === palette) return; // argument stage: the input is the argument, nothing to re-render
    Object.assign(palette, next);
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
