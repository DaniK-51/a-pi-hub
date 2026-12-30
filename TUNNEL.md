# Exposing A-Pi-Hub over the internet (Cloudflare Tunnel)

This guide takes you from a hub that only answers on `127.0.0.1` to a hub you
can reach from anywhere through `https://<your-host>`, protected by **two
independent layers**. It is written for someone who has never configured
Cloudflare: every step names the exact button/section to click.

Your side of the setup is two commands. Everything that happens inside your
Cloudflare account is done **by you, by hand** — no script in this repository
ever touches your Cloudflare account.

> On **Windows** there is no `tunnel.sh`/systemd — the same steps run as
> PowerShell commands and the tray manages the tunnel process. Every local
> command has an equivalent in “Windows / PowerShell equivalents” at the end
> of this guide.

---

## 1. How it works

```
  you (browser / curl)
        │  https://hub.example.com
        ▼
  Cloudflare edge ── checks Cloudflare Access (login / service token)
        │  the Cloudflare Tunnel (an outbound connection from your machine)
        ▼
  cloudflared on your machine ── forwards to ──►  hub on http://127.0.0.1:8788
                                                      │
                                                      ▼
                                              pi sessions (spokes) —
                                              LOCAL ONLY, never exposed
```

- **Cloudflare Tunnel** (`cloudflared`) is a small program on your machine that
  dials *out* to Cloudflare and keeps that connection open. Incoming requests
  for your public hostname travel back down that connection to your hub. You
  do **not** open any port on your router or firewall — your machine only makes
  an outgoing connection.
- **Cloudflare Access** (part of Cloudflare Zero Trust) sits at the edge and
  demands a login *before* any request reaches your machine.
- **The hub's bearer tokens** (`~/.config/a-pi-hub/env`) are the second layer:
  even past Access, every API request needs `Authorization: Bearer <token>`.
- **Spokes (pi sessions) stay local.** The hub refuses spoke (`/spoke`)
  connections from public host names — sessions dial in over loopback only.

## 2. What you need

1. **A domain name whose DNS is managed by Cloudflare** (the free plan is
   enough). If your domain is not on Cloudflare yet: create an account at
   [dash.cloudflare.com](https://dash.cloudflare.com), "Add a site", enter the
   domain, pick the Free plan, and change your registrar's nameservers to the
   two Cloudflare nameservers shown on screen. DNS then activates within
   minutes to hours.
2. **A-Pi-Hub installed** (`./install.sh` done) and working locally:
   `curl http://127.0.0.1:8788/health` answers `{"ok":true,...}`.
3. About 10 minutes.

Throughout this guide:
- `<host>` = the public DNS name you choose for the hub, e.g. `hub.example.com`
  (it must be a subdomain of the domain you added to Cloudflare).
- "the Cloudflare dashboard" = [dash.cloudflare.com](https://dash.cloudflare.com).

---

## 3. Part A — your machine (two commands)

```bash
# 1. local setup: installs cloudflared, writes the configs (nothing else)
./tunnel.sh setup --host <host>
#    (after install.sh: a-pi-hub tunnel setup --host <host>)

# 2. after Part B below is done, start the tunnel
./tunnel.sh setup --host <host> --start
```

### What the first command changes (all local, all explained)

| Change | What it is | How it works |
|---|---|---|
| `~/.local/bin/cloudflared` | Cloudflare's tunnel client binary (downloaded from the official `cloudflare/cloudflared` GitHub releases) | Dials out to Cloudflare, carries requests back to the hub |
| `~/.cloudflared/config.yml` | Ingress rules | Maps `https://<host>` to `http://127.0.0.1:8788`; every other hostname gets a 404 (catch-all) |
| `~/.config/systemd/user/cloudflared.service` | systemd user unit | Keeps `cloudflared` running and restarts it on failure. **Not started** unless you pass `--start` |
| `~/.config/systemd/user/a-pi-hub.service.d/tunnel.conf` | Drop-in for the hub service | Sets `A_PI_HUB_PUBLIC_HOSTS=<host>`: the hub accepts that `Host`/`Origin` name and **requires bearer tokens for every private API request** (network mode). The hub is restarted to pick it up |
| prints (does not run) | 3 commands for Part B | Every action inside your Cloudflare account stays yours |

The command also prints a short "what is left to do in Cloudflare" summary at
the end — you can ignore the rest of this guide until then, and come back for
the Access part (section 5).

---

## 4. Part B — the Cloudflare side (you run these, by hand)

Run the three commands printed by `tunnel.sh setup` (they are also listed
below, with your `<host>` substituted). Each one opens/uses Cloudflare and does
exactly one thing.

### 4.1 Log in (gives `cloudflared` permission to act in your account)

```bash
~/.local/bin/cloudflared tunnel login
```

- A browser opens showing the Cloudflare accounts/zones you can use.
- **Click the domain** (zone) that contains `<host>`, e.g. `example.com`.
- What happens: Cloudflare writes a certificate (`~/.cloudflared/cert.pem`) to
  your machine. It is the "proof" that `cloudflared` may create tunnels and DNS
  records **for that domain only**. Nothing else changes.

### 4.2 Create the tunnel

```bash
~/.local/bin/cloudflared tunnel create a-pi-hub
```

- What happens: a named tunnel `a-pi-hub` is registered in your Cloudflare
  account, and its credentials are saved to `~/.cloudflared/<uuid>.json`
  (one file per tunnel). The tunnel does not route anything yet.
- You will see `Tunnel <uuid> created` — expected.

### 4.3 Point your public name at the tunnel

```bash
~/.local/bin/cloudflared tunnel route dns a-pi-hub <host>
```

- What happens: Cloudflare creates one DNS record (a `CNAME` from `<host>` to
  `<uuid>.cfargotunnel.com`) in your domain's DNS. That is what makes
  `https://<host>` resolve to the tunnel. You can see it in the dashboard under
  your domain → **DNS** → **Records**.
- The command prints nothing on success (it errors if the name is already
  taken by another record — pick another `<host>` or delete the old record).

### 4.4 Start the tunnel

```bash
./tunnel.sh setup --host <host> --start
#    (or, without the script: systemctl --user enable --now cloudflared)
```

- What happens: the `cloudflared.service` unit is enabled and started. It reads
  `~/.cloudflared/config.yml`, connects the `a-pi-hub` tunnel and starts
  forwarding `https://<host>` to `http://127.0.0.1:8788`.
- Check it: `curl -s https://<host>/health` should answer `{"ok":true,...}`
  (a plain GET — the hub serves `/health` for GET only). At this point the hub
  is reachable **without a login** — Access (next section) closes that, and the
  hub already refuses private API requests without a bearer token.

---

## 5. Part C — Cloudflare Access (a login in front of the hub)

Access makes Cloudflare ask "who are you?" at the edge, before a request ever
leaves Cloudflare's network. On the free plan you get 50 users and everything
below works as-is.

### 5.1 Create the application

1. Open the Cloudflare dashboard → in the left sidebar click **Zero Trust**
   (it opens the Zero Trust console; if asked, create a team name — any name,
   it becomes `https://<team>.cloudflareaccess.com`).
2. In the Zero Trust sidebar: **Access** → **Applications**.
3. Click **Add an application** → choose **Self-hosted**.
4. Fill in:
   - **Application name**: `a-pi-hub` (any label).
   - **Session Duration**: e.g. `24 hours` (how long a login lasts before
     Cloudflare asks again).
   - **Application domain**: type `<host>` and select it from the list. Leave
     the path field empty (protects the whole site).
5. Click **Next**.

### 5.2 Policy: who may pass

1. On the **Add a policy** screen:
   - **Policy name**: `owner`.
   - **Action**: **Allow**.
   - **Configure rules**: under **Include**, choose **Emails** from the
     selector list and type your email address (the one you want to log in
     with). You can add several emails, one per line.
2. Click **Add application** (or **Next** → **Add application**).

What happens: from now on every request to `https://<host>` must belong to a
session of one of these emails. Everything else is rejected at the edge with
Cloudflare's login page.

### 5.3 Login method: One-time PIN (and optional Google/GitHub)

- **One-time PIN** (default, zero configuration): on the login page you type
  your email, Cloudflare emails you a short code, you enter it — done. This is
  MFA-grade protection without any identity provider setup.
- **Optional — Google or GitHub instead of the PIN**: Zero Trust console →
  **Settings** → **Authentication** → **Login methods** → **Add new**. Choose
  **Google** (or **GitHub**) and follow the on-screen OAuth steps (Cloudflare
  shows exactly which callback URL to paste into the provider's console).
  Keep "One-time PIN" enabled as a fallback so you can never lock yourself out.

### 5.4 Service tokens (for curl / scripts / automations)

Scripts cannot click through a PIN login. For them, Access uses **service
tokens** — two values your script sends as headers.

**Create the token** (by hand, in the dashboard):

1. Zero Trust console → **Access** → **Service Auth** → **Service Tokens**.
2. Click **Create Service Token**, name it `scripts`, set a long expiration
   (or "Non-expiring", revocable at any time).
3. Copy the **Client ID** and **Client Secret** shown once (the secret is shown
   only at creation; keep it out of git and shell history).

**Allow the token on the application**:

1. **Access** → **Applications** → open `a-pi-hub` → **Edit**.
2. Under **Policies**, **Add a policy**:
   - **Policy name**: `scripts`.
   - **Action**: **Service Auth**.
   - **Configure rules**: **Include** → **Service Token** → select `scripts`.
3. Save.

**Use it** (the token rides in two headers):

```bash
CF_ID="<Client ID>"
CF_SECRET="<Client Secret>"
HUB_TOKEN="$(sed -n 's/^A_PI_HUB_API_TOKEN=//p' ~/.config/a-pi-hub/env)"

curl -s https://<host>/sessions \
  -H "CF-Access-Client-Id: $CF_ID" \
  -H "CF-Access-Client-Secret: $CF_SECRET" \
  -H "Authorization: Bearer $HUB_TOKEN"
```

Both header pairs are required here: the CF-Access ones satisfy Cloudflare,
the `Authorization` one satisfies the hub.

---

## 6. Why two layers

| Layer | Where | Stops | Sees |
|---|---|---|---|
| **Cloudflare Access** | Cloudflare edge (before your machine) | everyone without your email PIN / valid service token | your email, IP, request metadata; **not** the hub token |
| **Hub bearer tokens** | your machine (the hub process) | every request without `Authorization: Bearer <token>` | the token and the request; **not** your email |

- Access is the front door: MFA (PIN or IdP) and Cloudflare's bot/firewall
  filtering, with nothing exposed on your network.
- The hub tokens are the second line *inside* the house: the hub requires them
  for **every** private request once `A_PI_HUB_PUBLIC_HOSTS` is set (that is
  what `tunnel.sh setup` configures). Even if Access were misconfigured,
  removed, or bypassed, the API still refuses tokenless requests.
- The tokens live in `~/.config/a-pi-hub/env` (mode 0600) and are never
  printed by any script. They are also what the MCP server (`a-pi-hub-mcp`)
  and the web console use.

## 7. Verify it works

**Browser:** open `https://<host>/` — you should get Cloudflare's login page.
Enter your email, type the one-time PIN from your email, and the A-Pi-Hub web
console appears. It then asks for the **API token** (prompt on first load;
paste `A_PI_HUB_API_TOKEN` from `~/.config/a-pi-hub/env`) — that is the second
layer doing its job.

**curl with a service token** (after 5.4 — the CF-Access headers pass the
edge; a request without them is stopped at the edge before it reaches the
hub):

```bash
# both layers satisfied -> 200 and a JSON list of sessions
curl -s https://<host>/sessions \
  -H "CF-Access-Client-Id: $CF_ID" \
  -H "CF-Access-Client-Secret: $CF_SECRET" \
  -H "Authorization: Bearer $HUB_TOKEN"          # -> 200

# hub token but no CF-Access headers -> blocked at the edge (Access login page)
curl -s -o /dev/null -w '%{http_code}\n' https://<host>/sessions \
  -H "Authorization: Bearer $HUB_TOKEN"          # -> 302/403 (Access)

# CF-Access headers but no hub token -> the hub itself refuses (network mode)
curl -s https://<host>/health \
  -H "CF-Access-Client-Id: $CF_ID" \
  -H "CF-Access-Client-Secret: $CF_SECRET"       # -> 200 (health needs no hub token)
curl -s https://<host>/sessions \
  -H "CF-Access-Client-Id: $CF_ID" \
  -H "CF-Access-Client-Secret: $CF_SECRET"       # -> 401 {"ok":false,...}
```

## 8. Rollback (undo everything)

Each step undoes one change; do them in any order:

1. **Stop the tunnel**: `systemctl --user disable --now cloudflared` and remove
   `~/.config/systemd/user/cloudflared.service`.
2. **Remove the DNS record**: Cloudflare dashboard → your domain → **DNS** →
   **Records** → delete the `CNAME` for `<host>` (the `*.cfargotunnel.com`
   one). This happens in the dashboard only — `cloudflared tunnel delete`
   (step 3) removes the tunnel and its credentials but leaves the DNS record
   behind.
3. **Delete the tunnel**: `~/.local/bin/cloudflared tunnel delete a-pi-hub`
   (then remove `~/.cloudflared/<uuid>.json`).
4. **Delete the Access application**: Zero Trust console → **Access** →
   **Applications** → `a-pi-hub` → **Delete**. Service tokens die with their
   policies; revoke the token itself under **Service Auth** → **Service
   Tokens** if you created one.
5. **Return the hub to local-only mode**: remove
   `~/.config/systemd/user/a-pi-hub.service.d/tunnel.conf`, then
   `systemctl --user daemon-reload && systemctl --user restart a-pi-hub`. The
   hub again answers only on `127.0.0.1` (local clients need no token).
6. Optional: `rm ~/.local/bin/cloudflared ~/.cloudflared/config.yml`.

## 9. Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `cloudflared tunnel login` does nothing in the browser | Copy the printed URL to a browser on any machine; log in with the account that owns the domain |
| `route dns` says the record already exists | An old DNS record for `<host>` exists — delete it in the dashboard (DNS → Records) or pick another `<host>` |
| `https://<host>` shows Cloudflare error 1033 / "tunnel not found" | The tunnel is not running: `systemctl --user status cloudflared`, and check `journalctl --user -u cloudflared` |
| 502/530 from Cloudflare | `cloudflared` cannot reach the hub: is `a-pi-hub` running (`curl -s http://127.0.0.1:8788/health`) and does `~/.cloudflared/config.yml` point at `127.0.0.1:8788`? |
| Browser asks for the API token repeatedly | Expected after Access: the token is per browser session (sessionStorage). Re-paste `A_PI_HUB_API_TOKEN` |
| `401 {"ok":false}` from curl | The hub's second layer: add `Authorization: Bearer <A_PI_HUB_API_TOKEN>` (from `~/.config/a-pi-hub/env`) |
| `403 host not allowed` | The `Host` name is not `<host>` and not loopback — check the `--host` value and the `tunnel.conf` drop-in |
| `cloudflared.service` is not started after boot; the journal shows `Found ordering cycle` | An old `a-pi-hub.service` with `After=default.target` (pre-fix) forms a cycle and systemd drops the tunnel's start job — re-run `./install.sh` to rewrite the unit |
| the tunnel never registers (public URL keeps answering 1033/530) | See “Troubleshooting: error code: 1033” below |

More hub-side details (tokens, rate limits, host policy): README →
"HTTP API security" and "Environment variables".

## Variant without a card: tunnel + hub bearer token (no Access)

If you do not want to attach a payment method to Cloudflare (Zero Trust signup
may ask for one), you can run the tunnel **without Cloudflare Access**. The hub
already enforces its own auth in network mode: every REST request needs
`Authorization: Bearer <A_PI_HUB_API_TOKEN>` (from `~/.config/a-pi-hub/env`),
plus rate limiting, brute-force lockout, and `/spoke` stays closed to public
hosts. The console prompts for the token once and keeps it in the browser.

Trade-off versus Access: no MFA and no IdP — the token is the only door.
Reasonable for a single user with a long random token and occasional rotation
(rotate by editing the env file and restarting the hub). Add Access later
without any rework: the token remains as the second layer.

## Troubleshooting: "error code: 1033" / the tunnel never registers

Symptoms: DNS is correct and `cloudflared` passes all pre-checks (TCP/QUIC/API),
yet the log goes silent after `precheck complete` and the public URL answers
Cloudflare errors 1033/530. The registration RPC never completes (its metric
`cloudflared_rpc_client_failures{handler="registration"}` ticks up every 5 s
on `http://127.0.0.1:20241/metrics`), and `cloudflared tunnel info` shows zero
connections.

This is **flow-based mangling of the tunnel traffic on the network path**
(router/ISP) — not your config, credentials or account. The first packets of a
connection to the tunnel ports (TCP/UDP 7844) pass, and the rest of the flow
is silently dropped. What that looks like when measured (all reproducible):

- a fresh tunnel with fresh credentials fails the same way (not credentials);
- different cloudflared versions behave identically (not the client);
- quick tunnels (`--url`) stall at the same point (not the account);
- plain HTTPS is flawless — multi-MB up/downloads and 8 KB TLS ClientHellos to
  the very same edge IPs all succeed (not MTU, bandwidth or the edge);
- both QUIC and http2 transports fail (QUIC gets through the handshake, then
  the registration times out; http2 stalls mid-handshake).

Fixes, in order of preference:

1. **Route the machine through Cloudflare WARP** (free client). WARP
   encapsulates the traffic in its own tunnel, which the mangling does not
   touch. Windows: install the client from
   [developers.cloudflare.com](https://developers.cloudflare.com/cloudflare-one/connections/connect-devices/warp/download-warp/),
   then `warp-cli registration new && warp-cli connect`. Linux: `warp-cli`
   from the Cloudflare package repository. Then
   `systemctl --user restart cloudflared` — the tunnel registers within
   seconds (`Registered tunnel connection ... location=...` in the log).
2. **Another network** (e.g. phone hotspot): instant registration there
   confirms the diagnosis.
3. Reboot or replace the router / contact the ISP.
4. Leave the service running: it retries in cycles and registers as soon as
   the path allows.

## Windows / PowerShell equivalents

The Cloudflare-side steps (Parts B and C) are identical on Windows —
`cloudflared.exe` takes the same subcommands (`tunnel login`, `tunnel create`,
`tunnel route dns`, `tunnel run`). Only the local commands differ: `tunnel.sh`
is a bash script and the services are systemd units. All commands below run in
PowerShell. The **hub is the same program** on Windows; its tokens live in the
same file layout — `%USERPROFILE%\.config\a-pi-hub\env` (written by the
installer/tray with a 0600-equivalent ACL).

### 1. Install cloudflared (Part A equivalent)

```powershell
winget install --id Cloudflare.cloudflared
# -> cloudflared.exe on PATH (or download from the GitHub releases)
```

### 2. Write `%USERPROFILE%\.cloudflared\config.yml`

This is the file `tunnel.sh setup` writes. The `credentials-file` line points
at the `<uuid>.json` created in step 4.2 — fill it in after `tunnel create`:

```powershell
New-Item -ItemType Directory -Force "$env:USERPROFILE\.cloudflared" | Out-Null
@"
tunnel: a-pi-hub
credentials-file: $env:USERPROFILE\.cloudflared\<uuid>.json
ingress:
  - hostname: <host>
    service: http://127.0.0.1:8788
  - service: http_status:404
"@ | Set-Content "$env:USERPROFILE\.cloudflared\config.yml"
```

### 3. Network mode for the hub (the `tunnel.conf` drop-in equivalent)

On Linux a systemd drop-in sets `A_PI_HUB_PUBLIC_HOSTS=<host>`; on Windows the
key goes into the env file — add the line yourself (any later write through
the tray Settings re-applies the 0600-equivalent ACL), then restart the hub
(tray → **Restart hub**):

```powershell
Add-Content "$env:USERPROFILE\.config\a-pi-hub\env" "A_PI_HUB_PUBLIC_HOSTS=<host>"
```

### 4. Cloudflare side (Part B) and starting the tunnel

The Part B commands are unchanged, just run `cloudflared.exe` explicitly:

```powershell
cloudflared.exe tunnel login
cloudflared.exe tunnel create a-pi-hub
cloudflared.exe tunnel route dns a-pi-hub <host>
```

Starting the tunnel (the `systemctl --user enable --now cloudflared`
equivalent): the tray **Settings → “Tunnel (cloudflared)”** toggle starts and
stops `cloudflared.exe tunnel run` as a tray child and remembers the choice
(`A_PI_HUB_TUNNEL=on|off` in the env file, applied at tray start). Without the
tray it is just:

```powershell
cloudflared.exe tunnel run      # reads %USERPROFILE%\.cloudflared\config.yml
```

### 5. Verify (the curl equivalents)

```powershell
# both layers satisfied -> 200 and a JSON list of sessions
Invoke-RestMethod "https://<host>/sessions" -Headers @{
  "CF-Access-Client-Id" = $env:CF_ID
  "CF-Access-Client-Secret" = $env:CF_SECRET
  "Authorization" = "Bearer $env:HUB_TOKEN"
}

# hub token but no CF-Access headers -> blocked at the edge (Access login page)
(Invoke-WebRequest "https://<host>/sessions" -Headers @{
  "Authorization" = "Bearer $env:HUB_TOKEN" } -MaximumRedirection 0 -SkipHttpErrorCheck).StatusCode

# CF-Access headers but no hub token -> the hub itself refuses (network mode)
Invoke-RestMethod "https://<host>/health" -Headers @{
  "CF-Access-Client-Id" = $env:CF_ID
  "CF-Access-Client-Secret" = $env:CF_SECRET }   # -> ok:true
# ... same headers on /sessions -> 401 {ok:false}
```

(`curl.exe` is also preinstalled on Windows 10+ and takes the exact commands
from section 7, including `-H "Authorization: Bearer ..."`.)

### 6. Rollback (section 8 equivalents)

1. Stop the tunnel: tray Settings → uncheck “Tunnel (cloudflared)” (or stop
   the `cloudflared.exe` process).
2. DNS record and the tunnel: identical Cloudflare-side steps (dashboard,
   `cloudflared.exe tunnel delete a-pi-hub`).
3. Return the hub to local-only: remove the `A_PI_HUB_PUBLIC_HOSTS=<host>`
   line from `%USERPROFILE%\.config\a-pi-hub\env`, then **Restart hub** from
   the tray.
4. Optional: delete `%USERPROFILE%\.cloudflared\config.yml` and
   `cloudflared.exe` itself.
