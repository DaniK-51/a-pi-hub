#!/usr/bin/env node
// test-kill-tree.mjs — the process-tree kill contract (kill-tree.mjs):
//   1. method selection: win32 -> taskkill /PID <pid> /T /F, POSIX -> group
//      kill(-pid), with child.kill() as the shared fallback;
//   2. a REAL tree kill on the current platform: parent -> grandchild, the
//      parent is killed and the grandchild must stop (no orphans).
// The selection tests inject fakes (no processes), so they run everywhere and
// prove the win32 branch even on a POSIX dev box; the real test runs on whatever
// platform executes it (Linux/macOS in test-hub.sh, Windows in CI).
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import { killTree } from "./kill-tree.mjs";

const pass = (name) => console.log(`ok - ${name}`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---------- 1. method selection (injected fakes) ----------
{
  const calls = [];
  const method = killTree({ pid: 1234 }, {
    platform: "win32",
    execFileSync: (file, args, opts) => { calls.push({ file, args, opts }); },
  });
  assert.equal(method, "taskkill");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].file, "taskkill.exe");
  assert.deepEqual(calls[0].args, ["/PID", "1234", "/T", "/F"]);
  assert.equal(calls[0].opts.windowsHide, true);
  pass("win32 kills the whole tree via taskkill /T /F");
}
{
  let direct = 0;
  const method = killTree({ pid: 1234, kill: () => { direct++; } }, {
    platform: "win32",
    execFileSync: () => { throw new Error("taskkill unavailable"); },
  });
  assert.equal(method, "child.kill");
  assert.equal(direct, 1, "fallback must still take the direct child");
  pass("win32 falls back to child.kill when taskkill fails");
}
{
  const killed = [];
  const method = killTree({ pid: 1234 }, {
    platform: "linux",
    kill: (p) => { killed.push(p); },
  });
  assert.equal(method, "group");
  assert.deepEqual(killed, [-1234], "POSIX must signal the process group (negative pid)");
  pass("POSIX kills the process group (kill -pid)");
}
{
  let direct = 0;
  const method = killTree({ pid: 1234, kill: () => { direct++; } }, {
    platform: "darwin",
    kill: () => { throw new Error("no such process"); },
  });
  assert.equal(method, "child.kill");
  assert.equal(direct, 1);
  pass("POSIX falls back to child.kill when the group is gone");
}
{
  assert.equal(killTree({}), "noop");
  assert.equal(killTree(null), "noop");
  pass("no pid -> noop (adopted records without a live child)");
}

// ---------- 2. a real tree kill on this platform ----------
{
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "a-pi-hub-kill-tree-"));
  const beat = path.join(tmp, "beat.log");
  const gpidFile = path.join(tmp, "grandchild.pid");
  const gscript = path.join(tmp, "grandchild.mjs");
  const pscript = path.join(tmp, "parent.mjs");
  fs.writeFileSync(gscript, `
import fs from "node:fs";
fs.writeFileSync(${JSON.stringify(gpidFile)}, String(process.pid));
setInterval(() => { fs.appendFileSync(${JSON.stringify(beat)}, Date.now() + "\\n"); }, 100);
`);
  fs.writeFileSync(pscript, `
import { spawn } from "node:child_process";
spawn(process.execPath, [${JSON.stringify(gscript)}], { stdio: "ignore" });
setInterval(() => {}, 1000);   // stay alive like the hub's children do
`);
  // detached, exactly like the hub spawns its children: the parent leads its
  // own process group, so the tree kill must take the grandchild with it.
  const parent = spawn(process.execPath, [pscript], { detached: true, stdio: "ignore" });
  try {
    // wait until the grandchild is alive and beating
    let started = false;
    for (let i = 0; i < 100; i++) {
      await sleep(100);
      if (fs.existsSync(gpidFile) && fs.existsSync(beat) && fs.statSync(beat).size > 0) { started = true; break; }
    }
    assert.ok(started, "grandchild never started beating");

    const method = killTree(parent);
    assert.ok(method === "group" || method === "taskkill", `unexpected method: ${method}`);

    // The grandchild must stop beating: wait for the kill to land, then prove
    // the file no longer grows (a zombie would still be dead-but-present, so
    // heartbeats — not pid probes — are the honest signal).
    await sleep(500);
    const sizeAfterKill = fs.existsSync(beat) ? fs.statSync(beat).size : 0;
    await sleep(700);
    const sizeLater = fs.existsSync(beat) ? fs.statSync(beat).size : 0;
    assert.equal(sizeLater, sizeAfterKill, "grandchild kept running after the tree kill (orphan!)");
    pass(`real tree kill on ${process.platform} took the grandchild with the parent (method: ${method})`);
  } finally {
    try { process.kill(-parent.pid); } catch { try { parent.kill(); } catch {} }
    try { fs.rmSync(tmp, { recursive: true, force: true }); } catch {}
  }
}

console.log("ALL KILL-TREE TESTS PASSED");
