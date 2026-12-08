/// Maprisma Chords' pure-Dart core: chord theory, Song model, ChordPro and
/// chords-over-lyrics parsing, beginner simplifier, chord voicing table,
/// private song library, audio engine client, AI prompts, and CLI.
library;

export 'package:maprisma_core_kit/ai.dart' show readSharedHelper, sharedAiSettingsFile;
export 'package:maprisma_core_kit/desktop.dart';
export 'package:maprisma_core_kit/files.dart';
export 'package:maprisma_core_kit/screenshot.dart';

export 'src/ai/ai_settings.dart';
export 'src/ai/ask_ai.dart' show AskError, AskRunner, AskSession, HelperChanged, HelperNotLocal, HelperUnavailable, canSearchWeb, helperStates, llamaServerHelpers;
export 'src/ai/prompts.dart';
export 'src/ai/sanitize.dart' show clipLine, dropInvisible, frame, frameTag;
export 'src/cli.dart' show CliArgs, UsageError, runCli;
export 'src/engine.dart';
export 'src/formats.dart';
export 'src/i18n.dart';
export 'src/library.dart';
export 'src/line_splitter.dart';
export 'src/band.dart';
export 'src/melody.dart';
export 'src/notes_quantise.dart';
export 'src/paths.dart';
export 'src/rhythm.dart';
export 'src/shapes.dart';
export 'src/simplifier.dart';
export 'src/song.dart';
export 'src/styles.dart';
export 'src/tab.dart';
export 'src/theory.dart';
export 'src/tuner.dart';
