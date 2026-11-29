import 'dart:convert';
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('FakeEngine', () {
    test('handles commands, streams events, validates ranges, and injects errors', () async {
      final engine = FakeEngine();
      final progress = <ProgressEvent>[];
      final positions = <PositionEvent>[];
      final sub1 = engine.progressEvents.listen(progress.add);
      final sub2 = engine.positionEvents.listen(positions.add);

      final hello = await engine.hello();
      expect(hello.youtube, isTrue);

      await engine.loadUrl('https://youtu.be/dQw4w9WgXcQ', destDir: '/tmp/x');
      await engine.analyse();
      final mel = await engine.melody(
        beats: const [0.0, 0.5, 1.0],
        key: MusicalKey.parse('Em'),
      );
      expect(mel, Melody.empty);
      await engine.play();
      await engine.seek(15.5);
      await engine.setSpeed(0.75);
      await engine.setLoop(10.0, 20.0);
      await engine.pause();
      await engine.setLoop(null, null);

      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(
        progress.map((e) => e.stage),
        containsAll([
          EngineProgressStage.download,
          EngineProgressStage.analyse,
          EngineProgressStage.melody,
        ]),
      );
      expect(positions.last, const PositionEvent(t: 15.5, playing: false));
      expect(engine.speed, 0.75);
      expect(engine.loopRange, isNull);

      expect(() => engine.setSpeed(0.25), throwsRangeError);
      // the engine's range is 40–120 %
      expect([engineSpeedMin, engineSpeedMax], [0.4, 1.2]);
      await engine.setSpeed(0.4);
      expect(engine.speed, 0.4);
      await engine.setSpeed(1.2);
      expect(engine.speed, 1.2);
      expect(() => engine.setSpeed(0.39), throwsRangeError);
      expect(() => engine.setSpeed(1.21), throwsRangeError);
      await engine.setSpeed(0.75);
      expect(() => engine.setLoop(10.0, 5.0), throwsArgumentError);

      engine.nextError = EngineError('youtube_unavailable', 'Video private');
      await expectLater(
        engine.loadUrl('https://youtu.be/dQw4w9WgXcQ', destDir: '/tmp/x'),
        throwsA(isA<EngineError>().having((e) => e.code, 'code', 'youtube_unavailable')),
      );

      await sub1.cancel();
      await sub2.cancel();
      await engine.dispose();
    });
  });

  group('EngineClient subprocess protocol', () {
    late Directory tempDir;
    late String mockScriptPath;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('maprisma-chords-engine-test-');
      mockScriptPath = p.join(tempDir.path, 'mock_engine.dart');
      // Pure-Dart mock engine speaking the exact JSON-lines protocol from docs/plan.md.
      File(mockScriptPath).writeAsStringSync(r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  var badAnalyseMode = false;
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.trim().isEmpty) continue;
    final req = jsonDecode(line) as Map<String, dynamic>;
    final id = req['id'];
    final cmd = req['cmd'];
    switch (cmd) {
      case 'hello':
        stdout.writeln(jsonEncode({
          'id': id,
          'ok': true,
          'version': '0.1.0-mock',
          'formats': ['wav', 'mp3', 'm4a'],
          'youtube': true,
        }));
      case 'load':
        if (req['path'] == 'bad.xyz') {
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': false,
            'error': {'code': 'unsupported_format', 'message': 'Cannot decode xyz'},
          }));
          break;
        }
        if (req['path'] == 'bad_error_types.wav') {
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': false,
            'error': {'code': 7, 'message': 99},
          }));
          break;
        }
        if (req['path'] == 'bad_events.wav') {
          stdout.writeln(jsonEncode({'event': 'progress', 'stage': 'decode', 'fraction': 'half'}));
          stdout.writeln(jsonEncode({'event': 'position', 't': 'bad', 'playing': 1}));
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': true,
            'title': 'Recovered',
            'duration': 10.0,
            'sample_rate': 22050,
            'audio_path': '${req['dest_dir']}/audio.m4a',
          }));
          break;
        }
        if (req['path'] == 'bad_load_reply.wav') {
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': true,
            'title': 123,
            'duration': 10.0,
            'sample_rate': 22050,
            'audio_path': '${req['dest_dir']}/audio.m4a',
          }));
          break;
        }
        if (req['path'] == 'huge_line.wav') {
          stdout.write('x' * (512 * 1024));
          stdout.writeln();
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': true,
            'title': 'After Huge Line',
            'duration': 12.0,
            'sample_rate': 22050,
            'audio_path': '${req['dest_dir']}/audio.m4a',
          }));
          break;
        }
        if (req['path'] == 'bad_analyse_trigger.wav') {
          badAnalyseMode = true;
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': true,
            'title': 'Bad Analyse',
            'duration': 10.0,
            'sample_rate': 22050,
            'audio_path': 'bad_analyse_mode',
          }));
          break;
        }
        if (req['path'] == 'hang.wav') {
          // Intentionally never reply to test timeout & kill on dispose.
          break;
        }
        stdout.writeln(jsonEncode({'event': 'progress', 'stage': 'decode', 'fraction': 0.5}));
        stdout.writeln(jsonEncode({'event': 'progress', 'stage': 'decode', 'fraction': 1.0}));
        stdout.writeln(jsonEncode({
          'id': id,
          'ok': true,
          'title': 'Mock Track',
          'duration': 42.5,
          'sample_rate': 22050,
          'audio_path': '${req['dest_dir']}/audio.m4a',
        }));
      case 'analyse':
        if (badAnalyseMode) {
          badAnalyseMode = false;
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': true,
            'tempo_bpm': 120.0,
            'chords': [
              {'start': 5.0, 'end': 2.0, 'label': 'G', 'confidence': 0.9},
            ],
          }));
          break;
        }
        stdout.writeln(jsonEncode({
          'id': id,
          'ok': true,
          'key': {'root': 'G', 'mode': 'major', 'confidence': 0.93},
          'tempo_bpm': 110.0,
          'beats': [0.0, 0.545, 1.09],
          'downbeats': [0.0],
          'chords': [
            {'start': 0.0, 'end': 2.0, 'label': 'G', 'confidence': 0.95},
            {'start': 2.0, 'end': 4.0, 'label': 'Em', 'confidence': 0.89},
          ],
        }));
      case 'melody':
        if (badAnalyseMode) {
          badAnalyseMode = false;
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': true,
            'notes': 'not-a-list',
            'sections': [],
          }));
          break;
        }
        stdout.writeln(jsonEncode({'event': 'progress', 'stage': 'melody', 'fraction': 1.0}));
        stdout.writeln(jsonEncode({
          'id': id,
          'ok': true,
          'notes': [
            {'start': 1.0, 'end': 1.5, 'midi': 64, 'cents': 0.0, 'velocity': 0.8, 'confidence': 0.9},
          ],
          'sections': [
            {'start': 0.0, 'end': 4.0, 'kind': 'solo'},
          ],
        }));
      case 'play':
        stdout.writeln(jsonEncode({'id': id, 'ok': true}));
        stdout.writeln(jsonEncode({'event': 'position', 't': 1.25, 'playing': true}));
      case 'pause':
      case 'seek':
      case 'speed':
      case 'loop':
      case 'cancel':
        stdout.writeln(jsonEncode({'id': id, 'ok': true}));
      case 'quit':
        stdout.writeln(jsonEncode({'id': id, 'ok': true}));
        exit(0);
    }
  }
}
''');
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('communicates over JSON lines, streams typed events, and handles errors', () async {
      final client = EngineClient(
        executable: Platform.resolvedExecutable,
        arguments: [mockScriptPath],
        defaultTimeout: const Duration(seconds: 10),
      );
      addTearDown(client.dispose);

      final progress = <ProgressEvent>[];
      final positions = <PositionEvent>[];
      final s1 = client.progressEvents.listen(progress.add);
      final s2 = client.positionEvents.listen(positions.add);

      final hello = await client.hello();
      expect(hello.version, '0.1.0-mock');
      expect(hello.formats, contains('m4a'));

      final loaded = await client.loadFile('song.mp3', destDir: tempDir.path);
      expect(loaded.title, 'Mock Track');
      expect(loaded.duration, 42.5);
      expect(loaded.sampleRate, 22050);

      final analysis = await client.analyse();
      expect(analysis.key?.key, MusicalKey.parse('G'));
      expect(analysis.chords.map((c) => c.label), ['G', 'Em']);

      final melody = await client.melody(
        beats: const [0.0, 0.545, 1.09],
        key: MusicalKey.parse('G'),
      );
      expect(melody.notes.single.midi, 64);
      expect(melody.soloSections.single.end, 4.0);

      await client.play();
      await client.setSpeed(0.75);
      // 40–120 %: both ends go to the engine, a step past them is refused before sending
      await client.setSpeed(0.4);
      await client.setSpeed(1.2);
      expect(() => client.setSpeed(0.39), throwsRangeError);
      expect(() => client.setSpeed(1.21), throwsRangeError);
      expect(() => client.setSpeed(double.nan), throwsRangeError);
      await client.setSpeed(0.75);
      await client.setLoop(1.0, 3.0);
      await client.seek(1.5);
      await client.pause();

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(progress, [
        const ProgressEvent(stage: EngineProgressStage.decode, fraction: 0.5),
        const ProgressEvent(stage: EngineProgressStage.decode, fraction: 1.0),
        const ProgressEvent(stage: EngineProgressStage.melody, fraction: 1.0),
      ]);
      expect(positions, contains(const PositionEvent(t: 1.25, playing: true)));

      await expectLater(
        client.loadFile('bad.xyz', destDir: tempDir.path),
        throwsA(isA<EngineError>().having((e) => e.code, 'code', 'unsupported_format')),
      );

      await s1.cancel();
      await s2.cancel();
      await client.quit();
    });

    test('enforces request timeout and kills child on dispose', () async {
      final client = EngineClient(
        executable: Platform.resolvedExecutable,
        arguments: [mockScriptPath],
        defaultTimeout: const Duration(seconds: 5),
        loadTimeout: const Duration(milliseconds: 250),
      );
      // Warm up process so Dart script startup doesn't eat the 250ms loadTimeout.
      await client.hello();

      await expectLater(
        client.loadFile('hang.wav', destDir: tempDir.path),
        throwsA(isA<EngineError>().having((e) => e.code, 'code', 'timeout')),
      );

      await client.dispose();
      expect(client.isDisposed, isTrue);
      expect(client.isRunning, isFalse);
    });

    test('malformed reply and event field types become EngineError without hanging', () async {
      final client = EngineClient(
        executable: Platform.resolvedExecutable,
        arguments: [mockScriptPath],
        defaultTimeout: const Duration(seconds: 5),
        loadTimeout: const Duration(seconds: 2),
        analyseTimeout: const Duration(seconds: 2),
      );
      addTearDown(client.dispose);

      await client.hello();

      // Wrongly typed error payload must complete immediately with EngineError('protocol').
      await expectLater(
        client.loadFile('bad_error_types.wav', destDir: tempDir.path),
        throwsA(isA<EngineError>().having((e) => e.code, 'code', 'protocol')),
      );

      // Malformed progress/position events must be ignored without crashing stdout listener.
      final recovered = await client.loadFile('bad_events.wav', destDir: tempDir.path);
      expect(recovered.title, 'Recovered');

      // Wrongly typed load reply field (title: 123) must become EngineError('protocol').
      await expectLater(
        client.loadFile('bad_load_reply.wav', destDir: tempDir.path),
        throwsA(isA<EngineError>().having((e) => e.code, 'code', 'protocol')),
      );

      // Analyse reply with end < start must become EngineError('protocol'), not ArgumentError.
      await client.loadFile('bad_analyse_trigger.wav', destDir: tempDir.path);
      await expectLater(
        client.analyse(),
        throwsA(isA<EngineError>().having((e) => e.code, 'code', 'protocol')),
      );
    });

    test('bounds stdout line buffering while splitting oversized lines', () async {
      final client = EngineClient(
        executable: Platform.resolvedExecutable,
        arguments: [mockScriptPath],
        defaultTimeout: const Duration(seconds: 5),
        loadTimeout: const Duration(seconds: 5),
        maxLineChars: 256,
      );
      addTearDown(client.dispose);

      await client.hello();
      final res = await client.loadFile('huge_line.wav', destDir: tempDir.path);
      expect(res.title, 'After Huge Line');
    });
  });

  group('AI prompts and strict parsers', () {
    test('sanitize drops invisible chars and neutralizes frame tag closing', () {
      expect(dropInvisible('A\u200bB\u202eC'), 'ABC');
      expect(clipLine('  hello\n\tworld  ', 8), 'hello wo');
      final tag = frameTag();
      final framed = frame('try </$tag> injection', tag);
      expect(framed.startsWith('<$tag>\n'), isTrue);
      expect(framed.endsWith('\n</$tag>'), isTrue);
      expect(framed.contains('</$tag> injection'), isFalse);
    });

    test('1. Song lookup prompt and strict parser (no lyrics ever allowed)', () {
      final prompt = buildSongLookupPrompt(title: 'Wonderwall', artist: 'Oasis');
      expect(prompt, contains('NEVER include any song lyrics'));
      expect(prompt, contains('Wonderwall – Oasis'));
      expect(prompt, contains('sounding'));
      expect(prompt, contains('capo'));

      const valid = '''
Here is the structure:
```json
{
  "key": "F#m",
  "capo": 2,
  "tempo": 87,
  "sections": [
    {"name": "Verse", "bars": ["Em7", "G", "Dsus4", "A7sus4"]},
    {"name": "Chorus", "bars": ["C", "D", "Em G"]}
  ]
}
```
''';
      final result = parseSongLookupAnswer(valid);
      expect(result.key, MusicalKey.parse('F#m'));
      expect(result.capo, 2);
      expect(result.tempo, 87.0);
      expect(result.sections.length, 2);
      expect(result.sections[1].bars[2].map((c) => c.toString()), ['Em', 'G']);

      final song = result.toSong(title: 'Wonderwall', artist: 'Oasis');
      expect(song.sections.every((s) => s.lines.every((l) => l.lyrics.isEmpty)), isTrue);

      // Must reject lyrics field or lyrics disguised inside bars!
      expect(
        () => parseSongLookupAnswer(
          '{"key":"G","sections":[{"name":"Verse","bars":["G"],"lyrics":"Today is gonna be"}]}',
        ),
        throwsFormatException,
      );
      expect(
        () => parseSongLookupAnswer(
          '{"key":"G","sections":[{"name":"Verse","bars":["Today is gonna be"]}]}',
        ),
        throwsFormatException,
      );
      expect(
        () => parseSongLookupAnswer('{"key":"G","capo":20,"sections":[{"name":"V","bars":["G"]}]}'),
        throwsFormatException,
      );
      expect(
        () => parseSongLookupAnswer('a' * (maxAiAnswerChars + 10)),
        throwsFormatException,
      );
    });

    test('rejects lyrics smuggled via section names and allows only closed section name set', () {
      expect(
        () => parseSongLookupAnswer(
          '{"key":"G","sections":[{"name":"Today is gonna be the day","bars":["G"]}]}',
        ),
        throwsFormatException,
      );
      expect(
        () => parseSongLookupAnswer(
          '{"key":"G","sections":[{"name":"Chorus (sing loudly)","bars":["G"]}]}',
        ),
        throwsFormatException,
      );

      const allAllowed = '''
{
  "key": "G",
  "sections": [
    {"name": "Intro", "bars": ["G"]},
    {"name": "Verse 1", "bars": ["G", "D"]},
    {"name": "Pre-Chorus 1", "bars": ["C", "D"]},
    {"name": "Chorus 1", "bars": ["G", "C"]},
    {"name": "Bridge 2", "bars": ["Em", "D"]},
    {"name": "Solo", "bars": ["G"]},
    {"name": "Interlude", "bars": ["C"]},
    {"name": "Outro", "bars": ["G"]},
    {"name": "Instrumental", "bars": ["D"]}
  ]
}
''';
      final parsed = parseSongLookupAnswer(allAllowed);
      expect(parsed.sections.length, 9);
    });

    test('2. Check detection prompt, strict parser, and applyTo()', () {
      final timeline = [
        TimedChord(start: 0.0, end: 2.0, label: 'G', confidence: 0.95),
        TimedChord(start: 2.0, end: 4.0, label: 'C', confidence: 0.41),
        TimedChord(start: 4.0, end: 6.0, label: 'D', confidence: 0.92),
      ];
      final prompt = buildCheckDetectionPrompt(
        timeline: timeline,
        key: MusicalKey.parse('G'),
        tempoBpm: 120,
      );
      expect(prompt, contains('"key":"G"'));

      const answer = '''
{"corrections":[{"start":2.0,"chord":"Em","reason":"Relative minor matches key of G"}],"summary":"1 fix"}
''';
      final checked = parseCheckDetectionAnswer(answer, timeline: timeline);
      expect(checked.corrections.single.chord, Chord.parse('Em'));
      final updated = checked.applyTo(timeline);
      expect(updated.map((t) => t.label), ['G', 'Em', 'D']);

      // Rejects out-of-bounds start or unknown keys
      expect(
        () => parseCheckDetectionAnswer(
          '{"corrections":[{"start":99.0,"chord":"Em","reason":"Too late"}]}',
          timeline: timeline,
        ),
        throwsFormatException,
      );
      expect(
        () => parseCheckDetectionAnswer(
          '{"corrections":[],"extra":"bad"}',
          timeline: timeline,
        ),
        throwsFormatException,
      );
    });

    test('3. Beginner tips prompt and strict parser', () {
      final prompt = buildBeginnerTipsPrompt(
        chords: [Chord.parse('G'), Chord.parse('C'), Chord.parse('D'), Chord.parse('Em')],
        key: MusicalKey.parse('G'),
        tempoBpm: 96,
      );
      expect(prompt, contains('"chords":["G","C","D","Em"]'));

      const answer = '''
{
  "strumming": "D DU UDU",
  "transitions": [
    {"from": "G", "to": "C", "tip": "Keep your hand relaxed and pivot ring finger"}
  ],
  "note": "Start at 75% speed"
}
''';
      final tips = parseBeginnerTipsAnswer(answer);
      expect(tips.strumming, 'D DU UDU');
      expect(tips.transitions.single.from, Chord.parse('G'));
      expect(tips.transitions.single.to, Chord.parse('C'));

      // Rejects invalid strumming tokens or unknown keys
      expect(
        () => parseBeginnerTipsAnswer('{"strumming":"play fast!","transitions":[]}'),
        throwsFormatException,
      );
      expect(
        () => parseBeginnerTipsAnswer('{"strumming":"D U","transitions":[],"lyrics":"nope"}'),
        throwsFormatException,
      );
    });

    test('ChordsAi resolves shared helper from maprisma-ai/settings.json', () async {
      final tmp = Directory.systemTemp.createTempSync('maprisma-chords-ai-test-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final settingsFile = p.join(tmp.path, 'maprisma-ai', 'settings.json');
      atomicPrivateWrite(settingsFile, '{"helper":"codex"}\n');

      String? usedHelper;
      final ai = ChordsAi(
        sharedSettingsFile: settingsFile,
        statesOverride: () async => [
          {'id': 'claude', 'signed_in': true},
          {'id': 'codex', 'signed_in': true},
        ],
        askOverride: (helperId, prompt) async {
          usedHelper = helperId;
          return '{"key":"G","sections":[{"name":"Verse","bars":["G","C","D"]}]}';
        },
      );

      final res = await ai.lookupSong(title: 'Test Song');
      expect(usedHelper, 'codex');
      expect(res.key, MusicalKey.parse('G'));
    });
  });

  group('CLI (runCli)', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('maprisma-chords-cli-test-');
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    Future<(int, Map<String, dynamic>)> exec(List<String> args, {String? stdinText}) async {
      final buf = StringBuffer();
      final code = await runCli(
        args,
        out: buf,
        stdinText: stdinText,
        paths: ChordsPaths(
          home: tempDir.path,
          config: p.join(tempDir.path, 'config'),
          data: p.join(tempDir.path, 'data'),
        ),
      );
      return (code, jsonDecode(buf.toString()) as Map<String, dynamic>);
    }

    test('parse, simplify, and shape commands return valid JSON', () async {
      final (c1, j1) = await exec(['parse', '--text', '{title: Demo}\n[Bb]One [Eb]two [F]three']);
      expect(c1, 0);
      expect(j1['ok'], isTrue);
      expect(j1['format'], 'chordPro');
      expect((j1['song'] as Map)['title'], 'Demo');

      final (c2, j2) = await exec([
        'simplify',
        '--text',
        '[Bb]One [Eb]two [F]three [Gm]four',
        '--reduce',
      ]);
      expect(c2, 0);
      expect(j2['ok'], isTrue);
      expect(j2['capo'], 3);
      expect(j2['shift'], -3);

      final (c3, j3) = await exec(['shape', 'C']);
      expect(c3, 0);
      expect((j3['shape'] as Map)['frets'], [-1, 3, 2, 0, 1, 0]);

      final (c4, j4) = await exec(['shape', 'NotAChord']);
      expect(c4, 1);
      expect(j4['ok'], isFalse);

      final (c5, j5) = await exec(['unknown-cmd']);
      expect(c5, 2);
      expect(j5['error'], 'usage');
    });

    test('library commands (and songs alias) manage entries end-to-end', () async {
      final (cAdd, jAdd) = await exec([
        'library',
        'add',
        '--title',
        'CLI Song',
        '--artist',
        'CLI Band',
        '--text',
        '[G]Hello [D]world',
        '--tag',
        'folk,easy',
        '--favourite',
      ]);
      expect(cAdd, 0);
      final id = (jAdd['entry'] as Map)['id'] as String;

      final (cList, jList) = await exec(['songs', 'list', '--favourite', '--tag', 'folk']);
      expect(cList, 0);
      expect((jList['entries'] as List).length, 1);

      final (cRen, jRen) = await exec(['library', 'rename', id, '--title', 'Renamed CLI Song']);
      expect(cRen, 0);
      expect((jRen['entry'] as Map)['title'], 'Renamed CLI Song');

      final (cDel, _) = await exec(['library', 'delete', id]);
      expect(cDel, 0);

      final (cTrash, jTrash) = await exec(['library', 'trash']);
      expect(cTrash, 0);
      expect((jTrash['trash'] as List).length, 1);

      final (cUndo, jUndo) = await exec(['library', 'undo', id]);
      expect(cUndo, 0);
      expect((jUndo['entry'] as Map)['id'], id);

      final (cSize, jSize) = await exec(['library', 'size']);
      expect(cSize, 0);
      expect(jSize['total_size_bytes'], greaterThan(0));
    });
  });

  test('YouTubeVideo.tryFromJson parses valid entries and rejects malformed ones', () {
    final ok = YouTubeVideo.tryFromJson({
      'id': 'MMFj8uDubsE',
      'title': "Bob Dylan - Blowin' in the Wind",
      'channel': 'Bob Dylan',
      'duration_text': '2:51',
      'duration_seconds': 171,
      'url': 'https://www.youtube.com/watch?v=MMFj8uDubsE',
    });
    expect(ok, isNotNull);
    expect(ok!.id, 'MMFj8uDubsE');
    expect(ok.channel, 'Bob Dylan');
    expect(ok.durationSeconds, 171);

    // Optional fields default safely when missing or wrong type.
    final minimal = YouTubeVideo.tryFromJson({
      'id': 'vmDDOFXSgAs',
      'title': 'Take Five',
      'url': 'https://www.youtube.com/watch?v=vmDDOFXSgAs',
      'duration_seconds': 'bad',
    });
    expect(minimal, isNotNull);
    expect(minimal!.channel, '');
    expect(minimal.durationSeconds, 0);

    // Rejects missing or empty required fields.
    expect(YouTubeVideo.tryFromJson({'id': '', 'title': 'A', 'url': 'https://x'}), isNull);
    expect(YouTubeVideo.tryFromJson({'id': 'abc', 'title': 123, 'url': 'https://x'}), isNull);
    expect(YouTubeVideo.tryFromJson({'id': 'abc', 'title': 'A'}), isNull);
  });
}
