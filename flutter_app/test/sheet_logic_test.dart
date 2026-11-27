// The window's sheet logic on the real core: capo / Easy / Transpose / Reduce, the mapping of
// the recording's (sounding) chords to the shapes played, note names, German parsing on paste.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/labels.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

List<String> shapes(SheetResult s) => [for (final c in s.played.allChords) '$c'];

void main() {
  final base = ChordPro.parse('{key: A}\n{capo: 2}\n[G]a [C]b');

  test('as written: the song’s own capo and shapes; Song.key is the sounding key', () {
    final s = computeSheet(base, const SheetOptions());
    expect((shapes(s).join(' '), s.capo, '${s.soundingKey}'), ('G C', 2, 'A'));
    expect('${s.played.playedKey}', 'G');
    // a recorded (sounding) A is played as the G shape with the capo at 2
    expect('${s.map(Chord.parse('A'))}', 'G');
  });

  test('a capo by hand moves the shapes, the sound stays', () {
    final open = computeSheet(base, const SheetOptions(capo: 0));
    expect((shapes(open).join(' '), open.capo, '${open.soundingKey}'), ('A D', 0, 'A'));
    expect('${open.map(Chord.parse('A'))}', 'A');
    final five = computeSheet(base, const SheetOptions(capo: 5));
    expect(shapes(five), ['E', 'A']);
  });

  test('Transpose moves the sound; Easy then finds easy shapes in the new key', () {
    final up = computeSheet(base, const SheetOptions(transpose: 1));
    expect('${up.soundingKey}', 'Bb');
    final hard = ChordPro.parse('{key: Eb}\n[Eb]a [Cm]b [Ab]c [Bb]d');
    final easy = computeSheet(hard, const SheetOptions(easy: true));
    expect(easy.capo, greaterThan(0));
    expect('${easy.soundingKey}', 'Eb');
    double score(Iterable<Chord> cs) => cs.map(Simplifier.chordDifficulty).reduce((a, b) => a + b);
    expect(score(easy.played.allChords), lessThan(score(hard.allChords)));
    // capo + shape = what sounds
    for (var i = 0; i < 4; i++) {
      expect((easy.played.allChords[i].root.pitchClass + easy.capo) % 12, hard.allChords[i].root.pitchClass);
    }
  });

  test('Reduce: Cmaj7 → C, Gsus4 → G, D/F# → D, Em7 → Em (sheet and recording alike)', () {
    final s = computeSheet(ChordPro.parse('[Cmaj7]a [Gsus4]b [D/F#]c [Em7]d'), const SheetOptions(reduce: true));
    expect(shapes(s), ['C', 'G', 'D', 'Em']);
    expect('${s.map(Chord.parse('Am7'))}', 'Am');
  });

  test('note names: letters, Do Re Mi, German H', () {
    expect(chordName(Chord.parse('Bm7'), NoteNaming.german), 'Hm7');
    expect(chordName(Chord.parse('Bb'), NoteNaming.german), 'B');
    expect(chordName(Chord.parse('F#m'), NoteNaming.solfege), 'Fa#m');
    expect(chordName(Chord.parse('C/G'), NoteNaming.standard), 'C/G');
    expect(keyName(MusicalKey.parse('Em'), NoteNaming.solfege), startsWith('Mi'));
    expect(namingOf('german'), NoteNaming.german);
    expect(namingOf('nonsense'), NoteNaming.standard);
  });

  test('"Title – Artist" for the song lookup', () {
    expect(ChordsModel.splitRequest('Wonderwall – Oasis'), ('Wonderwall', 'Oasis'));
    expect(ChordsModel.splitRequest('Hey Jude - The Beatles'), ('Hey Jude', 'The Beatles'));
    expect(ChordsModel.splitRequest('Yesterday'), ('Yesterday', ''));
  });

  testWidgets('with German note names a pasted B is B flat and H is B', (tester) async {
    final w = await openWindow(tester, settings: {'note_names': 'german'});
    final done = w.state(tester).model.importText('B      H\nwords here\nB      H\nmore words\n');
    await pumpUntil(tester, find.byKey(const ValueKey('chordpro-editor')));
    await done;
    final id = w.library.list().single.id;
    expect([for (final c in w.library.readSong(id)!.distinctChords) '$c'], ['Bb', 'B']);
    // shown in German again
    await tester.tap(find.byKey(const ValueKey('sheet-edit')));
    await tester.pumpAndSettle();
    expect(find.text('H'), findsWidgets);
  });
}
