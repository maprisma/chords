import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';

import 'helpers.dart';

/// Every tr('…') / trf('…') text of the window (the generated catalogs left out).
Set<String> interfaceKeys() {
  final keys = <String>{};
  final pattern = RegExp(r"""\btrf?\(\s*'((?:[^'\\]|\\.)*)'""");
  for (final f in Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart') && !f.path.endsWith('translations_generated.dart'))) {
    for (final m in pattern.allMatches(f.readAsStringSync())) {
      keys.add(m[1]!.replaceAll(r"\'", "'").replaceAll(r'\$', r'$'));
    }
  }
  return keys;
}

void main() {
  tearDown(() => configureLanguage('en'));

  test('every tr()/trf() text of the window is in all 7 catalogs, with the same placeholders', () {
    final keys = interfaceKeys();
    expect(keys.length, greaterThan(150));
    final ph = RegExp(r'\{\d+\}');
    for (final code in languageNames.keys.where((c) => c != 'en')) {
      final catalog = catalogFor(code);
      final missing = [for (final k in keys) if (!catalog.containsKey(k)) k];
      expect(missing, isEmpty, reason: code);
      for (final k in keys) {
        final a = ph.allMatches(k).map((m) => m[0]).toList()..sort();
        final b = ph.allMatches(catalog[k]!).map((m) => m[0]).toList()..sort();
        expect(b, a, reason: '$code: $k');
      }
    }
  });

  testWidgets('every language draws the window with its Material localization', (tester) async {
    for (final code in languageNames.keys) {
      await openWindow(tester, settings: {'language': code});
      final context = tester.element(find.byKey(const ValueKey('sidebar')));
      expect(Localizations.localeOf(context).languageCode, code);
      expect(find.text(tr('Library')), findsWidgets);
      expect(tester.takeException(), isNull);
    }
  });

  test('German says du, not Sie', () {
    for (final v in catalogFor('de').values) {
      expect(RegExp(r'\b(Sie|Ihre?[nmrs]?)\b').hasMatch(v), isFalse, reason: v);
    }
  });
}
