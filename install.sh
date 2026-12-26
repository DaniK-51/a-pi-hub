#!/usr/bin/env bash
# install.sh — установка A-Pi-Hub (менеджер pi-сессий) в систему.
#   ~/.local/share/a-pi-hub     файлы менеджера (hub.mjs, mcp*.mjs, ui/)
#   ~/.local/bin/a-pi-hub       команда менеджера
#   ~/.local/bin/a-pi-spoke     лаунчер spoke-процесса (a-pi)
#   MCP "a-pi-hub" в ~/.pi/agent/mcp.json
#   systemd user-сервис a-pi-hub.service (автозапуск менеджера)
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # каталог репо (a-pi-hub)
SHARE="$HOME/.local/share"
BIN="$HOME/.local/bin"
NODE_BIN="$(command -v node)"
mkdir -p "$SHARE" "$BIN"

echo "== 1. копирую менеджер в $SHARE/a-pi-hub =="
rm -rf "$SHARE/a-pi-hub"
mkdir -p "$SHARE/a-pi-hub"
cp "$SRC/hub.mjs" "$SRC/mcp.mjs" "$SRC/mcp-client.mjs" "$SHARE/a-pi-hub/"
cp -r "$SRC/ui" "$SHARE/a-pi-hub/ui"
echo "   a-pi-hub -> $SHARE/a-pi-hub"

echo "== 2. команды в $BIN =="
cat > "$BIN/a-pi-hub" <<EOF
#!/usr/bin/env bash
# a-pi-hub: менеджер pi-сессий (hub-and-spoke).
exec "${NODE_BIN}" "$SHARE/a-pi-hub/hub.mjs" "\$@"
EOF
# Лаунчер spoke-процесса: a-pi (форк pi со spoke-функционалом).
# Если ваш spoke-бинарь лежит в другом месте — укажите A_PI_BIN или
# отредактируйте лаунчер; хаб обращается к нему через A_PI_SPOKE_BIN.
cat > "$BIN/a-pi-spoke" <<'EOF'
#!/usr/bin/env bash
# a-pi-spoke: a-pi (форк pi со spoke-функционалом) как spoke-процесс A-Pi-Hub.
exec "${A_PI_BIN:-a-pi}" "$@"
EOF
chmod +x "$BIN/a-pi-hub" "$BIN/a-pi-spoke"
echo "   a-pi-hub   -> $BIN/a-pi-hub"
echo "   a-pi-spoke -> $BIN/a-pi-spoke"

echo "== 3. MCP-регистрация (a-pi-hub) в ~/.pi/agent/mcp.json =="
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

echo "== 4. systemd user-сервис a-pi-hub (автозапуск менеджера) =="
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
