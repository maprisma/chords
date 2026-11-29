// Settings › Practice speed range: normal 50–100 % (the default) or wide 40–120 %; Practice's
// steps, presets, keys and label follow it; a speed outside the range plays clamped while
// practice.json keeps it.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_chords/settings_store.dart';

import 'helpers.dart';

Future<PracticeController> _practice(WidgetTester tester, ChordsTest w, String id) async {
  final m = w.state(tester).model;
  await m.open(id);
  w.state(tester).home.currentState!.open(Section.practice);
  await tester.pumpAndSettle();
  return m.practice!;
}

List<String> _presetLabels(WidgetTester tester) => [
  for (final s in tester.widget<SegmentedButton<double>>(find.byKey(const ValueKey('practice-speed'))).segments) (s.label! as Text).data!,
];

String? _label(WidgetTester tester) => tester.widget<Text>(find.byKey(const ValueKey('practice-speed-label'))).data;

void main() {
  test('the setting: normal by default, only normal or wide; the default speed takes the wide presets', () {
    expect(settingDefaults['practice_speed_range'], 'normal');
    expect(SettingsStore.valid('practice_speed_range', 'wide'), isTrue);
    expect(SettingsStore.valid('practice_speed_range', 'normal'), isTrue);
    for (final bad in ['WIDE', 'extra', 1, null, true]) {
      expect(SettingsStore.valid('practice_speed_range', bad), isFalse, reason: '$bad');
    }
    for (final v in [40, 50, 75, 100, 120]) {
      expect(SettingsStore.valid('default_speed', v), isTrue, reason: '$v');
    }
    for (final v in [30, 45, 110, 130, 1.2]) {
      expect(SettingsStore.valid('default_speed', v), isFalse, reason: '$v');
    }
    expect(SpeedRange.of('wide'), SpeedRange.wide);
    expect(SpeedRange.of('nonsense'), SpeedRange.normal);
    expect(SpeedRange.of(null), SpeedRange.normal);
    expect([SpeedRange.normal.min, SpeedRange.normal.max, SpeedRange.wide.min, SpeedRange.wide.max], [.5, 1.0, .4, 1.2]);
    expect(SpeedRange.normal.onGrid(1.2), 1.0);
    expect(SpeedRange.wide.onGrid(1.33), 1.2);
    expect(SpeedRange.wide.onGrid(.31), .4);
    expect(SpeedRange.wide.onGrid(1.07), 1.05);
    expect(SpeedRange.normal.clamp(.731), .731);
    expect(SpeedRange.normal.clamp(.4), .5);
  });

  testWidgets('Settings › Practice and export: the range choice saves and the default speed follows it', (tester) async {
    final w = await openWindow(tester);
    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();
    final choice = find.byKey(const ValueKey('settings-speed-range'));
    await tester.scrollUntilVisible(choice, 200, scrollable: find.byType(Scrollable).last);
    expect(find.text('Practice speed range'), findsOneWidget);
    expect(find.text('Wider range: slower for hard passages, faster to push yourself. The pitch stays the same.'), findsOneWidget);
    expect(find.descendant(of: choice, matching: find.text('50–100 % (normal)')), findsOneWidget);
    Iterable<int> defaultChoices() =>
        tester.widget<DropdownButton<int>>(find.descendant(of: find.byKey(const ValueKey('settings-speed')), matching: find.byType(DropdownButton<int>))).items!.map((i) => i.value!);
    expect(defaultChoices(), [50, 75, 100]);
    await tester.tap(find.descendant(of: choice, matching: find.byType(DropdownButton<String>)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('40–120 % (wide)').last);
    await tester.pumpAndSettle();
    expect(w.services.settings.read()['practice_speed_range'], 'wide');
    expect(defaultChoices(), [40, 50, 75, 100, 120]);
    // a wide default shows clamped once the range is normal again
    w.state(tester).setSetting('default_speed', 120);
    w.state(tester).setSetting('practice_speed_range', 'normal');
    await tester.pumpAndSettle();
    expect(tester.widget<DropdownButton<int>>(find.descendant(of: find.byKey(const ValueKey('settings-speed')), matching: find.byType(DropdownButton<int>))).value, 100);
  });

  testWidgets('normal range: presets 50 / 75 / 100 %, [ and ] stop at 50 and 100 %', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w));
    final p = await _practice(tester, w, id);
    expect(_presetLabels(tester), ['50 %', '75 %', '100 %']);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight, character: ']');
    await tester.pump();
    expect(p.speed, 1.0, reason: 'never above 100 % in the normal range');
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('practice-faster'))).onPressed, isNull);
    for (var i = 0; i < 14; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.minus, character: '-');
    }
    await tester.pump();
    expect(p.speed, .5);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('practice-slower'))).onPressed, isNull);
  });

  testWidgets('wide range: presets 40 … 120 %, keys and buttons reach both ends, the label and BPM follow', (tester) async {
    late String id;
    final w = await openWindow(tester, settings: {'practice_speed_range': 'wide'}, before: (w) => id = addSheet(w, text: '{title: Fast}\n{tempo: 100}\n[G]a [C]b [D]c [Em]d\n'));
    final p = await _practice(tester, w, id);
    expect(p.range, SpeedRange.wide);
    expect(_presetLabels(tester), ['40 %', '50 %', '75 %', '100 %', '120 %']);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight, character: ']');
    await tester.pump();
    expect(p.speed, 1.05);
    expect(_label(tester), '105 % · 105 BPM');
    for (var i = 0; i < 6; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.equal, character: '+');
    }
    await tester.pump();
    expect(p.speed, 1.2, reason: 'never above 120 %');
    expect(_label(tester), '120 % · 120 BPM');
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('practice-faster'))).onPressed, isNull);
    expect(w.library.readPractice(id).speed, 1.2);
    await tester.tap(find.text('40 %'));
    await tester.pump();
    expect(p.speed, .4);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('practice-slower'))).onPressed, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft, character: '[');
    await tester.pump();
    expect(p.speed, .4, reason: 'never below 40 %');
    await tester.tap(find.byKey(const ValueKey('practice-faster')));
    await tester.pump();
    expect(p.speed, .45);
    expect(_label(tester), '45 % · 45 BPM');
  });

  testWidgets('back to normal clamps the speed played; practice.json keeps 120 % and wide brings it back', (tester) async {
    late String id;
    final w = await openWindow(tester, settings: {'practice_speed_range': 'wide'}, before: (w) => id = addAudioSong(w));
    final p = await _practice(tester, w, id);
    await p.setSpeed(1.2);
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(w.engine.calls, contains('speed 1.2'));
    w.engine.calls.clear();
    w.state(tester).setSetting('practice_speed_range', 'normal');
    await tester.pump(const Duration(milliseconds: 100));
    expect(p.speed, 1.0);
    expect(p.range, SpeedRange.normal);
    expect(w.engine.calls, contains('speed 1.0'));
    expect(_presetLabels(tester), ['50 %', '75 %', '100 %']);
    expect(_label(tester), startsWith('100 %'));
    expect(w.library.readPractice(id).speed, 1.2, reason: 'the file is not rewritten for the clamp');
    // another view saves the song's own speed, not the clamped one
    w.state(tester).model.setPracticeView(PracticeView.big);
    await tester.pump();
    expect(w.library.readPractice(id).speed, 1.2);
    w.state(tester).setSetting('practice_speed_range', 'wide');
    await tester.pump(const Duration(milliseconds: 100));
    expect(p.speed, 1.2);
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    await tester.pumpAndSettle();
  });

  testWidgets('a saved 120 % opens clamped to 100 % in the normal range without rewriting practice.json', (tester) async {
    late String id;
    final w = await openWindow(
      tester,
      before: (w) {
        id = addAudioSong(w);
        w.library.writePractice(id, const PracticeState(speed: 1.2));
      },
    );
    final p = await _practice(tester, w, id);
    expect(p.speed, 1.0);
    expect(p.savedSpeed, 1.2);
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(w.engine.calls, contains('speed 1.0'));
    expect(w.engine.calls, isNot(contains('speed 1.2')));
    expect(w.library.readPractice(id).speed, 1.2);
    // a speed chosen here is saved (and the song's own one is gone)
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft, character: '[');
    await tester.pump(const Duration(milliseconds: 100));
    expect(p.speed, .95);
    expect(w.library.readPractice(id).speed, .95);
    expect(p.savedSpeed, .95);
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    await tester.pumpAndSettle();
  });

  testWidgets('the default speed: 120 % in the wide range, clamped to 100 % in the normal one', (tester) async {
    late String a, b;
    final w = await openWindow(tester, settings: {'default_speed': 120, 'practice_speed_range': 'wide'}, before: (w) {
      a = addSheet(w);
      b = addSheet(w, text: '{title: Other}\n{tempo: 90}\n[G]a [C]b\n');
    });
    expect((await _practice(tester, w, a)).speed, 1.2);
    w.state(tester).setSetting('practice_speed_range', 'normal');
    await tester.pumpAndSettle();
    expect((await _practice(tester, w, b)).speed, 1.0);
  });
}
