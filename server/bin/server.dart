// Headless LAN server for Uncensored Local AI.
//
// Runs a GGUF model with the same engine as the app (llamadart / llama.cpp),
// exposes the same OpenAI-compatible API as the app's Local API Server
// (lib/services/local_api_server_service.dart) and serves the web chat UI
// (webui/index.html) at `/`, so any browser on the local network can chat.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:llamadart/llamadart.dart';
import 'package:path/path.dart' as p;

const _version = '1.0.0';

Future<void> main(List<String> argv) async {
  final parser = ArgParser()
    ..addOption('model', abbr: 'm', help: 'GGUF file path, or a model id from the catalog (see --list-models).')
    ..addOption('models-dir', help: 'Where catalog models are downloaded.', defaultsTo: _defaultModelsDir())
    ..addOption('host', help: 'Address to bind. 0.0.0.0 = every network interface (LAN).', defaultsTo: '0.0.0.0')
    ..addOption('port', abbr: 'p', defaultsTo: '4891')
    ..addOption('ctx', help: 'Context size in tokens.', defaultsTo: '4096')
    ..addOption('threads', help: 'CPU threads (0 = auto).', defaultsTo: '0')
    ..addOption('gpu-layers', help: 'Layers to offload to the GPU (needs --backend vulkan).', defaultsTo: '0')
    ..addOption('backend', allowed: ['cpu', 'vulkan'], defaultsTo: 'cpu')
    ..addOption('api-key', help: 'Require "Authorization: Bearer <key>" on /v1 routes. Also read from LOCAL_AI_API_KEY.')
    ..addOption('system-prompt', help: 'Default system prompt, used when a request has none. Also read from LOCAL_AI_SYSTEM_PROMPT.')
    ..addOption('webui', help: 'Directory containing the web UI index.html.')
    ..addOption('catalog', help: 'Path to models_catalog.json.')
    ..addFlag('list-models', negatable: false, help: 'List catalog models and exit.')
    ..addOption('download', help: 'Download a catalog model by id and exit.')
    ..addFlag('version', negatable: false)
    ..addFlag('help', abbr: 'h', negatable: false);

  late ArgResults args;
  try {
    args = parser.parse(argv);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n\n${parser.usage}');
    exit(64);
  }
  if (args['help'] as bool) {
    stdout.writeln('Uncensored Local AI server $_version\n\nUsage: local-ai-server --model <id|file.gguf> [options]\n\n${parser.usage}');
    return;
  }
  if (args['version'] as bool) {
    stdout.writeln(_version);
    return;
  }

  final catalog = Catalog.load(args['catalog'] as String?);
  final modelsDir = args['models-dir'] as String;

  if (args['list-models'] as bool) {
    catalog.printTable(modelsDir);
    return;
  }
  if (args['download'] != null) {
    final entry = catalog.byId(args['download'] as String);
    if (entry == null) _die('Unknown model id "${args['download']}". Run --list-models.');
    await downloadModel(entry, modelsDir);
    return;
  }

  final modelArg = args['model'] as String?;
  if (modelArg == null) {
    stderr.writeln('No --model given.\n');
    catalog.printTable(modelsDir);
    stderr.writeln('\nExample: local-ai-server --model ${catalog.entries.isNotEmpty ? catalog.entries.first.id : 'path/to/model.gguf'}');
    exit(64);
  }

  // Resolve --model: an existing file, or a catalog id (downloaded on demand).
  String modelPath;
  if (File(modelArg).existsSync()) {
    modelPath = File(modelArg).absolute.path;
  } else {
    final entry = catalog.byId(modelArg);
    if (entry == null) _die('"$modelArg" is neither a file nor a catalog model id. Run --list-models.');
    modelPath = p.join(modelsDir, entry.filename);
    if (!File(modelPath).existsSync()) await downloadModel(entry, modelsDir);
  }

  final apiKey = (args['api-key'] as String?) ?? Platform.environment['LOCAL_AI_API_KEY'];
  final port = int.tryParse(args['port'] as String) ?? _die('--port must be a number');
  final threads = int.tryParse(args['threads'] as String) ?? 0;

  final llm = Llm();
  await llm.load(
    modelPath,
    contextSize: int.tryParse(args['ctx'] as String) ?? 4096,
    threads: threads > 0 ? threads : Platform.numberOfProcessors,
    gpuLayers: int.tryParse(args['gpu-layers'] as String) ?? 0,
    backend: args['backend'] == 'vulkan' ? GpuBackend.vulkan : GpuBackend.cpu,
  );

  final server = ApiServer(
    llm: llm,
    apiKey: (apiKey == null || apiKey.isEmpty) ? null : apiKey,
    defaultSystemPrompt: (args['system-prompt'] as String?) ?? Platform.environment['LOCAL_AI_SYSTEM_PROMPT'] ?? '',
    webuiDir: _locate(args['webui'] as String?, ['webui'], 'index.html'),
  );
  final http = await server.start(args['host'] as String, port);

  final suffix = port == 80 ? '' : ':$port'; // browsers assume port 80
  _log('Listening on http://${args['host']}:$port');
  for (final ip in await _lanAddresses()) {
    _log('  Web chat:  http://$ip$suffix/');
    _log('  API base:  http://$ip$suffix/v1');
  }
  final name = Platform.environment['LOCAL_AI_NAME'] ?? '';
  if (name.isNotEmpty) _log('  By name:   http://$name.local$suffix/');
  if (server.apiKey != null) _log('API key required on /v1 routes.');

  Future<void> shutdown(ProcessSignal s) async {
    _log('Shutting down ($s)…');
    await http.close(force: true);
    await llm.dispose();
    exit(0);
  }

  ProcessSignal.sigint.watch().listen(shutdown);
  ProcessSignal.sigterm.watch().listen(shutdown);
}

// ───────────────────────────────────────────────────────────── Engine wrapper

class Llm {
  LlamaEngine? _engine;
  String modelId = '';
  bool get isLoaded => _engine != null;

  // One generation at a time (llama.cpp context is single-sequence).
  Future<void> _tail = Future.value();
  int queued = 0;
  bool busy = false;

  Future<void> load(String path, {required int contextSize, required int threads, required int gpuLayers, required GpuBackend backend}) async {
    final sizeGb = File(path).lengthSync() / (1 << 30);
    _log('Loading ${p.basename(path)} (${sizeGb.toStringAsFixed(1)} GB) · ctx=$contextSize threads=$threads backend=${backend.name} gpuLayers=$gpuLayers');
    final sw = Stopwatch()..start();
    final engine = LlamaEngine(LlamaBackend());
    try {
      await engine.loadModel(
        path,
        modelParams: ModelParams(
          contextSize: contextSize,
          gpuLayers: gpuLayers,
          preferredBackend: backend,
          numberOfThreads: threads,
          numberOfThreadsBatch: threads,
        ),
      );
    } catch (e) {
      _die('Failed to load model: $e');
    }
    _engine = engine;
    modelId = p.basenameWithoutExtension(path);
    _log('Model ready in ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s (${await engine.getBackendName()})');
  }

  /// Runs [body] when the engine is free. Requests wait their turn in order.
  Future<T> exclusive<T>(Future<T> Function() body) {
    queued++;
    final prev = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return prev.then((_) async {
      queued--;
      busy = true;
      try {
        return await body();
      } finally {
        busy = false;
        done.complete();
      }
    });
  }

  Stream<String> chat(List<LlamaChatMessage> messages, GenerationParams params) async* {
    await for (final chunk in _engine!.create(messages, params: params, toolChoice: ToolChoice.none)) {
      final content = chunk.choices.isNotEmpty ? chunk.choices.first.delta.content : null;
      if (content != null && content.isNotEmpty) yield content;
    }
  }

  void cancel() => _engine?.cancelGeneration();

  Future<int> countTokens(String text) async {
    try {
      return await _engine!.getTokenCount(text);
    } catch (_) {
      return 0;
    }
  }

  Future<void> dispose() async {
    try {
      await _engine?.dispose();
    } catch (_) {}
    _engine = null;
  }
}

// ───────────────────────────────────────────────────────────── HTTP server

class ApiServer {
  ApiServer({required this.llm, required this.apiKey, required this.defaultSystemPrompt, required this.webuiDir});

  final Llm llm;
  final String? apiKey;
  final String defaultSystemPrompt;
  final String? webuiDir;
  static const maxQueue = 8;

  Future<HttpServer> start(String host, int port) async {
    final HttpServer server;
    try {
      server = await HttpServer.bind(host, port);
    } on SocketException catch (e) {
      final hint = port < 1024 && e.osError?.errorCode == 13
          ? 'Ports below 1024 need permission: run via install.sh (the service is allowed), or use a port like 4891.'
          : 'Is another program already using the port? Try --port.';
      _die('Cannot listen on $host:$port: ${e.osError?.message ?? e.message}. $hint');
    }
    server.autoCompress = false;
    server.listen((req) => _handle(req).catchError((Object e) => _log('Request error: $e')));
    return server;
  }

  Future<void> _handle(HttpRequest request) async {
    final res = request.response;
    res.headers
      ..set('Access-Control-Allow-Origin', '*')
      ..set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
      ..set('Access-Control-Allow-Headers', 'authorization, content-type');

    if (request.method == 'OPTIONS') {
      res.statusCode = HttpStatus.noContent;
      return res.close();
    }

    final path = request.uri.path;
    try {
      if (request.method == 'GET' && (path == '/' || path == '/index.html')) return await _serveWebUi(res);
      if (request.method == 'GET' && path == '/healthz') return await _json(res, _health());

      if (path.startsWith('/v1/')) {
        if (apiKey != null && request.headers.value('authorization') != 'Bearer $apiKey') {
          return await _error(res, 401, 'Invalid or missing API key.', code: 'invalid_api_key');
        }
        if (request.method == 'GET' && path == '/v1/models') return await _json(res, _models());
        if (request.method == 'POST' && path == '/v1/chat/completions') return await _chatCompletions(request);
      }
      return await _error(res, 404, 'No route for `${request.method} $path`.', code: 'not_found');
    } on _BadRequest catch (e) {
      return _error(res, 400, e.message, param: e.param);
    } catch (e) {
      return _error(res, 500, 'Unexpected server error: $e', type: 'server_error');
    }
  }

  Map<String, dynamic> _health() => {
        'status': 'ok',
        'ready': llm.isLoaded,
        'model': llm.isLoaded ? llm.modelId : null,
        'busy': llm.busy,
        'queued': llm.queued,
        'auth': apiKey != null,
      };

  Map<String, dynamic> _models() => {
        'object': 'list',
        'data': [
          if (llm.isLoaded) {'id': llm.modelId, 'object': 'model', 'created': 0, 'owned_by': 'uncensored-local-ai'},
        ],
      };

  Future<void> _serveWebUi(HttpResponse res) async {
    final file = webuiDir == null ? null : File(p.join(webuiDir!, 'index.html'));
    if (file == null || !file.existsSync()) {
      return _error(res, 404, 'Web UI not found. Pass --webui <dir containing index.html>.', code: 'not_found');
    }
    // Tell the page its API lives on this same origin.
    final html = (await file.readAsString()).replaceFirst(
      '</head>',
      '<script>window.LOCAL_AI_API = location.origin + "/v1";</script>\n</head>',
    );
    res.headers
      ..contentType = ContentType.html
      ..set(HttpHeaders.cacheControlHeader, 'no-cache');
    res.write(html);
    return res.close();
  }

  Future<void> _chatCompletions(HttpRequest request) async {
    final res = request.response;
    final body = await _readJson(request);
    final req = _parseRequest(body);

    if (llm.queued >= maxQueue) {
      return _error(res, 429, 'Server is busy ($maxQueue requests waiting). Retry shortly.', type: 'server_error', code: 'busy');
    }

    final created = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = 'chatcmpl-${DateTime.now().microsecondsSinceEpoch}';
    final client = request.connectionInfo?.remoteAddress.address ?? '?';

    if (req.stream) return _stream(res, req, id, created, client);

    final result = await llm.exclusive(() async {
      final sw = Stopwatch()..start();
      final buf = StringBuffer();
      await for (final piece in llm.chat(req.messages, req.params)) {
        buf.write(piece);
      }
      final content = buf.toString().trim();
      final completionTokens = await llm.countTokens(content);
      _logGen(client, completionTokens, sw, false);
      final promptTokens = await llm.countTokens(req.messages.map((m) => '${m.role.name}: ${m.content}').join('\n'));
      return {
        'id': id,
        'object': 'chat.completion',
        'created': created,
        'model': llm.modelId,
        'choices': [
          {'index': 0, 'message': {'role': 'assistant', 'content': content}, 'finish_reason': 'stop'},
        ],
        'usage': {'prompt_tokens': promptTokens, 'completion_tokens': completionTokens, 'total_tokens': promptTokens + completionTokens},
      };
    });
    await _json(res, result);
  }

  /// Server-sent events on the raw socket. dart:io's HttpResponse does not
  /// report a client that hangs up while we only write, so we take the socket
  /// and watch it for EOF: closing the tab or pressing Stop ends generation.
  Future<void> _stream(HttpResponse res, _ChatRequest req, String id, int created, String client) async {
    res.statusCode = 200;
    res.persistentConnection = false; // body ends when we close the socket
    res.headers
      ..contentType = ContentType('text', 'event-stream', charset: 'utf-8')
      ..chunkedTransferEncoding = false
      ..set(HttpHeaders.cacheControlHeader, 'no-cache')
      ..set('X-Accel-Buffering', 'no');
    final socket = await res.detachSocket();
    socket.setOption(SocketOption.tcpNoDelay, true);

    var disconnected = false;
    socket.listen((_) {}, onDone: () => disconnected = true, onError: (_) => disconnected = true, cancelOnError: true);
    unawaited(socket.done.then((_) {}, onError: (_) => disconnected = true));

    // Don't await flush(): on a socket the client already closed it can hang,
    // which would stall the loop below that checks for the disconnect.
    Future<void> event(Object payload) async {
      if (disconnected) return;
      try {
        socket.add(utf8.encode('data: ${payload is String ? payload : jsonEncode(payload)}\n\n'));
      } catch (_) {
        disconnected = true;
      }
    }

    // Send the role chunk right away so clients know they're connected while queued.
    await event(_chunk(id, created, {'role': 'assistant'}));

    await llm.exclusive(() async {
      if (disconnected) return;
      final sw = Stopwatch()..start();
      final buf = StringBuffer();
      var cancelSent = false;
      try {
        await for (final piece in llm.chat(req.messages, req.params)) {
          if (disconnected) {
            // Don't `break`: cancelling the stream subscription makes llamadart
            // free its cancel flag before the worker reads it, so generation
            // would run to the end. Set the flag and drain until it stops.
            if (!cancelSent) llm.cancel();
            cancelSent = true;
            continue;
          }
          buf.write(piece);
          await event(_chunk(id, created, {'content': piece}));
        }
        // The engine sends several tokens per chunk, so report the real count.
        final tokens = await llm.countTokens(buf.toString());
        await event({
          ..._chunk(id, created, {}, finish: 'stop'),
          'usage': {'completion_tokens': tokens},
        });
        _logGen(client, tokens, sw, disconnected);
      } catch (e) {
        await event({'error': {'message': 'Model generation failed: $e', 'type': 'server_error', 'param': null, 'code': 'generation_failed'}});
        _logGen(client, await llm.countTokens(buf.toString()), sw, disconnected);
      }
    });
    await event('[DONE]');
    if (!disconnected) {
      try {
        await socket.close().timeout(const Duration(seconds: 10));
      } catch (_) {}
    }
    socket.destroy();
  }

  Map<String, dynamic> _chunk(String id, int created, Map<String, dynamic> delta, {String? finish}) => {
        'id': id,
        'object': 'chat.completion.chunk',
        'created': created,
        'model': llm.modelId,
        'choices': [
          {'index': 0, 'delta': delta, 'finish_reason': finish},
        ],
      };

  void _logGen(String client, int tokens, Stopwatch sw, bool cancelled) {
    final secs = sw.elapsedMilliseconds / 1000;
    _log('$client · $tokens tokens in ${secs.toStringAsFixed(1)}s (${(tokens / (secs == 0 ? 1 : secs)).toStringAsFixed(1)} tok/s)${cancelled ? ' · cancelled by client' : ''}');
  }

  // ── Request parsing (same rules as the app's Local API Server) ──

  _ChatRequest _parseRequest(Map<String, dynamic> body) {
    if (body['tools'] is List && (body['tools'] as List).isNotEmpty) {
      throw _BadRequest('Tool calling is not supported by this local API server yet.', 'tools');
    }
    final raw = body['messages'];
    if (raw is! List || raw.isEmpty) throw _BadRequest('`messages` must be a non-empty array.', 'messages');
    final messages = _normalize(raw.map(_parseMessage).toList());
    if (messages.every((m) => m.role == LlamaChatRole.system)) {
      throw _BadRequest('`messages` must include a user message.', 'messages');
    }
    if (defaultSystemPrompt.isNotEmpty && messages.every((m) => m.role != LlamaChatRole.system)) {
      messages.insert(0, LlamaChatMessage.fromText(role: LlamaChatRole.system, text: defaultSystemPrompt));
    }

    var params = const GenerationParams(penalty: 1.0, topP: 0.95, minP: 0.05);
    final maxTokens = _int(body['max_completion_tokens'], 'max_completion_tokens') ?? _int(body['max_tokens'], 'max_tokens');
    if (maxTokens != null) params = params.copyWith(maxTokens: maxTokens);
    final temp = _double(body['temperature'], 'temperature');
    if (temp != null) params = params.copyWith(temp: temp);
    final topP = _double(body['top_p'], 'top_p');
    if (topP != null) params = params.copyWith(topP: topP);
    final seed = _int(body['seed'], 'seed');
    if (seed != null) params = params.copyWith(seed: seed);
    final stop = body['stop'];
    if (stop is String) {
      params = params.copyWith(stopSequences: [stop]);
    } else if (stop is List && stop.every((s) => s is String)) {
      if (stop.isNotEmpty) params = params.copyWith(stopSequences: stop.cast<String>());
    } else if (stop != null) {
      throw _BadRequest('`stop` must be a string or an array of strings.', 'stop');
    }
    final stream = body['stream'];
    if (stream != null && stream is! bool) throw _BadRequest('`stream` must be a boolean.', 'stream');
    return _ChatRequest(messages, params, stream == true);
  }

  /// Many chat templates (Gemma, Mistral, Llama 2) reject a conversation that
  /// does not strictly alternate user/assistant, e.g. after a client keeps a
  /// user message whose reply failed. Make any reasonable history acceptable:
  /// system messages first (merged), no assistant turns before the first user
  /// turn, and back-to-back user or assistant messages merged into one.
  List<LlamaChatMessage> _normalize(List<LlamaChatMessage> input) {
    final system = input.where((m) => m.role == LlamaChatRole.system).map((m) => m.content).where((c) => c.trim().isNotEmpty).toList();
    final out = <LlamaChatMessage>[
      if (system.isNotEmpty) LlamaChatMessage.fromText(role: LlamaChatRole.system, text: system.join('\n\n')),
    ];
    var seenUser = false;
    for (final m in input) {
      if (m.role == LlamaChatRole.system) continue;
      if (m.role == LlamaChatRole.user) seenUser = true;
      if (!seenUser) continue; // assistant/tool turns before any user turn
      final last = out.isEmpty ? null : out.last;
      if (last != null && last.role == m.role && (m.role == LlamaChatRole.user || m.role == LlamaChatRole.assistant)) {
        out[out.length - 1] = LlamaChatMessage.fromText(role: m.role, text: '${last.content}\n\n${m.content}');
      } else {
        out.add(m);
      }
    }
    return out;
  }

  LlamaChatMessage _parseMessage(Object? raw) {
    if (raw is! Map) throw _BadRequest('Each message must be an object.');
    final role = switch (raw['role']) {
      'developer' || 'system' => LlamaChatRole.system,
      'user' => LlamaChatRole.user,
      'assistant' => LlamaChatRole.assistant,
      'tool' => LlamaChatRole.tool,
      final r => throw _BadRequest('Unsupported message role `$r`.', 'messages.role'),
    };
    final c = raw['content'];
    String text;
    if (c == null) {
      text = '';
    } else if (c is String) {
      text = c;
    } else if (c is List) {
      text = c.map((part) {
        if (part is Map && part['type'] == 'text' && part['text'] is String) return part['text'] as String;
        throw _BadRequest('Only text message content is supported by this local API server.', 'messages.content');
      }).join();
    } else {
      throw _BadRequest('Message content must be a string or text content parts.', 'messages.content');
    }
    return LlamaChatMessage.fromText(role: role, text: text);
  }

  int? _int(Object? v, String name) => v == null ? null : (v is int ? v : throw _BadRequest('`$name` must be an integer.', name));
  double? _double(Object? v, String name) => v == null ? null : (v is num ? v.toDouble() : throw _BadRequest('`$name` must be a number.', name));

  Future<Map<String, dynamic>> _readJson(HttpRequest request) async {
    try {
      final decoded = jsonDecode(await utf8.decoder.bind(request).join());
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {
      throw _BadRequest('Request body must be valid JSON.');
    }
    throw _BadRequest('Request body must be a JSON object.');
  }

  Future<void> _json(HttpResponse res, Map<String, dynamic> body, {int status = 200}) async {
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(body));
    await res.close();
  }

  Future<void> _error(HttpResponse res, int status, String message, {String type = 'invalid_request_error', String? code, String? param}) =>
      _json(res, {'error': {'message': message, 'type': type, 'param': param, 'code': code}}, status: status);
}

class _ChatRequest {
  _ChatRequest(this.messages, this.params, this.stream);
  final List<LlamaChatMessage> messages;
  final GenerationParams params;
  final bool stream;
}

class _BadRequest implements Exception {
  _BadRequest(this.message, [this.param]);
  final String message;
  final String? param;
}

// ───────────────────────────────────────────────────────────── Model catalog

class CatalogEntry {
  CatalogEntry(this.json);
  final Map<String, dynamic> json;
  String get id => json['id'] as String;
  String get name => json['name'] as String? ?? id;
  String get filename => json['filename'] as String;
  String get url => json['url'] as String;
  num get sizeGb => json['sizeGb'] as num? ?? 0;
  num get minRamGb => json['minRamGb'] as num? ?? 0;
  String get label => json['label'] as String? ?? '';
}

class Catalog {
  Catalog(this.entries);
  final List<CatalogEntry> entries;

  static Catalog load(String? explicit) {
    final dir = _locate(explicit == null ? null : p.dirname(explicit), ['assets', '.'], explicit == null ? 'models_catalog.json' : p.basename(explicit));
    if (dir == null) return Catalog([]);
    final file = File(p.join(dir, explicit == null ? 'models_catalog.json' : p.basename(explicit)));
    final list = jsonDecode(file.readAsStringSync()) as List;
    return Catalog(list.map((e) => CatalogEntry(Map<String, dynamic>.from(e as Map))).toList());
  }

  CatalogEntry? byId(String id) {
    for (final e in entries) {
      if (e.id == id) return e;
    }
    return null;
  }

  void printTable(String modelsDir) {
    if (entries.isEmpty) {
      stdout.writeln('No model catalog found. Pass a .gguf file with --model.');
      return;
    }
    stdout.writeln('Catalog models (downloaded to $modelsDir):\n');
    stdout.writeln('  ${'ID'.padRight(34)} ${'SIZE'.padLeft(8)} ${'RAM'.padLeft(6)}  ${'TYPE'.padRight(11)} NAME');
    for (final e in entries) {
      final have = File(p.join(modelsDir, e.filename)).existsSync() ? ' (downloaded)' : '';
      stdout.writeln('  ${e.id.padRight(34)} ${'${e.sizeGb} GB'.padLeft(8)} ${'${e.minRamGb} GB'.padLeft(6)}  ${e.label.padRight(11)} ${e.name}$have');
    }
  }
}

Future<void> downloadModel(CatalogEntry entry, String modelsDir) async {
  Directory(modelsDir).createSync(recursive: true);
  final dest = File(p.join(modelsDir, entry.filename));
  final part = File('${dest.path}.part');
  final client = HttpClient()..userAgent = 'local-ai-server/$_version';
  var have = part.existsSync() ? part.lengthSync() : 0;
  _log('Downloading ${entry.name} (${entry.sizeGb} GB) → ${dest.path}${have > 0 ? ' (resuming)' : ''}');
  try {
    final req = await client.getUrl(Uri.parse(entry.url));
    if (have > 0) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
    final res = await req.close();
    if (res.statusCode == 200) {
      have = 0; // server ignored the range: start over
    } else if (res.statusCode != 206) {
      _die('Download failed: HTTP ${res.statusCode} from ${entry.url}');
    }
    final total = have + (res.contentLength > 0 ? res.contentLength : 0);
    final sink = part.openWrite(mode: have > 0 ? FileMode.append : FileMode.write);
    var got = have;
    var lastPrint = DateTime(0);
    final sw = Stopwatch()..start();
    await for (final data in res) {
      sink.add(data);
      got += data.length;
      final now = DateTime.now();
      if (now.difference(lastPrint).inMilliseconds > 1000) {
        lastPrint = now;
        final mbps = (got - have) / (1 << 20) / (sw.elapsedMilliseconds / 1000 + 0.001);
        final pct = total > 0 ? '${(got * 100 / total).toStringAsFixed(1)}%' : '';
        stdout.write('\r  ${(got / (1 << 30)).toStringAsFixed(2)} GB $pct  ${mbps.toStringAsFixed(1)} MB/s     ');
      }
    }
    await sink.close();
    stdout.writeln();
    part.renameSync(dest.path);
    _log('Downloaded ${entry.filename}');
  } on IOException catch (e) {
    // Socket, HTTP, TLS and file errors. The .part file is kept so a rerun resumes.
    _die('Download failed: $e\nCheck the server can reach huggingface.co, then run the same command again to resume.');
  } finally {
    client.close();
  }
}

// ───────────────────────────────────────────────────────────── Helpers

String _defaultModelsDir() {
  final xdg = Platform.environment['XDG_DATA_HOME'];
  final home = Platform.environment['HOME'] ?? '.';
  return p.join(xdg ?? p.join(home, '.local', 'share'), 'uncensored-local-ai', 'models');
}

/// Finds a directory containing [file]: the explicit dir, else next to the
/// executable (release bundle) or in the repo (when run with `dart run`).
String? _locate(String? explicit, List<String> names, String file) {
  if (explicit != null) return File(p.join(explicit, file)).existsSync() ? explicit : null;
  final roots = <String>{
    p.dirname(Platform.resolvedExecutable), // bundle/bin/
    p.dirname(p.dirname(Platform.resolvedExecutable)), // bundle/
    if (Platform.script.scheme == 'file') p.dirname(p.dirname(p.dirname(Platform.script.toFilePath()))), // repo root from server/bin/
    Directory.current.path,
    p.dirname(Directory.current.path),
  };
  for (final root in roots) {
    for (final n in names) {
      final dir = p.normalize(p.join(root, n));
      if (File(p.join(dir, file)).existsSync()) return dir;
    }
  }
  return null;
}

Future<List<String>> _lanAddresses() async {
  try {
    final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
    return [for (final i in ifs) for (final a in i.addresses) a.address];
  } catch (_) {
    return ['127.0.0.1'];
  }
}

void _log(String msg) {
  final t = DateTime.now().toIso8601String().substring(11, 19);
  stdout.writeln('[$t] $msg');
}

Never _die(String msg) {
  stderr.writeln('error: $msg');
  exit(1);
}
