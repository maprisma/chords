/// Ask AI's generic runner & helper discovery for Maprisma Chords, backed by `maprisma_core_kit`.
library;

import 'dart:io';

import 'package:maprisma_core_kit/ai.dart' as kit;
import 'package:path/path.dart' as p;

export 'package:maprisma_core_kit/ai.dart'
    show
        AskError,
        AskSession,
        Helper,
        HelperChanged,
        HelperNotLocal,
        HelperUnavailable,
        askTimeout,
        canSearchWeb,
        catalogEnv,
        codexOff,
        folderSize,
        helperEnv,
        hermesDefaultModel,
        jailArgv,
        llamaServerHelpers,
        localHost,
        maxAnswerBytes,
        ollamaCloudName,
        ollamaRemoteEntry,
        ollamaShowIsLocal,
        piDefaultModel,
        portIsTrusted,
        realBinary,
        removeWork,
        unchunk,
        withWebTools;

/// Chords talks to model servers strictly over IPv4 loopback (`127.0.0.1`).
const localHosts = {kit.localHost};

const ollamaCloudNote = 'Ollama runs this model in the cloud: Chords does not use it.';
const ollamaNote = 'Ollama at 127.0.0.1:11434; it may pass a question on to a cloud model.';

List<kit.Helper> get helpers => kit.askHelpers(appName: 'Maprisma Chords');

List<kit.Helper> helpersFrom(kit.HelpersCatalog catalog) =>
    kit.askHelpersFrom(catalog, appName: 'Maprisma Chords');

kit.Helper? helperFor(String id) => kit.askHelperFor(id, helpers: helpers);

Map<String, dynamic> ollamaHelperState(String id, Map item) =>
    kit.ollamaHelperState(id, item, appName: 'Chords');

Future<Object?> localJson(
  String method,
  String host,
  int port,
  String path, [
  Object? body,
  bool? Function(int port)? trustPort,
]) => kit.localJson(method, host, port, path, body, const Duration(seconds: 3), trustPort, 1024 * 1024, localHosts);

Future<List<Map<String, dynamic>>> helperStates(String home, Map<String, String> environment) async {
  final states = await kit.discoverAskHelpers(
    home: home,
    environment: environment,
    appName: 'Chords',
    includeDirectLocalServers: true,
    includePiLocalModels: false,
    filterOllamaCloud: true,
  );
  // Chords marks llama-server / LM Studio rows `local: true` (tier 0) and only counts pi/Hermes
  // signed in by credentials/API keys (never by a loopback model server).
  final allHelpers = helpers;
  return [
    for (final s in states)
      () {
        final id = '${s['id'] ?? ''}';
        if (kit.isLocalServerHelperId(id)) return {...s, 'local': true};
        if (id == 'pi' || id == 'hermes') {
          final h = kit.askHelperFor(id, helpers: allHelpers);
          final hasAuth =
              h != null &&
              (h.env.any((e) => (environment[e] ?? '').isNotEmpty) ||
                  h.files.any(
                    (f) => FileSystemEntity.typeSync(p.join(home, f), followLinks: false) != FileSystemEntityType.notFound,
                  ));
          return {...s, 'signed_in': s['installed'] == true && hasAuth};
        }
        return s;
      }(),
  ];
}

const _chordsLocalServers = <kit.DirectLocalServer>[
  (
    idPrefix: 'llama',
    label: 'llama-server',
    port: 8080,
    listPath: '/v1/models',
    chatPath: '/v1/chat/completions',
    isOllama: false,
  ),
  (
    idPrefix: 'lmstudio',
    label: 'LM Studio',
    port: 1234,
    listPath: '/v1/models',
    chatPath: '/v1/chat/completions',
    isOllama: false,
  ),
  (
    idPrefix: 'ollama',
    label: 'Ollama',
    port: 11434,
    listPath: '/api/tags',
    chatPath: '/api/chat',
    isOllama: true,
  ),
];

/// Chords' [kit.AskRunner] rejecting Ollama cloud models and supporting `debugPortIsTrusted`.
final class AskRunner extends kit.AskRunner {
  AskRunner({
    required super.home,
    required super.environment,
    super.debugLocalLlmPort,
    bool? Function(int port)? debugPortIsTrusted,
  }) : super(
         tempPrefix: 'maprisma-chords-ask-',
         appName: 'Chords',
         localServers: _chordsLocalServers,
         rejectOllamaCloud: true,
         trustPort: debugPortIsTrusted,
       );
}
