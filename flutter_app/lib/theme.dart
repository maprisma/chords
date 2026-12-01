import 'dart:math';

import 'package:flutter/material.dart';
import 'package:maprisma_ui/settings.dart' show MaprismaStyleExtension;

import 'skin.dart';

Color? hexColor(Map colors, String key) {
  final value = colors[key];
  if (value is! String || !RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(value)) {
    return null;
  }
  return Color(0xff000000 | int.parse(value.substring(1), radix: 16));
}

/// The corner radius in effect (Settings › Corners; the desktop's windows), in Maprisma
/// Playground's three sizes: cards, dialogs, pop-ups and menus take [radius]; buttons, drop-downs,
/// fields, tooltips and chips [control] (at most 8); check boxes, slider tracks and progress bars
/// [small] (at most 4). Square squares everything; the slider knob stays small (see [KnobShape]).
class Corners extends ThemeExtension<Corners> {
  const Corners(this.radius);
  final double radius;
  double get control => min(radius, 8);
  double get small => min(radius, 4);

  /// Framed areas inside a page (the bar editor's areas): as the cards, up to 12.
  double get board => min(radius, 12);
  @override
  Corners copyWith({double? radius}) => Corners(radius ?? this.radius);
  @override
  Corners lerp(Corners? other, double t) => other ?? this;
}

/// The marks' colours: running (green), update (orange), new (yellow),
/// from the desktop's palette.
class MarkColors extends ThemeExtension<MarkColors> {
  const MarkColors({required this.running, required this.update, required this.fresh});
  final Color running, update, fresh;
  @override
  MarkColors copyWith({Color? running, Color? update, Color? fresh}) =>
      MarkColors(running: running ?? this.running, update: update ?? this.update, fresh: fresh ?? this.fresh);
  @override
  MarkColors lerp(MarkColors? other, double t) => other ?? this;
}

/// The desktop's monospace family (desktop look fonts.mono) for code, logs and commands; the
/// interface font is the theme's own fontFamily.
class AppFonts extends ThemeExtension<AppFonts> {
  const AppFonts({this.mono});
  final String? mono;
  @override
  AppFonts copyWith({String? mono}) => AppFonts(mono: mono ?? this.mono);
  @override
  AppFonts lerp(AppFonts? other, double t) => other ?? this;
}

/// The monospace family to use: the desktop's, else the system's 'monospace'.
String monoFont(BuildContext context) => Theme.of(context).extension<AppFonts>()?.mono ?? 'monospace';

/// [fonts] (desktop look `fonts`) as a family: a non-empty string, else null.
String? fontFamily(Map? fonts, String key) {
  final v = fonts?[key];
  return v is String && v.trim().isNotEmpty ? v.trim() : null;
}

/// WCAG contrast ratio of two opaque colours (1 … 21).
double contrastRatio(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  return (max(la, lb) + .05) / (min(la, lb) + .05);
}

/// High-contrast foreground colour (`Colors.black` or `Colors.white`) for [bg] using exact WCAG
/// contrast comparison (luminance crossover at ~0.179).
Color onColor(Color bg) =>
    contrastRatio(bg, Colors.black) >= contrastRatio(bg, Colors.white) ? Colors.black : Colors.white;

/// [accent] moved toward [foreground] until it reaches [minimum] contrast on every one of
/// [backgrounds] (unchanged when it already does).
Color readableAccent(Color accent, List<Color> backgrounds, Color foreground, {double minimum = 4.5}) {
  bool ok(Color c) => backgrounds.every((b) => contrastRatio(c, b) >= minimum);
  if (ok(accent)) return accent;
  for (var t = .05; t < 1; t += .05) {
    final c = Color.lerp(accent, foreground, t)!;
    if (ok(c)) return c;
  }
  return foreground;
}

/// The accent as a text colour: at least 4.5:1 on the page and the cards (WCAG AA for body
/// text). The accent itself stays for fills, borders, rings and icons.
class AccentText extends ThemeExtension<AccentText> {
  const AccentText(this.color);
  final Color color;
  @override
  AccentText copyWith({Color? color}) => AccentText(color ?? this.color);
  @override
  AccentText lerp(AccentText? other, double t) => other ?? this;
}

/// Accent-coloured text (chord names, the open page in the sidebar, outlined and text buttons).
Color accentText(BuildContext context) => Theme.of(context).extension<AccentText>()?.color ?? Theme.of(context).colorScheme.primary;

MarkColors markColors(BuildContext context) =>
    Theme.of(context).extension<MarkColors>() ??
    const MarkColors(running: Color(0xff3a944a), update: Color(0xffed5b00), fresh: Color(0xffc88800));

double corners(BuildContext context) => Theme.of(context).extension<Corners>()?.radius ?? 12;

/// Settings › Corners in its three sizes (see [Corners]).
Corners cornerSizes(BuildContext context) => Theme.of(context).extension<Corners>() ?? const Corners(12);

/// "desktop" follows the desktop's window corners, "slight" 6 (round controls beside square or
/// tiled windows), "rounded" 12, "square" 0. An unknown value counts as "desktop".
const slightRadius = 6, roundedRadius = 12;
double cornerRadius(String setting, int? windowRounding) => switch (setting) {
  'slight' => 6,
  'rounded' => 12,
  'square' => 0,
  _ => (windowRounding ?? 12).toDouble(),
};

/// The desktop's palette (desktop.look colors) as a Material theme; an
/// empty palette (generic desktops) follows the platform's light or dark. [fonts] (desktop.look
/// `fonts`): the desktop's interface font for all text, its monospace font for [monoFont].
ThemeData appTheme(Brightness platform, Map colors, double radius, {Map? fonts, String? skin}) {
  final activeSkin = skinStyle(skin);
  final effectiveColors = activeSkin == null ? colors : {...colors, ...activeSkin.toDesktopColors()};
  final background = hexColor(effectiveColors, 'background');
  final brightness = background == null
      ? platform
      : (background.computeLuminance() < .5 ? Brightness.dark : Brightness.light);
  var scheme = ColorScheme.fromSeed(
    seedColor: hexColor(effectiveColors, 'accent') ?? const Color(0xff3584e4),
    brightness: brightness,
  );
  if (background != null) {
    final foreground = hexColor(effectiveColors, 'foreground') ?? scheme.onSurface;
    Color step(double amount) => Color.lerp(background, foreground, amount)!;
    final rawPrimary = hexColor(effectiveColors, 'accent') ?? scheme.primary;
    final primary = readableAccent(rawPrimary, [background], foreground, minimum: 3.0);
    final error = hexColor(effectiveColors, 'red') ?? scheme.error;
    scheme = scheme.copyWith(
      primary: primary,
      onPrimary: onColor(primary),
      onSecondary: onColor(scheme.secondary),
      onTertiary: onColor(scheme.tertiary),
      surface: background,
      onSurface: foreground,
      onSurfaceVariant: hexColor(effectiveColors, 'muted') == null
          ? step(.6)
          : Color.lerp(hexColor(effectiveColors, 'muted'), foreground, .35),
      surfaceContainerLowest: step(.02),
      surfaceContainerLow: step(.05),
      surfaceContainer: step(.08),
      surfaceContainerHigh: step(.11),
      surfaceContainerHighest: step(.14),
      outlineVariant: step(.18),
      secondaryContainer: hexColor(effectiveColors, 'selection') ?? step(.2),
      error: error,
      onError: onColor(error),
    );
  } else {
    final primary = readableAccent(scheme.primary, [scheme.surface], scheme.onSurface, minimum: 3.0);
    scheme = scheme.copyWith(
      primary: primary,
      onPrimary: onColor(primary),
      onSecondary: onColor(scheme.secondary),
      onTertiary: onColor(scheme.tertiary),
      onError: onColor(scheme.error),
    );
  }
  final sizes = Corners(radius);
  final control = sizes.control, small = sizes.small;
  final primaryText = readableAccent(scheme.primary, [scheme.surface, scheme.surfaceContainerLow, scheme.surfaceContainerHigh], scheme.onSurface);
  final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius));
  final controlShape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(control));
  OutlineInputBorder field([BorderSide side = BorderSide.none]) =>
      OutlineInputBorder(borderRadius: BorderRadius.circular(control), borderSide: side);
  final menu = MenuStyle(
    backgroundColor: WidgetStatePropertyAll(scheme.surfaceContainerHigh),
    shape: WidgetStatePropertyAll(shape),
  );
  final base = ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    fontFamily: fontFamily(fonts, 'ui'),
    scaffoldBackgroundColor: scheme.surface,
    extensions: [
      sizes,
      MaprismaStyleExtension(radius: radius, monoFontFamily: fontFamily(fonts, 'mono')),
      AppFonts(mono: fontFamily(fonts, 'mono')),
      AccentText(primaryText),
      MarkColors(
        running: hexColor(effectiveColors, 'green') ?? const Color(0xff3a944a),
        update: hexColor(effectiveColors, 'orange') ?? const Color(0xffed5b00),
        fresh: hexColor(effectiveColors, 'yellow') ?? const Color(0xffc88800),
      ),
    ],
    cardTheme: CardThemeData(
      color: scheme.surfaceContainerLow,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(color: scheme.outlineVariant),
      ),
    ),
    dialogTheme: DialogThemeData(shape: shape),
    popupMenuTheme: PopupMenuThemeData(color: scheme.surfaceContainerHigh, shape: shape),
    menuTheme: MenuThemeData(style: menu),
    dropdownMenuTheme: DropdownMenuThemeData(
      menuStyle: menu,
      inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: scheme.surfaceContainer, isDense: true, border: field()),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: scheme.surfaceContainer,
      isDense: true,
      border: field(),
      enabledBorder: field(),
      focusedBorder: field(BorderSide(color: scheme.primary, width: 1.5)),
      errorBorder: field(BorderSide(color: scheme.error)),
      focusedErrorBorder: field(BorderSide(color: scheme.error, width: 1.5)),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: scheme.surfaceContainerHigh,
      contentTextStyle: TextStyle(color: scheme.onSurface, fontFamily: fontFamily(fonts, 'ui')),
      actionTextColor: primaryText,
      closeIconColor: scheme.onSurfaceVariant,
      insetPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      behavior: SnackBarBehavior.floating,
      shape: shape,
    ),
    // like Maprisma's (app_theme.dart): on a dark theme a dark card tone with light text (the
    // inverted surface would be a hard-to-read light box), on a light one the inverted surface
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: brightness == Brightness.dark ? scheme.surfaceContainerHighest : scheme.inverseSurface.withValues(alpha: .92),
        borderRadius: BorderRadius.circular(control),
        border: Border.all(color: scheme.outlineVariant),
      ),
      textStyle: TextStyle(
        color: brightness == Brightness.dark ? scheme.onSurface : scheme.onInverseSurface,
        fontSize: 13,
        fontFamily: fontFamily(fonts, 'ui'),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(shape: controlShape)),
    outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(shape: controlShape, foregroundColor: primaryText)),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(shape: controlShape, foregroundColor: primaryText)),
    elevatedButtonTheme: ElevatedButtonThemeData(style: ElevatedButton.styleFrom(shape: controlShape)),
    iconButtonTheme: IconButtonThemeData(style: IconButton.styleFrom(shape: controlShape)),
    segmentedButtonTheme: SegmentedButtonThemeData(style: SegmentedButton.styleFrom(shape: controlShape)),
    // Selected chips: no check mark drawn over the chip's icon (it became a grey blob in light
    // mode); the selection shows as the tinted fill plus an accent border instead.
    chipTheme: ChipThemeData(
      shape: controlShape,
      showCheckmark: false,
      side: WidgetStateBorderSide.resolveWith((states) =>
          states.contains(WidgetState.selected) ? BorderSide(color: scheme.primary) : BorderSide(color: scheme.outlineVariant)),
    ),
    checkboxTheme: CheckboxThemeData(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(small))),
    progressIndicatorTheme: ProgressIndicatorThemeData(borderRadius: BorderRadius.circular(small)),
    // Square squares the slider too, but keeps its knob small (no block).
    sliderTheme: SliderThemeData(
      trackShape: radius <= 0 ? const RectangularSliderTrackShape() : const RoundedRectSliderTrackShape(),
      thumbShape: KnobShape(square: radius <= 0),
    ),
  );
  return applySkinToTheme(base, skin, radius: radius);
}

/// The slider's knob: 14 px, round, or square with Square corners (not a big block).
class KnobShape extends SliderComponentShape {
  const KnobShape({this.square = false});
  final bool square;
  static const _side = 14.0;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => const Size.square(_side);

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    final paint = Paint()..color = sliderTheme.thumbColor ?? Colors.grey;
    final box = Rect.fromCenter(center: center, width: _side, height: _side);
    square ? context.canvas.drawRect(box, paint) : context.canvas.drawOval(box, paint);
  }
}
