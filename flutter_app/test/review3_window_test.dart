// Regression tests for agy's window review round 3.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';

import 'helpers.dart';

ChordsHomeState home(WidgetTester tester, ChordsTest w) => w.state(tester).home.currentState!;

Future<void> openPage(WidgetTester tester, ChordsTest w, String id, Section s) async {
  await w.state(tester).model.open(id);
  home(tester, w).open(s);
  await tester.pumpAndSettle();
}

List<String> chordsOf(ChordsTest w, String id) => [for (final c in w.library.readSong(id)!.allChords) '$c'];

void main() {
  group('1: pasting a sheet while the sheet page is open', () {
    testWidgets('the editor opens with the new song and Done saves it', (tester) async {
      late String a;
      final w = await openWindow(tester, before: (w) => a = addSheet(w, text: '{title: Song A}\n[G]Original A\n'));
      await openPage(tester, w, a, Section.sheet);
      await w.state(tester).model.importText('{title: Song B}\n[Am]Brand new B\n');
      await tester.pumpAndSettle();
      final b = w.state(tester).model.currentId!;
      final editor = find.byKey(const ValueKey('chordpro-editor'));
      expect(tester.widget<TextField>(editor).controller!.text, contains('Brand new B'));
      await tester.enterText(editor, '{title: Song B}\n[F]Edited B\n');
      await tester.tap(find.byKey(const ValueKey('sheet-edit')));
      await tester.pumpAndSettle();
      expect(chordsOf(w, b), ['F']);
      expect(chordsOf(w, a), ['G']);
    });

    testWidgets('editing A, then pasting B: A keeps its draft, B gets its own edits', (tester) async {
      late String a;
      final w = await openWindow(tester, before: (w) => a = addSheet(w, text: '{title: Song A}\n[G]Original A\n'));
      await openPage(tester, w, a, Section.sheet);
      await tester.tap(find.byKey(const ValueKey('sheet-edit')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('chordpro-editor')), '{title: Song A}\n[D]Edited A\n');
      await w.state(tester).model.importText('{title: Song B}\n[Am]Brand new B\n');
      await tester.pumpAndSettle();
      final b = w.state(tester).model.currentId!;
      await tester.enterText(find.byKey(const ValueKey('chordpro-editor')), '{title: Song B}\n[F]Intended for B\n');
      await tester.tap(find.byKey(const ValueKey('nav-library')));
      await tester.pumpAndSettle();
      expect(chordsOf(w, a), ['D']);
      expect(w.library.readSong(a)!.title, 'Song A');
      expect(chordsOf(w, b), ['F']);
    });
  });

  testWidgets('2: Cancel while the practice pauses for Listen: no recording is started', (tester) async {
    late String id;
    final engine = TestEngine()..pauseDelay = const Duration(milliseconds: 300);
    final w = await openWindow(tester, engine: engine, before: (w) => id = addAudioSong(w));
    await openPage(tester, w, id, Section.practice);
    final m = w.state(tester).model;
    final playing = m.practice!.play();
    await tester.pump(const Duration(seconds: 1));
    await playing;
    final listen = m.startListening();
    await tester.pump(const Duration(milliseconds: 50));
    await m.cancelImport();
    await tester.pump(const Duration(seconds: 1));
    await listen;
    expect(engine.calls, isNot(contains(startsWith('capture_start'))));
    expect(m.busy, isFalse);
    await tester.pumpAndSettle();
  });

  testWidgets('3: the close button while editing saves the draft first', (tester) async {
    const window = MethodChannel('maprisma-chords/window');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(window, (_) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(window, null));
    late String a;
    final w = await openWindow(tester, before: (w) => a = addSheet(w, text: '{title: Song A}\n[G]Original A\n'));
    await openPage(tester, w, a, Section.sheet);
    await tester.tap(find.byKey(const ValueKey('sheet-edit')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('chordpro-editor')), '{title: Song A}\n[C]Closing words\n');
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'maprisma-chords/window',
      const StandardMethodCodec().encodeMethodCall(const MethodCall('close-request')),
      (_) {},
    );
    // no further frame: the window may be gone now
    expect(chordsOf(w, a), ['C']);
  });

  testWidgets('4: main chords only cleans a detected sheet that has no beats (tempo only)', (tester) async {
    late String id;
    final a = AnalysisResult(
      key: DetectedKey(key: MusicalKey.parse('G'), confidence: .9),
      tempoBpm: 180,
      chords: [
        for (var i = 0; i < 12; i++) TimedChord(start: i * 4 / 3, end: (i + 1) * 4 / 3, chord: Chord.parse(const ['G', 'G', 'C', 'C', 'D', 'D'][i % 6])),
        TimedChord(start: 16, end: 16.5, chord: Chord.parse('Bm')),
        TimedChord(start: 16.5, end: 40, chord: Chord.parse('G')),
      ],
    );
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: a));
    await openPage(tester, w, id, Section.sheet);
    expect(find.byKey(const ValueKey('diagram-Bm')), findsNothing);
    expect(find.byKey(const ValueKey('diagram-G')), findsOneWidget);
  });

  group('5: --page and imports', () {
    testWidgets('--page practice alone (no song) leaves nothing that a later paste picks up', (tester) async {
      final w = await openWindow(tester);
      home(tester, w).openWords(['--page', 'practice']);
      await tester.pumpAndSettle();
      await w.state(tester).model.importText('{title: P}\n[G]a [C]b\n');
      await tester.pumpAndSettle();
      expect(home(tester, w).section, Section.sheet);
      expect(find.byKey(const ValueKey('chordpro-editor')), findsOneWidget);
    });

    testWidgets('a failed import with --page practice leaves no page waiting', (tester) async {
      final w = await openWindow(tester, engine: TestEngine(failLoad: 'unsupported_format'));
      final src = File('${w.dir.path}/bad.mp3')..writeAsBytesSync([1]);
      home(tester, w).openWords(['--page', 'practice', src.path]);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(home(tester, w).pendingPage, isNull);
    });

    testWidgets('a second start with --page practice and a file, while A is open: Practice for the new song', (tester) async {
      late String a;
      final w = await openWindow(tester, before: (w) => a = addSheet(w));
      await openPage(tester, w, a, Section.sheet);
      final src = File('${w.dir.path}/b.mp3')..writeAsBytesSync([1]);
      home(tester, w).openWords(['--page', 'practice', src.path]);
      await tester.pump();
      expect(home(tester, w).section, Section.sheet, reason: 'not Practice for A');
      await pumpUntil(tester, find.byKey(const ValueKey('practice-page')));
      expect(w.state(tester).model.current!.title, 'b');
    });
  });

  testWidgets('7b: Practice fits a low window (800×560 at 1.5× text, 600×500)', (tester) async {
    for (final (size, scale) in [(const Size(800, 560), 1.5), (const Size(600, 500), 1.0)]) {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      late String id;
      final w = await openWindow(tester, size: size, before: (w) => id = addSheet(w));
      await openPage(tester, w, id, Section.practice);
      expect(tester.takeException(), isNull, reason: '$size × $scale');
    }
    tester.platformDispatcher.clearTextScaleFactorTestValue();
  });
}
