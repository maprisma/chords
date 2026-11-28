import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('BandAnalysis models & bass tab mapping', () {
    test('BassNote, DrumHit, and BandAnalysis round-trip cleanly through JSON', () {
      final band = BandAnalysis(
        isBand: true,
        instruments: const ['chords', 'solo', 'bass', 'drums'],
        bass: [
          BassNote(start: 0.5, end: 1.0, midi: 40, velocity: 0.82, confidence: 0.76),
          BassNote(start: 1.0, end: 1.5, midi: 33, velocity: 0.74, confidence: 0.81),
        ],
        drums: [
          DrumHit(time: 0.5, kind: DrumKind.kick, velocity: 0.9),
          DrumHit(time: 0.75, kind: DrumKind.hat, velocity: 0.5),
          DrumHit(time: 1.0, kind: DrumKind.snare, velocity: 0.85),
        ],
      );

      final parsed = BandAnalysis.fromJson(band.toJson());
      expect(parsed, band);
      expect(parsed.hashCode, band.hashCode);
      expect(parsed.hasBass, isTrue);
      expect(parsed.hasDrums, isTrue);

      final analysis = AnalysisResult(
        key: DetectedKey(key: MusicalKey.parse('Em'), confidence: 0.85),
        tempoBpm: 120,
        chords: [TimedChord(start: 0, end: 2, label: 'Em', confidence: 0.9)],
        melody: Melody.empty,
        band: band,
      );
      final roundTrip = AnalysisResult.fromJson(analysis.toJson());
      expect(roundTrip, analysis);
      expect(roundTrip.band, band);
    });

    test('rejects invalid BassNote, DrumHit, and BandAnalysis JSON payloads', () {
      expect(() => BassNote(start: 2, end: 1, midi: 40), throwsArgumentError);
      expect(() => BassNote(start: 0, end: 1, midi: 128), throwsRangeError);
      expect(() => BassNote(start: 0, end: 1, midi: 40, velocity: 1.5), throwsArgumentError);
      expect(
        () => BassNote.fromJson({'start': 0, 'end': 1, 'midi': '40'}),
        throwsFormatException,
      );
      expect(
        () => DrumHit.fromJson({'time': 0.5, 'kind': 'cowbell'}),
        throwsFormatException,
      );
      expect(
        () => BandAnalysis.fromJson({'is_band': 'yes'}),
        throwsFormatException,
      );
      expect(
        () => BandAnalysis.fromJson({'instruments': [123]}),
        throwsFormatException,
      );
    });

    test('mapBassTab maps E1..G3 onto 4-string bass preferring low frets and continuity', () {
      final notes = [
        BassNote(start: 0.0, end: 0.5, midi: 28), // open E1 -> string 0 fret 0
        BassNote(start: 0.5, end: 1.0, midi: 33), // open A1 -> string 1 fret 0
        BassNote(start: 1.0, end: 1.5, midi: 35), // B1 -> string 1 fret 2
        BassNote(start: 1.5, end: 2.0, midi: 40), // E2 -> string 2 fret 2 (close to fret 2)
      ];
      final tab = mapBassTab(notes);
      expect(tab.length, 4);
      expect((tab[0].string, tab[0].fret), (0, 0));
      expect((tab[1].string, tab[1].fret), (1, 0));
      expect((tab[2].string, tab[2].fret), (1, 2));
      expect((tab[3].string, tab[3].fret), (2, 2));

      // Transposition shifts target MIDI pitch.
      final up2 = mapBassTab([BassNote(start: 0, end: 0.5, midi: 28)], transpose: 2);
      expect((up2.single.string, up2.single.fret), (0, 2));
    });
  });

  group('Engine band command', () {
    test('FakeEngine.band returns BandAnalysis and emits band progress', () async {
      final engine = FakeEngine();
      final stages = <EngineProgressStage>[];
      final sub = engine.progressEvents.listen((e) => stages.add(e.stage));
      await engine.loadFile('demo.wav', destDir: '/tmp');
      final b = await engine.band(beats: const [0.0, 0.5, 1.0]);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(b, BandAnalysis.empty);
      expect(stages, contains(EngineProgressStage.band));
      await sub.cancel();
      await engine.dispose();
    });

    test('EngineClient.band round-trips over JSON lines and rejects malformed replies', () async {
      final tmp = Directory.systemTemp.createTempSync('maprisma-band-test-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final script = p.join(tmp.path, 'mock_band_engine.dart');
      File(script).writeAsStringSync(r'''
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  var failNextBand = false;
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.trim().isEmpty) continue;
    final req = jsonDecode(line) as Map<String, dynamic>;
    final id = req['id'];
    switch (req['cmd']) {
      case 'hello':
        stdout.writeln(jsonEncode({'id': id, 'ok': true, 'version': '0.2', 'formats': ['wav'], 'youtube': true}));
      case 'band':
        if (failNextBand) {
          stdout.writeln(jsonEncode({'id': id, 'ok': true, 'is_band': 'bad'}));
          break;
        }
        failNextBand = true;
        stdout.writeln(jsonEncode({'event': 'progress', 'stage': 'band', 'fraction': 1.0}));
        stdout.writeln(jsonEncode({
          'id': id,
          'ok': true,
          'is_band': true,
          'instruments': ['chords', 'bass', 'drums'],
          'bass': [{'start': 0.5, 'end': 1.0, 'midi': 40, 'velocity': 0.8, 'confidence': 0.9}],
          'drums': [{'time': 0.5, 'kind': 'kick', 'velocity': 0.9}],
        }));
      case 'quit':
        stdout.writeln(jsonEncode({'id': id, 'ok': true}));
        exit(0);
    }
  }
}
''');

      final client = EngineClient(
        executable: Platform.resolvedExecutable,
        arguments: [script],
        defaultTimeout: const Duration(seconds: 5),
      );
      addTearDown(client.dispose);

      final stages = <EngineProgressStage>[];
      final sub = client.progressEvents.listen((e) => stages.add(e.stage));
      await client.hello();
      final res = await client.band(beats: const [0.5, 1.0]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(res.isBand, isTrue);
      expect(res.instruments, ['chords', 'bass', 'drums']);
      expect(res.bass.single.midi, 40);
      expect(res.drums.single.kind, DrumKind.kick);
      expect(stages, contains(EngineProgressStage.band));

      await expectLater(
        client.band(),
        throwsA(isA<EngineError>().having((e) => e.code, 'code', 'protocol')),
      );

      await sub.cancel();
      await client.quit();
    });
  });
}
