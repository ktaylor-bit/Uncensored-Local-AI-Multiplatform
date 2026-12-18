#!/usr/bin/env bash
# Installs the built server as a systemd service that starts on boot.
# Run from the built folder (server/dist/uncensored-local-ai-server):
#
#   sudo ./install.sh                          # address: http://<server-ip>:<port>/
#   sudo ./install.sh --name socialpluslocalai # also http://socialpluslocalai.local/
#   sudo ./install.sh --no-name                # stop announcing the name
#
# --name announces an extra network name for the web chat (via Avahi/mDNS)
# without renaming the server itself. It is remembered in the config.
# Re-running upgrades the program files and keeps your config and models.
set -euo pipefail

NEW_NAME=""; CLEAR_NAME=0
while [ $# -gt 0 ]; do
  case "$1" in
    --name) NEW_NAME="${2:-}"; shift 2 ;;
    --name=*) NEW_NAME="${1#--name=}"; shift ;;
    --no-name) CLEAR_NAME=1; shift ;;
    *) echo "Unknown option: $1 (use --name <name> or --no-name)" >&2; exit 64 ;;
  esac
done
NEW_NAME="${NEW_NAME%.local}"; NEW_NAME="$(printf '%s' "$NEW_NAME" | tr 'A-Z' 'a-z')"
if [ -n "$NEW_NAME" ] && ! printf '%s' "$NEW_NAME" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'; then
  echo "Invalid name \"$NEW_NAME\": use letters, numbers and dashes only." >&2; exit 64
fi

[ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo $0" >&2; exit 1; }
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -x "$SRC/bin/server" ] || { echo "Run this from the built folder (after server/build.sh)." >&2; exit 1; }

APP=/opt/uncensored-local-ai
DATA=/var/lib/uncensored-local-ai
CONF=/etc/uncensored-local-ai.conf
SVC=uncensored-local-ai
USER_NAME=localai

id "$USER_NAME" >/dev/null 2>&1 || useradd --system --home-dir "$DATA" --shell /usr/sbin/nologin "$USER_NAME"
# Vulkan GPU access, if the machine has these groups.
for g in render video; do getent group "$g" >/dev/null && usermod -aG "$g" "$USER_NAME"; done

systemctl stop "$SVC" 2>/dev/null || true
rm -rf "$APP" && mkdir -p "$APP" "$DATA/models"
cp -r "$SRC/bin" "$SRC/lib" "$SRC/webui" "$SRC/assets" "$SRC/local-ai-server" "$APP/"
chown -R "$USER_NAME:" "$DATA"

if [ ! -f "$CONF" ]; then
  KEY="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
  cat > "$CONF" <<EOF
# Uncensored Local AI server settings. After editing:
#   sudo systemctl restart $SVC

# Catalog id (see: $APP/local-ai-server --list-models) or a full path to a .gguf file.
# Catalog models are downloaded to $DATA/models on first start.
MODEL=gemma-2-2b-abliterated

# 0.0.0.0 = reachable from your LAN. 127.0.0.1 = this machine only.
HOST=0.0.0.0
# PORT=80 lets you drop the port from the address (http://<name>.local/).
PORT=4891

# Context window in tokens. Bigger uses more RAM.
CTX=4096
# CPU threads, 0 = all cores.
THREADS=0
# GPU offload: set BACKEND=vulkan and GPU_LAYERS=99 if the server has a GPU with Vulkan drivers.
BACKEND=cpu
GPU_LAYERS=0

# Clients must send "Authorization: Bearer <key>" (paste it into the web UI's Settings → API key).
# Leave empty to allow anyone on the network.
LOCAL_AI_API_KEY=$KEY

# Used when a request has no system prompt of its own.
LOCAL_AI_SYSTEM_PROMPT=

# Extra network name for the web chat: NAME gives http://NAME.local/ (set with install.sh --name).
LOCAL_AI_NAME=
EOF
  chmod 600 "$CONF"
  echo "Created $CONF"
fi

# Remember --name / --no-name in the config (older configs lack the line).
grep -q '^LOCAL_AI_NAME=' "$CONF" || printf '\n# Extra network name for the web chat: NAME gives http://NAME.local/ (set with install.sh --name).\nLOCAL_AI_NAME=\n' >> "$CONF"
if [ -n "$NEW_NAME" ]; then sed -i "s/^LOCAL_AI_NAME=.*/LOCAL_AI_NAME=$NEW_NAME/" "$CONF"; fi
if [ "$CLEAR_NAME" -eq 1 ]; then sed -i "s/^LOCAL_AI_NAME=.*/LOCAL_AI_NAME=/" "$CONF"; fi
WEB_NAME="$(sed -n 's/^LOCAL_AI_NAME=//p' "$CONF" | tail -1)"

cat > "/etc/systemd/system/$SVC.service" <<EOF
[Unit]
Description=Uncensored Local AI server (LAN chat + OpenAI-compatible API)
After=network-online.target
Wants=network-online.target

[Service]
User=$USER_NAME
EnvironmentFile=$CONF
ExecStart=$APP/bin/server --model \${MODEL} --models-dir $DATA/models --host \${HOST} --port \${PORT} --ctx \${CTX} --threads \${THREADS} --backend \${BACKEND} --gpu-layers \${GPU_LAYERS}
Restart=on-failure
RestartSec=5
# Lets PORT=80 work (so addresses need no :port) without running as root.
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$DATA
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

# ── Network name (Avahi/mDNS alias, the server keeps its own hostname) ───────
NAME_SVC="$SVC-name"
# Avahi already announces the server's own hostname; publishing it again collides.
SAME_AS_HOST=0
[ -n "$WEB_NAME" ] && [ "$WEB_NAME" = "$(hostname | tr 'A-Z' 'a-z')" ] && SAME_AS_HOST=1
if [ -n "$WEB_NAME" ] && [ "$SAME_AS_HOST" -eq 1 ]; then
  echo "$WEB_NAME is this server's own name: Avahi announces it, no extra name service needed."
  if ! command -v avahi-daemon >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y avahi-daemon >/dev/null
  fi
  systemctl enable --now avahi-daemon
  systemctl disable --now "$NAME_SVC" 2>/dev/null || true
  rm -f "/etc/systemd/system/$NAME_SVC.service"
elif [ -n "$WEB_NAME" ]; then
  if ! command -v avahi-publish >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
      echo "Installing Avahi (announces $WEB_NAME.local on your network)..."
      DEBIAN_FRONTEND=noninteractive apt-get install -y avahi-daemon avahi-utils >/dev/null
    else
      echo "Install avahi-daemon and avahi-publish (avahi-tools / avahi-utils) with your package manager, then re-run." >&2
      exit 1
    fi
  fi
  systemctl enable --now avahi-daemon
  cat > "$APP/announce-name.sh" <<'SCRIPT'
#!/bin/sh
# Announces LOCAL_AI_NAME.local -> this server's LAN address. systemd restarts it if it exits.
# Use the address of the interface that carries the default route (the LAN one),
# not just the first address: Docker, VPNs and bridges add others.
ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}')"
[ -n "$ip" ] || ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
[ -n "$ip" ] || { echo "No network address yet"; exit 1; }
echo "Announcing $LOCAL_AI_NAME.local -> $ip"
exec avahi-publish -a -R "$LOCAL_AI_NAME.local" "$ip"
SCRIPT
  chmod 755 "$APP/announce-name.sh"
  cat > "/etc/systemd/system/$NAME_SVC.service" <<UNIT
[Unit]
Description=Announce the Uncensored Local AI web chat name on the LAN
After=avahi-daemon.service network-online.target
Requires=avahi-daemon.service
Wants=network-online.target

[Service]
User=$USER_NAME
EnvironmentFile=$CONF
ExecStart=$APP/announce-name.sh
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
else
  systemctl disable --now "$NAME_SVC" 2>/dev/null || true
  rm -f "/etc/systemd/system/$NAME_SVC.service"
fi

systemctl daemon-reload
systemctl enable --now "$SVC"
if [ -n "$WEB_NAME" ] && [ "$SAME_AS_HOST" -eq 0 ]; then systemctl enable "$NAME_SVC" && systemctl restart "$NAME_SVC"; fi

IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}')"
[ -n "$IP" ] || IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
PORT="$(sed -n 's/^PORT=//p' "$CONF")"
SUFFIX=":${PORT:-4891}"; [ "$PORT" = "80" ] && SUFFIX=""
echo
echo "Installed and started. The first start downloads the model, which can take a while."
echo "  Follow progress:  sudo journalctl -u $SVC -f"
echo "  Settings:         sudo nano $CONF   then   sudo systemctl restart $SVC"
echo "  Web chat:         http://${IP:-<server-ip>}$SUFFIX/"
if [ -n "$WEB_NAME" ]; then echo "                    http://$WEB_NAME.local$SUFFIX/"; fi
echo "  API key:          sudo grep API_KEY $CONF"
