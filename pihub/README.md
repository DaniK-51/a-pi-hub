# piHub — менеджер pi-сессий (hub-and-spoke)

`piHub` — локальный менеджер pi-сессий: реестр, маршрутизация actions, fan-out
sensors, а также **спавн и остановка** pi-процессов. Живой стек — `pihub` +
[`pi-spoke`](../pi-spoke/README.md) (расширение pi). Старый `../legacy/pi-shim/pi-hub.ts`
— устаревшая итерация (без токенов и session-операций), не канон; используйте
`pi-spoke`.

```
   ┌── клиент (скрипт/веб) ──┐   ┌── агент (pi/Claude) ──┐
   │        REST API         │   │        MCP            │
   └───────────┬─────────────┘   └──────────┬────────────┘
               └──────────────►  piHub  ◄───┘
                 (реестр, роутинг actions, sensors, спавн/stop)
                    ▲                ▲                ▲
        WS /spoke   │    WS /spoke   │    WS /spoke   │   (спок сам дозванивается)
              pi-сессия #1      pi-сессия #2      pi-сессия #3
              (pi-spoke)        (pi-spoke)        (pi-spoke)
```

## Источники сессий

- **Spoke** — запущенный `pi` с расширением
  [`pi-spoke/extensions/pi-spoke.ts`](../pi-spoke/extensions/pi-spoke.ts);
  подключается по WS `/spoke`, исполняет actions и стримит sensors.
- **Hub-created** — процесс `pi-spoke`, которого хаб запустил через
  `POST /sessions` (с токеном `PI_SPOKE_TOKEN`, привязанным к `sessionId`);
  хаб держит его процесс и может остановить через `POST /sessions/:id/stop`.
- **Disk** — существующие `.jsonl`-сессии pi на диске (`PI_SESSIONS_DIR`,
  по умолчанию `~/.pi/agent/sessions`): только чтение (транскрипт/состояние).

## Actions и sensors

Actions (REST `POST /sessions/:id/<action>` / MCP `session_*`): `message`,
`steer`, `follow_up`, `abort`, `compact`, `set_name`, `set_model`,
`set_thinking`, `set_tools`, `command` (slash-команды), `new_session`,
`switch_session`, `fork`, `get_messages`. `ui_response` честно возвращает
`ok:false`: extension API pi не позволяет отвечать на `ctx.ui.*`-диалоги.

Sensors: `get_state` (idle/streaming, модель, thinking, usage/контекст),
`get_usage`, `get_messages` (транскрипт), живые события (`GET .../events`).

## API (REST)

```
GET  /health
GET  /sessions                          список всех сессий (spoke/hub-created/disk)
POST /sessions                          спавн pi-spoke {workdir, model?, name?, system_prompt?, prompt?}
GET  /sessions/:id                      состояние сессии
GET  /sessions/:id/state                полный статус (sensors)
GET  /sessions/:id/messages             транскрипт (+ limit/offset)
POST /sessions/:id/get_messages         транскрипт (то же, для MCP; + limit/offset)
GET  /sessions/:id/events               SSE живых событий; ?format=json — снимок ленты
GET|POST /sessions/status               batch-статус (?ids=a,b или {ids:[...]})
POST /sessions/:id/stop                 остановить hub-created процесс (честный 404/400 для чужих)
POST /sessions/:id/<action>             actions живого spoke (см. выше)
```

### Контракт entry (`/messages`)

Живой spoke (`pi-spoke`) и disk-парсер (`hub.mjs`) отдают единый формат:

```json
{ "type": "message", "role": "user", "id": "m2", "preview": "…", "text": "…" }
```

- `text` — полный текст до 200000 символов, `preview` — первые 200 символов;
- служебные артефакты `[think]` / `[tool…]` из потоковой записи зачищаются;
- ответ содержит `count` (всего), а при `limit`/`offset` — `total`, `limit`,
  `offset` и страницу `entries`.

### Безопасность HTTP API

- По умолчанию слушаем `127.0.0.1` (`PIHUB_HOST`/`PIHUB_PORT`).
- Мутации (`POST` и др.) требуют `Content-Type: application/json`.
- Запросы с `Origin` обязаны быть same-origin (совпадение `Host`); чужой
  `Origin` и `Origin: null` отклоняются (`403`).
- DNS-rebinding `Host` отклоняется (`403`) и для мутаций, и для чтения (GET с
  разбираемым валидным не-loopback `Host`); битый/неразбираемый `Host` в GET не
  роняет хаб (для `/health` и диагностики).
- Cross-origin WS-upgrade (`/spoke` с чужим `Origin`) тоже отклоняется.
- Локальные не-браузерные клиенты (curl/скрипты/MCP) без `Origin` работают
  как раньше; при внешнем доступе нужен auth/прокси.

## Быстрый старт

```bash
# 1. менеджер
node pihub/hub.mjs --port 8788 &

# 2. pi-сессия как spoke (сама подключится к хабу)
PIHUB_URL=ws://127.0.0.1:8788/spoke pi --extension ./pi-spoke/extensions/pi-spoke.ts
# или установленный лаунчер: pi-spoke
# или спавн хабом:
curl -s -X POST http://127.0.0.1:8788/sessions \
  -H 'Content-Type: application/json' \
  -d '{"workdir":"/tmp","name":"demo","prompt":"привет"}'

# 3. смотреть и управлять
curl -s http://127.0.0.1:8788/sessions
curl -s -X POST http://127.0.0.1:8788/sessions/<id>/message \
  -H 'Content-Type: application/json' -d '{"message":"привет"}'
curl -s -N http://127.0.0.1:8788/sessions/<id>/events     # живой SSE-поток

# 4. для агентов — MCP (~/.pi/agent/mcp.json)
#   { "mcpServers": { "pihub": { "command": "node", "args": ["/path/pihub/mcp.mjs"] } } }
```

## Части

| Файл | Роль |
|---|---|
| `hub.mjs` | менеджер: WS-сервер (`/spoke`) + HTTP REST + SSE + реестр + токен-привязка + спавн/stop |
| `mcp.mjs` | MCP (stdio) → хаб: чтобы агенты управляли сессиями |
| `ui/` | веб-консоль (статика с `/`) |
| `test-hub.sh` | smoke-тест hub и протокола spoke через фейковые клиенты |
| `../pi-spoke/extensions/pi-spoke.ts` | живой spoke: actions/sensors, реконнект, heartbeat |
| `../legacy/pi-shim/pi-hub.ts` | **DEPRECATED**: ранняя итерация, не использовать (нет токенов/session-ops) |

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
совпадающего токена чужой нельзя перехватить, после выхода процесса
привязка снимается.

## Проверено

```bash
node --check pihub/hub.mjs
node --experimental-strip-types --check pi-spoke/extensions/pi-spoke.ts
./pihub/test-hub.sh    # ALL HUB SMOKE TESTS PASSED
```

Покрыто: регистрация/роутинг/ack, дубли и валидация, UTF-8 на границе чанков,
hub-created + привязка токена, FIN/SIGKILL, битый Host, CSRF/Origin и
JSON Content-Type, ошибка спавна, disk-транскрипт и пагинация, prompt при
создании, лимиты state, события и batch-статус, честный `/stop`.

## Границы

- Привязка `127.0.0.1`; `send` даёт полный доступ к агенту — при внешнем
  доступе нужен auth/прокси.
- Автотестов самого `pi-spoke.ts` пока нет (hub-сторона протокола покрыта
  фейковым spoke в `test-hub.sh`).
