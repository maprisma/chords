// What the window uses from the outside: paths, settings, the library, the engine, the AI
// helper and the desktop's look. Tests build it with a temporary HOME and fakes.
import 'dart:io';

import 'package:maprisma_core_kit/desktop.dart';
import 'package:maprisma_core_kit/files.dart';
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
  final Library library;

  /// A new engine (started on first use; one per window).
  final ChordsEngine Function() engineFactory;
  final AiAsker ai;
  final Future<Map<String, dynamic>> Function() readLook;

  /// Where Export puts the PDF and the .cho: ~/Documents/Maprisma Chords.
  final String exportDir;
  final Map<String, String> environment;

  factory ChordsServices.start({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    return ChordsServices(
      settings: SettingsStore(SettingsStore.defaultFile(env)),
      library: Library(Library.defaultRoot(env)),
      engineFactory: () => EngineClient(),
      ai: SharedAi(environment: env),
      readLook: () => readDesktopLook(desktop: detectDesktop(env, 'MAPRISMA_CHORDS_DESKTOP')),
      exportDir: defaultExportDir(env),
      environment: env,
    );
  }

  /// XDG_DOCUMENTS_DIR from user-dirs.dirs, else ~/Documents; plus "Maprisma Chords".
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
    return p.join(docs, 'Maprisma Chords');
  }
}
