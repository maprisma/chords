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
    expect(w.engine.calls, contains('capture_start 900 true'));
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('0:05 / 15:00'), findsOneWidget);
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
}
