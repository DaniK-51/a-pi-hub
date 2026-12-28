#!/usr/bin/env bash
# install.sh — установка A-Pi-Hub (менеджер pi-сессий) в систему.
#   ~/.local/share/a-pi-hub     файлы менеджера (hub.mjs, mcp*.mjs, ui/)
#   ~/.local/bin/a-pi-hub       команда менеджера
#   MCP "a-pi-hub" в ~/.pi/agent/mcp.json
#   systemd user-сервис a-pi-hub.service (автозапуск менеджера)
# The a-pi-spoke launcher is no longer installed: the hub spawns plain `a-pi`
# (with builtin spoke). See README: "Spoke env contract".
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # каталог репо (a-pi-hub)
SHARE="$HOME/.local/share"
BIN="$HOME/.local/bin"
NODE_BIN="$(command -v node)"
mkdir -p "$SHARE" "$BIN"

echo "== 1. копирую менеджер в $SHARE/a-pi-hub =="
# Transition guard: the deprecated legacy launcher (a-pi-spoke) loads
# pi-spoke.ts from this directory. Do not silently destroy it — keep it in
# place so the legacy path survives until a-pi with builtin spoke is installed.
LEGACY_SPOKE_TS=""
restore_legacy_spoke_ts() {
  if [ -n "$LEGACY_SPOKE_TS" ] && [ -f "$LEGACY_SPOKE_TS" ]; then
    mkdir -p "$SHARE/a-pi-hub"
    if cp -p "$LEGACY_SPOKE_TS" "$SHARE/a-pi-hub/pi-spoke.ts" 2>/dev/null; then
      rm -f "$LEGACY_SPOKE_TS"
    else
      echo "   ! failed to restore $SHARE/a-pi-hub/pi-spoke.ts — the backup is kept at $LEGACY_SPOKE_TS" >&2
    fi
  fi
}
if [ -f "$SHARE/a-pi-hub/pi-spoke.ts" ]; then
  LEGACY_SPOKE_TS="$(mktemp)"
  cp -p "$SHARE/a-pi-hub/pi-spoke.ts" "$LEGACY_SPOKE_TS"
  trap restore_legacy_spoke_ts EXIT   # never lose the file, even on abort
fi
rm -rf "$SHARE/a-pi-hub"
mkdir -p "$SHARE/a-pi-hub"
cp "$SRC/hub.mjs" "$SRC/mcp.mjs" "$SRC/mcp-client.mjs" "$SHARE/a-pi-hub/"
cp -r "$SRC/ui" "$SHARE/a-pi-hub/ui"
if [ -n "$LEGACY_SPOKE_TS" ]; then
  restore_legacy_spoke_ts
  trap - EXIT
  echo "   ! $SHARE/a-pi-hub/pi-spoke.ts kept (deprecated; used only by the legacy a-pi-spoke launcher)."
  echo "     Remove it together with a-pi-spoke once a-pi with builtin spoke is installed."
fi
echo "   a-pi-hub -> $SHARE/a-pi-hub"

echo "== 2. команды в $BIN =="
cat > "$BIN/a-pi-hub" <<EOF
#!/usr/bin/env bash
# a-pi-hub: менеджер pi-сессий (hub-and-spoke).
exec "${NODE_BIN}" "$SHARE/a-pi-hub/hub.mjs" "\$@"
EOF
chmod +x "$BIN/a-pi-hub"
echo "   a-pi-hub   -> $BIN/a-pi-hub"
# The hub spawns bare `a-pi` (builtin spoke) — no launcher is installed.
# `a-pi-spoke` is deprecated; an existing file is left untouched on purpose:
# mid-migration it may still be the legacy launcher a running hub spawns.
# It is safe to remove once a-pi with builtin spoke is installed.
if [ -e "$BIN/a-pi-spoke" ]; then
  echo "   ! $BIN/a-pi-spoke still exists (deprecated legacy spoke launcher) — kept."
  echo "     The hub no longer uses it; remove it after installing a-pi with builtin spoke."
fi

echo "== 3. a-pi check (the hub spawns plain a-pi) =="
# The hub resolves a bare target at spawn time against its own PATH and then
# next to its node (see resolveSpawnTarget in hub.mjs) — mirror both lookups
# here so the verdict matches what the hub will do. The node directory is taken
# from node itself (exact parity with path.dirname(process.execPath), portable:
# no readlink -f, which BSD/macOS do not have).
node_dir="$("$NODE_BIN" -p "require('node:path').dirname(process.execPath)")"
find_a_pi() {   # $1 = target (path or bare name); echoes the resolved path
  case "$1" in
    */*) [ -f "$1" ] && [ -x "$1" ] && { echo "$1"; return 0; } ;;
    *)
      _hit="$(command -v "$1" 2>/dev/null || true)"
      if [ -z "$_hit" ] || [ ! -f "$_hit" ]; then
        _hit=""
        [ -f "$node_dir/$1" ] && [ -x "$node_dir/$1" ] && _hit="$node_dir/$1"
      fi
      if [ -n "$_hit" ]; then echo "$_hit"; return 0; fi
      ;;
  esac
  return 1
}
if [ -n "${A_PI_BIN:-}" ]; then
  A_PI_FOUND="$(find_a_pi "$A_PI_BIN" || true)"
  if [ -n "$A_PI_FOUND" ]; then
    echo "   a-pi -> $A_PI_FOUND  (A_PI_BIN override)"
  else
    echo "   ! A_PI_BIN=$A_PI_BIN does not resolve to an executable file"
    echo "     (checked this shell's PATH and $node_dir)."
    echo "     The hub spawns it as-is — hub-created sessions will fail until it is fixed."
    PLAIN_A_PI="$(find_a_pi a-pi || true)"
    if [ -n "$PLAIN_A_PI" ]; then
      echo "     Plain a-pi exists at $PLAIN_A_PI — unset A_PI_BIN to use it."
    else
      echo "     Install a-pi (https://github.com/DaniK-51/a-pi): npm i -g @danik-51/a-pi-coding-agent"
      echo "     or build the a-pi submodule."
    fi
  fi
else
  A_PI_FOUND="$(find_a_pi a-pi || true)"
  if [ -n "$A_PI_FOUND" ]; then
    echo "   a-pi -> $A_PI_FOUND"
  else
    echo "   ! a-pi not found (A_PI_BIN is not set; a-pi resolves neither on PATH"
    echo "     nor next to $node_dir)."
    echo "     Hub-created sessions need a-pi with builtin spoke."
    echo "     Install a-pi (https://github.com/DaniK-51/a-pi): npm i -g @danik-51/a-pi-coding-agent"
    echo "     or build the a-pi submodule. Without a-pi the hub still serves"
    echo "     disk sessions, the REST API and the web console."
  fi
fi

echo "== 4. MCP-регистрация (a-pi-hub) в ~/.pi/agent/mcp.json =="
MCP_JSON="$HOME/.pi/agent/mcp.json"
python3 - "$SHARE" "$MCP_JSON" <<'PYEOF'
import json, os, sys
share, mcp_json = sys.argv[1], sys.argv[2]
entry = {"command": "node", "args": [os.path.join(share, "a-pi-hub", "mcp.mjs")],
         "description": "A-Pi-Hub — управление pi-сессиями (actions/sensors как в TUI)"}
data = {}
if os.path.exists(mcp_json):
    try: data = json.load(open(mcp_json, encoding="utf-8"))
    except Exception: data = {}
data.setdefault("mcpServers", {})["a-pi-hub"] = entry
os.makedirs(os.path.dirname(mcp_json), exist_ok=True)
json.dump(data, open(mcp_json, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print("   mcp 'a-pi-hub' ->", entry["args"][0])
PYEOF

echo "== 5. systemd user-сервис a-pi-hub (автозапуск менеджера) =="
UNIT_DIR="$HOME/.config/systemd/user"
mkdir -p "$UNIT_DIR"
cat > "$UNIT_DIR/a-pi-hub.service" <<EOF
[Unit]
Description=A-Pi-Hub — менеджер pi-сессий (hub-and-spoke)
After=default.target

[Service]
Type=simple
ExecStart=${NODE_BIN} $SHARE/a-pi-hub/hub.mjs
Environment=A_PI_HUB_PORT=8788
Environment=A_PI_HUB_HOST=127.0.0.1
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
EOF
# В headless-окружении (CI/SSH-сессия без user-bus) systemctl --user недоступен —
# это не ошибка установки: файлы уже на месте, сервис можно запустить вручную.
if command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload 2>/dev/null; then
  systemctl --user enable --now a-pi-hub.service 2>/dev/null && echo "   a-pi-hub.service включён и запущен" || echo "   ! не удалось запустить сервис (можно вручную: a-pi-hub &)"
else
  echo "   systemd user-сессия недоступна — запускайте: a-pi-hub &"
fi

echo
echo "Готово. Проверка:"
echo "  a-pi-hub &             # менеджер (или уже работает как сервис)"
echo "  curl -s http://127.0.0.1:8788/sessions"
echo "  open http://127.0.0.1:8788/   # веб-консоль"
