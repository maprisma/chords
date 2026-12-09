import 'dart:async';

import 'package:maprisma_ui/window.dart';

/// The native window (linux/runner/my_application.cc, "maprisma-chords/window").
///
/// To the runner: `close` (as the close button without the guard: hidden while an import runs,
/// else the app ends), `hide` (Esc on the main page, as `--toggle`; an import goes on), `guard`
/// (the close button asks Dart first), `size` (the saved size, rule 5a), `geometry` ({width,
/// height, free}), `busy` (an import runs: the close button hides instead of quitting), `title`,
/// `titlebar` (dark or light plus the GTK header bar colours) and `clipboard` ([clipboardText]).
/// From the runner ([AppWindowEvents]): `open` (a second start's words) and `close-request` (the
/// close button while the guard is on).
final WindowChannelApi appWindow = WindowChannel('maprisma-chords/window');

/// GTK3 clipboard fallback (reads text/uri-list and UTF-8 text when Flutter's
/// Clipboard.getData returns empty on Linux/Wayland); null when unavailable.
Future<String?> clipboardText([WindowChannelApi? window]) async {
  try {
    return await (window ?? appWindow).invoke<String>('clipboard').timeout(const Duration(milliseconds: 400), onTimeout: () => null);
  } on Object {
    return null;
  }
}
