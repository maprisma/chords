// Settings › Appearance: Follow the desktop, Light or Dark. Light and Dark keep the desktop's
// accent, state colours and corners; when the desktop's palette is the other brightness, the
// background, text, muted and selection colours are derived from the accent (a near-black or
// near-white tinted by it).
import 'package:flutter/material.dart';

import 'skin.dart';
import 'theme.dart';

const appearances = ['desktop', 'light', 'dark'];

/// The theme for [appearance] over the desktop's [colors], with optional App Skin override.
ThemeData appearanceTheme(Brightness platform, Map colors, double radius, String appearance, {Map? fonts, String? skin}) {
  if (skinStyle(skin) != null) {
    return appTheme(Brightness.dark, colors, radius, fonts: fonts, skin: skin);
  }
  final desktop = appTheme(platform, colors, radius, fonts: fonts);
  final want = switch (appearance) {
    'light' => Brightness.light,
    'dark' => Brightness.dark,
    _ => null,
  };
  if (want == null || desktop.brightness == want) return desktop;
  return appTheme(want, derivedPalette(colors, want), radius, fonts: fonts);
}

String _hex(Color c) => '#${(c.toARGB32() & 0xffffff).toRadixString(16).padLeft(6, '0')}';

/// The desktop's accent and state colours with a [brightness] background, text, muted and
/// selection made from the accent.
Map<String, String> derivedPalette(Map colors, Brightness brightness) {
  final accent = hexColor(colors, 'accent') ?? const Color(0xff3584e4);
  final dark = brightness == Brightness.dark;
  final background = Color.lerp(dark ? const Color(0xff141414) : const Color(0xfff7f7f7), accent, dark ? .06 : .04)!;
  final foreground = Color.lerp(dark ? const Color(0xffe8e8e8) : const Color(0xff1c1c1c), accent, .05)!;
  // state colours made for the other brightness: a little darker on light, lighter on dark
  String state(String k) {
    final c = hexColor(colors, k)!;
    final light = c.computeLuminance() > .3;
    if (!dark && light) return _hex(Color.lerp(c, Colors.black, .3)!);
    if (dark && !light) return _hex(Color.lerp(c, Colors.white, .25)!);
    return _hex(c);
  }

  return {
    for (final k in const ['red', 'green', 'yellow', 'orange'])
      if (hexColor(colors, k) != null) k: state(k),
    'accent': _hex(accent),
    'background': _hex(background),
    'foreground': _hex(foreground),
    'muted': _hex(Color.lerp(background, foreground, .5)!),
    'selection': _hex(Color.lerp(background, accent, .22)!),
  };
}

/// The sidebar's sun/moon button: from the shown brightness to the other one.
String toggledAppearance(Brightness shown) => shown == Brightness.dark ? 'light' : 'dark';
