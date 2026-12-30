// test-spawn-resolve.mjs — tests for the Windows-aware spawn target resolution.
// Run: node test-spawn-resolve.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { parseShimEntry, resolveSpawnCommand } from "./spawn-resolve.mjs";

const CMD_SHIM = `@ECHO off\r
GOTO start\r
:find_dp0\r
SET dp0=%~dp0\r
EXIT /b\r
:start\r
SETLOCAL\r
CALL :find_dp0\r
IF EXIST "%dp0%\\node.exe" (\r
  SET "_prog=%dp0%\\node.exe"\r
) ELSE (\r
  SET "_prog=node"\r
)\r
endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & "%_prog%"  "%dp0%\\node_modules\\@danik-51\\a-pi-coding-agent\\dist\\bundle\\cli.js" %*\r
`;

const SH_SHIM = `#!/bin/sh
basedir=$(dirname "$(echo "$0" | sed -e 's,\\\\,/,g')")
node "$basedir/node_modules/@danik-51/a-pi-coding-agent/dist/bundle/cli.js" "$@"
`;

function fixture(setup) {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), "spawn-resolve-"));
	try {
		return setup(dir);
	} finally {
		fs.rmSync(dir, { recursive: true, force: true });
	}
}

test("parseShimEntry: npm cmd-shim (%dp0%) resolves to the entry", () => {
	fixture((dir) => {
		fs.mkdirSync(path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle"), { recursive: true });
		fs.writeFileSync(path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle/cli.js"), "// entry\n");
		assert.equal(
			parseShimEntry(CMD_SHIM, dir),
			path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle/cli.js"));
	});
});

test("parseShimEntry: npm sh-shim ($basedir) resolves to the same entry", () => {
	fixture((dir) => {
		fs.mkdirSync(path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle"), { recursive: true });
		fs.writeFileSync(path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle/cli.js"), "// entry\n");
		assert.equal(
			parseShimEntry(SH_SHIM, dir),
			path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle/cli.js"));
	});
});

test("parseShimEntry: a body without a node_modules entry is not a shim", () => {
	assert.equal(parseShimEntry("@ECHO off\necho hello\n", os.tmpdir()), null);
});

test("parseShimEntry: an entry pointing at a missing file is not accepted", () => {
	assert.equal(parseShimEntry(CMD_SHIM, os.tmpdir()), null);
});

test("win32: a bare name resolves through the npm shim to node + entry", () => {
	fixture((dir) => {
		fs.mkdirSync(path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle"), { recursive: true });
		fs.writeFileSync(path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle/cli.js"), "// entry\n");
		fs.writeFileSync(path.join(dir, "a-pi.cmd"), CMD_SHIM);
		const r = resolveSpawnCommand("a-pi", { platform: "win32", pathValue: dir, nodeBin: "node.exe", execPathDir: "/nope" });
		assert.deepEqual(r, {
			command: "node.exe",
			prefixArgs: [path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle/cli.js")],
		});
	});
});

test("win32: the extension-less shim counts too (npm installs both)", () => {
	fixture((dir) => {
		fs.mkdirSync(path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle"), { recursive: true });
		fs.writeFileSync(path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle/cli.js"), "// entry\n");
		fs.writeFileSync(path.join(dir, "a-pi"), SH_SHIM);
		const r = resolveSpawnCommand("a-pi", { platform: "win32", pathValue: dir, nodeBin: "node.exe", execPathDir: "/nope" });
		assert.deepEqual(r.command, "node.exe");
		assert.deepEqual(r.prefixArgs, [path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle/cli.js")]);
	});
});

test("win32: a native .exe wins over shims and runs as-is", () => {
	fixture((dir) => {
		fs.writeFileSync(path.join(dir, "a-pi.exe"), "MZ");
		fs.writeFileSync(path.join(dir, "a-pi.cmd"), CMD_SHIM);
		const r = resolveSpawnCommand("a-pi", { platform: "win32", pathValue: dir, nodeBin: "node.exe", execPathDir: "/nope" });
		assert.deepEqual(r, { command: path.join(dir, "a-pi.exe"), prefixArgs: [] });
	});
});

test("win32: an unparseable shim fails honestly instead of spawning a dead target", () => {
	fixture((dir) => {
		fs.writeFileSync(path.join(dir, "a-pi.cmd"), "@ECHO off\r\necho not a shim\r\n");
		assert.throws(
			() => resolveSpawnCommand("a-pi", { platform: "win32", pathValue: dir, nodeBin: "node.exe", execPathDir: "/nope" }),
			/A_PI_BIN/);
	});
});

test("win32: an unknown bare name falls through to spawn as-is (honest ENOENT upstream)", () => {
	const r = resolveSpawnCommand("no-such-tool", { platform: "win32", pathValue: os.tmpdir(), nodeBin: "node.exe", execPathDir: "/nope" });
	assert.deepEqual(r, { command: "no-such-tool", prefixArgs: [] });
});

test("posix: a bare name resolves via PATH with the execute bit (behaviour unchanged)", () => {
	fixture((dir) => {
		const bin = path.join(dir, "a-pi");
		fs.writeFileSync(bin, "#!/bin/sh\n");
		fs.chmodSync(bin, 0o755);
		const r = resolveSpawnCommand("a-pi", { platform: "linux", pathValue: dir, execPathDir: "/nope" });
		assert.deepEqual(r, { command: bin, prefixArgs: [] });
	});
});

test("posix: a non-executable file is skipped (behaviour unchanged)", () => {
	fixture((dir) => {
		fs.writeFileSync(path.join(dir, "a-pi"), "#!/bin/sh\n");
		fs.chmodSync(bin_(dir), 0o644);
		const r = resolveSpawnCommand("a-pi", { platform: "linux", pathValue: dir, execPathDir: "/nope" });
		assert.deepEqual(r, { command: "a-pi", prefixArgs: [] });
	});
	function bin_(dir) { return path.join(dir, "a-pi"); }
});

test("an absolute/relative target passes through untouched on every platform", () => {
	for (const platform of ["win32", "linux"]) {
		assert.deepEqual(
			resolveSpawnCommand("C:\\tools\\a-pi.cmd", { platform, execPathDir: "/nope" }),
			{ command: "C:\\tools\\a-pi.cmd", prefixArgs: [] });
	}
});

test("arguments never reach a shell: the descriptor keeps them as argv", () => {
	// By construction resolveSpawnCommand returns { command, prefixArgs } and the
	// caller spawns with an args array — user-controlled --name/--append-system-prompt
	// values cannot become command-line syntax. Assert the shape that guarantees it.
	fixture((dir) => {
		fs.mkdirSync(path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle"), { recursive: true });
		fs.writeFileSync(path.join(dir, "node_modules/@danik-51/a-pi-coding-agent/dist/bundle/cli.js"), "// entry\n");
		fs.writeFileSync(path.join(dir, "a-pi.cmd"), CMD_SHIM);
		const r = resolveSpawnCommand("a-pi", { platform: "win32", pathValue: dir, nodeBin: "node.exe", execPathDir: "/nope" });
		assert.ok(Array.isArray(r.prefixArgs) && r.prefixArgs.every((a) => typeof a === "string"));
	});
});
