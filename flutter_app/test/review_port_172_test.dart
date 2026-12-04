// 1.7.2: review fixes ported from the Chords plugin 1.4.2 (agy) — the longest helper id the
// helper list offers can be saved, and Settings › AI keeps the helper choice and Refresh still
// while a question runs (as the Ask AI page does).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/settings_store.dart';

import 'helpers.dart';

void main() {
  group('ai_helper length', () {
    late Directory dir;
    late SettingsStore store;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('mc-172-');
      store = SettingsStore('${dir.path}/settings.json');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('a pi:<provider>/<model> id with two 128-character names is saved', () {
      final id = 'pi:${'p' * 128}/${'m' * 128}';
      expect(id.length, maxAiHelperIdLength);
      store.set('ai_helper', id);
      expect(store.read()['ai_helper'], id);
      final lm = 'lmstudio:${'q' * 128}';
      store.set('ai_helper', lm);
      expect(store.read()['ai_helper'], lm);
    });

    test('longer ids and NULs are still refused', () {
      expect(() => store.set('ai_helper', 'x' * (maxAiHelperIdLength + 1)), throwsA(anything));
      expect(() => store.set('ai_helper', 'claude\x00'), throwsA(anything));
    });
  });

  testWidgets('Settings › AI: helper choice and Refresh are greyed out while a question runs', (tester) async {
    final ai = FakeAnswers(
      const ['{"answer":"Use a light pick grip.","tips":[]}'],
      delay: const Duration(milliseconds: 400),
      helpers: const [
        {'id': 'claude', 'name': 'Claude Code', 'signed_in': true, 'installed': true, 'local': false},
        {'id': 'ollama:llama3.2', 'name': 'Ollama · llama3.2', 'signed_in': true, 'installed': true, 'local': false},
      ],
    );
    final w = await openWindow(tester, ai: ai);
    await tester.pumpAndSettle();
    final home = w.state(tester).home.currentState!;

    home.open(Section.askAi);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ask-category-chords')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ask-ai-field')), 'How do I hold a pick?');
    await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(w.state(tester).model.aiBusy, isTrue);
    // Ask AI page: the Refresh button rests too, not only the drop-down
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('ask-ai-helper-refresh'))).onPressed, isNull);

    home.open(Section.settings);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-helper')), 250,
        scrollable: find.byType(Scrollable).last);
    expect(w.state(tester).model.aiBusy, isTrue);
    DropdownButton<String> drop() => tester.widget<DropdownButton<String>>(
          find.descendant(of: find.byKey(const ValueKey('settings-ai-helper')), matching: find.byType(DropdownButton<String>)),
        );
    IconButton refresh() => tester.widget<IconButton>(find.byKey(const ValueKey('settings-ai-refresh')));
    expect(drop().onChanged, isNull);
    expect(refresh().onPressed, isNull);

    await tester.pump(const Duration(milliseconds: 500)); // the fake answer's delay
    await tester.pumpAndSettle();
    expect(w.state(tester).model.aiBusy, isFalse);
    expect(drop().onChanged, isNotNull);
    expect(refresh().onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });
  testWidgets('Settings › AI opened while a question runs does not re-probe the helpers (agy r1)', (tester) async {
    final ai = FakeAnswers(const ['{"answer":"Hold it loosely.","tips":[]}'], delay: const Duration(milliseconds: 400));
    final w = await openWindow(tester, ai: ai);
    await tester.pumpAndSettle();
    final home = w.state(tester).home.currentState!;
    home.open(Section.askAi);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ask-category-chords')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ask-ai-field')), 'How do I hold a pick?');
    await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(w.state(tester).model.aiBusy, isTrue);
    final before = ai.stateCalls;

    home.open(Section.settings);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-helper')), 250,
        scrollable: find.byType(Scrollable).last);
    await tester.pump(const Duration(milliseconds: 50));
    expect(ai.stateCalls, before, reason: 'no helper check under a running question');

    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Ask AI switched off while a question runs: the late answer is dropped (agy r1)', (tester) async {
    final ai = FakeAnswers(const ['{"answer":"Use a light pick grip.","tips":[]}'], delay: const Duration(milliseconds: 400));
    final w = await openWindow(tester, ai: ai);
    await tester.pumpAndSettle();
    final home = w.state(tester).home.currentState!;
    final model = w.state(tester).model;
    home.open(Section.askAi);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ask-category-chords')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ask-ai-field')), 'How do I hold a pick?');
    await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(model.aiBusy, isTrue);

    // what Settings › AI's switch does
    w.services.settings.set('ai_enabled', false);
    model.aiSettingsChanged('ai_enabled');
    expect(model.aiBusy, isFalse);

    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(model.coachAnswer, isNull);
    expect(model.aiBusy, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings › AI lists a helper id only once (agy r1 Low)', (tester) async {
    final ai = FakeAnswers(const [], helpers: const [
      {'id': 'pi:a/b/c', 'name': 'pi · a/b/c', 'signed_in': true, 'installed': true, 'local': false},
      {'id': 'pi:a/b/c', 'name': 'pi · a/b · c', 'signed_in': true, 'installed': true, 'local': false},
      {'id': 'shared', 'name': 'odd', 'signed_in': true, 'installed': true, 'local': false},
    ]);
    final w = await openWindow(tester, ai: ai);
    await tester.pumpAndSettle();
    w.state(tester).home.currentState!.open(Section.settings);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-helper')), 250,
        scrollable: find.byType(Scrollable).last);
    await tester.pumpAndSettle();
    final drop = tester.widget<DropdownButton<String>>(
      find.descendant(of: find.byKey(const ValueKey('settings-ai-helper')), matching: find.byType(DropdownButton<String>)),
    );
    final values = [for (final i in drop.items!) i.value];
    expect(values.toSet().length, values.length);
    expect(tester.takeException(), isNull);
  });
}
