// What the window uses from the outside: paths, settings, the library, the engine, the AI
// helper and the desktop's look. Tests build it with a temporary HOME and fakes.
import 'dart:io';

import 'package:path/path.dart' as p;

import 'core_bridge.dart';
import 'open_uri.dart';
import 'settings_store.dart';

class ChordsServices {
  ChordsServices({
    required this.settings,
    required this.library,
    required this.engineFactory,
    required this.ai,
    required this.readLook,
    required this.exportDir,
    this.openUri = openUriWithPortal,
    this.environment = const {},
  });

  /// Opens a link in the browser (the desktop portal; tests: a fake).
  final UriOpener openUri;

  final SettingsStore settings;
  final SongLibrary library;

  /// A new engine (started on first use; one per window).
  final EngineBackend Function() engineFactory;

  /// Ask AI through the shared helper (Maprisma Settings › AI).
  final ChordsAi ai;
  final Future<Map<String, dynamic>> Function() readLook;

  /// Where Export puts the PDF and the .cho: ~/Documents/Maprisma Guitar Chords.
  final String exportDir;
  final Map<String, String> environment;

  factory ChordsServices.start({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    final settings = SettingsStore(SettingsStore.defaultFile(env));
    return ChordsServices(
      settings: settings,
      library: SongLibrary(ChordsPaths.fromEnvironment(env).libraryDir),
      engineFactory: () => EngineClient(executable: findEngine(env) ?? 'maprisma-chords-engine'),
      ai: ChordsAi(environment: env, helperOverride: () => settings.read()['ai_helper'] as String?),
      readLook: () => readDesktopLook(desktop: detectDesktop(env, 'MAPRISMA_CHORDS_DESKTOP')),
      exportDir: defaultExportDir(env),
      environment: env,
    );
  }

  /// The engine next to the window's program (bundle/bin, as tools/install-local puts it),
  /// else on PATH.
  static String? findEngine(Map<String, String> env) {
    final here = p.join(p.dirname(Platform.resolvedExecutable), 'bin', 'maprisma-chords-engine');
    if (File(here).existsSync()) return here;
    for (final dir in (env['PATH'] ?? '').split(':')) {
      if (dir.isEmpty) continue;
      final f = p.join(dir, 'maprisma-chords-engine');
      if (File(f).existsSync()) return f;
    }
    return null;
  }

  /// XDG_DOCUMENTS_DIR from user-dirs.dirs, else ~/Documents; plus "Maprisma Guitar Chords".
  static String defaultExportDir(Map<String, String> env) {
    final home = userHome(env);
    var docs = p.join(home, 'Documents');
    try {
      final f = File(p.join(xdgConfigHome(env), 'user-dirs.dirs'));
      if (f.existsSync()) {
        final m = RegExp(r'^XDG_DOCUMENTS_DIR="(.*)"$', multiLine: true).firstMatch(f.readAsStringSync());
        if (m != null) {
          final v = m[1]!.replaceAll(r'$HOME', home);
          if (p.isAbsolute(v) && v != home) docs = v;
        }
      }
    } on Object {
      // ~/Documents
    }
    return p.join(docs, 'Maprisma Guitar Chords');
  }
}
