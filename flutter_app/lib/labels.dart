// Words for things: chord names in the chosen note names, sources, sizes, durations, errors.
import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'i18n.dart';

/// [c] in Settings › Note names: letters (C D E), solfège (Do Re Mi) or German (H for B).
String chordName(Chord c, String style) {
  String note(int pc) {
    final n = Note.name(pc, flats: c.flats);
    return switch (style) {
      'solfege' => _solfege(n),
      'german' => _german(n),
      _ => n,
    };
  }

  return '${note(c.root)}${c.suffix}${c.bass == null ? '' : '/${note(c.bass!)}'}';
}

/// A key like "G" or "Em" in the chosen note names.
String keyName(String? key, String style) {
  if (key == null) return '';
  final c = Chord.tryParse(key);
  return c == null ? key : chordName(c, style);
}

String _solfege(String n) {
  const names = {'C': 'Do', 'D': 'Re', 'E': 'Mi', 'F': 'Fa', 'G': 'Sol', 'A': 'La', 'B': 'Si'};
  return '${names[n[0]]}${n.substring(1)}';
}

String _german(String n) => switch (n) {
  'B' => 'H',
  'Bb' => 'B',
  'A#' => 'B',
  _ => n,
};

IconData sourceIcon(SourceKind k) => switch (k) {
  SourceKind.youtube => Icons.smart_display_outlined,
  SourceKind.file => Icons.audio_file_outlined,
  SourceKind.paste => Icons.content_paste_outlined,
  SourceKind.ai => Icons.auto_awesome_outlined,
  SourceKind.capture => Icons.speaker_outlined,
};

String sourceLabel(SourceKind k) => switch (k) {
  SourceKind.youtube => tr('YouTube'),
  SourceKind.file => tr('Audio file'),
  SourceKind.paste => tr('Pasted'),
  SourceKind.ai => tr('Ask AI'),
  SourceKind.capture => tr('Recorded'),
};

String sizeLabel(int bytes) {
  if (bytes < 1024) return trf('{0} B', [bytes]);
  if (bytes < 1024 * 1024) return trf('{0} KB', [(bytes / 1024).toStringAsFixed(0)]);
  if (bytes < 1024 * 1024 * 1024) return trf('{0} MB', [(bytes / 1024 / 1024).toStringAsFixed(1)]);
  return trf('{0} GB', [(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)]);
}

String durationLabel(double seconds) {
  final s = seconds.round();
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

String stageLabel(String stage) => switch (stage) {
  'download' => tr('Downloading…'),
  'decode' => tr('Decoding…'),
  'analyse' => tr('Finding the chords…'),
  'ai' => tr('Asking the AI…'),
  'capture' => tr('Listening…'),
  _ => tr('Working…'),
};

/// An engine or AI error in words.
String errorText(Object e) => switch (e) {
  EngineError(code: 'unsupported_format') => tr('This audio format can’t be read. Try WAV, FLAC, MP3, OGG or M4A.'),
  EngineError(code: 'youtube_unavailable') => tr('YouTube doesn’t give out this video’s audio.'),
  EngineError(code: 'network') => tr('The network is not reachable.'),
  EngineError(code: 'too_long') => tr('The song is longer than 15 minutes.'),
  EngineError(code: 'no_audio_device') => tr('No sound device was found.'),
  EngineError(code: 'no_capture_device') => tr('The desktop’s sound can’t be recorded here.'),
  EngineError(code: 'not_installed') => tr('The audio engine (maprisma-chords-engine) is not installed.'),
  EngineError(code: 'engine_exited') => tr('The audio engine stopped.'),
  EngineError(code: 'timeout') => tr('The audio engine did not answer in time.'),
  EngineError(:final code, :final message) => trf('The audio engine failed: {0}', [message.isEmpty ? code : message]),
  AiError(code: 'no_helper') => tr('No AI helper is ready. Choose one in Maprisma Settings › AI.'),
  AiError(code: 'timeout') => tr('The AI took too long.'),
  AiError(code: 'bad_answer') => tr('The AI’s answer could not be used.'),
  AiError(:final message) => trf('The AI failed: {0}', [message]),
  _ => '$e',
};
