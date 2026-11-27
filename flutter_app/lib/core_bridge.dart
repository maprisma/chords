// The one place the window meets the Dart core (packages/maprisma_chords_core, plan §2), plus
// the two small things the window needs on top of it.
import 'package:maprisma_chords_core/maprisma_chords_core.dart';

export 'package:maprisma_chords_core/maprisma_chords_core.dart';

/// Settings › Note names (`letters`, `solfege`, `german`) as the core's naming.
NoteNaming namingOf(String? setting) => switch (setting) {
  'german' => NoteNaming.german,
  'solfege' => NoteNaming.solfege,
  _ => NoteNaming.standard,
};

/// Whether a line or song has words (not only chords).
bool lineHasLyrics(SongLine l) => !l.isComment && l.lyrics.trim().isNotEmpty;
bool songHasLyrics(Song s) => s.sections.any((x) => x.lines.any(lineHasLyrics));
