import 'dart:math';

import 'package:flutter/material.dart';

import 'theme.dart' show Corners, onColor, readableAccent;

const String skinKey = 'skin';
const List<String> appSkins = ['native', 'synthwave', 'cozy', 'terminal', 'disco', 'zen'];

/// Visual palette for a non-native App Skin (ported from maprisma-hue-lights v0.5.0).
class AppSkinStyle {
  const AppSkinStyle({
    required this.accent,
    required this.borderTint,
    required this.bgTint,
    required this.windowBg,
    required this.foreground,
    required this.borderWidth,
  });

  final Color accent;
  final Color borderTint;
  final Color bgTint;
  final Color windowBg;
  final Color foreground;
  final double borderWidth;

  static String _hex(Color c) => '#${(c.toARGB32() & 0xffffff).toRadixString(16).padLeft(6, '0')}';

  Map<String, String> toDesktopColors() => {
    'accent': _hex(accent),
    'background': _hex(windowBg),
    'foreground': _hex(foreground),
    'muted': _hex(Color.lerp(windowBg, foreground, 0.55)!),
    'selection': _hex(Color.lerp(windowBg, accent, 0.24)!),
  };
}

/// Active skin metadata attached to [ThemeData.extensions].
class AppSkinData extends ThemeExtension<AppSkinData> {
  const AppSkinData({required this.skin, this.style});

  final String skin;
  final AppSkinStyle? style;

  @override
  AppSkinData copyWith({String? skin, AppSkinStyle? style}) =>
      AppSkinData(skin: skin ?? this.skin, style: style ?? this.style);

  @override
  AppSkinData lerp(AppSkinData? other, double t) => other ?? this;
}

const Map<String, AppSkinStyle> _skinStyles = {
  'synthwave': AppSkinStyle(
    accent: Color(0xffff2e93),
    borderTint: Color(0xff00e5ff),
    bgTint: Color(0xff3a1259),
    windowBg: Color(0xff130924),
    foreground: Color(0xfff4eaff),
    borderWidth: 1.5,
  ),
  'cozy': AppSkinStyle(
    accent: Color(0xfff09a36),
    borderTint: Color(0xffe0822a),
    bgTint: Color(0xff593012),
    windowBg: Color(0xff21150e),
    foreground: Color(0xfff5e8d6),
    borderWidth: 1.25,
  ),
  'terminal': AppSkinStyle(
    accent: Color(0xff2ce868),
    borderTint: Color(0xff22c55e),
    bgTint: Color(0xff0d381a),
    windowBg: Color(0xff09130b),
    foreground: Color(0xffd2fce0),
    borderWidth: 1.25,
  ),
  'disco': AppSkinStyle(
    accent: Color(0xffd946ef),
    borderTint: Color(0xfffacc15),
    bgTint: Color(0xff4c1666),
    windowBg: Color(0xff1c0c2b),
    foreground: Color(0xfff8ecff),
    borderWidth: 1.5,
  ),
  'zen': AppSkinStyle(
    accent: Color(0xff52b798),
    borderTint: Color(0xff64c2a4),
    bgTint: Color(0xff1e3832),
    windowBg: Color(0xff141d1c),
    foreground: Color(0xffe2f0ec),
    borderWidth: 1.0,
  ),
};

/// Normalizes a raw skin setting to a valid identifier, falling back to `'native'`.
String normalizeSkin(String? raw) {
  if (raw == null) return 'native';
  final normalized = raw.trim().toLowerCase();
  return appSkins.contains(normalized) ? normalized : 'native';
}

/// Visual accent palette for non-native skins; `null` for `'native'` so the desktop theme stays untouched.
AppSkinStyle? skinStyle(String? skin) => _skinStyles[normalizeSkin(skin)];

/// Localized label for a skin identifier.
String skinLabel(String? skin, String Function(String) tr) => switch (normalizeSkin(skin)) {
  'synthwave' => tr('Synthwave'),
  'cozy' => tr('Cozy'),
  'terminal' => tr('Terminal'),
  'disco' => tr('Disco'),
  'zen' => tr('Zen'),
  _ => tr('Native'),
};

/// 10 px color swatch dot for non-native skins; `null` for `'native'`.
Widget? skinSwatchDot(String skin) {
  final style = skinStyle(skin);
  if (style == null) return null;
  return Container(
    width: 10,
    height: 10,
    decoration: BoxDecoration(
      color: style.accent,
      shape: BoxShape.circle,
      border: Border.all(color: style.borderTint.withValues(alpha: 0.7), width: 1),
    ),
  );
}

/// Applies a non-native App Skin onto [base]; returns [base] unchanged for `'native'`.
/// Composes cleanly with `withWindowAlpha(theme, alpha)`.
ThemeData applySkinToTheme(ThemeData base, String? skin, {double? radius}) {
  final normalized = normalizeSkin(skin);
  final st = skinStyle(normalized);
  if (st == null) return base;

  final r = radius ?? base.extension<Corners>()?.radius ?? 12.0;
  final control = min(r, 8.0);
  final seedScheme = ColorScheme.fromSeed(seedColor: st.accent, brightness: Brightness.dark);
  final primary = readableAccent(st.accent, [st.windowBg], st.foreground, minimum: 3.0);
  final scheme = seedScheme.copyWith(
    primary: primary,
    onPrimary: onColor(primary),
    onSecondary: onColor(seedScheme.secondary),
    onTertiary: onColor(seedScheme.tertiary),
    onError: onColor(seedScheme.error),
    surface: st.windowBg,
    onSurface: st.foreground,
    onSurfaceVariant: Color.lerp(st.windowBg, st.foreground, 0.65)!,
    surfaceContainerLowest: Color.lerp(st.windowBg, st.bgTint, 0.14)!,
    surfaceContainerLow: Color.lerp(st.windowBg, st.bgTint, 0.28)!,
    surfaceContainer: Color.lerp(st.windowBg, st.bgTint, 0.40)!,
    surfaceContainerHigh: Color.lerp(Color.lerp(st.windowBg, st.bgTint, 0.50)!, st.foreground, 0.05)!,
    surfaceContainerHighest: Color.lerp(Color.lerp(st.windowBg, st.bgTint, 0.58)!, st.foreground, 0.09)!,
    outline: st.borderTint.withValues(alpha: 0.56),
    outlineVariant: st.borderTint.withValues(alpha: 0.42),
    secondaryContainer: Color.alphaBlend(st.accent.withValues(alpha: 0.24), st.windowBg),
    onSecondaryContainer: st.foreground,
  );

  final cardBg = Color.alphaBlend(st.bgTint.withValues(alpha: 0.28), st.windowBg);
  final cardBorder = BorderSide(color: st.borderTint.withValues(alpha: 0.48), width: st.borderWidth);
  final cardShape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(r), side: cardBorder);
  final popupShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(r),
    side: BorderSide(color: st.borderTint.withValues(alpha: 0.48)),
  );
  final chipShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(control),
    side: BorderSide(color: st.borderTint.withValues(alpha: 0.48)),
  );
  final menuStyle = MenuStyle(
    backgroundColor: WidgetStatePropertyAll(scheme.surfaceContainerHigh),
    shape: WidgetStatePropertyAll(popupShape),
  );
  final font = base.textTheme.bodyMedium?.fontFamily;
  final extensions = Map<Object, ThemeExtension<dynamic>>.of(base.extensions)
    ..[AppSkinData] = AppSkinData(skin: normalized, style: st);

  return base.copyWith(
    brightness: Brightness.dark,
    colorScheme: scheme,
    scaffoldBackgroundColor: st.windowBg,
    canvasColor: st.windowBg,
    textTheme: base.textTheme.apply(bodyColor: st.foreground, displayColor: st.foreground),
    primaryTextTheme: base.primaryTextTheme.apply(bodyColor: scheme.onPrimary, displayColor: scheme.onPrimary),
    iconTheme: base.iconTheme.copyWith(color: st.foreground),
    extensions: extensions.values,
    cardTheme: base.cardTheme.copyWith(
      color: cardBg,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: cardShape,
    ),
    dividerTheme: base.dividerTheme.copyWith(
      color: st.borderTint.withValues(alpha: 0.28),
    ),
    chipTheme: base.chipTheme.copyWith(
      backgroundColor: Color.alphaBlend(st.accent.withValues(alpha: 0.24), st.windowBg),
      side: BorderSide(color: st.borderTint.withValues(alpha: 0.48)),
      shape: chipShape,
      labelStyle: TextStyle(color: st.foreground, fontFamily: font),
    ),
    dialogTheme: base.dialogTheme.copyWith(
      backgroundColor: scheme.surfaceContainerHigh,
      shape: popupShape,
    ),
    popupMenuTheme: base.popupMenuTheme.copyWith(
      color: scheme.surfaceContainerHigh,
      shape: popupShape,
    ),
    menuTheme: MenuThemeData(style: menuStyle),
    dropdownMenuTheme: base.dropdownMenuTheme.copyWith(
      menuStyle: menuStyle,
      inputDecorationTheme: base.dropdownMenuTheme.inputDecorationTheme?.copyWith(fillColor: scheme.surfaceContainer),
    ),
    inputDecorationTheme: base.inputDecorationTheme.copyWith(
      fillColor: scheme.surfaceContainer,
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(control),
        borderSide: BorderSide(color: st.accent, width: 1.5),
      ),
    ),
    snackBarTheme: base.snackBarTheme.copyWith(
      backgroundColor: scheme.surfaceContainerHigh,
      contentTextStyle: TextStyle(color: st.foreground, fontFamily: font),
      shape: popupShape,
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(control),
        border: Border.all(color: st.borderTint.withValues(alpha: 0.48)),
      ),
      textStyle: TextStyle(color: st.foreground, fontSize: 13, fontFamily: font),
    ),
  );
}
