// Regression tests for agy's window review round 2.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_chords/pdf_export.dart';
import 'package:desktop_drop/desktop_drop.dart';

import 'helpers.dart';

ChordsHomeState home(WidgetTester tester, ChordsTest w) => w.state(tester).home.currentState!;

Future<void> openPage(WidgetTester tester, ChordsTest w, String id, Section s) async {
  await w.state(tester).model.open(id);
  home(tester, w).open(s);
  await tester.pumpAndSettle();
}

void main() {
  group('1: a dirty editor', () {
    testWidgets('another song opened while editing: the draft goes to its own song', (tester) async {
      late String a, b;
      final w = await openWindow(tester, before: (w) {
        a = addSheet(w, text: '{title: Song A}\n[G]Original A\n');
        b = addSheet(w, text: '{title: Song B}\n[Am]Brand new B\n');
      });
      await openPage(tester, w, a, Section.sheet);
      await tester.tap(find.byKey(const ValueKey('sheet-edit')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('chordpro-editor')), '{title: Song A}\n[D]Edited draft of A\n');
      await w.state(tester).model.open(b);
      await tester.pumpAndSettle();
      expect(w.library.readSong(a)!.allChords.map((c) => '$c'), ['D']);
      expect(w.library.readSong(b)!.title, 'Song B');
      expect(w.library.readSong(b)!.allChords.map((c) => '$c'), ['Am']);
    });

    testWidgets('the window closing with a dirty editor: saved, no error', (tester) async {
      late String a;
      final w = await openWindow(tester, before: (w) => a = addSheet(w, text: '{title: Song A}\n[G]Original A\n'));
      await openPage(tester, w, a, Section.sheet);
      await tester.tap(find.byKey(const ValueKey('sheet-edit')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('chordpro-editor')), '{title: Song A}\n[E]Last words\n');
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(w.library.readSong(a)!.allChords.map((c) => '$c'), ['E']);
    });
  });

  testWidgets('2: a recording waiting for sound (no capture events for long) keeps going', (tester) async {
    final engine = TestEngine()..silentCapture = true;
    final w = await openWindow(tester, engine: engine);
    await tester.tap(find.byKey(const ValueKey('listen')));
    await tester.pump(const Duration(seconds: 20));
    final m = w.state(tester).model;
    expect(m.busy, isTrue);
    expect(m.job!.listening, isTrue);
    expect(engine.capturing, isTrue);
    await m.cancelImport();
    await tester.pumpAndSettle();
  });

  testWidgets('3: Stop before the recording has started does nothing; it works once started', (tester) async {
    final engine = TestEngine()..captureStartDelay = const Duration(milliseconds: 300);
    final w = await openWindow(tester, engine: engine);
    await tester.tap(find.byKey(const ValueKey('listen')));
    await tester.pump(const Duration(milliseconds: 50));
    final stop = tester.widget<FilledButton>(find.ancestor(of: find.text('Stop and find the chords'), matching: find.byWidgetPredicate((x) => x is FilledButton)));
    expect(stop.onPressed, isNull);
    final m = w.state(tester).model;
    await m.stopListening();
    expect(engine.calls, isNot(contains('capture_stop')));
    await tester.pump(const Duration(seconds: 4));
    expect((m.busy, engine.capturing), (true, true));
    final done = m.stopListening();
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    await done;
    expect(engine.capturing, isFalse);
  });

  group('4: half / double time everywhere', () {
    testWidgets('without audio the clock plays at the tempo shown, four beats a chord', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addSheet(w, text: '{title: Clock}\n{tempo: 120}\n[G]a [C]b\n'));
      await openPage(tester, w, id, Section.sheet);
      final m = w.state(tester).model;
      m.setTempoFactor(.5);
      home(tester, w).open(Section.practice);
      await tester.pumpAndSettle();
      final p = m.practice!;
      expect(p.timeline.first.duration, 4.0, reason: '4 beats at 60 BPM (2 s at 120)');
      expect(p.beatLength, 1.0);
      expect(find.textContaining('clock plays the chords at 60 BPM'), findsOneWidget);
      // the speed shows the tempo heard
      expect(find.text('100 % · 60 BPM'), findsOneWidget);
    });

    test('the PDF says the tempo shown', () {
      final song = ChordPro.parse('{title: T}\n{tempo: 120}\n[G]a');
      final sheet = computeSheet(song, const SheetOptions());
      expect(pdfFacts(sheet, song, tempo: 60), contains('60 BPM'));
      expect(pdfFacts(sheet, song), contains('120 BPM'));
    });
  });

  testWidgets('5: applied corrections keep the tempo alternatives', (tester) async {
    late String id;
    final w = await openWindow(tester, ai: FakeAnswers(['{"corrections":[{"start":2.0,"chord":"Am","reason":"fits"}]}']), before: (w) => id = addAudioSong(w));
    await openPage(tester, w, id, Section.sheet);
    final m = w.state(tester).model;
    final asked = m.askCheck();
    await tester.pump(const Duration(milliseconds: 100));
    await asked;
    m.applyCorrections();
    expect(w.library.readAnalysis(id)!.tempoAlternatives, [60.0, 240.0]);
    await tester.pumpAndSettle();
  });

  testWidgets('6: hidden while play() is answering: not left "playing"', (tester) async {
    late String id;
    final engine = TestEngine()
      ..playDelay = const Duration(milliseconds: 300)
      ..quietPause = true;
    final w = await openWindow(tester, engine: engine, before: (w) => id = addAudioSong(w));
    await openPage(tester, w, id, Section.practice);
    final p = w.state(tester).model.practice!;
    final playing = p.play();
    await tester.pump(const Duration(milliseconds: 200));
    await p.hold();
    await tester.pump(const Duration(seconds: 1));
    await playing;
    expect(p.playing, isFalse);
    expect(engine.playing, isFalse);
    await tester.pumpAndSettle();
  });

  group('7: edges', () {
    testWidgets('HTTPS:// in capitals is a link too', (tester) async {
      final w = await openWindow(tester);
      home(tester, w).dropped(DropDoneDetails(files: [DropItemFile('HTTPS://www.youtube.com/watch?v=dQw4w9WgXcQ')], localPosition: Offset.zero, globalPosition: Offset.zero));
      await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
      expect(w.engine.calls.first, 'load https://www.youtube.com/watch?v=dQw4w9WgXcQ');
    });

    testWidgets('a saved loop starting below 0 is dropped', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addSheet(w, text: '{title: L}\n{tempo: 120}\n[G]a [C]b [D]c\n'));
      await openPage(tester, w, id, Section.practice);
      final p = w.state(tester).model.practice!;
      p.loopA = -5;
      p.loopB = 2;
      p.retime(w.state(tester).model);
      expect(p.loopA, isNull);
    });
  });
}
