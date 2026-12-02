// 1.7.4: leftover Lows of the 1.7.3 release reviews (core part).
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// [FakeEngine] that counts analyses and runs [afterLoad] when a load has finished (before
/// its reply reaches the library), i.e. in the window before `analyse` starts.
final class _CountingEngine implements EngineBackend {
  _CountingEngine(this.afterLoad, {this.afterAnalyse});
  final FakeEngine fake = FakeEngine(
    analysisResult: AnalysisResult(tempoBpm: 100, beats: const [0.0, 0.6], downbeats: const [0.0], chords: const []),
  );
  final void Function() afterLoad;
  final void Function()? afterAnalyse;
  var analyses = 0;

  @override
  Future<EngineLoadResult> loadFile(String path, {required String destDir, int? maxSeconds}) async {
    final r = await fake.loadFile(path, destDir: destDir, maxSeconds: maxSeconds);
    afterLoad();
    return r;
  }

  @override
  Future<AnalysisResult> analyse({String? capture}) async {
    analyses++;
    final r = await fake.analyse(capture: capture);
    afterAnalyse?.call();
    return r;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('SongLibrary.reanalyse cancel window', () {
    late Directory t;
    late SongLibrary lib;
    late LibraryEntry e;
    setUp(() {
      t = Directory.systemTemp.createTempSync('chords-174-');
      addTearDown(() => t.deleteSync(recursive: true));
      lib = SongLibrary(p.join(t.path, 'lib'));
      final src = File(p.join(t.path, 'in.mp3'))..writeAsBytesSync([1, 2, 3]);
      e = lib.add(title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: src.path, song: Song(title: 'A'));
    });

    test('a Cancel between the load and the analysis analyses and writes nothing', () async {
      var cancelled = false;
      final engine = _CountingEngine(() => cancelled = true);
      final before = File(p.join(lib.entryDir(e.id), 'song.cho')).readAsStringSync();
      await expectLater(
        lib.reanalyse(e.id, engine, isCancelled: () => cancelled),
        throwsA(isA<LibraryError>().having((x) => x.code, 'code', 'cancelled')),
      );
      expect(engine.analyses, 0, reason: 'the engine has no job to stop yet: the library must not start one');
      expect(File(p.join(lib.entryDir(e.id), 'analysis.json')).existsSync(), isFalse);
      expect(File(p.join(lib.entryDir(e.id), 'song.cho')).readAsStringSync(), before);
    });

    test('a Cancel during the analysis writes nothing', () async {
      var cancelled = false;
      final engine = _CountingEngine(() {}, afterAnalyse: () => cancelled = true);
      await expectLater(
        lib.reanalyse(e.id, engine, isCancelled: () => cancelled),
        throwsA(isA<LibraryError>().having((x) => x.code, 'code', 'cancelled')),
      );
      expect(engine.analyses, 1);
      expect(File(p.join(lib.entryDir(e.id), 'analysis.json')).existsSync(), isFalse);
    });

    test('without a Cancel it analyses and saves as before', () async {
      final engine = _CountingEngine(() {});
      final r = await lib.reanalyse(e.id, engine, isCancelled: () => false);
      expect(engine.analyses, 1);
      expect(r.id, e.id);
      expect(File(p.join(lib.entryDir(e.id), 'analysis.json')).existsSync(), isTrue);
    });
  });
}
