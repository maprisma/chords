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

import 'ai_settings.dart' show automaticOrder, isLocalHelperId, isOllamaHelperId, modelServerPort;

export 'ai_settings.dart' show isLocalHelperId, isOllamaHelperId;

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
/// Ask AI then stops: it never switches to another helper by itself (a model server that is down
/// must not hand the question to a signed-in cloud agent).
final class HelperUnavailable extends AskError {
  HelperUnavailable(this.helper) : super('$helper is not available');

  /// The chosen helper's name.
  final String helper;
}

/// An `ollama:<model>` that Ollama does not show to run on this PC (a cloud model the local daemon
/// forwards online, or an answer that does not say): nothing is sent. Shown like
/// [HelperUnavailable], and the window checks the helpers again (the model is then listed as not
/// ready). A best-effort filter only, never a promise of where a question goes ([ollamaNote]).
final class HelperNotLocal extends HelperUnavailable {
  HelperNotLocal(super.helper);
}

/// The helper Ask AI would use now is not the one the window showed (Automatic, and the helpers
/// changed since the window last checked, e.g. an agent signed in while a model server was shown).
/// Nothing is sent: the window checks again, the user asks again.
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
  for (final h in helpers) {
    if (h.id == id) return h;
  }
  return null;
}

// --- model servers --------------------------------------------------------------------
//
// Chords talks to three model servers itself over loopback HTTP (`llama:` / `ollama:` /
// `lmstudio:` ids). None is promised to keep a question on this computer (a proxy on the port can
// pass it on; Ollama can forward to a cloud model): the window names each one with its address
// and a forwarding warning before every send. AI agents (Claude Code, Codex, pi, Hermes and every
// other CLI) run as they are set up; pi and Hermes show their default model in their label only.

// The one address every model server is reached at (1.7.13, #16741 review of the shared plugin
// library): discovery, the address the send notice names and every request all mean
// 127.0.0.1:<port>, over IPv4 only. No 'localhost' or [::1]: a separate IPv6 listener on the same
// port would be a recipient the user was not shown.
const localHost = '127.0.0.1';
const localHosts = {localHost};
final _name = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,127}$');
final _notChat = RegExp(
  r'tts|whisper|embed|rerank|tokenizer|mmproj|clip|vae|diffusion|flux|sdxl|stable-?diffusion|speech|asr|vision-encoder',
  caseSensitive: false,
);

// --- Ollama cloud models ----------------------------------------------------------------
// Ollama's daemon on 127.0.0.1:11434 also runs cloud models ("gpt-oss:120b-cloud",
// "glm-4.6:cloud", or a model made FROM one): the question then leaves this PC through the local
// daemon. Ollama marks them with remote_model / remote_host in /api/tags and /api/show. Best
// effort only (a model can change between such a check and the chat request, which only names the
// model): Chords does not ask a model that /api/show does not describe as one on this PC (listed
// as not ready, never sent). No promise rests on it.

const ollamaCloudNote = 'Ollama runs this model in the cloud: Chords does not use it.';

/// The note of every usable Ollama model: where it is, and that it may pass a question on.
const ollamaNote = 'Ollama at 127.0.0.1:11434; it may pass a question on to a cloud model.';
final _cloudName = RegExp(r'(?:^|[-_.:/@])cloud(?:[-_.:/@]|$)', caseSensitive: false);

/// An Ollama model name that is a cloud one by its name ("…-cloud", ":cloud" …).
bool ollamaCloudName(String model) => _cloudName.hasMatch(model);

/// An Ollama model entry that names a remote model or host (remote_model, remote_host …).
bool ollamaRemoteEntry(Object? entry) =>
    entry is Map &&
    entry.entries.any(
      (e) =>
          '${e.key}'.toLowerCase().startsWith('remote') &&
          e.value != null &&
          e.value != '' &&
          !(e.value is Map && (e.value as Map).isEmpty) &&
          !(e.value is List && (e.value as List).isEmpty),
    );

/// True only when [show] (Ollama's decoded `/api/show` answer for exactly [model]; null for an
/// error or a status >= 300) describes a model on this PC: not a cloud name, its `details`, and no
/// remote_model / remote_host. Anything else is false (fail closed).
bool ollamaShowIsLocal(String model, Object? show) {
  if (model.trim().isEmpty || ollamaCloudName(model)) return false;
  if (show is! Map || show['details'] is! Map) return false;
  return !ollamaRemoteEntry(show) && !ollamaRemoteEntry(show['details']);
}

/// pi's default model (`~/.pi/agent/settings.json`), for its label only.
String? piDefaultModel(String home) {
  final bytes = readRegularBytes(p.join(home, '.pi/agent/settings.json'), maxBytes: 1024 * 1024, follow: false);
  if (bytes == null) return null;
  try {
    final data = jsonDecode(utf8.decode(bytes, allowMalformed: true));
    final model = data is Map ? data['defaultModel'] : null;
    return model is String && _name.hasMatch(model) ? model : null;
  } on FormatException {
    return null;
  }
}

/// Hermes' default model (`model: default:` in `~/.hermes/config.yaml`), for its label only.
String? hermesDefaultModel(String home) {
  final bytes = readRegularBytes(p.join(home, '.hermes/config.yaml'), maxBytes: 1024 * 1024, follow: false);
  if (bytes == null) return null;
  var inModel = false;
  for (final raw in utf8.decode(bytes, allowMalformed: true).split('\n')) {
    final line = raw.replaceAll('\t', '        ');
    final m = RegExp(r'^(\s*)([A-Za-z0-9_.-]+):\s*(.*?)\s*$').firstMatch(line);
    if (m == null || line.trimLeft().startsWith('#')) continue;
    if (m[1]!.isEmpty) {
      inModel = m[2] == 'model';
      continue;
    }
    if (!inModel || m[2] != 'default') continue;
    var value = m[3]!;
    if (value.startsWith('"') || value.startsWith("'")) {
      final close = value.indexOf(value[0], 1);
      value = close > 0 ? value.substring(1, close) : value.substring(1);
    } else {
      final hash = value.indexOf(' #');
      if (hash >= 0) value = value.substring(0, hash).trimRight();
    }
    return _name.hasMatch(value) ? value : null;
  }
  return null;
}

/// The helper state of the Ollama model [id] from its `/api/tags` entry [item]: `local` false
/// (its own tier), kind "ollama", [ollamaNote]; a cloud model (by its name or a remote_* field)
/// is kind "cloud", never ready, with [ollamaCloudNote].
Map<String, dynamic> ollamaHelperState(String id, Map item) {
  // a cloud model through the local daemon: listed, never ready, never "on this PC"
  final cloud = ollamaCloudName(id) || ollamaRemoteEntry(item) || ollamaRemoteEntry(item['details']);
  return {
    'id': 'ollama:$id',
    'name': 'Ollama · $id',
    'installed': true,
    'signed_in': !cloud,
    'local': false,
    'kind': cloud ? 'cloud' : 'ollama',
    'login': '',
    'note': cloud ? ollamaCloudNote : ollamaNote,
    'verified': true,
  };
}

/// The helpers of llama-server's `/v1/models` [data] (`llama:<id>`): only models it can load
/// ([localServerModelLoadable]; a llama.cpp router also lists `models.ini` presets without a GGUF
/// file). When it lists models but none can be loaded, one not-ready row instead
/// (`no_models: true`, `models_dir`: its models folder with `~` for home, or empty when unknown)
/// so the window says "llama.cpp is running — no models in … yet." and Automatic skips it.
/// Nothing is downloaded.
List<Map<String, dynamic>> llamaServerHelpers(Object? data, {Map<String, String>? environment, String? configHome}) {
  if (data is! List) return const [];
  final state = localServerModelsState(data);
  if (state == LocalServerModels.notLoadable) {
    final env = environment ?? Platform.environment;
    final dir = llamaModelsDir(configHome: configHome, env: env);
    return [
      {
        'id': 'llama:',
        'name': 'llama.cpp',
        'installed': true,
        'signed_in': false,
        'local': true,
        'login': '',
        'note': 'llama-server at 127.0.0.1:8080 has no models yet.',
        'verified': true,
        'no_models': true,
        'models_dir': dir == null ? '' : _homeShort(dir, env['HOME'] ?? ''),
      },
    ];
  }
  final out = <Map<String, dynamic>>[];
  final seen = <String>{};
  for (final item in loadableLocalServerModels(data)) {
    final id = '${item['id'] ?? ''}'.trim();
    if (id.isEmpty || !_name.hasMatch(id) || _notChat.hasMatch(id)) continue;
    if (!seen.add(id)) continue;
    out.add({
      'id': 'llama:$id',
      'name': 'llama.cpp · $id',
      'installed': true,
      'signed_in': true,
      'local': true,
      'login': '',
      'note': 'llama-server at 127.0.0.1:8080.',
      'verified': true,
    });
  }
  return out;
}

String _homeShort(String path, String home) {
  if (home.isEmpty || home == '/') return path;
  return path == home || path.startsWith('$home/') ? '~${path.substring(home.length)}' : path;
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
  final piModel = await has('pi') ? piDefaultModel(home) : null;
  final hermesModel = await has('hermes') ? hermesDefaultModel(home) : null;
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
    // an agent is never local, whatever model it is set up with (the model is in its label only)
    final name = h.id == 'pi' && piModel != null
        ? 'pi · $piModel'
        : (h.id == 'hermes' && hermesModel != null ? 'Hermes · $hermesModel' : h.name);
    out.add({
      'id': h.id,
      'name': name,
      'installed': installed,
      'signed_in': installed && signedIn,
      'local': false,
      'login': h.login,
      'note': h.jail != null && !jail && found[h.argv.first] != null
          ? 'Needs bubblewrap (bwrap) to run jailed.'
          : h.note,
      'verified': h.verified,
    });
  }
  final seenLocal = <String>{};

  // Direct model servers (llama-server on :8080, Ollama on :11434, LM Studio on :1234) when trusted
  // & running; listed in Automatic's order at the end ([automaticOrder]: Ollama after LM Studio).
  if (portIsTrusted(8080) == true) {
    final res = await localJson('GET', '127.0.0.1', 8080, '/v1/models');
    out.addAll(llamaServerHelpers(res is Map ? res['data'] : null, environment: environment));
  }
  if (portIsTrusted(11434) == true) {
    final res = await localJson('GET', '127.0.0.1', 11434, '/api/tags');
    final models = res is Map ? res['models'] : null;
    if (models is List) {
      for (final item in models.whereType<Map>()) {
        final id = '${item['name'] ?? item['model'] ?? ''}'.trim();
        if (id.isEmpty || !_name.hasMatch(id) || _notChat.hasMatch(id)) continue;
        if (!seenLocal.add('11434|$id')) continue;
        out.add(ollamaHelperState(id, item));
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
          'note': 'LM Studio at 127.0.0.1:1234.',
          'verified': true,
        });
      }
    }
  }

  return automaticOrder(out);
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

Future<Object?> localJson(
  String method,
  String host,
  int port,
  String path, [
  Object? body,
  bool? Function(int port)? trusted,
]) async {
  if (!localHosts.contains(host) || port <= 0 || port >= 65536) return null;
  if ((trusted ?? portIsTrusted)(port) != true) return null;
  final data = body == null ? const <int>[] : utf8.encode(jsonEncode(body));
  final head =
      '$method $path HTTP/1.0\r\nHost: $host\r\nAccept: application/json\r\n'
      '${body == null ? '' : 'Content-Type: application/json\r\nContent-Length: ${data.length}\r\n'}'
      'Connection: close\r\n\r\n';
  final reply = BytesBuilder(copy: false);
  Socket? socket;
  try {
    final work = () async {
      socket = await Socket.connect(InternetAddress.loopbackIPv4, port, timeout: const Duration(seconds: 3));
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
    try {
      return File(out).resolveSymbolicLinksSync();
    } on FileSystemException {
      return null; // gone or a broken link since the check: no binary, as for [whichCommand]
    }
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

  /// Tests only: the loopback port a direct model-server Ask (`llama:` / `ollama:` / `lmstudio:`)
  /// connects to instead of 8080 / 11434 / 1234, and the check that the port's listener is trusted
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
      // the model servers Chords asks itself over loopback: llama-server, LM Studio and Ollama
      if (isLocalHelperId(helperId) || isOllamaHelperId(helperId)) {
        return await _runDirectLocalLlm(helperId, prompt, timeout);
      }
      final helper = helperFor(helperId);
      if (helper == null) throw AskError('unknown helper');
      // an agent runs as it is set up (its own model and provider); Chords starts no service
      // (no model server either: Ollama, llama-server or LM Studio that is down is an error)
      return await _runHelper(helper, const [], prompt, timeout, web: web && helper.web != null);
    } finally {
      if (own) end(current);
    }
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
    // a catalog helper reads its prompt from stdin only (never argv, which /proc shows to others)
    final catalog = helper.catalog;
    final work = Directory.systemTemp.createTempSync('maprisma-chords-ask-').path;
    chmodPath(work, 0x1c0);
    final answerFile = p.join(work, 'answer.txt');
    Process? process;
    try {
      List<String> argv;
      if (catalog != null) {
        try {
          argv = catalogAskArgv(catalog, binary);
        } on ArgumentError {
          throw AskError('this helper cannot read the question from stdin');
        }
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
        proc.stdin.add(catalog != null ? catalogAskStdin(prompt, helper: catalog) : utf8.encode(prompt));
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
      if (catalog != null) {
        // agy answers in stream-json: only its final result event's response is the answer
        try {
          text = catalogAskAnswer(catalog, text);
        } on StateError catch (e) {
          throw AskError(e.message);
        } on FormatException {
          throw AskError('no answer');
        }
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

  /// Sends a single chat-completion request directly to a trusted llama-server (:8080), Ollama
  /// (:11434) or LM Studio (:1234) instance over loopback HTTP. Exactly one request per question:
  /// any failure (also a 503 "still loading") is an [AskError], never a second or weaker send.
  /// A server that is down is an error too; Chords never starts one (e.g. ollama.service).
  Future<String> _runDirectLocalLlm(String helperId, String prompt, Duration timeout) async {
    final isOllama = isOllamaHelperId(helperId);
    final isLmStudio = helperId.startsWith('lmstudio:');
    final model = helperId.substring(isOllama ? 7 : (isLmStudio ? 9 : 6));
    // the server's own name in every error (no "local" wording: nothing here is promised local)
    final server = isOllama ? 'Ollama' : (isLmStudio ? 'LM Studio' : 'llama-server');
    if (!_name.hasMatch(model)) throw AskError('unknown $server model');
    final port = debugLocalLlmPort ?? modelServerPort(helperId)!;
    const host = localHost;
    final trusted = (debugPortIsTrusted ?? portIsTrusted)(port);
    if (trusted == false) throw AskError('port $port is not your model server');
    if (trusted != true) throw AskError('$server is not running');
    if (isOllama) {
      // right before sending, best effort: Ollama must show exactly this model to run on this PC
      // (a cloud model through the local daemon, an error or an odd answer: nothing is sent). Not
      // a "stays local" promise: Ollama is never shown as local ([ollamaNote]).
      final show = await localJson('POST', host, port, '/api/show', {'model': model}, debugPortIsTrusted);
      if (_cancelled) throw AskError('cancelled');
      if (!ollamaShowIsLocal(model, show)) throw HelperNotLocal('Ollama · $model');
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
      socket = _activeSocket = await Socket.connect(InternetAddress.loopbackIPv4, port, timeout: const Duration(seconds: 5));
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
      throw AskError('$server request failed: $e');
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
    if (split < 0) throw AskError('invalid reply from $server');
    final lines = latin1.decode(bytes.sublist(0, split)).split('\r\n');
    final status = lines.first.split(' ');
    final code = status.length >= 2 ? int.tryParse(status[1]) : null;
    if (code == null || code >= 300) throw AskError('$server returned HTTP ${code ?? "error"}');
    var body = bytes.sublist(split + 4);
    if (lines.skip(1).any((l) => l.toLowerCase().startsWith('transfer-encoding:') && l.toLowerCase().contains('chunked'))) {
      final un = unchunk(body);
      if (un == null) throw AskError('invalid chunked reply from $server');
      body = un;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body, allowMalformed: true));
    } on FormatException {
      throw AskError('invalid JSON reply from $server');
    }
    if (decoded is! Map) throw AskError('invalid JSON reply from $server');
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
    if (content == null || content.trim().isEmpty) throw AskError('empty reply from $server');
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
