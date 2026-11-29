// The core additions the window needed (Listen capture, the sheet view in practice.json, the
// capture source kind, the interface languages); see the window's integration notes.
import 'dart:convert';
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('Listen capture', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('chords-capture-'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('EngineClient speaks capture_start / capture events / capture_stopped / capture_stop / capture_cancel', () async {
      final script = File(p.join(tmp.path, 'engine.dart'))..writeAsStringSync(r'''
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final req = jsonDecode(line) as Map<String, dynamic>;
    final id = req['id'];
    switch (req['cmd']) {
      case 'capture_start':
        stdout.writeln(jsonEncode({'id': id, 'ok': true, 'rate': 48000, 'channels': 2}));
        stdout.writeln(jsonEncode({'event': 'capture', 'seconds': 0.2, 'level_rms': 0.4, 'silent': false}));
        stdout.writeln(jsonEncode({'event': 'capture', 'seconds': 'x', 'level_rms': 0.4}));
        stdout.writeln(jsonEncode({'event': 'capture', 'seconds': 0.4, 'level_rms': 7, 'silent': true}));
        stdout.writeln(jsonEncode({'event': 'capture_stopped', 'reason': 'silence', 'seconds': 0.4}));
      case 'capture_stop':
        stdout.writeln(jsonEncode({'id': id, 'ok': true, 'source': 'capture', 'duration': 12.5, 'sample_rate': 48000, 'channels': 2, 'audio_path': '/x/audio.wav'}));
      case 'capture_cancel':
        stdout.writeln(jsonEncode({'id': id, 'ok': false, 'error': {'code': 'not_capturing', 'message': 'nothing recording'}}));
      default:
        stdout.writeln(jsonEncode({'id': id, 'ok': true}));
    }
  }
}
''');
      final client = EngineClient(executable: Platform.resolvedExecutable, arguments: [script.path]);
      addTearDown(client.dispose);
      final events = <EngineEvent>[];
      final sub = client.events.listen(events.add);
      await client.captureStart(destDir: tmp.path, maxSeconds: 600);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(events, [
        const CaptureEvent(seconds: 0.2, level: 0.4, silent: false),
        const CaptureEvent(seconds: 0.4, level: 1.0, silent: true),
        const CaptureStoppedEvent(reason: 'silence', seconds: 0.4),
      ]);
      final r = await client.captureStop();
      expect((r.duration, r.audioPath), (12.5, '/x/audio.wav'));
      await expectLater(client.captureCancel(), throwsA(isA<EngineError>().having((e) => e.code, 'code', 'not_capturing')));
      expect(() => client.captureStart(destDir: tmp.path, maxSeconds: maxCaptureSeconds + 1), throwsRangeError);
      await sub.cancel();
    });

    test('FakeEngine records capture commands and emits capture events', () async {
      final fake = FakeEngine();
      final events = <EngineEvent>[];
      final sub = fake.events.listen(events.add);
      await fake.captureStart(destDir: tmp.path);
      expect(fake.capturing, isTrue);
      fake.emitCapture(1.0, .5);
      fake.emitCaptureStopped(seconds: 1.0);
      final r = await fake.captureStop();
      expect(r.duration, 30.0);
      await fake.captureCancel();
      await Future<void>.delayed(Duration.zero);
      expect(events, [const CaptureEvent(seconds: 1.0, level: .5, silent: false), const CaptureStoppedEvent(reason: 'silence', seconds: 1.0)]);
      expect(fake.commands.map((c) => c['cmd']), ['capture_start', 'capture_stop', 'capture_cancel']);
      expect(fake.commands.first['max_seconds'], maxCaptureSeconds);
      await sub.cancel();
    });
  });

  group('library', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('chords-lib-add-'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('a capture entry keeps its YouTube link and is found by it', () {
      final lib = SongLibrary(p.join(tmp.path, 'library'));
      final e = lib.add(title: 'Rec', source: SongSource(kind: SourceKind.capture, url: 'https://youtu.be/dQw4w9WgXcQ'));
      expect(lib.get(e.id)!.source.kind, SourceKind.capture);
      expect(lib.findByYouTubeUrl('https://www.youtube.com/watch?v=dQw4w9WgXcQ')?.id, e.id);
      expect(lib.list(source: SourceKind.capture).single.id, e.id);
    });

    test('practice.json keeps the sheet view and the strum pattern; broken values fall back', () {
      final lib = SongLibrary(p.join(tmp.path, 'library'));
      final e = lib.add(title: 'X', source: SongSource(kind: SourceKind.paste));
      const s = PracticeState(speed: .75, transpose: -2, capo: 3, easy: true, reduce: true, strum: 'D DU UDU');
      lib.writePractice(e.id, s);
      expect(lib.readPractice(e.id), s);
      expect(const PracticeState().copyWith(transpose: 40, capo: 30).transpose, 11);
      expect(const PracticeState(capo: 2).copyWith(clearCapo: true).capo, isNull);
      final broken = PracticeState.fromJson({'view': {'transpose': 'x', 'capo': -4, 'easy': 'yes'}, 'strum': 'rm -rf'});
      expect([broken.transpose, broken.capo, broken.easy, broken.strum], [0, 0, false, null]);
      // the old format (no view) still reads
      final old = PracticeState.fromJson(jsonDecode('{"speed": 0.5, "loop": {"a": 1, "b": 2}}') as Map<String, Object?>);
      expect([old.speed, old.loopStart, old.transpose, old.capo], [.5, 1.0, 0, null]);
    });

    test('practice.json keeps speeds of 40–120 % and clamps anything beyond', () {
      final lib = SongLibrary(p.join(tmp.path, 'library'));
      final e = lib.add(title: 'W', source: SongSource(kind: SourceKind.paste));
      for (final f in [.4, .45, 1.05, 1.2]) {
        lib.writePractice(e.id, PracticeState(speed: f));
        expect(lib.readPractice(e.id).speed, f);
        expect(PracticeState.fromJson({'speed': f}).speed, f);
      }
      expect(PracticeState.fromJson({'speed': .2}).speed, practiceSpeedMin);
      expect(PracticeState.fromJson({'speed': 3}).speed, practiceSpeedMax);
      expect(const PracticeState().copyWith(speed: .39).speed, .4);
      expect(const PracticeState().copyWith(speed: 1.5).speed, 1.2);
      expect(const PracticeState().copyWith(speed: 1.1).speed, 1.1);
    });

    test('practice.json keeps the Practice view per song (timeline by default)', () {
      final lib = SongLibrary(p.join(tmp.path, 'library'));
      final e = lib.add(title: 'V', source: SongSource(kind: SourceKind.paste));
      expect(lib.readPractice(e.id).view, PracticeView.timeline);
      expect(const PracticeState().toJson().containsKey('practice_view'), isFalse);
      lib.writePractice(e.id, const PracticeState(speed: .75).copyWith(view: PracticeView.big));
      expect(lib.readPractice(e.id).view, PracticeView.big);
      expect(lib.readPractice(e.id).speed, .75);
      expect(const PracticeState(view: PracticeView.big).toJson()['practice_view'], 'big');
      expect(const PracticeState(view: PracticeView.big), isNot(const PracticeState()));
      // anything else falls back to the timeline
      for (final bad in [null, 'BIG', 3, true, 'grid']) {
        expect(PracticeState.fromJson({'practice_view': bad}).view, PracticeView.timeline, reason: '$bad');
      }
    });
  });

  test('interface languages: tr/trf, configureLanguage, the 8 catalogs', () {
    expect(languageNames.keys, ['en', 'de', 'fr', 'es', 'it', 'pt', 'nl', 'pl']);
    configureLanguage('de');
    addTearDown(() => configureLanguage('en'));
    expect(tr('Settings'), 'Einstellungen');
    expect(trf('Capo {0}', [2]), contains('2'));
    configureLanguage('xx', {'LANG': 'fr_FR.UTF-8'});
    expect(currentLanguage, 'fr');
    for (final code in languageNames.keys.where((c) => c != 'en')) {
      expect(catalogFor(code), isNotEmpty, reason: code);
    }
  });
}
