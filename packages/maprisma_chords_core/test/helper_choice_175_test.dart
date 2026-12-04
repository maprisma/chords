// 1.7.5 (marketplace review #16363 of the Chords plugin, ported): a chosen helper that is not
// available is never replaced by another one, and an Ask bound to the helper the window showed
// sends nothing when another one would answer.
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:maprisma_chords_core/src/ai/ask_ai.dart' show hermesDefaultModel, piDefaultModel;
import 'package:maprisma_core_kit/ai.dart' show writeSharedHelper;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _answer = '{"key":"G","sections":[{"name":"Verse","bars":["G","C","D"]}]}';
const _cloud = {'id': 'claude', 'name': 'Claude Code', 'signed_in': true};
const _localDown = {'id': 'ollama:llama3.2', 'name': 'Ollama · llama3.2', 'signed_in': false};
const _localUp = {'id': 'ollama:llama3.2', 'name': 'Ollama · llama3.2', 'signed_in': true};

void main() {
  group('chooseAskHelper', () {
    test('the chosen helper or nothing', () {
      expect(chooseAskHelper(appChoice: 'llama:x', ready: ['claude']), (use: null, missing: 'llama:x'));
      expect(chooseAskHelper(appChoice: 'llama:x', ready: ['claude', 'llama:x']), (use: 'llama:x', missing: null));
      expect(chooseAskHelper(sharedChoice: 'llama:x', ready: ['claude']), (use: null, missing: 'llama:x'));
      // Chords' own choice comes before Maprisma Settings'
      expect(chooseAskHelper(appChoice: 'claude', sharedChoice: 'llama:x', ready: ['claude']), (use: 'claude', missing: null));
    });

    test('only automatic picks a helper itself (a legacy "shared" is automatic)', () {
      for (final app in [null, '', ' ', 'shared']) {
        expect(chooseAskHelper(appChoice: app, sharedChoice: 'auto', ready: ['codex', 'claude']), (use: 'codex', missing: null));
        expect(chooseAskHelper(appChoice: app, ready: const []), (use: null, missing: null));
      }
    });
  });

  group('ChordsAi', () {
    late Directory tmp;
    late String shared;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('chords-175-');
      shared = p.join(tmp.path, 'maprisma-ai', 'settings.json');
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    ChordsAi make(List<Map<String, dynamic>> states, List<String> used, {String? chosen}) => ChordsAi(
      sharedSettingsFile: shared,
      helperOverride: () => chosen,
      statesOverride: () async => states,
      askOverride: (id, prompt) async {
        used.add(id);
        return _answer;
      },
    );

    test('a chosen local LLM that is down: HelperUnavailable, the cloud agent gets nothing', () async {
      final used = <String>[];
      final ai = make([_cloud, _localDown], used, chosen: 'ollama:llama3.2');
      await expectLater(
        ai.lookupSong(title: 'Jolene'),
        throwsA(isA<HelperUnavailable>().having((e) => e.helper, 'helper', 'Ollama · llama3.2')),
      );
      // also a chosen local id that discovery does not list at all
      await expectLater(make([_cloud], used, chosen: 'llama:gemma').lookupSong(title: 'Jolene'), throwsA(isA<HelperUnavailable>()));
      expect(used, isEmpty);
    });

    test('Maprisma Settings’ choice that is down: HelperUnavailable too', () async {
      writeSharedHelper(shared, 'ollama:llama3.2');
      final used = <String>[];
      await expectLater(make([_cloud, _localDown], used).lookupSong(title: 'Jolene'), throwsA(isA<HelperUnavailable>()));
      expect(used, isEmpty);
    });

    test('bound to the helper the window showed', () async {
      final used = <String>[];
      final ai = make([_cloud, _localUp], used);
      // the window showed the local LLM, Automatic now finds the agent: nothing is sent
      await expectLater(
        ai.lookupSong(title: 'Jolene', shown: const ShownHelper('ollama:llama3.2', local: true)),
        throwsA(isA<HelperChanged>().having((e) => e.helper, 'helper', 'Claude Code')),
      );
      await expectLater(
        ai.beginnerTips(chords: [Chord.parse('G')], shown: const ShownHelper(null, local: false)),
        throwsA(isA<HelperChanged>()),
      );
      expect(used, isEmpty);
      await ai.lookupSong(title: 'Jolene', shown: const ShownHelper('claude', local: false));
      // not bound (scripts, the CLI): the helper found is used
      await ai.lookupSong(title: 'Jolene');
      expect(used, ['claude', 'claude']);
    });

    test('the same id shown as local but not local now (or the reverse): nothing is sent', () async {
      final used = <String>[];
      final ai = make([_cloud], used, chosen: 'claude');
      await expectLater(
        ai.lookupSong(title: 'Jolene', shown: const ShownHelper('claude', local: true)),
        throwsA(isA<HelperChanged>()),
      );
      expect(used, isEmpty);
    });

    test('a stopped local server is named as the window names it', () async {
      final used = <String>[];
      await expectLater(
        make([_cloud], used, chosen: 'ollama:llama3.2').lookupSong(title: 'Jolene'),
        throwsA(isA<HelperUnavailable>().having((e) => e.helper, 'helper', 'Ollama · llama3.2')),
      );
    });
  });

  group('agents are never local', () {
    late Directory home;
    setUp(() => home = Directory.systemTemp.createTempSync('chords-175-home-'));
    tearDown(() => home.deleteSync(recursive: true));

    test('only llama: / lmstudio: ids are local (1.7.8: Ollama is not)', () {
      for (final id in ['llama:gemma', 'lmstudio:qwen']) {
        expect(isLocalHelperId(id), isTrue, reason: id);
      }
      for (final id in ['ollama:llama3.2', 'pi', 'hermes', 'claude', 'codex', 'pi:local/mistral', 'gemini']) {
        expect(isLocalHelperId(id), isFalse, reason: id);
      }
    });

    test('pi and Hermes set up with a loopback model: their model in the label only', () async {
      Directory(p.join(home.path, '.pi/agent')).createSync(recursive: true);
      File(p.join(home.path, '.pi/agent/settings.json')).writeAsStringSync('{"defaultProvider":"local","defaultModel":"mistral"}');
      File(p.join(home.path, '.pi/agent/models.json'))
          .writeAsStringSync('{"providers":{"local":{"baseUrl":"http://127.0.0.1:8080/v1","models":[{"id":"mistral"}]}}}');
      Directory(p.join(home.path, '.hermes')).createSync(recursive: true);
      File(p.join(home.path, '.hermes/config.yaml'))
          .writeAsStringSync('model:\n  default: qwen\n  provider: local\nproviders:\n  local:\n    api: http://127.0.0.1:11434/v1\n');
      expect(piDefaultModel(home.path), 'mistral');
      expect(hermesDefaultModel(home.path), 'qwen');
      final bin = Directory(p.join(home.path, 'bin'))..createSync();
      for (final name in ['pi', 'hermes']) {
        final f = File(p.join(bin.path, name))..writeAsStringSync('#!/bin/sh\n');
        await Process.run('chmod', ['755', f.path]);
      }
      final states = await helperStates(home.path, {'HOME': home.path, 'PATH': bin.path});
      final pi = states.firstWhere((s) => s['id'] == 'pi');
      final hermes = states.firstWhere((s) => s['id'] == 'hermes');
      expect(pi['name'], 'pi · mistral');
      expect(hermes['name'], 'Hermes · qwen');
      expect([pi['local'], hermes['local']], [false, false]);
      // no sign-in files: not ready, whatever model they point at
      expect([pi['signed_in'], hermes['signed_in']], [false, false]);
      expect(states.where((s) => '${s['id']}'.startsWith('pi:')), isEmpty);
    });
  });
}
