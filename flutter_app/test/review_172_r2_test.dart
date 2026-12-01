// 1.7.2 agy round 2: an AI song look-up stays an AI job while a background engine task reports
// progress, so switching Ask AI off (or Cancel) still stops it and its late reply adds nothing.
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

void main() {
  test('engine progress during an AI look-up keeps the job an AI job; Ask AI off drops the reply', () async {
    final ai = FakeAnswers(
      const ['{"key":"Am","style":"country","sections":[{"name":"Verse","bars":["Am","C","G","Am"]}]}'],
      delay: const Duration(milliseconds: 300),
    );
    final w = testServices(ai: ai);
    final m = ChordsModel(w.services);
    addTearDown(m.dispose);
    m.engine; // the engine (and its event subscription) exists, as with a song open
    await m.refreshAiHelpers();

    final asked = m.askAiForSong('Jolene – Dolly Parton');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(m.job?.stage, 'ai');
    w.engine.emitProgress(EngineProgressStage.melody, 0.4);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(m.job?.stage, 'ai', reason: 'a background task\'s progress is not the look-up\'s');
    expect(m.aiBusy, isTrue);

    w.services.settings.set('ai_enabled', false);
    m.aiSettingsChanged('ai_enabled');
    await asked;
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(m.job, isNull);
    expect(m.aiBusy, isFalse);
    expect(w.library.list(), isEmpty, reason: 'no song added after Ask AI was switched off');
  });

  test('a look-up finishing after the window closed adds nothing', () async {
    final ai = FakeAnswers(
      const ['{"key":"Am","sections":[{"name":"Verse","bars":["Am","C"]}]}'],
      delay: const Duration(milliseconds: 200),
    );
    final w = testServices(ai: ai);
    final m = ChordsModel(w.services);
    await m.refreshAiHelpers();
    final asked = m.askAiForSong('Jolene');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    m.dispose();
    await asked;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(w.library.list(), isEmpty);
  });
}
