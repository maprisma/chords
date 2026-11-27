import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:test/test.dart';

void main() {
  group('Note', () {
    test('parses sharps, flats, unicode accidentals and enharmonics', () {
      expect(Note.parse('C').pitchClass, 0);
      expect(Note.parse('C#').pitchClass, 1);
      expect(Note.parse('Db').pitchClass, 1);
      expect(Note.parse('F♯').name, 'F#');
      expect(Note.parse('B♭').name, 'Bb');
      expect(Note.parse('Cb').pitchClass, 11);
      expect(Note.parse('E#').pitchClass, 5);
      expect(Note.parse('B#').pitchClass, 0);
      expect(Note.parse('Fb').pitchClass, 4);
      expect(Note.parse('H'), equals(Note.parse('B')));
      expect(Note.tryParse('X'), isNull);
      expect(Note.tryParse(''), isNull);
      expect(Note.tryParse('C#b'), isNull);
    });

    test('arithmetic, enharmonic check and natural equality', () {
      final cSharp = Note.parse('C#');
      final dFlat = Note.parse('Db');
      expect(cSharp.isEnharmonic(dFlat), isTrue);
      expect(cSharp == dFlat, isFalse);
      expect(Note(0, preferFlat: true), equals(Note(0, preferFlat: false)));

      expect(Note.parse('G').transpose(5), equals(Note.parse('C')));
      expect(Note.parse('C').transpose(-1), equals(Note.parse('B')));
      expect(Note.parse('C').intervalTo(Note.parse('G')), 7);
      expect(Note.parse('G').intervalTo(Note.parse('C')), 5);
    });

    test('spells standard, German and solfege names', () {
      expect(Note.parse('B').spell(naming: NoteNaming.german), 'H');
      expect(Note.parse('Bb').spell(naming: NoteNaming.german), 'B');
      expect(Note.parse('F#').spell(naming: NoteNaming.solfege), 'Fa#');
      expect(Note.parse('Bb').spell(naming: NoteNaming.solfege), 'Sib');
    });
  });

  group('MusicalKey', () {
    test('parses major and minor keys and determines flat preference', () {
      expect(MusicalKey.parse('G'), MusicalKey(Note.parse('G'), KeyMode.major));
      expect(MusicalKey.parse('Em'), MusicalKey(Note.parse('E'), KeyMode.minor));
      expect(MusicalKey.parse('F# minor'), MusicalKey(Note.parse('F#'), KeyMode.minor));
      expect(MusicalKey.parse('Bb major'), MusicalKey(Note.parse('Bb'), KeyMode.major));

      expect(MusicalKey.parse('G').prefersFlats, isFalse);
      expect(MusicalKey.parse('D').prefersFlats, isFalse);
      expect(MusicalKey.parse('F').prefersFlats, isTrue);
      expect(MusicalKey.parse('Bb').prefersFlats, isTrue);
      expect(MusicalKey.parse('Dm').prefersFlats, isTrue);
      expect(MusicalKey.parse('Em').prefersFlats, isFalse);
      expect(MusicalKey.parse('F#m').prefersFlats, isFalse);
      expect(MusicalKey.parse('Gb').prefersFlats, isTrue);
      expect(MusicalKey.parse('F#').prefersFlats, isFalse);
    });

    test('transposes with circle-of-fifths canonical spelling', () {
      expect(MusicalKey.parse('C').transpose(5).toString(), 'F');
      expect(MusicalKey.parse('C').transpose(10).toString(), 'Bb');
      expect(MusicalKey.parse('G').transpose(1).toString(), 'Ab');
      expect(MusicalKey.parse('Am').transpose(4).toString(), 'C#m');
      expect(MusicalKey.parse('Em').transpose(3).toString(), 'Gm');
    });

    test('JSON round-trip', () {
      final k = MusicalKey.parse('F#m');
      expect(MusicalKey.fromJson(k.toJson()), equals(k));
      expect(MusicalKey.fromJson('Bb'), equals(MusicalKey.parse('Bb')));
    });
  });

  group('Chord', () {
    test('parses complex guitar chord symbols accurately', () {
      final c = Chord.parse('F#m7/C#');
      expect(c.root, Note.parse('F#'));
      expect(c.quality, ChordQuality.minor);
      expect(c.extensions, ['7']);
      expect(c.bass, Note.parse('C#'));
      expect(c.toString(), 'F#m7/C#');

      expect(Chord.parse('C').pitchClasses, {0, 4, 7});
      expect(Chord.parse('Cm').pitchClasses, {0, 3, 7});
      expect(Chord.parse('Cdim').pitchClasses, {0, 3, 6});
      expect(Chord.parse('C°7').pitchClasses, {0, 3, 6, 9});
      expect(Chord.parse('Caug').pitchClasses, {0, 4, 8});
      expect(Chord.parse('Csus2').pitchClasses, {0, 2, 7});
      expect(Chord.parse('Csus4').pitchClasses, {0, 5, 7});
      expect(Chord.parse('C5').pitchClasses, {0, 7});
      expect(Chord.parse('Cmaj7').pitchClasses, {0, 4, 7, 11});
      expect(Chord.parse('C7').pitchClasses, {0, 4, 7, 10});
      expect(Chord.parse('Cm7b5').pitchClasses, {0, 3, 6, 10});
      expect(Chord.parse('Cø7').pitchClasses, {0, 3, 6, 10});
      expect(Chord.parse('Cadd9').pitchClasses, {0, 4, 7, 2});
      expect(Chord.parse('C6/9').pitchClasses, {0, 4, 7, 9, 2});
      expect(Chord.parse('C6/9/G').bass, Note.parse('G'));
      expect(Chord.parse('G7sus4').pitchClasses, {7, 0, 2, 5});
      expect(Chord.parse('D/F#').pitchClasses, {2, 6, 9});
      expect(Chord.parse('C/B').pitchClasses, {0, 4, 7, 11});
    });

    test('round-trips toString() through Chord.parse', () {
      const samples = [
        'C',
        'Am',
        'F#m7/C#',
        'Bbmaj7',
        'Gsus4',
        'Dsus2',
        'E7sus4',
        'Cadd9',
        'Cm7b5',
        'Ddim7',
        'Eaug',
        'A5',
        'C6/9',
        'D/F#',
        'G9',
      ];
      for (final s in samples) {
        final parsed = Chord.parse(s);
        expect(Chord.parse(parsed.toString()), equals(parsed), reason: s);
      }
    });

    test('rejects non-chord strings', () {
      for (final bad in ['', '   ', 'Hello', 'the', 'X', 'G/', 'Cmajor7x', '123', 'Am()']) {
        expect(Chord.tryParse(bad), isNull, reason: 'should reject "$bad"');
      }
    });

    test('parses CmMaj7, C7-5, Cm7-5, German H/B, and key CM as C major', () {
      final cmMaj7 = Chord.parse('CmMaj7');
      expect(cmMaj7.quality, ChordQuality.minor);
      expect(cmMaj7.extensions, ['maj7']);
      expect(cmMaj7.pitchClasses, {0, 3, 7, 11});

      final c7b5 = Chord.parse('C7-5');
      expect(c7b5, equals(Chord.parse('C7b5')));
      expect(c7b5.pitchClasses, {0, 4, 6, 10});

      final cm7b5 = Chord.parse('Cm7-5');
      expect(cm7b5, equals(Chord.parse('Cm7b5')));
      expect(cm7b5.pitchClasses, {0, 3, 6, 10});

      // German H is always B natural; B is Bb only under NoteNaming.german.
      expect(Note.parse('H'), equals(Note.parse('B')));
      expect(Chord.parse('Hm7'), equals(Chord.parse('Bm7')));
      expect(Chord.parse('D/H'), equals(Chord.parse('D/B')));
      expect(Note.parse('B'), equals(Note(11)));
      expect(Note.parse('B', naming: NoteNaming.german), equals(Note.parse('Bb')));
      expect(Chord.parse('Bm', naming: NoteNaming.german), equals(Chord.parse('Bbm')));
      expect(Chord.parse('Hm', naming: NoteNaming.german), equals(Chord.parse('Bm')));

      // Key "CM" is C major, not C minor.
      expect(MusicalKey.parse('CM'), equals(MusicalKey(Note.parse('C'), KeyMode.major)));
      expect(MusicalKey.parse('Cm'), equals(MusicalKey(Note.parse('C'), KeyMode.minor)));
      expect(MusicalKey.parse('Hm'), equals(MusicalKey(Note.parse('B'), KeyMode.minor)));
    });

    test('spells chord roots and slash bass functionally in key and without key', () {
      // Leading tones sharp, chord 3rds spelled from chord root, borrowed bIII flat.
      expect(Chord.parse('A/C#').transpose(0, key: MusicalKey.parse('Dm')).toString(), 'A/C#');
      expect(Chord.parse('G#dim').transpose(5, key: MusicalKey.parse('Dm')).toString(), 'C#dim');
      expect(Chord.parse('F#dim').transpose(0, key: MusicalKey.parse('Gm')).toString(), 'F#dim');
      expect(Chord.parse('D/F#').transpose(0, key: MusicalKey.parse('F')).toString(), 'D/F#');
      expect(Chord.parse('Bb').transpose(0, key: MusicalKey.parse('G')).toString(), 'Bb');
      // Without a key, minor 7th bass spells flat: D/C -2 -> C/Bb (not C/A#).
      expect(Chord.parse('D/C').transpose(-2).toString(), 'C/Bb');
      // Perfect 4th bass spells flat without a key and in sharp keys.
      expect(Chord.parse('C/F').transpose(5).toString(), 'F/Bb');
      expect(Chord.parse('Dm/G').transpose(3).toString(), 'Fm/Bb');
      expect(Chord.parse('C7/F').transpose(5).toString(), 'F7/Bb');
      expect(Chord.parse('D/G').transpose(3).toString(), 'F/Bb');

      // Song.transpose uses functional spelling for each chord in the target key.
      final song = ChordPro.parse('{key: Am}\n[Am] [G#dim] [E/G#]');
      final transposed = song.transpose(5);
      expect(transposed.key, MusicalKey.parse('Dm'));
      expect(transposed.allChords.map((c) => c.toString()), ['Dm', 'C#dim', 'A/C#']);
    });

    test('Cm7b5 reduces to Cdim', () {
      expect(Chord.parse('Cm7b5').reduce(), equals(Chord.parse('Cdim')));
      expect(Chord.parse('Cø7').reduce(), equals(Chord.parse('Cdim')));
    });

    test('transposes respecting sharp/flat key spelling', () {
      final sharpKey = MusicalKey.parse('A');
      final flatKey = MusicalKey.parse('Bb');

      expect(Chord.parse('Em').transpose(2, key: sharpKey).toString(), 'F#m');
      expect(Chord.parse('Em').transpose(2, key: flatKey).toString(), 'Gbm');
      expect(Chord.parse('Bb').transpose(-3, key: MusicalKey.parse('G')).toString(), 'G');
      expect(Chord.parse('D/F#').transpose(2, key: MusicalKey.parse('E')).toString(), 'E/G#');
      expect(Chord.parse('G').transpose(3, key: flatKey).toString(), 'Bb');
    });

    test('reduces complex chords for beginners', () {
      expect(Chord.parse('Cmaj7').reduce().toString(), 'C');
      expect(Chord.parse('Gsus4').reduce().toString(), 'G');
      expect(Chord.parse('Dsus2').reduce().toString(), 'D');
      expect(Chord.parse('Em7').reduce().toString(), 'Em');
      expect(Chord.parse('D/F#').reduce().toString(), 'D');
      expect(Chord.parse('F#m7/C#').reduce().toString(), 'F#m');
      expect(Chord.parse('G9').reduce().toString(), 'G7');
      expect(Chord.parse('A13').reduce().toString(), 'A7');
      expect(Chord.parse('Cmaj9').reduce().toString(), 'C');
      expect(Chord.parse('Dm11').reduce().toString(), 'Dm');
      expect(Chord.parse('Cadd9').reduce().toString(), 'C');
      expect(Chord.parse('G7').reduce().toString(), 'G7');
    });
  });
}
