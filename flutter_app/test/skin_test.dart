// The skins themselves (ids, colours, recipes) are tested in maprisma-kit; here only the
// app's wrapper: the kit's classic recipe with the readable accent and the app's corners.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/settings_store.dart';
import 'package:maprisma_chords/skin.dart';
import 'package:maprisma_chords/theme.dart';
import 'package:maprisma_chords_core/maprisma_chords_core.dart' show configureLanguage, tr;

void main() {
  const colors = {'background': '#202020', 'foreground': '#eeeeee', 'accent': '#3584e4'};

  test('applySkinToTheme is the kit applySkin with readableAccent and the app corners', () {
    final base = appTheme(Brightness.dark, colors, 10);
    expect(identical(applySkinToTheme(base, 'native'), base), isTrue);
    expect(identical(applySkinToTheme(base, null), base), isTrue);
    const tweaks = SkinTweaks(readableAccent: true);
    for (final id in appSkins.skip(1)) {
      expect(applySkinToTheme(base, id) == applySkin(base, id, radius: 10, tweaks: tweaks), isTrue, reason: id);
      expect(applySkinToTheme(base, id, radius: 4) == applySkin(base, id, radius: 4, tweaks: tweaks), isTrue, reason: id);
    }
    // readableAccent matters: without it the kit builds another theme (black/white "on" colours).
    expect(appSkins.skip(1).any((id) => applySkinToTheme(base, id) != applySkin(base, id, radius: 10)), isTrue);
    final card = applySkinToTheme(base, 'zen').cardTheme.shape! as RoundedRectangleBorder;
    expect(card.borderRadius, BorderRadius.circular(10));
    expect((applySkinToTheme(ThemeData(), 'zen').cardTheme.shape! as RoundedRectangleBorder).borderRadius, BorderRadius.circular(12));
    expect(applySkinToTheme(base, 'disco').extension<AppSkin>()!.skin, 'disco');
  });

  test('appTheme takes the skin colours over the desktop palette', () {
    for (final id in appSkins.skip(1)) {
      final theme = appTheme(Brightness.light, colors, 10, skin: id);
      expect(theme.colorScheme.surface, skinStyle(id)!.windowBg, reason: id);
      // Parts the skin itself leaves alone come from the merged palette, not the desktop's.
      expect(theme.cardColor, skinStyle(id)!.windowBg, reason: id);
    }
    expect(appTheme(Brightness.light, colors, 10, skin: 'native').colorScheme.surface, const Color(0xff202020));
  });

  test('skin labels go through the app catalog', () {
    configureLanguage('de');
    addTearDown(() => configureLanguage('en'));
    expect(skinLabel('native', tr), 'Nativ');
    expect(skinLabel('zen', tr), 'Zen');
  });

  test('SettingsStore defaults to follow, persists non-follow skin, and omits follow on save', () {
    final dir = Directory.systemTemp.createTempSync('chords-skin-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/settings.json');
    final store = SettingsStore(file.path);

    expect(store.read()[skinKey], followSkin);
    store.set(skinKey, 'disco');
    expect(store.read()[skinKey], 'disco');
    expect((jsonDecode(file.readAsStringSync()) as Map)[skinKey], 'disco');

    store.set(skinKey, 'native');
    expect(store.read()[skinKey], 'native');
    expect((jsonDecode(file.readAsStringSync()) as Map)[skinKey], 'native');

    store.set(skinKey, followSkin);
    expect(store.read()[skinKey], followSkin);
    expect((jsonDecode(file.readAsStringSync()) as Map).containsKey(skinKey), isFalse);

    file.writeAsStringSync('{"skin": "invalid"}');
    expect(store.read()[skinKey], followSkin);
    expect(() => store.set(skinKey, 'invalid'), throwsArgumentError);

    expect(normalizeAppSkin(null), followSkin);
    expect(resolveAppSkin(null, globalSkin: 'cozy'), 'cozy');
    expect(resolveAppSkin('follow', globalSkin: 'synthwave'), 'synthwave');
    expect(resolveAppSkin('native', globalSkin: 'cozy'), 'native');
  });
}
