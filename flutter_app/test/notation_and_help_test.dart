import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/band_lanes.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/notation_lane.dart';
import 'package:maprisma_chords/timeline_view.dart';

import 'helpers.dart';

Melody sampleMelody() => Melody(
  notes: [
    MelodyNote(start: 2.0, end: 2.5, midi: 64), // E4 (written E5)
    MelodyNote(start: 2.5, end: 3.0, midi: 66), // F#4 (written F#5, in Em key sig)
    MelodyNote(start: 3.0, end: 4.5, midi: 67), // G4 (written G5, dotted half)
    MelodyNote(start: 4.5, end: 4.7, midi: 65), // F4 natural (needs natural in Em)
  ],
  sections: [
    MelodySection(start: 0.0, end: 2.0, kind: MelodySectionKind.rhythm),
    MelodySection(start: 2.0, end: 6.0, kind: MelodySectionKind.solo),
  ],
);

void main() {
  group('Notation math (guitar treble 8vb)', () {
    test('KeySignature computes circle-of-fifths sharps and flats', () {
      expect(KeySignature.forKey(null).fifths, 0);
      expect(KeySignature.forKey(MusicalKey.parse('C')).fifths, 0);
      expect(KeySignature.forKey(MusicalKey.parse('Am')).fifths, 0);
      expect(KeySignature.forKey(MusicalKey.parse('G')).fifths, 1);
      expect(KeySignature.forKey(MusicalKey.parse('Em')).fifths, 1);
      expect(KeySignature.forKey(MusicalKey.parse('D')).fifths, 2);
      expect(KeySignature.forKey(MusicalKey.parse('F')).fifths, -1);
      expect(KeySignature.forKey(MusicalKey.parse('Dm')).fifths, -1);
      expect(KeySignature.forKey(MusicalKey.parse('Bb')).fifths, -2);
      expect(KeySignature.forKey(MusicalKey.parse('Gm')).fifths, -2);
    });

    test('staffNoteForGuitarMidi places open strings and handles key signature accidentals', () {
      final em = KeySignature.forKey(MusicalKey.parse('Em')); // 1 sharp: F#
      // Open low E2 (40) -> written E3 (52) = step -7
      expect(staffNoteForGuitarMidi(40, em).step, -7);
      expect(staffNoteForGuitarMidi(40, em).accidental, isNull);
      // Open G3 (55) -> written G4 (67) = 2nd line (step 2)
      expect(staffNoteForGuitarMidi(55, em).step, 2);
      // Open B3 (59) -> written B4 (71) = middle line (step 4)
      expect(staffNoteForGuitarMidi(59, em).step, 4);
      // Open high e4 (64) -> written E5 (76) = 4th space (step 7)
      expect(staffNoteForGuitarMidi(64, em).step, 7);
      // F#4 (66) -> written F#5 (step 8), covered by E minor key sig (no printed accidental)
      final fSharp = staffNoteForGuitarMidi(66, em);
      expect(fSharp.step, 8);
      expect(fSharp.accidental, isNull);
      // F4 natural (65) -> written F5 (step 8), needs natural (0) in E minor
      final fNat = staffNoteForGuitarMidi(65, em);
      expect(fNat.step, 8);
      expect(fNat.accidental, 0);
      // C#4 (61) -> written C#5 (step 5), needs sharp (+1) in E minor
      final cSharp = staffNoteForGuitarMidi(61, em);
      expect(cSharp.step, 5);
      expect(cSharp.accidental, 1);
      // Bb3 (58) in Dm (1 flat: Bb) -> written Bb4 (step 4), covered by key sig
      final dm = KeySignature.forKey(MusicalKey.parse('Dm'));
      final bb = staffNoteForGuitarMidi(58, dm);
      expect(bb.step, 4);
      expect(bb.accidental, isNull);
    });

    test('noteDurationKind classifies whole, half, quarter, eighth and sixteenth', () {
      const beat = 0.5; // 120 BPM
      expect(noteDurationKind(2.0, beat), NoteDurationKind.whole);
      expect(noteDurationKind(1.0, beat), NoteDurationKind.half);
      expect(noteDurationKind(0.5, beat), NoteDurationKind.quarter);
      expect(noteDurationKind(0.25, beat), NoteDurationKind.eighth);
      expect(noteDurationKind(0.10, beat), NoteDurationKind.sixteenth);
    });

    test('harmonic minor leading tone spells as raised 7th (C# in Dm, F# in Gm)', () {
      final dm = MusicalKey.parse('Dm');
      final dmSig = KeySignature.forKey(dm);
      final cSharp = staffNoteForGuitarMidi(61, dmSig, key: dm); // written C#5 (step 5)
      expect(cSharp.step, 5);
      expect(cSharp.accidental, 1);

      final gm = MusicalKey.parse('Gm');
      final gmSig = KeySignature.forKey(gm);
      final fSharp = staffNoteForGuitarMidi(66, gmSig, key: gm); // written F#5 (step 8)
      expect(fSharp.step, 8);
      expect(fSharp.accidental, 1);
    });

    test('bar-scoped accidentals persist within a bar, cancel with natural, and reset at bar line', () {
      const cSig = KeySignature(0);
      final cSharp = staffNoteForGuitarMidi(61, cSig); // C#5
      final cNat = staffNoteForGuitarMidi(60, cSig); // C5
      final accs = resolveBarAccidentals(
        [cSharp, cSharp, cNat, cSharp, cNat],
        [0, 0, 0, 1, 2],
        cSig,
      );
      expect(accs, [1, null, 0, 1, null]);
    });
  });

  group('Pre-0.2 melody backfill (Lotus Feet fix)', () {
    testWidgets('opening a song with melody == null automatically runs melody and populates solo & notation lanes', (tester) async {
      late String id;
      final legacy = TestEngine.demoAnalysis().copyWith(clearMelody: true, clearBand: true);
      final engine = TestEngine(melodyResult: sampleMelody(), stepTime: const Duration(milliseconds: 40));
      final w = await openWindow(
        tester,
        engine: engine,
        before: (w) => id = addAudioSong(w, title: 'Lotus Feet', analysis: legacy),
      );
      expect(w.library.readAnalysis(id)!.melody, isNull);

      await w.state(tester).model.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pump();
      expect(find.byKey(const ValueKey('finding-solo')), findsOneWidget);

      // Pump fake time until melody + band backfill completes (load + melody + band = 9 * 40 ms).
      for (var i = 0; i < 20 && find.byKey(const ValueKey('finding-solo')).evaluate().isNotEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('finding-solo')), findsNothing);
      expect(find.byKey(const ValueKey('no-solo')), findsNothing);
      expect(engine.calls, containsAllInOrder([startsWith('load '), 'melody', 'band']));

      // Persisted into analysis.json without losing chords
      final saved = w.library.readAnalysis(id)!;
      expect(saved.melody, isNotNull);
      expect(saved.melody!.notes, hasLength(4));
      expect(saved.chords, legacy.chords);

      // Both Solo tab and Notation lanes have the 4 notes and highlight in sync
      final p = w.state(tester).model.practice!;
      expect(p.tab, hasLength(4));
      unawaited(p.seek(2.2));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();
      final solo = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-solo'))).painter! as SoloLanePainter;
      final notation = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-notation'))).painter! as NotationLanePainter;
      expect(solo.current, 0);
      expect(notation.current, 0);
    });

    testWidgets('failed background melody shows Find the solo button without error toast', (tester) async {
      late String id;
      final legacy = TestEngine.demoAnalysis().copyWith(clearMelody: true, clearBand: true);
      final engine = TestEngine(failMelody: 'internal', stepTime: const Duration(milliseconds: 10));
      final w = await openWindow(
        tester,
        engine: engine,
        before: (w) => id = addAudioSong(w, title: 'Old Song', analysis: legacy),
      );
      await w.state(tester).model.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      for (var i = 0; i < 12 && find.byKey(const ValueKey('find-solo')).evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('find-solo')), findsOneWidget);
      expect(find.byKey(const ValueKey('no-solo')), findsNothing);
    });
  });

  group('Three collapsible timeline lanes', () {
    testWidgets('all 3 lanes open by default, each collapses/expands and persists in settings', (tester) async {
      late String id;
      final a = TestEngine.demoAnalysis().copyWith(melody: sampleMelody());
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: a));
      await w.state(tester).model.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('timeline-chords')), findsOneWidget);
      expect(find.byKey(const ValueKey('timeline-solo')), findsOneWidget);
      expect(find.byKey(const ValueKey('timeline-notation')), findsOneWidget);

      // Collapse Notation
      await tester.tap(find.byKey(const ValueKey('toggle-lane-notation')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('timeline-notation')), findsNothing);
      expect(w.services.settings.read()['timeline_notation'], isFalse);

      // Collapse Solo
      await tester.tap(find.byKey(const ValueKey('toggle-lane-solo')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('timeline-solo')), findsNothing);
      expect(w.services.settings.read()['timeline_solo'], isFalse);

      // Collapse Chords too (all 3 collapsed -> no overflow or exception)
      await tester.tap(find.byKey(const ValueKey('toggle-lane-chords')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('timeline-chords')), findsNothing);
      expect(tester.takeException(), isNull);

      // Expand Notation alone
      await tester.tap(find.byKey(const ValueKey('toggle-lane-notation')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('timeline-notation')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('band songs show collapsible Bass and Drums cards and support side-by-side split', (tester) async {
      late String id;
      final a = TestEngine.demoAnalysis().copyWith(
        melody: sampleMelody(),
        band: BandAnalysis(
          isBand: true,
          instruments: const ['chords', 'solo', 'bass', 'drums'],
          bass: [
            BassNote(start: 0.0, end: 1.0, midi: 28, velocity: 0.9, confidence: 0.8),
            BassNote(start: 1.0, end: 2.0, midi: 33, velocity: 0.85, confidence: 0.8),
          ],
          drums: [
            DrumHit(time: 0.0, kind: DrumKind.kick, velocity: 0.9),
            DrumHit(time: 0.5, kind: DrumKind.snare, velocity: 0.8),
            DrumHit(time: 0.25, kind: DrumKind.hat, velocity: 0.6),
          ],
        ),
      );
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w, title: 'Rock Band', analysis: a));
      await w.state(tester).model.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('band-badge')), findsOneWidget);
      // Guitar-first focus: Bass and Drums cards appear collapsed by default and expand on click.
      expect(find.byKey(const ValueKey('card-bass')), findsOneWidget);
      expect(find.byKey(const ValueKey('card-drums')), findsOneWidget);
      expect(find.byKey(const ValueKey('timeline-bass')), findsNothing);
      expect(find.byKey(const ValueKey('timeline-drums')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('toggle-lane-bass')));
      await tester.tap(find.byKey(const ValueKey('toggle-lane-drums')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('timeline-bass')), findsOneWidget);
      expect(find.byKey(const ValueKey('timeline-drums')), findsOneWidget);

      // Bass note highlights under play line
      final bass = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-bass'))).painter! as BassLanePainter;
      expect(bass.current, 0);

      // Switch to side-by-side vertical split layout
      await tester.tap(find.byIcon(Icons.view_column_outlined));
      await tester.pumpAndSettle();
      expect(w.services.settings.read()['timeline_split'], isTrue);
      // Chords (left column) and Bass/Drums (right column) sit side-by-side horizontally!
      final chordsBox = tester.getRect(find.byKey(const ValueKey('card-chords')));
      final bassBox = tester.getRect(find.byKey(const ValueKey('card-bass')));
      expect(bassBox.left, greaterThan(chordsBox.right - 1));

      // Collapse Bass & Drums cleanly
      await tester.tap(find.byKey(const ValueKey('toggle-lane-bass')));
      await tester.tap(find.byKey(const ValueKey('toggle-lane-drums')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('timeline-bass')), findsNothing);
      expect(find.byKey(const ValueKey('timeline-drums')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('Library first page & Animated Help page', () {
    testWidgets('one-click Practice button on song row opens Practice directly', (tester) async {
      late String id;
      await openWindow(tester, before: (w) => id = addSheet(w));
      await tester.tap(find.byKey(ValueKey('practice-$id')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('practice-page')), findsOneWidget);
    });

    testWidgets('Help page opens via sidebar, Library button, and F1; animates, pauses, and respects reduced motion', (tester) async {
      await openWindow(tester);
      // Open from Library header button
      await tester.tap(find.byKey(const ValueKey('library-help')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('help-page')), findsOneWidget);
      expect(find.byKey(const ValueKey('help-import')), findsOneWidget);
      expect(find.byKey(const ValueKey('help-timeline')), findsOneWidget);
      expect(find.byKey(const ValueKey('help-loop')), findsOneWidget);
      expect(find.byKey(const ValueKey('help-capo')), findsOneWidget);
      expect(find.byKey(const ValueKey('help-export')), findsOneWidget);
      await tester.scrollUntilVisible(find.byKey(const ValueKey('help-shortcuts')), 200, scrollable: find.byType(Scrollable).last);
      expect(find.byKey(const ValueKey('help-shortcuts')), findsOneWidget);

      // Pause previews toggle
      await tester.tap(find.byKey(const ValueKey('help-toggle-anim')));
      await tester.pump();
      expect(find.text('Play previews'), findsOneWidget);

      // Esc returns to Library
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('library-page')), findsOneWidget);

      // F1 re-opens Help
      await tester.sendKeyEvent(LogicalKeyboardKey.f1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey('help-page')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Help page renders cleanly in narrow window and with reduced motion', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await openWindow(tester, size: const Size(640, 520));
      await tester.tap(find.byKey(const ValueKey('nav-help')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('help-page')), findsOneWidget);
      expect(find.byKey(const ValueKey('help-toggle-anim')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
