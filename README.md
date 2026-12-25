# A-Pi-Hub — менеджер pi-сессий (hub-and-spoke)

`A-Pi-Hub` (`a-pi-hub`) — локальный менеджер pi-сессий: реестр сессий,
маршрутизация actions, fan-out sensors, а также **спавн и остановка**
pi-процессов. Веб-консоль и MCP — из коробки.

Сессии подключаются к менеджеру как **spokes**. Spoke-функционал живёт в
[`a-pi`](https://github.com/DaniK-51/a-pi) — форке pi (сабмодуль этого репо):
хаб спавнит `a-pi`, а `a-pi` подключается к хабу по WS.

```
              (a-pi)             (a-pi)            (a-pi)
                 │                  │                 │
                 └──────────────►  A-Pi-Hub  ◄────────┘
   curl/MCP/UI ──────────────────────►  REST · WS · SSE
```

Три источника сессий:

- **Spokes** — pi-сессии, что сами подключились к хабу (`WS /spoke`): полное
  управление (actions) + живые sensors.
- **Disk** — существующие `.jsonl`-сессии pi на диске (`PI_SESSIONS_DIR`,
  по умолчанию `~/.pi/agent/sessions`): транскрипт/состояние чтением файла.
- **Hub-created** — хаб сам спавнит новые процессы `a-pi` через `POST /sessions`
  (с токеном `A_PI_HUB_TOKEN`, привязанным к `sessionId`); хаб держит их процессы.

## Установка и быстрый старт

```bash
# 0. клон с сабмодулем a-pi (spoke)
git clone --recurse-submodules https://github.com/DaniK-51/a-pi-hub.git
cd a-pi-hub

# 1. (опционально) установка в систему
./install.sh
#   ~/.local/share/a-pi-hub    файлы менеджера (hub.mjs, mcp.mjs, ui/)
#   ~/.local/bin/a-pi-hub      команда менеджера
#   ~/.local/bin/a-pi-spoke    лаунчер spoke-процесса (делегирует в a-pi / A_PI_BIN)
#   MCP "a-pi-hub" в ~/.pi/agent/mcp.json
#   systemd user-сервис a-pi-hub.service (автозапуск)

# 2. менеджер
node hub.mjs --port 8788        # или: a-pi-hub (после install.sh)

# 3. сессии: спавн хабом (нужен доступный a-pi-spoke, см. A_PI_SPOKE_BIN)
curl -s -X POST http://127.0.0.1:8788/sessions \
  -H 'Content-Type: application/json' \
  -d '{"workdir":"/tmp","name":"demo","prompt":"привет"}'

# 4. смотреть и управлять
curl -s http://127.0.0.1:8788/sessions
curl -s -X POST http://127.0.0.1:8788/sessions/<id>/message \
  -H 'Content-Type: application/json' -d '{"message":"привет"}'
curl -s -N http://127.0.0.1:8788/sessions/<id>/events   # живой SSE-поток

# 5. веб-консоль
open http://127.0.0.1:8788/

# 6. для агентов — MCP (~/.pi/agent/mcp.json)
#   { "mcpServers": { "a-pi-hub": { "command": "node", "args": ["/path/a-pi-hub/mcp.mjs"] } } }
```

Зависимости: **Node.js 22+** и [`a-pi`](https://github.com/DaniK-51/a-pi)
(сабмодуль; несёт собственную лицензию). Хаб работает и без собранного `a-pi`:
disk-сессии и UI доступны, спавну нужен spoke-бинарь (`A_PI_SPOKE_BIN`).

## Управление сессиями (actions) и sensors

Actions живого spoke: `message`, `steer`, `follow_up`, `stop`, `abort`,
`set_thinking`, `set_tools`, `command` (slash-команды), `new_session`,
`switch_session`, `fork`, `get_messages`. `ui_response` честно возвращает
`ok:false`: extension API pi не позволяет отвечать на `ctx.ui.*`-диалоги.

Sensors: `get_state` (idle/streaming, модель, thinking, usage/контекст),
`get_usage`, `get_messages` (транскрипт), живые события (`GET .../events`).

## API (REST)

```
GET  /health
GET  /sessions                          список всех сессий (spoke/hub-created/disk)
POST /sessions                          спавн spoke (a-pi) {workdir, model?, name?, system_prompt?, prompt?}
GET  /sessions/:id                      состояние сессии
GET  /sessions/:id/state                полный статус (sensors)
GET  /sessions/:id/messages             транскрипт (+ limit/offset)
POST /sessions/:id/message              сообщение (промпт) в сессию {message}
POST /sessions/:id/get_messages         транскрипт (то же, для MCP; + limit/offset)
GET  /sessions/:id/events               SSE живых событий; ?format=json — снимок ленты
GET|POST /sessions/status               batch-статус (?ids=a,b или {ids:[...]})
POST /sessions/:id/stop                 остановить hub-created процесс (честный 404/400 для чужих)
POST /sessions/:id/<action>             actions живого spoke (см. выше)
WS   /spoke                             подключение spokes (протокол ниже)
```

### Контракт entry (`/messages`)

Живой spoke (`a-pi`) и disk-парсер (`hub.mjs`) отдают единый формат:

```json
{ "type": "message", "role": "user", "id": "m2", "preview": "…", "text": "…" }
```

- `text` — полный текст до 200000 символов, `preview` — первые 200 символов;
- служебные артефакты `[think]` / `[tool…]` из потоковой записи зачищаются;
- ответ содержит `count` (всего), а при `limit`/`offset` — `total`, `limit`,
  `offset` и страницу `entries`.

### Безопасность HTTP API

- По умолчанию слушаем `127.0.0.1` (`A_PI_HUB_HOST`/`A_PI_HUB_PORT`).
- Мутации (`POST` и др.) требуют `Content-Type: application/json`.
- Запросы с `Origin` обязаны быть same-origin (совпадение `Host`); чужой
  `Origin` и `Origin: null` отклоняются (`403`).
- DNS-rebinding `Host` отклоняется (`403`) и для мутаций, и для чтения (GET с
  разбираемым валидным не-loopback `Host`); битый/неразбираемый `Host` в GET не
  роняет хаб (для `/health` и диагностики).
- Cross-origin WS-upgrade (`/spoke` с чужим `Origin`) тоже отклоняется.
- Локальные не-браузерные клиенты (curl/скрипты/MCP) без `Origin` работают
  как раньше; при внешнем доступе нужен auth/прокси.

## Протокол spoke↔hub (JSON over WS)

```
spoke->hub: {kind:"register",sessionId,name,cwd,model,pid,token?,state}
            {kind:"event",event}       sensors
            {kind:"state",state}       sensors
            {kind:"ack",aid,result}    ответ на action
            {kind:"ping"|"pong"}       heartbeat
hub->spoke: {kind:"action",aid,action,params}   actions
            {kind:"ping",t}                   heartbeat
```

`sessionId <-> token` привязывается при регистрации hub-created сессии: без
совпадающего токена чужой нельзя перехватить чужой живой id, после выхода
процесса привязка снимается.

## MCP (`mcp.mjs`)

Тонкий stdio-MCP-клиент к хабу: чтобы агенты (pi/Claude/IDE) управляли
pi-сессиями — `sessions_list`, `session_state`, `session_messages`,
`session_events`, `sessions_status`, `session_send`, `session_steer`,
спавн/остановка и actions. Регистрация — в `~/.pi/agent/mcp.json` (см. быстрый
старт). `mcp-client.mjs` — общий клиент поверх `mcp.mjs` для внешней
автоматизации.

## UI (`ui/`)

Веб-консоль, которую сам раздаёт хаб (`/`): запуск процессов `a-pi`, выбор и
создание сессий (resume/new/fork), чат с markdown-рендером, live SSE, действия
и slash-команды, светлая/тёмная тема.

## Переменные окружения

| Переменная | Смысл | По умолчанию |
|---|---|---|
| `A_PI_HUB_HOST` / `A_PI_HUB_PORT` | адрес менеджера | `127.0.0.1:8788` |
| `A_PI_HUB_URL` | `ws://…/spoke` для spoke (передаётся спавн-детям) | `ws://<host>:<port>/spoke` |
| `A_PI_HUB_TOKEN` | токен регистрации spoke (генерируется хабом, передаётся детям) | — |
| `A_PI_SPOKE_BIN` | бинарь spoke для спавна | `~/.local/bin/a-pi-spoke` |
| `A_PI_SPOKE_NAME` | имя процесса (передаётся детям) | — |
| `A_PI_HUB_UI_DIR` | каталог веб-консоли | `ui/` рядом с `hub.mjs` |
| `A_PI_HUB_URL_HTTP` | HTTP base для `mcp.mjs` | `http://127.0.0.1:8788` |
| `PI_SESSIONS_DIR` | каталог pi-сессий на диске (переменная pi) | `~/.pi/agent/sessions` |
| `NODE_BIN` | node для спавна-детей | текущий node хаба |

Spoke (`a-pi`) при подключении читает `A_PI_HUB_URL`, `A_PI_HUB_TOKEN`,
`A_PI_SPOKE_NAME` — тот же контракт, что хаб передаёт спавн-детям.

## Проверено (тесты)

```bash
node --check hub.mjs
node --check mcp.mjs
./test-hub.sh    # ALL HUB SMOKE TESTS PASSED
```

`test-hub.sh` — self-contained smoke-тесты hub и протокола spoke через фейковые
клиенты: регистрация/роутинг/ack, дубли и валидация, UTF-8 на границе чанков,
hub-created + привязка токена, FIN/SIGKILL, битый Host, CSRF/Origin и
JSON Content-Type, ошибка спавна, disk-транскрипт и пагинация, prompt при
создании, лимиты state, события и batch-статус, честный `/stop`. Linux/macOS,
требуется Node.js 22+ и curl.

## Границы

- Привязка `127.0.0.1`; `send` даёт полный доступ к агенту — при внешнем
  доступе нужен auth/прокси.
- Spoke-сторона протокола живёт в [`a-pi`](https://github.com/DaniK-51/a-pi);
  hub-сторона покрыта фейковым spoke в `test-hub.sh`.

## Лицензия

[MIT](LICENSE).
