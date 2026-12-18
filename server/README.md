# Headless LAN Server

Run Uncensored Local AI on a Linux server with no screen. Every device on your local network gets the web chat in a browser, plus the same OpenAI-compatible API as the app.

It uses the app's engine ([llamadart](https://pub.dev/packages/llamadart), i.e. llama.cpp), its model catalog (`assets/models_catalog.json`) and the web UI in `webui/`. It doesn't need Flutter or a desktop.

```
 phone / laptop browser ──LAN──▶  http://<server-ip>:4891/      web chat
 scripts, IDEs, apps    ──LAN──▶  http://<server-ip>:4891/v1    OpenAI API
```

## 1. Build (on the server)

Needs Linux x86_64 or ARM64, plus `curl`, `unzip` and `tar`. The script downloads a Dart SDK if one isn't installed.

```bash
git clone <this repo> && cd Uncensored-Local-AI-Multiplatform
./server/build.sh
```

This produces `server/dist/uncensored-local-ai-server/` and a `.tar.gz` of it. You can also build on another Linux PC with the same CPU type and copy the tarball over.

## 2. Try it

```bash
cd server/dist/uncensored-local-ai-server
./local-ai-server --list-models
./local-ai-server --model gemma-2-2b-abliterated     # downloads 1.6 GB on first run
```

Then open the printed `http://<server-ip>:4891/` from any device on your network.

To use your own model file, pass `--model /path/to/model.gguf`.

## 3. Run it as a service (starts on boot)

```bash
sudo ./install.sh
sudo journalctl -u uncensored-local-ai -f       # watch the model download and load
```

The settings live in `/etc/uncensored-local-ai.conf`: model, port, threads, GPU and API key. After editing, run `sudo systemctl restart uncensored-local-ai`.

The installer generates an **API key**. Read it with `sudo grep API_KEY /etc/uncensored-local-ai.conf` and paste it into the web chat under **Settings → API key**. To let anyone on the LAN in, leave it empty.

## Give the web chat a name

```bash
sudo ./install.sh --name socialpluslocalai
```

The web chat then also answers at `http://socialpluslocalai.local:4891/`, without renaming the server itself. The installer sets up Avahi (mDNS) for this. To drop the `:4891` too, set `PORT=80` in `/etc/uncensored-local-ai.conf` and re-run the installer. The service has permission to use port 80 without root.

`.local` names work on iPhone, iPad, Mac, Windows 10/11 and most Linux desktops, but not on many Android phones. For those, name the server in your router, or use the IP address. To stop announcing the name, run `sudo ./install.sh --no-name`.

## Options

| Option | Default | |
|---|---|---|
| `--model`, `-m` | | Catalog id or path to a `.gguf` |
| `--host` | `0.0.0.0` | `127.0.0.1` to allow only this machine |
| `--port`, `-p` | `4891` | |
| `--ctx` | `4096` | Context window, in tokens |
| `--threads` | all cores | |
| `--backend` | `cpu` | `vulkan` to use a GPU |
| `--gpu-layers` | `0` | e.g. `99` to offload everything with `--backend vulkan` |
| `--api-key` | `$LOCAL_AI_API_KEY` | Require `Authorization: Bearer <key>` on `/v1` |
| `--system-prompt` | `$LOCAL_AI_SYSTEM_PROMPT` | Used when a request has no system message |
| `--models-dir` | `~/.local/share/uncensored-local-ai/models` | |
| `--download <id>` | | Download a catalog model and exit |

Requests are handled one at a time, in order, and up to 8 can wait. If a client disconnects or presses Stop, generation stops.

## API

These are the same endpoints as the app's Local API Server:

```bash
curl http://<server-ip>:4891/healthz
curl http://<server-ip>:4891/v1/models -H "Authorization: Bearer $KEY"
curl -N http://<server-ip>:4891/v1/chat/completions \
  -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -d '{"model":"local","stream":true,"messages":[{"role":"user","content":"Hello"}]}'
```

## Keep it on your LAN

The server has no TLS and isn't designed for the open internet. Don't port-forward it. To allow only your home network:

```bash
sudo ufw allow from 192.168.0.0/16 to any port 4891 proto tcp
```
