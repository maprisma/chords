// Review fixes ported back from Chords (the Python port, docs/review in omarchy-chords):
// one group per finding id, see docs/port/core.md.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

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

String _mode(String path) => (FileStat.statSync(path).mode & 0x1ff).toRadixString(8);

void main() {
  group('agy H4 trailing-slash symlink', () {
    test('a library root given as "link/" is refused like "link"', () {
      final t = _temp('chords-h4-');
      final target = Directory(p.join(t.path, 'other'))..createSync();
      Process.runSync('chmod', ['755', target.path]);
      final link = Link(p.join(t.path, 'lib'))..createSync(target.path);
      expect(() => SongLibrary(link.path).add(title: 'A', source: SongSource(kind: SourceKind.paste)), throwsA(anything));
      expect(
        () => SongLibrary('${link.path}/').add(title: 'A', source: SongSource(kind: SourceKind.paste)),
        throwsA(anything),
      );
      expect(target.listSync(), isEmpty, reason: 'nothing written through the link');
      expect(_mode(target.path), '755', reason: 'the link target is not chmodded');
    });

    test('trailing slashes on a real folder still work and are normalised', () {
      final t = _temp('chords-h4b-');
      final lib = SongLibrary('${t.path}/lib//');
      expect(lib.rootDir, p.join(t.path, 'lib'));
      final e = lib.add(title: 'A', source: SongSource(kind: SourceKind.paste));
      expect(lib.get(e.id)?.title, 'A');
      expect(SongLibrary('/').rootDir, '/');
    });
  });

  group('agy H5 audio_file in entry.json is validated', () {
    late SongLibrary lib;
    late LibraryEntry entry;
    setUp(() {
      final t = _temp('chords-h5-');
      lib = SongLibrary(p.join(t.path, 'lib'));
      entry = lib.add(
        title: 'A',
        source: SongSource(kind: SourceKind.file, originalPath: '/x.mp3'),
        song: ChordPro.parse('{title: A}\n[C]la'),
      );
    });

    void poison(String name) {
      final f = File(p.join(lib.entryDir(entry.id), 'entry.json'));
      final data = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      data['audio_file'] = name;
      f.writeAsStringSync(jsonEncode(data));
    }

    test('song.cho / entry.json are never audio', () {
      for (final name in ['song.cho', 'entry.json', 'audio.mp3/../song.cho', 'audio\\..mp3', 'audio.txt']) {
        poison(name);
        expect(lib.audioFilePath(entry.id), isNull, reason: name);
      }
      poison('song.cho');
      lib.removeAudio(entry.id);
      expect(File(p.join(lib.entryDir(entry.id), 'song.cho')).existsSync(), isTrue);
      poison('entry.json');
      final out = _temp('chords-h5-out-');
      final r = lib.exportEntry(entry.id, out.path, includeAudio: true);
      expect(r.audioPath, isNull);
    });

    test('validAudioFileName', () {
      expect(validAudioFileName('audio.mp3'), isTrue);
      expect(validAudioFileName('audio.FLAC'), isTrue);
      for (final bad in ['song.cho', 'audio.', 'audio.exe', 'audio.a/b.mp3', 'audio.a\\b.mp3', 'audio.\x00.mp3', 'audio..mp3', 'audio.${'x' * 60}.mp3', 7, null]) {
        expect(validAudioFileName(bad), isFalse, reason: '$bad');
      }
    });

    test('attachAudioFile refuses backslash, NUL and long names', () {
      for (final bad in ['audio.a\\b.mp3', 'audio.\x00.mp3', 'audio.${'x' * 60}.mp3']) {
        expect(
          () => lib.attachAudioFile(entry.id, bad),
          throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'invalid_audio')),
          reason: bad,
        );
      }
    });

    test('agy-r1 L3: reanalyse registers only a regular audio.* file directly in the folder', () async {
      final dir = lib.entryDir(entry.id);
      File(p.join(dir, 'notes.txt')).writeAsStringSync('x');
      final engine = FakeEngine(loadResult: EngineLoadResult(duration: 3, sampleRate: 22050, audioPath: p.join(dir, 'notes.txt')));
      final src = File(p.join(dir, 'audio.mp3'))..writeAsStringSync('mp3');
      lib.attachAudioFile(entry.id, 'audio.mp3');
      final updated = await lib.reanalyse(entry.id, engine, updateSheet: false);
      expect(updated.audioFile, 'audio.mp3', reason: 'notes.txt is not recorded');
      expect(src.existsSync(), isTrue);
    });
  });

  group('agy L3 NUL in paths', () {
    test('a NUL is refused, never cut off (dart:io would use the shorter path)', () {
      final t = _temp('chords-l3-');
      expect(() => SongLibrary('${t.path}/lib\x00x'), throwsArgumentError);
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final e = lib.add(title: 'A', source: SongSource(kind: SourceKind.paste), song: ChordPro.parse('[C]la'));
      expect(
        () => lib.exportEntry(e.id, '${t.path}/out\x00x'),
        throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'invalid_path')),
      );
      expect(Directory(p.join(t.path, 'out')).existsSync(), isFalse);
      expect(
        () => lib.add(title: 'B', source: SongSource(kind: SourceKind.file), audioSourcePath: '${t.path}/a.mp3\x00.mp3'),
        throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'audio_unreadable')),
      );
    });
  });

  group('agy M11 partial failures', () {
    test('add with an unsupported or unreadable audio leaves no folder; the same id works again', () {
      final t = _temp('chords-m11-');
      final lib = SongLibrary(p.join(t.path, 'lib'));
      expect(
        () => lib.add(id: 'song1', title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: '/x.exe'),
        throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'unsupported_audio')),
      );
      expect(Directory(lib.entryDir('song1')).existsSync(), isFalse);
      expect(
        () => lib.add(id: 'song1', title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: p.join(t.path, 'gone.mp3')),
        throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'audio_unreadable')),
      );
      expect(Directory(lib.entryDir('song1')).existsSync(), isFalse);
      expect(lib.add(id: 'song1', title: 'A', source: SongSource(kind: SourceKind.paste)).id, 'song1');
    });

    test('undoDelete never moves an unreadable trashed folder into the library', () {
      final t = _temp('chords-m11b-');
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final e = lib.add(title: 'A', source: SongSource(kind: SourceKind.paste));
      lib.delete(e.id);
      File(p.join(lib.trashDir, e.id, 'entry.json')).writeAsStringSync('{broken');
      expect(() => lib.undoDelete(e.id), throwsA(isA<LibraryError>()));
      expect(Directory(lib.entryDir(e.id)).existsSync(), isFalse);
      expect(Directory(p.join(lib.trashDir, e.id)).existsSync(), isTrue, reason: 'it stays in the trash');
    });

    test('agy-r1 L3: undoDelete moves the folder back to the trash when entry.json cannot be written', () {
      final t = _temp('chords-m11c-');
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final e = lib.add(title: 'A', source: SongSource(kind: SourceKind.paste));
      lib.delete(e.id);
      SongLibrary.debugBeforeEntryWrite = (_) => throw const FileSystemException('disk full');
      addTearDown(() => SongLibrary.debugBeforeEntryWrite = null);
      expect(() => lib.undoDelete(e.id), throwsA(isA<FileSystemException>()));
      expect(Directory(lib.entryDir(e.id)).existsSync(), isFalse);
      expect(Directory(p.join(lib.trashDir, e.id)).existsSync(), isTrue);
      SongLibrary.debugBeforeEntryWrite = null;
      expect(lib.undoDelete(e.id).id, e.id, reason: 'a later undo works');
    });
  });

  group('agy M10 library lock across writers', () {
    test('concurrent tag writers (isolates) never lose an update', () async {
      final t = _temp('chords-m10-');
      final root = p.join(t.path, 'lib');
      final e = SongLibrary(root).add(title: 'A', source: SongSource(kind: SourceKind.paste));
      const writers = 6, each = 8;
      await Future.wait([
        for (var w = 0; w < writers; w++)
          Isolate.run(() {
            final lib = SongLibrary(root);
            for (var i = 0; i < each; i++) {
              lib.addTag(e.id, 'w$w-$i');
            }
          }),
      ]);
      expect(SongLibrary(root).get(e.id)!.tags.length, writers * each);
      expect(File(p.join(root, '.lock')).existsSync(), isTrue);
      expect(SongLibrary(root).list().length, 1, reason: 'the lock file is no entry');
    });

    test('the lock is re-entrant in one isolate', () {
      final t = _temp('chords-m10b-');
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final e = lib.add(title: 'A', source: SongSource(kind: SourceKind.paste));
      final r = lib.lock(() => lib.lock(() => lib.addTag(e.id, 'x')));
      expect(r.tags, ['x']);
    });
  });

  group('agy M12 non-finite numbers', () {
    test('Song.fromJson refuses an infinite tempo / capo (1e400 decodes to Infinity)', () {
      final data = jsonDecode('{"title": "A", "tempo": 1e400, "sections": []}') as Map<String, Object?>;
      expect(() => Song.fromJson(data), throwsFormatException);
      final capo = jsonDecode('{"title": "A", "capo": 1e400, "sections": []}') as Map<String, Object?>;
      expect(() => Song.fromJson(capo), throwsFormatException);
    });

    test('ChordPro.write skips a non-finite tempo instead of throwing', () {
      for (final t in [double.infinity, double.nan]) {
        final out = ChordPro.write(Song(title: 'A', tempo: t, sections: const []));
        expect(out, isNot(contains('{tempo')));
      }
    });

    test('CLI stdin is bounded in bytes and malformed UTF-8 is replaced', () async {
      final t = _temp('chords-m12-');
      final paths = ChordsPaths(home: t.path, config: p.join(t.path, 'c'), data: p.join(t.path, 'd'));
      final big = StringBuffer();
      var code = await runCli(['parse'], paths: paths, out: big, stdinBytes: Stream.value(List.filled(4 * 1024 * 1024 + 1, 0x61)));
      expect(code, 2);
      expect(big.toString(), contains('too long'));
      final ok = StringBuffer();
      code = await runCli(['parse'], paths: paths, out: ok, stdinBytes: Stream.value([...utf8.encode('[C]la '), 0xff, 0xfe, ...utf8.encode('x')]));
      expect(code, 0);
      expect(ok.toString(), contains('\u{fffd}'));
    });
  });

  group('CR M3 audio copy', () {
    test('the cap follows the import length (never below 350 MiB, 120 min = 7.2 GB)', () {
      expect(audioCopyLimitBytes(), 1800000000);
      expect(audioCopyLimitBytes(30), 1800000000);
      expect(audioCopyLimitBytes(5), 350 * 1024 * 1024);
      expect(audioCopyLimitBytes(120), 7200000000);
      expect(audioCopyLimitBytes(500), 7200000000);
      expect(audioCopyLimitBytes(0), 350 * 1024 * 1024);
    });

    test('add streams the copy, refuses a too-large file with audio_too_large and leaves no folder', () {
      final t = _temp('chords-m3-');
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final src = File(p.join(t.path, 'in.wav'))..writeAsBytesSync(List.generate(3 * 1024 * 1024 + 5, (i) => i & 0xff));
      final e = lib.add(title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: src.path, maxImportMinutes: 120);
      final copied = File(lib.audioFilePath(e.id)!);
      expect(copied.readAsBytesSync(), src.readAsBytesSync());
      expect(_mode(copied.path), '600');
      SongLibrary.debugAudioCopyLimitBytes = 1024 * 1024;
      addTearDown(() => SongLibrary.debugAudioCopyLimitBytes = null);
      expect(
        () => lib.add(id: 'big', title: 'B', source: SongSource(kind: SourceKind.file), audioSourcePath: src.path),
        throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'audio_too_large')),
      );
      expect(Directory(lib.entryDir('big')).existsSync(), isFalse);
      expect(Directory(lib.entryDir(e.id)).listSync().map((f) => p.basename(f.path)).where((n) => n.startsWith('.')), isEmpty);
    });

    test('addAsync copies off the event loop and can be cancelled', () async {
      final t = _temp('chords-m3b-');
      final lib = SongLibrary(p.join(t.path, 'lib'));
      final src = File(p.join(t.path, 'in.flac'))..writeAsBytesSync(List.filled(2 * 1024 * 1024, 7));
      final e = await lib.addAsync(title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: src.path);
      expect(File(lib.audioFilePath(e.id)!).lengthSync(), 2 * 1024 * 1024);
      await expectLater(
        lib.addAsync(id: 'c1', title: 'C', source: SongSource(kind: SourceKind.file), audioSourcePath: src.path, isCancelled: () => true),
        throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'cancelled')),
      );
      expect(Directory(lib.entryDir('c1')).existsSync(), isFalse);
    });

    test('a FIFO as the source is refused without blocking', () async {
      final t = _temp('chords-m3c-');
      final fifo = p.join(t.path, 'pipe.mp3');
      if (Process.runSync('mkfifo', [fifo]).exitCode != 0) return;
      final lib = SongLibrary(p.join(t.path, 'lib'));
      expect(
        () => lib.add(title: 'A', source: SongSource(kind: SourceKind.file), audioSourcePath: fifo),
        throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'audio_unreadable')),
      );
    });
  });

  group('CR M1 reload length', () {
    test('engineMaxSeconds never refuses a song already in the library', () {
      LibraryEntry e(double? d) => LibraryEntry(id: 'a', title: 'A', source: SongSource(kind: SourceKind.file), addedAt: DateTime.utc(2026), durationSeconds: d);
      expect(engineMaxSeconds(e(null), 30), 1800);
      expect(engineMaxSeconds(e(45 * 60 + 0.2), 30), 2701);
      expect(engineMaxSeconds(e(10), 60), 3600);
      expect(engineMaxSeconds(e(9000), 30), 7200);
      expect(engineMaxSeconds(e(10), 999), 7200);
    });
  });

  group('CR H1 engine timeouts', () {
    late Directory tmp;
    late String script;
    late String cancelMarker;
    setUp(() {
      tmp = _temp('chords-h1-');
      cancelMarker = p.join(tmp.path, 'cancelled');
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
      case 'load':
        if (req['path'] == 'slow.wav') {
          // 1.2 s of work, progress every 100 ms (each one higher)
          for (var i = 1; i <= 12; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            stdout.writeln(jsonEncode({'event': 'progress', 'stage': 'decode', 'fraction': i / 12}));
          }
          stdout.writeln(jsonEncode({'id': id, 'ok': true, 'duration': 125.0, 'sample_rate': 22050, 'audio_path': '/a.wav'}));
        } else if (req['path'] == 'stuck.wav') {
          // the same fraction again and again is no progress
          for (var i = 0; i < 30; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
            stdout.writeln(jsonEncode({'event': 'progress', 'stage': 'decode', 'fraction': 0.5}));
          }
        }
      case 'analyse':
        // progress of another command's stage does not keep analyse alive
        for (var i = 1; i < 30; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          stdout.writeln(jsonEncode({'event': 'progress', 'stage': 'download', 'fraction': i / 30}));
        }
      case 'youtube_search':
        break; // never answers
      case 'cancel':
        File(${jsonEncode(cancelMarker)}).writeAsStringSync('cancel', mode: FileMode.append);
        stdout.writeln(jsonEncode({'id': id, 'ok': true, 'cancelled': true}));
    }
  }
}
''');
    });

    EngineClient client({Duration idle = const Duration(milliseconds: 400)}) {
      final c = EngineClient(
        executable: Platform.resolvedExecutable,
        arguments: [script],
        loadTimeout: idle,
        analyseTimeout: idle,
        defaultTimeout: const Duration(milliseconds: 400),
        searchTimeout: const Duration(milliseconds: 400),
      );
      addTearDown(c.dispose);
      return c;
    }

    test('a long load that keeps reporting progress does not time out', () async {
      final c = client();
      await c.hello();
      final r = await c.loadFile('slow.wav', destDir: tmp.path);
      expect(r.duration, 125.0);
      expect(File(cancelMarker).existsSync(), isFalse);
    });

    test('a job without progress times out and the engine gets a cancel', () async {
      final c = client();
      await c.hello();
      await expectLater(
        c.loadFile('stuck.wav', destDir: tmp.path),
        throwsA(isA<EngineError>().having((e) => e.code, 'code', 'timeout')),
      );
      await expectLater(c.analyse(), throwsA(isA<EngineError>().having((e) => e.code, 'code', 'timeout')));
      // the mock handles one line at a time: its stuck jobs end before it reads each cancel
      String sent() => File(cancelMarker).existsSync() ? File(cancelMarker).readAsStringSync() : '';
      for (var i = 0; i < 200 && sent() != 'cancelcancel'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(sent(), 'cancelcancel');
    });

    test('a search timeout sends no cancel (it holds no job slot)', () async {
      final c = client();
      await c.hello();
      await expectLater(c.searchYouTube('x'), throwsA(isA<EngineError>().having((e) => e.code, 'code', 'timeout')));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(File(cancelMarker).existsSync(), isFalse);
    });

    test('ProgressWatchdog counts only new progress of the command\'s own stages', () {
      var now = Duration.zero;
      final dog = ProgressWatchdog('analyse', idle: const Duration(seconds: 10), clock: () => now);
      now = const Duration(seconds: 9);
      expect(dog.note(const ProgressEvent(stage: EngineProgressStage.download, fraction: 0.5)), isFalse);
      expect(dog.note(const ProgressEvent(stage: EngineProgressStage.analyse, fraction: 0.1)), isTrue);
      now = const Duration(seconds: 18);
      expect(dog.expired, isFalse);
      expect(dog.note(const ProgressEvent(stage: EngineProgressStage.analyse, fraction: 0.1)), isFalse);
      expect(dog.note(const ProgressEvent(stage: EngineProgressStage.melody, fraction: 0.0)), isTrue);
      now = const Duration(seconds: 27, milliseconds: 999);
      expect(dog.expired, isFalse);
      expect(dog.remaining, const Duration(milliseconds: 1));
      now = const Duration(seconds: 28);
      expect(dog.expired, isTrue);
      expect(idleTimeoutFor('youtube_search'), isNull);
      expect(idleTimeoutFor('load'), const Duration(seconds: 120));
      expect(idleTimeoutFor('band'), const Duration(seconds: 240));
    });

    test('capture_stop and set_mix get 6 s per minute of audio on top', () {
      expect(requestTimeout('capture_stop', null), const Duration(seconds: 180));
      expect(requestTimeout('capture_stop', 600), const Duration(seconds: 240));
      expect(requestTimeout('set_mix', 7200), const Duration(seconds: 90 + 720));
      expect(requestTimeout('set_mix', 1e9), const Duration(seconds: 90 + 720));
      expect(requestTimeout('set_mix', double.nan), const Duration(seconds: 90));
      expect(requestTimeout('hello', 600), const Duration(seconds: 30));
    });
  });

  group('CR L6 findYouTubeUrl', () {
    test('is linear on long runs of brackets', () {
      final sw = Stopwatch()..start();
      expect(findYouTubeUrl('${')' * 100000}a'), isNull);
      expect(findYouTubeUrl('${'(' * 100000} '), isNull);
      expect(sw.elapsed, lessThan(const Duration(seconds: 1)));
      expect(findYouTubeUrl('look: <https://youtu.be/dQw4w9WgXcQ>, ok'), 'https://www.youtube.com/watch?v=dQw4w9WgXcQ');
      expect(findYouTubeUrl('("https://youtu.be/dQw4w9WgXcQ");'), 'https://www.youtube.com/watch?v=dQw4w9WgXcQ');
    });
  });

  group('agy L4 loop bounds', () {
    test('Infinity is refused by both engines', () async {
      final fake = FakeEngine();
      for (final (a, b) in [(0.0, double.infinity), (double.negativeInfinity, 1.0), (double.nan, 1.0)]) {
        await expectLater(fake.setLoop(a, b), throwsArgumentError);
        await expectLater(EngineClient(executable: '/nonexistent').setLoop(a, b), throwsArgumentError);
      }
    });
  });

  group('agy L5 i18n', () {
    test('a filled-in value is never substituted again', () {
      expect(trf('{0} and {1}', ['{1}', 'B']), '{1} and B');
    });
  });

  group('agy-r1 NM2 AskRunner cancel', () {
    test('a cancel while the helpers are probed stops this Ask', () async {
      var asked = 0;
      final ai = ChordsAi(
        environment: const {'HOME': '/nonexistent'},
        sharedSettingsFile: '/nonexistent/settings.json',
        statesOverride: () async {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          return [
            {'id': 'pi', 'signed_in': true},
          ];
        },
        askOverride: (_, _) async {
          asked++;
          return '{}';
        },
      );
      final f = ai.lookupSong(title: 'X');
      ai.cancel();
      await expectLater(f, throwsA(isA<AskError>().having((e) => e.message, 'message', 'cancelled')));
      expect(asked, 0);
    });

    test('a stale cancel (nothing running) never reaches a later Ask', () async {
      var asked = 0;
      final ai = ChordsAi(
        environment: const {'HOME': '/nonexistent'},
        sharedSettingsFile: '/nonexistent/settings.json',
        statesOverride: () async => [
          {'id': 'pi', 'signed_in': true},
        ],
        askOverride: (_, _) async {
          asked++;
          return 'not json';
        },
      );
      ai.cancel();
      await expectLater(ai.lookupSong(title: 'X'), throwsA(isA<FormatException>()));
      expect(asked, 1);
    });

    test('a second Ask while one runs is refused, the first is not disturbed', () async {
      final gate = Completer<void>();
      final ai = ChordsAi(
        environment: const {'HOME': '/nonexistent'},
        sharedSettingsFile: '/nonexistent/settings.json',
        statesOverride: () async => [
          {'id': 'pi', 'signed_in': true},
        ],
        askOverride: (_, _) async {
          await gate.future;
          return 'x';
        },
      );
      final first = ai.guitarCoach(question: 'q');
      await expectLater(ai.guitarCoach(question: 'q2'), throwsA(isA<AskError>()));
      gate.complete();
      expect((await first).answer, 'x');
    });
  });

  group('agy-r1 NM3 helper exit code', () {
    test('a helper that fails with its error on stdout is no answer', () async {
      if (whichCommand('setsid') == null || whichCommand('prlimit') == null) return;
      final t = _temp('chords-nm3-');
      final bin = Directory(p.join(t.path, 'bin'))..createSync();
      final pi = File(p.join(bin.path, 'pi'))
        ..writeAsStringSync('#!/bin/sh\necho "Error: rate limit reached"\nexit 3\n');
      Process.runSync('chmod', ['755', pi.path]);
      final env = {'PATH': '${bin.path}:/usr/bin:/bin', 'HOME': t.path};
      final runner = AskRunner(home: t.path, environment: env);
      await expectLater(
        runner.run('pi', 'hello'),
        throwsA(isA<AskError>().having((e) => e.message, 'message', allOf(contains('exit 3'), contains('rate limit')))),
      );
      pi.writeAsStringSync('#!/bin/sh\necho "fine answer"\n');
      expect((await runner.run('pi', 'hello')).trim(), 'fine answer');
    });
  });

  group('Ask AI rule (three-state ai_enabled + token hint)', () {
    test('aiEffective: absent/null = automatic, a bool is the user\'s choice', () {
      expect(aiEffective(null, const []), isFalse);
      expect(aiEffective(null, const ['pi']), isTrue);
      expect(aiEffective(false, const ['pi']), isFalse);
      expect(aiEffective(true, const []), isTrue);
      expect(aiEffective('yes', const ['pi']), isTrue, reason: 'a broken value counts as automatic');
      expect(readyHelperIds([
        {'id': 'pi', 'signed_in': true},
        {'id': 'claude', 'signed_in': false},
        {'id': 3, 'signed_in': true},
      ]), ['pi']);
    });

    test('defaults and validation', () {
      expect(aiSettingDefaults, {'ai_enabled': null, 'ai_token_hint': true});
      expect(validAiSetting('ai_enabled', null), isTrue);
      expect(validAiSetting('ai_enabled', false), isTrue);
      expect(validAiSetting('ai_enabled', 'auto'), isFalse);
      expect(validAiSetting('ai_token_hint', true), isTrue);
      expect(validAiSetting('ai_token_hint', null), isFalse);
      expect(validAiSetting('ai_token_hint', 1), isFalse);
    });

    test('ChordsAi refuses to ask when the user switched AI off; automatic asks when a helper is ready', () async {
      Object? setting = false;
      var asked = 0;
      final ai = ChordsAi(
        environment: const {'HOME': '/nonexistent'},
        sharedSettingsFile: '/nonexistent/settings.json',
        aiEnabled: () => setting,
        statesOverride: () async => [
          {'id': 'pi', 'signed_in': true},
        ],
        askOverride: (_, _) async {
          asked++;
          return 'answer';
        },
      );
      await expectLater(ai.guitarCoach(question: 'q'), throwsA(isA<AskError>()));
      expect(asked, 0);
      setting = null;
      expect((await ai.guitarCoach(question: 'q')).answer, 'answer');
    });
  });
}
