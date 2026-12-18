# Web Chat UI

A single-file browser chat for the app's built-in **Local API Server**. You can use it to chat with the model on your phone from a laptop's browser, or from any browser on the same device.

No build step and no dependencies. It's plain HTML, CSS and JS in `index.html`.

## Use it

1. In the app, load a model, then go to **Settings → Local API Server** and turn it **ON**.
   - To connect from another computer, also turn on **all interfaces** and note the phone's IP.
2. Open `webui/index.html` in a browser (double-click works).
3. If the status pill doesn't turn green, open **Settings** (sliders icon) and set the API base URL:
   - same device: `http://127.0.0.1:4891/v1`
   - another computer: `http://<phone-ip>:4891/v1`

You can also pass the URL in: `index.html?api=http://192.168.1.20:4891/v1`.

> Open the file locally or over plain `http://`. Browsers block an `https://` page from calling the app's `http://` server.

## Features

- Streaming replies with a stop button (Esc) and live tok/s stats
- Chat history and search, saved in the browser (`localStorage`). Nothing is uploaded.
- Edit and resend, regenerate, copy, and export a chat to Markdown
- System prompt, temperature, top-p, max tokens, and how many history messages to send
- Markdown with code blocks, tables and lists. `<think>` reasoning is folded away.
- Dark and light themes, and a mobile layout
- Works with any OpenAI-compatible server (llama.cpp server, LM Studio, Ollama's `/v1`)

## Developing without a phone

`mock_server.mjs` mimics the app's API (same routes, errors and SSE format) and serves the UI:

```bash
node webui/mock_server.mjs          # then open http://127.0.0.1:4891/
NO_MODEL=1 node webui/mock_server.mjs
```
