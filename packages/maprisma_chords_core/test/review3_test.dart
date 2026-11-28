// Regression tests for agy's core review 3 (capture dedup, strict capture events, strum
// patterns, FakeEngine capture state) and the bounded stdout line splitter.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('BoundedLineSplitter', () {
    test('never holds more than maxLineChars of an unfinished line', () {
      final lines = <String>[];
      final sp = BoundedLineSplitter(maxLineChars: 256, onLine: lines.add);
      sp.add('a' * 200);
      expect((sp.bufferedLength, sp.isDiscarding), (200, false));
      sp.add('b' * 56);
      expect((sp.bufferedLength, sp.isDiscarding), (256, false));
      sp.add('c');
      expect((sp.bufferedLength, sp.isDiscarding), (0, true));
      for (var i = 0; i < 1000; i++) {
        sp.add('d' * 1024);
        expect(sp.bufferedLength, lessThanOrEqualTo(256));
      }
      sp.add('\nok line\n');
      expect((sp.bufferedLength, sp.isDiscarding), (0, false));
      expect(lines, ['ok line']);
    });

    test('line ends \\n, \\r, \\r\\n (split across chunks); exactly maxLineChars passes, one more is dropped', () {
      final lines = <String>[];
      final sp = BoundedLineSplitter(maxLineChars: 8, onLine: lines.add);
      sp.add('12345678\r');
      sp.add('\nabc\rdef\n');
      sp.add('123456789\n');
      sp.add('tail');
      sp.close();
      expect(lines, ['12345678', 'abc', 'def', 'tail']);
      final dropped = <String>[];
      BoundedLineSplitter(maxLineChars: 4, onLine: dropped.add)
        ..add('toolong')
        ..close();
      expect(dropped, isEmpty, reason: 'a too-long last line is not given out on close');
    });

    test('EngineClient reads stdout through it: a huge unfinished line is not buffered', () async {
      final tmp = Directory.systemTemp.createTempSync('chords-split-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final marker = p.join(tmp.path, 'written');
      final script = File(p.join(tmp.path, 'engine.dart'))
        ..writeAsStringSync('''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  int? loadId;
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final req = jsonDecode(line) as Map<String, dynamic>;
    if (req['cmd'] == 'load') {
      loadId = req['id'] as int;
      stdout.write('x' * 65536);
      await stdout.flush();
      File(${jsonEncode(marker)}).writeAsStringSync('1');
    } else if (req['cmd'] == 'hello') {
      stdout.writeln();
      stdout.writeln(jsonEncode({'event': 'position', 't': 1.0, 'playing': true, 'pad': 'p' * 400}));
      stdout.writeln(jsonEncode({'id': loadId, 'ok': true, 'title': 'After', 'duration': 1.0, 'sample_rate': 22050, 'audio_path': '/a.wav'}));
      stdout.writeln(jsonEncode({'id': req['id'], 'ok': true, 'version': 'v', 'formats': [], 'youtube': false}));
    }
  }
}
''');
      final client = EngineClient(executable: Platform.resolvedExecutable, arguments: [script.path], maxLineChars: 256);
      addTearDown(client.dispose);
      final positions = <PositionEvent>[];
      final sub = client.positionEvents.listen(positions.add);
      final load = client.loadFile('/a.wav', destDir: tmp.path);
      for (var i = 0; i < 400 && !File(marker).existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(File(marker).existsSync(), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(client.bufferedStdoutChars, lessThanOrEqualTo(256), reason: 'the 64 KiB unfinished line must not be held');
      await client.hello();
      expect((await load).title, 'After');
      expect(positions, isEmpty, reason: 'an over-long event line is dropped');
      await sub.cancel();
    });
  });

  test('malformed capture / capture_stopped events are dropped, not guessed', () async {
    final tmp = Directory.systemTemp.createTempSync('chords-badcap-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final script = File(p.join(tmp.path, 'engine.dart'))
      ..writeAsStringSync(r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final req = jsonDecode(line) as Map<String, dynamic>;
    for (final e in [
      {'event': 'capture', 'seconds': 1.0, 'level_rms': 'bad', 'silent': 'yes'},
      {'event': 'capture', 'seconds': -5.0, 'level_rms': 0.5, 'silent': false},
      {'event': 'capture', 'seconds': 1.0, 'level_rms': 0.5},
      {'event': 'capture_stopped', 'reason': 123, 'seconds': 'bad'},
      {'event': 'capture_stopped', 'reason': 'because', 'seconds': 2.0},
      {'event': 'capture', 'seconds': 2.0, 'level_rms': 0.5, 'silent': false},
      {'event': 'capture_stopped', 'reason': 'source_ended', 'seconds': 2.0},
    ]) {
      stdout.writeln(jsonEncode(e));
    }
    stdout.writeln(jsonEncode({'id': req['id'], 'ok': true}));
  }
}
''');
    final client = EngineClient(executable: Platform.resolvedExecutable, arguments: [script.path]);
    addTearDown(client.dispose);
    final events = <EngineEvent>[];
    final sub = client.events.listen(events.add);
    await client.captureStart(destDir: tmp.path);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(events, [const CaptureEvent(seconds: 2.0, level: .5, silent: false), const CaptureStoppedEvent(reason: 'source_ended', seconds: 2.0)]);
    await sub.cancel();
  });

  test('a video is in the library once, downloaded or recorded (both orders, and undoDelete)', () {
    final tmp = Directory.systemTemp.createTempSync('chords-dedup-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final lib = SongLibrary(p.join(tmp.path, 'library'));
    final yt = lib.add(title: 'YT', source: SongSource(kind: SourceKind.youtube, url: 'https://youtu.be/dQw4w9WgXcQ'));
    final cap = lib.add(title: 'Rec', source: SongSource(kind: SourceKind.capture, url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ'));
    expect(cap.id, yt.id);
    lib.delete(yt.id);
    final c2 = lib.add(title: 'Rec', source: SongSource(kind: SourceKind.capture, url: 'https://youtu.be/dQw4w9WgXcQ'));
    lib.delete(c2.id);
    lib.add(title: 'YT', source: SongSource(kind: SourceKind.youtube, url: 'https://youtu.be/dQw4w9WgXcQ'));
    expect(() => lib.undoDelete(c2.id), throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'duplicate_youtube')));
    // recordings without a link are never merged
    final a = lib.add(title: 'A', source: SongSource(kind: SourceKind.capture));
    final b = lib.add(title: 'B', source: SongSource(kind: SourceKind.capture));
    expect(a.id, isNot(b.id));
  });

  test('a strum pattern needs a D or U stroke; copyWith keeps a valid one, clearStrum drops it', () {
    for (final bad in ['   ', '----', 'X X', 'rm -rf']) {
      expect(PracticeState.fromJson({'strum': bad}).strum, isNull, reason: bad);
    }
    expect(PracticeState.fromJson({'strum': 'd du udu'}).strum, 'D DU UDU');
    const s = PracticeState(strum: 'D DU');
    expect(s.copyWith(strum: '  ').strum, 'D DU');
    expect(s.copyWith(strum: 'du').strum, 'DU');
    expect(s.copyWith(clearStrum: true).strum, isNull);
  });

  test('FakeEngine: recording pauses playback; dispose ends the recording', () async {
    final fake = FakeEngine();
    await fake.play();
    await fake.captureStart(destDir: '/tmp');
    expect((fake.playing, fake.capturing), (false, true));
    await fake.dispose();
    expect(fake.capturing, isFalse);
  });

  test('analyse: tempo_alternatives are read (40–240 BPM only) and round-trip', () {
    final a = AnalysisResult.fromJson({
      'tempo_bpm': 140.0,
      'tempo_alternatives': [70.0, 280.0, 'x', 35, 120],
    });
    expect(a.tempoAlternatives, [70.0, 120.0]);
    final again = AnalysisResult.fromJson(jsonDecode(jsonEncode(a.toJson())) as Map<String, Object?>);
    expect(again, a);
    expect(AnalysisResult.fromJson({'tempo_bpm': 90.0}).tempoAlternatives, isEmpty);
    expect(AnalysisResult.fromJson({'tempo_bpm': 90.0, 'tempo_alternatives': 'bad'}).tempoAlternatives, isEmpty);
  });

  test('practice: tempo factor ½ / 1 / 2 is kept; anything else counts as 1', () {
    const s = PracticeState(tempoFactor: .5);
    expect(PracticeState.fromJson(jsonDecode(jsonEncode(s.toJson())) as Map<String, Object?>), s);
    expect(PracticeState.fromJson({'tempo_factor': 3}).tempoFactor, 1.0);
    expect(s.copyWith(tempoFactor: 2).tempoFactor, 2.0);
    expect(s.copyWith(tempoFactor: 7).tempoFactor, .5);
    expect(const PracticeState().toJson().containsKey('tempo_factor'), isFalse);
  });

  test('list() of a library that has no folder yet is empty (it used to throw on sort)', () {
    final tmp = Directory.systemTemp.createTempSync('chords-empty-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final lib = SongLibrary(p.join(tmp.path, 'never-made'));
    for (final sort in LibrarySort.values) {
      expect(lib.list(sort: sort), isEmpty);
    }
  });

  test('round 2: a loop starting below 0 or ending before it starts is no loop', () {
    expect(PracticeState.fromJson({'loop': {'a': -5, 'b': 2}}).loopStart, isNull);
    expect(PracticeState.fromJson({'loop': {'a': 3, 'b': 2}}).loopEnd, isNull);
    final ok = PracticeState.fromJson({'loop': {'a': 1, 'b': 2}});
    expect((ok.loopStart, ok.loopEnd), (1.0, 2.0));
  });

  test('round 2: the engine ending by itself is an event, and nothing respawns it', () async {
    final tmp = Directory.systemTemp.createTempSync('chords-exit-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final spawns = File(p.join(tmp.path, 'spawns'));
    final script = File(p.join(tmp.path, 'engine.dart'))
      ..writeAsStringSync('''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  File(${jsonEncode(spawns.path)}).writeAsStringSync('x', mode: FileMode.append);
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final req = jsonDecode(line) as Map<String, dynamic>;
    stdout.writeln(jsonEncode({'id': req['id'], 'ok': true, 'rate': 48000, 'channels': 2}));
    await stdout.flush();
    exit(1);
  }
}
''');
    final client = EngineClient(executable: Platform.resolvedExecutable, arguments: [script.path]);
    addTearDown(client.dispose);
    final events = <EngineEvent>[];
    final sub = client.events.listen(events.add);
    await client.captureStart(destDir: tmp.path);
    for (var i = 0; i < 200 && events.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(events, [const EngineExitedEvent(1)]);
    expect(spawns.readAsStringSync(), 'x', reason: 'one process; the event alone starts nothing');
    final fake = FakeEngine();
    final got = <EngineEvent>[];
    final s2 = fake.events.listen(got.add);
    await fake.captureStart(destDir: tmp.path);
    fake.emitExited(3);
    await Future<void>.delayed(Duration.zero);
    expect(got, [const EngineExitedEvent(3)]);
    expect(fake.capturing, isFalse);
    await sub.cancel();
    await s2.cancel();
  });

  group('round 3', () {
    List<TimedChord> tl(List<(double, double, String)> rows) => [for (final (a, b, l) in rows) TimedChord(start: a, end: b, label: l)];

    test('a stray chord between silences is judged by its tones, not by the chords beyond the silence', () {
      final clean = Simplifier.cleanTimeline(tl([(0, 20, 'A'), (20, 30, 'N'), (30, 31, 'E7'), (31, 40, 'N'), (40, 60, 'A'), (60, 80, 'E')]), barSeconds: 2, key: MusicalKey.parse('A'));
      expect(clean.firstWhere((t) => t.start == 30).label, 'E');
    });

    test('"no chord" is never joined; a gap breaks a run', () {
      final clean = Simplifier.cleanTimeline(tl([(0, 20, 'G'), (20, 22, 'N'), (22, 24, 'N')]), barSeconds: 2);
      expect(clean.map((t) => t.label), ['G', 'N', 'N']);
      // Bb twice for a bar, 8 s apart: not two bars in a row, so not main
      final gapped = Simplifier.mainChords(tl([(0, 2, 'Bb'), (10, 12, 'Bb'), (12, 112, 'A')]), barSeconds: 2);
      expect(gapped.map((c) => '$c'), ['A']);
    });

    test('quit() is no EngineExitedEvent; a request racing the process end fails cleanly', () async {
      final tmp = Directory.systemTemp.createTempSync('chords-quit-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final script = File(p.join(tmp.path, 'engine.dart'))
        ..writeAsStringSync(r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final req = jsonDecode(line) as Map<String, dynamic>;
    if (req['cmd'] == 'quit') {
      stdout.writeln(jsonEncode({'id': req['id'], 'ok': true}));
      await stdout.flush();
      exit(0);
    }
    if (req['cmd'] == 'pause') exit(1);
    stdout.writeln(jsonEncode({'id': req['id'], 'ok': true, 'version': 'v', 'formats': [], 'youtube': false}));
  }
}
''');
      final client = EngineClient(executable: Platform.resolvedExecutable, arguments: [script.path]);
      addTearDown(client.dispose);
      final events = <EngineEvent>[];
      final sub = client.events.listen(events.add);
      await client.hello();
      await client.quit();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(events, isEmpty, reason: 'asked to end');
      expect(EngineExitedEvent(2).toString(), 'EngineExitedEvent(2)');
      // pause kills the engine; a request sent right after must fail as an EngineError, not
      // as an unhandled error
      final unhandled = <Object>[];
      await runZonedGuarded(() async {
        final a = client.pause();
        final b = client.captureStart(destDir: tmp.path).then<Object?>((_) => null, onError: (Object e) => e);
        await expectLater(a, throwsA(isA<EngineError>()));
        final outcome = await b;
        // it failed as an EngineError, or a new engine answered it
        expect(outcome == null || outcome is EngineError, isTrue, reason: '$outcome');
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }, (e, _) => unhandled.add(e));
      expect(unhandled, isEmpty);
      await sub.cancel();
    });
  });

  test('round 4: a request right after the engine died never leaks an unhandled error (10 runs)', () async {
    final tmp = Directory.systemTemp.createTempSync('chords-leak-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final script = File(p.join(tmp.path, 'engine.dart'))
      ..writeAsStringSync(r'''
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final req = jsonDecode(line) as Map<String, dynamic>;
    if (req['cmd'] == 'pause') exit(1);
    stdout.writeln(jsonEncode({'id': req['id'], 'ok': true, 'version': 'v', 'formats': [], 'youtube': false}));
    await stdout.flush();
  }
}
''');
    final unhandled = <Object>[];
    for (var trial = 0; trial < 10; trial++) {
      await runZonedGuarded(() async {
        final client = EngineClient(executable: Platform.resolvedExecutable, arguments: [script.path]);
        await client.hello();
        try {
          await client.pause();
        } on EngineError {
          // as PracticeController does
        }
        try {
          await client.captureStart(destDir: tmp.path);
        } on EngineError {
          // failed on the dead engine or a new one answered: both fine
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await client.dispose();
      }, (e, _) => unhandled.add(e));
    }
    expect(unhandled, isEmpty);
  });
}
