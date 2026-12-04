// The review fixes and features ported back from Chords (omarchy-chords, docs/review): the Ask AI
// rule and its token hint, the file chooser, kept imports, the Practice keys, speed, count-in and
// loop drags, the sidebar's keys, contrast, and the settings store (docs/port/flutter.md).
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/appearance.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/help_page.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/library_page.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_chords/pdf_export.dart';
import 'package:maprisma_chords/practice_page.dart';
import 'package:maprisma_chords/settings_store.dart';
import 'package:maprisma_chords/theme.dart';

import 'helpers.dart';

const _tipsAnswer = '{"strumming":"D DU UDU","transitions":[],"note":"Keep it loose."}';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
  }
}

void main() {
  group('Ask AI: on, off or automatic', () {
    testWidgets('automatic with a ready helper: on; the Ask AI page shows the token hint', (tester) async {
      final w = await openWindow(tester);
      final m = w.state(tester).model;
      await _settle(tester);
      expect(m.aiAuto, isTrue);
      expect(m.aiEnabled, isTrue);
      await tester.tap(find.byKey(const ValueKey('nav-askAi')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ask-ai-token-hint')), findsOneWidget);
      expect(find.text('Uses the tokens of Fake Helper'), findsOneWidget);
      // closed: for this run only
      await tester.tap(find.byKey(const ValueKey('ask-ai-token-hint-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ask-ai-token-hint')), findsNothing);
      expect(w.services.settings.read()['ai_token_hint'], isTrue);
    });

    testWidgets("Don't show again switches the hint off; Settings › AI › Token hint brings it back", (tester) async {
      final w = await openWindow(tester);
      final m = w.state(tester).model;
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('nav-askAi')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ask-ai-token-hint-never')));
      await tester.pumpAndSettle();
      expect(w.services.settings.read()['ai_token_hint'], isFalse);
      expect(find.byKey(const ValueKey('ask-ai-token-hint')), findsNothing);
      w.state(tester).setSetting('ai_token_hint', true);
      await tester.pumpAndSettle();
      expect(m.showTokenHint, isTrue);
      expect(find.byKey(const ValueKey('ask-ai-token-hint')), findsOneWidget);
    });

    testWidgets('llama-server: the hint states the cost only, the destination names its address', (tester) async {
      final ai = FakeAnswers(const [], helpers: [
        {'id': 'llama:gemma', 'name': 'llama.cpp · gemma', 'signed_in': true, 'installed': true, 'local': true},
      ]);
      await openWindow(tester, ai: ai);
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('nav-askAi')));
      await tester.pumpAndSettle();
      expect(find.text('No API tokens with llama.cpp · gemma'), findsOneWidget);
      expect(find.text('llama.cpp and LM Studio use no API tokens of an online service.'), findsOneWidget);
      expect(find.text('Your question goes to llama.cpp · gemma at 127.0.0.1:8080.'), findsOneWidget);
      expect(find.textContaining('Runs on this PC'), findsNothing);
      expect(find.textContaining('never leaves'), findsNothing);
    });

    testWidgets('automatic without a helper: off, nothing can be sent, and the page says why', (tester) async {
      late String id;
      final ai = FakeAnswers(const [_tipsAnswer], ready: false);
      final w = await openWindow(tester, ai: ai, before: (w) => id = addSheet(w));
      final m = w.state(tester).model;
      await _settle(tester);
      expect(m.aiEnabled, isFalse);
      await m.open(id);
      await m.askTips();
      expect(ai.prompts, isEmpty);
      await tester.tap(find.byKey(const ValueKey('nav-askAi')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ask-ai-off')), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('ask-ai-send'))).onPressed, isNull);
      expect(tester.widget<TextField>(find.byKey(const ValueKey('ask-ai-field'))).enabled, isFalse);
    });

    testWidgets('switched off with a ready helper: Sheet, Library and the model send nothing', (tester) async {
      late String id;
      final ai = FakeAnswers(const [_tipsAnswer]);
      final w = await openWindow(tester, ai: ai, settings: {'ai_enabled': false}, before: (w) => id = addSheet(w));
      final m = w.state(tester).model;
      await _settle(tester);
      expect(m.aiEnabled, isFalse);
      // the library's button imports links only; its field says so
      expect(find.text('Paste a YouTube link…'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('ask-field')), 'Wonderwall – Oasis');
      await tester.tap(find.byKey(const ValueKey('ask-go')));
      await _settle(tester);
      await m.open(id);
      await m.askTips();
      await m.askGuitarCoach('How do I strum?');
      expect(ai.prompts, isEmpty);
      w.state(tester).home.currentState!.open(Section.sheet);
      await tester.pumpAndSettle();
      expect(tester.widget<OutlinedButton>(find.byKey(const ValueKey('sheet-ai'))).onPressed, isNull);
    });

    testWidgets('Settings › AI: the switch saves the user’s choice; automatic until then', (tester) async {
      final w = await openWindow(tester);
      await _settle(tester);
      w.state(tester).home.currentState!.open(Section.settings);
      await tester.pumpAndSettle();
      final scroll = find.byType(Scrollable).last;
      await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-enabled')), 250, scrollable: scroll);
      expect(w.services.settings.read()['ai_enabled'], isNull);
      final toggle = find.descendant(of: find.byKey(const ValueKey('settings-ai-enabled')), matching: find.byType(Switch));
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(w.services.settings.read()['ai_enabled'], isFalse);
      expect(w.state(tester).model.aiEnabled, isFalse);
      await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-token-hint')), 250, scrollable: scroll);
      expect(find.byKey(const ValueKey('settings-ai-token-hint')), findsOneWidget);
    });

    testWidgets('Enter in the quick-add field only searches the library; Ask AI needs the button', (tester) async {
      final ai = FakeAnswers(const []);
      final w = await openWindow(tester, ai: ai, before: (w) => addSheet(w));
      await _settle(tester);
      await tester.enterText(find.byKey(const ValueKey('ask-field')), 'Easy Song');
      await tester.pump();
      // what the button costs, right under the field
      expect(find.byKey(const ValueKey('ask-field-hint')), findsOneWidget);
      expect(find.textContaining('uses its tokens'), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _settle(tester);
      expect(ai.prompts, isEmpty);
      expect(w.state(tester).model.query, 'Easy Song');
      expect(w.state(tester).model.entries, hasLength(1));
    });

    testWidgets('an answer for the song before is dropped when another song opens', (tester) async {
      late String a, b;
      final ai = FakeAnswers(const [_tipsAnswer], delay: const Duration(milliseconds: 300));
      final w = await openWindow(tester, ai: ai, before: (w) {
        a = addSheet(w);
        b = addSheet(w, text: sheetText.replaceFirst('Easy Song', 'Other Song'));
      });
      final m = w.state(tester).model;
      await _settle(tester);
      await m.open(a);
      unawaited(m.askTips());
      await tester.pump(const Duration(milliseconds: 50));
      expect(m.askingAi, isTrue);
      await m.open(b);
      await tester.pump(const Duration(milliseconds: 500));
      expect(m.tips, isNull);
      expect(m.askingAi, isFalse);
      expect(m.currentId, b);
    });
  });

  group('imports', () {
    testWidgets('Ctrl+O opens the file chooser and imports the chosen file; Cancel imports nothing', (tester) async {
      final w = await openWindow(tester);
      final file = File('${w.dir.path}/chosen.wav')..writeAsBytesSync(List.filled(64, 1));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyO);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _settle(tester);
      expect(w.chosen.asked, ['Open audio file']);
      expect(w.library.list(), isEmpty);
      w.chosen.next = file.path;
      await tester.tap(find.byKey(const ValueKey('open-file')));
      await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
      expect(w.library.list().single.title, 'chosen');
      expect(find.byKey(const ValueKey('empty-open-file')), findsNothing);
    });

    testWidgets('a failed analysis keeps the song with “Find the chords again”; hidden: the desktop is told', (tester) async {
      final engine = TestEngine()..failAnalyse = 'timeout';
      final w = await openWindow(tester, engine: engine);
      final m = w.state(tester).model;
      final notices = <Notice>[];
      final sub = m.notices.listen(notices.add);
      addTearDown(sub.cancel);
      final file = File('${w.dir.path}/long.wav')..writeAsBytesSync(List.filled(64, 1));
      m.windowHidden = true;
      unawaited(m.importFile(file.path));
      await _settle(tester);
      expect(w.library.list(), hasLength(1), reason: 'the audio is in the library: it stays');
      expect(notices.last.action, 'Find the chords again');
      expect(notices.last.sticky, isTrue);
      expect(w.notified.single.$1, contains('could not be imported'));
      // found again later: the desktop hears it is ready
      engine.failAnalyse = null;
      notices.last.onAction!();
      await _settle(tester);
      expect(w.notified.last.$1, '“long” is ready');
    });

    testWidgets('a song already in the library loads with its own length (engineMaxSeconds)', (tester) async {
      late String id;
      final w = await openWindow(tester, settings: {'max_import_minutes': 15}, before: (w) => id = addAudioSong(w));
      final m = w.state(tester).model;
      unawaited(m.reanalyse(id));
      await _settle(tester);
      expect(w.engine.lastLoadMaxSeconds, 15 * 60);
    });

    testWidgets('Find the chords again on an edited sheet asks: Keep my sheet keeps it', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w));
      final m = w.state(tester).model;
      expect(m.sheetEdited(id), isFalse);
      w.library.writeSong(id, ChordPro.parse('{title: Audio Song}\n[A]My own [E]words'));
      expect(m.sheetEdited(id), isTrue);
      await tester.tap(find.byKey(ValueKey('menu-$id')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('menu-reanalyse')));
      await tester.pumpAndSettle();
      expect(find.byType(ReplaceSheetDialog), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('reanalyse-keep')));
      await _settle(tester);
      expect(w.engine.calls, contains('analyse'));
      expect(w.library.readSong(id)!.allChords.map((c) => c.toString()), ['A', 'E']);
    });

    testWidgets('the filter chips show only the kinds the library has (none when it is empty)', (tester) async {
      await openWindow(tester);
      expect(find.byKey(const ValueKey('filter-youtube')), findsNothing);
      expect(find.byKey(const ValueKey('filter-favourites')), findsNothing);
      expect(find.byKey(const ValueKey('empty-open-file')), findsOneWidget);
    });
  });

  group('Practice', () {
    Future<(ChordsTest, PracticeController)> practice(WidgetTester tester, {Map<String, Object?> settings = const {}}) async {
      late String id;
      final w = await openWindow(tester, settings: settings, before: (w) => id = addSheet(w));
      final m = w.state(tester).model;
      await m.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();
      return (w, m.practice!);
    }

    testWidgets('[ / ] step the speed by 5 % within 50–100 %; the label shows the tempo heard', (tester) async {
      final (_, p) = await practice(tester);
      expect(p.speed, 1.0);
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft, character: '[');
      await tester.pump();
      expect(p.speed, .95);
      for (var i = 0; i < 12; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft, character: '[');
      }
      await tester.pump();
      expect(p.speed, .5, reason: 'never below the engine’s 50 %');
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight, character: ']');
      await tester.pump();
      expect(p.speed, .55);
      expect(p.speedOnGrid(.731), .75);
      expect(tester.widget<Text>(find.byKey(const ValueKey('practice-speed-label'))).data, '55 %');
      await tester.tap(find.byKey(const ValueKey('practice-faster')));
      await tester.pump();
      expect(p.speed, .6);
    });

    testWidgets('L sets A, then B, then clears; Shift+L clears; Home restarts at A', (tester) async {
      final (_, p) = await practice(tester);
      await p.seek(p.timeline[1].start + .1);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
      await tester.pump();
      expect(p.loopA, p.timeline[1].start);
      await p.seek(p.timeline[2].start + .1);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
      await tester.pump();
      expect(p.loopB, p.timeline[2].end);
      await p.seek(p.timeline[3].start);
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pump();
      expect(p.position.value, p.loopA);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
      await tester.pump();
      expect(p.loopA, isNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(p.loopA, isNull);
    });

    testWidgets('a loop dragged across the chords snaps to whole chords', (tester) async {
      final (_, p) = await practice(tester);
      final r = p.snapLoop(p.timeline[2].start + .3, p.timeline[0].start + .2)!;
      expect(r, (p.timeline[0].start, p.timeline[2].end));
      await p.setLoopRange(p.timeline[1].start + .1, p.timeline[1].start + .2);
      expect((p.loopA, p.loopB), (p.timeline[1].start, p.timeline[1].end));
      expect(p.loopPreview, isNull);
    });

    testWidgets('a drag across the Big chord lane sets the loop', (tester) async {
      final (w, p) = await practice(tester);
      w.state(tester).model.setPracticeView(PracticeView.big);
      await tester.pumpAndSettle();
      final lane = find.byKey(const ValueKey('chord-lane'));
      final box = tester.getRect(lane);
      // from the play line (t = 0, a third of the lane) 250 px on: over the first chords
      await tester.dragFrom(Offset(box.left + box.width / 3 + 5, box.center.dy), const Offset(250, 0));
      await tester.pumpAndSettle();
      expect(p.loopA, p.timeline[0].start);
      expect(p.loopB, greaterThan(p.timeline[0].start));
    });

    testWidgets('a focused button keeps Space: it is pressed, Practice does not play', (tester) async {
      final (_, p) = await practice(tester);
      final loop = find.byKey(const ValueKey('practice-loop'));
      // the button's own focus (as Tab gives it): its label sits under it
      Focus.of(tester.element(find.descendant(of: loop, matching: find.byType(Text)).first)).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(p.playing, isFalse);
      expect(p.loopA, isNotNull, reason: 'Space pressed the focused Loop A–B button');
    });

    testWidgets('count-in: one bar counted before playing; Space during it stops it', (tester) async {
      final (_, p) = await practice(tester, settings: {'practice_count_in': true});
      final page = tester.state<PracticePageState>(find.byType(PracticePage));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(page.countingIn, isTrue);
      expect(find.byKey(const ValueKey('practice-count-in')), findsWidgets);
      expect(p.playing, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(page.countingIn, isFalse);
      // again, and to the end of the bar: it plays
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      for (var i = 0; i < 60 && !p.playing; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(p.playing, isTrue);
      expect(page.countingIn, isFalse);
      await p.pause();
    });

    testWidgets('transport tooltips name their keys', (tester) async {
      await practice(tester);
      expect(tester.widget<IconButton>(find.byKey(const ValueKey('practice-play'))).tooltip, 'Play (Space)');
      expect(tester.widget<IconButton>(find.byKey(const ValueKey('practice-restart'))).tooltip, 'Restart (Home)');
      expect(tester.widget<IconButton>(find.byKey(const ValueKey('practice-slower'))).tooltip, 'Slower ([)');
      expect(find.byTooltip('Loop A–B (L)'), findsOneWidget);
    });
  });

  group('window', () {
    testWidgets('Ctrl+2 without a song says why; the sidebar tooltips name the keys', (tester) async {
      final w = await openWindow(tester);
      final notices = <Notice>[];
      final sub = w.state(tester).model.notices.listen(notices.add);
      addTearDown(sub.cancel);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit8);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(notices.single.text, 'Open a song from the Library first.');
      expect(find.byKey(const ValueKey('settings-page')), findsOneWidget);
      expect(find.byTooltip('Settings (Ctrl+8)'), findsOneWidget);
      expect(find.byTooltip('Rhythm (Ctrl+5)'), findsOneWidget);
      expect(find.byTooltip('Sheet: Open a song from the Library first.'), findsOneWidget);
    });

    testWidgets('Ctrl+? opens Help at the keyboard shortcuts, P / N and the Practice keys included', (tester) async {
      await openWindow(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.slash, character: '?');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      // the previews keep animating: no pumpAndSettle
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byKey(const ValueKey('help-page')), findsOneWidget);
      expect(find.text('P / N'), findsOneWidget);
      final keys = [for (final (k, _) in helpShortcuts()) k];
      expect(keys, containsAll(['[ / ]', 'L', 'Ctrl+O', 'Ctrl+?', 'Ctrl+W']));
    });

    testWidgets('a narrow window shows the icon rail without saving it', (tester) async {
      final w = await openWindow(tester, size: const Size(760, 700));
      expect(tester.getSize(find.byKey(const ValueKey('sidebar'))).width, lessThan(ChordsSidebar.railWidth + 16));
      expect(w.services.settings.read()['sidebar_collapsed'], isFalse);
      await tester.tap(find.byKey(const ValueKey('sidebar-toggle')));
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byKey(const ValueKey('sidebar'))).width, greaterThanOrEqualTo(ChordsSidebar.width));
      expect(w.services.settings.read()['sidebar_collapsed'], isFalse);
    });

    testWidgets('the sidebar entries take the keyboard focus', (tester) async {
      await openWindow(tester);
      final ink = tester.widget<InkWell>(find.descendant(of: find.byKey(const ValueKey('nav-askAi')), matching: find.byType(InkWell)));
      expect(ink.canRequestFocus, isTrue);
    });

    test('accent text reaches 4.5:1 on the page and the cards, light and dark', () {
      for (final look in [lightLook, darkLook]) {
        for (final appearance in appearances) {
          final t = appearanceTheme(Brightness.light, look['colors'] as Map, 8, appearance);
          final text = t.extension<AccentText>()!.color;
          final s = t.colorScheme;
          for (final bg in [s.surface, s.surfaceContainerLow, s.surfaceContainerHigh]) {
            expect(contrastRatio(text, bg), greaterThanOrEqualTo(4.5), reason: '${look['desktop']} $appearance');
          }
        }
      }
      // the light KDE accent itself is too light for text (it stays for fills)
      expect(contrastRatio(const Color(0xff3daee9), const Color(0xffeff0f1)), lessThan(4.5));
    });
  });

  group('PDF', () {
    test('long lines are cut at the same columns: every chord stays over its word', () {
      final words = List.generate(30, (i) => 'word$i').join(' ');
      final song = ChordPro.parse('{title: Long}\n${[for (var i = 0; i < 30; i += 5) '[G]word$i word${i + 1} word${i + 2} word${i + 3} word${i + 4}'].join(' ')}');
      final line = song.sections.first.lines.first;
      final (top, low) = chordLineFor(line, (c) => c.toString());
      expect(low.trim(), words);
      final pieces = splitColumns(top, low, 40);
      expect(pieces.length, greaterThan(2));
      for (final (t, l) in pieces) {
        expect(t.length, lessThanOrEqualTo(40));
        expect(l.length, lessThanOrEqualTo(40));
        // a chord over a word's first letter, never over a space
        for (final m in RegExp(r'G').allMatches(t)) {
          expect(l.substring(m.start, m.start + 1), 'w', reason: '"$t" / "$l"');
        }
      }
      expect(pieces.map((p) => 'G'.allMatches(p.$1).length).reduce((a, b) => a + b), 6);
      expect(footerTitle('x' * 200).length, 60);
    });
  });

  group('settings store', () {
    late Directory dir;
    late SettingsStore store;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('chords-settings-');
      store = SettingsStore('${dir.path}/maprisma-chords/settings.json');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('every default round-trips; a broken value on disk reads as the default', () {
      for (final e in settingDefaults.entries) {
        store.set(e.key, e.value);
        expect(store.read()[e.key], e.value, reason: e.key);
      }
      File(store.file).writeAsStringSync('{${[for (final k in settingDefaults.keys) '"$k": "broken-$k"'].join(', ')}, "chord_mode": 7, "timeline_lane_order": "x"}');
      final read = store.read();
      for (final e in settingDefaults.entries) {
        expect(read[e.key], e.value, reason: e.key);
      }
      expect(read.containsKey('chord_mode'), isFalse);
      expect(read.containsKey('timeline_lane_order'), isFalse);
    });

    test('max_import_minutes is 1 … 120; ai_enabled is null or a bool', () {
      for (final bad in <Object?>['abc', -5, 0, 121, 1e9]) {
        expect(() => store.set('max_import_minutes', bad), throwsArgumentError, reason: '$bad');
      }
      store.set('max_import_minutes', 60);
      expect(store.read()['max_import_minutes'], 60);
      expect(() => store.set('ai_enabled', 'yes'), throwsArgumentError);
      store.set('ai_enabled', true);
      store.set('ai_enabled', null);
      expect(store.read()['ai_enabled'], isNull);
      expect(File('${dir.path}/maprisma-chords/.settings.json.lock').existsSync(), isTrue);
    });
  });
}
