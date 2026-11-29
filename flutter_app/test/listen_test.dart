import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';

import 'helpers.dart';

void main() {
  testWidgets('Listen records the desktop: level meter and time, Stop imports like any song', (tester) async {
    final w = await openWindow(tester);
    await tester.tap(find.byKey(const ValueKey('listen')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byKey(const ValueKey('recording')), findsOneWidget);
    expect(find.text('Start the song in your browser now.'), findsOneWidget);
    expect(w.engine.calls, contains('capture_start 1800 true'));
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('0:05 / 30:00'), findsOneWidget);
    // the fake's levels cycle; the next one is loud (the meter eases to it)
    await tester.pump(const Duration(milliseconds: 210));
    await tester.pump(const Duration(milliseconds: 100));
    final meter = tester.widget<LinearProgressIndicator>(find.byKey(const ValueKey('recording-level')));
    expect(meter.value, greaterThan(0));
    await tester.tap(find.byKey(const ValueKey('recording-stop')));
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    final e = w.library.list().single;
    expect(e.source.kind, SourceKind.capture);
    expect(e.hasAudio, isTrue);
    expect(w.engine.calls, containsAllInOrder(['capture_stop', 'analyse']));
  });

  testWidgets('the engine ends a capture by itself (silence after the song): it is imported', (tester) async {
    final w = await openWindow(tester);
    await tester.tap(find.byKey(const ValueKey('listen')));
    await tester.pump(const Duration(seconds: 4));
    w.engine.endCapture();
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    expect(w.library.list().single.source.kind, SourceKind.capture);
  });

  testWidgets('Cancel throws the recording away', (tester) async {
    final w = await openWindow(tester);
    await tester.tap(find.byKey(const ValueKey('listen')));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey('recording-cancel')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(w.engine.calls, contains('capture_cancel'));
    expect(find.byKey(const ValueKey('recording')), findsNothing);
    expect(w.library.list(), isEmpty);
    await tester.pumpAndSettle();
  });

  testWidgets('a YouTube video that can’t be downloaded: the message and “Listen instead”', (tester) async {
    final w = await openWindow(tester, engine: TestEngine(failLoad: 'youtube_unavailable'));
    final done = w.state(tester).model.importUrl('https://www.youtube.com/watch?v=dQw4w9WgXcQ');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 500));
    await done;
    expect(find.text('Listen instead'), findsOneWidget);
    expect(w.library.list(), isEmpty);
    await tester.tap(find.text('Listen instead'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(w.opened, ['https://www.youtube.com/watch?v=dQw4w9WgXcQ']);
    expect(find.byKey(const ValueKey('recording')), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.tap(find.byKey(const ValueKey('recording-stop')));
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    final e = w.library.list().single;
    expect((e.source.kind, e.source.url), (SourceKind.capture, 'https://www.youtube.com/watch?v=dQw4w9WgXcQ'));
    // the same link again opens the recording instead of downloading
    expect(w.library.findByYouTubeUrl('https://youtu.be/dQw4w9WgXcQ')?.id, e.id);
  });

  testWidgets('too short a recording is not kept', (tester) async {
    final w = await openWindow(tester);
    await tester.tap(find.byKey(const ValueKey('listen')));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.byKey(const ValueKey('recording-stop')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(w.library.list(), isEmpty);
    expect(find.textContaining('Hardly anything'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('Settings › Maximum import length defaults to 30 min and updates Listen limit', (tester) async {
    final w = await openWindow(tester);
    expect(w.state(tester).model.maxImportMinutes, 30);
    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();
    final tile = find.byKey(const ValueKey('settings-max-import'));
    await tester.scrollUntilVisible(tile, 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
    expect(tile, findsOneWidget);
    await tester.tap(find.descendant(of: tile, matching: find.byType(DropdownButton<int>)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('60 min').last);
    await tester.pumpAndSettle();
    expect(w.services.settings.read()['max_import_minutes'], 60);
    expect(w.state(tester).model.maxImportMinutes, 60);

    await tester.tap(find.byKey(const ValueKey('nav-library')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('listen')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(w.engine.calls, contains('capture_start 3600 true'));
    await tester.tap(find.byKey(const ValueKey('recording-cancel')));
    await tester.pumpAndSettle();
  });
}
