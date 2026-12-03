/// Shared Maprisma Ask AI runner (adapted from Maprisma Price Watch's `ask_ai.dart`):
/// discovers signed-in helpers from `maprisma_core_kit/ai.dart` and executes a
/// single bounded, tool-free (or read-only jailed) Ask.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:maprisma_core_kit/ai.dart';
import 'package:maprisma_core_kit/files.dart'
    show chmodPath, fileOwnerUid, readRegularBytes, whichCommand;
import 'package:maprisma_core_kit/process.dart';
import 'package:path/path.dart' as p;

const askTimeout = Duration(seconds: 240);
const maxAnswerBytes = 256 * 1024;
const agentFileMax = 256 * 1024 * 1024;
const workMax = 64 * 1024 * 1024;
const jailTmpfs = 64 * 1024 * 1024;

/// A short reason why an Ask did not produce an answer.
final class AskError implements Exception {
  AskError(this.message);
  final String message;

  @override
  String toString() => message;
}

/// The helper chosen in Settings › AI (or followed from Maprisma Settings) can not answer now.
/// Ask AI then stops: it never switches to another helper by itself (a local LLM that is down
/// must not hand the question to a signed-in cloud agent).
final class HelperUnavailable extends AskError {
  HelperUnavailable(this.helper) : super('$helper is not available');

  /// The chosen helper's name.
  final String helper;
}

/// The helper Ask AI would use now is not the one the window showed (Automatic, and the helpers
/// changed since the window last checked, e.g. an agent signed in while a local LLM was shown as
/// "never leaves this computer"). Nothing is sent: the window checks again, the user asks again.
final class HelperChanged extends AskError {
  HelperChanged(this.helper) : super('the AI helper changed to $helper');

  /// The name of the helper Ask AI would use now.
  final String helper;
}

/// One helper: how it runs without tools, and how its sign-in is recognised.
typedef Helper = ({
  String id,
  String name,
  List<String> argv,
  List<String> files,
  List<String> env,
  String login,
  String note,
  ({List<String> fresh, List<String> keep})? jail,
  ({List<String> off, List<String> on})? web,
  CatalogHelper? catalog,
  bool verified,
});

/// Helpers in the catalog's order: Claude Code, Codex, pi and Hermes with
/// their own strict handling ([ownHelpers]), plus every other catalog entry.
List<Helper> get helpers => helpersFrom(helpersCatalog());

List<Helper> helpersFrom(HelpersCatalog catalog) {
  final own = ownHelpers;
  final out = <Helper>[
    for (final e in catalog.helpers)
      own.where((h) => h.id == e.id).firstOrNull ?? catalogHelper(e),
  ];
  for (final h in own) {
    if (!out.any((o) => o.id == h.id)) out.add(h);
  }
  return out;
}

/// API key variables passed to a catalog helper (no other provider's key reaches it).
const catalogEnv = <String, List<String>>{
  'gemini': [
    'GEMINI_API_KEY',
    'GOOGLE_API_KEY',
    'GOOGLE_CLOUD_PROJECT',
    'GOOGLE_CLOUD_LOCATION',
    'GOOGLE_GENAI_USE_VERTEXAI',
  ],
  'agy': ['GEMINI_API_KEY', 'GOOGLE_API_KEY'],
  'cursor-agent': ['CURSOR_API_KEY'],
  'copilot': ['COPILOT_GITHUB_TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN'],
  'grok': ['XAI_API_KEY', 'GROK_API_KEY'],
  'omp': ['ANTHROPIC_API_KEY', 'OPENAI_API_KEY', 'GEMINI_API_KEY', 'OPENROUTER_API_KEY'],
  'openclaw': ['ANTHROPIC_API_KEY', 'OPENAI_API_KEY', 'OPENROUTER_API_KEY'],
};

Helper catalogHelper(CatalogHelper e) => (
  id: e.id,
  name: e.name,
  argv: e.argv,
  files: const [],
  env: catalogEnv[e.id] ?? const [],
  login: '',
  note: '',
  jail: null,
  web: null,
  catalog: e,
  verified: e.verified,
);

List<Helper> get ownHelpers => [
  (
    id: 'claude',
    name: 'Claude Code',
    argv: [
      'claude',
      '-p',
      '--tools',
      '',
      '--strict-mcp-config',
      '--no-session-persistence',
      '--disable-slash-commands',
      '--output-format',
      'text',
      '--settings',
      '{"disableAllHooks": true}',
    ],
    files: ['.claude/.credentials.json'],
    env: ['ANTHROPIC_API_KEY'],
    login: 'claude auth login',
    note: 'No tools: it only reads what Maprisma Chords sends.',
    jail: null,
    web: (
      off: ['--tools', ''],
      on: ['--tools', 'WebSearch,WebFetch', '--allowedTools', 'WebSearch,WebFetch'],
    ),
    catalog: null,
    verified: true,
  ),
  (
    id: 'codex',
    name: 'Codex',
    argv: [
      'codex',
      'exec',
      '--sandbox',
      'read-only',
      '--skip-git-repo-check',
      '--ephemeral',
      '--ignore-user-config',
      '--ignore-rules',
      '-c',
      'web_search="disabled"',
      for (final feature in codexOff) ...['--disable', feature],
      '--output-last-message',
      '{answer}',
      '-',
    ],
    files: ['.codex/auth.json'],
    env: ['OPENAI_API_KEY'],
    login: 'codex login',
    note: 'Read-only sandbox inside a bubblewrap jail.',
    jail: (fresh: ['.codex'], keep: ['.codex/auth.json']),
    web: null,
    catalog: null,
    verified: true,
  ),
  (
    id: 'pi',
    name: 'pi',
    argv: [
      'pi',
      '-p',
      '--no-session',
      '--no-tools',
      '--no-mcp',
      '--no-extensions',
      '--no-context-files',
      '--no-approve',
    ],
    files: ['.pi/agent/auth.json'],
    env: ['ANTHROPIC_API_KEY', 'OPENAI_API_KEY', 'GEMINI_API_KEY'],
    login: 'pi',
    note: 'No tools, MCP servers, extensions or project files.',
    jail: null,
    web: null,
    catalog: null,
    verified: true,
  ),
  (
    id: 'hermes',
    name: 'Hermes',
    argv: [
      'hermes',
      'chat',
      '--query-file',
      '-',
      '--oneshot',
      '-t',
      'todo',
      '--ignore-rules',
    ],
    files: ['.hermes/auth.json'],
    env: ['OPENROUTER_API_KEY', 'ANTHROPIC_API_KEY', 'OPENAI_API_KEY'],
    login: 'hermes',
    note: 'In-memory task list only: no files, terminal, web or MCP.',
    jail: null,
    web: null,
    catalog: null,
    verified: true,
  ),
];

const codexOff = [
  'shell_tool',
  'unified_exec',
  'shell_snapshot',
  'code_mode_host',
  'view_image',
  'image_generation',
  'browser_use',
  'computer_use',
  'multi_agent',
  'sleep_tool',
  'goals',
  'tool_suggest',
  'apps',
  'plugins',
  'hooks',
];

bool canSearchWeb(String helperId) => helperFor(helperId)?.web != null;

List<String> withWebTools(Helper helper, List<String> argv) {
  final web = helper.web;
  if (web == null) return argv;
  for (var i = 0; i + web.off.length <= argv.length; i++) {
    var match = true;
    for (var j = 0; j < web.off.length && match; j++) {
      match = argv[i + j] == web.off[j];
    }
    if (match) {
      return [...argv.sublist(0, i), ...web.on, ...argv.sublist(i + web.off.length)];
    }
  }
  return argv;
}

Helper? helperFor(String id) {
  final base = id.startsWith('pi:') ? 'pi' : id;
  for (final h in helpers) {
    if (h.id == base) return h;
  }
  return null;
}

// --- local models ---------------------------------------------------------------------

typedef LocalModel = ({String provider, String model, String host, int port});

const localHosts = {'127.0.0.1', 'localhost', '::1'};
const localUnits = {8080: 'llama-server.service', 11434: 'ollama.service'};
final _name = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,127}$');
final _notChat = RegExp(
  r'tts|whisper|embed|rerank|tokenizer|mmproj|clip|vae|diffusion|flux|sdxl|stable-?diffusion|speech|asr|vision-encoder',
  caseSensitive: false,
);

(String, int)? _localUrl(Object? value) {
  final url = Uri.tryParse('${value ?? ''}');
  if (url == null || !localHosts.contains(url.host)) return null;
  return (url.host, url.hasPort ? url.port : (url.scheme == 'https' ? 443 : 80));
}

String localHelperId(LocalModel m) => 'pi:${m.provider}/${m.model}';
String localKey(LocalModel m) => '${m.host}|${m.port}|${m.model}';

({List<LocalModel> local, String? provider, String? model}) piModels(String home) {
  Map? read(String name) {
    final bytes = readRegularBytes(
      p.join(home, '.pi/agent', name),
      maxBytes: 1024 * 1024,
      follow: false,
    );
    if (bytes == null) return null;
    try {
      final data = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      return data is Map ? data : null;
    } on FormatException {
      return null;
    }
  }

  final local = <LocalModel>[];
  final providers = read('models.json')?['providers'];
  if (providers is Map) {
    for (final e in providers.entries) {
      final provider = '${e.key}';
      final conf = e.value;
      if (conf is! Map || !_name.hasMatch(provider)) continue;
      final where = _localUrl(conf['baseUrl']);
      if (where == null) continue;
      final seen = <String>{};
      final models = conf['models'];
      for (final m in models is List ? models : const []) {
        final id = m is Map ? '${m['id'] ?? ''}' : '$m';
        if (!_name.hasMatch(id) || _notChat.hasMatch(id) || !seen.add(id)) continue;
        local.add((provider: provider, model: id, host: where.$1, port: where.$2));
      }
    }
  }
  final settings = read('settings.json');
  final provider = settings?['defaultProvider'];
  final model = settings?['defaultModel'];
  return (
    local: local.take(40).toList(),
    provider: provider is String && _name.hasMatch(provider) ? provider : null,
    model: model is String && _name.hasMatch(model) ? model : null,
  );
}

({String? model, LocalModel? local}) hermesModel(String home) {
  final bytes = readRegularBytes(
    p.join(home, '.hermes/config.yaml'),
    maxBytes: 1024 * 1024,
    follow: false,
  );
  if (bytes == null) return (model: null, local: null);
  String? model, provider;
  final apis = <String, String>{};
  final path = <(int, String)>[];
  for (final raw in utf8.decode(bytes, allowMalformed: true).split('\n')) {
    final line = raw.replaceAll('\t', '        ');
    final m = RegExp(r'^(\s*)([A-Za-z0-9_.-]+):\s*(.*?)\s*$').firstMatch(line);
    if (m == null || line.trimLeft().startsWith('#')) continue;
    final indent = m[1]!.length, key = m[2]!;
    var value = m[3]!;
    if (value.startsWith('"') || value.startsWith("'")) {
      final close = value.indexOf(value[0], 1);
      value = close > 0 ? value.substring(1, close) : value.substring(1);
    } else {
      final hash = value.indexOf(' #');
      if (hash >= 0) value = value.substring(0, hash).trimRight();
    }
    while (path.isNotEmpty && path.last.$1 >= indent) {
      path.removeLast();
    }
    final parents = [for (final (_, k) in path) k];
    if (parents.length == 1 && parents[0] == 'model') {
      if (key == 'default') model = value;
      if (key == 'provider') provider = value;
    } else if (parents.length == 2 && parents[0] == 'providers' && key == 'api') {
      apis[parents[1]] = value;
    }
    path.add((indent, key));
  }
  if (model == null || !_name.hasMatch(model)) return (model: null, local: null);
  final where =
      provider != null && _name.hasMatch(provider) ? _localUrl(apis[provider]) : null;
  return (
    model: model,
    local: where == null
        ? null
        : (provider: provider!, model: model, host: where.$1, port: where.$2),
  );
}

Future<List<Map<String, dynamic>>> helperStates(
  String home,
  Map<String, String> environment,
) async {
  final all = helpers;
  final commands = {for (final h in all) h.argv.first}.toList();
  final paths = await Future.wait([
    for (final c in commands) findHelperCommand(c, home, environment),
  ]);
  final found = <String, String?>{
    for (var i = 0; i < commands.length; i++) commands[i]: paths[i],
  };
  Future<bool> has(String program) async =>
      (found.containsKey(program)
          ? found[program]
          : found[program] = await findHelperCommand(program, home, environment)) !=
      null;
  final jail = whichCommand('bwrap', environment) != null;
  final pi = await has('pi') ? piModels(home) : null;
  final hermes = await has('hermes') ? hermesModel(home) : null;
  final piLocalDefault =
      pi != null && pi.local.any((m) => m.provider == pi.provider && m.model == pi.model);
  final out = <Map<String, dynamic>>[];
  for (final h in all) {
    final installed = await has(h.argv.first) && (jail || h.jail == null);
    final signedIn =
        h.catalog != null ||
        h.env.any((e) => (environment[e] ?? '').isNotEmpty) ||
        h.files.any(
          (f) =>
              FileSystemEntity.typeSync(p.join(home, f), followLinks: false) !=
              FileSystemEntityType.notFound,
        );
    var name = h.name;
    var local = false;
    if (h.id == 'pi' && pi?.model != null) {
      name = 'pi · ${pi!.model}';
      local = piLocalDefault;
    } else if (h.id == 'hermes' && hermes?.model != null) {
      name = 'Hermes · ${hermes!.model}';
      local = hermes.local != null;
    }
    out.add({
      'id': h.id,
      'name': name,
      'installed': installed,
      'signed_in': installed && (signedIn || local),
      'local': local,
      'login': h.login,
      'note': h.jail != null && !jail && found[h.argv.first] != null
          ? 'Needs bubblewrap (bwrap) to run jailed.'
          : h.note,
      'verified': h.verified,
    });
  }
  final seenLocal = <String>{};
  for (final m in pi?.local ?? const <LocalModel>[]) {
    seenLocal.add('${m.port}|${m.model}');
    if (m.provider == pi!.provider && m.model == pi.model) continue;
    out.add({
      'id': localHelperId(m),
      'name': 'pi · ${m.model}',
      'installed': true,
      'signed_in': true,
      'local': true,
      'login': '',
      'note': 'Local model (${m.provider}).',
      'verified': true,
    });
  }

  // Direct local LLM servers (llama-server on :8080, Ollama on :11434, LM Studio on :1234) when trusted & running.
  if (portIsTrusted(8080) == true) {
    final res = await localJson('GET', '127.0.0.1', 8080, '/v1/models');
    final data = res is Map ? res['data'] : null;
    if (data is List) {
      for (final item in data.whereType<Map>()) {
        final id = '${item['id'] ?? ''}'.trim();
        if (id.isEmpty || !_name.hasMatch(id) || _notChat.hasMatch(id)) continue;
        if (!seenLocal.add('8080|$id')) continue;
        out.add({
          'id': 'llama:$id',
          'name': 'llama.cpp · $id',
          'installed': true,
          'signed_in': true,
          'local': true,
          'login': '',
          'note': 'Direct local llama-server model (127.0.0.1:8080).',
          'verified': true,
        });
      }
    }
  }
  if (portIsTrusted(11434) == true) {
    final res = await localJson('GET', '127.0.0.1', 11434, '/api/tags');
    final models = res is Map ? res['models'] : null;
    if (models is List) {
      for (final item in models.whereType<Map>()) {
        final id = '${item['name'] ?? item['model'] ?? ''}'.trim();
        if (id.isEmpty || !_name.hasMatch(id) || _notChat.hasMatch(id)) continue;
        if (!seenLocal.add('11434|$id')) continue;
        out.add({
          'id': 'ollama:$id',
          'name': 'Ollama · $id',
          'installed': true,
          'signed_in': true,
          'local': true,
          'login': '',
          'note': 'Direct local Ollama model (127.0.0.1:11434).',
          'verified': true,
        });
      }
    }
  }
  if (portIsTrusted(1234) == true) {
    final res = await localJson('GET', '127.0.0.1', 1234, '/v1/models');
    final data = res is Map ? res['data'] : null;
    if (data is List) {
      for (final item in data.whereType<Map>()) {
        final id = '${item['id'] ?? ''}'.trim();
        if (id.isEmpty || !_name.hasMatch(id) || _notChat.hasMatch(id)) continue;
        if (!seenLocal.add('1234|$id')) continue;
        out.add({
          'id': 'lmstudio:$id',
          'name': 'LM Studio · $id',
          'installed': true,
          'signed_in': true,
          'local': true,
          'login': '',
          'note': 'Direct local LM Studio model (127.0.0.1:1234).',
          'verified': true,
        });
      }
    }
  }

  return out;
}

LocalModel? localModelOf(String? helperId, String home) {
  if (helperId == null) return null;
  if (helperId == 'pi' || helperId.startsWith('pi:')) {
    final pi = piModels(home);
    if (helperId == 'pi') {
      return pi.local
          .where((m) => m.provider == pi.provider && m.model == pi.model)
          .firstOrNull;
    }
    return pi.local.where((m) => localHelperId(m) == helperId).firstOrNull;
  }
  if (helperId == 'hermes') return hermesModel(home).local;
  return null;
}

// --- netlink sock_diag ------------------------------------------------------------------

final _libc = DynamicLibrary.open('libc.so.6');
final _socket = _libc.lookupFunction<Int Function(Int, Int, Int), int Function(int, int, int)>('socket');
final _close = _libc.lookupFunction<Int Function(Int), int Function(int)>('close');
final _sendto = _libc.lookupFunction<
  IntPtr Function(Int, Pointer<Uint8>, Size, Int, Pointer<Uint8>, Uint32),
  int Function(int, Pointer<Uint8>, int, int, Pointer<Uint8>, int)
>('sendto');
final _recv = _libc.lookupFunction<
  IntPtr Function(Int, Pointer<Uint8>, Size, Int),
  int Function(int, Pointer<Uint8>, int, int)
>('recv');
final _setsockopt = _libc.lookupFunction<
  Int Function(Int, Int, Int, Pointer<Uint8>, Uint32),
  int Function(int, int, int, Pointer<Uint8>, int)
>('setsockopt');
final _kill = _libc.lookupFunction<Int Function(Int, Int), int Function(int, int)>('kill');

const _netlinkDeadline = Duration(seconds: 2);
const _netlinkMaxSockets = 200000;

List<(int, int)>? listeners(int port) {
  final fd = _socket(16, 2 | 0x80000, 4);
  if (fd < 0) return null;
  final buffer = calloc<Uint8>(65536);
  final addr = calloc<Uint8>(12);
  final tv = calloc<Uint8>(16);
  try {
    ByteData.sublistView(addr.asTypedList(12)).setUint16(0, 16, Endian.host);
    final deadline = DateTime.now().add(_netlinkDeadline);
    final found = <(int, int)>[];
    var seq = 0;
    for (final family in const [2, 10]) {
      seq++;
      final req = ByteData(16 + 56);
      req.setUint32(0, 72, Endian.host);
      req.setUint16(4, 20, Endian.host);
      req.setUint16(6, 0x1 | 0x300, Endian.host);
      req.setUint32(8, seq, Endian.host);
      req.setUint8(16, family);
      req.setUint8(17, 6);
      req.setUint32(20, 1 << 10, Endian.host);
      buffer.asTypedList(72).setAll(0, req.buffer.asUint8List());
      if (_sendto(fd, buffer, 72, 0, addr, 12) != 72) return null;
      var done = false, count = 0;
      while (!done) {
        final left = deadline.difference(DateTime.now());
        if (left <= Duration.zero) return null;
        final t = ByteData.sublistView(tv.asTypedList(16));
        t.setInt64(0, left.inSeconds, Endian.host);
        t.setInt64(8, left.inMicroseconds % 1000000, Endian.host);
        if (_setsockopt(fd, 1, 20, tv, 16) != 0) return null;
        final n = _recv(fd, buffer, 65536, 0);
        if (n <= 0) return null;
        final data = ByteData.sublistView(Uint8List.fromList(buffer.asTypedList(n)));
        var offset = 0;
        while (offset + 16 <= n) {
          final length = data.getUint32(offset, Endian.host);
          final kind = data.getUint16(offset + 4, Endian.host);
          final flags = data.getUint16(offset + 6, Endian.host);
          final gotSeq = data.getUint32(offset + 8, Endian.host);
          if (length < 16 || offset + length > n || gotSeq != seq) return null;
          if (flags & 0x10 != 0) return null;
          if (kind == 3) {
            if (length < 20 || data.getInt32(offset + 16, Endian.host) != 0) return null;
            done = true;
            break;
          }
          if (kind != 20 || length < 16 + 72) return null;
          final msg = offset + 16;
          final sport = data.getUint16(msg + 4, Endian.big);
          final uid = data.getUint32(msg + 64, Endian.host);
          if (++count > _netlinkMaxSockets) return null;
          if (data.getUint8(msg + 1) == 10 && sport == port) found.add((family, uid));
          offset += (length + 3) & ~3;
        }
      }
    }
    return found;
  } finally {
    calloc.free(buffer);
    calloc.free(addr);
    calloc.free(tv);
    _close(fd);
  }
}

const systemUidMax = 999;

bool? portIsTrusted(int port, {List<(int, int)>? Function(int)? lister}) {
  final found = (lister ?? listeners)(port);
  if (found == null) return false;
  if (found.isEmpty) return null;
  final mine = fileOwnerUid;
  return found.every((l) => l.$2 == mine || l.$2 <= systemUidMax);
}

Future<bool> _portOpen(String host, int port) async {
  try {
    final s = await Socket.connect(host, port, timeout: const Duration(milliseconds: 500));
    s.destroy();
    return true;
  } on Object {
    return false;
  }
}

Future<Object?> localJson(
  String method,
  String host,
  int port,
  String path, [
  Object? body,
]) async {
  if (!localHosts.contains(host) || port <= 0 || port >= 65536) return null;
  if (portIsTrusted(port) != true) return null;
  final data = body == null ? const <int>[] : utf8.encode(jsonEncode(body));
  final head =
      '$method $path HTTP/1.0\r\nHost: $host\r\nAccept: application/json\r\n'
      '${body == null ? '' : 'Content-Type: application/json\r\nContent-Length: ${data.length}\r\n'}'
      'Connection: close\r\n\r\n';
  final reply = BytesBuilder(copy: false);
  Socket? socket;
  try {
    final work = () async {
      socket = await Socket.connect(host, port, timeout: const Duration(seconds: 3));
      socket!.add([...utf8.encode(head), ...data]);
      await for (final chunk in socket!) {
        reply.add(chunk);
        if (reply.length > 1024 * 1024) throw const FormatException('too large');
      }
    }();
    await work.timeout(const Duration(seconds: 3));
  } on Object {
    socket?.destroy();
    return null;
  }
  socket?.destroy();
  final bytes = reply.takeBytes();
  var split = -1;
  for (var i = 0; i + 3 < bytes.length; i++) {
    if (bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10) {
      split = i;
      break;
    }
  }
  if (split < 0) return null;
  final lines = latin1.decode(bytes.sublist(0, split)).split('\r\n');
  final status = lines.first.split(' ');
  if (status.length < 2 || !status[0].startsWith('HTTP/1.')) return null;
  final code = int.tryParse(status[1]);
  if (code == null || code >= 300) return null;
  var payload = bytes.sublist(split + 4);
  if (lines
      .skip(1)
      .any(
        (l) =>
            l.toLowerCase().startsWith('transfer-encoding:') &&
            l.toLowerCase().contains('chunked'),
      )) {
    final un = unchunk(payload);
    if (un == null) return null;
    payload = un;
  }
  final text = utf8.decode(payload, allowMalformed: true);
  if (text.trim().isEmpty) return const {};
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}

Uint8List? unchunk(Uint8List payload, {int maxChunks = 4096}) {
  final out = BytesBuilder(copy: false);
  var pos = 0;
  for (var n = 0; n < maxChunks; n++) {
    var end = -1;
    for (var i = pos; i + 1 < payload.length; i++) {
      if (payload[i] == 13 && payload[i + 1] == 10) {
        end = i;
        break;
      }
    }
    if (end < 0) return null;
    final sizeText = latin1.decode(payload.sublist(pos, end)).split(';').first.trim();
    final size = int.tryParse(sizeText, radix: 16);
    if (size == null || size < 0) return null;
    if (size == 0) return out.takeBytes();
    final start = end + 2;
    // compared without start + size (a huge hex size would wrap past the check)
    if (payload.length - start < 2 || size > payload.length - start - 2) return null;
    out.add(payload.sublist(start, start + size));
    pos = start + size + 2;
  }
  return null;
}

Future<(String?, bool?)> localState(LocalModel m) async {
  final routed = await localJson('GET', m.host, m.port, '/models');
  if (routed is Map &&
      routed['data'] is List &&
      (routed['data'] as List).any((e) => e is Map && e.containsKey('status'))) {
    final entry = (routed['data'] as List)
        .whereType<Map>()
        .where((e) => e['id'] == m.model)
        .firstOrNull;
    if (entry == null) return ('llama', null);
    final status = entry['status'];
    final value = status is Map ? status['value'] : status;
    return (
      'llama',
      value is String ? const {'loaded', 'loading', 'sleeping'}.contains(value) : null,
    );
  }
  final running = await localJson('GET', m.host, m.port, '/api/ps');
  if (running is Map && running['models'] is List) {
    final names = {
      for (final e in (running['models'] as List).whereType<Map>())
        '${e['name'] ?? e['model'] ?? ''}',
    };
    return ('ollama', names.contains(m.model) || names.contains('${m.model}:latest'));
  }
  return (null, null);
}

// --- running a helper -------------------------------------------------------------------

const passedEnv = [
  'PATH',
  'LANG',
  'LC_ALL',
  'LC_MESSAGES',
  'LC_CTYPE',
  'TERM',
  'USER',
  'LOGNAME',
  'TZ',
  'HTTPS_PROXY',
  'HTTP_PROXY',
  'NO_PROXY',
  'ALL_PROXY',
  'https_proxy',
  'http_proxy',
  'no_proxy',
  'all_proxy',
  'SSL_CERT_FILE',
  'SSL_CERT_DIR',
];

Map<String, String> helperEnv(Helper h, Map<String, String> environment, String home) => {
  for (final k in passedEnv)
    if (environment[k] != null) k: environment[k]!,
  'HOME': home,
  for (final k in h.env)
    if ((environment[k] ?? '').isNotEmpty) k: environment[k]!,
};

Future<String?> realBinary(String command, Map<String, String> environment) async {
  final found = whichCommand(command, environment);
  if (found == null) return null;
  String real;
  try {
    real = File(found).resolveSymbolicLinksSync();
  } on FileSystemException {
    return null;
  }
  if (p.basename(real) == 'mise') {
    final out = (await readBoundedText(
      [real, 'which', p.basename(command)],
      maxBytes: 4096,
      timeout: const Duration(seconds: 10),
      environment: environment,
      includeParentEnvironment: false,
    ))?.trim();
    if (out == null || out.isEmpty || !FileSystemEntity.isFileSync(out)) return null;
    return File(out).resolveSymbolicLinksSync();
  }
  return real;
}

Future<List<String>> jailArgv(
  Helper h,
  List<String> argv,
  String work,
  String home,
  Map<String, String> environment,
) async {
  final binary = await realBinary(argv.first, environment);
  if (binary == null) throw AskError('helper not found');
  final bwrap = whichCommand('bwrap', environment);
  if (bwrap == null) throw AskError('bubblewrap (bwrap) is needed for this helper');
  final jail = h.jail!;
  final args = [
    bwrap,
    '--ro-bind',
    '/usr',
    '/usr',
    '--ro-bind',
    '/etc',
    '/etc',
    '--symlink',
    'usr/lib',
    '/lib',
    '--symlink',
    'usr/lib64',
    '/lib64',
    '--symlink',
    'usr/bin',
    '/bin',
    '--symlink',
    'usr/bin',
    '/sbin',
    '--unshare-pid',
    '--proc',
    '/proc',
    '--dev',
    '/dev',
    '--size',
    '$jailTmpfs',
    '--tmpfs',
    '/tmp',
    '--ro-bind-try',
    '/run/systemd/resolve',
    '/run/systemd/resolve',
    '--size',
    '$jailTmpfs',
    '--tmpfs',
    home,
    '--bind',
    work,
    work,
  ];
  if (p.isWithin(home, binary)) {
    final installs = p.join(home, '.local/share/mise/installs');
    var root = p.isWithin(installs, binary) ? installs : p.dirname(binary);
    final private = [
      for (final name in [...jail.fresh, ...jail.keep]) p.join(home, name),
    ];
    if (p.equals(root, home) ||
        p.isWithin(root, home) ||
        private.any(
          (f) => p.equals(root, f) || p.isWithin(f, root) || p.isWithin(root, f),
        )) {
      root = binary;
    }
    args.addAll(['--ro-bind', root, root]);
  }
  for (final name in jail.fresh) {
    args.addAll(['--perms', '0700', '--dir', p.join(home, name)]);
  }
  for (final name in jail.keep) {
    final path = p.join(home, name);
    if (FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.file) {
      args.addAll(['--bind', path, path]);
    }
  }
  args.addAll(['--unsetenv', 'DBUS_SESSION_BUS_ADDRESS']);
  args.addAll([
    '--setenv',
    'HOME',
    home,
    '--die-with-parent',
    '--new-session',
    '--chdir',
    work,
    '--',
    binary,
    ...argv.skip(1),
  ]);
  return args;
}

/// Removes the private temporary work directory using Dart + libc `chmod` (no external tools).
Future<void> removeWork(String work) async {
  if (!work.startsWith('/') ||
      FileSystemEntity.typeSync(work, followLinks: false) != FileSystemEntityType.directory) {
    return;
  }
  void unlockTree(Directory dir, int depth) {
    if (depth > 32) return;
    chmodPath(dir.path, 0x1c0);
    try {
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is Directory) {
          unlockTree(entity, depth + 1);
        } else if (entity is File) {
          chmodPath(entity.path, 0x180);
        }
      }
    } on FileSystemException {
      // ignore
    }
  }

  unlockTree(Directory(work), 0);
  try {
    await Directory(work).delete(recursive: true);
  } on FileSystemException {
    // best-effort cleanup
  }
}

Future<int> folderSize(String folder, {int maxEntries = 2000}) async {
  var total = 0, seen = 0;
  final stack = [folder];
  while (stack.isNotEmpty) {
    try {
      await for (final e in Directory(stack.removeLast()).list(followLinks: false)) {
        if (++seen > maxEntries) return workMax + 1;
        if (e is Directory) {
          stack.add(e.path);
        } else if (e is File) {
          try {
            total += (await e.stat()).size;
          } on FileSystemException {
            continue;
          }
        }
      }
    } on FileSystemException {
      continue;
    }
  }
  return total;
}

/// One Ask, from the helper look-up to the answer ([AskRunner.begin] … [AskRunner.end]).
/// [AskRunner.cancel] marks the session that is running; a cancel while nothing runs is
/// forgotten, so it never stops a later Ask.
final class AskSession {
  AskSession._();
  var _cancelled = false;
  bool get cancelled => _cancelled;
}

/// Runs one Ask at a time in a private directory bounded by time, output, and disk.
final class AskRunner {
  AskRunner({
    required this.home,
    required this.environment,
    this.debugLocalLlmPort,
    this.debugPortIsTrusted,
  });

  final String home;
  final Map<String, String> environment;

  /// Tests only: the loopback port a direct local LLM Ask (`llama:` / `ollama:`) connects to
  /// instead of 8080 / 11434, and the check that the port's listener is trusted
  /// ([portIsTrusted] when null).
  final int? debugLocalLlmPort;
  final bool? Function(int port)? debugPortIsTrusted;

  Process? _running;
  Socket? _activeSocket;
  AskSession? _session;
  bool get _cancelled => _session?._cancelled ?? false;
  var _busy = false;
  bool get busy => _busy;

  /// Starts an Ask's session before anything is awaited (e.g. the helper look-up), so a
  /// [cancel] in that time stops this Ask instead of being lost. Throws while another Ask runs.
  /// Always pair with [end].
  AskSession begin() {
    if (_busy) throw AskError('another Ask is running');
    _busy = true;
    return _session = AskSession._();
  }

  /// Ends [session] (nothing when it is not the running one).
  void end(AskSession session) {
    if (!identical(_session, session)) return;
    _session = null;
    _busy = false;
  }

  final owned = <String, (LocalModel, String?)>{};
  Future<void> _unloading = Future.value();

  void cancel() {
    _session?._cancelled = true;
    final proc = _running;
    if (proc != null) _killGroup(proc);
    _activeSocket?.destroy();
    _activeSocket = null;
  }

  static void _killGroup(Process proc) {
    if (_kill(-proc.pid, 9) != 0) proc.kill(ProcessSignal.sigkill);
  }

  Future<String> run(
    String helperId,
    String prompt, {
    Duration timeout = askTimeout,
    bool web = false,
    AskSession? session,
  }) async {
    final own = session == null;
    final current = session ?? begin();
    if (!identical(current, _session)) throw AskError('another Ask is running');
    try {
      if (current.cancelled) throw AskError('cancelled');
      if (helperId.startsWith('llama:') || helperId.startsWith('ollama:') || helperId.startsWith('lmstudio:')) {
        return await _runDirectLocalLlm(helperId, prompt, timeout);
      }
      final helper = helperFor(helperId);
      if (helper == null) throw AskError('unknown helper');
      final local = localModelOf(helperId, home);
      if (helper.id == 'pi' && helperId != 'pi' && local == null) {
        throw AskError('unknown helper');
      }
      final extra = <String>[];
      bool? before;
      if (local != null) {
        await _unloading;
        before = await _portOpen(local.host, local.port) ? (await localState(local)).$2 : false;
        if (before == false) owned.putIfAbsent(localKey(local), () => (local, null));
        try {
          await ensureLocalServer(local);
        } on AskError {
          await _remember(local, before);
          rethrow;
        }
        if (helper.id == 'pi') {
          extra.addAll(['--offline', '--provider', local.provider, '--model', local.model]);
        }
      }
      try {
        return await _runHelper(
          helper,
          extra,
          prompt,
          timeout,
          web: web && helper.web != null,
        );
      } finally {
        if (local != null) await _remember(local, before);
      }
    } finally {
      if (own) end(current);
    }
  }

  Future<void> _remember(LocalModel m, bool? before) async {
    if (before != false) return;
    final (kind, now) = await localState(m);
    final key = localKey(m);
    if (kind != null && now == true) {
      owned[key] = (m, kind);
    } else if (owned[key]?.$2 == null) {
      owned.remove(key);
    }
  }

  Future<List<String>> release({String? keep}) {
    final done = <String>[];
    final job = _unloading.then((_) async {
      if (_busy) return;
      for (final e in owned.entries.toList()) {
        if (e.key == keep) continue;
        final m = e.value.$1;
        final kind = e.value.$2 ?? (await localState(m)).$1;
        final reply = switch (kind) {
          'llama' => await localJson('POST', m.host, m.port, '/models/unload', {'model': m.model}),
          'ollama' => await localJson('POST', m.host, m.port, '/api/generate', {
            'model': m.model,
            'prompt': '',
            'keep_alive': 0,
          }),
          _ => null,
        };
        if (reply != null) {
          owned.remove(e.key);
          done.add(e.key);
        }
      }
    });
    _unloading = job.catchError((_) {});
    return job.then((_) => done, onError: (_) => done);
  }

  Future<void> ensureLocalServer(
    LocalModel m, {
    Duration wait = const Duration(seconds: 60),
  }) async {
    if (await _portOpen(m.host, m.port)) {
      if (portIsTrusted(m.port) != true) {
        throw AskError('port ${m.port} is not your model server');
      }
      return;
    }
    final unit = localUnits[m.port];
    final systemctl = whichCommand('systemctl', environment);
    if (unit == null || systemctl == null) {
      throw AskError('the local model server (${m.provider}) is not running');
    }
    final (code, _) = await runBounded(
      [systemctl, '--user', 'start', '--no-block', unit],
      timeout: const Duration(seconds: 10),
      environment: environment,
      includeParentEnvironment: false,
    );
    if (code == null) throw AskError('could not start $unit');
    final end = DateTime.now().add(wait);
    while (DateTime.now().isBefore(end)) {
      if (_cancelled) throw AskError('cancelled');
      if (await _portOpen(m.host, m.port)) {
        if (portIsTrusted(m.port) != true) {
          throw AskError('port ${m.port} is not your model server');
        }
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    throw AskError('$unit did not answer');
  }

  Future<String> _runHelper(
    Helper helper,
    List<String> extra,
    String prompt,
    Duration timeout, {
    bool web = false,
  }) async {
    final setsid = whichCommand('setsid', environment);
    final prlimit = whichCommand('prlimit', environment);
    if (setsid == null || prlimit == null) {
      throw AskError('setsid and prlimit (util-linux) are needed');
    }
    final binary = await findHelperCommand(helper.argv.first, home, environment);
    if (binary == null) throw AskError('not installed');
    final catalog = helper.catalog;
    final promptInArgv = catalog != null && !catalog.stdin;
    if (promptInArgv && utf8.encode(prompt).length > argvPromptMax) {
      throw AskError('the question is too long for this helper');
    }
    final work = Directory.systemTemp.createTempSync('maprisma-chords-ask-').path;
    chmodPath(work, 0x1c0);
    final answerFile = p.join(work, 'answer.txt');
    Process? process;
    try {
      List<String> argv;
      if (catalog != null) {
        argv = catalogAskArgv(catalog, binary, prompt);
      } else {
        argv = [
          binary,
          ...[for (final a in helper.argv) a == '{answer}' ? answerFile : a].skip(1),
          ...extra,
        ];
        if (web) argv = withWebTools(helper, argv);
        if (helper.jail != null) argv = await jailArgv(helper, argv, work, home, environment);
      }
      final full = [setsid, prlimit, '--fsize=$agentFileMax:$agentFileMax', '--', ...argv];
      if (_cancelled) throw AskError('cancelled');
      process = _running = await Process.start(
        full.first,
        full.sublist(1),
        workingDirectory: work,
        environment: helperEnv(helper, environment, home),
        includeParentEnvironment: false,
      );
      final proc = process;
      if (_cancelled) {
        _killGroup(proc);
        await proc.exitCode;
        throw AskError('cancelled');
      }
      final out = BytesBuilder(copy: false);
      var errTail = <int>[];
      var errBytes = 0;
      var tooLong = false;
      final outDone = proc.stdout
          .listen((chunk) {
            if (out.length + chunk.length > maxAnswerBytes) {
              tooLong = true;
              _killGroup(proc);
            } else {
              out.add(chunk);
            }
          })
          .asFuture<void>()
          .catchError((_) {});
      final errDone = proc.stderr
          .listen((chunk) {
            errBytes += chunk.length;
            if (errBytes > maxAnswerBytes) {
              tooLong = true;
              _killGroup(proc);
              return;
            }
            errTail = [...errTail, ...chunk];
            if (errTail.length > 4096) errTail = errTail.sublist(errTail.length - 4096);
          })
          .asFuture<void>()
          .catchError((_) {});
      proc.stdin.done.ignore();
      try {
        if (!promptInArgv) proc.stdin.add(utf8.encode(prompt));
      } on Object {
        // exit code reports failure
      }
      unawaited(proc.stdin.close().catchError((_) {}));
      int? code;
      unawaited(proc.exitCode.then((c) => code = c));
      final started = DateTime.now();
      while (code == null) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (code != null) break;
        if (_cancelled) {
          _killGroup(proc);
          await proc.exitCode;
          throw AskError('cancelled');
        }
        if (DateTime.now().difference(started) > timeout) {
          _killGroup(proc);
          await proc.exitCode;
          throw AskError('no answer in time');
        }
        if (tooLong ||
            _fileSize(answerFile) > maxAnswerBytes ||
            await folderSize(work) > workMax) {
          _killGroup(proc);
          await proc.exitCode;
          throw AskError('the answer is too long');
        }
      }
      _kill(-proc.pid, 9);
      await outDone.timeout(const Duration(seconds: 2), onTimeout: () {});
      await errDone.timeout(const Duration(seconds: 2), onTimeout: () {});
      if (_cancelled) throw AskError('cancelled');
      if (tooLong || _fileSize(answerFile) > maxAnswerBytes) {
        throw AskError('the answer is too long');
      }
      String text;
      // only a helper that was given {answer} writes its answer there; any other's stdout counts
      final usesAnswerFile = catalog == null && helper.argv.contains('{answer}');
      if (usesAnswerFile &&
          FileSystemEntity.typeSync(answerFile, followLinks: false) !=
              FileSystemEntityType.notFound) {
        final bytes = readRegularBytes(answerFile, maxBytes: maxAnswerBytes, follow: false);
        if (bytes == null) {
          throw AskError('the answer file is not a regular file within the size limit');
        }
        text = utf8.decode(bytes, allowMalformed: true);
      } else {
        text = utf8.decode(out.takeBytes(), allowMalformed: true);
      }
      if (code != 0) {
        // a failing helper often prints its error (auth, rate limit, usage) on stdout: never an answer
        var tail = utf8.decode(errTail, allowMalformed: true).trim();
        if (tail.isEmpty) tail = text.trim();
        // an empty (or half-written) answer file must not hide the error the helper printed
        if (tail.isEmpty) tail = utf8.decode(out.takeBytes(), allowMalformed: true).trim();
        if (tail.length > 400) tail = tail.substring(tail.length - 400);
        throw AskError(tail.isEmpty ? 'exit $code' : 'exit $code: $tail');
      }
      return text;
    } on ProcessException catch (e) {
      throw AskError(e.message);
    } finally {
      final proc = process;
      if (proc != null) _kill(-proc.pid, 9);
      _running = null;
      await removeWork(work);
    }
  }

  /// Sends a single chat-completion request directly to a trusted local llama-server (:8080),
  /// Ollama (:11434) or LM Studio (:1234) instance over loopback HTTP.
  Future<String> _runDirectLocalLlm(String helperId, String prompt, Duration timeout) async {
    final isOllama = helperId.startsWith('ollama:');
    final isLmStudio = helperId.startsWith('lmstudio:');
    final model = helperId.substring(isOllama ? 7 : (isLmStudio ? 9 : 6));
    if (!_name.hasMatch(model)) throw AskError('unknown local model');
    final port = debugLocalLlmPort ?? (isOllama ? 11434 : (isLmStudio ? 1234 : 8080));
    const host = '127.0.0.1';
    if ((debugPortIsTrusted ?? portIsTrusted)(port) != true) {
      throw AskError('the local LLM server on port $port is not running');
    }
    final path = isOllama ? '/api/chat' : '/v1/chat/completions';
    final payload = isOllama
        ? {
            'model': model,
            'stream': false,
            'messages': [
              {'role': 'user', 'content': prompt},
            ],
          }
        : {
            'model': model,
            'stream': false,
            'temperature': 0.2,
            'messages': [
              {'role': 'user', 'content': prompt},
            ],
          };
    final data = utf8.encode(jsonEncode(payload));
    final head =
        'POST $path HTTP/1.0\r\nHost: $host\r\nAccept: application/json\r\n'
        'Content-Type: application/json\r\nContent-Length: ${data.length}\r\n'
        'Connection: close\r\n\r\n';
    final reply = BytesBuilder(copy: false);
    Socket? socket;
    try {
      socket = _activeSocket = await Socket.connect(host, port, timeout: const Duration(seconds: 5));
      if (_cancelled) {
        socket.destroy();
        throw AskError('cancelled');
      }
      socket.add([...utf8.encode(head), ...data]);
      await () async {
        await for (final chunk in socket!) {
          if (_cancelled) throw AskError('cancelled');
          reply.add(chunk);
          if (reply.length > maxAnswerBytes * 2) throw AskError('the answer is too long');
        }
      }().timeout(timeout, onTimeout: () => throw AskError('no answer in time'));
    } on AskError {
      rethrow;
    } on Object catch (e) {
      if (_cancelled) throw AskError('cancelled');
      throw AskError('local LLM request failed: $e');
    } finally {
      socket?.destroy();
      _activeSocket = null;
    }
    // cancel() destroys the socket: the read loop then just ends (no error), so the partial
    // reply must not be parsed as an answer or reported as an invalid reply
    if (_cancelled) throw AskError('cancelled');
    final bytes = reply.takeBytes();
    var split = -1;
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10) {
        split = i;
        break;
      }
    }
    if (split < 0) throw AskError('invalid reply from local LLM');
    final lines = latin1.decode(bytes.sublist(0, split)).split('\r\n');
    final status = lines.first.split(' ');
    final code = status.length >= 2 ? int.tryParse(status[1]) : null;
    if (code == null || code >= 300) throw AskError('local LLM returned HTTP ${code ?? "error"}');
    var body = bytes.sublist(split + 4);
    if (lines.skip(1).any((l) => l.toLowerCase().startsWith('transfer-encoding:') && l.toLowerCase().contains('chunked'))) {
      final un = unchunk(body);
      if (un == null) throw AskError('invalid chunked reply from local LLM');
      body = un;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body, allowMalformed: true));
    } on FormatException {
      throw AskError('invalid JSON reply from local LLM');
    }
    if (decoded is! Map) throw AskError('invalid JSON reply from local LLM');
    String? content;
    if (isOllama) {
      final msg = decoded['message'];
      if (msg is Map && msg['content'] is String) content = msg['content'] as String;
    } else {
      final choices = decoded['choices'];
      if (choices is List && choices.isNotEmpty && choices.first is Map) {
        final msg = (choices.first as Map)['message'];
        if (msg is Map && msg['content'] is String) content = msg['content'] as String;
      }
    }
    if (content == null || content.trim().isEmpty) throw AskError('empty reply from local LLM');
    return content;
  }

  static int _fileSize(String path) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return 0;
    if (type != FileSystemEntityType.file) return maxAnswerBytes + 1;
    try {
      return File(path).lengthSync();
    } on FileSystemException {
      return maxAnswerBytes + 1;
    }
  }
}
