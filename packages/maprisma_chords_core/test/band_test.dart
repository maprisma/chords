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

    test('Melody per-instrument JSON round-trip & mapViolinNotes', () {
      final mel = Melody(
        instruments: const ['guitar1', 'guitar2', 'violin', 'saxophone', 'trumpet'],
        notes: [
          MelodyNote(start: 0.0, end: 0.5, midi: 64, instrument: 'guitar1'),
          MelodyNote(start: 1.0, end: 1.5, midi: 67, instrument: 'guitar2'),
          MelodyNote(start: 2.0, end: 2.5, midi: 76, instrument: 'violin'),
          MelodyNote(start: 3.0, end: 3.5, midi: 62, instrument: 'saxophone'),
          MelodyNote(start: 4.0, end: 4.5, midi: 72, instrument: 'trumpet'),
        ],
        sections: [
          MelodySection(start: 0.0, end: 2.0, kind: MelodySectionKind.solo, instrument: 'guitar1'),
          MelodySection(start: 2.0, end: 5.0, kind: MelodySectionKind.solo, instrument: 'violin'),
        ],
      );
      final parsed = Melody.fromJson(mel.toJson());
      expect(parsed, mel);
      expect(parsed.instruments, ['guitar1', 'guitar2', 'violin', 'saxophone', 'trumpet']);
      expect(parsed.notesForInstrument('violin').single.midi, 76);
      expect(parsed.notesForInstrument('saxophone').single.midi, 62);
      expect(parsed.notesForInstrument('all'), hasLength(5));

      final vn = mapViolinNotes([
        (start: 0.0, end: 0.5, midi: 55, velocity: 0.8), // open G3 -> string 0, semi 0, pos 0
        (start: 0.5, end: 1.0, midi: 69, velocity: 0.8), // open A4 -> string 2, semi 0, pos 0
        (start: 1.0, end: 1.5, midi: 76, velocity: 0.8), // open E5 -> string 3, semi 0, pos 0
        (start: 1.5, end: 2.0, midi: 84, velocity: 0.8), // C6 on E5 -> string 3, semi 8, pos 3
      ]);
      expect(vn, hasLength(4));
      expect((vn[0].string, vn[0].semitones, vn[0].position), (0, 0, 0));
      expect((vn[1].string, vn[1].semitones, vn[1].position), (2, 0, 0));
      expect((vn[2].string, vn[2].semitones, vn[2].position), (3, 0, 0));
      expect((vn[3].string, vn[3].semitones, vn[3].position), (3, 8, 3));
    });

    test('ChordsAi respects helperOverride for explicit agents and local LLMs', () async {
      String? picked;
      final ai = ChordsAi(
        helperOverride: () => 'llama:gemma-4-26B-A4B-it-UD-Q4_K_M',
        statesOverride: () async => [
          {'id': 'claude', 'name': 'Claude Code', 'signed_in': true, 'installed': true, 'local': false},
          {'id': 'llama:gemma-4-26B-A4B-it-UD-Q4_K_M', 'name': 'Local LLM · gemma-4-26B-A4B-it-UD-Q4_K_M', 'signed_in': true, 'installed': true, 'local': true},
        ],
        askOverride: (id, prompt) async {
          picked = id;
          return '{"answer":"Use a capo on fret 2.","tips":["Keep thumb behind neck."]}';
        },
      );
      final res = await ai.guitarCoach(question: 'How to play F#m?');
      expect(picked, 'llama:gemma-4-26B-A4B-it-UD-Q4_K_M');
      expect(res.answer, contains('capo'));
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
