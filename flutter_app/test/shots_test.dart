// Offscreen pictures of the window for the look check (MAPRISMA_SHOTS=<folder>), on a temporary
// HOME with demo songs; without MAPRISMA_SHOTS they only check that every state draws.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';

import 'helpers.dart';
import 'page_shots.dart';

const demo = '''{title: Knockin' Demo}
{artist: Practice Band}
{key: G}
{tempo: 76}
{start_of_verse}
[G]Mama, take this [D]badge off of [Am]me
[G]I can't use it [D]any[C]more
{end_of_verse}
{start_of_chorus}
[G]Knock, knock, [D]knockin' on [Am]heaven's door
[G]Knock, knock, [D]knockin' on [C]heaven's door
{end_of_chorus}
''';

void main() {
  setUpAll(loadShotFonts);

  for (final (name, look) in [('dark', darkLook), ('light', lightLook)]) {
    testWidgets('shots: library, sheet, editor, practice, settings ($name)', (tester) async {
      late String id;
      final w = await openWindow(tester, look: look, before: (w) {
        id = addSheet(w, text: demo);
        final a = addAudioSong(w, title: 'Riff from a file');
        w.library.setTags(a, ['to learn']);
        w.library.setFavourite(a, true);
        addSheet(w, text: '{title: Wonderwall (AI)}\n{key: F#m}\n{capo: 2}\n[Em7]a [G]b [Dsus4]c [A7sus4]d\n');
      });
      await saveShot(tester, '$name-1-library');
      await tester.ensureVisible(find.byKey(ValueKey('song-$id')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('song-$id')));
      await tester.pumpAndSettle();
      await saveShot(tester, '$name-2-sheet');
      if (name == 'dark') {
        await tester.tap(find.descendant(of: find.byKey(const ValueKey('sheet-text')), matching: find.byType(InkWell)).first);
        await tester.pumpAndSettle();
        await saveShot(tester, '$name-2b-sheet-preview');
        await tester.tap(find.byKey(const ValueKey('chord-preview-close')));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(const ValueKey('sheet-easy')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sheet-edit')));
      await tester.pumpAndSettle();
      await saveShot(tester, '$name-3-editor');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('practice-loop')));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump(const Duration(milliseconds: 4300));
      await tester.pump(const Duration(milliseconds: 120));
      await saveShot(tester, '$name-4-practice-pop');
      await tester.pump(const Duration(milliseconds: 900));
      await saveShot(tester, '$name-5-practice');
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      w.state(tester).home.currentState!.open(Section.settings);
      await tester.pumpAndSettle();
      await saveShot(tester, '$name-6-settings');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('shots: import running, narrow window', (tester) async {
    final w = await openWindow(tester, size: const Size(760, 700));
    await saveShot(tester, 'dark-7-narrow');
    final done = w.state(tester).model.importUrl('https://youtu.be/dQw4w9WgXcQ');
    await tester.pump(const Duration(milliseconds: 45));
    await saveShot(tester, 'dark-8-importing');
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    await done;
    w.state(tester).home.currentState!.open(Section.library);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('listen')));
    await tester.pump(const Duration(milliseconds: 3220));
    await tester.pump(const Duration(milliseconds: 200));
    await saveShot(tester, 'dark-9-listening');
    await tester.tap(find.byKey(const ValueKey('recording-cancel')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('shots: help page and band practice (stacked + multi-instrument violin/bass + split)', (tester) async {
    late String bandId;
    final bandAnalysis = TestEngine.demoAnalysis().copyWith(
      melody: Melody(
        instruments: const ['guitar', 'violin', 'saxophone'],
        notes: [
          MelodyNote(start: 0.5, end: 1.0, midi: 64, velocity: 0.85, confidence: 0.9, instrument: 'guitar'),
          MelodyNote(start: 1.0, end: 1.5, midi: 67, velocity: 0.85, confidence: 0.9, instrument: 'guitar'),
          MelodyNote(start: 1.5, end: 2.0, midi: 71, velocity: 0.85, confidence: 0.9, instrument: 'guitar'),
          MelodyNote(start: 2.0, end: 2.75, midi: 74, velocity: 0.9, confidence: 0.95, instrument: 'violin'),
          MelodyNote(start: 2.75, end: 3.25, midi: 76, velocity: 0.9, confidence: 0.95, instrument: 'violin'),
          MelodyNote(start: 3.25, end: 4.0, midi: 79, velocity: 0.9, confidence: 0.95, instrument: 'violin'),
          MelodyNote(start: 4.2, end: 5.0, midi: 62, velocity: 0.85, confidence: 0.9, instrument: 'saxophone'),
        ],
        sections: [
          MelodySection(start: 0.0, end: 2.0, kind: MelodySectionKind.solo, instrument: 'guitar'),
          MelodySection(start: 2.0, end: 4.0, kind: MelodySectionKind.solo, instrument: 'violin'),
          MelodySection(start: 4.0, end: 5.5, kind: MelodySectionKind.solo, instrument: 'saxophone'),
        ],
      ),
      band: BandAnalysis(
        isBand: true,
        instruments: const ['chords', 'solo', 'bass', 'drums'],
        bass: [
          BassNote(start: 0.0, end: 1.0, midi: 43, velocity: 0.85, confidence: 0.9),
          BassNote(start: 1.0, end: 2.0, midi: 38, velocity: 0.82, confidence: 0.88),
          BassNote(start: 2.0, end: 3.0, midi: 40, velocity: 0.88, confidence: 0.92),
          BassNote(start: 3.0, end: 4.0, midi: 36, velocity: 0.84, confidence: 0.89),
        ],
        drums: [
          DrumHit(time: 0.0, kind: DrumKind.kick, velocity: 0.95),
          DrumHit(time: 0.0, kind: DrumKind.hat, velocity: 0.55),
          DrumHit(time: 0.5, kind: DrumKind.snare, velocity: 0.90),
          DrumHit(time: 0.5, kind: DrumKind.hat, velocity: 0.55),
          DrumHit(time: 1.0, kind: DrumKind.kick, velocity: 0.92),
          DrumHit(time: 1.0, kind: DrumKind.hat, velocity: 0.55),
          DrumHit(time: 1.5, kind: DrumKind.snare, velocity: 0.88),
          DrumHit(time: 2.0, kind: DrumKind.kick, velocity: 0.94),
          DrumHit(time: 2.5, kind: DrumKind.snare, velocity: 0.90),
          DrumHit(time: 3.0, kind: DrumKind.kick, velocity: 0.91),
          DrumHit(time: 3.5, kind: DrumKind.snare, velocity: 0.88),
        ],
      ),
    );
    final w = await openWindow(
      tester,
      size: const Size(1280, 820),
      before: (w) => bandId = addAudioSong(w, title: 'Lotus Feet (Band)', analysis: bandAnalysis),
    );
    w.state(tester).home.currentState!.open(Section.help);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await saveShot(tester, 'dark-10-help');

    await w.state(tester).model.open(bandId);
    w.state(tester).home.currentState!.open(Section.practice);
    await tester.pumpAndSettle();
    await w.state(tester).model.practice!.seek(1.6);
    await tester.pumpAndSettle();
    await saveShot(tester, 'dark-11-band-stacked');

    // Switch to Violin solo + Bass clef notation transcript + Piano chord diagrams
    w.state(tester).model.setChordDiagramMode('piano');
    w.state(tester).model.setSoloInstrument('violin');
    w.state(tester).model.setNotationInstrument('bass');
    await w.state(tester).model.practice!.seek(2.4);
    await tester.pumpAndSettle();
    await saveShot(tester, 'dark-11b-violin-piano-bass-notation');

    // Silent window for Violin (seek to t=0.5 where only Guitar plays) -> shows jump overlay!
    await w.state(tester).model.practice!.seek(0.5);
    await tester.pumpAndSettle();
    await saveShot(tester, 'dark-11c-violin-jump-overlay');

    w.state(tester).model.setChordDiagramMode('guitar');
    w.state(tester).model.setSoloInstrument('all');
    w.state(tester).model.setNotationInstrument(null);
    w.state(tester).model.setTimelineSplit(true);
    await tester.pumpAndSettle();
    await saveShot(tester, 'dark-12-band-split');
    expect(tester.takeException(), isNull);
  });
}
