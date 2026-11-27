import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:maprisma_core_kit/desktop.dart';
import 'package:maprisma_core_kit/files.dart' show privateFilesMessageFormatter;
import 'package:maprisma_ui/voice.dart';

import 'app.dart';
import 'i18n.dart';
import 'services.dart';
import 'window.dart';

/// `maprisma-chords [--page library|sheet|practice|settings] [file or YouTube link]`: the window
/// (`--toggle` is the runner's). The library is ~/.local/share/maprisma-chords/library, the
/// settings ~/.config/maprisma-chords.
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final services = ChordsServices.start();
  final settings = services.settings.read();
  configureLanguage(settings['language'] as String?);
  privateFilesMessageFormatter = trf;
  VoiceInput.formatMessage = trf;
  // Rule 5a: the window opens at the size the user left it, before the first frame shows it.
  final size = parseWindowSize(settings['window_size']);
  if (size != null) unawaited(AppWindow.resize(size.$1, size.$2));
  final look = await readDesktopLook(
    desktop: detectDesktop(Platform.environment, 'MAPRISMA_CHORDS_DESKTOP'),
  ).catchError((_) => <String, dynamic>{});
  runApp(ChordsApp(services: services, look: look, words: args));
}
