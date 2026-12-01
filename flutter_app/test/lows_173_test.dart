// 1.7.3: the Lows of the agy reviews of 2026-12-01 — the window torn down during an import
// (not only an AI one), a cancelled second coach question, and the Ask AI category while a
// request runs.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

void main() {
  group('the window closes during a non-AI import', () {
    Future<void> closeDuring({String? failLoad}) async {
      final engine = TestEngine(stepTime: const Duration(milliseconds: 60), loadSteps: 4, failLoad: failLoad);
      final w = testServices(engine: engine);
      final m = ChordsModel(w.services);
      final src = File('${w.dir.path}/Tune.mp3')..writeAsBytesSync(List.filled(32, 7));
      final done = m.importFile(src.path);
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(m.busy, isTrue);
      m.dispose();
      // the import's later steps (load, analyse, the error path) never notify a disposed model
      await done;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(w.library.list(), isEmpty, reason: 'the half-made song goes, as with Cancel');
      expect(engine.calls, isNot(contains('analyse')), reason: 'nothing is analysed for a closed window');
    }

    test('a load that finishes afterwards', () => closeDuring());
    test('a load that fails afterwards (the engine was disposed)', () => closeDuring(failLoad: 'disposed'));

    test('a recording running when the window closes', () async {
      final w = testServices(engine: TestEngine());
      final m = ChordsModel(w.services);
      await m.startListening();
      expect(m.job?.listening, isTrue);
      m.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(w.library.list(), isEmpty);
    });
  });

  group('coach answers belong to their question', () {
    late ChordsTest w;
    late ChordsModel m;
    setUp(() {
      w = testServices(
        ai: FakeAnswers(
          const ['{"answer":"First answer.","tips":[]}', '{"answer":"Second answer.","tips":[]}'],
          delay: const Duration(milliseconds: 150),
        ),
      );
      m = ChordsModel(w.services);
      addTearDown(m.dispose);
    });

    /// The first question answered, the second running: its future.
    Future<({Future<void> running})> askFirstThenSecond() async {
      await m.refreshAiHelpers();
      await m.askGuitarCoach('First question?');
      expect(m.coachAnswer?.answer, 'First answer.');
      final second = m.askGuitarCoach('Second question?');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(m.askingCoach, isTrue);
      expect(m.coachQuestion, 'Second question?');
      expect(m.coachAnswer, isNull, reason: 'the first answer is not shown under the second question');
      return (running: second);
    }

    test('Cancel of the second question shows no earlier answer', () async {
      final second = (await askFirstThenSecond()).running;
      m.cancelCoach();
      await second;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(m.askingCoach, isFalse);
      expect(m.coachAnswer, isNull);
    });

    test('Ask AI switched off during the second question shows no earlier answer', () async {
      final second = (await askFirstThenSecond()).running;
      w.services.settings.set('ai_enabled', false);
      m.aiSettingsChanged('ai_enabled');
      await second;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(m.coachAnswer, isNull);
    });
  });

  group('Ask AI category while a request runs', () {
    ChoiceChip chip(WidgetTester tester, String id) => tester.widget<ChoiceChip>(find.byKey(ValueKey('ask-category-$id')));

    testWidgets('a coach question: no other category, the trigger keeps it, Cancel stays', (tester) async {
      final ai = FakeAnswers(const ['{"answer":"Hold it loosely.","tips":[]}'], delay: const Duration(milliseconds: 400));
      final w = await openWindow(tester, ai: ai);
      await tester.pumpAndSettle();
      final home = w.state(tester).home.currentState!;
      home.open(Section.askAi);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ask-category-rhythm')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('ask-ai-field')), 'A groove for this?');
      await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(w.state(tester).model.askingCoach, isTrue);
      expect(chip(tester, 'songs').onSelected, isNull);
      expect(chip(tester, 'chords').onSelected, isNull);
      expect(chip(tester, 'rhythm').onSelected, isNotNull, reason: 'the running category itself stays');

      // another page asks for the song look-up meanwhile: the page stays on the running question
      home.openAskAi(prompt: 'Jolene – Dolly Parton', category: 'songs');
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const ValueKey('ask-category-card-rhythm')), findsOneWidget);
      expect(find.byKey(const ValueKey('ask-ai-cancel')), findsOneWidget);
      expect(tester.widget<TextField>(find.byKey(const ValueKey('ask-ai-field'))).controller!.text, 'A groove for this?',
          reason: 'a prompt meant for another category is not put into the field');

      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(chip(tester, 'songs').onSelected, isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a song look-up: no coach category while it runs', (tester) async {
      final ai = FakeAnswers(const ['{"key":"Am","sections":[{"name":"Verse","bars":["Am","C"]}]}'], delay: const Duration(milliseconds: 400));
      final w = await openWindow(tester, ai: ai);
      await tester.pumpAndSettle();
      final home = w.state(tester).home.currentState!;
      home.open(Section.askAi);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ask-category-songs')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('ask-ai-field')), 'Jolene – Dolly Parton');
      await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(w.state(tester).model.job?.stage, 'ai');
      for (final id in ['chords', 'rhythm', 'practice']) {
        if (find.byKey(ValueKey('ask-category-$id')).evaluate().isEmpty) continue;
        expect(chip(tester, id).onSelected, isNull, reason: id);
      }
      expect(find.byKey(const ValueKey('ask-ai-cancel')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ask-ai-cancel')));
      await tester.pumpAndSettle();
      expect(chip(tester, 'chords').onSelected, isNotNull);
      expect(tester.takeException(), isNull);
    });
  });
}
