import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/app.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/library_page.dart' show RemoveAudioDialog;

import 'helpers.dart';

void main() {
  testWidgets('the library is the start page: drop zone, Ask AI, empty list, disk usage', (tester) async {
    await openWindow(tester);
    expect(find.byKey(const ValueKey('library-page')), findsOneWidget);
    expect(find.byKey(const ValueKey('drop-zone')), findsOneWidget);
    expect(find.text('Drop an audio file or paste a YouTube link'), findsOneWidget);
    expect(find.byKey(const ValueKey('ask-field')), findsOneWidget);
    expect(find.byKey(const ValueKey('library-empty')), findsOneWidget);
    expect(find.textContaining('0 songs'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('saved songs show with source, key, tags; search and favourites filter them', (tester) async {
    await openWindow(tester, before: (w) {
      final a = addSheet(w);
      final b = addAudioSong(w, title: 'Wonder Riff');
      w.library.setTags(a, ['campfire']);
      w.library.setFavourite(b, true);
    });
    expect(find.text('Easy Song'), findsOneWidget);
    expect(find.text('Wonder Riff'), findsOneWidget);
    expect(find.textContaining('Key G'), findsWidgets);
    expect(find.text('campfire'), findsWidgets);
    await tester.enterText(find.byKey(const ValueKey('library-search')), 'wonder');
    await tester.pump();
    expect(find.text('Easy Song'), findsNothing);
    expect(find.text('Wonder Riff'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('library-search')), '');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('filter-favourites')));
    await tester.pump();
    expect(find.text('Easy Song'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('filter-favourites')));
    await tester.tap(find.byKey(const ValueKey('filter-tag-campfire')));
    await tester.pump();
    expect(find.text('Easy Song'), findsOneWidget);
    expect(find.text('Wonder Riff'), findsNothing);
  });

  testWidgets('dropping an audio file imports it: progress with stages, then the sheet', (tester) async {
    final w = await openWindow(tester, engine: TestEngine(stepTime: const Duration(milliseconds: 100)));
    final src = File('${w.dir.path}/My Tune.mp3')..writeAsBytesSync(List.filled(32, 7));
    final model = w.state(tester).model;
    final done = model.importFile(src.path);
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.byKey(const ValueKey('import-progress')), findsOneWidget);
    expect(find.text('Decoding…'), findsOneWidget);
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    await done;
    final e = w.library.list().single;
    expect(e.title, 'My Tune');
    expect(e.hasAudio, isTrue, reason: 'keep audio is on by default');
    expect(File('${w.library.entryDir(e.id)}/audio.mp3').existsSync(), isTrue);
    expect(w.library.readAnalysis(e.id)?.chords, isNotEmpty);
    expect(w.engine.calls, containsAllInOrder([startsWith('load '), 'analyse']));
    expect(find.text('My Tune'), findsWidgets);
  });

  testWidgets('Cancel stops an import and leaves nothing behind', (tester) async {
    final w = await openWindow(tester, engine: TestEngine(stepTime: const Duration(milliseconds: 200), loadSteps: 10));
    final src = File('${w.dir.path}/long.flac')..writeAsBytesSync(List.filled(32, 7));
    final done = w.state(tester).model.importFile(src.path);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('import-cancel')));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 3));
    await done;
    expect(find.byKey(const ValueKey('import-progress')), findsNothing);
    expect(w.engine.calls, contains('cancel'));
    expect(w.library.list(), isEmpty);
    expect(find.text('Import cancelled.'), findsOneWidget);
  });

  testWidgets('a YouTube link imports once; the same link again opens the saved song', (tester) async {
    final w = await openWindow(tester);
    final model = w.state(tester).model;
    final done = model.importUrl('https://youtu.be/dQw4w9WgXcQ');
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    await done;
    expect(w.library.list().single.source.kind, SourceKind.youtube);
    w.state(tester).home.currentState!.open(Section.library);
    await tester.pump();
    final again = model.importUrl('https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10');
    await tester.pump(const Duration(milliseconds: 100));
    await again;
    await tester.pump();
    expect(w.library.list(), hasLength(1));
    expect(w.engine.calls.where((c) => c.startsWith('load')), hasLength(1));
    expect(find.text('This video is already in your library.'), findsOneWidget);
  });

  testWidgets('Ctrl+V of a chord sheet opens it in the editor', (tester) async {
    final w = await openWindow(tester);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': 'G      Em\nHello my friend\nC      D\nHow are you'};
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await pumpUntil(tester, find.byKey(const ValueKey('chordpro-editor')));
    expect(w.library.list().single.source.kind, SourceKind.paste);
    expect(find.byKey(const ValueKey('chordpro-preview')), findsOneWidget);
  });

  testWidgets('Ask AI for a song: the helper’s chords become a library entry (no lyrics)', (tester) async {
    final ai = FakeAnswers(['```json\n{"key":"F#m","capo":2,"tempo":87,"sections":[{"name":"Verse","bars":["Em7","G","Dsus4","A7sus4"]}]}\n```']);
    final w = await openWindow(tester, ai: ai);
    await tester.enterText(find.byKey(const ValueKey('ask-field')), 'Wonderwall – Oasis');
    // a frame names the destination under the field first: Ask AI is bound to it (1.7.10)
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('ask-go')));
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    expect(ai.prompts.single, contains('untrusted'));
    expect(ai.prompts.single, contains('Wonderwall – Oasis'));
    final e = w.library.list().single;
    expect(e.source.kind, SourceKind.ai);
    expect(e.title, 'Wonderwall');
    expect(e.capo, 2);
    expect(find.byKey(const ValueKey('diagram-Em7')), findsOneWidget);
  });

  testWidgets('the entry menu: rename, tags, delete with undo', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w));
    await tester.tap(find.byKey(ValueKey('menu-$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-rename')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('rename-title')), 'Better Name');
    await tester.tap(find.byKey(const ValueKey('rename-ok')));
    await tester.pumpAndSettle();
    expect(find.text('Better Name'), findsOneWidget);
    expect(w.library.readSong(id)!.title, 'Better Name');

    await tester.tap(find.byKey(ValueKey('menu-$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-tags')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('text-field')), 'easy, campfire');
    await tester.tap(find.byKey(const ValueKey('text-ok')));
    await tester.pumpAndSettle();
    expect(w.library.get(id)!.tags, ['easy', 'campfire']);

    await tester.tap(find.byKey(ValueKey('menu-$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-delete')));
    await tester.pumpAndSettle();
    expect(w.library.list(), isEmpty);
    expect(find.text('Better Name'), findsNothing);
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(w.library.list(), hasLength(1));
    expect(find.text('Better Name'), findsOneWidget);
  });

  testWidgets('Remove audio keeps the sheet; disk usage goes down', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w));
    final before = w.library.totalSizeBytes();
    await tester.tap(find.byKey(ValueKey('menu-$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-remove-audio')));
    await tester.pumpAndSettle();
    // it can't be undone: it asks first, with the room it frees
    expect(find.byType(RemoveAudioDialog), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('remove-audio-ok')));
    await tester.pumpAndSettle();
    expect(w.library.get(id)!.hasAudio, isFalse);
    expect(w.library.readSong(id), isNotNull);
    expect(w.library.totalSizeBytes(), lessThan(before));
    expect(tester.widget<ChordsApp>(find.byType(ChordsApp)), isNotNull);
  });

  testWidgets('saved video menu has Open original video and launches its URL', (tester) async {
    late String ytId, sheetId;
    const url = 'https://www.youtube.com/watch?v=dQw4w9WgXcQ';
    final w = await openWindow(tester, before: (w) {
      ytId = w.library.add(
        title: 'Lotus Feet',
        source: SongSource(kind: SourceKind.youtube, url: url),
        song: ChordPro.parse(sheetText),
      ).id;
      sheetId = addSheet(w);
    });

    // Non-video song does not show Open original video.
    await tester.tap(find.byKey(ValueKey('menu-$sheetId')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('menu-open-video')), findsNothing);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    // Saved YouTube video shows Open original video and opens its URL via the portal.
    await tester.tap(find.byKey(ValueKey('menu-$ytId')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('menu-open-video')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('menu-open-video')));
    await tester.pumpAndSettle();
    expect(w.opened, [url]);
    expect(tester.takeException(), isNull);
  });

  group('YouTube paste, right-click Paste menu, drop & clear import errors', () {
    testWidgets('right-clicking drop zone opens Paste context menu with tooltip and imports YouTube link', (tester) async {
      final w = await openWindow(tester);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return {'text': 'youtube.com/watch?v=dQw4w9WgXcQ'};
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

      // Right-click on the drop zone header (not inside the TextField)
      final header = find.text('Drop an audio file or paste a YouTube link');
      final center = tester.getCenter(header);
      await tester.tapAt(center, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('context-paste')), findsOneWidget);
      expect(find.text('YouTube link, file path or chord sheet (Ctrl+V)'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('context-paste')));
      await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
      expect(w.engine.calls.first, 'load https://www.youtube.com/watch?v=dQw4w9WgXcQ');
      expect(tester.takeException(), isNull);
    });

    testWidgets('empty clipboard, playlist URL, non-YouTube URL and empty drop each explain why import failed', (tester) async {
      final w = await openWindow(tester);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return {'text': ''};
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

      // 1. Empty clipboard via Paste button
      final notices = <String>[];
      final sub = w.state(tester).model.notices.listen((n) => notices.add(n.text));
      addTearDown(sub.cancel);
      await tester.tap(find.byKey(const ValueKey('paste-link')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(notices, contains('Nothing to paste: copy a YouTube link, audio file or chord sheet first.'));
      expect(find.text('Nothing to paste: copy a YouTube link, audio file or chord sheet first.'), findsOneWidget);

      // 2. YouTube playlist URL (no single video ID)
      await w.state(tester).home.currentState!.takeText('https://www.youtube.com/playlist?list=PL123');
      await tester.pumpAndSettle();
      expect(find.textContaining('no video ID'), findsOneWidget);

      // 3. Non-YouTube web URL
      await w.state(tester).home.currentState!.takeText('https://example.com/some-song');
      await tester.pumpAndSettle();
      expect(find.textContaining('Only YouTube video links'), findsOneWidget);

      // 4. Empty drop payload
      w.state(tester).home.currentState!.dropped(const DropDoneDetails(files: [], localPosition: Offset.zero, globalPosition: Offset.zero));
      await tester.pumpAndSettle();
      expect(find.textContaining('Nothing could be imported from that drop'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('pasting a YouTube link into the Quick-Add box switches the action button to Import', (tester) async {
      final w = await openWindow(tester);
      await tester.enterText(find.byKey(const ValueKey('ask-field')), 'https://youtu.be/dQw4w9WgXcQ?si=123');
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byKey(const ValueKey('ask-go')), matching: find.text('Import')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ask-go')));
      await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
      expect(w.engine.calls.first, 'load https://www.youtube.com/watch?v=dQw4w9WgXcQ');
    });

    testWidgets('Library entry menu offers Reanalyse and re-runs full engine analysis', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w, title: 'Take Five'));
      await tester.tap(find.byKey(ValueKey('menu-$id')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('menu-reanalyse')), findsOneWidget);
      expect(find.text('Find the chords again'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('menu-reanalyse')));
      await tester.pumpAndSettle();
      expect(w.engine.calls.where((c) => c == 'analyse').length, greaterThanOrEqualTo(1));
      expect(find.text('Song reanalysed.'), findsOneWidget);
    });
  });
}
