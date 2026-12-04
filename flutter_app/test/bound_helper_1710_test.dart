// 1.7.10 (Omarchy Chords marketplace review #16363, ported from Chords 1.4.11): every Ask AI send
// (Ask, Enter, tips and the chord check on the Ask AI page and in the sheet's Ask AI menu, the
// Library's Ask AI) is bound at the click to the helper its destination notice named in the frame
// the click landed on. A helper check finishing between that frame and the click (the window not
// redrawn yet) sends nothing; after the redraw the new helper is named and used.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/home.dart';

import 'helpers.dart';

const _agent = {'id': 'claude', 'name': 'Claude Code', 'signed_in': true, 'installed': true};
const _llama = {'id': 'llama:gemma', 'name': 'llama.cpp · gemma', 'signed_in': true, 'installed': true};

/// A helper check that finds an agent (Automatic's first choice) next to the model server the
/// window shows, finished without a redraw (no pump: the screen still names llama.cpp).
Future<void> _agentSignsIn(WidgetTester tester, ChordsTest w, FakeAnswers ai) async {
  ai.helpers!.insert(0, _agent);
  final model = w.state(tester).model;
  await tester.runAsync(model.refreshAiHelpers);
  expect(model.aiHelperInUse?['id'], 'claude');
  expect(find.textContaining('127.0.0.1:8080'), findsWidgets, reason: 'the frame still names llama.cpp');
}

/// The click's Ask runs to its end (the core refuses or asks the fake helper).
Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Ask AI page: Ask and Enter go only to the helper the pinned notice names', (tester) async {
    final ai = FakeAnswers(const ['Use a capo.', 'Barre less.'], helpers: [_llama]);
    final w = await openWindow(tester, ai: ai);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('nav-askAi')));
    await tester.pumpAndSettle();
    await tester.runAsync(w.state(tester).model.refreshAiHelpers);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ask-category-chords')));
    await tester.pumpAndSettle();
    expect(find.text('Your question goes to llama.cpp · gemma at 127.0.0.1:8080.'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('ask-ai-field')), 'How do I play F?');
    await tester.pumpAndSettle();

    await _agentSignsIn(tester, w, ai);
    await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
    await _settle(tester);
    expect(ai.usedHelpers, isEmpty);
    expect(ai.prompts, isEmpty);
    expect(find.textContaining('The AI helper changed to Claude Code'), findsWidgets);

    // redrawn: the notice names the agent, and Enter asks it
    expect(find.text('Your question goes to Claude Code.'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('ask-ai-field')), 'How do I play F?');
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await _settle(tester);
    expect(ai.usedHelpers, ['claude']);
  });

  testWidgets('Ask AI page: Enter right after an unseen helper change sends nothing', (tester) async {
    final ai = FakeAnswers(const ['Use a capo.'], helpers: [_llama]);
    final w = await openWindow(tester, ai: ai);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('nav-askAi')));
    await tester.pumpAndSettle();
    await tester.runAsync(w.state(tester).model.refreshAiHelpers);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ask-category-chords')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ask-ai-field')), 'How do I play F?');
    await tester.pumpAndSettle();

    await _agentSignsIn(tester, w, ai);
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await _settle(tester);
    expect(ai.usedHelpers, isEmpty);
  });

  testWidgets('Ask AI page: the song’s tips go only to the helper the pinned notice names', (tester) async {
    final ai = FakeAnswers(const [], helpers: [_llama]);
    late String id;
    final w = await openWindow(tester, ai: ai, before: (w) => id = addSheet(w));
    await tester.pumpAndSettle();
    final model = w.state(tester).model;
    await tester.runAsync(() async {
      await model.refreshAiHelpers();
      await model.open(id);
    });
    w.state(tester).home.currentState!.open(Section.askAi);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ask-quick-tips')), findsOneWidget);

    await _agentSignsIn(tester, w, ai);
    await tester.tap(find.byKey(const ValueKey('ask-quick-tips')));
    await _settle(tester);
    expect(ai.usedHelpers, isEmpty);
  });

  testWidgets('Library quick-add: Ask AI goes only to the helper the hint names', (tester) async {
    final ai = FakeAnswers(const [], helpers: [_llama]);
    final w = await openWindow(tester, settings: {'ai_token_hint': false}, ai: ai);
    await tester.pumpAndSettle();
    await tester.runAsync(w.state(tester).model.refreshAiHelpers);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ask-field')), 'Easy Song');
    await tester.pumpAndSettle();
    expect(find.textContaining('Ask AI sends the title to llama.cpp · gemma at 127.0.0.1:8080'), findsOneWidget);

    await _agentSignsIn(tester, w, ai);
    await tester.tap(find.byKey(const ValueKey('ask-go')));
    await _settle(tester);
    expect(ai.usedHelpers, isEmpty);

    // redrawn: the hint names the agent, and the button asks it
    expect(find.textContaining('Ask AI sends the title to Claude Code'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ask-go')));
    await _settle(tester);
    expect(ai.usedHelpers, ['claude']);
  });

  testWidgets('Sheet page Ask AI menu: tips go only to the helper the menu names', (tester) async {
    final ai = FakeAnswers(const [], helpers: [_llama]);
    late String id;
    final w = await openWindow(tester, settings: {'ai_token_hint': false}, ai: ai, before: (w) => id = addSheet(w));
    await tester.pumpAndSettle();
    final model = w.state(tester).model;
    await tester.runAsync(() async {
      await model.refreshAiHelpers();
      await model.open(id);
    });
    w.state(tester).home.currentState!.open(Section.sheet);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sheet-ai')));
    await tester.pumpAndSettle();
    expect(find.text('Your question goes to llama.cpp · gemma at 127.0.0.1:8080.'), findsOneWidget);

    await _agentSignsIn(tester, w, ai);
    await tester.tap(find.byKey(const ValueKey('ai-tips')));
    await _settle(tester);
    expect(ai.usedHelpers, isEmpty);
  });
}
