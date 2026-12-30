// kill-tree.mjs — kill a hub-created child together with its whole process
// tree. Extracted from hub.mjs so the platform choice is testable on its own
// (test-kill-tree.mjs) without booting a hub.
//
// POSIX: the hub spawns children detached, so the child leads its own process
// group — one negative-pid signal takes the process and everything it started.
// Windows: there are no process groups over signals. `process.kill(-pid)`
// cannot work there and `child.kill()` takes only the direct child, leaving
// orphaned grandchildren behind (a broken /stop and a broken shutdown). The
// tree walk is done by `taskkill /PID <pid> /T /F` — built into every Windows,
// no extra runtime (the "minimal stack" law).
//
// The function is side-effecting and returns the method it used
// ("group" | "taskkill" | "child.kill" | "noop" | "failed") so callers can
// log it and tests can assert on the selection. Deps are injectable for tests.
import { execFileSync } from "node:child_process";

export function killTree(child, opts = {}) {
  const platform = opts.platform ?? process.platform;
  const pid = child?.pid;
  if (pid === undefined || pid === null) return "noop";
  const killDirect = () => {
    try {
      if (typeof child.kill === "function") { child.kill(); return true; }
    } catch { /* already gone — nothing left to do */ }
    return false;
  };
  if (platform === "win32") {
    const exec = opts.execFileSync ?? execFileSync;
    try {
      exec("taskkill.exe", ["/PID", String(pid), "/T", "/F"], {
        windowsHide: true,
        stdio: "ignore",
        timeout: 10000,
      });
      return "taskkill";
    } catch {
      // taskkill missing/failed: better the direct child than nothing at all.
      return killDirect() ? "child.kill" : "failed";
    }
  }
  const kill = opts.kill ?? ((p) => process.kill(p));
  try {
    kill(-pid); // the whole process group (children are spawned detached)
    return "group";
  } catch {
    return killDirect() ? "child.kill" : "failed";
  }
}

