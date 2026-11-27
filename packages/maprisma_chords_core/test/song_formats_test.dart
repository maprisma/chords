import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:test/test.dart';

void main() {
  group('Song JSON round-trip', () {
    test('preserves metadata, sections, comments, chords, and timeline', () {
      final song = Song(
        title: 'Campfire Song',
        artist: 'Acoustic Trio',
        key: MusicalKey.parse('G'),
        capo: 2,
        tempo: 96.5,
        sections: [
          SongSection(
            name: 'Verse 1',
            kind: SectionKind.verse,
            lines: [
              SongLine.comment('Strum softly'),
              SongLine(
                lyrics: 'Walking down the road today',
                chords: [
                  ChordPlacement(offset: 0, chord: Chord.parse('G')),
                  ChordPlacement(offset: 17, chord: Chord.parse('Cadd9')),
                  ChordPlacement(offset: 22, chord: Chord.parse('D/F#')),
                ],
              ),
            ],
          ),
        ],
        timeline: [
          TimedChord(start: 0.0, end: 2.0, label: 'N', confidence: 0.9),
          TimedChord(start: 2.0, end: 4.5, label: 'G', confidence: 0.95),
          TimedChord(start: 4.5, end: 7.0, label: 'Em7', confidence: 0.88),
        ],
      );

      final roundTripped = Song.fromJson(song.toJson());
      expect(roundTripped, equals(song));
      expect(roundTripped.timeline!.first.isNoChord, isTrue);
      expect(roundTripped.distinctChords.map((c) => c.toString()), ['G', 'Cadd9', 'D/F#']);
    });

    test('AnalysisResult JSON round-trip', () {
      final analysis = AnalysisResult(
        key: DetectedKey(key: MusicalKey.parse('Em'), confidence: 0.87),
        tempoBpm: 118.0,
        beats: const [0.0, 0.5, 1.0, 1.5],
        downbeats: const [0.0],
        chords: [
          TimedChord(start: 0.0, end: 1.0, label: 'Em', confidence: 0.91),
          TimedChord(start: 1.0, end: 2.0, label: 'C', confidence: 0.89),
        ],
      );
      expect(AnalysisResult.fromJson(analysis.toJson()), equals(analysis));
    });
  });

  group('ChordPro', () {
    const sample = '''
# Leading comment ignored
{title: Wonder Road}
{artist: Jane Doe}
{key: G}
{capo: 2}
{tempo: 92}

{start_of_verse: Verse 1}
{c: Fingerpick intro}
[G]Looking at the [D]sky tonight
[Em7]Everything will [Cadd9]be alright
{end_of_verse}

{soc}
[C]Sing it [G]loud [D/F#]again [x2]
{eoc}
''';

    test('parses directives, sections, comments, and inline chords', () {
      final song = ChordPro.parse(sample);
      expect(song.title, 'Wonder Road');
      expect(song.artist, 'Jane Doe');
      expect(song.key, MusicalKey.parse('G'));
      expect(song.capo, 2);
      expect(song.tempo, 92.0);
      expect(song.sections.length, 2);

      final verse = song.sections[0];
      expect(verse.name, 'Verse 1');
      expect(verse.kind, SectionKind.verse);
      expect(verse.lines[0].isComment, isTrue);
      expect(verse.lines[0].comment, 'Fingerpick intro');
      expect(verse.lines[1].lyrics, 'Looking at the sky tonight');
      expect(verse.lines[1].chords, [
        ChordPlacement(offset: 0, chord: Chord.parse('G')),
        ChordPlacement(offset: 15, chord: Chord.parse('D')),
      ]);

      final chorus = song.sections[1];
      expect(chorus.kind, SectionKind.chorus);
      expect(chorus.lines.first.lyrics, 'Sing it loud again [x2]');
      expect(chorus.lines.first.chords.map((p) => p.chord.toString()), ['C', 'G', 'D/F#']);
    });

    test('write and re-parse round-trip cleanly including chord-only bar lines', () {
      final original = ChordPro.parse(sample);
      final written = ChordPro.write(original);
      final reparsed = ChordPro.parse(written);
      expect(reparsed, equals(original));

      final barsSong = Simplifier.fromTimeline(
        [
          TimedChord(start: 0, end: 2, label: 'G'),
          TimedChord(start: 2, end: 4, label: 'D'),
        ],
        const [0, 0.5, 1, 1.5, 2, 2.5, 3, 3.5],
        title: 'Bars',
        key: MusicalKey.parse('G'),
      ).copyWith(clearTimeline: true);
      expect(ChordPro.parse(ChordPro.write(barsSong)), equals(barsSong));
    });

    test('parses ChordPro 6 label attributes and round-trips Intro, Outro, Solo, Pre-Chorus', () {
      const cp6 = '''
{title: Modern Song}
{start_of_verse label="Verse 1"}
[G]Line one
{end_of_verse}
''';
      expect(detectFormat(cp6), SheetFormat.chordPro);
      final parsedCp6 = ChordPro.parse(cp6);
      expect(parsedCp6.sections.single.kind, SectionKind.verse);
      expect(parsedCp6.sections.single.name, 'Verse 1');
      expect(parsedCp6.sections.single.lines.single.lyrics, 'Line one');

      final structured = Song(
        title: 'Sections Test',
        sections: [
          SongSection(
            name: 'Intro',
            kind: SectionKind.intro,
            lines: [SongLine(chords: [ChordPlacement(offset: 0, chord: Chord.parse('G'))])],
          ),
          SongSection(
            name: 'Pre-Chorus 1',
            kind: SectionKind.preChorus,
            lines: [SongLine(lyrics: 'Build up', chords: [ChordPlacement(offset: 0, chord: Chord.parse('C'))])],
          ),
          SongSection(
            name: 'Solo',
            kind: SectionKind.solo,
            lines: [SongLine(chords: [ChordPlacement(offset: 0, chord: Chord.parse('Em'))])],
          ),
          SongSection(
            name: 'Outro',
            kind: SectionKind.outro,
            lines: [SongLine(chords: [ChordPlacement(offset: 0, chord: Chord.parse('D'))])],
          ),
        ],
      );
      final roundTripped = ChordPro.parse(ChordPro.write(structured));
      expect(roundTripped, equals(structured));
    });

    test('sanitizes directive values against newline and brace injection', () {
      final hostile = Song(
        title: 'X}\n{capo: 9',
        artist: 'A}\n{key: F#',
        sections: [
          SongSection(
            name: 'Verse 1}\n{capo: 5',
            kind: SectionKind.verse,
            lines: [
              SongLine.comment('Note}\n{tempo: 200'),
              SongLine(lyrics: 'Safe line', chords: [ChordPlacement(offset: 0, chord: Chord.parse('G'))]),
            ],
          ),
        ],
      );
      final written = ChordPro.write(hostile);
      expect(written.contains('{capo:'), isFalse);
      expect(written.contains('{key:'), isFalse);
      expect(written.contains('{tempo:'), isFalse);

      final reparsed = ChordPro.parse(written);
      expect(reparsed.capo, 0);
      expect(reparsed.key, isNull);
      expect(reparsed.tempo, isNull);
    });

    test('preserves surrogate pairs and uses grapheme columns across parse and write', () {
      const sheet = '   G       C\n😀😀 hello world';
      expect(detectFormat(sheet), SheetFormat.chordsOverLyrics);
      final parsed = ChordsOverLyrics.parse(sheet);
      final line = parsed.sections.single.lines.single;
      expect(line.chords[0], ChordPlacement(offset: 3, chord: Chord.parse('G')));
      expect(line.chords[1], ChordPlacement(offset: 11, chord: Chord.parse('C')));

      final written = ChordPro.write(parsed);
      // Verify no lone UTF-16 surrogates were produced.
      for (var i = 0; i < written.length; i++) {
        final cu = written.codeUnitAt(i);
        if (cu >= 0xD800 && cu <= 0xDBFF) {
          expect(i + 1 < written.length, isTrue);
          final low = written.codeUnitAt(i + 1);
          expect(low >= 0xDC00 && low <= 0xDFFF, isTrue);
          i++;
        } else {
          expect(cu < 0xDC00 || cu > 0xDFFF, isTrue, reason: 'unexpected lone low surrogate');
        }
      }
      expect(written.trim(), '😀😀 [G]hello wo[C]rld');
      expect(ChordPro.parse(written), equals(parsed));
    });
  });

  group('ChordsOverLyrics', () {
    const sample = '''
Title: Morning Light
Artist: Folk Band
Key: C
Capo: 3
Tempo: 104

[Intro]
| C | G | Am | F |

[Verse 1]
C              G
Waking up with morning light
Am             F
Everything is shining bright

Chorus:
F       G        C
Hold on to the day
''';

    test('parses metadata, headers, chord bars, and aligned chord-over-lyric offsets', () {
      final song = ChordsOverLyrics.parse(sample);
      expect(song.title, 'Morning Light');
      expect(song.artist, 'Folk Band');
      expect(song.key, MusicalKey.parse('C'));
      expect(song.capo, 3);
      expect(song.tempo, 104.0);
      expect(song.sections.length, 3);

      // Intro chord-only bar line
      final intro = song.sections[0];
      expect(intro.kind, SectionKind.intro);
      expect(intro.lines.single.isChordsOnly, isTrue);
      expect(intro.lines.single.chords.map((c) => c.chord.toString()), ['C', 'G', 'Am', 'F']);

      // Verse aligned chords
      final verse = song.sections[1];
      expect(verse.name, 'Verse 1');
      expect(verse.lines[0].lyrics, 'Waking up with morning light');
      expect(verse.lines[0].chords[0], ChordPlacement(offset: 0, chord: Chord.parse('C')));
      expect(verse.lines[0].chords[1], ChordPlacement(offset: 15, chord: Chord.parse('G')));

      // Chorus
      final chorus = song.sections[2];
      expect(chorus.kind, SectionKind.chorus);
      expect(chorus.lines.single.lyrics, 'Hold on to the day');
      expect(chorus.lines.single.chords.map((c) => c.chord.toString()), ['F', 'G', 'C']);
    });
  });

  group('detectFormat', () {
    test('distinguishes ChordPro, chords-over-lyrics, and plain text', () {
      expect(detectFormat('{title: Test}\n[G]Hello [D]world'), SheetFormat.chordPro);
      expect(detectFormat('[Am]Just inline [F]chords'), SheetFormat.chordPro);
      expect(
        detectFormat('[Verse 1]\nG        D\nHello my friend'),
        SheetFormat.chordsOverLyrics,
      );
      expect(
        detectFormat('Just some plain prose lyrics\nwithout any chords at all.'),
        SheetFormat.plainText,
      );
    });

    test('detects and parses N.C., %, and bar lines in chords-over-lyrics', () {
      const barsWithRepeat = '| G | % | C |';
      expect(detectFormat(barsWithRepeat), SheetFormat.chordsOverLyrics);
      final parsedBars = ChordsOverLyrics.parse(barsWithRepeat);
      expect(parsedBars.sections.single.lines.single.isChordsOnly, isTrue);
      expect(
        parsedBars.sections.single.lines.single.chords.map((c) => c.chord.toString()),
        ['G', 'G', 'C'],
      );

      const tightBars = '|G|%|C|';
      expect(detectFormat(tightBars), SheetFormat.chordsOverLyrics);
      expect(
        ChordsOverLyrics.parse(tightBars).allChords.map((c) => c.toString()),
        ['G', 'G', 'C'],
      );

      const withNc = 'N.C.   G   C\nWait   now go';
      expect(detectFormat(withNc), SheetFormat.chordsOverLyrics);
      final parsedNc = ChordsOverLyrics.parse(withNc);
      expect(parsedNc.sections.single.lines.single.lyrics, 'Wait   now go');
      expect(
        parsedNc.sections.single.lines.single.chords.map((c) => c.chord.toString()),
        ['G', 'C'],
      );
    });
  });
}
