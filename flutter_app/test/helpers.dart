import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/app.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/services.dart';
import 'package:maprisma_chords/settings_store.dart';
import 'package:maprisma_ui/voice.dart';

import 'test_engine.dart';

export 'test_engine.dart';

/// A dark palette like a Maprisma Theme scheme (the layout skill's test look).
const darkLook = {
  'desktop': 'hyprland',
  'colors': {'background': '#231a13', 'accent': '#e78a4e', 'foreground': '#e8d5b7', 'muted': '#928374', 'selection': '#3c3836', 'red': '#ea6962', 'yellow': '#d8a657', 'green': '#a9b665', 'orange': '#e78a4e'},
  'rounding': 10,
  'is_dark': true,
};

/// A light KDE-like palette.
const lightLook = {
  'desktop': 'kde',
  'colors': {'background': '#eff0f1', 'accent': '#3daee9', 'foreground': '#232627', 'muted': '#707d8a', 'selection': '#d6ecf8', 'red': '#da4453', 'yellow': '#f67400', 'green': '#27ae60'},
  'rounding': 8,
  'is_dark': false,
};

const sheetText = '''{title: Easy Song}
{artist: Test Band}
{key: G}
{start_of_verse}
[G]Hello my [Em]friend, [C]how are [D]you
[G]This is a [C]test
{end_of_verse}
{start_of_chorus}
[C]La la [G]la
{end_of_chorus}
''';

class ChordsTest {
  ChordsTest(this.services, this.dir, this.engine, this.ai, this.opened, this.chosen, this.notified);

  /// What the file chooser answers next (null: cancelled); the titles it was opened with.
  final FakeChooser chosen;

  /// Desktop notifications sent (summary, body).
  final List<(String, String)> notified;

  /// Links opened in the browser (the portal call, faked).
  final List<String> opened;
  final ChordsServices services;
  final Directory dir;
  final TestEngine engine;
  final FakeAnswers ai;
  SongLibrary get library => services.library;
  ChordsAppState state(WidgetTester tester) => tester.state<ChordsAppState>(find.byType(ChordsApp));
}

/// The portal's file chooser, faked: [next] is the answer, [asked] the titles.
class FakeChooser {
  String? next;
  final asked = <String>[];
  List<({String name, List<String> patterns})> lastFilters = const [];
  Future<String?> call({required String title, required List<({String name, List<String> patterns})> filters, String? folder, String? acceptLabel}) async {
    asked.add(title);
    lastFilters = filters;
    return next;
  }
}

/// Services on a temporary HOME (never the real session): the fake engine, a fake AI.
ChordsTest testServices({Map<String, Object?> settings = const {}, TestEngine? engine, FakeAnswers? ai}) {
  // the mic button asks maprisma-voice: nothing there in tests
  VoiceInput.environment = {'HOME': '/nonexistent', 'PATH': '/nonexistent'};
  VoiceInput.forget();
  final dir = Directory.systemTemp.createTempSync('chords-widget-');
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  final env = {'HOME': dir.path, 'XDG_CONFIG_HOME': '${dir.path}/.config', 'XDG_DATA_HOME': '${dir.path}/.local/share'};
  final store = SettingsStore(SettingsStore.defaultFile(env));
  for (final e in settings.entries) {
    store.set(e.key, e.value);
  }
  final fake = engine ?? TestEngine();
  final fakeAi = ai ?? FakeAnswers(const []);
  final opened = <String>[];
  final chooser = FakeChooser();
  final notified = <(String, String)>[];
  final services = ChordsServices(
    settings: store,
    library: SongLibrary(ChordsPaths.fromEnvironment(env).libraryDir),
    engineFactory: () => fake,
    ai: fakeAi.ai(env, helperOverride: () => store.read()['ai_helper'] as String?),
    readLook: () async => darkLook,
    exportDir: '${dir.path}/Documents/Maprisma Chords',
    openUri: (u) async {
      opened.add(u);
      return true;
    },
    chooseFile: chooser.call,
    notify: (summary, body) async {
      notified.add((summary, body));
      return true;
    },
    environment: env,
  );
  return ChordsTest(services, dir, fake, fakeAi, opened, chooser, notified);
}

/// The window at 1280 × 860 on a temporary HOME.
Future<ChordsTest> openWindow(WidgetTester tester, {Map<String, Object?> settings = const {}, TestEngine? engine, FakeAnswers? ai, Map<String, dynamic> look = darkLook, void Function(ChordsTest w)? before, Size size = const Size(1280, 860)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final w = testServices(settings: settings, engine: engine, ai: ai);
  before?.call(w);
  await tester.pumpWidget(ChordsApp(key: UniqueKey(), services: w.services, look: look, relook: null, screenshots: '${w.dir.path}/shots'));
  await tester.pump();
  addTearDown(() => configureLanguage('en'));
  return w;
}

/// A pasted song in the library (no audio).
String addSheet(ChordsTest w, {String text = sheetText}) {
  final song = ChordPro.parse(text);
  return w.library.add(title: song.title, artist: song.artist, source: SongSource(kind: SourceKind.paste), song: song).id;
}

/// An imported audio song: a kept fake audio file and the test engine's analysis.
String addAudioSong(ChordsTest w, {String title = 'Audio Song', AnalysisResult? analysis}) {
  final src = File('${w.dir.path}/song.wav')..writeAsBytesSync(List.filled(64, 1));
  final a = analysis ?? TestEngine.demoAnalysis();
  final e = w.library.add(
    title: title,
    source: SongSource(kind: SourceKind.file, originalPath: src.path),
    audioSourcePath: src.path,
    durationSeconds: 32,
    analysis: a,
    song: Simplifier.fromTimeline(a.chords, a.beats, downbeats: a.downbeats, title: title, key: a.key!.key, tempo: a.tempoBpm),
  );
  return e.id;
}

/// Pumps until [finder] shows (fake time, at most [max]).
Future<void> pumpUntil(WidgetTester tester, Finder finder, {Duration max = const Duration(seconds: 5)}) async {
  final end = DateTime.now().add(const Duration(seconds: 20));
  var waited = Duration.zero;
  while (finder.evaluate().isEmpty) {
    if (waited > max || DateTime.now().isAfter(end)) throw TestFailure('not found: $finder');
    await tester.pump(const Duration(milliseconds: 50));
    // real file I/O (the library's streamed audio copy) runs on the real event loop
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
    waited += const Duration(milliseconds: 50);
  }
}
