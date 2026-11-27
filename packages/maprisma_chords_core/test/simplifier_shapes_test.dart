import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:test/test.dart';

void main() {
  group('GuitarShapes', () {
    test('every open voicing in the built-in table sounds only chord tones and matches chord tones', () {
      final entries = GuitarShapes.allOpenChords.toList();
      expect(entries.length, greaterThanOrEqualTo(50));

      for (final (chord, shape) in entries) {
        expect(shape.frets.length, 6, reason: '$chord frets length');
        expect(shape.fingers.length, 6, reason: '$chord fingers length');
        expect(shape.baseFret, greaterThanOrEqualTo(1), reason: '$chord baseFret');

        final sounding = shape.soundingPitchClasses;
        final expected = chord.pitchClasses;

        // Zero wrong notes ever.
        expect(
          sounding.difference(expected),
          isEmpty,
          reason: '$chord shape ${shape.frets} sounded wrong pitch classes: $sounding vs $expected',
        );

        // Lowest sounding note matches expected bass (or root).
        final expectedBass = (chord.bass ?? chord.root).pitchClass;
        expect(
          shape.bassPitchClass,
          equals(expectedBass),
          reason: '$chord shape ${shape.frets} bass mismatch',
        );

        // Exact chord-tone equality (except physically 5th-omitted open C7 `x32310`).
        if (chord == Chord.parse('C7')) {
          expect(sounding, equals(chord.essentialPitchClasses));
        } else {
          expect(
            sounding,
            equals(expected),
            reason: '$chord shape ${shape.frets} missing tones: ${expected.difference(sounding)}',
          );
        }
      }
    });

    test('every common open chord returns an open voicing by default', () {
      const beginnerChords = [
        'C', 'G', 'D', 'A', 'E', 'Am', 'Em', 'Dm',
        'C7', 'G7', 'D7', 'A7', 'E7', 'B7',
        'Cmaj7', 'Gmaj7', 'Dmaj7', 'Amaj7', 'Emaj7', 'Fmaj7',
        'Am7', 'Em7', 'Dm7',
        'Dsus2', 'Dsus4', 'Asus2', 'Asus4', 'Esus4', 'Gsus4',
        'Cadd9', 'D/F#', 'G/B', 'C/G',
      ];
      for (final name in beginnerChords) {
        final chord = Chord.parse(name);
        final shape = GuitarShapes.shapeFor(chord, preferOpen: true);
        expect(shape, isNotNull, reason: '$name should have an open shape');
        expect(shape!.isOpen, isTrue, reason: '$name should be open');
      }
    });

    test('all 12 roots across barre chord qualities sound exact chord tones', () {
      const roots = ['C', 'C#', 'D', 'Eb', 'E', 'F', 'F#', 'G', 'Ab', 'A', 'Bb', 'B'];
      const suffixes = [
        '', 'm', '7', 'm7', 'maj7', 'sus4', 'sus2', '7sus4',
        'dim', 'dim7', 'aug', '5', '6', 'm6', '9', 'm7b5', '7b5', '7#5', 'add9',
      ];

      for (final root in roots) {
        for (final suffix in suffixes) {
          final symbol = '$root$suffix';
          final chord = Chord.parse(symbol);
          final shape = GuitarShapes.shapeFor(chord, preferOpen: false);
          expect(shape, isNotNull, reason: 'missing barre shape for $symbol');
          expect(
            shape!.soundingPitchClasses,
            equals(chord.pitchClasses),
            reason: '$symbol barre ${shape.frets} sounding notes mismatch',
          );
          expect(
            shape.bassPitchClass,
            equals(chord.root.pitchClass),
            reason: '$symbol barre ${shape.frets} bass mismatch',
          );
        }
      }
    });

    test('F and Bm select idiomatic low-fret E-shape and A-shape barres', () {
      final f = GuitarShapes.shapeFor(Chord.parse('F'))!;
      expect(f.frets, [1, 3, 3, 2, 1, 1]);
      expect(f.barre, const Barre(fret: 1, fromString: 0, toStringIndex: 5));

      final bm = GuitarShapes.shapeFor(Chord.parse('Bm'))!;
      expect(bm.frets, [-1, 2, 4, 4, 3, 2]);
      expect(bm.barre, const Barre(fret: 2, fromString: 1, toStringIndex: 5));
    });

    test('GuitarShape JSON round-trip', () {
      final shape = GuitarShapes.shapeFor(Chord.parse('F'))!;
      expect(GuitarShape.fromJson(shape.toJson()), equals(shape));
    });

    test('slash chord fallback produces exact chord tones and requested bass', () {
      final chord = Chord.parse('F#m7/C#');
      final shape = GuitarShapes.shapeFor(chord)!;
      expect(shape.soundingPitchClasses, equals(chord.pitchClasses));
      expect(shape.bassPitchClass, equals(Note.parse('C#').pitchClass));
      expect(shape.frets[0], -1);
      expect(shape.fingers[0], 0);
      expect(shape.bassOmitted, isFalse);
    });

    test('C7b5 and C7#5 produce distinct altered voicings (not plain C7)', () {
      final c7 = GuitarShapes.shapeFor(Chord.parse('C7'), preferOpen: false)!;
      final c7b5 = GuitarShapes.shapeFor(Chord.parse('C7b5'))!;
      final c7sharp5 = GuitarShapes.shapeFor(Chord.parse('C7#5'))!;

      expect(c7b5, isNot(equals(c7)));
      expect(c7sharp5, isNot(equals(c7)));
      expect(c7b5.soundingPitchClasses, equals(Chord.parse('C7b5').pitchClasses));
      expect(c7sharp5.soundingPitchClasses, equals(Chord.parse('C7#5').pitchClasses));
    });

    test('slash chord fallback assigns valid fingers, enforces 4-fret span, and flags bassOmitted', () {
      // C/F: added F bass on low E fret 1 must have a non-zero finger (1..4).
      final cOverF = GuitarShapes.shapeFor(Chord.parse('C/F'))!;
      expect(cOverF.bassOmitted, isFalse);
      expect(cOverF.bassPitchClass, Note.parse('F').pitchClass);
      for (var s = 0; s < 6; s++) {
        if (cOverF.frets[s] > 0) {
          expect(cOverF.fingers[s], inInclusiveRange(1, 4), reason: 'string $s fretted at ${cOverF.frets[s]}');
        } else {
          expect(cOverF.fingers[s], 0);
        }
      }
      final cfPos = cOverF.frets.where((f) => f > 0).toList();
      expect(cfPos.reduce((a, b) => a > b ? a : b) - cfPos.reduce((a, b) => a < b ? a : b), lessThanOrEqualTo(3));

      // Dm/A: must use playable open-A inversion, not a 5-fret reach [5,x,0,2,3,1].
      final dmOverA = GuitarShapes.shapeFor(Chord.parse('Dm/A'))!;
      expect(dmOverA.bassOmitted, isFalse);
      expect(dmOverA.bassPitchClass, Note.parse('A').pitchClass);
      final dmPos = dmOverA.frets.where((f) => f > 0).toList();
      expect(dmPos.reduce((a, b) => a > b ? a : b) - dmPos.reduce((a, b) => a < b ? a : b), lessThanOrEqualTo(3));

      // Eb/D: must never return a 5-fret stretch [10,6,8,8,8,6].
      final ebOverD = GuitarShapes.shapeFor(Chord.parse('Eb/D'))!;
      final ebPos = ebOverD.frets.where((f) => f > 0).toList();
      expect(ebPos.reduce((a, b) => a > b ? a : b) - ebPos.reduce((a, b) => a < b ? a : b), lessThanOrEqualTo(3));

      // Unplaceable slash chords return plain chord shape with bassOmitted == true.
      for (final sym in const ['C#7/D', 'D7/Eb']) {
        final shape = GuitarShapes.shapeFor(Chord.parse(sym))!;
        expect(shape.bassOmitted, isTrue, reason: '$sym should flag bassOmitted');
        expect(GuitarShape.fromJson(shape.toJson()), equals(shape));
      }
    });
  });

  group('Simplifier', () {
    test('simplifies Bb-Eb-F-Gm into capo 3 open G-C-D-Em keeping sounding key', () {
      final song = ChordPro.parse('''
{title: Bb Ballad}
{key: Bb}
[Bb]One [Eb]two [F]three [Gm]four
''');
      final res = Simplifier.simplify(song);
      expect(res.capo, 3);
      expect(res.shift, -3);
      expect(res.afterScore, lessThan(res.beforeScore));
      expect(res.song.capo, 3);
      expect(res.song.key, MusicalKey.parse('Bb'));
      expect(res.song.playedKey, MusicalKey.parse('G'));
      expect(
        res.song.allChords.map((c) => c.toString()),
        ['G', 'C', 'D', 'Em'],
      );

      // Verify sounding pitches match original song!
      for (var i = 0; i < song.allChords.length; i++) {
        final origPc = (song.allChords[i].root.pitchClass + song.capo) % 12;
        final newPc = (res.song.allChords[i].root.pitchClass + res.capo) % 12;
        expect(newPc, equals(origPc));
      }
    });

    test('keeps already-easy open song at capo 0 with shift 0', () {
      final song = ChordPro.parse('[G]Easy [C]open [D]chords [Em]here');
      final res = Simplifier.simplify(song);
      expect(res.capo, 0);
      expect(res.shift, 0);
      expect(res.afterScore, equals(res.beforeScore));
    });

    test('handles songs that already have a capo while preserving sounding key', () {
      // Capo 2 playing F-Bb-C sounds as G-C-D (sounding key G, played key F) -> capo 0 playing G-C-D!
      final song = ChordPro.parse('''
{key: G}
{capo: 2}
[F]One [Bb]two [C]three
''');
      expect(song.playedKey, MusicalKey.parse('F'));
      final res = Simplifier.simplify(song);
      expect(res.capo, 0);
      expect(res.shift, 2);
      expect(res.song.key, MusicalKey.parse('G'));
      expect(res.song.playedKey, MusicalKey.parse('G'));
      expect(res.song.allChords.map((c) => c.toString()), ['G', 'C', 'D']);
    });

    test('never returns a harder result than unchanged setup (capo above maxCapo and tie-break)', () {
      // Capo 9 with open G-C-D-Em is above default maxCapo=7; must keep capo 9 rather than degrade.
      final highCapo = ChordPro.parse('''
{key: E}
{capo: 9}
[G]One [C]two [D]three [Em]four
''');
      final resHigh = Simplifier.simplify(highCapo);
      expect(resHigh.capo, 9);
      expect(resHigh.shift, 0);
      expect(resHigh.afterScore, lessThanOrEqualTo(resHigh.beforeScore));
      expect(resHigh.song.key, MusicalKey.parse('E'));
      expect(resHigh.song.playedKey, MusicalKey.parse('G'));

      // Tie-break must never pick a strictly harder chord score at lower capo
      // (capo 2: 19xG + 19xD + 2xG/B = 1.525 vs capo 0: 19xA + 19xE + 2xA/C# = 1.55).
      final gd = List<String>.filled(19, '[G] [D]').join(' ');
      final slashCapo2 = ChordPro.parse('{capo: 2}\n$gd [G/B] [G/B]');
      final resSlash = Simplifier.simplify(slashCapo2);
      expect(resSlash.beforeScore, closeTo(1.525, 1e-6));
      expect(resSlash.afterScore, lessThanOrEqualTo(resSlash.beforeScore));
      expect(resSlash.capo, 2);
    });

    test('reduce option simplifies extended/sus/slash chords', () {
      final song = ChordPro.parse('[Cmaj7]One [Gsus4]two [Em7]three [D/F#]four [A9]five');
      final res = Simplifier.simplify(song, reduce: true);
      expect(
        res.song.allChords.map((c) => c.toString()),
        ['C', 'G', 'Em', 'D', 'A7'],
      );
      expect(res.afterScore, lessThan(res.beforeScore));
    });

    test('keepSoundingKey: false finds easiest transposition at capo 0', () {
      final song = ChordPro.parse('[Bb]One [Eb]two [F]three [Gm]four');
      final res = Simplifier.simplify(song, keepSoundingKey: false);
      expect(res.capo, 0);
      expect(res.afterScore, lessThan(res.beforeScore));
      expect(res.song.allChords.every((c) => Simplifier.chordDifficulty(c) <= 1.0), isTrue);
    });

    test('fromTimeline builds one bar per line and skips N intervals', () {
      final beats = [0.0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0, 4.5, 5.0, 5.5];
      final timeline = [
        TimedChord(start: 0.0, end: 1.0, label: 'G'),
        TimedChord(start: 1.0, end: 2.0, label: 'D'),
        TimedChord(start: 2.0, end: 4.0, label: 'Em'),
        TimedChord(start: 4.0, end: 4.5, label: 'N'),
        TimedChord(start: 4.5, end: 6.0, label: 'C'),
      ];

      final song = Simplifier.fromTimeline(
        timeline,
        beats,
        title: 'Detected Track',
        key: MusicalKey.parse('G'),
        tempo: 120.0,
      );

      expect(song.title, 'Detected Track');
      expect(song.timeline, equals(timeline));
      expect(song.sections.length, 1);
      final lines = song.sections.single.lines;
      expect(lines.length, 3);
      expect(lines[0].chords.map((c) => c.chord.toString()), ['G', 'D']);
      expect(lines[1].chords.map((c) => c.chord.toString()), ['Em']);
      expect(lines[2].chords.map((c) => c.chord.toString()), ['C']);
    });

    test('fromTimeline preserves chords before first downbeat in a pickup bar', () {
      final timeline = [
        TimedChord(start: 0.0, end: 1.0, label: 'G'),
        TimedChord(start: 1.0, end: 3.0, label: 'C'),
        TimedChord(start: 3.0, end: 5.0, label: 'D'),
      ];
      final song = Simplifier.fromTimeline(
        timeline,
        const [1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0, 4.5],
        downbeats: const [1.0, 3.0],
      );
      final lines = song.sections.single.lines;
      expect(lines.length, 3);
      expect(lines[0].chords.map((c) => c.chord.toString()), ['G']);
      expect(lines[1].chords.map((c) => c.chord.toString()), ['C']);
      expect(lines[2].chords.map((c) => c.chord.toString()), ['D']);
    });
  });
}
