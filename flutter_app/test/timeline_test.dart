import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_chords/pdf_export.dart';
import 'package:maprisma_chords/timeline_view.dart';

import 'helpers.dart';

/// The demo song (G Em C D, two seconds each, 120 BPM) with a detected melody: a solo from 8 to
/// 12 s (E4 open e, G4, a sustained A4, B4), a note before it, and a teacher talking 20–24 s.
AnalysisResult melodyAnalysis() => TestEngine.demoAnalysis().copyWith(
  melody: Melody(
    notes: [
      MelodyNote(start: 2.0, end: 2.4, midi: 64),
      MelodyNote(start: 8.0, end: 8.5, midi: 64),
      MelodyNote(start: 8.5, end: 9.0, midi: 67),
      MelodyNote(start: 9.0, end: 10.5, midi: 69),
      MelodyNote(start: 10.5, end: 11.0, midi: 71),
      // a "note" while talking: not shown
      MelodyNote(start: 21.0, end: 21.5, midi: 60),
    ],
    sections: [
      MelodySection(start: 0, end: 8, kind: MelodySectionKind.rhythm),
      MelodySection(start: 8, end: 12, kind: MelodySectionKind.solo),
      MelodySection(start: 20, end: 24, kind: MelodySectionKind.speech),
    ],
  ),
);

Future<void> openTimeline(WidgetTester tester, ChordsTest w, String id) async {
  await w.state(tester).model.open(id);
  w.state(tester).home.currentState!.open(Section.practice);
  await tester.pumpAndSettle();
}

ChordsLanePainter chordsPainter(WidgetTester tester) => tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-chords'))).painter! as ChordsLanePainter;
SoloLanePainter soloPainter(WidgetTester tester) => tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-solo'))).painter! as SoloLanePainter;

void main() {
  testWidgets('Timeline is the default view; Big chord is kept per song', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    expect(find.byKey(const ValueKey('timeline-view')), findsOneWidget);
    expect(find.byKey(const ValueKey('current-chord')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('view-big')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('current-chord')), findsOneWidget);
    expect(find.byKey(const ValueKey('timeline-view')), findsNothing);
    expect(w.library.readPractice(id).view, PracticeView.big);
    // opened again: still Big chord
    await openTimeline(tester, w, id);
    expect(find.byKey(const ValueKey('current-chord')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('view-timeline')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('timeline-view')), findsOneWidget);
    expect(w.library.readPractice(id).view, PracticeView.timeline);
  });

  testWidgets('switching the view on a song not practised yet keeps the default speed', (tester) async {
    late String id;
    final w = await openWindow(tester, settings: {'default_speed': 75}, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    expect(w.state(tester).model.practice!.speed, .75);
    await tester.tap(find.byKey(const ValueKey('view-big')));
    await tester.pumpAndSettle();
    expect(w.library.readPractice(id).speed, .75);
    await openTimeline(tester, w, id);
    expect(w.state(tester).model.practice!.speed, .75);
  });

  testWidgets('the position lights the chord and the note under the play line; the next chord pulses', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final p = w.state(tester).model.practice!;
    // the tab: E4 on the open high e, then G4, A4, B4 in open position; the talking note left out
    expect((p.tab.first.string, p.tab.first.fret), (5, 0));
    expect(p.tab.length, 5);
    expect(p.tab.every((n) => n.start < 20), isTrue);
    expect(p.solos.single.start, 8);
    expect(p.talks.single.start, 20);
    expect(p.spans.single.label, 'Solo');
    for (final n in p.tab) {
      expect(standardGuitarTuning[n.string] + n.fret, n.midi, reason: 'sounds as detected');
    }

    await p.seek(9.2);
    await tester.pump();
    expect(chordsPainter(tester).current, 4, reason: 'G from 8 to 10 s');
    expect(soloPainter(tester).current, 3, reason: 'the sustained A4 (9–10.5 s)');
    expect(chordsPainter(tester).pulse, isNull, reason: 'more than a beat before the change');
    await p.seek(9.7);
    await tester.pump();
    final pulse = chordsPainter(tester).pulse!;
    expect(pulse.index, 5);
    expect(pulse.amount, inInclusiveRange(0, 1));
    await p.seek(11.5);
    await tester.pump();
    expect(soloPainter(tester).current, -1, reason: 'no note sounds at 11.5 s');
    expect(chordsPainter(tester).current, 5);
  });

  testWidgets('zoom 4 / 8 / 16 s; dragging scrubs, a click jumps', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final m = w.state(tester).model;
    final p = m.practice!;
    expect(chordsPainter(tester).seconds, 8);
    await tester.tap(find.text('4 s'));
    await tester.pumpAndSettle();
    expect(m.timelineSeconds, 4);
    expect(chordsPainter(tester).seconds, 4);
    expect(soloPainter(tester).seconds, 4);
    await tester.tap(find.text('16 s'));
    await tester.pumpAndSettle();
    expect(chordsPainter(tester).seconds, 16);

    final width = tester.getSize(find.byKey(const ValueKey('timeline-chords'))).width;
    final perSecond = width / 16;
    // the music dragged to the left: later in the song
    await tester.timedDrag(find.byKey(const ValueKey('timeline-chords')), Offset(-perSecond * 4, 0), const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(p.position.value, closeTo(4, .3));
    await tester.timedDrag(find.byKey(const ValueKey('timeline-solo')), Offset(perSecond * 2, 0), const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(p.position.value, closeTo(2, .3));
    // a click right of the play line jumps ahead by that distance
    final box = tester.getRect(find.byKey(const ValueKey('timeline-chords')));
    await tester.tapAt(Offset(box.left + width * playLineAt + perSecond * 3, box.center.dy));
    await tester.pumpAndSettle();
    expect(p.position.value, closeTo(5, .2));
  });

  testWidgets('the A–B loop is shaded on both lanes', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final p = w.state(tester).model.practice!;
    final scheme = Theme.of(tester.element(find.byKey(const ValueKey('timeline-view')))).colorScheme;
    final shade = scheme.tertiary.withValues(alpha: .14);
    expect(tester.renderObject(find.byKey(const ValueKey('timeline-chords'))), isNot(paints..something((m, args) => m == #drawRect && (args[1] as Paint).color.toARGB32() == shade.toARGB32())));
    await p.seek(2.5);
    await p.markLoop();
    await p.seek(4.5);
    await p.markLoop();
    await p.seek(3);
    await tester.pumpAndSettle();
    expect((p.loopA, p.loopB), (2.0, 6.0));
    final size = tester.getSize(find.byKey(const ValueKey('timeline-chords')));
    final g = TimelineGeometry(size.width, 8, 3);
    for (final lane in ['timeline-chords', 'timeline-solo']) {
      final h = tester.getSize(find.byKey(ValueKey(lane))).height;
      final top = lane == 'timeline-chords' ? chordsPainter(tester).rulerHeight() : 0.0;
      final want = Rect.fromLTRB(g.xOf(2), top, g.xOf(6), h);
      expect(tester.renderObject(find.byKey(ValueKey(lane))), paints..something((m, args) {
        if (m != #drawRect || (args[1] as Paint).color.toARGB32() != shade.toARGB32()) return false;
        final r = args[0] as Rect;
        return (r.left - want.left).abs() < .01 && (r.right - want.right).abs() < .01 && (r.top - want.top).abs() < .01 && (r.bottom - want.bottom).abs() < .01;
      }), reason: lane);
    }
  });

  testWidgets('reduced motion: no pulsing, the lanes move a beat at a time', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();
    await openTimeline(tester, w, id);
    final p = w.state(tester).model.practice!;
    final state = tester.state<TimelineViewState>(find.byKey(const ValueKey('timeline-view')));
    expect(state.clock.reduced, isTrue);
    await p.seek(9.7);
    await tester.pump();
    expect(state.clock.t, 9.5, reason: 'snapped to the beat');
    expect(chordsPainter(tester).pulse!.amount, 1, reason: 'a steady mark, no pulse');
    await p.seek(9.9);
    await tester.pump();
    expect(chordsPainter(tester).pulse!.amount, 1);
    expect(state.clock.t, 9.5);
  });

  testWidgets('smooth: while playing the clock runs on between reports, without rebuilding the lanes', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final p = w.state(tester).model.practice!;
    final state = tester.state<TimelineViewState>(find.byKey(const ValueKey('timeline-view')));
    final painter = chordsPainter(tester);
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(p.playing, isTrue);
    expect(state.clock.t, greaterThan(0));
    expect(identical(chordsPainter(tester), painter) || chordsPainter(tester).clock == painter.clock, isTrue);
    final rebuilt = chordsPainter(tester);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(identical(chordsPainter(tester), rebuilt), isTrue, reason: 'frames repaint, the widgets stay');
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    await tester.pumpAndSettle();
    expect(p.playing, isFalse);
  });

  testWidgets('no melody: “No solo detected”; a clock song labels the sheet’s sections', (tester) async {
    late String id, sheetId;
    final w = await openWindow(
      tester,
      before: (w) {
        id = addAudioSong(w);
        sheetId = addSheet(w, text: '{title: Parts}\n{tempo: 120}\n{start_of_verse}\n[G]a [C]b\n{end_of_verse}\n{start_of_chorus}\n[D]c\n{end_of_chorus}\n');
      },
    );
    await openTimeline(tester, w, id);
    expect(find.byKey(const ValueKey('no-solo')), findsOneWidget);
    expect(find.text('No solo detected'), findsOneWidget);
    await openTimeline(tester, w, sheetId);
    expect(find.text('No solo detected'), findsOneWidget);
    final p = w.state(tester).model.practice!;
    expect([for (final s in p.spans) (s.label, s.start, s.end)], [('Verse', 0.0, 4.0), ('Chorus', 4.0, 6.0)]);
  });

  testWidgets('narrow windows and 1.5× text: no overflow', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    for (final size in const [Size(1280, 860), Size(820, 600), Size(640, 480)]) {
      late String id;
      final w = await openWindow(tester, size: size, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
      expect(MediaQuery.textScalerOf(tester.element(find.byType(Scaffold).first)).scale(10), 15);
      await openTimeline(tester, w, id);
      expect(find.byKey(const ValueKey('timeline-view')), findsOneWidget, reason: '$size');
      expect(tester.takeException(), isNull, reason: '$size');
      await w.state(tester).model.practice!.seek(9.2);
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '$size');
    }
  });

  testWidgets('the sheet shows the solo as tab; it follows Transpose', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    final m = w.state(tester).model;
    await m.open(id);
    w.state(tester).home.currentState!.open(Section.sheet);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('solo-tabs')), findsOneWidget);
    expect(find.textContaining('Solo · 0:08–0:12'), findsOneWidget);
    String tab() => tester.widget<SelectableText>(find.byKey(const ValueKey('solo-tab-0'))).data!;
    final solo = m.analysis!.melody!;
    // the frets as the core maps the solo's notes (sounding pitch, standard tuning, no capo)
    List<int> frets(int transpose) => [for (final n in TabMapper.map(solo.notesIn(solo.soloSections.single), transpose: transpose, dropOutOfRange: true)) n.fret];
    List<int> shown() => [for (final x in RegExp(r'(?<=-)(\d+)(?=-)').allMatches(tab().split('\n').map((l) => l.substring(2)).join())) int.parse(x[0]!)]..sort();
    expect([for (final l in tab().split('\n').take(6)) l.substring(0, 2)], ['e|', 'B|', 'G|', 'D|', 'A|', 'E|'], reason: 'high e on top');
    expect(shown(), frets(0)..sort());
    final before = tab();
    m.setOptions(m.options.copyWith(transpose: 2));
    await tester.pumpAndSettle();
    expect(tab(), isNot(before));
    expect(shown(), frets(2)..sort(), reason: 'the tab follows Transpose');
  });

  testWidgets('a sheet without a melody has no tab', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w));
    await w.state(tester).model.open(id);
    w.state(tester).home.currentState!.open(Section.sheet);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('solo-tabs')), findsNothing);
  });

  test('the PDF has the solo tab under the chords', () async {
    final a = melodyAnalysis();
    final song = Simplifier.fromTimeline(a.chords, a.beats, downbeats: a.downbeats, title: 'Tab', tempo: 120);
    final sheet = computeSheet(song, const SheetOptions());
    final solos = soloTabs(a.melody, capo: 0, width: pdfTabWidth);
    expect(solos.single.lines.first, startsWith('e|-'));
    final bytes = await buildSheetPdf(sheet, song, fonts: PdfFonts(), solos: solos, compress: false);
    final raw = String.fromCharCodes(bytes);
    expect(raw, contains('(${solos.single.lines.first.replaceAll('|', '|')}'));
    expect(raw, contains('(E|-'));
    expect(raw, contains('Solo'));
    final none = String.fromCharCodes(await buildSheetPdf(sheet, song, fonts: PdfFonts(), compress: false));
    expect(none, isNot(contains('(e|-')));
  });

  test('tab staves stay together in the PDF', () {
    expect(tabStaves(['e|-1-|', 'B|---|', '', 'e|-2-|', 'B|---|', '']), [
      ['e|-1-|', 'B|---|'],
      ['e|-2-|', 'B|---|'],
    ]);
    expect(tabStaves(const []), isEmpty);
  });

  testWidgets('the exported .cho has the solo as a tab block', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    final m = w.state(tester).model;
    await m.open(id);
    final pdf = m.export([37, 80, 68, 70]);
    final cho = File(pdf.replaceAll(RegExp(r'\.pdf$'), '.cho')).readAsStringSync();
    expect(cho, contains('{start_of_tab: Solo}'));
    expect(cho, contains('e|-'));
    expect(cho, contains('B|-'));
    expect(cho, contains('{end_of_tab}'));
  });

  testWidgets('--song <id> opens a library song (with --page practice: Practice), at its saved loop', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) {
      id = addAudioSong(w, analysis: melodyAnalysis());
      w.library.writePractice(id, const PracticeState(loopStart: 8, loopEnd: 12));
    });
    w.state(tester).openWords(['--page', 'practice', '--song', id]);
    await tester.pumpAndSettle();
    expect(w.state(tester).home.currentState!.section, Section.practice);
    expect(find.byKey(const ValueKey('timeline-view')), findsOneWidget);
    expect(w.state(tester).model.practice!.position.value, 8, reason: 'starts at the loop’s A');
    // an unknown id does nothing
    w.state(tester).openWords(['--song', 'nope']);
    await tester.pumpAndSettle();
    expect(w.state(tester).model.currentId, id);
  });

  testWidgets('the solo lane follows Capo, Transpose and Easy: frets + capo give the recorded pitch + transpose', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final m = w.state(tester).model;
    final recorded = {for (final n in m.analysis!.melody!.notes) n.start: n.midi};
    for (final o in [const SheetOptions(capo: 2), const SheetOptions(transpose: 3), const SheetOptions(transpose: -2, capo: 1), const SheetOptions(easy: true, transpose: 1)]) {
      m.setOptions(o);
      await tester.pumpAndSettle();
      final p = m.practice!, capo = m.sheet!.capo;
      expect(p.tab, isNotEmpty, reason: '$o');
      for (final n in p.tab) {
        expect(standardGuitarTuning[n.string] + capo + n.fret, recorded[n.start]! + o.transpose, reason: '${o.transpose}/${o.capo}/${o.easy} at ${n.start}');
      }
    }
  });
}
