// 1.7.7: an Ollama model that runs in the cloud through the local daemon is never shown as "on
// this PC" and never asked (Omarchy Chords marketplace review #16363, the same rule here).
// - ollamaShowIsLocal: only an /api/show answer with its details and no remote_* field, for a name
//   without a "cloud" part, is local; everything else fails closed.
// - AskRunner.run: an `ollama:<model>` that /api/show does not show as local raises HelperNotLocal
//   and /api/chat is never requested.
import 'dart:convert';
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:maprisma_chords_core/src/ai/ask_ai.dart' show ollamaCloudName, ollamaRemoteEntry, ollamaShowIsLocal;
import 'package:test/test.dart';

const _localShow = {
  'modelfile': 'FROM x',
  'details': {'format': 'gguf', 'family': 'qwen3'},
};
const _cloudShow = {
  'details': {'format': '', 'family': 'gptoss'},
  'remote_model': 'gpt-oss:120b',
  'remote_host': 'https://ollama.com:443',
};

/// A fake Ollama on loopback: answers /api/show with [show] (null: HTTP 404) and /api/chat with
/// "G C D"; [paths] records what was requested.
Future<AskRunner> _ollama(Map<String, Object?>? show, List<String> paths) async {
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
        s.add(utf8.encode(show == null ? 'HTTP/1.0 404 Not Found\r\n\r\n{}' : 'HTTP/1.0 200 OK\r\n\r\n${jsonEncode(show)}'));
      } else {
        s.add(utf8.encode('HTTP/1.0 200 OK\r\n\r\n${jsonEncode({
          'message': {'content': 'G C D'},
        })}'));
      }
      s.destroy();
    }, onError: (_) {}, cancelOnError: true);
  });
  return AskRunner(home: '/nonexistent', environment: const {}, debugLocalLlmPort: srv.port, debugPortIsTrusted: (_) => true);
}

void main() {
  group('ollamaShowIsLocal', () {
    test('a local model with its details is local', () {
      expect(ollamaShowIsLocal('qwen3:8b', _localShow), isTrue);
      expect(ollamaShowIsLocal('qwen3', {..._localShow, 'remote_host': ''}), isTrue);
    });

    test('cloud names, remote fields and odd answers are not', () {
      for (final name in ['gpt-oss:120b-cloud', 'glm-4.6:cloud', 'kimi-k2:1t-cloud', 'Qwen3-Coder:480B-CLOUD', 'cloud']) {
        expect(ollamaCloudName(name), isTrue, reason: name);
        expect(ollamaShowIsLocal(name, _localShow), isFalse, reason: name);
      }
      expect(ollamaCloudName('wordcloudy:7b'), isFalse, reason: 'only a whole "cloud" part counts');
      for (final show in <Object?>[
        _cloudShow,
        {..._localShow, 'remote_model': 'big'},
        {
          'details': {'format': 'gguf', 'remote_host': 'h'},
        },
        {'modelfile': 'FROM x'},
        null,
        const <Object?>[],
        'text',
      ]) {
        expect(ollamaShowIsLocal('mine', show), isFalse, reason: '$show');
      }
      expect(ollamaShowIsLocal('', _localShow), isFalse);
      expect(ollamaRemoteEntry({'name': 'mybig', 'remote_host': 'https://ollama.com:443'}), isTrue);
      expect(ollamaRemoteEntry({'name': 'qwen3'}), isFalse);
      expect(ollamaRemoteEntry(null), isFalse);
    });
  });

  group('AskRunner checks the exact Ollama model before sending', () {
    test('a cloud model is refused and never sent', () async {
      final paths = <String>[];
      final runner = await _ollama(_cloudShow, paths);
      await expectLater(
        runner.run('ollama:mybig', 'hi'),
        throwsA(isA<HelperNotLocal>().having((e) => e.helper, 'helper', 'Ollama · mybig')),
      );
      expect(paths, ['/api/show']);
    });

    test('a failed check is refused and never sent', () async {
      final paths = <String>[];
      final runner = await _ollama(null, paths);
      await expectLater(runner.run('ollama:qwen3', 'hi'), throwsA(isA<HelperUnavailable>()));
      expect(paths, ['/api/show']);
    });

    test('a cloud name is refused without asking the server', () async {
      final paths = <String>[];
      final runner = await _ollama(_localShow, paths);
      await expectLater(runner.run('ollama:gpt-oss:120b-cloud', 'hi'), throwsA(isA<HelperNotLocal>()));
      expect(paths, isNot(contains('/api/chat')));
    });

    test('a local model is asked', () async {
      final paths = <String>[];
      final runner = await _ollama(_localShow, paths);
      expect(await runner.run('ollama:qwen3', 'hi'), 'G C D');
      expect(paths, ['/api/show', '/api/chat']);
    });
  });
}
