// Only llama.cpp models that can load become helpers: a llama.cpp router lists every models.ini
// [preset] in /v1/models also without a GGUF file. Such a list gives one not-ready row (the window
// says "llama.cpp is running — no models in … yet."), never a `llama:<id>` helper, so Automatic
// skips llama.cpp. No real llama-server: the /v1/models `data` is passed in.
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:test/test.dart';

Map<String, dynamic> _preset(String id) => {
  'id': id,
  'source': 'preset',
  'status': {'value': 'unloaded', 'args': ['--ctx-size', '8192', '--alias', id]},
};

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('chords-llama-'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('preset-only rows: no llama helper, one not-ready row with the models folder (~ for home)', () {
    final home = '${tmp.path}/home';
    final config = '$home/.config';
    Directory('$config/llama.cpp').createSync(recursive: true);
    File('$config/llama.cpp/server.env').writeAsStringSync('LLAMA_ARG_MODELS_DIR=~/models\n');
    final rows = llamaServerHelpers([_preset('gemma'), _preset('qwen')], environment: {'HOME': home}, configHome: config);
    expect(rows, hasLength(1));
    expect(rows.single['no_models'], isTrue);
    expect(rows.single['signed_in'], isFalse);
    expect(rows.single['models_dir'], '~/models');
    expect(readyHelperIds(rows), isEmpty);
    // Automatic has nothing from llama.cpp to pick
    expect(chooseAskHelper(appChoice: null, sharedChoice: null, ready: readyHelperIds(rows)).use, isNull);
  });

  test('no server.env: the models folder is empty (the window says "its model folder")', () {
    final rows = llamaServerHelpers([_preset('gemma')], environment: {'HOME': '${tmp.path}/none'}, configHome: '${tmp.path}/none');
    expect(rows.single['models_dir'], '');
  });

  test('a models_dir row becomes a ready helper; presets beside it are left out', () {
    final rows = llamaServerHelpers([
      _preset('preset-only'),
      {
        'id': 'gemma',
        'source': 'models_dir',
        'status': {'value': 'unloaded', 'args': ['--model', '/m/gemma.gguf']},
      },
    ], environment: {'HOME': tmp.path}, configHome: tmp.path);
    expect([for (final r in rows) r['id']], ['llama:gemma']);
    expect(readyHelperIds(rows), ['llama:gemma']);
    expect(rows.any((r) => r['no_models'] == true), isFalse);
  });

  test('a single-model server (no status) is a helper; an empty list gives nothing', () {
    expect([for (final r in llamaServerHelpers([{'id': 'one'}])) r['id']], ['llama:one']);
    expect(llamaServerHelpers(const []), isEmpty);
    expect(llamaServerHelpers(null), isEmpty);
  });
}
