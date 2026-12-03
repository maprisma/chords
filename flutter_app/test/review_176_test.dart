// 1.7.6: leftover Lows of the 1.7.5 release review — a stopped local server that discovery no
// longer lists is named in the window's hint as in the "… is not available" error.
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

const _cloud = {'id': 'claude', 'name': 'Claude Code', 'signed_in': true, 'installed': true, 'local': false};

void main() {
  test('a chosen local server that is not listed is named like the error names it', () async {
    final ai = FakeAnswers(const [], helpers: const [_cloud]);
    final w = testServices(settings: {'ai_helper': 'ollama:llama3.2'}, ai: ai);
    final m = ChordsModel(w.services);
    addTearDown(m.dispose);
    await m.refreshAiHelpers();
    expect(m.aiHelperInUse, isNull);
    expect(m.aiHelperUnavailable, 'Ollama · llama3.2');
    final notices = <String>[];
    final sub = m.notices.listen((n) => notices.add(n.text));
    addTearDown(sub.cancel);
    await m.askAiForSong('Jolene');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(ai.usedHelpers, isEmpty);
    expect(notices.last, 'Ollama · llama3.2 is not available. Start it or choose another helper in Settings › AI.');
  });

  test('an unknown chosen helper keeps its id', () async {
    final w = testServices(settings: {'ai_helper': 'gone'}, ai: FakeAnswers(const [], helpers: const [_cloud]));
    final m = ChordsModel(w.services);
    addTearDown(m.dispose);
    await m.refreshAiHelpers();
    expect(m.aiHelperUnavailable, 'gone');
  });
}
