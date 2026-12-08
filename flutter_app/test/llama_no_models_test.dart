// llama.cpp runs but lists only presets it cannot load: Settings › AI says so (not ready), no
// llama.cpp entry is offered and Automatic stays off.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/home.dart';

import 'helpers.dart';

const _noModels = {
  'id': 'llama:',
  'name': 'llama.cpp',
  'installed': true,
  'signed_in': false,
  'local': true,
  'no_models': true,
  'models_dir': '~/models',
};
final _noFolder = {for (final e in _noModels.entries) e.key: e.value, 'models_dir': ''};

void main() {
  for (final (row, folder) in [(_noModels, '~/models'), (_noFolder, 'its model folder')]) {
    testWidgets('Settings › AI: llama.cpp without loadable models is a not-ready state ($folder)', (tester) async {
      final w = await openWindow(tester, ai: FakeAnswers(const [], helpers: [row]));
      await tester.pumpAndSettle();
      w.state(tester).home.currentState!.open(Section.settings);
      await tester.pumpAndSettle();
      final scroll = find.byType(Scrollable).last;
      await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-status')), 250, scrollable: scroll);
      await tester.pumpAndSettle();
      expect(find.textContaining('llama.cpp is running — no models in $folder yet.'), findsOneWidget);
      expect(find.textContaining('Installed but not ready'), findsNothing);
      expect(find.textContaining('Ready:'), findsNothing);
      // automatic: nothing ready, so Ask AI stays off
      final toggle = tester.widget<Switch>(find.descendant(of: find.byKey(const ValueKey('settings-ai-enabled')), matching: find.byType(Switch)));
      expect(toggle.value, isFalse);
    });
  }
}
