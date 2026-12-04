// 1.7.8 (Omarchy Chords marketplace review #16363, round 2, ported): Ollama is never "local", one
// request per question, one order for every pick.
// - isLocalHelperId: llama: / lmstudio: only; an Ollama model is listed with ollamaNote, local false.
// - automaticOrder / readyHelperIds / chooseAskHelper: AI agents, then llama-server / LM Studio,
//   Ollama last, whatever order the helpers came in (every combination).
// - AskRunner: a 503 (or any failure) is an error after exactly one request, never a resend; a
//   model server that is down is an error ("Ollama is not running"), nothing is started.
import 'dart:convert';
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:maprisma_chords_core/src/ai/ask_ai.dart' show ollamaHelperState, ollamaNote;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _answer = '{"key":"G","sections":[{"name":"Verse","bars":["G","C","D"]}]}';
const _agent = {'id': 'claude', 'name': 'Claude Code', 'signed_in': true};
const _llama = {'id': 'llama:gemma', 'name': 'llama.cpp · gemma', 'signed_in': true, 'local': true};
const _lmstudio = {'id': 'lmstudio:qwen', 'name': 'LM Studio · qwen', 'signed_in': true, 'local': true};
const _ollama = {'id': 'ollama:llama3.2', 'name': 'Ollama · llama3.2', 'signed_in': true, 'local': false};

/// Every ordering of [items].
List<List<T>> _permutations<T>(List<T> items) => items.length <= 1
    ? [items]
    : [
        for (var i = 0; i < items.length; i++)
          for (final rest in _permutations([...items.sublist(0, i), ...items.sublist(i + 1)])) [items[i], ...rest],
      ];

/// A fake model server on loopback: /api/show answers a local model, every chat request [status];
/// [paths] records what was requested.
Future<AskRunner> _server(int status, List<String> paths, {bool? Function(int)? trusted}) async {
  final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(srv.close);
  srv.listen((s) {
    final got = <int>[];
    s.listen((d) {
      got.addAll(d);
      final text = utf8.decode(got, allowMalformed: true);
      final split = text.indexOf('\r\n\r\n');
      if (split < 0) return;
      final length = RegExp(r'Content-Length: (\d+)').firstMatch(text)?.group(1);
      if (length != null && utf8.encode(text.substring(split + 4)).length < int.parse(length)) return;
      final path = text.split(' ')[1];
      paths.add(path);
      if (path == '/api/show') {
        s.add(utf8.encode('HTTP/1.0 200 OK\r\n\r\n${jsonEncode({
          'details': {'format': 'gguf'},
        })}'));
      } else {
        s.add(utf8.encode('HTTP/1.0 $status Status\r\n\r\n{"error":"loading model"}'));
      }
      s.destroy();
    }, onError: (_) {}, cancelOnError: true);
  });
  return AskRunner(
    home: '/nonexistent',
    environment: const {},
    debugLocalLlmPort: srv.port,
    debugPortIsTrusted: trusted ?? (_) => true,
  );
}

void main() {
  group('Ollama is never local', () {
    test('1.7.9: every model server by its address, an agent by its name only', () {
      expect(modelServerAddress('llama:gemma'), '127.0.0.1:8080');
      expect(modelServerAddress('lmstudio:qwen'), '127.0.0.1:1234');
      expect(modelServerAddress('ollama:llama3.2'), '127.0.0.1:11434');
      for (final id in ['claude', 'codex', 'pi', 'gemini']) {
        expect(modelServerAddress(id), isNull, reason: id);
      }
      expect(ollamaNote, isNot(contains('local')));
    });

    test('ids', () {
      expect(isLocalHelperId('llama:gemma'), isTrue);
      expect(isLocalHelperId('lmstudio:qwen'), isTrue);
      expect(isLocalHelperId('ollama:llama3.2'), isFalse);
      expect(isOllamaHelperId('ollama:llama3.2'), isTrue);
      expect(isOllamaHelperId('llama:gemma'), isFalse);
      expect([for (final id in ['claude', 'pi', 'llama:a', 'lmstudio:b', 'ollama:c']) helperTier(id)], [0, 0, 1, 1, 2]);
    });

    test('a usable Ollama model is listed as not local, with the honest note', () {
      final s = ollamaHelperState('qwen3', {'name': 'qwen3', 'details': {'format': 'gguf'}});
      expect(s['local'], isFalse);
      expect(s['signed_in'], isTrue);
      expect(s['kind'], 'ollama');
      expect(s['note'], ollamaNote);
      expect('${s['note']}', isNot(contains('local model')));
      final cloud = ollamaHelperState('mybig', {'name': 'mybig', 'remote_host': 'https://ollama.com:443'});
      expect(cloud['signed_in'], isFalse);
      expect(cloud['local'], isFalse);
      expect(cloud['kind'], 'cloud');
    });
  });

  group('one order for every pick', () {
    test('automaticOrder: agents, llama-server / LM Studio, Ollama last; stable within a tier', () {
      final ordered = automaticOrder([
        _ollama,
        _lmstudio,
        {'id': 'codex', 'signed_in': true},
        _llama,
        _agent,
        {'name': 'no id'},
      ]);
      expect([for (final s in ordered) s['id']], ['codex', 'claude', 'lmstudio:qwen', 'llama:gemma', 'ollama:llama3.2']);
    });

    test('every combination and order of ready helpers: Automatic picks the same one everywhere', () {
      const all = [_agent, _llama, _lmstudio, _ollama];
      for (var mask = 1; mask < 16; mask++) {
        final subset = [for (var i = 0; i < 4; i++) if (mask & (1 << i) != 0) all[i]];
        for (final perm in _permutations(subset)) {
          final ids = [for (final s in perm) s['id'] as String];
          // the first helper of the best tier present, in the order the helpers came in
          final best = ids.map(helperTier).reduce((a, b) => a < b ? a : b);
          final expected = ids.firstWhere((id) => helperTier(id) == best);
          expect(readyHelperIds(perm).first, expected, reason: 'the listed order: $ids');
          expect(chooseAskHelper(ready: readyHelperIds(perm)).use, expected, reason: 'the core: $ids');
          expect(chooseAskHelper(ready: ids).use, expected, reason: 'any order: $ids');
          expect(chooseAskHelper(ready: ids, sharedChoice: 'auto').use, expected, reason: '$ids');
        }
      }
    });

    test('ChordsAi Automatic: Ollama only when no agent and no llama-server / LM Studio is ready', () async {
      final tmp = Directory.systemTemp.createTempSync('chords-178-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      Future<String> pick(List<Map<String, dynamic>> states) async {
        final used = <String>[];
        await ChordsAi(
          sharedSettingsFile: p.join(tmp.path, 'settings.json'),
          helperOverride: () => null,
          statesOverride: () async => states,
          askOverride: (id, prompt) async {
            used.add(id);
            return _answer;
          },
        ).lookupSong(title: 'Jolene');
        return used.single;
      }

      expect(await pick([_ollama, _lmstudio]), 'lmstudio:qwen');
      expect(await pick([_ollama, _llama, _agent]), 'claude');
      expect(await pick([_ollama]), 'ollama:llama3.2');
    });

    test('Ollama shown as local is a changed helper: nothing is sent', () async {
      final tmp = Directory.systemTemp.createTempSync('chords-178-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final used = <String>[];
      final ai = ChordsAi(
        sharedSettingsFile: p.join(tmp.path, 'settings.json'),
        helperOverride: () => null,
        statesOverride: () async => [_ollama],
        askOverride: (id, prompt) async {
          used.add(id);
          return _answer;
        },
      );
      await expectLater(
        ai.lookupSong(title: 'Jolene', shown: const ShownHelper('ollama:llama3.2', local: true)),
        throwsA(isA<HelperChanged>()),
      );
      expect(used, isEmpty);
      await ai.lookupSong(title: 'Jolene', shown: const ShownHelper('ollama:llama3.2', local: false));
      expect(used, ['ollama:llama3.2']);
    });
  });

  group('one request per question', () {
    test('Ollama answering 503: an error after one /api/chat, never a resend', () async {
      final paths = <String>[];
      final runner = await _server(503, paths);
      // 1.7.9: the server's own name in the error, never "local LLM"
      await expectLater(runner.run('ollama:qwen3', 'hi'), throwsA(isA<AskError>().having((e) => e.message, 'message', 'Ollama returned HTTP 503')));
      expect(paths, ['/api/show', '/api/chat']);
    });

    test('llama-server / LM Studio answering 503 or 500: one request', () async {
      for (final (id, status) in [('llama:gemma', 503), ('lmstudio:qwen', 500)]) {
        final paths = <String>[];
        final runner = await _server(status, paths);
        await expectLater(
          runner.run(id, 'hi'),
          throwsA(isA<AskError>().having((e) => e.message, 'message', '${id.startsWith('llama:') ? 'llama-server' : 'LM Studio'} returned HTTP $status')),
          reason: id,
        );
        expect(paths, ['/v1/chat/completions'], reason: id);
      }
    });

    test('a model server that is down is an error; nothing is started or sent', () async {
      final paths = <String>[];
      final down = await _server(200, paths, trusted: (_) => null);
      await expectLater(down.run('ollama:qwen3', 'hi'), throwsA(isA<AskError>().having((e) => e.message, 'message', 'Ollama is not running')));
      await expectLater(down.run('lmstudio:qwen', 'hi'), throwsA(isA<AskError>().having((e) => e.message, 'message', 'LM Studio is not running')));
      await expectLater(down.run('llama:gemma', 'hi'), throwsA(isA<AskError>().having((e) => e.message, 'message', 'llama-server is not running')));
      final foreign = await _server(200, paths, trusted: (_) => false);
      await expectLater(foreign.run('ollama:qwen3', 'hi'), throwsA(isA<AskError>().having((e) => e.message, 'message', contains('is not your model server'))));
      expect(paths, isEmpty);
    });
  });
}
