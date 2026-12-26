# SECURITY-FIX — подготовка a-pi-hub к работе в сети (интернет)

Ветка: `security/network`. Источник требований: анализ безопасности
`agent-harness/INTERNET-GUIDE.md` (дыры 1–5). Контекст: публичный репозиторий,
хаб спавнит и управляет AI-агентами с доступом к шеллу владельца.

## Что закрыто

1. **Аутентификация REST API (главная дыра).** Bearer-токен
   (`Authorization: Bearer …`, источник — env `A_PI_HUB_API_TOKEN` или
   `A_PI_HUB_TOKEN`) на все мутации и приватные GET (`/sessions`, транскрипты,
   события). Без токена из сети — `401`. Локальная работа не сломана: в
   локальном режиме loopback-клиенты (curl/UI/MCP) ходят без токена; в сетевом
   режиме (задан `A_PI_HUB_PUBLIC_HOSTS`) токен требуется **везде**, включая
   loopback — Cloudflare rewrite делает туннельные запросы неотличимыми от
   локальных по адресу пира.
2. **Rate-limit / brute-force.** Три механизма: per-client бюджет запросов
   (token bucket `A_PI_HUB_RATE_BURST`/`A_PI_HUB_RATE_PER_SEC`, ответ `429`),
   lockout после серии неудачных попыток авторизации
   (`A_PI_HUB_AUTH_FAIL_*`, затем `429` даже с верным токеном) и лимиты спавна:
   максимум живых процессов (`A_PI_HUB_MAX_CHILDREN`) + скорость спавнов на
   клиента (`A_PI_HUB_SPAWN_*`) — против fork-бомбы. Лимиты действуют и на
   WS-рукопожатие `/spoke`.
3. **WS `/spoke`: анонимная регистрация закрыта.** Tokenless-регистрация
   отклоняется (`token required`), если задан общий секрет
   `A_PI_HUB_SPOKE_TOKEN`, включён сетевой режим (`A_PI_HUB_PUBLIC_HOSTS`) или
   пир не локальный. Дополнительно `/spoke` закрыт для публичных имён (spokes
   дозваниваются только по loopback/настроенному имени). Привязка
   `sessionId<->token` для hub-created процессов сохранена (N1/N2).
4. **Утечка данных.** Ответы клиентам без токена не содержат `cwd`, `file`
   (абсолютные пути) и `lastMessage` (превью переписки) — во всех представлениях
   сессий (список, batch-статус, единичный вид, состояние disk-сессии).
   Транскрипты и события по-прежнему доступны локальным клиентам без токена
   (локальная граница доверия); из сети они — только с токеном.
5. **Host/Origin за туннелем.** `A_PI_HUB_PUBLIC_HOSTS=hub.example.com` —
   allowlist публичных имён в `Host`/`Origin` (план P1 из гайда): Cloudflare
   Tunnel работает без rewrite `httpHostHeader`; вариант с rewrite тоже
   поддержан — через `Origin` с публичным именем или доверенный
   `X-Forwarded-Host` (принимается только от loopback-прокси и только для имён
   из allowlist). Чужие имена (`evil.example`) — по-прежнему `403`:
   DNS-rebinding защита для прямого доступа не ослаблена.

Попутно: секреты хаба (`A_PI_HUB_API_TOKEN`, `A_PI_HUB_SPOKE_TOKEN`) вычищены
из окружения запускаемых агентов; `mcp.mjs` умеет слать `Authorization`
(для сетевого режима); UI запрашивает токен при `401` и хранит его в
`sessionStorage`; стартовые WARNING при сетевой экспозиции без токена.

## Как реализовано

### Матрица доступа REST

| Режим | Клиент | Без токена | С валидным токеном |
|---|---|---|---|
| Локальный (loopback, без `A_PI_HUB_PUBLIC_HOSTS`) | loopback | работает, поля `cwd`/`file`/`lastMessage` редактируются | полные данные |
| Локальный | не-loopback | `401` | полные данные |
| Сетевой (`A_PI_HUB_PUBLIC_HOSTS` задан) | любой (в т.ч. loopback) | `401` | полные данные |

- Токен только из env/конфига (`A_PI_HUB_API_TOKEN`, псевдоним `A_PI_HUB_TOKEN`);
  сравнение constant-time (sha256 + `crypto.timingSafeEqual`), ошибки без
  деталей (`invalid token` / `authentication required`).
- Публичные маршруты без авторизации: `/health`, статика UI (иначе UI не смог бы
  запросить токен).
- Невалидный `Authorization` (в т.ч. не-Bearer) — тоже `401` + учёт неудач.

### Политика Host/Origin (без ослабления старых защит)

- `A_PI_HUB_PUBLIC_HOSTS="домен[, домен:порт]"`: запись без порта совпадает с
  hostname (любой порт), с портом — точное `host:port`.
- `X-Forwarded-Host` доверяется только от loopback-пира и только при заданном
  allowlist; иначе `403` (`forwarded host not trusted`). Оба имени (raw и
  forwarded) проверяются allowlist-ом.
- `Origin` при мутациях/WS: same-origin с `Host` **или** с `X-Forwarded-Host`
  **или** имя из allowlist (rewrite-сценарий). `Origin: null`, чужой Origin —
  `403`, как и раньше. Content-Type политика и CSWSH-проверки не менялись.

### Rate-limit / lockout / спавн

- Token bucket на клиента: `A_PI_HUB_RATE_BURST` (500) / `A_PI_HUB_RATE_PER_SEC`
  (50); ключ клиента — правый (добавленный прокси) адрес `X-Forwarded-For` для
  loopback-пиров (cloudflared), иначе адрес пира; XFF от удалённых пиров
  игнорируется (анти-spoof).
- Lockout: `A_PI_HUB_AUTH_FAIL_MAX` (10) неудач за
  `A_PI_HUB_AUTH_FAIL_WINDOW_MS` (60 с) → `429` на
  `A_PI_HUB_AUTH_FAIL_LOCKOUT_MS` (60 с); успешная авторизация сбрасывает
  счётчик.
- Спавн: `A_PI_HUB_MAX_CHILDREN` (32) живых процессов +
  `A_PI_HUB_SPAWN_MAX` (30) за `A_PI_HUB_SPAWN_WINDOW_MS` (60 с) на клиента;
  превышение — `429`.
- Служебные map-ы периодически чистятся (бесконечного роста нет).

### WS `/spoke`

- Регистрация: per-process токен (hub-created, как раньше) **или** общий
  секрет `A_PI_HUB_SPOKE_TOKEN` (constant-time). Без токена — отказ, если:
  задан общий секрет, включён сетевой режим, либо пир/имя не локальные.
- Upgrade: allowlist `Host` (и `X-Forwarded-Host`) как в HTTP; публичное имя —
  `403` для `/spoke`; Origin-проверка (CSWSH) сохранена.

## Тесты

`./test-hub.sh` — 37 проверок (было 26), все проходят (`node --check hub.mjs
mcp.mjs ui/app.js`, `bash -n test-hub.sh` — чисто). Старые проверки не
изменялись (только параметризация хелперов под второй порт). Новое:

- **13 (основной хаб, локальный режим):** без токена `cwd`/`file`/`lastMessage`
  редактируются в списке и в единичном виде; чужой/не-Bearer токен → `401`;
  локальные чтение/мутации без токена работают (регресс-проверка).
- **14 (второй «строгий» хаб:** `A_PI_HUB_API_TOKEN`, `A_PI_HUB_PUBLIC_HOSTS=
  hub.example.com`, `A_PI_HUB_SPOKE_TOKEN`, жёсткие лимиты):
  - 14a: с bearer — полные данные (`cwd`/`file`/`lastMessage` видны);
  - 14b: без токена / с неверным / локально — `401`;
  - 14c: `Host: evil.example` — `403` даже с валидным токеном (DNS-rebinding);
  - 14d: same-origin мутация через публичное имя — `200`; чужой Origin — `403`;
  - 14e: rewrite-сценарий: `Origin: https://hub.example.com` и
    `X-Forwarded-Host: hub.example.com` — работают; `X-Forwarded-Host:
    evil.example` — `403`;
  - 14f: WS: `Host: hub.example.com` — `403`; tokenless-регистрация —
    `token required`; неверный токен — `unknown token`; общий секрет — ок;
  - 14g: лимит живых процессов (`429`, слот освобождается через `/stop`) и
    скорость спавнов (`429`);
  - 14h: 80 частых запросов → часть с `429` (rate limit);
  - 14i: 3 неудачные авторизации → `429` даже с верным токеном (lockout).

Каждая сценарная группа работает в своём ключе `X-Forwarded-For` (изолированные
бакеты), токены генерируются на каждый запуск.

## Что осталось

- **HTTPS на самом хабе нет** (за Cloudflare Tunnel TLS на краю есть); локальный
  хаб — plaintext loopback.
- **UI:** security-заголовки (CSP, `X-Content-Type-Options`, `Referrer-Policy`)
  и self-hosted шрифты вместо Google Fonts (утечка IP; жёсткий CSP невозможен).
- **Сетевая экспозиция всё равно требует внешнего рубежа** — рекомендуется
  Cloudflare Access (MFA) + path-фильтр `/spoke` в ingress cloudflared + WAF/geo
  правила; bearer-токен — второй рубеж, не замена MFA.
- **SSE-потоки** не лимитированы по количеству на клиента (rate-limit покрывает
  только установку); живые события в SSE для локальных клиентов без токена не
  редактируются (как и транскрипты — локальная граница доверия).
- **Утечка метаданных в логах** (id/имя/модель сессий в stdout/journald) — не в
  scope этой задачи (гайда, дыра 6).
- **Ретеншн сессий** (старые транскрипты с секретами на диске) — организационно:
  архивировать/удалять до вывода в сеть.
- Ротации/аудита токена нет (статический bearer); при компрометации — сменить
  env и перезапустить хаб.
