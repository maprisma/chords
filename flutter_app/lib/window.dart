import 'package:flutter/services.dart';
import 'package:maprisma_ui/window.dart';

/// The native window (linux/runner/my_application.cc, "maprisma-chords/window").
abstract final class AppWindow {
  static final _channel = WindowChannel('maprisma-chords/window');
  static const _raw = MethodChannel('maprisma-chords/window');

  /// GTK3 clipboard fallback (reads text/uri-list and UTF-8 text when Flutter's
  /// Clipboard.getData returns empty on Linux/Wayland); null when unavailable.
  static Future<String?> clipboardText() async {
    try {
      return await _raw.invokeMethod<String>('clipboard').timeout(const Duration(milliseconds: 400), onTimeout: () => null);
    } on Object {
      return null;
    }
  }

  /// Calls from the runner: a second start's words ("open") and the close button while the
  /// guard is on ("close-request").
  static void listen({void Function(List<String> words)? onOpen, Future<void> Function()? onCloseRequest}) {
    _channel.setHandler((call) async {
      if (call.method == 'open' && call.arguments is List) onOpen?.call([for (final w in call.arguments as List) '$w']);
      if (call.method == 'close-request') {
        final handler = onCloseRequest;
        if (handler == null) {
          await close();
        } else {
          await handler();
        }
      }
      return null;
    });
  }

  /// The close button asks Dart first ("close-request") instead of ending the app.
  static Future<void> guard(bool value) => _channel.guard(value);

  /// Closes the window as its close button would without the guard: hidden while an import
  /// runs, else the app ends.
  static Future<void> close() => _channel.close();

  /// Esc on the main page: hidden as by `--toggle` (an import goes on).
  static Future<void> hide() => _channel.hide();

  /// The saved size (rule 5a); the runner keeps it within the screen.
  static Future<void> resize(int width, int height) => _channel.resize(width, height);

  /// {width, height, free}: GTK's size; free = shown and neither maximized, fullscreen nor tiled.
  static Future<Object?> geometry() => _channel.geometry();

  /// An import runs: the close button hides instead of quitting.
  static Future<void> busy(bool value) => _channel.busy(value);

  static Future<void> title(String text) => _channel.title(text);

  /// The title bar follows the palette (dark or light, plus live GTK header bar colours).
  static Future<void> titlebar(bool dark, {String? background, String? foreground, String? border}) =>
      _channel.titlebar(dark, background: background, foreground: foreground, border: border);
}
