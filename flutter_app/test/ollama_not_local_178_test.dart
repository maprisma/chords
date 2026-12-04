// 1.7.8 (Omarchy Chords marketplace review #16363, round 2, ported): Ollama is never shown as
// "runs on this PC", and the window and the sender agree on the helper for every combination and
// order of ready helpers (AI agents, then llama.cpp / LM Studio, Ollama last).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

const _song = '{"key":"Am","sections":[{"name":"Verse","bars":["Am","C"]}]}';
const _agent = {'id': 'claude', 'name': 'Claude Code', 'signed_in': true, 'installed': true, 'local': false};
const _llama = {'id': 'llama:gemma', 'name': 'llama.cpp · gemma', 'signed_in': true, 'installed': true, 'local': true};
const _lmstudio = {'id': 'lmstudio:qwen', 'name': 'LM Studio · qwen', 'signed_in': true, 'installed': true, 'local': true};
const _ollama = {'id': 'ollama:llama3.2', 'name': 'Ollama · llama3.2', 'signed_in': true, 'installed': true, 'local': false};

List<List<T>> _permutations<T>(List<T> items) => items.length <= 1
    ? [items]
    : [
        for (var i = 0; i < items.length; i++)
          for (final rest in _permutations([...items.sublist(0, i), ...items.sublist(i + 1)])) [items[i], ...rest],
      ];

void main() {
  test('Ollama is never "runs on this PC"', () {
    expect(ChordsModel.helperIsLocal(_ollama), isFalse);
    expect(ChordsModel.helperIsOllama(_ollama), isTrue);
    // an older list that still says local: the id decides
    expect(ChordsModel.helperIsLocal({..._ollama, 'local': true}), isFalse);
    expect(ChordsModel.helperIsLocal(_llama), isTrue);
    expect(ChordsModel.helperIsLocal(_lmstudio), isTrue);
    expect(ChordsModel.helperIsOllama(_llama), isFalse);
  });

  test('every combination and order: the helper shown is the helper asked, Ollama last', () async {
    const all = [_agent, _llama, _lmstudio, _ollama];
    var runs = 0;
    for (var mask = 1; mask < 16; mask++) {
      final subset = [for (var i = 0; i < 4; i++) if (mask & (1 << i) != 0) all[i]];
      for (final perm in _permutations(subset)) {
        final ids = [for (final h in perm) h['id'] as String];
        final ai = FakeAnswers(const [_song], helpers: perm);
        final w = testServices(ai: ai);
        final m = ChordsModel(w.services);
        await m.refreshAiHelpers();
        final shown = m.aiHelperShown;
        // the Ask AI page: Automatic's label, the listed order, the banner
        expect(m.aiAutoHelper?['id'], shown.id, reason: '$ids');
        expect(m.aiReadyHelpers.first['id'], shown.id, reason: 'the drop-down lists Automatic’s pick first: $ids');
        final tiers = [for (final h in m.aiReadyHelpers) h['id'] as String];
        expect(tiers.indexWhere((id) => id.startsWith('ollama:')), anyOf(-1, tiers.length - 1), reason: 'Ollama last: $tiers');
        if (subset.contains(_agent)) {
          expect(shown.id, 'claude', reason: '$ids');
        } else if (subset.contains(_llama) || subset.contains(_lmstudio)) {
          expect(shown.id, anyOf('llama:gemma', 'lmstudio:qwen'), reason: '$ids');
          expect(shown.local, isTrue);
        } else {
          expect(shown.id, 'ollama:llama3.2', reason: '$ids');
          expect(shown.local, isFalse, reason: 'Ollama is never shown as local');
        }
        // the sender: the same helper, no HelperChanged
        await w.services.ai.lookupSong(title: 'Jolene', shown: shown);
        expect(ai.usedHelpers, [shown.id], reason: '$ids');
        m.dispose();
        runs++;
      }
    }
    expect(runs, 64);
  });

  test('a chosen Ollama model is used as chosen, and shown as not local', () async {
    final ai = FakeAnswers(const [_song], helpers: const [_agent, _llama, _ollama]);
    final w = testServices(settings: {'ai_helper': 'ollama:llama3.2'}, ai: ai);
    final m = ChordsModel(w.services);
    addTearDown(m.dispose);
    await m.refreshAiHelpers();
    expect(m.aiHelperInUse?['id'], 'ollama:llama3.2');
    expect(m.aiHelperShown.local, isFalse);
    await w.services.ai.lookupSong(title: 'Jolene', shown: m.aiHelperShown);
    expect(ai.usedHelpers, ['ollama:llama3.2']);
  });

  testWidgets('the Library hint never says a question runs on this PC', (tester) async {
    for (final (helper, expected, never) in [
      // 1.7.9: every model server by its address, no "runs on this PC" for any helper
      (_ollama, 'Ask AI sends the title to Ollama · llama3.2 at 127.0.0.1:11434. Enter only searches your library.', 'on this PC'),
      (_llama, 'Ask AI sends the title to llama.cpp · gemma at 127.0.0.1:8080. Enter only searches your library.', 'on this PC'),
    ]) {
      final ai = FakeAnswers(const [], helpers: [helper]);
      await openWindow(tester, ai: ai);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('ask-field')), 'Easy Song');
      await tester.pump();
      expect(find.byKey(const ValueKey('ask-field-hint')), findsOneWidget);
      expect(find.text(expected), findsOneWidget, reason: '${helper['id']}');
      expect(find.textContaining(never), findsNothing, reason: '${helper['id']}');
      expect(ai.prompts, isEmpty);
    }
  });
}
