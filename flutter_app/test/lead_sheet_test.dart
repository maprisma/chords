// Lead sheet bars, main chords only, larger diagrams, the sidebar's collapse label.
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/pdf_export.dart';
import 'package:maprisma_chords/sheet_page.dart';

import 'helpers.dart';

/// 24 bars of G G C C D D … at 120 BPM, with stray one-beat Bm and half-bar Am7.
AnalysisResult strays() {
  const names = ['G', 'G', 'C', 'C', 'D', 'D', 'Em', 'Em'];
  final chords = <TimedChord>[];
  for (var i = 0; i < 24; i++) {
    final c = names[i % 8];
    if (i == 5) {
      chords.add(TimedChord(start: i * 2.0, end: i * 2.0 + .5, chord: Chord.parse('Bm')));
      chords.add(TimedChord(start: i * 2.0 + .5, end: i * 2.0 + 2, chord: Chord.parse(c)));
    } else if (i == 10) {
      chords.add(TimedChord(start: i * 2.0, end: i * 2.0 + 1, chord: Chord.parse('Am7')));
      chords.add(TimedChord(start: i * 2.0 + 1, end: i * 2.0 + 2, chord: Chord.parse(c)));
    } else {
      chords.add(TimedChord(start: i * 2.0, end: i * 2.0 + 2, chord: Chord.parse(c)));
    }
  }
  return AnalysisResult(
    key: DetectedKey(key: MusicalKey.parse('G'), confidence: .9),
    tempoBpm: 120,
    beats: [for (var i = 0; i < 96; i++) i * .5],
    downbeats: [for (var i = 0; i < 24; i++) i * 2.0],
    chords: chords,
  );
}

Future<void> openSheet(WidgetTester tester, ChordsTest w, String id) async {
  await w.state(tester).model.open(id);
  w.state(tester).home.currentState!.open(Section.sheet);
  await tester.pumpAndSettle();
}

void main() {
  test('blocks: a grid section is one bar per line; elsewhere 3+ chords are a bar each', () {
    final grid = Simplifier.fromTimeline(strays().chords, strays().beats, downbeats: strays().downbeats).sections.single;
    final blocks = sheetBlocks(grid);
    expect(blocks.single, isA<List<List<Chord>>>());
    expect((blocks.single as List).length, 24);
    final mixed = ChordPro.parse('[G] [D] [Em] [C]\n[G]Words [C]here\n[A] [E]').sections.single;
    final b = sheetBlocks(mixed);
    expect(b.length, 3);
    expect((b[0] as List).length, 4, reason: 'four chords, four bars');
    expect(b[1], isA<SongLine>());
    expect((b[2] as List).single.length, 2, reason: 'two chords, one bar');
    expect([barsPerRow(400), barsPerRow(900)], [2, 4]);
  });

  test('PDF rows: four bars a row with bar lines', () {
    final bars = [for (final c in ['A', 'A', 'F#m', 'F#m', 'D', 'E']) [Chord.parse(c)]];
    final rows = leadSheetRows(bars, (c) => '$c');
    expect(rows, hasLength(2));
    expect(rows.first, startsWith('| A '));
    expect('|'.allMatches(rows.first).length, 5);
    expect(rows.last.trim(), endsWith('|'));
  });

  testWidgets('the sheet of a detection is a lead sheet: four bars a row', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w));
    await openSheet(tester, w, id);
    expect(find.byKey(const ValueKey('lead-sheet')), findsOneWidget);
    // 16 bars: bar 0 and bar 3 share a row, bar 4 starts the next
    final y0 = tester.getTopLeft(find.byKey(const ValueKey('bar-0'))).dy;
    expect(tester.getTopLeft(find.byKey(const ValueKey('bar-3'))).dy, y0);
    expect(tester.getTopLeft(find.byKey(const ValueKey('bar-4'))).dy, greaterThan(y0));
  });

  testWidgets('main chords only: on for a detected song, stray chords gone; off brings them back; kept', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: strays()));
    await openSheet(tester, w, id);
    final m = w.state(tester).model;
    expect(m.mainChordsOnly, isTrue);
    for (final c in ['G', 'C', 'D', 'Em']) {
      expect(find.byKey(ValueKey('diagram-$c')), findsOneWidget, reason: c);
    }
    expect(find.byKey(const ValueKey('diagram-Bm')), findsNothing);
    expect(find.byKey(const ValueKey('diagram-Am7')), findsNothing);
    // the practice lane follows
    w.state(tester).home.currentState!.open(Section.practice);
    await tester.pumpAndSettle();
    expect(m.practice!.timeline.map((t) => '${t.chord}').toSet(), {'G', 'C', 'D', 'Em'});
    w.state(tester).home.currentState!.open(Section.sheet);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sheet-main-chords')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('diagram-Am7')), findsOneWidget);
    expect(w.library.readPractice(id).mainChords, isFalse);
    expect(m.practice!.timeline.map((t) => '${t.chord}'), contains('Am7'));
  });

  testWidgets('main chords only leaves an edited sheet as it is, and pasted songs have no toggle', (tester) async {
    late String id, pasted;
    final w = await openWindow(tester, before: (w) {
      id = addAudioSong(w, analysis: strays());
      w.library.writeSong(id, ChordPro.parse('{title: Mine}\n[G] [Bm] [C]\n'));
      pasted = addSheet(w);
    });
    await openSheet(tester, w, id);
    expect(find.byKey(const ValueKey('diagram-Bm')), findsOneWidget, reason: 'the edited sheet stays');
    await openSheet(tester, w, pasted);
    expect(find.byKey(const ValueKey('sheet-main-chords')), findsNothing);
  });

  testWidgets('the diagram row draws beginner-sized diagrams (about 1.6× the old 72 px)', (tester) async {
    late String id;
    final w = await openWindow(tester, size: const Size(1180, 760), before: (w) => id = addSheet(w));
    await openSheet(tester, w, id);
    final d = tester.widget<SizedBox>(find.descendant(of: find.byKey(const ValueKey('diagram-G')), matching: find.byType(SizedBox)).first);
    expect(d.width, greaterThanOrEqualTo(110));
    expect([diagramWidth(300), diagramWidth(2000)], [96, 140]);
  });

  testWidgets('the sidebar’s collapse label fits at 1180 px in every language', (tester) async {
    for (final code in languageNames.keys) {
      await openWindow(tester, size: const Size(1180, 760), settings: {'language': code});
      final label = find.descendant(of: find.byKey(const ValueKey('sidebar-toggle')), matching: find.byType(RichText)).first;
      final p = tester.renderObject<RenderParagraph>(label);
      expect(p.didExceedMaxLines, isFalse, reason: '$code: ${tr('Collapse')}');
    }
  });
}
