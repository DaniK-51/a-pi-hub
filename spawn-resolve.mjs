// spawn-resolve.mjs — Windows-aware resolution of the spawn target for hub-created
// agents. On Windows, npm installs CLIs as three shims (`a-pi`, `a-pi.cmd`,
// `a-pi.ps1`) whose bodies just run `node <shim dir>/node_modules/<pkg>/<entry>.js`.
// CreateProcess cannot execute those shims (the extension-less one is a shell
// script; .cmd needs cmd.exe, and `shell: true` would let user-controlled
// arguments (session names, prompts) reach the command line). So we resolve the
// shim to its real JS entry and spawn node with a plain argv — no shell at all.
//
// Returns a spawn descriptor: { command, prefixArgs } — spawn(command,
// [...prefixArgs, ...args]). On POSIX the target is passed through unchanged.
import fs from "node:fs";
import path from "node:path";

// The entry npm shims point at: <shim dir>/node_modules/<anything>/<entry>.js —
// written with either %dp0%\ (cmd-shim) or $basedir/ (sh-shim) prefixes.
const SHIM_ENTRY_RE = /node_modules[\\/][^"'%\r\n*<>|]+?\.js/;

/** Extract the JS entry an npm shim runs, or null when this is not an npm shim. */
export function parseShimEntry(shimBody, shimDir) {
	const match = SHIM_ENTRY_RE.exec(shimBody);
	if (!match) return null;
	const entry = path.resolve(shimDir, match[0].replaceAll("\\", "/"));
	try {
		if (!fs.statSync(entry).isFile()) return null;
	} catch {
		return null;
	}
	return entry;
}

/**
 * Resolve how to execute `target` on this platform.
 * - POSIX: the bare name is looked up per PATH directory (X_OK) and passed to
 *   spawn as-is — behaviour unchanged from the pre-Windows resolver.
 * - win32: a native `<name>.exe` runs as-is; an npm shim (`<name>.cmd` or the
 *   extension-less form) is resolved to its JS entry and run under node.
 *   A shim we cannot parse fails honestly instead of spawning something that
 *   cannot start. Unresolvable bare names go to spawn as-is (ENOENT surfaces
 *   upstream as the honest "spawn failed" with a hint).
 */
export function resolveSpawnCommand(target, { platform = process.platform, pathValue = process.env.PATH || "", nodeBin = process.env.NODE_BIN || "node", pathDelimiter = path.delimiter, execPathDir = path.dirname(process.execPath) } = {}) {
	const direct = { command: target, prefixArgs: [] };
	if (target.includes("/") || target.includes("\\")) return direct;
	const dirs = pathValue.split(pathDelimiter).filter(Boolean);
	dirs.push(execPathDir);
	for (const dir of dirs) {
		if (platform !== "win32") {
			const candidate = path.join(dir, target);
			try {
				if (!fs.statSync(candidate).isFile()) continue;
				fs.accessSync(candidate, fs.constants.X_OK);
				return { command: candidate, prefixArgs: [] };
			} catch { continue; }
		}
		// Windows: a native executable first, then npm's shim forms.
		const exe = path.join(dir, `${target}.exe`);
		if (fs.existsSync(exe)) return { command: exe, prefixArgs: [] };
		for (const shim of [path.join(dir, `${target}.cmd`), path.join(dir, target)]) {
			if (!fs.existsSync(shim)) continue;
			let body = "";
			try { body = fs.readFileSync(shim, "utf8"); } catch { continue; }
			const entry = parseShimEntry(body, dir);
			if (!entry) {
				throw new Error(
					`spawn target ${shim} is a shim whose entry could not be resolved; set A_PI_BIN to a-pi's cli.js or a native executable`);
			}
			return { command: nodeBin, prefixArgs: [entry] };
		}
	}
	return direct;
}
