#!/usr/bin/env bash
# tunnel.sh — local setup for exposing the hub over the internet through a
# Cloudflare Tunnel ("a-pi-hub tunnel setup").
#
# Iron rule: this script NEVER touches your Cloudflare account. Every command
# that acts inside the account (login / tunnel create / DNS route / Access) is
# only PRINTED for a human to run. Everything this script does is local:
#   - installs `cloudflared` into ~/.local/bin (from cloudflare/cloudflared
#     GitHub releases) if it is not there yet;
#   - generates ~/.cloudflared/config.yml (ingress: <host> -> 127.0.0.1:8788,
#     catch-all 404);
#   - generates the systemd user unit cloudflared.service (NOT started unless
#     --start is given — starting is an explicit human decision);
#   - sets A_PI_HUB_PUBLIC_HOSTS=<host> for the hub service (drop-in) and
#     restarts the hub (local, allowed);
#   - prints a "what is left to do in Cloudflare" summary with the exact
#     commands (host substituted) and a pointer to TUNNEL.md.
#
# Usage:
#   ./tunnel.sh setup --host <public-hostname> [--start]
#   a-pi-hub tunnel setup --host <public-hostname> [--start]   (after install.sh)
#
#   --host <hostname>  the public DNS name for the hub (e.g. hub.example.com).
#                      Default: the first entry of A_PI_HUB_PUBLIC_HOSTS.
#   --start            also enable + start cloudflared.service. Requires the
#                      Cloudflare-side steps (login/create/route) to be done.
# Exit codes: 0 = local setup done (and started, if --start), 1 = something
# requested failed, 2 = usage error (unknown flag / missing --host).
#
# After the printed Cloudflare steps the flow is:
#   browser -> Cloudflare edge (Access) -> tunnel -> hub 127.0.0.1:8788
# Spokes stay local (loopback WS only). Two-layer protection: Cloudflare Access
# at the edge + the hub's bearer tokens (~/.config/a-pi-hub/env). TUNNEL.md
# explains every step, including Access, service tokens and rollback.
set -euo pipefail

BIN="$HOME/.local/bin"
CF_DIR="$HOME/.cloudflared"
CONFIG_YML="$CF_DIR/config.yml"
CONFIG_MARKER="a-pi-hub tunnel configuration"
UNIT_DIR="$HOME/.config/systemd/user"
DROPIN_DIR="$UNIT_DIR/a-pi-hub.service.d"
DROPIN="$DROPIN_DIR/tunnel.conf"
HUB_UNIT="$UNIT_DIR/a-pi-hub.service"
HUB_ENV="$HOME/.config/a-pi-hub/env"
HUB_PORT=8788
TUNNEL_NAME="a-pi-hub"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  echo "usage: $0 setup --host <public-hostname> [--start]" >&2
  echo "  --host <hostname>  public DNS name for the hub (default: \$A_PI_HUB_PUBLIC_HOSTS)" >&2
  echo "  --start            enable + start cloudflared.service (after the Cloudflare steps)" >&2
}

log()  { echo "   $*"; }
warn() { echo "   ! $*" >&2; }
die()  { echo "tunnel setup: $*" >&2; exit 1; }

CMD="${1:-}"
[ "$CMD" = "setup" ] || { usage; exit 2; }
shift

HOST="${A_PI_HUB_PUBLIC_HOSTS:-}"
HOST="${HOST%%,*}"
START=0
while [ $# -gt 0 ]; do
  case "$1" in
    --host)
      [ $# -ge 2 ] || { echo "--host requires a value" >&2; usage; exit 2; }
      HOST="$2"; shift 2 ;;
    --start) START=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done
[ -n "$HOST" ] || { echo "error: --host <public-hostname> is required" >&2; usage; exit 2; }

[ -f "$HUB_UNIT" ] || die "a-pi-hub is not installed (no $HUB_UNIT) — run ./install.sh first"
[ -f "$HUB_ENV" ] || die "hub token file missing ($HUB_ENV) — run ./install.sh first"

echo "== a-pi-hub tunnel setup (all steps below are local) =="
echo "   public host: $HOST   ->   http://127.0.0.1:$HUB_PORT"

# --- 1. cloudflared binary in ~/.local/bin ----------------------------------
echo "== 1. cloudflared -> $BIN/cloudflared =="
if [ -x "$BIN/cloudflared" ]; then
  log "already installed: $("$BIN/cloudflared" --version 2>/dev/null | head -n 1 || echo "$BIN/cloudflared")"
else
  os="$(uname -s)"; arch="$(uname -m)"
  case "$os/$arch" in
    Linux/x86_64)  asset="cloudflared-linux-amd64" ;;
    Linux/aarch64|Linux/arm64) asset="cloudflared-linux-arm64" ;;
    Darwin/x86_64) asset="cloudflared-darwin-amd64.tgz" ;;
    Darwin/arm64)  asset="cloudflared-darwin-arm64.tgz" ;;
    *) die "no prebuilt cloudflared for $os/$arch — install it manually (https://developers.cloudflare.com/cloudflare-one/connections/connect/networks/downloads/) into $BIN/cloudflared and re-run" ;;
  esac
  url="https://github.com/cloudflare/cloudflared/releases/latest/download/$asset"
  tmp="$(mktemp -d)"
  log "downloading $url"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL -o "$tmp/dl" "$url" || { rm -rf "$tmp"; die "download failed: $url"; }
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$tmp/dl" "$url" || { rm -rf "$tmp"; die "download failed: $url"; }
  else
    rm -rf "$tmp"; die "curl or wget is required to download cloudflared"
  fi
  case "$asset" in
    *.tgz) tar -xzf "$tmp/dl" -C "$tmp" || { rm -rf "$tmp"; die "extract failed: $asset"; }
           mv "$tmp/cloudflared" "$BIN/cloudflared" ;;
    *)     mv "$tmp/dl" "$BIN/cloudflared" ;;
  esac
  chmod +x "$BIN/cloudflared"
  rm -rf "$tmp"
  log "installed: $("$BIN/cloudflared" --version 2>/dev/null | head -n 1 || echo "$BIN/cloudflared")"
fi

# --- 2. the commands a human runs in Cloudflare (printed, never executed) ----
echo
echo "== 2. run these YOURSELF (this script never touches your Cloudflare account) =="
cat <<CMDS

   # 1) log in to Cloudflare (opens a browser; choose your domain/zone):
   $BIN/cloudflared tunnel login

   # 2) create the named tunnel (credentials land in $CF_DIR/<uuid>.json):
   $BIN/cloudflared tunnel create $TUNNEL_NAME

   # 3) point the public DNS name at the tunnel:
   $BIN/cloudflared tunnel route dns $TUNNEL_NAME $HOST

CMDS
log "steps 1-3 are done in your Cloudflare account by you (about 5 minutes)"
log "full walkthrough (Access, service tokens, rollback): TUNNEL.md"

# --- 3. ~/.cloudflared/config.yml (ingress only; identity via CLI) ----------
echo "== 3. tunnel config -> $CONFIG_YML =="
mkdir -p "$CF_DIR"
if [ -f "$CONFIG_YML" ] && ! grep -q "$CONFIG_MARKER" "$CONFIG_YML"; then
  backup="$CONFIG_YML.bak-$(date +%Y%m%d%H%M%S)"
  cp -p "$CONFIG_YML" "$backup"
  warn "existing config.yml is not ours — backed up to $backup"
fi
cat > "$CONFIG_YML" <<EOF
# $CONFIG_MARKER (generated by \`a-pi-hub tunnel setup\`)
# Ingress rules only: the tunnel identity comes from the command line
# (\`cloudflared tunnel run $TUNNEL_NAME\`, see cloudflared.service).
# Flow: browser -> Cloudflare edge (Access) -> this tunnel -> $HUB_PORT on this
# machine. Spokes stay local. Full guide: TUNNEL.md.

# Force HTTP/2 as the tunnel transport: it rides plain HTTPS (TCP 7844) and
# works on networks where UDP is blocked. Some networks mangle flows to the
# tunnel ports entirely (TUNNEL.md -> Troubleshooting "error code: 1033") —
# that is fixed by routing through WARP, not by the protocol choice.
protocol: http2

ingress:
  # The public hostname routed to the local hub:
  - hostname: $HOST
    service: http://127.0.0.1:$HUB_PORT
  # Catch-all: anything else is rejected.
  - service: http_status:404
EOF
log "ingress: $HOST -> http://127.0.0.1:$HUB_PORT (catch-all 404)"

# --- 4. systemd user unit for the tunnel (not started without --start) ------
echo "== 4. systemd unit -> $UNIT_DIR/cloudflared.service =="
mkdir -p "$UNIT_DIR"
cat > "$UNIT_DIR/cloudflared.service" <<EOF
[Unit]
Description=Cloudflare Tunnel (a-pi-hub)
After=network-online.target a-pi-hub.service
Wants=network-online.target

[Service]
ExecStart=$BIN/cloudflared tunnel --config $CONFIG_YML run $TUNNEL_NAME
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
EOF
log "unit written (not started — use --start or: systemctl --user enable --now cloudflared)"

# --- 5. hub service: public host allowlist + tokens, then restart ----------
echo "== 5. hub service env (drop-in) -> $DROPIN =="
mkdir -p "$DROPIN_DIR"
cat > "$DROPIN" <<EOF
[Service]
# Public host allowlist for the hub (tunnel mode): the hub accepts Host/Origin
# $HOST and requires bearer tokens for ALL private API requests.
Environment=A_PI_HUB_PUBLIC_HOSTS=$HOST
EnvironmentFile=$HUB_ENV
EOF
if command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload 2>/dev/null; then
  if systemctl --user restart a-pi-hub.service 2>/dev/null; then
    log "a-pi-hub.service restarted (A_PI_HUB_PUBLIC_HOSTS=$HOST is active)"
  else
    warn "could not restart a-pi-hub.service — run: systemctl --user restart a-pi-hub"
  fi
else
  warn "systemd user session unavailable — run: systemctl --user daemon-reload && systemctl --user restart a-pi-hub"
fi

# --- 6. optionally start the tunnel (explicit human decision: --start) -----
if [ "$START" = "1" ]; then
  echo "== 6. starting cloudflared.service (--start) =="
  missing=""
  [ -f "$CF_DIR/cert.pem" ] || missing="$missing cloudflared-tunnel-login(cert.pem)"
  ls "$CF_DIR"/*.json >/dev/null 2>&1 || missing="$missing cloudflared-tunnel-create(<uuid>.json)"
  if [ -n "$missing" ]; then
    warn "the Cloudflare-side steps are not done yet — missing:$missing"
    warn "run the commands from step 2 above, then: systemctl --user enable --now cloudflared"
    exit 1
  fi
  systemctl --user daemon-reload 2>/dev/null || true
  if systemctl --user enable --now cloudflared.service 2>/dev/null; then
    log "cloudflared.service enabled and started"
  else
    warn "could not start cloudflared.service — check: systemctl --user status cloudflared"
    exit 1
  fi
else
  echo "== 6. tunnel NOT started (no --start) =="
fi

# --- 7. what is left to do in Cloudflare -----------------------------------
echo
echo "== what is left to do in Cloudflare (a human does this; see TUNNEL.md) =="
cat <<SUMMARY
   1. $BIN/cloudflared tunnel login
   2. $BIN/cloudflared tunnel create $TUNNEL_NAME
   3. $BIN/cloudflared tunnel route dns $TUNNEL_NAME $HOST
   4. start the tunnel (after 1-3):  a-pi-hub tunnel setup --host $HOST --start
      (or: systemctl --user enable --now cloudflared)
   5. Cloudflare Access (zero trust login in front of https://$HOST) —
      the guide describes every click: TUNNEL.md
SUMMARY
if [ -f "$SCRIPT_DIR/TUNNEL.md" ]; then
  echo "   Guide: $SCRIPT_DIR/TUNNEL.md"
else
  echo "   Guide: https://github.com/DaniK-51/a-pi-hub/blob/main/TUNNEL.md"
fi
echo "Local setup done."
