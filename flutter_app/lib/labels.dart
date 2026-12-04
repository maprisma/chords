// Words for things: chord and key names in the chosen note names, sources, sizes, durations,
// errors.
import 'package:flutter/material.dart';

import 'core_bridge.dart';

/// [c] in Settings › Note names (letters, Do Re Mi, German H).
String chordName(Chord c, NoteNaming naming) => c.spell(naming: naming);

/// A key like "G" or "Em" in the chosen note names; '' when unknown.
String keyName(MusicalKey? key, NoteNaming naming) => key?.spell(naming: naming) ?? '';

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

/// A song's style as shown: a built-in style in the chosen language, an own style as typed.
String styleLabel(String style) => switch (style) {
  'rock' => tr('Rock'),
  'pop' => tr('Pop'),
  'jazz' => tr('Jazz'),
  'blues' => tr('Blues'),
  'folk' => tr('Folk'),
  'country' => tr('Country'),
  'latin' => tr('Latin'),
  'classical' => tr('Classical'),
  'metal' => tr('Metal'),
  'reggae' => tr('Reggae'),
  'soul' => tr('Soul / R&B'),
  'funk' => tr('Funk'),
  'flamenco' => tr('Flamenco'),
  'singer_songwriter' => tr('Singer-songwriter'),
  'gospel' => tr('Gospel'),
  'electronic' => tr('Electronic'),
  'hiphop' => tr('Hip-hop'),
  'world' => tr('World'),
  'children' => tr('Children’s songs'),
  'other' => tr('Other'),
  _ => style,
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
  'melody' => tr('Finding the solo…'),
  'band' => tr('Finding the instruments…'),
  'ai' => tr('Asking the AI…'),
  'capture' => tr('Listening…'),
  _ => tr('Working…'),
};

/// An engine, library or AI error in words.
String errorText(Object e) => switch (e) {
  EngineError(code: 'unsupported_format') => tr('This audio format can’t be read. Try WAV, FLAC, MP3, OGG or M4A.'),
  EngineError(code: 'youtube_unavailable') => tr('YouTube doesn’t give out this video’s audio.'),
  EngineError(code: 'network', :final message) => message.isEmpty ? tr('The network is not reachable.') : trf('The network is not reachable: {0}', [message]),
  EngineError(code: 'bad_request', :final message) => message.isEmpty ? tr('This link or file could not be imported.') : trf('Could not import: {0}', [message]),
  EngineError(code: 'too_long') => tr('The song is longer than your maximum import length. You can increase it in Settings.'),
  EngineError(code: 'no_audio_device') => tr('No sound device was found.'),
  EngineError(code: 'nothing_captured') => tr('Hardly anything was recorded. Start the song, then press Listen.'),
  EngineError(code: 'spawn_failed') => tr('The audio engine (maprisma-chords-engine) is not installed.'),
  EngineError(code: 'process_exited' || 'disposed') => tr('The audio engine stopped.'),
  EngineError(code: 'timeout') => tr('The audio engine did not answer in time.'),
  EngineError(:final code, :final message) => trf('The audio engine failed: {0}', [message.isEmpty ? code : message]),
  // nothing was sent: the chosen helper is down (never another one instead), or the helper the
  // window showed is not the one Ask AI found at the Ask
  HelperUnavailable(:final helper) => trf('{0} is not available. Start it or choose another helper in Settings › AI.', [helper]),
  HelperChanged(:final helper) => trf('The AI helper changed to {0}. Ask again to use it.', [helper]),
  AskError(:final message) when message.contains('no signed-in') => tr('No AI helper is ready. Choose one in Maprisma Settings › AI.'),
  AskError(:final message) => trf('The AI failed: {0}', [message]),
  FormatException() => tr('The AI’s answer could not be used.'),
  LibraryError(code: 'audio_too_large') => tr('The file is larger than the maximum import length allows.'),
  LibraryError(code: 'cancelled') => tr('Import cancelled.'),
  LibraryError(code: 'category_not_found') => tr('This category no longer exists. It may have been deleted elsewhere.'),
  LibraryError(code: 'category_exists') => tr('There is a category with this name already.'),
  LibraryError(code: 'invalid_category_name') => tr('A category name has 1 to 40 characters.'),
  LibraryError(code: 'invalid_style') => tr('A style has 1 to 40 characters.'),
  LibraryError(code: 'too_many_categories') => tr('That is more categories than a library or song can have.'),
  LibraryError(:final message) => message,
  _ => '$e',
};

/// The shared mic button's own texts (maprisma_ui MicButton asks tr() for them): listed here so
/// tools/i18n-keys and the translations test see them.
List<String> micButtonTexts() => [tr('Dictate'), tr('Stop and insert'), tr('Listening…'), trf('Dictation is not available: {0}', [''])];

/// A coach question's notice addition: which details of the open song go along with it ('' when
/// none do). [fields] are `CoachContext.fieldNames`; unknown names are skipped (1.7.12).
String songContextNotice(List<String> fields) {
  final names = [
    for (final f in fields)
      switch (f) {
        'title' => tr('title'),
        'artist' => tr('artist'),
        'instruments' => tr('instruments'),
        'key' => tr('key'),
        'capo' => tr('capo'),
        'tempo' => tr('tempo'),
        'chords' => tr('chords'),
        _ => '',
      },
  ].where((n) => n.isNotEmpty).toList();
  return names.isEmpty ? '' : trf('Sent along from the open song: {0}.', [names.join(', ')]);
}

/// What the two direct sends (Beginner tips, Check the detected chords) carry from the song (1.7.12).
String songSendsText() =>
    tr("These buttons send the song's chords, key and tempo (tips also the capo; the check also when each chord is played), but not its title or artist.");
