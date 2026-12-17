// What the window uses from the outside: paths, settings, the library, the engine, the AI
// helper and the desktop's look. Tests build it with a temporary HOME and fakes.
import 'dart:io';

import 'package:path/path.dart' as p;

import 'core_bridge.dart';
import 'desktop_dbus.dart';
import 'open_uri.dart';
import 'settings_store.dart';

class ChordsServices {
  ChordsServices({
    required this.settings,
    required this.library,
    RhythmLibrary? rhythms,
    required this.engineFactory,
    required this.ai,
    required this.readLook,
    required this.exportDir,
    this.openUri = openUriWithPortal,
    this.chooseFile = chooseFileWithPortal,
    this.notify = notifyWithDbus,
    this.environment = const {},
  }) : rhythms = rhythms ?? RhythmLibrary(p.join(p.dirname(library.rootDir), 'rhythms'));

  /// "Open audio file…": the desktop portal's file chooser (tests: a fake).
  final FileChooser chooseFile;

  /// A desktop notification when an import ends while the window is hidden (tests: a fake).
  final DesktopNotifier notify;

  /// Opens a link in the browser (the desktop portal; tests: a fake).
  final UriOpener openUri;

  final SettingsStore settings;
  final SongLibrary library;
  final RhythmLibrary rhythms;

  /// A new engine (started on first use; one per window).
  final EngineBackend Function() engineFactory;

  /// Ask AI through the shared helper (Maprisma Settings › AI).
  final ChordsAi ai;
  final Future<Map<String, dynamic>> Function() readLook;

  /// Where Export puts the PDF and the .cho: ~/Documents/Maprisma Chords.
  final String exportDir;
  final Map<String, String> environment;

  factory ChordsServices.start({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    final paths = ChordsPaths.fromEnvironment(env);
    final settings = SettingsStore(SettingsStore.defaultFile(env));
    return ChordsServices(
      settings: settings,
      library: SongLibrary(paths.libraryDir),
      rhythms: RhythmLibrary(paths.rhythmsDir),
      engineFactory: () => EngineClient(executable: findEngine(env) ?? 'maprisma-chords-engine'),
      // the last guard of the Ask AI rule: off (or automatic with no helper ready) sends nothing
      ai: ChordsAi(environment: env, helperOverride: () => settings.read()['ai_helper'] as String?, aiEnabled: () => settings.read()['ai_enabled']),
      readLook: () => readDesktopLook(desktop: detectDesktop(env, 'MAPRISMA_CHORDS_DESKTOP')),
      exportDir: defaultExportDir(env),
      environment: env,
    );
  }

  /// The engine next to the window's program (bundle/bin, as tools/install-local puts it),
  /// else on PATH.
  static String? findEngine(Map<String, String> env) {
    final exeName = Platform.isWindows ? 'maprisma-chords-engine.exe' : 'maprisma-chords-engine';
    final here = p.join(p.dirname(Platform.resolvedExecutable), 'bin', exeName);
    if (File(here).existsSync()) return here;
    final sep = Platform.isWindows ? ';' : ':';
    for (final dir in (env['PATH'] ?? '').split(sep)) {
      if (dir.isEmpty) continue;
      final f = p.join(dir, exeName);
      if (File(f).existsSync()) return f;
    }
    return null;
  }

  /// XDG_DOCUMENTS_DIR from user-dirs.dirs, else ~/Documents; plus "Maprisma Chords".
  static String defaultExportDir(Map<String, String> env) {
    final home = userHome(env);
    var docs = p.join(home, 'Documents');
    try {
      // bounded, never through a symlink, never waiting on a FIFO ('' when missing or refused)
      final text = readRegularNoFollow(p.join(xdgConfigHome(env), 'user-dirs.dirs'), maxBytes: 64 * 1024);
      if (text.isNotEmpty) {
        final m = RegExp(r'^XDG_DOCUMENTS_DIR="(.*)"$', multiLine: true).firstMatch(text);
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
