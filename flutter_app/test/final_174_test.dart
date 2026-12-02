// 1.7.4: leftover Lows of the 1.7.3 release reviews (window part): one Ask AI request at a
// time across pages (model guards + gated controls), the Ask AI page follows a request started
// from outside, and a reanalysis cancelled between the load and the analysis writes nothing.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

const _taken = 'Another Ask AI request is running; wait for it or cancel it.';
const _songAnswer = '{"key":"Am","sections":[{"name":"Verse","bars":["Am","C"]}]}';
const _coachAnswer = '{"answer":"Use a capo.","tips":[]}';

/// A [TestEngine] that runs [afterLoad] once a load has finished, before its reply arrives.
class _LoadHookEngine extends TestEngine {
  void Function()? afterLoad;

  @override
  Future<EngineLoadResult> loadFile(String path, {required String destDir, int? maxSeconds}) async {
    final r = await super.loadFile(path, destDir: destDir, maxSeconds: maxSeconds);
    afterLoad?.call();
    return r;
  }
}

Future<void> _until(bool Function() ok) async {
  final end = DateTime.now().add(const Duration(seconds: 5));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw TestFailure('condition not reached');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  group('one Ask AI request at a time (model guards)', () {
    test('a coach question running: tips, the chord check and a song look-up are refused with a notice', () async {
      final w = testServices(ai: FakeAnswers(const [_coachAnswer, _songAnswer], delay: const Duration(milliseconds: 300)));
      final m = ChordsModel(w.services);
      addTearDown(m.dispose);
      final notices = <String>[];
      final sub = m.notices.listen((n) => notices.add(n.text));
      addTearDown(sub.cancel);
      final id = addAudioSong(w);
      await m.refreshAiHelpers();
      await m.open(id);
      expect(m.sheet, isNotNull);
      expect(m.analysis?.chords, isNotEmpty);

      final coach = m.askGuitarCoach('Which capo?');
      await _until(() => w.ai.prompts.isNotEmpty);
      expect(m.askingCoach, isTrue);

      await m.askTips();
      await m.askCheck();
      await m.askAiForSong('Jolene – Dolly Parton');
      await Future<void>.delayed(Duration.zero);
      expect(m.askingAi, isFalse);
      expect(m.job, isNull, reason: 'no song look-up job beside the coach question');
      expect(notices.where((n) => n == _taken), hasLength(3));
      await coach;
      expect(w.ai.prompts, hasLength(1), reason: 'only the coach question reached the helper');
      expect(m.coachError, isNull, reason: 'the refused requests never cancelled the running one');
    });

    test('tips running: a coach question is refused and the last answer stays', () async {
      final w = testServices(ai: FakeAnswers(const ['{"strumming":"D DU","tips":[]}'], delay: const Duration(milliseconds: 300)));
      final m = ChordsModel(w.services);
      addTearDown(m.dispose);
      final notices = <String>[];
      final sub = m.notices.listen((n) => notices.add(n.text));
      addTearDown(sub.cancel);
      final id = addAudioSong(w);
      await m.refreshAiHelpers();
      await m.open(id);
      final tips = m.askTips();
      await _until(() => w.ai.prompts.isNotEmpty);
      await m.askGuitarCoach('Which capo?');
      expect(m.askingCoach, isFalse);
      expect(m.coachQuestion, isNull);
      expect(notices, contains(_taken));
      await tips;
      expect(w.ai.prompts, hasLength(1));
    });
  });

  test('a reanalysis cancelled between the load and the analysis analyses and writes nothing', () async {
    final engine = _LoadHookEngine();
    final w = testServices(engine: engine);
    final m = ChordsModel(w.services);
    addTearDown(m.dispose);
    final id = addAudioSong(w);
    final before = w.library.readAnalysis(id)?.toJson().toString();
    engine.afterLoad = () => unawaited(m.cancelImport());
    engine.calls.clear();
    await m.reanalyse(id);
    expect(engine.calls.where((c) => c.startsWith('load')), hasLength(1));
    expect(engine.calls, isNot(contains('analyse')));
    expect(w.library.readAnalysis(id)?.toJson().toString(), before);
    await _until(() => m.job == null);
  });

  testWidgets('the Sheet page AI menu rests tips and the chord check while a coach question runs', (tester) async {
    late String id;
    final w = await openWindow(
      tester,
      ai: FakeAnswers(const [_coachAnswer], delay: const Duration(milliseconds: 400)),
      before: (w) => id = addAudioSong(w),
    );
    await tester.pumpAndSettle();
    final model = w.state(tester).model;
    final home = w.state(tester).home.currentState!;
    await tester.runAsync(() async {
      await model.refreshAiHelpers();
      await model.open(id);
    });
    home.open(Section.sheet);
    await tester.pumpAndSettle();
    final coach = model.askGuitarCoach('Which capo?');
    await tester.pump(const Duration(milliseconds: 50));
    expect(model.askingCoach, isTrue);
    await tester.tap(find.byKey(const ValueKey('sheet-ai')));
    await tester.pump();
    expect(tester.widget<MenuItemButton>(find.byKey(const ValueKey('ai-tips'))).onPressed, isNull);
    expect(tester.widget<MenuItemButton>(find.byKey(const ValueKey('ai-check'))).onPressed, isNull);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.runAsync(() => coach);
    await tester.pumpAndSettle();
    // done: both are offered again
    if (find.byKey(const ValueKey('ai-tips')).evaluate().isEmpty) {
      await tester.tap(find.byKey(const ValueKey('sheet-ai')));
      await tester.pumpAndSettle();
    }
    expect(tester.widget<MenuItemButton>(find.byKey(const ValueKey('ai-tips'))).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the Ask AI composer rests while tips (started on the Sheet page) run', (tester) async {
    late String id;
    final w = await openWindow(
      tester,
      ai: FakeAnswers(const ['{"strumming":"D DU","tips":[]}'], delay: const Duration(milliseconds: 400)),
      before: (w) => id = addAudioSong(w),
    );
    await tester.pumpAndSettle();
    final model = w.state(tester).model;
    final home = w.state(tester).home.currentState!;
    await tester.runAsync(() async {
      await model.refreshAiHelpers();
      await model.open(id);
    });
    home.openAskAi(category: 'chords');
    await tester.pumpAndSettle();
    final tips = model.askTips();
    await tester.pump(const Duration(milliseconds: 50));
    expect(model.askingAi, isTrue);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('ask-ai-field'))).enabled, isFalse);
    final send = find.byKey(const ValueKey('ask-ai-send'));
    expect(tester.widget<ButtonStyleButton>(send).onPressed, isNull);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.runAsync(() => tips);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byKey(const ValueKey('ask-ai-field'))).enabled, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Ask AI open on a coach category follows a song look-up started from outside', (tester) async {
    final w = await openWindow(tester, ai: FakeAnswers(const [_songAnswer], delay: const Duration(milliseconds: 400)));
    await tester.pumpAndSettle();
    final model = w.state(tester).model;
    final home = w.state(tester).home.currentState!;
    await tester.runAsync(model.refreshAiHelpers);
    home.openAskAi(category: 'chords');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ask-category-card-chords')), findsOneWidget);
    // e.g. the Library's lingering "Ask AI" notice action
    final lookUp = model.askAiForSong('Jolene – Dolly Parton');
    await tester.pump(const Duration(milliseconds: 50));
    expect(model.job?.stage, 'ai');
    expect(find.byKey(const ValueKey('ask-category-card-songs')), findsOneWidget);
    expect(find.byKey(const ValueKey('ask-ai-cancel')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ask-ai-cancel')));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.runAsync(() => lookUp);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
