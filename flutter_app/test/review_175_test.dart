// 1.7.5: marketplace review #16363 of the Chords plugin (1.4.5), ported — a chosen AI helper that
// is not available is never replaced by another one, a question goes only to the helper the
// window showed, and YouTube is searched only on a click whose button says what it sends.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_core_kit/ai.dart' show sharedAiSettingsFile, writeSharedHelper;

import 'helpers.dart';

const _song = '{"key":"Am","sections":[{"name":"Verse","bars":["Am","C"]}]}';
const _cloud = {'id': 'claude', 'name': 'Claude Code', 'signed_in': true, 'installed': true, 'local': false};
const _localDown = {'id': 'ollama:llama3.2', 'name': 'Ollama · llama3.2', 'signed_in': false, 'installed': true, 'local': true};
const _localUp = {'id': 'ollama:llama3.2', 'name': 'Ollama · llama3.2', 'signed_in': true, 'installed': true, 'local': true};
// 1.7.8: only llama-server / LM Studio are local (Ollama can forward to a cloud model)
const _llamaUp = {'id': 'llama:gemma', 'name': 'llama.cpp · gemma', 'signed_in': true, 'installed': true, 'local': true};

void main() {
  group('a chosen helper that is not available', () {
    test('is never replaced by a signed-in cloud agent: nothing is sent', () async {
      final ai = FakeAnswers(const [_song], helpers: const [_cloud, _localDown]);
      final w = testServices(settings: {'ai_helper': 'ollama:llama3.2'}, ai: ai);
      final m = ChordsModel(w.services);
      addTearDown(m.dispose);
      final notices = <String>[];
      final sub = m.notices.listen((n) => notices.add(n.text));
      addTearDown(sub.cancel);
      await m.refreshAiHelpers();
      expect(m.aiHelperInUse, isNull, reason: 'no switch to Claude Code');
      expect(m.aiHelperUnavailable, 'Ollama · llama3.2');
      await m.askAiForSong('Jolene – Dolly Parton');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(ai.usedHelpers, isEmpty);
      expect(ai.prompts, isEmpty);
      expect(w.library.list(), isEmpty);
      expect(notices.last, 'Ollama · llama3.2 is not available. Start it or choose another helper in Settings › AI.');
    });

    test('Maprisma Settings’ choice followed: the same, no fallback', () async {
      final ai = FakeAnswers(const [_song], helpers: const [_cloud, _localDown]);
      final w = testServices(ai: ai);
      writeSharedHelper(sharedAiSettingsFile('${w.dir.path}/.config'), 'ollama:llama3.2');
      final m = ChordsModel(w.services);
      addTearDown(m.dispose);
      await m.refreshAiHelpers();
      expect(m.aiAutoHelper, isNull);
      expect(m.aiHelperUnavailable, 'Ollama · llama3.2');
      await m.askAiForSong('Jolene');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(ai.usedHelpers, isEmpty);
    });

    test('automatic (and a legacy "shared") still picks the first ready helper', () async {
      for (final choice in ['', 'shared']) {
        final ai = FakeAnswers(const [_song], helpers: const [_cloud, _localDown]);
        final w = testServices(settings: {'ai_helper': choice}, ai: ai);
        final m = ChordsModel(w.services);
        await m.refreshAiHelpers();
        expect(m.aiHelperUnavailable, isNull);
        expect(m.aiHelperInUse?['id'], 'claude');
        await m.askAiForSong('Jolene');
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(ai.usedHelpers, ['claude'], reason: choice);
        m.dispose();
      }
    });
  });

  test('the helpers changed since the window showed one: nothing is sent, the window checks again', () async {
    final helpers = <Map<String, dynamic>>[_localUp];
    final ai = FakeAnswers(const [_song], helpers: helpers);
    final w = testServices(ai: ai);
    final m = ChordsModel(w.services);
    addTearDown(m.dispose);
    final notices = <String>[];
    final sub = m.notices.listen((n) => notices.add(n.text));
    addTearDown(sub.cancel);
    await m.refreshAiHelpers();
    expect(m.aiHelperInUse?['id'], 'ollama:llama3.2', reason: 'the only helper ready');
    // an agent signed in meanwhile: Automatic would now pick it (the window keeps its own copy)
    m.aiHelpers = List.of(m.aiHelpers!);
    helpers.insert(0, _cloud);
    await m.askAiForSong('Jolene');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(ai.usedHelpers, isEmpty);
    expect(notices.last, 'The AI helper changed to Claude Code. Ask again to use it.');
    expect(m.aiHelperInUse?['id'], 'claude', reason: 'the window checked the helpers again');
    // asked again: it goes to the helper the window shows now
    await m.askAiForSong('Jolene');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(ai.usedHelpers, ['claude']);
  });

  test('Maprisma Settings’ choice changed on disk after the window showed a local helper: nothing is sent', () async {
    final ai = FakeAnswers(const [_song], helpers: const [_cloud, _llamaUp]);
    final w = testServices(ai: ai);
    final shared = sharedAiSettingsFile('${w.dir.path}/.config');
    writeSharedHelper(shared, 'llama:gemma');
    final m = ChordsModel(w.services);
    addTearDown(m.dispose);
    final notices = <String>[];
    final sub = m.notices.listen((n) => notices.add(n.text));
    addTearDown(sub.cancel);
    await m.refreshAiHelpers();
    expect(m.aiHelperInUse?['id'], 'llama:gemma');
    expect(m.aiHelperShown.local, isTrue, reason: 'the banner says the question stays on this PC');
    // switched in Maprisma Settings (another window, the CLI) without Chords redrawing
    writeSharedHelper(shared, 'claude');
    expect(m.aiHelperInUse?['id'], 'llama:gemma', reason: 'what the window shows is a snapshot, not a disk read');
    await m.askAiForSong('Jolene');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(ai.usedHelpers, isEmpty);
    expect(notices.last, 'The AI helper changed to Claude Code. Ask again to use it.');
    expect(m.aiHelperInUse?['id'], 'claude', reason: 'the banner follows after the check');
    expect(m.aiHelperShown.local, isFalse);
  });

  test('pi set up with a local model is an agent: never shown as local', () async {
    final ai = FakeAnswers(const [], helpers: const [
      {'id': 'pi', 'name': 'pi · mistral', 'signed_in': true, 'installed': true, 'local': true},
    ]);
    final w = testServices(ai: ai);
    final m = ChordsModel(w.services);
    addTearDown(m.dispose);
    await m.refreshAiHelpers();
    expect(m.aiHelperInUse?['id'], 'pi');
    expect(ChordsModel.helperIsLocal(m.aiHelperInUse!), isFalse);
    expect(m.aiHelperShown.local, isFalse);
  });

  testWidgets('the Library hint and the Ask AI page say the chosen helper is not available', (tester) async {
    final ai = FakeAnswers(const [], helpers: const [_cloud, _localDown]);
    final w = await openWindow(tester, ai: ai, settings: {'ai_helper': 'ollama:llama3.2'});
    await tester.pumpAndSettle();
    const text = 'Ollama · llama3.2 is not available. Start it or choose another helper in Settings › AI.';
    await tester.enterText(find.byKey(const ValueKey('ask-field')), 'Jolene');
    await tester.pumpAndSettle();
    expect(find.text(text), findsOneWidget);
    final before = ai.stateCalls;
    w.state(tester).home.currentState!.open(Section.askAi);
    await tester.pumpAndSettle();
    expect(ai.stateCalls, greaterThan(before), reason: 'the Ask AI page checks the helpers when it opens');
    expect(find.text(text), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the videos card says what Search YouTube sends, before and on its buttons', (tester) async {
    final ai = FakeAnswers(const [_song]);
    final w = await openWindow(tester, ai: ai);
    await tester.pumpAndSettle();
    final model = w.state(tester).model;
    await tester.runAsync(() async {
      await model.refreshAiHelpers();
      await model.askAiForSong('Jolene – Dolly Parton');
    });
    await tester.pumpAndSettle();
    w.state(tester).home.currentState!.open(Section.sheet);
    await tester.pumpAndSettle();
    const hint = 'Searches YouTube online: the song’s title and artist go to YouTube.';
    expect(find.text(hint), findsOneWidget);
    expect(find.text('Search YouTube'), findsOneWidget);
    expect(find.byWidgetPredicate((wd) => wd is Tooltip && wd.message == hint), findsWidgets);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('refresh-suggested-videos'))).tooltip, hint);
    expect(w.engine.calls.where((c) => c.startsWith('youtube_search')), isEmpty);
    expect(tester.takeException(), isNull);
  });
}
