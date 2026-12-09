import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:maprisma_ui/errors.dart' show installMaprismaErrorHandlers;
import 'package:maprisma_ui/voice.dart';
import 'package:maprisma_ui/window.dart' show WindowSizeController;

import 'app.dart';
import 'core_bridge.dart';
import 'services.dart';
import 'window.dart';

/// `maprisma-chords [--page library|sheet|practice|settings] [--song <library id>] [file or YouTube link]`:
/// the window (a file or link is imported and wins over --song; `--toggle` is the runner's). The library is ~/.local/share/maprisma-chords/library, the
/// settings ~/.config/maprisma-chords.
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  installMaprismaErrorHandlers(appId: 'maprisma-chords');
  final services = ChordsServices.start();
  final settings = services.settings.read();
  configureLanguage(settings['language'] as String?);
  privateFilesMessageFormatter = trf;
  VoiceInput.formatMessage = trf;
  // Rule 5a: the window opens at the size the user left it, before the first frame shows it.
  unawaited(WindowSizeController.restore(appWindow, settings['window_size']));
  final look = await readDesktopLook(
    desktop: detectDesktop(Platform.environment, 'MAPRISMA_CHORDS_DESKTOP'),
  ).catchError((_) => <String, dynamic>{});
  runApp(ChordsApp(services: services, look: look, words: args, startUpdater: true));
}
