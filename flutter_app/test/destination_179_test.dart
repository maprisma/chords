// 1.7.9 (Omarchy Chords marketplace review #16363, ported; no locality promise any more): every
// Ask AI entry point names the helper a question goes to (a model server with its address) and
// always shows the forwarding warning, also with the token hint switched off or closed; no text
// says "(Local)", "runs on this PC" or "never leaves this computer".
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';

import 'package:maprisma_core_kit/ai.dart' show sharedAiSettingsFile, writeSharedHelper;

import 'helpers.dart';

void writeShared(ChordsTest w, String id) => writeSharedHelper(sharedAiSettingsFile('${w.dir.path}/.config'), id);

const _agent = {'id': 'claude', 'name': 'Claude Code', 'signed_in': true, 'installed': true};
const _llama = {'id': 'llama:gemma', 'name': 'llama.cpp · gemma', 'signed_in': true, 'installed': true};
const _lmstudio = {'id': 'lmstudio:qwen', 'name': 'LM Studio · qwen', 'signed_in': true, 'installed': true};
const _ollama = {'id': 'ollama:llama3.2', 'name': 'Ollama · llama3.2', 'signed_in': true, 'installed': true};

/// (helper, its destination line, its warning)
const _cases = [
  (_agent, 'Your question goes to Claude Code.', 'Claude Code may pass your question on to other services (for example a cloud model); Maprisma Chords cannot check this.'),
  (_llama, 'Your question goes to llama.cpp · gemma at 127.0.0.1:8080.', 'llama.cpp · gemma may pass your question on to other services (for example a cloud model); Maprisma Chords cannot check this.'),
  (_lmstudio, 'Your question goes to LM Studio · qwen at 127.0.0.1:1234.', 'LM Studio · qwen may pass your question on to other services (for example a cloud model); Maprisma Chords cannot check this.'),
  (_ollama, 'Your question goes to Ollama · llama3.2 at 127.0.0.1:11434.', 'Ollama · llama3.2 may pass your question on to other services (for example a cloud model); Maprisma Chords cannot check this.'),
];

/// No locality promise on screen.
void _noPromise() {
  for (final words in ['(Local)', 'on this PC', 'never leaves', 'this computer', 'local LLM']) {
    expect(find.textContaining(words), findsNothing, reason: words);
  }
}

void main() {
  test('the model names the destination and the warning for every kind of helper', () async {
    for (final (helper, sendsTo, warning) in _cases) {
      final w = testServices(ai: FakeAnswers(const [], helpers: [helper]));
      final m = ChordsModel(w.services);
      await m.refreshAiHelpers();
      expect(m.aiSendsTo, sendsTo);
      expect(m.aiForwardingWarning, warning);
      m.dispose();
    }
    // no helper ready: nothing to name (the entry points say why they cannot send)
    final w = testServices(ai: FakeAnswers(const [], helpers: const []));
    final m = ChordsModel(w.services);
    addTearDown(m.dispose);
    await m.refreshAiHelpers();
    expect(m.aiSendsTo, isNull);
    expect(m.aiForwardingWarning, isNull);
  });

  testWidgets('Ask AI page: destination and warning, also with the token hint off or closed', (tester) async {
    for (final (helper, sendsTo, warning) in _cases) {
      final w = await openWindow(tester, ai: FakeAnswers(const [], helpers: [helper]));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('nav-askAi')));
      await tester.pumpAndSettle();
      expect(find.text(sendsTo), findsOneWidget, reason: '${helper['id']}');
      expect(find.text(warning), findsOneWidget, reason: '${helper['id']}');
      _noPromise();
      // closing the cost card (or switching the hint off) never hides where a question goes
      if (find.byKey(const ValueKey('ask-ai-token-hint-close')).evaluate().isNotEmpty) {
        await tester.tap(find.byKey(const ValueKey('ask-ai-token-hint-close')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('ask-ai-token-hint')), findsNothing);
      }
      w.state(tester).setSetting('ai_token_hint', false);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ask-ai-destination')), findsOneWidget, reason: '${helper['id']}');
      expect(find.text(warning), findsOneWidget, reason: '${helper['id']}');
    }
  });

  testWidgets('Library quick-add: the title’s destination and the warning before Ask AI is pressed', (tester) async {
    for (final (helper, sendsTo, warning) in _cases) {
      await openWindow(tester, settings: {'ai_token_hint': false}, ai: FakeAnswers(const [], helpers: [helper]));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('ask-field')), 'Easy Song');
      await tester.pump();
      final to = sendsTo.substring('Your question goes to '.length, sendsTo.length - 1);
      expect(find.textContaining('Ask AI sends the title to $to'), findsOneWidget, reason: '${helper['id']}');
      expect(find.text(warning), findsOneWidget, reason: '${helper['id']}');
      _noPromise();
    }
  });

  testWidgets('Sheet page Ask AI menu: destination and warning above tips and the chord check', (tester) async {
    for (final (helper, sendsTo, warning) in _cases) {
      late String id;
      final w = await openWindow(tester, settings: {'ai_token_hint': false}, ai: FakeAnswers(const [], helpers: [helper]), before: (w) => id = addSheet(w));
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
      expect(find.byKey(const ValueKey('ai-tips')), findsOneWidget);
      expect(find.text(sendsTo), findsOneWidget, reason: '${helper['id']}');
      expect(find.text(warning), findsOneWidget, reason: '${helper['id']}');
      _noPromise();
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('Settings › AI: model servers by their address, no local wording', (tester) async {
    final w = await openWindow(tester, ai: FakeAnswers(const [], helpers: const [_agent, _llama, _lmstudio, _ollama]));
    await tester.pumpAndSettle();
    w.state(tester).home.currentState!.open(Section.settings);
    await tester.pumpAndSettle();
    final scroll = find.byType(Scrollable).last;
    await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-helper')), 250, scrollable: scroll);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('settings-ai-helper')), matching: find.byType(DropdownButton<String>)));
    await tester.pumpAndSettle();
    expect(find.text('llama.cpp · gemma at 127.0.0.1:8080').last, findsOneWidget);
    expect(find.text('LM Studio · qwen at 127.0.0.1:1234').last, findsOneWidget);
    expect(find.text('Ollama · llama3.2 at 127.0.0.1:11434').last, findsOneWidget);
    _noPromise();
  });

  // agy round 1 (1.7.9)
  testWidgets('Enter in the Library quick-add never offers a send in its notice', (tester) async {
    final ai = FakeAnswers(const [], helpers: const [_llama]);
    await openWindow(tester, ai: ai);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ask-field')), 'Easy Song');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Enter searches your library. To look the song up, press Ask AI.'), findsOneWidget);
    expect(find.byType(SnackBarAction), findsNothing);
    expect(ai.prompts, isEmpty);
    // the only way to send is the button, under which the destination and the warning stand
    expect(find.textContaining('127.0.0.1:8080'), findsWidgets);
    expect(find.byKey(const ValueKey('ask-field-warning')), findsOneWidget);
  });

  testWidgets('Ask AI page: the destination is pinned outside the scrolling page; Automatic and the Ask label name the address', (tester) async {
    await openWindow(tester, ai: FakeAnswers(const [], helpers: const [_llama, _ollama]));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('nav-askAi')));
    await tester.pumpAndSettle();
    final dest = find.byKey(const ValueKey('ask-ai-destination'));
    expect(dest, findsOneWidget);
    expect(find.descendant(of: find.byKey(const ValueKey('ask-ai-scroll')), matching: dest), findsNothing);
    expect(find.text('Automatic (llama.cpp · gemma at 127.0.0.1:8080)'), findsOneWidget);
    expect(find.text('AI: llama.cpp · gemma at 127.0.0.1:8080 · Never returns lyrics.'), findsOneWidget);
    // scrolled to the bottom: still there
    await tester.drag(find.byKey(const ValueKey('ask-ai-scroll')), const Offset(0, -2000));
    await tester.pumpAndSettle();
    expect(dest, findsOneWidget);
    expect(find.byKey(const ValueKey('ask-ai-warning')), findsOneWidget);
  });

  testWidgets('Settings › AI: ready list and Maprisma Settings’ choice name the address', (tester) async {
    final w = await openWindow(tester, ai: FakeAnswers(const [], helpers: const [_agent, _lmstudio]));
    writeShared(w, 'lmstudio:qwen');
    await tester.pumpAndSettle();
    w.state(tester).home.currentState!.open(Section.settings);
    await tester.pumpAndSettle();
    final scroll = find.byType(Scrollable).last;
    await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-status')), 250, scrollable: scroll);
    await tester.pumpAndSettle();
    expect(find.text('Ready: Claude Code, LM Studio · qwen at 127.0.0.1:1234'), findsOneWidget);
    expect(find.text('Follow Maprisma Settings (LM Studio · qwen at 127.0.0.1:1234)'), findsOneWidget);
    _noPromise();
  });
}

