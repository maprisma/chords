// maprisma-kit v0.3.5 (1.7.15): GitHub Copilot from the kit catalog also gets --deny-tool=read and
// --disable-builtin-mcps (as the Chords plugin's plugin_ai d4da9b8), and an installed helpers.json of
// Maprisma 2.2.5 or older (catalog version 6, without those flags) is not used in its place.
import 'dart:convert';
import 'dart:io';

import 'package:maprisma_chords_core/src/ai/ask_ai.dart' show helpersFrom;
import 'package:maprisma_core_kit/ai.dart' as kit;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _oldCopilot = [
  'copilot', '-s', '--no-ask-user', '--deny-tool=shell', '--deny-tool=write', '--deny-tool=url', '--deny-tool=memory',
];

void main() {
  late Directory t;
  final savedCatalog = kit.systemHelpersCatalog;

  setUp(() {
    t = Directory.systemTemp.createTempSync('chords-kit035-');
    kit.systemHelpersCatalog = p.join(t.path, 'missing-helpers.json');
  });

  tearDown(() {
    kit.systemHelpersCatalog = savedCatalog;
    t.deleteSync(recursive: true);
  });

  List<String> copilotArgv() => helpersFrom(kit.helpersCatalog()).firstWhere((h) => h.id == 'copilot').argv;

  test('Copilot denies shell, file reads and writes, web, memory and its built-in MCP servers', () {
    expect(copilotArgv(), [
      'copilot', '-s', '--no-ask-user', '--deny-tool=shell', '--deny-tool=write', '--deny-tool=read',
      '--deny-tool=url', '--deny-tool=memory', '--disable-builtin-mcps',
    ]);
  });

  test("Maprisma 2.2.5's installed catalog (version 6, old Copilot argv) is not picked", () {
    final file = File(p.join(t.path, 'helpers.json'))
      ..writeAsStringSync(jsonEncode({
        'version': 6,
        'helpers': [
          {
            'id': 'copilot',
            'name': 'GitHub Copilot',
            'command': 'copilot',
            'ask': {'argv': _oldCopilot, 'stdin': true},
            'task': null,
            'verified': false,
          },
        ],
      }));
    kit.systemHelpersCatalog = file.path;
    expect(copilotArgv(), containsAll(['--deny-tool=read', '--disable-builtin-mcps']));
  });
}
