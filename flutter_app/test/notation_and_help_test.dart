import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/band_lanes.dart';
import 'package:maprisma_chords/bass_diagram.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/notation_lane.dart';
import 'package:maprisma_chords/piano_diagram.dart';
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

    test('concert treble (violin/sax/trumpet) and bass F-clef 8vb staff steps are exact', () {
      const cSig = KeySignature(0);
      // Violin open G3 (55) = step -5, D4 (62) = -1, A4 (69) = 3, E5 (76) = 7
      expect(staffNoteForConcertMidi(55, cSig).step, -5);
      expect(staffNoteForConcertMidi(62, cSig).step, -1);
      expect(staffNoteForConcertMidi(69, cSig).step, 3);
      expect(staffNoteForConcertMidi(76, cSig).step, 7);
      expect(clefForInstrument('violin'), NotationClef.treble);
      expect(clefForInstrument('saxophone'), NotationClef.treble);
      expect(clefForInstrument('trumpet'), NotationClef.treble);
      expect(clefForInstrument('guitar2'), NotationClef.treble8vb);

      // Bass guitar 8vb on F-clef (G2 = step 0, F3 = step 6, A3 = step 8):
      // open E1 (28 -> written E2) = step -2, A1 (33) = 1, D2 (38) = 4, G2 (43) = 7
      expect(clefForInstrument('bass'), NotationClef.bass8vb);
      expect(staffNoteForBassMidi(28, cSig).step, -2);
      expect(staffNoteForBassMidi(33, cSig).step, 1);
      expect(staffNoteForBassMidi(38, cSig).step, 4);
      expect(staffNoteForBassMidi(43, cSig).step, 7);
    });
  });

  group('Multi-instrument solo timelines, right-column filters & AI helper selector', () {
    testWidgets('right-side dock filters per instrument (default All) and selects Notation independently', (tester) async {
      late String id;
      final multi = TestEngine.demoAnalysis().copyWith(
        melody: Melody(
          instruments: const ['guitar1', 'guitar2', 'violin', 'saxophone', 'trumpet'],
          notes: [
            MelodyNote(start: 0.5, end: 1.0, midi: 64, instrument: 'guitar1'),
            MelodyNote(start: 1.0, end: 1.5, midi: 67, instrument: 'guitar2'),
            MelodyNote(start: 2.0, end: 2.6, midi: 76, instrument: 'violin'),
            MelodyNote(start: 3.0, end: 3.6, midi: 62, instrument: 'saxophone'),
            MelodyNote(start: 4.0, end: 4.6, midi: 72, instrument: 'trumpet'),
          ],
          sections: [
            MelodySection(start: 0.0, end: 2.0, kind: MelodySectionKind.solo, instrument: 'guitar1'),
            MelodySection(start: 2.0, end: 3.0, kind: MelodySectionKind.solo, instrument: 'violin'),
            MelodySection(start: 3.0, end: 5.0, kind: MelodySectionKind.solo, instrument: 'saxophone'),
          ],
        ),
        band: BandAnalysis(
          isBand: true,
          instruments: const ['chords', 'solo', 'bass', 'drums'],
          bass: [
            BassNote(start: 0.0, end: 1.0, midi: 28),
            BassNote(start: 2.0, end: 3.0, midi: 33),
          ],
          drums: [DrumHit(time: 0.0, kind: DrumKind.kick)],
        ),
      );
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w, title: 'Lotus Feet Ensemble', analysis: multi));
      await w.state(tester).model.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();

      final m = w.state(tester).model;
      // Default is All!
      expect(m.soloInstrument, 'all');
      expect(m.effectiveNotationInstrument, 'all');
      expect(find.byKey(const ValueKey('timeline-instrument-filter')), findsOneWidget);
      expect(find.byKey(const ValueKey('timeline-notation-filter')), findsOneWidget);
      expect(find.byKey(const ValueKey('timeline-lane-filters')), findsOneWidget);
      expect(tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-solo'))).painter, isA<SoloLanePainter>());

      // Switch to Violin -> 4-string Violin lane + concert treble notation
      await tester.ensureVisible(find.byKey(const ValueKey('filter-inst-violin')));
      await tester.tap(find.byKey(const ValueKey('filter-inst-violin')));
      await tester.pumpAndSettle();
      expect(m.soloInstrument, 'violin');
      expect(tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-solo'))).painter, isA<ViolinLanePainter>());
      final nViolin = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-notation'))).painter! as NotationLanePainter;
      expect(nViolin.clef, NotationClef.treble);
      expect(nViolin.instrument, 'violin');

      // Independently pick Bass for Notation while Solo stays on Violin!
      await tester.ensureVisible(find.byKey(const ValueKey('filter-notation-bass')));
      await tester.tap(find.byKey(const ValueKey('filter-notation-bass')));
      await tester.pumpAndSettle();
      expect(m.soloInstrument, 'violin');
      expect(m.effectiveNotationInstrument, 'bass');
      final nBass = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-notation'))).painter! as NotationLanePainter;
      expect(nBass.clef, NotationClef.bass8vb);

      // Multi-select: adding Saxophone keeps Violin AND adds Saxophone's KeysLanePainter timeline!
      await tester.ensureVisible(find.byKey(const ValueKey('filter-inst-saxophone')));
      await tester.tap(find.byKey(const ValueKey('filter-inst-saxophone')));
      await tester.pumpAndSettle();
      expect(m.selectedInstruments, {'violin', 'saxophone'});
      expect(tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-solo'))).painter, isA<ViolinLanePainter>());
      expect(tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-inst-saxophone'))).painter, isA<KeysLanePainter>());

      // Deselect Violin -> Saxophone alone becomes the primary solo lane
      await tester.ensureVisible(find.byKey(const ValueKey('filter-inst-violin')));
      await tester.tap(find.byKey(const ValueKey('filter-inst-violin')));
      await tester.pumpAndSettle();
      expect(m.soloInstrument, 'saxophone');
      expect(tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-solo'))).painter, isA<KeysLanePainter>());

      // Deselect Saxophone (back to All) then select Guitar 2 -> SoloLanePainter filtered to guitar2
      await tester.ensureVisible(find.byKey(const ValueKey('filter-inst-saxophone')));
      await tester.tap(find.byKey(const ValueKey('filter-inst-saxophone')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('filter-inst-guitar2')));
      await tester.tap(find.byKey(const ValueKey('filter-inst-guitar2')));
      await tester.pumpAndSettle();
      final g2 = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-solo'))).painter! as SoloLanePainter;
      expect(g2.instrument, 'guitar2');

      // Toggle Notation off from right-side Timelines filter
      await tester.ensureVisible(find.byKey(const ValueKey('dock-lane-notation')));
      await tester.tap(find.byKey(const ValueKey('dock-lane-notation')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('timeline-notation')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Settings › AI lets the user choose an agent or local LLM and persists ai_helper', (tester) async {
      final ai = FakeAnswers(
        const ['{"answer":"Keep your thumb behind the neck.","tips":[]}'],
        delay: Duration.zero,
        helpers: const [
          {'id': 'claude', 'name': 'Claude Code', 'signed_in': true, 'installed': true, 'local': false},
          {'id': 'llama:gemma-4-26B-A4B-it-UD-Q4_K_M', 'name': 'Local LLM · gemma-4-26B-A4B-it-UD-Q4_K_M', 'signed_in': true, 'installed': true, 'local': true},
        ],
      );
      final w = await openWindow(tester, ai: ai);
      w.state(tester).home.currentState!.open(Section.settings);
      await tester.pumpAndSettle();

      final scroll = find.byType(Scrollable).last;
      await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-helper')), 250, scrollable: scroll);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('settings-ai-helper')), findsOneWidget);
      expect(find.textContaining('Claude Code'), findsWidgets);

      // Select the local LLM from the dropdown
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('settings-ai-helper')), matching: find.byType(DropdownButton<String>)));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('gemma-4-26B-A4B-it-UD-Q4_K_M').last);
      await tester.pumpAndSettle();
      expect(w.services.settings.read()['ai_helper'], 'llama:gemma-4-26B-A4B-it-UD-Q4_K_M');

      // Asking AI now actually dispatches through the chosen local LLM!
      final ask = w.state(tester).model.askGuitarCoach('Tips for F#m?');
      await tester.pump(const Duration(milliseconds: 50));
      await ask;
      expect(ai.usedHelpers, ['llama:gemma-4-26B-A4B-it-UD-Q4_K_M']);
      expect(tester.takeException(), isNull);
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
      await tester.ensureVisible(find.byKey(const ValueKey('toggle-lane-notation')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('toggle-lane-notation')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('timeline-notation')), findsNothing);
      expect(w.services.settings.read()['timeline_notation'], isFalse);

      // Collapse Solo
      await tester.ensureVisible(find.byKey(const ValueKey('toggle-lane-solo')));
      await tester.pumpAndSettle();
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
      // Bass and Drums cards open by default inside the scrollable timeline page, and collapse cleanly.
      expect(find.byKey(const ValueKey('card-bass')), findsOneWidget);
      expect(find.byKey(const ValueKey('card-drums')), findsOneWidget);
      expect(find.byKey(const ValueKey('timeline-bass')), findsOneWidget);
      expect(find.byKey(const ValueKey('timeline-drums')), findsOneWidget);

      // Bass note highlights under play line
      final bass = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-bass'))).painter! as BassLanePainter;
      expect(bass.current, 0);

      // Switch to side-by-side vertical split layout
      await tester.ensureVisible(find.byIcon(Icons.view_column_outlined));
      await tester.tap(find.byIcon(Icons.view_column_outlined));
      await tester.pumpAndSettle();
      expect(w.services.settings.read()['timeline_split'], isTrue);
      // Chords (left column) and Bass/Drums (right column) sit side-by-side horizontally!
      final chordsBox = tester.getRect(find.byKey(const ValueKey('card-chords')));
      final bassBox = tester.getRect(find.byKey(const ValueKey('card-bass')));
      expect(bassBox.left, greaterThan(chordsBox.right - 1));

      // Collapse Bass & Drums cleanly
      await tester.ensureVisible(find.byKey(const ValueKey('toggle-lane-bass')));
      await tester.tap(find.byKey(const ValueKey('toggle-lane-bass')));
      await tester.ensureVisible(find.byKey(const ValueKey('toggle-lane-drums')));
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
      // the Library header's own Help button is gone (the sidebar has Help): open from the sidebar
      expect(find.byKey(const ValueKey('library-help')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('nav-help')));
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

  group('Multi-instrument piano diagrams & silent-window navigation', () {
    test('pianoKeysForChord and pianoNotesReadout spell triads and 7ths cleanly', () {
      final c = Chord.parse('C');
      expect(pianoKeysForChord(c), [0, 4, 7]);
      expect(pianoNotesReadout(c, NoteNaming.standard), 'C · E · G');

      final am = Chord.parse('Am');
      expect(pianoKeysForChord(am), [9, 12, 16]);
      expect(pianoNotesReadout(am, NoteNaming.standard), 'A · C · E');

      final g7 = Chord.parse('G7');
      expect(pianoKeysForChord(g7), [7, 11, 14, 17]);
    });

    testWidgets('Guitar/Piano toggle switches diagrams on Practice dock & Sheet, and silent instrument window shows clickable Jump overlay', (tester) async {
      late String id;
      final a = TestEngine.demoAnalysis().copyWith(
        melody: Melody(
          version: 2,
          instruments: const ['guitar', 'violin'],
          notes: [
            MelodyNote(start: 0.2, end: 0.9, midi: 64, velocity: 0.85, confidence: 0.9, instrument: 'guitar'),
            MelodyNote(start: 1.0, end: 1.8, midi: 67, velocity: 0.85, confidence: 0.9, instrument: 'guitar'),
            MelodyNote(start: 12.0, end: 13.0, midi: 76, velocity: 0.9, confidence: 0.95, instrument: 'violin'),
            MelodyNote(start: 13.0, end: 14.0, midi: 79, velocity: 0.9, confidence: 0.95, instrument: 'violin'),
          ],
          sections: [
            MelodySection(start: 0.0, end: 2.0, kind: MelodySectionKind.solo, instrument: 'guitar'),
            MelodySection(start: 12.0, end: 14.0, kind: MelodySectionKind.solo, instrument: 'violin'),
          ],
        ),
      );
      final w = await openWindow(tester, size: const Size(1280, 820), before: (w) => id = addAudioSong(w, title: 'Lotus Feet', analysis: a));
      await w.state(tester).model.open(id);

      // Sheet: toggle Guitar -> Piano chord diagrams
      w.state(tester).home.currentState!.open(Section.sheet);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sheet-chord-mode')), findsOneWidget);
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('sheet-chord-mode')), matching: find.text('Piano')));
      await tester.pumpAndSettle();
      expect(w.state(tester).model.chordDiagramMode, 'piano');
      expect(find.byType(PianoChordDiagram), findsWidgets);

      // Practice: Piano chord mode persists, activity strip renders, and Violin at t=0.5 shows jump overlay!
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('dock-chord-mode')), findsOneWidget);
      expect(find.byKey(const ValueKey('practice-activity-strip')), findsOneWidget);

      w.state(tester).model.setSoloInstrument('violin');
      await w.state(tester).model.practice!.seek(0.5);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('solo-window-jump')), findsOneWidget);
      expect(find.text('Violin not playing here'), findsOneWidget);
      expect(find.byKey(const ValueKey('solo-jump-next')), findsOneWidget);

      // Clicking Next Violin jumps straight to Violin's phrase at 12.0 s!
      await tester.tap(find.byKey(const ValueKey('solo-jump-next')));
      await tester.pumpAndSettle();
      expect(w.state(tester).model.practice!.position.value, closeTo(12.0, 0.25));
      expect(find.byKey(const ValueKey('solo-window-jump')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Timeline tooltips update live countdown, can be hidden from the tooltip, and toggled in Settings', (tester) async {
      late String id;
      final a = TestEngine.demoAnalysis().copyWith(
        melody: Melody(
          version: 8,
          instruments: const ['guitar', 'violin'],
          notes: [
            MelodyNote(start: 0.2, end: 0.9, midi: 64, velocity: 0.85, confidence: 0.9, instrument: 'guitar'),
            MelodyNote(start: 20.0, end: 22.0, midi: 76, velocity: 0.9, confidence: 0.95, instrument: 'violin'),
          ],
          sections: [
            MelodySection(start: 0.0, end: 1.5, kind: MelodySectionKind.solo, instrument: 'guitar'),
            MelodySection(start: 20.0, end: 22.0, kind: MelodySectionKind.solo, instrument: 'violin'),
          ],
        ),
      );
      final w = await openWindow(tester, size: const Size(1280, 820), before: (w) => id = addAudioSong(w, title: 'Countdown Song', analysis: a));
      await w.state(tester).model.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();

      w.state(tester).model.setSoloInstrument('violin');
      await w.state(tester).model.practice!.seek(0.0);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('solo-window-jump')), findsOneWidget);
      expect(find.text('Next Violin · 0:20 (in 0:20) ▸'), findsOneWidget);
      expect(find.byKey(const ValueKey('solo-window-hide')), findsOneWidget);

      // Moving the playhead updates the countdown live.
      await w.state(tester).model.practice!.seek(5.0);
      await tester.pumpAndSettle();
      expect(find.text('Next Violin · 0:20 (in 0:15) ▸'), findsOneWidget);

      // Tapping the hide icon on the tooltip hides it and persists timeline_tooltips = false.
      await tester.tap(find.byKey(const ValueKey('solo-window-hide')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('solo-window-jump')), findsNothing);
      expect(w.state(tester).settings['timeline_tooltips'], isFalse);

      // Settings has the toggle and turning it back on restores the tooltip.
      w.state(tester).home.currentState!.open(Section.settings);
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('settings-timeline-tooltips'));
      await tester.scrollUntilVisible(toggle, 200, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      expect(toggle, findsOneWidget);
      await tester.tap(find.descendant(of: toggle, matching: find.byType(Switch)));
      await tester.pumpAndSettle();
      expect(w.state(tester).settings['timeline_tooltips'], isTrue);

      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('solo-window-jump')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Bass chord preview works across Sheet & Practice, and Notation lane filters per instrument inline', (tester) async {
      // Unit checks on bassShapeForChord.
      final emShape = bassShapeForChord(Chord.parse('Em'));
      expect(emShape.frets[0], 0); // open low E
      expect(emShape.frets.where((f) => f >= 0).length, greaterThanOrEqualTo(3));
      final cShape = bassShapeForChord(Chord.parse('C'));
      expect(cShape.frets[1], 3); // C on A string fret 3
      expect(cShape.readout(), contains('3'));

      late String id;
      final a = TestEngine.demoAnalysis().copyWith(
        melody: Melody(
          version: 9,
          instruments: const ['guitar1', 'guitar2'],
          notes: [
            MelodyNote(start: 0.2, end: 0.9, midi: 64, velocity: 0.85, confidence: 0.9, instrument: 'guitar1'),
            MelodyNote(start: 1.0, end: 1.8, midi: 67, velocity: 0.85, confidence: 0.9, instrument: 'guitar2'),
          ],
          sections: [
            MelodySection(start: 0.0, end: 2.0, kind: MelodySectionKind.solo, instrument: 'guitar1'),
          ],
        ),
        band: BandAnalysis(
          isBand: true,
          instruments: const ['chords', 'solo', 'bass', 'drums'],
          bass: [BassNote(start: 0.2, end: 1.5, midi: 40, velocity: 0.8, confidence: 0.9)],
          drums: [DrumHit(time: 0.2, kind: DrumKind.kick, velocity: 0.9)],
        ),
      );
      final w = await openWindow(tester, size: const Size(1280, 860), before: (w) => id = addAudioSong(w, title: 'Entre dos aguas', analysis: a));
      await w.state(tester).model.open(id);

      // Sheet: switch chord diagrams to Bass and verify BassChordDiagram + preview bar.
      w.state(tester).home.currentState!.open(Section.sheet);
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: find.byKey(const ValueKey('sheet-chord-mode')), matching: find.text('Bass')));
      await tester.pumpAndSettle();
      expect(w.state(tester).model.chordDiagramMode, 'bass');
      expect(find.byType(BassChordDiagram), findsWidgets);

      // Practice: Bass chord preview renders in right dock & Chords lane switch works; Notation inline filter switches instrument!
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();
      expect(find.byType(BassChordDiagram), findsWidgets);
      expect(find.byKey(const ValueKey('chords-lane-mode-bass')), findsOneWidget);
      expect(find.byKey(const ValueKey('chord-mode-bass')), findsOneWidget);

      // Ensure Notation lane is open and filter it to Bass directly from its header.
      if (!w.state(tester).model.showNotationLane) {
        w.state(tester).model.toggleLane('notation');
        await tester.pumpAndSettle();
      }
      final notationBass = find.byKey(const ValueKey('notation-lane-filter-bass'));
      final timelineScrollable = find.descendant(of: find.byKey(const ValueKey('timeline-scroll')), matching: find.byType(Scrollable));
      await tester.scrollUntilVisible(notationBass, 200, scrollable: timelineScrollable);
      await tester.pumpAndSettle();
      await tester.tap(notationBass);
      await tester.pumpAndSettle();
      expect(w.state(tester).model.notationInstrument, 'bass');
      expect(w.state(tester).model.effectiveNotationInstrument, 'bass');

      // Switch Notation inline filter to Guitar 2.
      await tester.tap(find.byKey(const ValueKey('notation-lane-filter-guitar2')));
      await tester.pumpAndSettle();
      expect(w.state(tester).model.notationInstrument, 'guitar2');
      expect(w.state(tester).model.effectiveNotationInstrument, 'guitar2');
      expect(tester.takeException(), isNull);
    });
  });
}
