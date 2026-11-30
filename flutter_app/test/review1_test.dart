// Regression tests for agy's window review 1 (one group per finding) and the diagram's missing
// and bass-less voicings.
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

List<String> recordWindow(WidgetTester tester) {
  final calls = <String>[];
  const window = MethodChannel('maprisma-chords/window');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(window, (call) async {
    calls.add(call.method);
    return call.method == 'geometry' ? {'width': 1280, 'height': 860, 'free': true} : null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(window, null));
  return calls;
}

ChordsHomeState home(WidgetTester tester, ChordsTest w) => w.state(tester).home.currentState!;

Future<void> openSheet(WidgetTester tester, ChordsTest w, String id) async {
  await w.state(tester).model.open(id);
  home(tester, w).open(Section.sheet);
  await tester.pumpAndSettle();
}

Future<void> openPractice(WidgetTester tester, ChordsTest w, String id) async {
  await w.state(tester).model.open(id);
  home(tester, w).open(Section.practice);
  await tester.pumpAndSettle();
}

DropDoneDetails drop(List<String> paths) => DropDoneDetails(files: [for (final p in paths) DropItemFile(p)], localPosition: Offset.zero, globalPosition: Offset.zero);

void main() {
  testWidgets('1: Esc with the Ask AI menu open closes the menu and stays on the sheet', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w));
    await openSheet(tester, w, id);
    await tester.tap(find.byKey(const ValueKey('sheet-ai')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-tips')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-tips')), findsNothing);
    expect(find.byKey(const ValueKey('sheet-page')), findsOneWidget);
  });

  testWidgets('2: the close button asks Dart first (guard on), which closes after saving', (tester) async {
    final calls = recordWindow(tester);
    await openWindow(tester);
    expect(calls, contains('guard'));
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'maprisma-chords/window',
      const StandardMethodCodec().encodeMethodCall(const MethodCall('close-request')),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(calls, contains('close'));
  });

  testWidgets('3: a YouTube link dragged from a browser (in files) imports as a link', (tester) async {
    final w = await openWindow(tester);
    home(tester, w).dropped(drop(['https://www.youtube.com/watch?v=dQw4w9WgXcQ']));
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    expect(w.engine.calls.first, 'load https://www.youtube.com/watch?v=dQw4w9WgXcQ');
  });

  testWidgets('4: leaving a dirty editor by the sidebar saves without framework errors', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w));
    await openSheet(tester, w, id);
    await tester.tap(find.byKey(const ValueKey('sheet-edit')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('chordpro-editor')), '{title: Easy Song}\n[A]New [E]words\n');
    await tester.tap(find.byKey(const ValueKey('nav-library')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect([for (final c in w.library.readSong(id)!.distinctChords) '$c'], ['A', 'E']);
  });

  group('5: Play while loading', () {
    testWidgets('hiding before the audio is loaded: it doesn’t start afterwards', (tester) async {
      late String id;
      final w = await openWindow(tester, engine: TestEngine(stepTime: const Duration(milliseconds: 200)), before: (w) => id = addAudioSong(w));
      await openPractice(tester, w, id);
      await tester.tap(find.byKey(const ValueKey('practice-play')));
      await tester.pump(const Duration(milliseconds: 50));
      await w.state(tester).model.practice!.hold();
      await tester.pump(const Duration(seconds: 2));
      expect(w.engine.playing, isFalse);
      expect(w.engine.calls, isNot(contains('play')));
      expect(w.state(tester).model.practice!.playing, isFalse);
    });

    testWidgets('Space twice while loading: one load, and the second Space cancels', (tester) async {
      late String id;
      final w = await openWindow(tester, engine: TestEngine(stepTime: const Duration(milliseconds: 200)), before: (w) => id = addAudioSong(w));
      await openPractice(tester, w, id);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump(const Duration(seconds: 2));
      expect(w.engine.calls.where((c) => c.startsWith('load')), hasLength(1));
      expect(w.engine.playing, isFalse);
    });
  });

  group('6: Listen', () {
    testWidgets('the engine dying during Listen ends it (round 2: by the exit event, no respawn)', (tester) async {
      final engine = TestEngine();
      final w = await openWindow(tester, engine: engine);
      await tester.tap(find.byKey(const ValueKey('listen')));
      await tester.pump(const Duration(seconds: 1));
      engine.die();
      await tester.pump(const Duration(milliseconds: 100));
      final m = w.state(tester).model;
      expect(m.busy, isFalse);
      expect(w.library.list(), isEmpty);
      expect(engine.calls, isNot(contains('capture_cancel')), reason: 'a request would start a new engine');
      expect(find.text('The audio engine stopped.'), findsOneWidget);
      await tester.pumpAndSettle();
    });

    testWidgets('Cancel while the recording is starting stops it once it has started', (tester) async {
      final w = await openWindow(tester, engine: TestEngine()..captureStartDelay = const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const ValueKey('listen')));
      await tester.pump(const Duration(milliseconds: 50));
      await w.state(tester).model.cancelImport();
      await tester.pump(const Duration(seconds: 1));
      expect(w.engine.capturing, isFalse);
      expect(w.state(tester).model.busy, isFalse);
      await tester.pumpAndSettle();
    });

    testWidgets('Cancel twice: one cancel request, one notice', (tester) async {
      final w = await openWindow(tester, engine: TestEngine(stepTime: const Duration(milliseconds: 200), loadSteps: 10));
      final src = File('${w.dir.path}/x.mp3')..writeAsBytesSync([1, 2, 3]);
      final m = w.state(tester).model;
      final done = m.importFile(src.path);
      await tester.pump(const Duration(milliseconds: 100));
      final a = m.cancelImport(), b = m.cancelImport();
      await tester.pump(const Duration(seconds: 3));
      await Future.wait([a, b, done]);
      expect(w.engine.calls.where((c) => c == 'cancel'), hasLength(1));
      await tester.pumpAndSettle();
    });

    testWidgets('a link already in the library opens instead of recording again', (tester) async {
      final w = await openWindow(tester, before: (w) => w.library.add(title: 'Rec', source: SongSource(kind: SourceKind.capture, url: 'https://youtu.be/dQw4w9WgXcQ')));
      await w.state(tester).model.startListening(url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ');
      await tester.pumpAndSettle();
      expect(w.engine.calls, isNot(contains(startsWith('capture_start'))));
      expect(find.byKey(const ValueKey('sheet-page')), findsOneWidget);
    });
  });

  group('7: paste and drop edges', () {
    testWidgets('file://localhost/… imports the file', (tester) async {
      final w = await openWindow(tester);
      final src = File('${w.dir.path}/song.mp3')..writeAsBytesSync([1, 2, 3]);
      final done = home(tester, w).takeText('file://localhost${src.path}');
      await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
      await done;
      expect(w.engine.calls.first, startsWith('load '));
    });

    testWidgets('two file:// lines (a file manager’s copy): the first is imported, with a note', (tester) async {
      final w = await openWindow(tester);
      final a = File('${w.dir.path}/a.mp3')..writeAsBytesSync([1]);
      final b = File('${w.dir.path}/b.mp3')..writeAsBytesSync([1]);
      final done = home(tester, w).takeText('${Uri.file(a.path)}\n${Uri.file(b.path)}');
      await tester.pump();
      expect(find.text('One file at a time: the first one is imported.'), findsOneWidget);
      await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
      await done;
      expect(w.library.list().single.title, 'a');
    });

    testWidgets('dropping a .rhythm.json saves it off the UI isolate and opens Rhythm', (tester) async {
      final w = await openWindow(tester);
      final f = File('${w.dir.path}/groove.rhythm.json')
        ..writeAsStringSync(exportPresetJson(builtInRhythmPresets.first.copyWith(id: 'tmp_drop', name: 'Dropped Groove')));
      home(tester, w).dropped(drop([f.path]));
      await tester.runAsync(() async {
        for (var i = 0; i < 100 && !w.services.rhythms.list().any((p) => p.name == 'Dropped Groove'); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
      expect(w.services.rhythms.list().where((p) => p.name == 'Dropped Groove').single.source, RhythmSource.file);
      expect(home(tester, w).section, Section.rhythm);
      expect(w.library.list(), isEmpty); // not taken for an audio file
    });

    testWidgets('dropping [picture, song]: the refusal is the message that stays', (tester) async {
      final w = await openWindow(tester);
      home(tester, w).dropped(drop(['${w.dir.path}/readme.png', '${w.dir.path}/song.mp3']));
      await tester.pumpAndSettle();
      expect(find.text('readme.png is no audio file or chord sheet.'), findsOneWidget);
    });

    testWidgets('a huge text is refused before anything is written', (tester) async {
      final w = await openWindow(tester);
      await home(tester, w).takeText('[G]la ' * 200000);
      await tester.pumpAndSettle();
      expect(find.text('That text is too long for a chord sheet.'), findsOneWidget);
      expect(w.library.list(), isEmpty);
    });
  });

  testWidgets('8: Easy off goes back to the capo there was before', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w, text: '{title: Hard}\n{key: Bb}\n[Bb]One [Gm]two [Eb]three [F]four\n'));
    await openSheet(tester, w, id);
    final m = w.state(tester).model;
    expect(m.sheet!.capo, 0);
    await tester.tap(find.byKey(const ValueKey('sheet-easy')));
    await tester.pumpAndSettle();
    expect(m.sheet!.capo, greaterThan(0));
    await tester.tap(find.byKey(const ValueKey('sheet-easy')));
    await tester.pumpAndSettle();
    expect(m.sheet!.capo, 0);
    expect(m.sheet!.played.allChords.first.toString(), 'Bb');
  });

  test('9: an exported .cho (capo and shapes) read back sounds in the same key', () {
    final hard = ChordPro.parse('{title: Hard}\n{key: Bb}\n[Bb]One [Gm]two [Eb]three [F]four\n');
    final easy = computeSheet(hard, const SheetOptions(easy: true));
    final again = ChordPro.parse(ChordPro.write(easy.played));
    final shown = computeSheet(again, const SheetOptions());
    expect('${shown.soundingKey}', 'Bb');
    expect(shown.capo, easy.capo);
    expect([for (final c in shown.played.allChords) '$c'], [for (final c in easy.played.allChords) '$c']);
  });

  testWidgets('10: deleting the last song of the tag filter shows the others again', (tester) async {
    late String a;
    final w = await openWindow(tester, before: (w) {
      a = addSheet(w);
      addSheet(w, text: '{title: Other}\n[C]x');
      w.library.setTags(a, ['campfire']);
    });
    final m = w.state(tester).model;
    m.setFilter(tag: 'campfire');
    await tester.pump();
    m.delete(a);
    await tester.pumpAndSettle();
    expect(m.tag, isNull);
    expect(find.text('Other'), findsOneWidget);
  });

  testWidgets('11: Remove audio and applied corrections reach an open practice', (tester) async {
    late String id;
    final w = await openWindow(tester, ai: FakeAnswers(['{"corrections":[{"start":2.0,"chord":"Am","reason":"fits"}]}']), before: (w) => id = addAudioSong(w));
    await openPractice(tester, w, id);
    final m = w.state(tester).model;
    final p = m.practice!;
    expect(p.hasAudio, isTrue);
    final asked = m.askCheck();
    await tester.pump(const Duration(milliseconds: 100));
    await asked;
    m.applyCorrections();
    expect(p.timeline[1].chord.toString(), 'Am');
    m.removeAudio(id);
    expect(p.hasAudio, isFalse);
    await tester.pumpAndSettle();
  });

  testWidgets('12: a saved A–B loop past the end of a shorter song is dropped', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) {
      id = addSheet(w, text: '{title: Short}\n{tempo: 120}\n[G]a [C]b\n');
      w.library.writePractice(id, const PracticeState(loopStart: 6, loopEnd: 8));
    });
    await openPractice(tester, w, id);
    final p = w.state(tester).model.practice!;
    expect(p.duration, 4.0);
    expect(p.loopA, isNull);
    expect(w.library.readPractice(id).loopStart, isNull);
  });

  testWidgets('13: a recording in progress is not in the list; its entry gone at Stop is a notice', (tester) async {
    final w = await openWindow(tester);
    final m = w.state(tester).model;
    await tester.tap(find.byKey(const ValueKey('listen')));
    await tester.pump(const Duration(seconds: 3));
    m.setQuery('');
    expect(m.entries, isEmpty);
    // the folder disappears behind the window's back
    final id = m.job!.entryId!;
    w.library.delete(id);
    await m.stopListening();
    await tester.pumpAndSettle();
    // a notice (the engine can't save into the gone folder, or the entry is gone), no crash
    expect(find.byType(SnackBar), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(m.busy, isFalse);
  });

  test('14: the mic button’s texts are in every catalog', () {
    for (final code in languageNames.keys.where((c) => c != 'en')) {
      for (final k in ['Dictate', 'Stop and insert', 'Listening…', 'Dictation is not available: {0}']) {
        expect(catalogFor(code), contains(k), reason: '$code $k');
      }
    }
  });

  testWidgets('15: Sheet and Practice at 1000×680 with 1.5× text: no overflow', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    late String id;
    final w = await openWindow(tester, size: const Size(1000, 680), before: (w) => id = addSheet(w));
    await openSheet(tester, w, id);
    expect(tester.takeException(), isNull);
    home(tester, w).open(Section.practice);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('17: a speed change answered after the practice is gone throws nothing', (tester) async {
    late String id;
    final w = await openWindow(tester, engine: TestEngine()..rpcDelay = const Duration(milliseconds: 500), before: (w) => id = addAudioSong(w));
    await openPractice(tester, w, id);
    final m = w.state(tester).model;
    final playing = m.practice!.play();
    await tester.pump(const Duration(seconds: 2));
    await playing;
    final change = m.practice!.setSpeed(.5);
    m.closeSong();
    await tester.pump(const Duration(seconds: 1));
    await change;
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
  });

  testWidgets('18: --page sheet without a song stays on the library', (tester) async {
    final w = await openWindow(tester);
    home(tester, w).openWords(['--page', 'sheet']);
    await tester.pumpAndSettle();
    expect(home(tester, w).section, Section.library);
    home(tester, w).openWords(['--page', 'practice']);
    await tester.pumpAndSettle();
    expect(home(tester, w).section, Section.library);
  });

  testWidgets('18b: --page practice with a file: Practice once the import has opened the song', (tester) async {
    final w = await openWindow(tester);
    final src = File('${w.dir.path}/song.mp3')..writeAsBytesSync([1, 2, 3]);
    home(tester, w).openWords(['--page', 'practice', src.path]);
    await pumpUntil(tester, find.byKey(const ValueKey('practice-page')));
    expect(home(tester, w).section, Section.practice);
  });

  testWidgets('20b: Listen instead while an import runs opens no browser', (tester) async {
    final w = await openWindow(tester, engine: TestEngine(stepTime: const Duration(milliseconds: 200), loadSteps: 10));
    final src = File('${w.dir.path}/x.mp3')..writeAsBytesSync([1, 2, 3]);
    final m = w.state(tester).model;
    final done = m.importFile(src.path);
    await tester.pump(const Duration(milliseconds: 50));
    await m.listenInstead('https://youtu.be/dQw4w9WgXcQ');
    expect(w.opened, isEmpty);
    await m.cancelImport();
    await tester.pump(const Duration(seconds: 3));
    await done;
    await tester.pumpAndSettle();
  });
}
