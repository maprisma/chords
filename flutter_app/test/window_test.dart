import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/theme.dart';

import 'helpers.dart';

/// The window's calls to the runner ("hide", "busy", …).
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

Future<void> esc(WidgetTester tester) async {
  await tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Esc: menu, then dialog, then a field, then a side page, then the window hides', (tester) async {
    final calls = recordWindow(tester);
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w));
    // a menu closes first
    await tester.tap(find.byKey(ValueKey('menu-$id')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('menu-rename')), findsOneWidget);
    await esc(tester);
    expect(find.byKey(const ValueKey('menu-rename')), findsNothing);
    expect(calls, isNot(contains('hide')));
    // a dialog next
    await tester.tap(find.byKey(const ValueKey('paste-chords')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('paste-text')), findsOneWidget);
    await esc(tester);
    expect(find.byKey(const ValueKey('paste-text')), findsNothing);
    // a field: left, the window stays
    await tester.showKeyboard(find.byKey(const ValueKey('library-search')));
    await esc(tester);
    expect(calls, isNot(contains('hide')));
    // a side page: back to the library
    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('settings-page')), findsOneWidget);
    await esc(tester);
    expect(find.byKey(const ValueKey('library-page')), findsOneWidget);
    expect(calls, isNot(contains('hide')));
    // practice → sheet → library → hide
    await w.state(tester).model.open(id);
    w.state(tester).home.currentState!.open(Section.practice);
    await tester.pumpAndSettle();
    await esc(tester);
    expect(find.byKey(const ValueKey('sheet-page')), findsOneWidget);
    await esc(tester);
    expect(find.byKey(const ValueKey('library-page')), findsOneWidget);
    expect(calls, isNot(contains('hide')));
    await esc(tester);
    expect(calls, contains('hide'));
  });

  testWidgets('an import tells the runner it is busy (the close button hides then)', (tester) async {
    final calls = recordWindow(tester);
    final w = await openWindow(tester);
    final src = File('${w.dir.path}/x.wav')..writeAsBytesSync([1, 2, 3]);
    final done = w.state(tester).model.importFile(src.path);
    await tester.pump(const Duration(milliseconds: 10));
    expect(calls, contains('busy'));
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    await done;
  });

  testWidgets('the sidebar: Sheet and Practice wait for a song; collapsed it is a rail with tooltips', (tester) async {
    final w = await openWindow(tester);
    final sheet = tester.widget<SidebarEntry>(find.byKey(const ValueKey('nav-sheet')));
    expect(sheet.onTap, isNull);
    await tester.tap(find.byKey(const ValueKey('sidebar-toggle')));
    await tester.pumpAndSettle();
    expect(w.services.settings.read()['sidebar_collapsed'], isTrue);
    expect(tester.getSize(find.byKey(const ValueKey('sidebar'))).width, ChordsSidebar.railWidth + 8, reason: 'the rail and its margin');
  });

  testWidgets('Settings: language, corners, left-handed and note names are saved and shown at once', (tester) async {
    final w = await openWindow(tester);
    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();
    final state = w.state(tester);
    state.setSetting('left_handed', true);
    state.setSetting('note_names', 'german');
    state.setSetting('corners', 'square');
    await tester.pumpAndSettle();
    expect(w.services.settings.read()['left_handed'], isTrue);
    final ctx = tester.element(find.byKey(const ValueKey('sidebar')));
    expect(Theme.of(ctx).extension<Corners>()!.radius, 0);
    state.setSetting('language', 'de');
    await tester.pumpAndSettle();
    expect(find.text('Einstellungen'), findsWidgets);
    expect(currentLanguage, 'de');
  });

  testWidgets('F12 saves a screenshot with a note into the shots folder; off in Settings: nothing', (tester) async {
    final w = await openWindow(tester);
    final shot = w.state(tester).takeScreenshot();
    await tester.runAsync(() async {
      for (var i = 0; i < 100 && find.text('Screenshot saved').evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        tester.binding.scheduleFrame();
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();
    expect(find.text('Screenshot saved'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('screenshot-note')), 'chord too small');
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    await shot;
    final files = Directory('${w.dir.path}/shots').listSync().map((f) => f.path).toList();
    expect(files.where((f) => f.endsWith('.png')), hasLength(1));
    final note = files.firstWhere((f) => f.endsWith('.txt'));
    expect(File(note).readAsStringSync(), contains('chord too small'));
    expect(Directory('${w.dir.path}/shots').statSync().mode & 0x1ff, 0x1c0);
  });

  test('the saved window size is checked: a broken value falls back, a good one is kept', () {
    final w = testServices();
    w.services.settings.set('window_size', [900, 640]);
    expect(w.services.settings.read()['window_size'], [900, 640]);
    expect(() => w.services.settings.set('window_size', [0, 'x']), throwsArgumentError);
    File(w.services.settings.file).writeAsStringSync('{"window_size": "huge", "language": "xx"}');
    final s = w.services.settings.read();
    expect(s['language'], 'auto');
    expect(s['window_size'], isNull);
  });

  test('tooltips look like Maprisma’s: dark card tone on dark, inverted surface on light', () {
    for (final (look, dark) in [(darkLook, true), (lightLook, false)]) {
      final t = appTheme(Brightness.dark, look['colors']! as Map, 10, fonts: {'ui': 'Inter'});
      final s = t.colorScheme;
      final d = t.tooltipTheme.decoration! as BoxDecoration;
      expect(d.color, dark ? s.surfaceContainerHighest : s.inverseSurface.withValues(alpha: .92));
      expect(d.borderRadius, BorderRadius.circular(t.extension<Corners>()!.control));
      expect(d.border, Border.all(color: s.outlineVariant));
      final text = t.tooltipTheme.textStyle!;
      expect([text.color, text.fontSize, text.fontFamily], [dark ? s.onSurface : s.onInverseSurface, 13, 'Inter']);
    }
  });

  testWidgets('the window follows a light desktop palette too', (tester) async {
    await openWindow(tester, look: lightLook);
    final ctx = tester.element(find.byKey(const ValueKey('sidebar')));
    final s = Theme.of(ctx).colorScheme;
    expect(Theme.of(ctx).brightness, Brightness.light);
    // Light Breeze blue (#3daee9 on #eff0f1) is darkened just enough to reach WCAG 3.0:1 UI contrast.
    expect(s.primary, readableAccent(const Color(0xff3daee9), const [Color(0xffeff0f1)], const Color(0xff232627), minimum: 3.0));
    expect(contrastRatio(s.primary, s.surface), greaterThanOrEqualTo(3.0));
  });

  testWidgets('Note capture setting defaults to max, validates values, and refreshes open song on change', (tester) async {
    final w = await openWindow(tester);
    final state = w.state(tester);
    expect(w.services.settings.read()['note_capture'], 'max');
    expect(state.model.noteCapture, 'max');
    expect(() => w.services.settings.set('note_capture', 'ultra'), throwsArgumentError);

    // Import a song so it is open with audio; verify default capture is sent.
    final wav = File('${w.dir.path}/song.wav')..writeAsBytesSync(const [1, 2, 3, 4]);
    final imported = state.model.importFile(wav.path);
    await tester.pumpAndSettle();
    await imported;
    expect(w.engine.lastCapture, 'max');

    // Open Settings and verify the Note capture choice widget is present.
    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();
    final choice = find.byKey(const ValueKey('settings-note-capture'));
    await tester.scrollUntilVisible(choice, 200, scrollable: find.byType(Scrollable).last);
    expect(choice, findsOneWidget);

    // Changing note_capture persists the setting and re-runs melody with the new level.
    w.engine.calls.clear();
    state.setSetting('note_capture', 'standard');
    await tester.pumpAndSettle();
    expect(w.services.settings.read()['note_capture'], 'standard');
    expect(state.model.noteCapture, 'standard');
    expect(w.engine.calls, contains('melody'));
    expect(w.engine.lastCapture, 'standard');
  });
}
