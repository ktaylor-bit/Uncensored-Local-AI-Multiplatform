// Development mock of the app's Local API Server (lib/services/local_api_server_service.dart).
// Serves the web UI at http://127.0.0.1:4891/ and fakes /healthz, /v1/models and
// streaming /v1/chat/completions so the UI can be worked on without a phone.
//
//   node webui/mock_server.mjs            # model loaded
//   NO_MODEL=1 node webui/mock_server.mjs # simulate "no model loaded"
import http from 'node:http';
import { readFile } from 'node:fs/promises';

const PORT = Number(process.env.PORT || 4891);
const MODEL = process.env.NO_MODEL ? null : 'mock-gemma-2b-uncensored';
let busy = false;

const REPLY = `Sure. Here's a quick example.

## Renaming photos by date

1. Read each file's **EXIF** timestamp
2. Format it as \`YYYY-MM-DD_HHMMSS\`
3. Rename, skipping collisions

\`\`\`python
from pathlib import Path
for p in Path(".").glob("*.jpg"):
    print(p.name)
\`\`\`

| Step | Tool |
|------|------|
| Read | Pillow |
| Rename | pathlib |

> This is a mock reply from \`mock_server.mjs\`.`;

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Allow-Headers': 'authorization, content-type',
};
const json = (res, code, obj) => { res.writeHead(code, { ...cors, 'Content-Type': 'application/json' }); res.end(JSON.stringify(obj)); };

http.createServer(async (req, res) => {
  const path = new URL(req.url, 'http://x').pathname;
  if (req.method === 'OPTIONS') { res.writeHead(204, cors); return res.end(); }
  if (path === '/' || path === '/index.html') {
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
    return res.end(await readFile(new URL('./index.html', import.meta.url)));
  }
  if (path === '/healthz') return json(res, 200, { status: 'ok', ready: !!MODEL, model: MODEL, busy, host: '127.0.0.1', port: PORT });
  if (path === '/v1/models') return json(res, 200, { object: 'list', data: MODEL ? [{ id: MODEL, object: 'model', created: 0, owned_by: 'uncensored-local-ai' }] : [] });
  if (req.method === 'POST' && path === '/v1/chat/completions') {
    let body = ''; for await (const c of req) body += c;
    if (!MODEL) return json(res, 503, { error: { message: 'No model loaded. Load a model in Uncensored Local AI first.', type: 'invalid_request_error', code: 'model_not_loaded' } });
    if (busy) return json(res, 429, { error: { message: 'Another generation is already in progress. Retry shortly.', type: 'server_error', code: 'busy' } });
    const reqJson = JSON.parse(body);
    const id = `chatcmpl-${Date.now()}`, created = Math.floor(Date.now() / 1000);
    const chunk = (delta, finish = null) => `data: ${JSON.stringify({ id, object: 'chat.completion.chunk', created, model: MODEL, choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
    res.writeHead(200, { ...cors, 'Content-Type': 'text/event-stream; charset=utf-8', 'Cache-Control': 'no-cache' });
    res.write(chunk({ role: 'assistant' }));
    busy = true;
    const tokens = REPLY.match(/\s*\S+|\s+/g);
    let closed = false; req.on('close', () => { closed = true; });
    for (const t of tokens) {
      if (closed) break;
      res.write(chunk({ content: t }));
      await new Promise((r) => setTimeout(r, 25));
    }
    busy = false;
    if (!closed) { res.write(chunk({}, 'stop')); res.end('data: [DONE]\n\n'); }
    console.log(`completed: ${reqJson.messages.length} msgs, temp=${reqJson.temperature}`);
    return;
  }
  json(res, 404, { error: { message: `No route for \`${req.method} ${path}\`.`, type: 'invalid_request_error', code: 'not_found' } });
}).listen(PORT, '127.0.0.1', () => console.log(`Mock Local AI API + web UI on http://127.0.0.1:${PORT}/`));
