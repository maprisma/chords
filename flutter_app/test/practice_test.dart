import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/chord_diagram.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/practice_page.dart';

import 'helpers.dart';

/// Practice in the Big chord view (these tests are about it; the timeline has its own).
Future<void> openPractice(WidgetTester tester, ChordsTest w, String id) async {
  await w.state(tester).model.open(id);
  w.state(tester).home.currentState!.open(Section.practice);
  await tester.pumpAndSettle();
  w.state(tester).model.setPracticeView(PracticeView.big);
  await tester.pumpAndSettle();
}

ChordDiagram currentDiagram(WidgetTester tester) =>
    tester.widget<ChordDiagram>(find.descendant(of: find.byKey(const ValueKey('current-chord')), matching: find.byType(ChordDiagram)));

void main() {
  testWidgets('without audio a clock plays the chords: lane, big chord, next with countdown', (tester) async {
    late String id;
    // 120 BPM: a chord (one bar) every two seconds
    final w = await openWindow(tester, before: (w) => id = addSheet(w, text: '{title: Clock}\n{tempo: 120}\n[G]a [C]b [D]c [Em]d\n'));
    await openPractice(tester, w, id);
    expect(find.byKey(const ValueKey('chord-lane')), findsOneWidget);
    expect(find.byKey(const ValueKey('beat-dots')), findsOneWidget);
    expect(find.byKey(const ValueKey('strum-arrows')), findsOneWidget);
    expect(currentDiagram(tester).chord.toString(), 'G');
    expect(find.text('in 4 beats'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump(const Duration(milliseconds: 1100));
    expect(find.text('in 2 beats'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1000));
    await tester.pump(const Duration(milliseconds: 100));
    expect(currentDiagram(tester).chord.toString(), 'C');
    // the dots pop in after a change
    expect(currentDiagram(tester).pop, lessThan(1));
    await tester.pump(const Duration(milliseconds: 700));
    expect(currentDiagram(tester).pop, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    final p = w.state(tester).model.practice!;
    expect(p.playing, isFalse);
    await tester.pumpAndSettle();
  });

  testWidgets('← / → step chords; speed and the A–B loop are kept for the song', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w, text: '{title: Steps}\n{tempo: 120}\n[G]a [C]b [D]c [Em]d\n'));
    await openPractice(tester, w, id);
    final p = w.state(tester).model.practice!;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(p.position.value, 2.0);
    expect(currentDiagram(tester).chord.toString(), 'C');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(p.position.value, 2.0);

    await tester.tap(find.text('50 %'));
    await tester.pumpAndSettle();
    expect(p.speed, .5);
    expect(w.library.readPractice(id).speed, .5);

    // A at C, B at the end of D
    await tester.tap(find.byKey(const ValueKey('practice-loop')));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('practice-loop')));
    await tester.pumpAndSettle();
    expect((p.loopA, p.loopB), (2.0, 6.0));
    expect((w.library.readPractice(id).loopStart, w.library.readPractice(id).loopEnd), (2.0, 6.0));
    // playing at half speed past B goes back to A
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    for (var i = 0; i < 50; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(p.position.value, inInclusiveRange(2.0, 6.0));
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('practice-loop-clear')));
    await tester.pumpAndSettle();
    expect(p.loopA, isNull);
  });

  testWidgets('with audio the engine plays: load, speed, loop, seek, play; Back pauses', (tester) async {
    late String id;
    final w = await openWindow(tester, settings: {'default_speed': 75}, before: (w) => id = addAudioSong(w));
    await openPractice(tester, w, id);
    final p = w.state(tester).model.practice!;
    expect(p.hasAudio, isTrue);
    expect(p.speed, .75);
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(w.engine.calls, containsAllInOrder([startsWith('load '), 'speed 0.75', startsWith('loop'), startsWith('seek'), 'play']));
    await tester.pump(const Duration(seconds: 3));
    expect(p.position.value, greaterThan(2.0));
    expect(currentDiagram(tester).chord.toString(), 'Em');
    await tester.tap(find.byKey(const ValueKey('practice-back')));
    await tester.pumpAndSettle();
    expect(w.engine.playing, isFalse);
    expect(w.state(tester).home.currentState!.section, Section.sheet);
  });

  testWidgets('starting Play shows a loading bar and Starting… indicator until audio begins', (tester) async {
    late String id;
    final engine = TestEngine(loadSteps: 6, stepTime: const Duration(milliseconds: 80));
    final w = await openWindow(tester, engine: engine, before: (w) => id = addAudioSong(w));
    await openPractice(tester, w, id);
    expect(find.byKey(const ValueKey('practice-loading')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(w.state(tester).model.practice!.loading, isTrue);
    expect(find.byKey(const ValueKey('practice-loading')), findsOneWidget);
    expect(find.text('Starting…'), findsWidgets);
    await tester.pump(const Duration(milliseconds: 700));
    expect(w.state(tester).model.practice!.loading, isFalse);
    expect(w.state(tester).model.practice!.playing, isTrue);
    expect(find.byKey(const ValueKey('practice-loading')), findsNothing);
    expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('practice-play'))).tooltip, 'Pause (Space)');
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    await tester.pumpAndSettle();
  });

  testWidgets('reduced motion: no pop and no flash, the chord just changes', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w, text: '{title: Calm}\n{tempo: 120}\n[G]a [C]b\n'));
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();
    await openPractice(tester, w, id);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(currentDiagram(tester).chord.toString(), 'C');
    expect(currentDiagram(tester).pop, 1);
  });

  test('the countdown ring and lane repaint only when something moved', () {
    final ring = CountdownRingPainter(progress: .5, color: Colors.blue, track: Colors.grey);
    expect(ring.shouldRepaint(CountdownRingPainter(progress: .5, color: Colors.blue, track: Colors.grey)), isFalse);
    expect(ring.shouldRepaint(CountdownRingPainter(progress: .6, color: Colors.blue, track: Colors.grey)), isTrue);
  });
}
