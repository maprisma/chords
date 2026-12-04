// maprisma-kit v0.3.4: a catalog helper gets the question only on stdin (never in argv), and a
// stream-json helper (agy) gets one NDJSON user message and answers with a final result event.
import 'dart:convert';
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:maprisma_core_kit/ai.dart' as kit;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _question = 'Which chords fit SECRET-QUESTION-42?';

void main() {
  late Directory t;
  late Directory bin;
  late AskRunner runner;
  final savedCatalog = kit.systemHelpersCatalog;

  /// A helper script that records its argv and stdin next to the test, then prints [reply].
  void fake(String name, String reply) {
    final cat = whichCommand('cat')!;
    final script = File(p.join(bin.path, name))
      ..writeAsStringSync(
        '#!/bin/sh\n'
        'printf "%s\\n" "\$@" > "${t.path}/$name.argv"\n'
        '"$cat" > "${t.path}/$name.stdin"\n'
        "printf '%s' '$reply'\n",
      );
    Process.runSync('chmod', ['755', script.path]);
  }

  setUp(() {
    t = Directory.systemTemp.createTempSync('chords-kit034-');
    bin = Directory(p.join(t.path, 'bin'))..createSync();
    final catalog = File(p.join(t.path, 'helpers.json'))
      ..writeAsStringSync(
        jsonEncode({
          'version': 999,
          'helpers': [
            {
              'id': 'fakeplain',
              'command': 'fakeplain',
              'ask': {
                'argv': ['fakeplain', '-p', '--quiet'],
                'stdin': true,
              },
            },
            {
              'id': 'fakeagy',
              'command': 'fakeagy',
              'ask': {
                'argv': ['fakeagy', '--input-format', 'stream-json', '--output-format', 'stream-json'],
                'stdin': true,
              },
            },
            // an old (v3) entry with the prompt in argv is dropped by the kit's parser
            {
              'id': 'fakeargv',
              'command': 'fakeargv',
              'ask': {
                'argv': ['fakeargv', '-p', '{prompt}'],
              },
            },
          ],
        }),
      );
    kit.systemHelpersCatalog = catalog.path;
    runner = AskRunner(home: t.path, environment: {'PATH': '${bin.path}:/usr/bin:/bin', 'HOME': t.path});
  });

  tearDown(() {
    kit.systemHelpersCatalog = savedCatalog;
    if (t.existsSync()) t.deleteSync(recursive: true);
  });

  bool canRun() => whichCommand('setsid') != null && whichCommand('prlimit') != null;

  test('a catalog helper never gets the question in argv, only on stdin', () async {
    if (!canRun()) return;
    await expectLater(
      runner.run('fakeargv', _question),
      throwsA(isA<AskError>().having((e) => e.message, 'message', 'unknown helper')),
    );
    fake('fakeplain', 'G C D');
    expect(await runner.run('fakeplain', _question), 'G C D');
    final argv = File(p.join(t.path, 'fakeplain.argv')).readAsStringSync();
    expect(argv, isNot(contains('SECRET-QUESTION-42')));
    expect(argv.trim().split('\n'), ['-p', '--quiet']);
    expect(File(p.join(t.path, 'fakeplain.stdin')).readAsStringSync(), _question);
  });

  test('an agy-format helper gets one NDJSON message on stdin and its result event is the answer', () async {
    if (!canRun()) return;
    final result = jsonEncode({
      'event': 'result',
      'result': {'status': 'SUCCESS', 'response': 'Am F C G'},
    });
    fake('fakeagy', '{"event":"start"}\n$result\n');
    expect(await runner.run('fakeagy', _question), 'Am F C G');
    expect(File(p.join(t.path, 'fakeagy.argv')).readAsStringSync(), isNot(contains('SECRET-QUESTION-42')));
    final stdin = File(p.join(t.path, 'fakeagy.stdin')).readAsStringSync();
    expect(stdin.endsWith('\n'), isTrue);
    expect(stdin.trim().split('\n'), hasLength(1));
    final message = jsonDecode(stdin) as Map;
    expect(message['event'], 'user');
    expect(message['message']['content'][0]['text'], _question);

    // agy's own error, and output without a result event, are helper failures
    final failed = jsonEncode({
      'event': 'result',
      'result': {'status': 'ERROR', 'error': 'quota exceeded'},
    });
    fake('fakeagy', '$failed\n');
    await expectLater(
      runner.run('fakeagy', _question),
      throwsA(isA<AskError>().having((e) => e.message, 'message', 'quota exceeded')),
    );
    fake('fakeagy', 'plain text, no events');
    await expectLater(
      runner.run('fakeagy', _question),
      throwsA(isA<AskError>().having((e) => e.message, 'message', 'no answer')),
    );
  });
}
