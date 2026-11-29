import 'dart:convert';
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

MelodyNote _n(
  double start,
  double end,
  int midi, {
  double cents = 0.0,
  double velocity = 0.8,
  double confidence = 0.9,
}) => MelodyNote(
  start: start,
  end: end,
  midi: midi,
  cents: cents,
  velocity: velocity,
  confidence: confidence,
);

/// Helper to build a contiguous sequence of notes spaced by [step] seconds.
List<MelodyNote> _phrase(List<int> midis, {double start = 0.0, double dur = 0.25, double gap = 0.0}) {
  final out = <MelodyNote>[];
  var t = start;
  for (final m in midis) {
    out.add(_n(t, t + dur, m));
    t += dur + gap;
  }
  return out;
}

void main() {
  group('Melody model and AnalysisResult JSON', () {
    test('round-trips MelodyNote, MelodySection, Melody, and AnalysisResult through JSON', () {
      final melody = Melody(
        notes: [
          MelodyNote(start: 1.0, end: 1.5, midi: 64, cents: -12.5, velocity: 0.75, confidence: 0.92),
          MelodyNote(start: 1.5, end: 2.0, midi: 67, cents: 8.0, velocity: 0.85, confidence: 0.88),
          MelodyNote(start: 6.0, end: 6.4, midi: 71, cents: 0.0, velocity: 0.65, confidence: 0.81),
        ],
        sections: [
          MelodySection(start: 0.0, end: 4.0, kind: MelodySectionKind.solo),
          MelodySection(start: 4.0, end: 8.0, kind: MelodySectionKind.rhythm),
        ],
      );

      final analysis = AnalysisResult(
        key: DetectedKey(key: MusicalKey.parse('Em'), confidence: 0.86),
        tempoBpm: 112.0,
        beats: const [0.0, 0.5, 1.0, 1.5, 2.0],
        downbeats: const [0.0, 2.0],
        chords: [
          TimedChord(start: 0.0, end: 2.0, label: 'Em', confidence: 0.94),
          TimedChord(start: 2.0, end: 4.0, label: 'C', confidence: 0.91),
        ],
        melody: melody,
      );

      final encoded = jsonEncode(analysis.toJson());
      final decoded = AnalysisResult.fromJson(
        Map<String, Object?>.from(jsonDecode(encoded) as Map),
      );
      expect(decoded, equals(analysis));
      expect(decoded.melody, equals(melody));
      expect(decoded.melody!.hasSolo, isTrue);
      expect(decoded.melody!.soloSections.length, 1);
      expect(decoded.melody!.notesIn(decoded.melody!.soloSections.single).length, 2);
      expect(decoded.melody!.notes.first.exactMidi, closeTo(63.875, 1e-9));
      expect(decoded.melody!.notes.first.pitchClass, 4);
    });

    test('AnalysisResult remains backward-compatible when melody is omitted or null', () {
      final withoutMelody = AnalysisResult.fromJson({
        'tempo_bpm': 120.0,
        'beats': [0.0, 0.5],
        'downbeats': [0.0],
        'chords': [
          {'start': 0.0, 'end': 1.0, 'label': 'G', 'confidence': 0.9},
        ],
      });
      expect(withoutMelody.melody, isNull);
      expect(withoutMelody.toJson().containsKey('melody'), isFalse);

      final withNullMelody = AnalysisResult.fromJson({
        'tempo_bpm': 120.0,
        'melody': null,
      });
      expect(withNullMelody.melody, isNull);
    });

    test('Melody capture level round-trips through JSON and FakeEngine passes it through', () async {
      final m = Melody(
        notes: [_n(0.5, 1.0, 64)],
        sections: [MelodySection(start: 0.0, end: 2.0, kind: MelodySectionKind.solo)],
        version: 11,
        capture: 'high',
      );
      final encoded = m.toJson();
      expect(encoded['capture'], 'high');
      final decoded = Melody.fromJson(encoded);
      expect(decoded.capture, 'high');
      expect(decoded, equals(m));
      expect(Melody.fromJson({'notes': const [], 'sections': const [], 'capture': 'invalid'}).capture, isNull);

      final fake = FakeEngine();
      await fake.analyse(capture: 'standard');
      await fake.melody(capture: 'max');
      expect(fake.commands.any((c) => c['cmd'] == 'analyse' && c['capture'] == 'standard'), isTrue);
      expect(fake.commands.any((c) => c['cmd'] == 'melody' && c['capture'] == 'max'), isTrue);
    });

    test('SongLibrary persists and reloads analysis.json with melody, and rejects corrupt files safely', () {
      final tmp = Directory.systemTemp.createTempSync('chords-melody-lib-');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final lib = SongLibrary(p.join(tmp.path, 'library'));
      final analysis = AnalysisResult(
        key: DetectedKey(key: MusicalKey.parse('Em'), confidence: 0.88),
        tempoBpm: 96.0,
        chords: [TimedChord(start: 0.0, end: 4.0, label: 'Em')],
        melody: Melody(
          notes: [_n(0.5, 1.0, 64), _n(1.0, 1.5, 67)],
          sections: [MelodySection(start: 0.0, end: 4.0, kind: MelodySectionKind.solo)],
        ),
      );

      final entry = lib.add(
        title: 'Lotus Study',
        source: SongSource(kind: SourceKind.paste),
        analysis: analysis,
      );
      expect(lib.readAnalysis(entry.id), equals(analysis));

      // Corrupt melody in analysis.json on disk -> readAnalysis returns null (no crash).
      File(p.join(lib.entryDir(entry.id), 'analysis.json')).writeAsStringSync(
        jsonEncode({
          'tempo_bpm': 96.0,
          'melody': {
            'notes': [
              {'start': 0.0, 'end': 1.0, 'midi': 999},
            ],
            'sections': [],
          },
        }),
      );
      expect(lib.readAnalysis(entry.id), isNull);
    });

    test('strict JSON parsing rejects malformed melody fields and out-of-bounds counts with FormatException', () {
      Map<String, Object?> wrap(Object? melody) => {
        'tempo_bpm': 120.0,
        'melody': melody,
      };

      // Wrong container types
      expect(() => AnalysisResult.fromJson(wrap('not-a-map')), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap([])), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': 'bad', 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [], 'sections': 'bad'})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'sections': []})), throwsFormatException);

      // Invalid note entries
      expect(() => AnalysisResult.fromJson(wrap({'notes': ['x'], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': -0.1, 'end': 1.0, 'midi': 60}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': 2.0, 'end': 1.0, 'midi': 60}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': 0.0, 'end': 1.0, 'midi': 60.5}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': 0.0, 'end': 1.0, 'midi': -1}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': 0.0, 'end': 1.0, 'midi': 128}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': 0.0, 'end': 1.0, 'midi': '60'}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': 0.0, 'end': 1.0, 'midi': 60, 'cents': 150.0}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': 0.0, 'end': 1.0, 'midi': 60, 'cents': double.nan}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': 0.0, 'end': 1.0, 'midi': 60, 'velocity': 1.5}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': 0.0, 'end': 1.0, 'midi': 60, 'velocity': -0.1}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': 0.0, 'end': 1.0, 'midi': 60, 'confidence': 2.0}], 'sections': []})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [{'start': double.infinity, 'end': 1.0, 'midi': 60}], 'sections': []})), throwsFormatException);

      // Invalid section entries
      expect(() => AnalysisResult.fromJson(wrap({'notes': [], 'sections': [42]})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [], 'sections': [{'start': 0.0, 'end': 1.0, 'kind': 'chorus'}]})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [], 'sections': [{'start': 0.0, 'end': 1.0, 'kind': 'SOLO'}]})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [], 'sections': [{'start': 3.0, 'end': 1.0, 'kind': 'solo'}]})), throwsFormatException);
      expect(() => AnalysisResult.fromJson(wrap({'notes': [], 'sections': [{'start': -1.0, 'end': 1.0, 'kind': 'rhythm'}]})), throwsFormatException);

      // Bounded counts: > 20000 notes and > 4096 sections rejected
      final tooManyNotes = List<Map<String, Object?>>.generate(
        maxMelodyNotes + 1,
        (i) => {'start': i * 0.01, 'end': (i + 1) * 0.01, 'midi': 64},
      );
      expect(
        () => AnalysisResult.fromJson(wrap({'notes': tooManyNotes, 'sections': []})),
        throwsFormatException,
      );

      final tooManySections = List<Map<String, Object?>>.generate(
        maxMelodySections + 1,
        (i) => {'start': i.toDouble(), 'end': i + 1.0, 'kind': 'rhythm'},
      );
      expect(
        () => AnalysisResult.fromJson(wrap({'notes': [], 'sections': tooManySections})),
        throwsFormatException,
      );
    });

    test('EngineClient.analyse parses valid melody and converts malformed melody to EngineError(protocol)', () async {
      final tmp = Directory.systemTemp.createTempSync('chords-melody-engine-');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final scriptPath = p.join(tmp.path, 'mock_engine.dart');
      File(scriptPath).writeAsStringSync(r'''
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  var mode = 'good';
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.trim().isEmpty) continue;
    final req = jsonDecode(line) as Map<String, dynamic>;
    final id = req['id'];
    switch (req['cmd']) {
      case 'load':
        mode = (req['path'] as String?) ?? 'good';
        stdout.writeln(jsonEncode({
          'id': id,
          'ok': true,
          'duration': 10.0,
          'sample_rate': 22050,
          'audio_path': '/tmp/a.wav',
        }));
      case 'analyse':
        if (mode == 'bad_kind') {
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': true,
            'tempo_bpm': 120.0,
            'melody': {
              'notes': [],
              'sections': [{'start': 0.0, 'end': 4.0, 'kind': 'unknown'}],
            },
          }));
        } else if (mode == 'bad_midi') {
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': true,
            'tempo_bpm': 120.0,
            'melody': {
              'notes': [{'start': 0.0, 'end': 0.5, 'midi': 200}],
              'sections': [],
            },
          }));
        } else if (mode == 'bad_type') {
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': true,
            'tempo_bpm': 120.0,
            'melody': 'not-an-object',
          }));
        } else {
          stdout.writeln(jsonEncode({
            'id': id,
            'ok': true,
            'key': {'root': 'E', 'mode': 'minor', 'confidence': 0.9},
            'tempo_bpm': 100.0,
            'beats': [0.0, 0.6, 1.2, 1.8],
            'downbeats': [0.0],
            'chords': [{'start': 0.0, 'end': 4.0, 'label': 'Em', 'confidence': 0.95}],
            'melody': {
              'notes': [
                {'start': 0.0, 'end': 0.6, 'midi': 64, 'cents': -5.0, 'velocity': 0.8, 'confidence': 0.91},
                {'start': 0.6, 'end': 1.2, 'midi': 67, 'cents': 4.0, 'velocity': 0.85, 'confidence': 0.89},
              ],
              'sections': [
                {'start': 0.0, 'end': 4.0, 'kind': 'solo'},
              ],
            },
          }));
        }
      case 'quit':
        stdout.writeln(jsonEncode({'id': id, 'ok': true}));
        exit(0);
      default:
        stdout.writeln(jsonEncode({'id': id, 'ok': true}));
    }
  }
}
''');

      final client = EngineClient(
        executable: Platform.resolvedExecutable,
        arguments: [scriptPath],
        defaultTimeout: const Duration(seconds: 10),
      );
      addTearDown(client.dispose);

      // Valid melody reply
      await client.loadFile('good', destDir: tmp.path);
      final ok = await client.analyse();
      expect(ok.melody, isNotNull);
      expect(ok.melody!.notes.length, 2);
      expect(ok.melody!.notes.first.midi, 64);
      expect(ok.melody!.sections.single.kind, MelodySectionKind.solo);

      // Malformed melody replies -> EngineError('protocol') without hanging
      for (final mode in const ['bad_kind', 'bad_midi', 'bad_type']) {
        await client.loadFile(mode, destDir: tmp.path);
        await expectLater(
          client.analyse(),
          throwsA(isA<EngineError>().having((e) => e.code, 'code', 'protocol')),
          reason: 'mode $mode should throw EngineError(protocol)',
        );
      }

      // Client remains healthy after protocol errors
      await client.loadFile('good', destDir: tmp.path);
      final recovered = await client.analyse();
      expect(recovered.melody!.notes.length, 2);
    });
  });

  group('TabMapper.map', () {
    test('handles empty input', () {
      expect(TabMapper.map(const []), isEmpty);
      expect(TabMapper.map(const [], capo: 3, beginner: false), isEmpty);
    });

    test('every mapped playable note is within string/fret bounds and sounds exact midi across all capos and tunings', () {
      final tunings = [
        standardGuitarTuning,
        const [38, 45, 50, 55, 59, 64], // Drop D
        const [38, 45, 50, 55, 57, 62], // DADGAD
      ];

      for (final tuning in tunings) {
        for (var capo = 0; capo <= 12; capo += 3) {
          final lowMidi = tuning.reduce((a, b) => a < b ? a : b) + capo;
          final highMidi = tuning.reduce((a, b) => a > b ? a : b) + capo + 15;
          final notes = _phrase([for (var m = lowMidi; m <= highMidi; m++) m], dur: 0.2);

          for (final beginner in const [true, false]) {
            final mapped = TabMapper.map(
              notes,
              tuning: tuning,
              capo: capo,
              maxFret: 15,
              beginner: beginner,
            );
            expect(mapped.length, notes.length);
            for (var i = 0; i < mapped.length; i++) {
              final tn = mapped[i];
              expect(tn.isPlayable, isTrue, reason: 'midi ${notes[i].midi} capo $capo should be playable');
              expect(tn.outOfRange, isFalse);
              expect(tn.string, inInclusiveRange(0, 5));
              expect(tn.fret, inInclusiveRange(0, 15));
              expect(
                tuning[tn.string] + capo + tn.fret,
                equals(notes[i].midi),
                reason: 'sounding pitch mismatch for $tn at capo $capo',
              );
              expect(tn.soundingMidi(tuning: tuning, capo: capo), equals(notes[i].midi));
              expect(tn.midi, equals(notes[i].midi));
              expect(tn.start, equals(notes[i].start));
              expect(tn.end, equals(notes[i].end));
            }
          }
        }
      }
    });

    test('prefers open strings and low positions in beginner mode', () {
      // E minor pentatonic across open position: E2, G2, A2, B2, D3, E3, G3, A3, B3, D4, E4
      final openRiff = _phrase([40, 43, 45, 47, 50, 52, 55, 57, 59, 62, 64], dur: 0.3);
      final mapped = TabMapper.map(openRiff, beginner: true);

      expect(mapped.every((n) => n.isPlayable), isTrue);
      // Every open string pitch (40, 45, 50, 55, 59, 64) should map to fret 0.
      final openMidis = {40, 45, 50, 55, 59, 64};
      for (final n in mapped) {
        if (openMidis.contains(n.midi)) {
          expect(n.fret, equals(0), reason: 'beginner mode should use open string for midi ${n.midi}');
        } else {
          expect(n.fret, inInclusiveRange(1, 3), reason: 'beginner mode should stay in low position');
        }
      }

      // With capo 2, the open strings become F#2(42), B2(47), E3(52), A3(57), C#4(61), F#4(66).
      final capoOpen = _phrase([42, 47, 52, 57, 61, 66], dur: 0.3);
      final mappedCapo = TabMapper.map(capoOpen, capo: 2, beginner: true);
      for (var s = 0; s < 6; s++) {
        expect(mappedCapo[s].string, equals(s));
        expect(mappedCapo[s].fret, equals(0));
        expect(mappedCapo[s].soundingMidi(capo: 2), equals(capoOpen[s].midi));
      }
    });

    test('enforces <= 4 fret span within a phrase when physically playable in one hand window', () {
      // C5(72), D5(74), E5(76), G5(79):
      // Putting all on string 5 would be frets 8, 10, 12, 15 (span 7).
      // Optimal DP stays in frets 12..15 across strings 4 & 5 (span 3 <= 4).
      final highPhrase = _phrase([72, 74, 76, 79, 76, 74, 72], dur: 0.2);
      for (final beginner in const [true, false]) {
        final mapped = TabMapper.map(highPhrase, maxFret: 15, beginner: beginner);
        final fretted = [for (final n in mapped) if (n.fret > 0) n.fret];
        final minF = fretted.reduce((a, b) => a < b ? a : b);
        final maxF = fretted.reduce((a, b) => a > b ? a : b);
        expect(maxF - minF, lessThanOrEqualTo(4), reason: 'span exceeded 4: $mapped');
      }

      // Mid-neck phrase A4(69), B4(71), C5(72), D5(74), E5(76):
      // Fits in 10..13 across strings 4 & 5 (span 3 <= 4).
      final midPhrase = _phrase([69, 71, 72, 74, 76, 74, 72, 71, 69], dur: 0.2);
      final mappedMid = TabMapper.map(midPhrase, maxFret: 15, beginner: false);
      final frettedMid = [for (final n in mappedMid) if (n.fret > 0) n.fret];
      final spanMid = frettedMid.reduce((a, b) => a > b ? a : b) - frettedMid.reduce((a, b) => a < b ? a : b);
      expect(spanMid, lessThanOrEqualTo(4), reason: 'mid phrase span exceeded 4: $mappedMid');
    });

    test('separates phrases across rests so each phrase picks its optimal hand position', () {
      // Phrase 1 in open position (0.0..1.0), then 1.0 s rest, then Phrase 2 high (2.0..3.0).
      final p1 = _phrase([40, 43, 45, 47], start: 0.0, dur: 0.25);
      final p2 = _phrase([72, 74, 76, 79], start: 2.0, dur: 0.25);
      final mapped = TabMapper.map([...p1, ...p2], beginner: true, phraseGapSeconds: 0.5);

      final first = mapped.sublist(0, 4);
      final second = mapped.sublist(4);
      expect(first.every((n) => n.fret <= 4), isTrue);
      final sFrets = [for (final n in second) n.fret];
      expect(sFrets.reduce((a, b) => a > b ? a : b) - sFrets.reduce((a, b) => a < b ? a : b), lessThanOrEqualTo(4));
    });

    test('penalises string jumps and avoids switching strings on repeated pitches', () {
      // Repeated identical pitch stays on the exact same (string, fret).
      final repeats = _phrase([60, 60, 60, 60], dur: 0.2);
      final mappedRepeats = TabMapper.map(repeats, beginner: false);
      expect(mappedRepeats.map((n) => (n.string, n.fret)).toSet().length, equals(1));

      // Stepwise melody in 5th position stays on adjacent strings (max string step <= 1).
      final scale = _phrase([57, 59, 60, 62, 64, 65, 67, 69], dur: 0.2);
      final mappedScale = TabMapper.map(scale, beginner: false);
      for (var i = 1; i < mappedScale.length; i++) {
        expect(
          (mappedScale[i].string - mappedScale[i - 1].string).abs(),
          lessThanOrEqualTo(1),
          reason: 'unexpected multi-string jump between ${mappedScale[i - 1]} and ${mappedScale[i]}',
        );
      }
    });

    test('flags out-of-range notes without crashing, preserves surrounding playable mapping, and supports dropOutOfRange', () {
      final notes = [
        _n(0.0, 0.25, 35), // B1: too low for standard tuning (low E2 = 40)
        _n(0.25, 0.50, 64), // E4: playable
        _n(0.50, 0.75, 90), // F#6: too high for maxFret 15 (max = 79)
        _n(0.75, 1.00, 67), // G4: playable
      ];

      final flagged = TabMapper.map(notes, maxFret: 15);
      expect(flagged.length, 4);
      expect(flagged[0].outOfRange, isTrue);
      expect(flagged[0].isPlayable, isFalse);
      expect(flagged[0].string, -1);
      expect(flagged[0].fret, -1);
      expect(flagged[0].midi, 35);
      expect(flagged[0].soundingMidi(), isNull);

      expect(flagged[1].isPlayable, isTrue);
      expect(flagged[1].soundingMidi(), 64);

      expect(flagged[2].outOfRange, isTrue);
      expect(flagged[2].midi, 90);

      expect(flagged[3].isPlayable, isTrue);
      expect(flagged[3].soundingMidi(), 67);

      // Capo pushes low E2 (40) out of range when capo == 2 (lowest playable is 42).
      final lowWithCapo = TabMapper.map([_n(0.0, 0.3, 40), _n(0.3, 0.6, 42)], capo: 2);
      expect(lowWithCapo[0].outOfRange, isTrue);
      expect(lowWithCapo[1].isPlayable, isTrue);
      expect(lowWithCapo[1].string, 0);
      expect(lowWithCapo[1].fret, 0);

      // All notes out of range -> never crashes.
      final allOor = TabMapper.map([_n(0.0, 0.2, 20), _n(0.2, 0.4, 110)]);
      expect(allOor.every((n) => n.outOfRange), isTrue);

      // dropOutOfRange omits unplayable entries.
      final dropped = TabMapper.map(notes, maxFret: 15, dropOutOfRange: true);
      expect(dropped.length, 2);
      expect(dropped.every((n) => n.isPlayable), isTrue);
    });

    test('handles unavoidable wide legato leaps without crashing and sorts unsorted inputs without mutating them', () {
      final unsorted = [
        _n(0.5, 0.75, 79), // G5 (high E fret 15)
        _n(0.0, 0.25, 40), // E2 (low E open)
        _n(0.25, 0.5, 76), // E5 (high E fret 12)
      ];
      final snapshot = List<MelodyNote>.of(unsorted);
      final mapped = TabMapper.map(unsorted, maxFret: 15);
      expect(unsorted, equals(snapshot));
      expect(mapped.map((n) => n.start), [0.0, 0.25, 0.5]);
      for (final n in mapped) {
        expect(n.isPlayable, isTrue);
        expect(n.soundingMidi(), equals(n.midi));
      }
    });

    test('validates arguments and round-trips TabNote JSON', () {
      expect(() => TabMapper.map(const [], tuning: const [40, 45, 50]), throwsArgumentError);
      expect(() => TabMapper.map(const [], capo: -1), throwsRangeError);
      expect(() => TabMapper.map(const [], capo: 13), throwsRangeError);
      expect(() => TabMapper.map(const [], maxFret: 25), throwsRangeError);
      expect(() => TabMapper.map(const [], phraseGapSeconds: -0.1), throwsArgumentError);

      final playable = TabNote(start: 1.0, end: 1.5, string: 4, fret: 3, midi: 62, confidence: 0.85);
      final oor = TabNote.outOfRange(start: 2.0, end: 2.2, midi: 95, confidence: 0.5);
      expect(TabNote.fromJson(playable.toJson()), equals(playable));
      expect(TabNote.fromJson(oor.toJson()), equals(oor));
      expect(() => TabNote.fromJson({'start': 0.0, 'end': 1.0, 'string': 9, 'fret': 0, 'midi': 64}), throwsFormatException);
      expect(() => TabNote.fromJson({'start': 0.0, 'end': 1.0, 'string': -5, 'fret': 3, 'midi': 64}), throwsFormatException);
      expect(
        () => TabNote.fromJson({'start': 0.0, 'end': 1.0, 'string': 2, 'fret': 3, 'midi': 64, 'out_of_range': true}),
        throwsFormatException,
      );
    });

    test('maps large 5000-note melody efficiently with all invariants intact', () {
      final notes = [
        for (var i = 0; i < 5000; i++)
          _n(i * 0.15, i * 0.15 + 0.12, 48 + (i * 7) % 24),
      ];
      final mapped = TabMapper.map(notes, maxFret: 15, beginner: true);
      expect(mapped.length, 5000);
      for (var i = 0; i < mapped.length; i++) {
        expect(mapped[i].isPlayable, isTrue);
        expect(mapped[i].soundingMidi(), equals(notes[i].midi));
      }
    });
  });

  group('Beginner simplification', () {
    test('drops notes faster than 0.75 of an eighth at the given tempo (including IEEE-754 boundary)', () {
      // At 120 BPM: quarter = 0.5 s, eighth = 0.25 s, threshold = 0.1875 s.
      final notes = [
        _n(0.00, 0.10, 64), // IOI 0.10 s (< 0.1875) -> dropped
        _n(0.10, 0.2875, 67), // IOI 0.20 s, exact threshold dur (0.2875 - 0.10 = 0.18749999999999997) -> kept
        _n(0.30, 0.45, 69), // IOI 0.16 s (< 0.1875) -> dropped at 120 BPM, kept at 180 BPM (thresh 0.125)
        _n(0.46, 0.96, 71), // last note: quarter 0.50 s -> kept
      ];

      final simplified = TabMapper.simplify(notes, tempoBpm: 120.0);
      expect(simplified.map((n) => n.midi), [67, 71]);

      // At 60 BPM (eighth = 0.50 s, threshold = 0.375 s), only the 0.50 s note survives.
      final slow = TabMapper.simplify(notes, tempoBpm: 60.0);
      expect(slow.map((n) => n.midi), [71]);

      // At 180 BPM (eighth = 0.1667 s, threshold = 0.125 s), 0.16 s IOI also survives.
      final fast = TabMapper.simplify(notes, tempoBpm: 180.0);
      expect(fast.map((n) => n.midi), [67, 69, 71]);
    });

    test('merges consecutive repeated pitches within gap but preserves repeats across rests', () {
      // At 120 BPM: eighth = 0.25 s, default maxRepeatGap = 0.125 s.
      final notes = [
        _n(0.0, 0.45, 64, cents: -10, velocity: 0.7, confidence: 0.8),
        _n(0.50, 0.95, 64, cents: 10, velocity: 0.9, confidence: 1.0), // 0.05 s gap -> merges
        _n(1.00, 1.40, 67), // different pitch -> kept separate
        _n(2.50, 3.00, 67), // same pitch, 1.1 s rest -> NOT merged
      ];

      final simplified = TabMapper.simplify(notes, tempoBpm: 120.0);
      expect(simplified.length, 3);
      expect(simplified[0].start, 0.0);
      expect(simplified[0].end, 0.95);
      expect(simplified[0].midi, 64);
      expect(simplified[0].velocity, 0.9);
      expect(simplified[0].cents, closeTo(0.0, 1e-6));
      expect(simplified[0].confidence, closeTo(0.9, 1e-6));
      expect(simplified[1].midi, 67);
      expect(simplified[1].start, 1.00);
      expect(simplified[2].midi, 67);
      expect(simplified[2].start, 2.50);
    });

    test('keeps sounding pitch under capo and tracks sheet transposition', () {
      // Melody in F major: F4(65), G4(67), A4(69), C5(72)
      final notes = _phrase([65, 67, 69, 72], dur: 0.4);

      // Capo 0 vs Capo 3 vs Capo 5 (keeping sounding key, transpose = 0):
      for (final capo in const [0, 3, 5]) {
        final tab = TabMapper.mapSimplified(notes, tempoBpm: 120.0, capo: capo);
        expect(tab.length, 4);
        for (var i = 0; i < tab.length; i++) {
          expect(tab[i].isPlayable, isTrue);
          expect(
            tab[i].soundingMidi(capo: capo),
            equals(notes[i].midi),
            reason: 'sounding pitch must stay equal to midi under capo $capo',
          );
        }
      }

      // With Capo 3, G4(67) becomes open high E string (64 + 3 + 0 = 67)!
      final tabCapo3 = TabMapper.mapSimplified(notes, tempoBpm: 120.0, capo: 3, beginner: true);
      expect(tabCapo3[1].string, 5);
      expect(tabCapo3[1].fret, 0);

      // Sheet transposed up +2 semitones with capo 2 -> sounding pitch is midi + 2,
      // and frets match capo-0 frets of the original pitches.
      final tabBase = TabMapper.mapSimplified(notes, tempoBpm: 120.0, capo: 0, transpose: 0);
      final tabTransposedCapo = TabMapper.mapSimplified(notes, tempoBpm: 120.0, capo: 2, transpose: 2);
      for (var i = 0; i < tabBase.length; i++) {
        expect(tabTransposedCapo[i].soundingMidi(capo: 2), equals(notes[i].midi + 2));
        expect(tabTransposedCapo[i].string, equals(tabBase[i].string));
        expect(tabTransposedCapo[i].fret, equals(tabBase[i].fret));
      }
    });
  });

  group('ChordPro solo tab export and parse-back tolerance', () {
    test('exports one {start_of_tab}/{end_of_tab} block per solo section with aligned 6-string tab', () {
      final melody = Melody(
        notes: [
          // Rhythm section (should NOT become a solo tab block)
          _n(0.0, 0.5, 52),
          // Solo 1
          _n(4.0, 4.5, 64), // e|0
          _n(4.5, 5.0, 67), // e|3
          _n(5.0, 5.5, 76), // e|12 (multi-digit)
          // Rhythm section
          _n(8.0, 8.5, 55),
          // Solo 2
          _n(12.0, 12.5, 59), // B|0
          _n(12.5, 13.0, 62), // B|3
        ],
        sections: [
          MelodySection(start: 0.0, end: 4.0, kind: MelodySectionKind.rhythm),
          MelodySection(start: 4.0, end: 8.0, kind: MelodySectionKind.solo),
          MelodySection(start: 8.0, end: 12.0, kind: MelodySectionKind.rhythm),
          MelodySection(start: 12.0, end: 16.0, kind: MelodySectionKind.solo),
        ],
      );

      final song = Song(
        title: 'Lotus Feet',
        key: MusicalKey.parse('Em'),
        tempo: 110,
        sections: [
          SongSection(
            name: 'Chords',
            kind: SectionKind.grid,
            lines: [
              SongLine(chords: [
                ChordPlacement(offset: 0, chord: Chord.parse('Em')),
                ChordPlacement(offset: 6, chord: Chord.parse('C')),
              ]),
            ],
          ),
        ],
      );

      final exported = ChordPro.write(
        song,
        melody: melody,
        melodyTranspose: 0,
        barStarts: const [0.0, 4.0, 5.0, 12.0],
      );

      expect(exported, contains('{start_of_tab: Solo 1}'));
      expect(exported, contains('{start_of_tab: Solo 2}'));
      expect(exported, contains('{end_of_tab}'));
      expect(detectFormat(exported), SheetFormat.chordPro);

      // Parse back losslessly
      final parsed = ChordPro.parse(exported);
      expect(parsed.title, 'Lotus Feet');
      expect(parsed.sections.length, 3);
      expect(parsed.sections[0].kind, SectionKind.grid);
      expect(parsed.sections[1].kind, SectionKind.tab);
      expect(parsed.sections[1].name, 'Solo 1');
      expect(parsed.sections[2].kind, SectionKind.tab);
      expect(parsed.sections[2].name, 'Solo 2');

      // Every 6-string stave has strings e, B, G, D, A, E and equal line lengths
      for (final tabSec in [parsed.sections[1], parsed.sections[2]]) {
        expect(tabSec.lines.length, 6);
        final prefixes = [for (final l in tabSec.lines) l.lyrics.substring(0, 2)];
        expect(prefixes, ['e|', 'B|', 'G|', 'D|', 'A|', 'E|']);
        final widths = {for (final l in tabSec.lines) l.lyrics.length};
        expect(widths.length, 1, reason: 'all 6 tab strings must have equal length');
        expect(tabSec.lines.every((l) => l.chords.isEmpty), isTrue);
      }

      // Solo 1 includes bar line separating t=4.0..5.0 and t=5.0..5.5
      expect(parsed.sections[1].lines.first.lyrics.split('|').length, greaterThanOrEqualTo(4));

      // Re-writing the parsed song produces the exact same ChordPro text
      expect(ChordPro.write(parsed), equals(exported));
    });

    test('omits tab blocks when melody has no solo sections or only out-of-range notes', () {
      final rhythmOnly = Melody(
        notes: [_n(0.0, 0.5, 64)],
        sections: [MelodySection(start: 0.0, end: 4.0, kind: MelodySectionKind.rhythm)],
      );
      final song = Song(title: 'Acoustic');
      expect(ChordPro.writeSoloTabs(rhythmOnly), isEmpty);
      expect(ChordPro.write(song, melody: rhythmOnly, melodyTranspose: 0), equals(ChordPro.write(song)));

      final oorSolo = Melody(
        notes: [_n(0.0, 0.5, 20), _n(0.5, 1.0, 110)],
        sections: [MelodySection(start: 0.0, end: 4.0, kind: MelodySectionKind.solo)],
      );
      expect(ChordPro.writeSoloTabs(oorSolo), isEmpty);
    });

    test('wraps long solos into multiple 6-string staves and round-trips through ChordPro.parse', () {
      final longSolo = _phrase([for (var i = 0; i < 40; i++) 64 + (i % 12)], dur: 0.25);
      final tab = TabMapper.map(longSolo, beginner: true);
      final block = ChordPro.formatTab(tab, label: 'Long Solo', maxLineWidth: 36);

      final parsed = ChordPro.parse(block);
      final sec = parsed.sections.single;
      expect(sec.kind, SectionKind.tab);
      expect(sec.name, 'Long Solo');
      // Multiple staves separated by empty lines -> > 6 lines
      expect(sec.lines.length, greaterThan(6));
      for (final line in sec.lines) {
        expect(line.lyrics.length, lessThanOrEqualTo(36));
      }
      expect(ChordPro.write(parsed), equals(block));
    });

    test('supports custom tuning labels and sanitizes hostile tab labels', () {
      final dropD = const [38, 45, 50, 55, 59, 64];
      final tab = TabMapper.map([_n(0.0, 0.5, 38)], tuning: dropD);
      final block = ChordPro.formatTab(tab, label: 'Solo}\n{capo: 9', tuning: dropD);

      expect(block, isNot(contains('{capo:')));
      final parsed = ChordPro.parse(block);
      expect(parsed.capo, 0);
      final lines = parsed.sections.single.lines.map((l) => l.lyrics).toList();
      expect(lines.first.startsWith('e|'), isTrue);
      expect(lines.last.startsWith('D|-0-'), isTrue);
    });

    test('ChordPro.parse tolerates shorthand {sot}/{eot}, CP6 label, tab symbols/brackets, empty & unclosed blocks', () {
      const messy =
          '{title: Tolerance}\r\n'
          '{sot}\r\n'
          'e|-0h2p0--[12]--[A]--(7)b9~--|\r\n'
          'B|---------------------------|\r\n'
          '{eot}\r\n'
          '\r\n'
          '{start_of_tab label="Empty Solo"}\r\n'
          '{end_of_tab}\r\n'
          '\r\n'
          '{start_of_tab: Unclosed}\r\n'
          'e|-3-5-7-|\r\n';

      expect(detectFormat(messy), SheetFormat.chordPro);
      final song = ChordPro.parse(messy);
      expect(song.title, 'Tolerance');
      expect(song.sections.length, 3);

      // Bracketed tokens like [A] or [12] inside tab must stay literal lyrics, NOT chords.
      final first = song.sections[0];
      expect(first.kind, SectionKind.tab);
      expect(first.lines[0].lyrics, 'e|-0h2p0--[12]--[A]--(7)b9~--|');
      expect(first.lines[0].chords, isEmpty);

      // Empty tab block preserved cleanly.
      expect(song.sections[1].kind, SectionKind.tab);
      expect(song.sections[1].name, 'Empty Solo');
      expect(song.sections[1].lines, isEmpty);

      // Unclosed tab block at EOF flushed cleanly.
      expect(song.sections[2].kind, SectionKind.tab);
      expect(song.sections[2].name, 'Unclosed');
      expect(song.sections[2].lines.single.lyrics, 'e|-3-5-7-|');
    });
  });

  test('speech sections from the engine parse and are not solo', () {
    final m = Melody.fromJson({
      'notes': [],
      'sections': [
        {'start': 0.0, 'end': 4.0, 'kind': 'speech'},
        {'start': 4.0, 'end': 9.0, 'kind': 'solo'},
      ],
    });
    expect(m.sections.first.kind, MelodySectionKind.speech);
    expect(m.sections.first.isSolo, isFalse);
    expect(m.soloSections, hasLength(1));
    expect(Melody.fromJson(m.toJson()).sections.first.kind, MelodySectionKind.speech);
  });

  group('Review 1 regressions', () {
    test('Finding 2: ChordPro.write requires melodyTranspose when melody is given and keeps tab in key', () {
      final base = Song(
        title: 'Key Sync',
        key: MusicalKey.parse('C'),
        sections: [
          SongSection(
            name: 'Verse',
            kind: SectionKind.verse,
            lines: [SongLine(chords: [ChordPlacement(offset: 0, chord: Chord.parse('C'))])],
          ),
        ],
      );
      final played = base.transpose(2); // now in D (capo 0)
      final melody = Melody(
        notes: [_n(0.0, 0.5, 64)], // E4 in original key C -> F#4 (66) in transposed key D
        sections: [MelodySection(start: 0.0, end: 2.0, kind: MelodySectionKind.solo)],
      );

      // Must NOT silently write tab in the old key when melodyTranspose is omitted.
      expect(() => ChordPro.write(played, melody: melody), throwsArgumentError);
      // Out-of-range melodyTranspose is rejected.
      expect(() => ChordPro.write(played, melody: melody, melodyTranspose: 25), throwsRangeError);
      expect(() => ChordPro.write(played, melody: melody, melodyTranspose: -25), throwsRangeError);

      // Passing melodyTranspose: 2 puts the tab in D (F#4 = high e fret 2), matching [D] chords.
      final exported = ChordPro.write(played, melody: melody, melodyTranspose: 2);
      expect(exported, contains('{key: D}'));
      expect(exported, contains('[D]'));
      expect(exported, contains('e|-2-|'));

      // With capo 2 on the transposed song (written shape C + {capo: 2}, sounding D),
      // F#4 (66) is open high e at capo 2 (64 + 2 + 0 == 66).
      final playedCapo2 = played.copyWith(capo: 2);
      final exportedCapo2 = ChordPro.write(playedCapo2, melody: melody, melodyTranspose: 2);
      expect(exportedCapo2, contains('{capo: 2}'));
      expect(exportedCapo2, contains('e|-0-|'));
    });
    test('Finding 1: simplify uses inter-onset interval with 0.75 eighth tolerance', () {
      // At 120 BPM: eighth = 0.25 s, 0.75 * eighth = 0.1875 s.
      // Four slightly staccato eighths (0.24 s long, spaced every 0.25 s) must be kept/merged.
      final staccatoRepeats = [
        _n(0.00, 0.24, 60),
        _n(0.25, 0.49, 60),
        _n(0.50, 0.74, 60),
        _n(0.75, 0.99, 60),
      ];
      final merged = TabMapper.simplify(staccatoRepeats, tempoBpm: 120.0);
      expect(merged.length, 1);
      expect(merged.single.midi, 60);
      expect(merged.single.start, closeTo(0.0, 1e-9));
      expect(merged.single.end, closeTo(0.99, 1e-9));

      // Distinct pitches spaced every 0.25 s (0.20 s duration) all survive.
      final staccatoLine = [
        _n(0.00, 0.20, 60),
        _n(0.25, 0.45, 62),
        _n(0.50, 0.70, 64),
        _n(0.75, 0.95, 65),
      ];
      final keptLine = TabMapper.simplify(staccatoLine, tempoBpm: 120.0);
      expect(keptLine.map((n) => n.midi), [60, 62, 64, 65]);

      // Very short staccato notes spaced every 0.25 s: first 3 survive by IOI, last judged by length.
      final veryShort = [
        _n(0.00, 0.10, 60),
        _n(0.25, 0.35, 62),
        _n(0.50, 0.60, 64),
        _n(0.75, 0.85, 65), // last note: duration 0.10 < 0.1875 -> dropped
      ];
      expect(TabMapper.simplify(veryShort, tempoBpm: 120.0).map((n) => n.midi), [60, 62, 64]);

      // True 16th-note run (IOI = 0.125 < 0.1875) is still dropped.
      final sixteenths = [for (var i = 0; i < 8; i++) _n(i * 0.125, i * 0.125 + 0.12, 60 + (i % 4))];
      expect(TabMapper.simplify(sixteenths, tempoBpm: 120.0), isEmpty);

      // Overlapping sustained note is not dropped because of a small IOI to a second voice.
      final overlap = [_n(0.0, 1.0, 64), _n(0.05, 1.0, 69)];
      expect(TabMapper.simplify(overlap, tempoBpm: 120.0).map((n) => n.midi), [64, 69]);
    });

    test('Finding 4: overlapping notes are never placed on the same string when avoidable', () {
      // Pairwise overlap: E4 (0..1 s) + A4 (0.1..1 s) must use distinct strings.
      final pair = TabMapper.map([_n(0.0, 1.0, 64), _n(0.1, 1.0, 69)]);
      expect(pair.length, 2);
      expect(pair[0].isPlayable && pair[1].isPlayable, isTrue);
      expect(pair[0].string, isNot(equals(pair[1].string)));
      expect(pair[0].soundingMidi(), 64);
      expect(pair[1].soundingMidi(), 69);

      // Simultaneous double-stop at exact same start time.
      final doubleStop = TabMapper.map([_n(0.0, 1.0, 64), _n(0.0, 1.0, 69)]);
      expect(doubleStop[0].string, isNot(equals(doubleStop[1].string)));
      expect(doubleStop[0].soundingMidi(), 64);
      expect(doubleStop[1].soundingMidi(), 69);

      // 3-note simultaneous overlap: E4 (0..1), B3 (0.1..1), A4 (0.2..1) -> 3 distinct strings.
      final triad = TabMapper.map([_n(0.0, 1.0, 64), _n(0.1, 1.0, 59), _n(0.2, 1.0, 69)]);
      expect(triad.every((n) => n.isPlayable), isTrue);
      expect(triad.map((n) => n.string).toSet().length, 3, reason: 'triad strings collided: $triad');
      expect(triad.map((n) => n.soundingMidi()), [64, 59, 69]);

      // Unavoidable same-string overlap (low E2 + F2 only exist on string 0) does not crash or poison later notes.
      final forced = TabMapper.map([
        _n(0.0, 1.0, 40),
        _n(0.1, 1.0, 41),
        _n(1.5, 2.0, 64),
        _n(2.0, 2.5, 67),
      ]);
      expect(forced.every((n) => n.isPlayable), isTrue);
      expect(forced.map((n) => n.soundingMidi()), [40, 41, 64, 67]);
      expect(forced[2].fret, 0); // subsequent notes still mapped cleanly in beginner open position
    });

    test('Finding 5b: out-of-range TabNote midi is bounded to -24..151 in constructor and fromJson', () {
      // Exact boundaries (-24 and 151) succeed and round-trip.
      final minOor = TabNote.outOfRange(start: 0.0, end: 0.5, midi: -24);
      final maxOor = TabNote.outOfRange(start: 0.0, end: 0.5, midi: 151);
      expect(TabNote.fromJson(minOor.toJson()), equals(minOor));
      expect(TabNote.fromJson(maxOor.toJson()), equals(maxOor));

      // Outside -24..151 rejected by constructor (RangeError) and fromJson (FormatException).
      expect(() => TabNote.outOfRange(start: 0.0, end: 0.5, midi: -25), throwsRangeError);
      expect(() => TabNote.outOfRange(start: 0.0, end: 0.5, midi: 152), throwsRangeError);
      expect(
        () => TabNote(start: 0.0, end: 0.5, string: -1, fret: -1, midi: 99999, outOfRange: true),
        throwsRangeError,
      );
      expect(
        () => TabNote.fromJson({
          'start': 0.0,
          'end': 0.5,
          'string': -1,
          'fret': -1,
          'midi': -25,
          'out_of_range': true,
        }),
        throwsFormatException,
      );
      expect(
        () => TabNote.fromJson({
          'start': 0.0,
          'end': 0.5,
          'string': -1,
          'fret': -1,
          'midi': 152,
          'out_of_range': true,
        }),
        throwsFormatException,
      );
    });

    test('Finding 5c: Eb and other flat tunings use flat spelling and lowercase top string', () {
      // Eb standard tuning
      expect(
        TabMapper.stringLabels(tuning: const [39, 44, 49, 54, 58, 63]),
        equals(['Eb', 'Ab', 'Db', 'Gb', 'Bb', 'eb']),
      );
      // Drop Db
      expect(
        TabMapper.stringLabels(tuning: const [37, 44, 49, 54, 58, 63]),
        equals(['Db', 'Ab', 'Db', 'Gb', 'Bb', 'eb']),
      );
      // Bb standard (top string < 60, same pitch class as bottom string -> lowercase)
      expect(
        TabMapper.stringLabels(tuning: const [34, 39, 44, 49, 53, 58]),
        equals(['Bb', 'Eb', 'Ab', 'Db', 'F', 'bb']),
      );
      // Open D retains sharp F#
      expect(
        TabMapper.stringLabels(tuning: const [38, 45, 50, 54, 57, 62]),
        equals(['D', 'A', 'D', 'F#', 'A', 'd']),
      );
      // Standard and Drop D unchanged
      expect(TabMapper.stringLabels(), equals(['E', 'A', 'D', 'G', 'B', 'e']));
      expect(
        TabMapper.stringLabels(tuning: const [38, 45, 50, 55, 59, 64]),
        equals(['D', 'A', 'D', 'G', 'B', 'e']),
      );
      // Explicit preferFlat override works in both directions.
      expect(
        TabMapper.stringLabels(tuning: const [39, 44, 49, 54, 58, 63], preferFlat: false),
        equals(['D#', 'G#', 'C#', 'F#', 'A#', 'd#']),
      );
      // Eb tab formatting aligns all 6 strings with eb on top and Eb on bottom.
      final ebTab = ChordPro.formatTab(
        TabMapper.map([_n(0.0, 0.5, 63), _n(0.5, 1.0, 39)], tuning: const [39, 44, 49, 54, 58, 63]),
        tuning: const [39, 44, 49, 54, 58, 63],
      );
      final ebLines = ChordPro.parse(ebTab).sections.single.lines.map((l) => l.lyrics).toList();
      expect(ebLines.first.startsWith('eb|-0-'), isTrue);
      expect(ebLines.last.startsWith('Eb|---0-'), isTrue);
      expect(ebLines.map((l) => l.length).toSet().length, 1);
    });

    test('Finding 5d: binary search bar lookup places bar lines accurately and scales to large bar lists', () {
      // Notes before first bar, at exact bar start, duplicate bar starts, between bars, and after last bar.
      final notes = [
        _n(0.5, 0.9, 64), // before bar 1.0 -> bar 0
        _n(1.0, 1.4, 65), // exact bar 1.0 (duplicated) -> bar 2 -> bar line before this note
        _n(1.5, 1.9, 67), // still bar 2 -> no bar line
        _n(2.0, 2.4, 69), // exact bar 2.0 -> bar 3 -> bar line before this note
        _n(5.0, 5.4, 71), // after last bar 3.0 -> bar 4 -> bar line before this note
      ];
      final tab = TabMapper.map(notes);
      final sec = ChordPro.tabSection(
        tab,
        barStarts: const [3.0, 1.0, 1.0, 2.0], // unsorted + duplicate
        maxLineWidth: 72,
      );
      final topLine = sec.lines.first.lyrics;
      // Expect prefix `e|-`, 3 internal bar lines `|-`, and trailing `|` => 5 `|` characters total.
      expect('|'.allMatches(topLine).length, 5, reason: 'unexpected bar layout: $topLine');

      // Large bar list (50,000 bars, 2,000 notes) completes quickly via O(log B) lookup.
      final manyNotes = [for (var i = 0; i < 2000; i++) _n(i * 0.25, i * 0.25 + 0.2, 64 + (i % 7))];
      final manyBars = [for (var i = 0; i < 50000; i++) i * 0.05];
      final sw = Stopwatch()..start();
      final bigTab = ChordPro.tabSection(TabMapper.map(manyNotes), barStarts: manyBars);
      sw.stop();
      expect(bigTab.lines, isNotEmpty);
      expect(sw.elapsedMilliseconds, lessThan(2000));
    });
  });

  test('dense fully-overlapping input stays fast (overlap post-pass is capped)', () {
    final notes = [
      for (var i = 0; i < 20000; i++)
        MelodyNote(start: i * 1e-4, end: 1000.0, midi: 52 + (i % 12)),
    ];
    final sw = Stopwatch()..start();
    final tab = TabMapper.map(notes);
    sw.stop();
    expect(tab, hasLength(20000));
    expect(sw.elapsedMilliseconds, lessThan(2000));
  });
}
