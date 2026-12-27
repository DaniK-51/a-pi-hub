// ui/palette-logic.js — pure command-palette logic for the a-pi-hub console.
//
// No DOM, no dependencies: one ESM module used by the browser (ui/app.js is the
// thin DOM layer over it) and by Node (behavioral tests in test-hub.sh).
//
// The palette is a small state machine:
//   selection stage — a filtered list plus a selection; Enter picks the entry;
//   argument stage  — an entry with `args` is staged and the input becomes its
//                     argument (typing must never retarget the staged entry);
//   execution       — entry + argument compile into a command request
//                     (postAction/payload) that the DOM layer executes.
// Key handling is a pure function (state, key, input, ctx) -> { state, effect },
// so every behavior below is testable without a browser.

// The action vocabulary. `args` (if any) is the argument prompt label; the
// entry is then staged before running. `build(arg, ctx)` compiles the request
// descriptor; ctx is { sessionId } of the open session (may be null).
// Descriptors: { type: "deliverMessage" | "postAction" | "runCommand" |
// "resumeSession" | "stopProcess" | "showState" | "showEvents" | "openSession" |
// "newSession" | "forkSession" | "pickSession" | "launchProcess" |
// "toggleTheme" | "error", ... } — executed by ui/app.js (executeCommand).
export const PALETTE_ACTIONS = [
  { name: "send message", desc: "start a turn with a message", args: "message",
    build: (a, c) => ({ type: "deliverMessage", id: c.sessionId, mode: "message", message: a }) },
  { name: "steer", desc: "steer the running session", args: "message",
    build: (a, c) => ({ type: "deliverMessage", id: c.sessionId, mode: "steer", message: a }) },
  { name: "follow up", desc: "deliver after the current turn", args: "message",
    build: (a, c) => ({ type: "deliverMessage", id: c.sessionId, mode: "follow_up", message: a }) },
  { name: "abort", desc: "abort the current operation",
    build: (a, c) => ({ type: "postAction", id: c.sessionId, action: "abort" }) },
  { name: "compact context", desc: "compact the session context",
    build: (a, c) => ({ type: "postAction", id: c.sessionId, action: "compact" }) },
  { name: "rename session", desc: "set the session name (set_name)", args: "name",
    build: (a, c) => ({ type: "postAction", id: c.sessionId, action: "set_name", body: { name: a } }) },
  { name: "resume session", desc: "resume this session in a new process",
    build: (a, c) => ({ type: "resumeSession", id: c.sessionId }) },
  { name: "stop process", desc: "stop the hub-created process",
    build: (a, c) => ({ type: "stopProcess", id: c.sessionId }) },
  { name: "session state", desc: "show the session state (sensors)",
    build: (a, c) => ({ type: "showState", id: c.sessionId }) },
  { name: "session events", desc: "show the live event feed snapshot",
    build: (a, c) => ({ type: "showEvents", id: c.sessionId }) },
  { name: "session history", desc: "open the session transcript",
    build: (a, c) => ({ type: "openSession", id: c.sessionId }) },
  { name: "pick session", desc: "browse all sessions with history", needsSession: false,
    build: () => ({ type: "pickSession" }) },
  { name: "new session", desc: "new session in the running process",
    build: (a, c) => ({ type: "newSession", id: c.sessionId }) },
  { name: "fork session", desc: "fork the current session",
    build: (a, c) => ({ type: "forkSession", id: c.sessionId }) },
  { name: "launch process", desc: "launch a new a-pi process", needsSession: false,
    build: () => ({ type: "launchProcess" }) },
  { name: "set model", desc: "slash command /model", args: "model",
    build: (a, c) => ({ type: "runCommand", id: c.sessionId, command: "/model " + a }) },
  { name: "set thinking level", desc: "slash command /thinking", args: "off | low | medium | high",
    build: (a, c) => ({ type: "runCommand", id: c.sessionId, command: "/thinking " + a }) },
  { name: "slash command", desc: "run any pi slash command", args: "command",
    build: (a, c) => ({ type: "runCommand", id: c.sessionId, command: withSlash(a) }) },
  { name: "toggle theme", desc: "switch light/dark theme", needsSession: false,
    build: () => ({ type: "toggleTheme" }) },
];

function withSlash(cmd) {
  const s = String(cmd ?? "");
  return s.startsWith("/") ? s : "/" + s;
}

// Filter entries by query over name and description. Ranking: name prefix,
// name substring, description substring; ties keep the vocabulary order.
// The query is trimmed and case-insensitive; an empty query lists everything.
export function paletteFilter(query, entries = PALETTE_ACTIONS) {
  const s = (query || "").trim().toLowerCase();
  if (!s) return [...entries];
  const score = (it) => {
    const n = it.name.toLowerCase();
    const d = (it.desc || "").toLowerCase();
    if (n.startsWith(s)) return 0;
    if (n.includes(s)) return 1;
    if (d.includes(s)) return 2;
    return -1;
  };
  return entries.map((it, i) => ({ it, sc: score(it), i }))
    .filter((x) => x.sc >= 0)
    .sort((a, b) => a.sc - b.sc || a.i - b.i)
    .map((x) => x.it);
}

// Fresh palette state: the full list, first entry selected, no staged entry.
export function initialPaletteState(entries = PALETTE_ACTIONS) {
  return { items: [...entries], sel: 0, stage: null };
}

// Typing filters the list in the selection stage only. In the argument stage
// the input is the argument of the staged entry — it must never refilter the
// list or move the selection (retargeting regression guard).
export function setPaletteQuery(state, query) {
  if (state.stage) return state;
  return { ...state, items: paletteFilter(query), sel: 0 };
}

// Compile entry + argument into a command request (postAction/payload).
// Unknown actions and session-bound actions without an open session become
// { type: "error" } descriptors — never a crash, the DOM layer alerts the user.
export function buildRequest(entry, arg, ctx = {}) {
  if (!entry || typeof entry.build !== "function") {
    return { type: "error", message: `unknown action: ${(entry && entry.name) || "?"}` };
  }
  if (entry.needsSession !== false && !ctx.sessionId) {
    return { type: "error", message: "No open session" };
  }
  return entry.build(arg, ctx);
}

// Pure key handling: (state, key, input value, ctx) -> { state, effect }.
// Effects: { type: "none" } | { type: "close" } | { type: "focus-input" } |
// { type: "stage", entry } | { type: "require-arg", entry } |
// { type: "run", command } — the DOM layer renders/focuses/executes them.
export function handlePaletteKey(state, key, input = "", ctx = {}) {
  if (key === "Escape") {
    // Esc cancels whatever stage is open and closes the palette.
    return { state: { ...state, stage: null }, effect: { type: "close" } };
  }
  if (key === "Tab") {
    // The input is the single focus stop of the overlay (focus trap).
    return { state, effect: { type: "focus-input" } };
  }
  if (key === "ArrowDown" || key === "ArrowUp") {
    // Arrows navigate the selection stage only; the argument stage is inert.
    if (state.stage || !state.items.length) return { state, effect: { type: "none" } };
    const delta = key === "ArrowDown" ? 1 : -1;
    const sel = (state.sel + delta + state.items.length) % state.items.length;
    return { state: { ...state, sel }, effect: { type: "none" } };
  }
  if (key === "Enter") {
    // In the argument stage the staged entry runs — never the list selection.
    const entry = state.stage || state.items[state.sel];
    if (!entry) return { state, effect: { type: "none" } };
    if (state.stage) {
      const arg = String(input ?? "").trim();
      if (!arg) return { state, effect: { type: "require-arg", entry } };
      return { state: { ...state, stage: null }, effect: { type: "run", command: buildRequest(entry, arg, ctx) } };
    }
    if (entry.args) return { state: { ...state, stage: entry }, effect: { type: "stage", entry } };
    return { state, effect: { type: "run", command: buildRequest(entry, undefined, ctx) } };
  }
  return { state, effect: { type: "none" } };
}
