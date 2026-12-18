#!/usr/bin/env bash
# Installs the built server as a systemd service that starts on boot.
# Run from the built folder (server/dist/uncensored-local-ai-server):
#
#   sudo ./install.sh
#
# Re-running upgrades the program files and keeps your config and models.
set -euo pipefail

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
EOF
  chmod 600 "$CONF"
  echo "Created $CONF"
fi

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

systemctl daemon-reload
systemctl enable --now "$SVC"

IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
PORT="$(sed -n 's/^PORT=//p' "$CONF")"
SUFFIX=":${PORT:-4891}"; [ "$PORT" = "80" ] && SUFFIX=""
echo
echo "Installed and started. The first start downloads the model, which can take a while."
echo "  Follow progress:  sudo journalctl -u $SVC -f"
echo "  Settings:         sudo nano $CONF   then   sudo systemctl restart $SVC"
echo "  Web chat:         http://${IP:-<server-ip>}$SUFFIX/"
systemctl is-active --quiet avahi-daemon 2>/dev/null && echo "                    http://$(hostname).local$SUFFIX/" || true
echo "  API key:          sudo grep API_KEY $CONF"
