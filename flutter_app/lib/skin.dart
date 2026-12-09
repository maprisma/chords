// App Skins come from maprisma-kit (package:maprisma_ui/skin.dart, README "App Skins"):
// ids, colours, labels (through the app's tr), the swatch dot and applySkin. This file is
// only the app's wrapper with its own corner radius and the readable accent.

import 'package:flutter/material.dart';
import 'package:maprisma_ui/skin.dart';

import 'theme.dart' show Corners;

export 'package:maprisma_ui/skin.dart';

/// Applies a non-native App Skin onto [base]; returns [base] unchanged for `'native'`.
/// The primary colour is the accent made readable on the skin's window background.
ThemeData applySkinToTheme(ThemeData base, String? skin, {double? radius}) => applySkin(
  base,
  skin,
  radius: radius ?? base.extension<Corners>()?.radius ?? 12,
  tweaks: const SkinTweaks(readableAccent: true),
);
