# piHub — менеджер pi-сессий (hub-and-spoke)

Каждая pi-сессия, запущенная с тонким шимом, **сама подключается** к локальному
менеджеру и регистрируется. Менеджер — единая точка доступа по **API (REST)** и
**MCP**. Он имеет **те же actions и sensors, что пользователь в TUI pi**.

```
   ┌── клиент (скрипт/веб) ──┐   ┌── агент (pi/Claude) ──┐
   │        REST API         │   │        MCP            │
   └───────────┬─────────────┘   └──────────┬────────────┘
               └──────────────►  piHub  ◄───┘
                 (менеджер сессий: реестр, роутинг actions, fan-out sensors)
                    ▲                ▲                ▲
        WS /spoke   │    WS /spoke   │    WS /spoke   │   (сами дозваниваются)
              pi-сессия #1      pi-сессия #2      pi-сессия #3
              (шим pi-hub.ts)   (шим pi-hub.ts)   (шим pi-hub.ts)
```

## Ключевая идея

- **Hub-and-spoke, а не владение процессами:** pi-сессии — клиенты хаба. Хаб не
  спавнит и не убивает pi — он **менеджер сессий** (реестр + маршрутизация).
- **pi меняется минимально:** тонкий шим `pi-shim/pi-hub.ts` (расширение) —
  дозванивается, стримит sensors, исполняет actions. Никаких правок ядра.
- **Одинаковый словарь с TUI:** всё, что пользователь делает и видит в
  терминале pi, доступно менеджеру (см. таблицу ниже).

## Actions = что пользователь делает в TUI

| Действие | REST | MCP | Внутри pi |
|---|---|---|---|
| Отправить промпт | `POST /sessions/:id/message` | `session_send` | `pi.sendUserMessage` |
| Перенаправить (steer) | `POST /sessions/:id/steer` | `session_steer` | `pi.sendMessage(deliverAs:"steer")` |
| В очередь (follow-up) | `POST /sessions/:id/follow_up` | `session_follow_up` | `pi.sendMessage(deliverAs:"followUp")` |
| Прервать | `POST /sessions/:id/abort` | `session_abort` | `ctx.abort()` |
| Компакт контекста | `POST /sessions/:id/compact` | `session_compact` | `ctx.compact()` |
| Задать имя | `POST /sessions/:id/set_name` | `session_set_name` | `pi.setSessionName()` |

## Sensors = что пользователь видит в TUI

| Датчик | REST | MCP | Источник в pi |
|---|---|---|---|
| Состояние (idle/streaming) | `GET /sessions/:id/state` | `session_state` | `ctx.isIdle/hasPendingMessages` |
| Модель / thinking | там же | там же | `ctx.model`, `ctx.thinkingLevel` |
| Токены / стоимость / контекст | там же | там же | `ctx.getContextUsage()` |
| Транскрипт (история) | `POST /sessions/:id/get_messages` | `session_messages` | `ctx.sessionManager.buildContextEntries()` |
| Живые события | `GET /sessions/:id/events` (SSE) | — | `pi.on(message_*/tool_*/agent_*)` |
| Имя / сессия / cwd | `GET /sessions/:id` | `sessions_list` | `ctx.sessionManager` |

## API (REST)

```
GET  /health
GET  /sessions                       список сессий
GET  /sessions/:id                   состояние
GET  /sessions/:id/state             полный статус (sensors)
POST /sessions/:id/get_messages      транскрипт
GET  /sessions/:id/events            SSE: живые события (sensors)
POST /sessions/:id/{message,steer,follow_up,abort,compact,set_name}   actions
```

## Быстрый старт

```bash
# 1. менеджер
node hub.mjs --port 8788 &

# 2. pi-сессия с шимом (сама подключится к хабу)
PIHUB_URL=ws://127.0.0.1:8788/spoke pi --extension ./pi-shim/pi-hub.ts

# 3. смотреть и управлять
curl -s http://127.0.0.1:8788/sessions
curl -s -X POST http://127.0.0.1:8788/sessions/<id>/message -d '{"message":"привет"}'
curl -s -N http://127.0.0.1:8788/sessions/<id>/events     # живой поток

# 4. для агентов — MCP
#   добавить в ~/.pi/agent/mcp.json:
#   { "pihub": { "command": "node", "args": ["/path/pihub/mcp.mjs"] } }
```

## Части

| Файл | Роль |
|---|---|
| `hub.mjs` | менеджер: WS-сервер (spokes дозваниваются) + HTTP REST + SSE + реестр + роутинг actions/fan-out sensors |
| `pi-shim/pi-hub.ts` | **минимальное изменение pi** (расширение): подключение к хабу, стрим sensors, исполнение actions, переподключение |
| `mcp.mjs` | MCP (stdio) → хаб: чтобы агенты управляли сессиями |
| `test-hub.sh` | smoke-тест (см. ниже) |

## Протокол spoke↔hub (JSON over WS)

```
spoke->hub: {kind:"register",sessionId,name,cwd,model,pid,state}
            {kind:"event",event}       sensors
            {kind:"state",state}       sensors
            {kind:"ack",aid,result}    ответ на action
hub->spoke: {kind:"action",aid,action,params}   actions
```

## Проверено

- pi-сессия с шимом **сама подключается** к хабу и регистрируется (реальные
  model/thinking/usage/contextWindow).
- Actions роутятся в pi и возвращают ответ (get_state, get_messages, set_name).
- `message` запускает ход модели (usage.tokens выросли), события летят в хаб
  (SSE: `agent_settled`), состояние живое.

## Границы / дальше

- Привязка `127.0.0.1` (не наружу); `send` даёт полный доступ к агенту — при
  внешнем доступе нужен auth/прокси.
- Дальше: auth, веб-дашборд, действия уровня TUI (новая/переключение/fork сессии,
  set_model/set_thinking, ответы на вопросы агента `ctx.ui.*`).
