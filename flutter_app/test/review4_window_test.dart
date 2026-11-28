// Regression tests for agy's window review round 4.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/home.dart';

import 'helpers.dart';

ChordsHomeState home(WidgetTester tester, ChordsTest w) => w.state(tester).home.currentState!;

void main() {
  testWidgets('2: the engine dies while Listen pauses the practice: no recording, one notice', (tester) async {
    late String id;
    final engine = TestEngine();
    final w = await openWindow(tester, engine: engine, before: (w) => id = addAudioSong(w));
    final m = w.state(tester).model;
    await m.open(id);
    home(tester, w).open(Section.practice);
    await tester.pumpAndSettle();
    final playing = m.practice!.play();
    await tester.pump(const Duration(seconds: 1));
    await playing;
    engine.dieOnPause = true;
    final listen = m.startListening();
    await tester.pump(const Duration(milliseconds: 200));
    await listen;
    await tester.pump(const Duration(milliseconds: 200));
    expect(engine.calls, isNot(contains(startsWith('capture_start'))));
    expect(m.busy, isFalse);
    expect(w.library.list().map((e) => e.id), [id], reason: 'the recording’s entry is gone');
    // one snack bar with it (a second notice would have replaced and re-shown it)
    expect(find.text('The audio engine stopped.'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 30));
  });

  group('3: --page practice with imports', () {
    testWidgets('two files: only the first is imported, and Practice opens for it', (tester) async {
      final w = await openWindow(tester);
      final a = File('${w.dir.path}/a.mp3')..writeAsBytesSync([1]);
      final b = File('${w.dir.path}/b.mp3')..writeAsBytesSync([1]);
      home(tester, w).openWords(['--page', 'practice', a.path, b.path]);
      await pumpUntil(tester, find.byKey(const ValueKey('practice-page')));
      expect(w.state(tester).model.current!.title, 'a');
      expect(w.library.list(), hasLength(1));
    });

    testWidgets('a second start while the first imports doesn’t clear the first one’s page', (tester) async {
      final w = await openWindow(tester, engine: TestEngine(stepTime: const Duration(milliseconds: 200)));
      final a = File('${w.dir.path}/a.mp3')..writeAsBytesSync([1]);
      final b = File('${w.dir.path}/b.mp3')..writeAsBytesSync([1]);
      home(tester, w).openWords(['--page', 'practice', a.path]);
      await tester.pump(const Duration(milliseconds: 100));
      home(tester, w).openWords([b.path]);
      await tester.pump(const Duration(milliseconds: 100));
      expect(home(tester, w).pendingPage, Section.practice);
      await pumpUntil(tester, find.byKey(const ValueKey('practice-page')));
      expect(w.state(tester).model.current!.title, 'a');
    });
  });
}
