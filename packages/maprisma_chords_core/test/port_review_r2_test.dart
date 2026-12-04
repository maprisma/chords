// Fix round 2 of the port: Antigravity's review of aa28530..6164e48 (docs/port/agy-review-r1.md),
// the core findings. One group per finding number, see docs/port/fixes-r2.md ("core (round 2)").
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Directory _temp(String prefix) {
  final d = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    if (d.existsSync()) d.deleteSync(recursive: true);
  });
  return d;
}

Matcher _askError(Object message) => throwsA(isA<AskError>().having((e) => e.message, 'message', message));
Matcher _libraryError(String code) => throwsA(isA<LibraryError>().having((e) => e.code, 'code', code));

/// The engine for [SongLibrary.reanalyse]: [FakeEngine]'s replies, [onAnalyse] runs while the
/// analysis is "running" (between the load and the reply).
final class _HookEngine implements EngineBackend {
  _HookEngine(this.fake, this.onAnalyse);
  final FakeEngine fake;
  final void Function() onAnalyse;

  @override
  Future<EngineLoadResult> loadFile(String path, {required String destDir, int? maxSeconds}) =>
      fake.loadFile(path, destDir: destDir, maxSeconds: maxSeconds);

  @override
  Future<AnalysisResult> analyse({String? capture}) async {
    final r = await fake.analyse(capture: capture);
    onAnalyse();
    return r;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('#5 non-finite tempo is no tempo', () {
    test('ChordPro.parse ignores {tempo: Infinity} / 1e400', () {
      expect(ChordPro.parse('{tempo: Infinity}\n[C]la').tempo, isNull);
      expect(ChordPro.parse('{tempo: 1e400}\n[C]la').tempo, isNull);
      expect(ChordPro.parse('{tempo: NaN}\n[C]la').tempo, isNull);
      expect(ChordPro.parse('{tempo: 96.5}\n[C]la').tempo, 96.5);
    });

    test('ChordsOverLyrics.parse ignores a tempo of 400 nines', () {
      final big = '9' * 400;
      expect(ChordsOverLyrics.parse('Tempo: $big\n\nC\nla').tempo, isNull);
      expect(ChordsOverLyrics.parse('BPM: 120\n\nC\nla').tempo, 120);
    });

    test('the CLI prints such a sheet as JSON (no JsonUnsupportedObjectError)', () async {
      final out = StringBuffer();
      final code = await runCli(['parse', '--text', '{tempo: Infinity}\n[C]la'], out: out);
      expect(code, 0);
      final json = jsonDecode(out.toString()) as Map;
      expect(jsonEncode(json), isNot(contains('Infinity')));
    });

    test('a non-finite tempo set by code is left out of Song.toJson', () {
      final s = Song(title: 'A', tempo: double.infinity);
      expect(s.toJson().containsKey('tempo'), isFalse);
      expect(() => jsonEncode(s.toJson()), returnsNormally);
    });

    test('the AI prompts skip a non-finite tempo instead of failing in round()', () {
      final c = Chord.parse('C');
      for (final t in [double.infinity, double.nan, double.negativeInfinity]) {
        expect(
          buildCheckDetectionPrompt(timeline: [TimedChord(start: 0, end: 1, label: 'C', confidence: 1)], tempoBpm: t),
          isNot(contains('tempo_bpm')),
        );
        expect(buildBeginnerTipsPrompt(chords: [c], tempoBpm: t), isNot(contains('tempo_bpm')));
        expect(buildGuitarCoachPrompt(question: 'q', tempoBpm: t), isNot(contains('Tempo:')));
      }
      expect(buildGuitarCoachPrompt(question: 'q', tempoBpm: 99.6), contains('Tempo: 100 BPM'));
    });
  });

  group('#9 direct local LLM Ask', () {
    Future<(ServerSocket, AskRunner)> server(void Function(Socket s, List<int> request) onRequest) async {
      final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(srv.close);
      srv.listen((s) {
        final got = <int>[];
        s.listen((d) {
          got.addAll(d);
          if (utf8.decode(got, allowMalformed: true).contains('"messages"')) onRequest(s, got);
        }, onError: (_) {}, cancelOnError: true);
      });
      final runner = AskRunner(
        home: '/nonexistent',
        environment: const {},
        debugLocalLlmPort: srv.port,
        debugPortIsTrusted: (_) => true,
      );
      return (srv, runner);
    }

    test('cancel() while the reply is awaited is "cancelled" (the closed socket is no reply)', () async {
      final requested = Completer<void>();
      final (_, runner) = await server((s, _) {
        // a partial reply, then silence
        s.add(utf8.encode('HTTP/1.0 200 OK\r\n'));
        if (!requested.isCompleted) requested.complete();
      });
      final ask = runner.run('llama:gemma', 'hi');
      await requested.future;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final check = expectLater(ask, _askError('cancelled'));
      runner.cancel();
      await check;
    });

    test('a 200 reply with broken JSON is an AskError, not a FormatException', () async {
      final (_, runner) = await server((s, _) {
        s.add(utf8.encode('HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{"choices": [tr'));
        s.destroy();
      });
      await expectLater(runner.run('llama:gemma', 'hi'), _askError('invalid JSON reply from llama-server'));
    });

    test('a good reply is still the answer', () async {
      final (_, runner) = await server((s, _) {
        s.add(utf8.encode('HTTP/1.0 200 OK\r\n\r\n${jsonEncode({
          'choices': [
            {'message': {'content': 'G C D'}},
          ],
        })}'));
        s.destroy();
      });
      expect(await runner.run('llama:gemma', 'hi'), 'G C D');
    });
  });

  group('#10 ChordsAi off / cancel', () {
    test('ai_enabled false refuses before the helper look-up', () async {
      var probed = 0, asked = 0;
      final ai = ChordsAi(
        environment: const {'HOME': '/nonexistent'},
        sharedSettingsFile: '/nonexistent/settings.json',
        aiEnabled: () => false,
        statesOverride: () async {
          probed++;
          return [
            {'id': 'pi', 'signed_in': true},
          ];
        },
        askOverride: (_, _) async {
          asked++;
          return 'x';
        },
      );
      await expectLater(ai.guitarCoach(question: 'q'), _askError(contains('Ask AI is off')));
      expect(probed, 0);
      expect(asked, 0);
    });

    test('a cancel while askOverride runs is "cancelled", not its answer', () async {
      final gate = Completer<void>();
      final started = Completer<void>();
      final ai = ChordsAi(
        environment: const {'HOME': '/nonexistent'},
        sharedSettingsFile: '/nonexistent/settings.json',
        statesOverride: () async => [
          {'id': 'pi', 'signed_in': true},
        ],
        askOverride: (_, _) async {
          started.complete();
          await gate.future;
          return 'answer';
        },
      );
      final f = ai.guitarCoach(question: 'q');
      await started.future;
      ai.cancel();
      gate.complete();
      await expectLater(f, _askError('cancelled'));
    });
  });

  group('#13 audio copy source checked on the opened file', () {
    test('a FIFO is refused at once (opened O_NONBLOCK), sync and async', () async {
      final t = _temp('chords-r2-13a-');
      final fifo = p.join(t.path, 'pipe.mp3');
      if (Process.runSync('mkfifo', [fifo]).exitCode != 0) return;
      final lib = SongLibrary(p.join(t.path, 'lib'));
      expect(() => lib.add(title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: fifo),
          _libraryError('audio_unreadable'));
      await expectLater(
        lib.addAsync(title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: fifo)
            .timeout(const Duration(seconds: 5)),
        _libraryError('audio_unreadable'),
      );
      expect(lib.list(), isEmpty);
    });

    test('add follows a symlink to a regular file; a link to a FIFO is refused', () {
      final t = _temp('chords-r2-13b-');
      final real = File(p.join(t.path, 'real.mp3'))..writeAsBytesSync([1, 2, 3]);
      final link = Link(p.join(t.path, 'link.mp3'))..createSync(real.path);
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final e = lib.add(title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: link.path);
      expect(File(lib.audioFilePath(e.id)!).readAsBytesSync(), [1, 2, 3]);
      final fifo = p.join(t.path, 'pipe');
      if (Process.runSync('mkfifo', [fifo]).exitCode != 0) return;
      final toFifo = Link(p.join(t.path, 'fifo.mp3'))..createSync(fifo);
      expect(() => lib.add(id: 'b', title: 'B', source: SongSource(kind: SourceKind.file), audioSourcePath: toFifo.path),
          _libraryError('audio_unreadable'));
    });

    test('a destination error is audio_write_failed, not audio_unreadable (and leaves nothing)', () async {
      final t = _temp('chords-r2-13c-');
      final src = File(p.join(t.path, 'in.mp3'))..writeAsBytesSync(List.filled(4096, 9));
      final lib = SongLibrary(p.join(t.path, 'lib'));
      // a non-empty folder where the copy must be renamed to: the rename fails
      bool blocker(String id) {
        final d = Directory(p.join(lib.entryDir(id), 'audio.mp3', 'x'));
        if (!d.existsSync()) d.createSync(recursive: true);
        return false;
      }

      expect(
        () => lib.add(id: 's', title: 'S', source: SongSource(kind: SourceKind.file), audioSourcePath: src.path,
            isCancelled: () => blocker('s')),
        _libraryError('audio_write_failed'),
      );
      expect(Directory(lib.entryDir('s')).existsSync(), isFalse);
      await expectLater(
        lib.addAsync(id: 'a', title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: src.path,
            isCancelled: () => blocker('a')),
        _libraryError('audio_write_failed'),
      );
      expect(Directory(lib.entryDir('a')).existsSync(), isFalse);
    });

    test('export (no-follow) refuses a symlinked audio file in the song folder', () {
      final t = _temp('chords-r2-13d-');
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final src = File(p.join(t.path, 'in.mp3'))..writeAsBytesSync([1, 2, 3]);
      final e = lib.add(title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: src.path);
      final audio = lib.audioFilePath(e.id)!;
      File(audio).deleteSync();
      Link(audio).createSync(p.join(t.path, 'in.mp3'));
      final out = Directory(p.join(t.path, 'out'))..createSync();
      // a symlink is no audio of the song: nothing is copied through it
      lib.exportEntry(e.id, out.path, includeAudio: true);
      expect(out.listSync().where((f) => f.path.endsWith('.mp3')), isEmpty);
    });
  });

  group('#15 non-finite numbers from the engine and on the notes grid', () {
    test('EngineLoadResult.fromJson: sample_rate 1e400 is a protocol error', () {
      final j = Map<String, Object?>.from(
          jsonDecode('{"duration": 1.0, "sample_rate": 1e400, "audio_path": "/a.wav"}') as Map);
      expect(() => EngineLoadResult.fromJson(j),
          throwsA(isA<EngineError>().having((e) => e.code, 'code', 'protocol')));
      j['sample_rate'] = 22050;
      expect(EngineLoadResult.fromJson(j).sampleRate, 22050);
    });

    test('YouTubeVideo.tryFromJson: duration_seconds 1e400 is an unknown length', () {
      final j = Map<String, Object?>.from(jsonDecode(
          '{"id": "abcdefghijk", "title": "T", "url": "https://youtu.be/abcdefghijk", "duration_seconds": 1e400}') as Map);
      expect(YouTubeVideo.tryFromJson(j)!.durationSeconds, 0);
      j['duration_seconds'] = 61.6;
      expect(YouTubeVideo.tryFromJson(j)!.durationSeconds, 62);
    });

    test('BeatGrid.slotToTime takes NaN / ±Infinity', () {
      final g = BeatGrid(const [0.0, 0.5, 1.0, 1.5, 2.0]);
      expect(g.slotToTime(double.nan), g.beats.first);
      expect(g.slotToTime(double.negativeInfinity), g.beats.first);
      expect(g.slotToTime(double.infinity), g.beats.last);
      expect(g.slotToTime(4), 0.5);
    });

    test('barsOf writes no tie into bar -1 or past the last bar', () {
      final g = BeatGrid(const [0.0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0]);
      // starts before bar 0, ends after the only bar written
      final bars = barsOf(const [GridNote(-3, 20, 60)], g, barCount: 1);
      final notes = bars.single.notes;
      expect(notes.first.tied, isFalse);
      expect(notes.last.tie, isFalse);
      // inside the written bars the tie is kept
      final two = barsOf(const [GridNote(12, 20, 62)], g, barCount: 2);
      expect(two[0].notes.last.tie, isTrue);
      expect(two[1].notes.first.tied, isTrue);
    });
  });

  group('#20 EngineClient state', () {
    test('ProgressWatchdog.note ignores a NaN fraction (it would keep the request alive)', () {
      var now = Duration.zero;
      final dog = ProgressWatchdog('analyse', idle: const Duration(seconds: 10), clock: () => now);
      expect(dog.note(const ProgressEvent(stage: EngineProgressStage.analyse, fraction: double.nan)), isFalse);
      now = const Duration(seconds: 10);
      expect(dog.note(const ProgressEvent(stage: EngineProgressStage.analyse, fraction: double.nan)), isFalse);
      expect(dog.expired, isTrue);
    });

    late Directory tmp;
    late String script;
    setUp(() {
      tmp = _temp('chords-r2-20-');
      script = p.join(tmp.path, 'engine.dart');
      File(script).writeAsStringSync('''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final req = jsonDecode(line) as Map<String, dynamic>;
    final id = req['id'];
    switch (req['cmd']) {
      case 'hello':
        stdout.writeln(jsonEncode({'id': id, 'ok': true, 'version': 'v', 'formats': [], 'youtube': false}));
      case 'capture_start':
        stdout.writeln(jsonEncode({'event': 'capture', 'seconds': 600.0, 'level_rms': 0.1, 'silent': false}));
        stdout.writeln(jsonEncode({'id': id, 'ok': false, 'error': {'code': 'busy', 'message': 'capture running'}}));
      case 'capture_cancel':
        stdout.writeln(jsonEncode({'event': 'capture_stopped', 'reason': 'max_seconds', 'seconds': 700.0}));
        stdout.writeln(jsonEncode({'id': id, 'ok': true}));
      case 'quit':
        // never answers; ends a bit after the client gave up waiting (2 s)
        Timer(const Duration(milliseconds: 2600), () => exit(3));
    }
  }
}
''');
    });

    EngineClient client() {
      final c = EngineClient(executable: Platform.resolvedExecutable, arguments: [script]);
      addTearDown(c.dispose);
      return c;
    }

    test('a refused captureStart (busy) keeps the running capture\'s length; capture_stopped updates it', () async {
      final c = client();
      await c.hello();
      await expectLater(c.captureStart(destDir: tmp.path), throwsA(isA<EngineError>().having((e) => e.code, 'code', 'busy')));
      expect(c.recordedSeconds, 600);
      await c.captureCancel();
      expect(c.recordedSeconds, 700);
    });

    test('a quit without reply leaves exit reporting on', () async {
      final c = client();
      await c.hello();
      final exited = c.events.firstWhere((e) => e is EngineExitedEvent).timeout(const Duration(seconds: 8));
      await c.quit();
      expect(c.isRunning, isTrue);
      expect(await exited, isA<EngineExitedEvent>());
    }, timeout: const Timeout(Duration(seconds: 20)));
  });

  group('#21 library', () {
    test('reanalyse without a key keeps a key edited during the analysis', () async {
      final t = _temp('chords-r2-21a-');
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final src = File(p.join(t.path, 'in.mp3'))..writeAsBytesSync([1, 2, 3]);
      final e = lib.add(
          title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: src.path, key: MusicalKey.tryParse('C'));
      final d = MusicalKey.tryParse('D')!;
      final engine = _HookEngine(
        FakeEngine(
          analysisResult: AnalysisResult(tempoBpm: 100, beats: const [0.0, 0.6], downbeats: const [0.0], chords: const []),
        ),
        () => lib.writeSong(e.id, Song(title: 'A', key: d)),
      );
      final r = await lib.reanalyse(e.id, engine, updateSheet: false);
      expect(r.key, d);
      expect(lib.get(e.id)!.key, d);
    });

    test('reanalyse never looks up a source path with a NUL', () async {
      final t = _temp('chords-r2-21b-');
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final real = File(p.join(t.path, 'song.mp3'))..writeAsBytesSync([1]);
      // dart:io would cut "song.mp3\0x" to song.mp3 and load that file
      final e = lib.add(title: 'A', source: SongSource(kind: SourceKind.file, originalPath: '${real.path}\x00x'));
      await expectLater(lib.reanalyse(e.id, FakeEngine()), _libraryError('no_audio'));
    });

    test('an export of a long multi-byte title stays under NAME_MAX', () {
      final t = _temp('chords-r2-21c-');
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final title = '音' * 64; // 64 characters, 192 UTF-8 bytes
      final e = lib.add(title: title, source: SongSource(kind: SourceKind.paste), song: Song(title: title));
      final out = Directory(p.join(t.path, 'out'))..createSync();
      lib.exportEntry(e.id, out.path);
      final names = out.listSync().map((f) => p.basename(f.path)).toList();
      expect(names, hasLength(1));
      final stem = p.basenameWithoutExtension(names.single);
      expect(utf8.encode(stem).length, lessThanOrEqualTo(120));
      expect(stem, '音' * 40);
      // a second export gets "-2" and still fits
      lib.exportEntry(e.id, out.path);
      expect(out.listSync(), hasLength(2));
    });
  });

  group('#22 helper error text', () {
    test('an empty answer.txt does not hide the error a helper printed on stdout', () async {
      if (whichCommand('setsid') == null || whichCommand('prlimit') == null) return;
      final t = _temp('chords-r2-22-');
      final bin = Directory(p.join(t.path, 'bin'))..createSync();
      final pi = File(p.join(bin.path, 'pi'))
        ..writeAsStringSync('#!/bin/sh\n: > answer.txt\necho "Error: quota exceeded"\nexit 2\n');
      Process.runSync('chmod', ['755', pi.path]);
      final runner = AskRunner(home: t.path, environment: {'PATH': '${bin.path}:/usr/bin:/bin', 'HOME': t.path});
      await expectLater(runner.run('pi', 'hello'), _askError(allOf(contains('exit 2'), contains('quota exceeded'))));
      // a helper without {answer} answers on stdout, whatever file it leaves in its folder
      pi.writeAsStringSync('#!/bin/sh\necho junk > answer.txt\necho "real answer"\n');
      expect((await runner.run('pi', 'hello')).trim(), 'real answer');
    });
  });
}
