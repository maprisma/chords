/// Chord sheet parsers, writers, and format detection:
/// - [ChordPro] (`{title: ...}`, `{sov}`, `[G]inline` chords)
/// - [ChordsOverLyrics] (chord line above lyric line, common on guitar sites)
/// - [detectFormat]
library;

import 'melody.dart';
import 'song.dart';
import 'tab.dart';
import 'theory.dart';

/// Recognized chord sheet text formats.
enum SheetFormat {
  chordPro,
  chordsOverLyrics,
  plainText,
}

final _directiveLine = RegExp(r'^\s*\{([a-zA-Z_]+)(?:(?:\s*:\s*|\s+)(.*?))?\s*\}\s*$');
final _inlineBracket = RegExp(r'\[([^\[\]]+)\]');
final _sectionBracketLine = RegExp(r'^\s*\[([^\[\]]+)\]\s*$');
final _sectionColonLine = RegExp(
  r'^\s*(Intro|Outro|Verse(?:\s+\d+)?|Chorus(?:\s+\d+)?|Pre-?Chorus(?:\s+\d+)?|Bridge(?:\s+\d+)?|Solo|Instrumental|Interlude|Refrain|Ending)\s*:?\s*$',
  caseSensitive: false,
);
final _labelAttrDouble = RegExp(r'(?:^|\s)label\s*=\s*"([^"]*)"', caseSensitive: false);
final _labelAttrSingle = RegExp(r"(?:^|\s)label\s*=\s*'([^']*)'", caseSensitive: false);

const _knownChordProDirectives = {
  'title',
  't',
  'artist',
  'a',
  'subtitle',
  'st',
  'key',
  'capo',
  'tempo',
  'comment',
  'c',
  'comment_italic',
  'ci',
  'comment_box',
  'cb',
  'start_of_verse',
  'sov',
  'end_of_verse',
  'eov',
  'start_of_chorus',
  'soc',
  'end_of_chorus',
  'eoc',
  'start_of_bridge',
  'sob',
  'end_of_bridge',
  'eob',
  'start_of_tab',
  'sot',
  'end_of_tab',
  'eot',
  'start_of_grid',
  'sog',
  'end_of_grid',
  'eog',
  'start_of_part',
  'sop',
  'end_of_part',
  'eop',
  'start_of_intro',
  'end_of_intro',
  'start_of_outro',
  'end_of_outro',
  'start_of_solo',
  'end_of_solo',
  'start_of_pre_chorus',
  'end_of_pre_chorus',
  'define',
  'chord',
};

/// Sanitizes a ChordPro directive value so it cannot break out of `{...}` or
/// inject new directive lines.
String _sanitizeDirectiveValue(String value) {
  return value
      .replaceAll(RegExp(r'[\r\n]+'), ' ')
      .replaceAll(RegExp(r'[{}]'), '')
      .trim();
}

/// Extracts a section label from either ChordPro 5 (`Verse 1`) or ChordPro 6
/// attribute syntax (`label="Verse 1"`).
String _extractSectionLabel(String rawValue, String fallback) {
  final trimmed = rawValue.trim();
  if (trimmed.isEmpty) return fallback;
  final dq = _labelAttrDouble.firstMatch(trimmed);
  if (dq != null) {
    final v = dq[1]!.trim();
    return v.isEmpty ? fallback : v;
  }
  final sq = _labelAttrSingle.firstMatch(trimmed);
  if (sq != null) {
    final v = sq[1]!.trim();
    return v.isEmpty ? fallback : v;
  }
  return trimmed;
}

bool _isCombiningMark(int cp) =>
    (cp >= 0x0300 && cp <= 0x036F) ||
    (cp >= 0x1AB0 && cp <= 0x1AFF) ||
    (cp >= 0x1DC0 && cp <= 0x1DFF) ||
    (cp >= 0x20D0 && cp <= 0x20FF) ||
    (cp >= 0xFE20 && cp <= 0xFE2F) ||
    (cp >= 0xFE00 && cp <= 0xFE0F) ||
    (cp >= 0xE0100 && cp <= 0xE01EF) ||
    (cp >= 0x1F3FB && cp <= 0x1F3FF) ||
    cp == 0x20E3;

bool _isRegionalIndicator(int cp) => cp >= 0x1F1E6 && cp <= 0x1F1FF;

/// Splits [text] into user-perceived grapheme clusters without ever splitting
/// UTF-16 surrogate pairs, combining marks, skin-tone modifiers, or ZWJ emoji.
List<String> _splitGraphemes(String text) {
  if (text.isEmpty) return const [];
  final runes = text.runes.toList();
  final clusters = <String>[];
  var i = 0;
  while (i < runes.length) {
    final buf = StringBuffer()..writeCharCode(runes[i]);
    final first = runes[i];
    i++;
    // Pair two regional indicator symbols (flag emoji).
    if (_isRegionalIndicator(first) && i < runes.length && _isRegionalIndicator(runes[i])) {
      buf.writeCharCode(runes[i]);
      i++;
    }
    while (i < runes.length) {
      final next = runes[i];
      if (_isCombiningMark(next)) {
        buf.writeCharCode(next);
        i++;
      } else if (next == 0x200D && i + 1 < runes.length) {
        // ZWJ joins with the following code point.
        buf.writeCharCode(next);
        buf.writeCharCode(runes[i + 1]);
        i += 2;
      } else {
        break;
      }
    }
    clusters.add(buf.toString());
  }
  return clusters;
}

int _graphemeCount(String text) => _splitGraphemes(text).length;

/// Detects whether [text] is ChordPro, chords-over-lyrics, or plain text.
SheetFormat detectFormat(String text, {NoteNaming naming = NoteNaming.standard}) {
  final lines = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
  var hasDirective = false;
  var inlineChordCount = 0;
  var chordLineCount = 0;

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final dm = _directiveLine.firstMatch(line);
    if (dm != null && _knownChordProDirectives.contains(dm[1]!.toLowerCase())) {
      hasDirective = true;
      continue;
    }

    // Inline `[Chord]` inside a line (exclude standalone `[Chorus]` / `[Verse 1]` headers).
    if (!_sectionBracketLine.hasMatch(line)) {
      for (final m in _inlineBracket.allMatches(line)) {
        if (Chord.tryParse(m[1]!, naming: naming) != null) {
          inlineChordCount++;
        }
      }
    } else {
      final only = _sectionBracketLine.firstMatch(line)![1]!;
      if (Chord.tryParse(only, naming: naming) != null) {
        inlineChordCount++;
      }
    }

    final nextLine = i + 1 < lines.length ? lines[i + 1] : null;
    if (_isChordLine(line, nextLine: nextLine, naming: naming)) {
      chordLineCount++;
    }
  }

  if (hasDirective || inlineChordCount > 0) return SheetFormat.chordPro;
  if (chordLineCount > 0) return SheetFormat.chordsOverLyrics;
  return SheetFormat.plainText;
}

/// Parses [text] using [detectFormat] automatically.
Song parseSheet(String text, {NoteNaming naming = NoteNaming.standard}) {
  return switch (detectFormat(text, naming: naming)) {
    SheetFormat.chordPro => ChordPro.parse(text, naming: naming),
    SheetFormat.chordsOverLyrics => ChordsOverLyrics.parse(text, naming: naming),
    SheetFormat.plainText => ChordsOverLyrics.parse(text, naming: naming),
  };
}

/// ChordPro format parser and writer.
abstract final class ChordPro {
  /// Parses ChordPro [text] into a [Song].
  static Song parse(String text, {NoteNaming naming = NoteNaming.standard}) {
    final rawLines = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');

    var title = '';
    var artist = '';
    String? subtitleFallback;
    MusicalKey? key;
    var capo = 0;
    double? tempo;
    TimeSignature? timeSignature;

    final sections = <SongSection>[];
    String? currentName;
    SectionKind? currentKind;
    var currentLines = <SongLine>[];
    var inExplicitSection = false;

    void flushSection() {
      if (currentLines.isEmpty && !inExplicitSection) return;
      // Trim trailing blank lines (e.g. final EOF newline in an unclosed section).
      while (currentLines.isNotEmpty && currentLines.last.isEmpty) {
        currentLines.removeLast();
      }
      if (currentLines.isEmpty && !inExplicitSection) return;
      sections.add(
        SongSection(
          name: currentName ?? '',
          kind: currentKind ?? SectionKind.other,
          lines: currentLines,
        ),
      );
      currentName = null;
      currentKind = null;
      currentLines = <SongLine>[];
      inExplicitSection = false;
    }

    for (final raw in rawLines) {
      final trimmed = raw.trim();
      if (trimmed.startsWith('#')) continue;

      final dm = _directiveLine.firstMatch(raw);
      if (dm != null) {
        final name = dm[1]!.toLowerCase();
        final value = (dm[2] ?? '').trim();
        switch (name) {
          case 'title' || 't':
            title = value;
          case 'artist' || 'a':
            artist = value;
          case 'subtitle' || 'st':
            subtitleFallback ??= value;
          case 'key':
            final parsedKey = MusicalKey.tryParse(value, naming: naming);
            if (parsedKey != null) key = parsedKey;
          case 'capo':
            final parsedCapo = int.tryParse(value);
            if (parsedCapo != null && parsedCapo >= 0 && parsedCapo <= 12) {
              capo = parsedCapo;
            }
          case 'tempo':
            final parsedTempo = double.tryParse(value);
            // `Infinity` / `1e400` parse to infinity: never a tempo (JSON, round() and prompts fail on it)
            if (parsedTempo != null && parsedTempo.isFinite && parsedTempo > 0) tempo = parsedTempo;
          case 'time' || 'time_signature':
            final parsedTime = TimeSignature.tryParse(value);
            if (parsedTime != null) timeSignature = parsedTime;
          case 'start_of_verse' || 'sov':
            flushSection();
            inExplicitSection = true;
            currentKind = SectionKind.verse;
            currentName = _extractSectionLabel(value, 'Verse');
          case 'start_of_chorus' || 'soc':
            flushSection();
            inExplicitSection = true;
            currentKind = SectionKind.chorus;
            currentName = _extractSectionLabel(value, 'Chorus');
          case 'start_of_bridge' || 'sob':
            flushSection();
            inExplicitSection = true;
            currentKind = SectionKind.bridge;
            currentName = _extractSectionLabel(value, 'Bridge');
          case 'start_of_tab' || 'sot':
            flushSection();
            inExplicitSection = true;
            currentKind = SectionKind.tab;
            currentName = _extractSectionLabel(value, 'Tab');
          case 'start_of_grid' || 'sog':
            flushSection();
            inExplicitSection = true;
            currentKind = SectionKind.grid;
            currentName = _extractSectionLabel(value, 'Grid');
          case 'start_of_intro':
            flushSection();
            inExplicitSection = true;
            currentKind = SectionKind.intro;
            currentName = _extractSectionLabel(value, 'Intro');
          case 'start_of_outro':
            flushSection();
            inExplicitSection = true;
            currentKind = SectionKind.outro;
            currentName = _extractSectionLabel(value, 'Outro');
          case 'start_of_solo':
            flushSection();
            inExplicitSection = true;
            currentKind = SectionKind.solo;
            currentName = _extractSectionLabel(value, 'Solo');
          case 'start_of_pre_chorus':
            flushSection();
            inExplicitSection = true;
            currentKind = SectionKind.preChorus;
            currentName = _extractSectionLabel(value, 'Pre-Chorus');
          case 'start_of_part' || 'sop':
            flushSection();
            inExplicitSection = true;
            final label = _extractSectionLabel(value, '');
            currentName = label;
            currentKind = SectionKind.fromName(label);
          case 'end_of_verse' ||
              'eov' ||
              'end_of_chorus' ||
              'eoc' ||
              'end_of_bridge' ||
              'eob' ||
              'end_of_tab' ||
              'eot' ||
              'end_of_grid' ||
              'eog' ||
              'end_of_part' ||
              'eop' ||
              'end_of_intro' ||
              'end_of_outro' ||
              'end_of_solo' ||
              'end_of_pre_chorus':
            flushSection();
          case 'comment' || 'c' || 'comment_italic' || 'ci' || 'comment_box' || 'cb':
            currentLines.add(SongLine.comment(value));
          default:
            // Unknown directive ignored cleanly.
            break;
        }
        continue;
      }

      if (trimmed.isEmpty) {
        if (inExplicitSection) {
          if (currentLines.isNotEmpty) {
            currentLines.add(SongLine());
          }
        } else if (currentLines.isNotEmpty) {
          flushSection();
        }
        continue;
      }

      if (currentKind == SectionKind.tab) {
        currentLines.add(SongLine(lyrics: raw));
      } else {
        currentLines.add(_parseChordProLine(raw, naming: naming));
      }
    }

    flushSection();

    if (artist.isEmpty && subtitleFallback != null) {
      artist = subtitleFallback;
    }

    return Song(
      title: title,
      artist: artist,
      key: key,
      capo: capo,
      tempo: tempo,
      timeSignature: timeSignature,
      sections: sections,
    );
  }

  static SongLine _parseChordProLine(String raw, {NoteNaming naming = NoteNaming.standard}) {
    final lyrics = StringBuffer();
    final placements = <ChordPlacement>[];
    var pos = 0;
    var column = 0;

    for (final m in _inlineBracket.allMatches(raw)) {
      if (m.start > pos) {
        final seg = raw.substring(pos, m.start);
        lyrics.write(seg);
        column += _graphemeCount(seg);
      }
      final token = m[1]!;
      final chord = Chord.tryParse(token, naming: naming);
      if (chord != null) {
        placements.add(ChordPlacement(offset: column, chord: chord));
      } else {
        final rawTok = m[0]!;
        lyrics.write(rawTok);
        column += _graphemeCount(rawTok);
      }
      pos = m.end;
    }
    if (pos < raw.length) {
      lyrics.write(raw.substring(pos));
    }

    final lyricStr = lyrics.toString();
    final cleanLyrics =
        lyricStr.trim().isEmpty && placements.isNotEmpty ? '' : lyricStr;
    return SongLine(lyrics: cleanLyrics, chords: placements);
  }

  /// Formats [notes] as a 6-string ASCII guitar tab [SongSection] (`SectionKind.tab`).
  ///
  /// Out-of-range notes are skipped. When no playable notes remain, returns a
  /// tab section with empty `lines`.
  static SongSection tabSection(
    List<TabNote> notes, {
    String name = 'Solo',
    List<int> tuning = standardGuitarTuning,
    List<double> barStarts = const [],
    int maxLineWidth = 72,
  }) {
    final tabLines = _formatTabLines(
      notes,
      tuning: tuning,
      barStarts: barStarts,
      maxLineWidth: maxLineWidth,
    );
    return SongSection(
      name: name,
      kind: SectionKind.tab,
      lines: [for (final l in tabLines) SongLine(lyrics: l)],
    );
  }

  /// Renders [notes] as a ChordPro `{start_of_tab}…{end_of_tab}` block, or `''`
  /// when [notes] contains no playable notes.
  static String formatTab(
    List<TabNote> notes, {
    String label = 'Solo',
    List<int> tuning = standardGuitarTuning,
    List<double> barStarts = const [],
    int maxLineWidth = 72,
  }) {
    final section = tabSection(
      notes,
      name: label,
      tuning: tuning,
      barStarts: barStarts,
      maxLineWidth: maxLineWidth,
    );
    if (section.lines.isEmpty) return '';
    return write(Song(sections: [section]));
  }

  /// Builds one [SectionKind.tab] [SongSection] per non-empty solo section in [melody].
  ///
  /// [transpose] shifts sounding pitches in semitones (`-24..24`) relative to
  /// [melody] (pass the sheet's transpose offset when exporting alongside a
  /// transposed [Song]). When [simplifyTempoBpm] is provided, runs
  /// [TabMapper.simplify] before [TabMapper.map]. Solo sections with no playable
  /// notes are omitted.
  static List<SongSection> soloTabSections(
    Melody melody, {
    List<int> tuning = standardGuitarTuning,
    int capo = 0,
    int maxFret = 15,
    bool beginner = true,
    int transpose = 0,
    double? simplifyTempoBpm,
    List<double> barStarts = const [],
    int maxLineWidth = 72,
  }) {
    final mappedSections = <List<TabNote>>[];
    for (final section in melody.soloSections) {
      var sectionNotes = melody.notesIn(section);
      if (sectionNotes.isEmpty) continue;
      if (simplifyTempoBpm != null) {
        sectionNotes = TabMapper.simplify(sectionNotes, tempoBpm: simplifyTempoBpm);
      }
      if (sectionNotes.isEmpty) continue;
      final tabNotes = TabMapper.map(
        sectionNotes,
        tuning: tuning,
        capo: capo,
        maxFret: maxFret,
        beginner: beginner,
        transpose: transpose,
        dropOutOfRange: true,
      );
      if (tabNotes.isNotEmpty) {
        mappedSections.add(tabNotes);
      }
    }
    if (mappedSections.isEmpty) return const [];
    final single = mappedSections.length == 1;
    return [
      for (var i = 0; i < mappedSections.length; i++)
        tabSection(
          mappedSections[i],
          name: single ? 'Solo' : 'Solo ${i + 1}',
          tuning: tuning,
          barStarts: barStarts,
          maxLineWidth: maxLineWidth,
        ),
    ];
  }

  /// Renders all solo sections of [melody] as ChordPro `{start_of_tab}…{end_of_tab}`
  /// blocks separated by blank lines (returns `''` when no solo has playable notes).
  static String writeSoloTabs(
    Melody melody, {
    List<int> tuning = standardGuitarTuning,
    int capo = 0,
    int maxFret = 15,
    bool beginner = true,
    int transpose = 0,
    double? simplifyTempoBpm,
    List<double> barStarts = const [],
    int maxLineWidth = 72,
  }) {
    final sections = soloTabSections(
      melody,
      tuning: tuning,
      capo: capo,
      maxFret: maxFret,
      beginner: beginner,
      transpose: transpose,
      simplifyTempoBpm: simplifyTempoBpm,
      barStarts: barStarts,
      maxLineWidth: maxLineWidth,
    );
    if (sections.isEmpty) return '';
    return write(Song(sections: sections));
  }

  /// Serializes [song] to ChordPro format.
  ///
  /// When [melody] is provided, appends one `{start_of_tab}…{end_of_tab}` block
  /// per solo section using [capo] (defaults to `song.capo`).
  ///
  /// **Important — [melodyTranspose] is required whenever [melody] is non-null.**
  /// [song] is often already transposed (for example, an exported `played` sheet
  /// produced by `Song.transpose`), whereas `AnalysisResult.melody` stays in the
  /// recording's original sounding key. Pass the sheet's transpose offset in
  /// semitones (`-24..24`) — or `0` when [song] is in the recording's original
  /// key — so the exported tab matches the exported chords. Passing [melody]
  /// without [melodyTranspose] throws [ArgumentError] instead of silently
  /// emitting out-of-key tab.
  static String write(
    Song song, {
    Melody? melody,
    int? melodyTranspose,
    List<int> tuning = standardGuitarTuning,
    int? capo,
    int maxFret = 15,
    bool beginner = true,
    double? simplifyTempoBpm,
    List<double> barStarts = const [],
    int maxLineWidth = 72,
  }) {
    if (melody != null && melodyTranspose == null) {
      throw ArgumentError.value(
        null,
        'melodyTranspose',
        'must be provided when melody is non-null (pass the sheet transpose '
            'semitone offset relative to melody, or 0 if song is untransposed)',
      );
    }
    if (melodyTranspose != null && (melodyTranspose < -24 || melodyTranspose > 24)) {
      throw RangeError.range(melodyTranspose, -24, 24, 'melodyTranspose');
    }
    final extraTabSections = melody == null
        ? const <SongSection>[]
        : soloTabSections(
            melody,
            tuning: tuning,
            capo: capo ?? song.capo,
            maxFret: maxFret,
            beginner: beginner,
            transpose: melodyTranspose!,
            simplifyTempoBpm: simplifyTempoBpm,
            barStarts: barStarts,
            maxLineWidth: maxLineWidth,
          );
    final allSections = extraTabSections.isEmpty
        ? song.sections
        : [...song.sections, ...extraTabSections];

    final buf = StringBuffer();
    var wroteHeader = false;
    void header(String key, String value) {
      final clean = _sanitizeDirectiveValue(value);
      if (clean.isEmpty) return;
      buf.writeln('{$key: $clean}');
      wroteHeader = true;
    }

    if (song.title.isNotEmpty) header('title', song.title);
    if (song.artist.isNotEmpty) header('artist', song.artist);
    if (song.key != null) header('key', song.key.toString());
    if (song.capo > 0) header('capo', '${song.capo}');
    if (song.tempo != null && song.tempo!.isFinite) {
      final t = song.tempo!;
      header('tempo', t == t.roundToDouble() ? '${t.round()}' : t.toStringAsFixed(1));
    }
    if (song.timeSignature != null) {
      header('time', song.timeSignature!.label);
    }

    for (var sIdx = 0; sIdx < allSections.length; sIdx++) {
      final section = allSections[sIdx];
      if (wroteHeader || sIdx > 0) buf.writeln();

      final cleanName = _sanitizeDirectiveValue(section.name);
      final tags = _sectionTags(section.kind);
      if (tags != null) {
        final (startTag, endTag, defaultName, alwaysEmitLabel) = tags;
        final label = cleanName.isNotEmpty ? cleanName : defaultName;
        if (alwaysEmitLabel || (cleanName.isNotEmpty && cleanName != defaultName)) {
          buf.writeln('{$startTag: $label}');
        } else {
          buf.writeln('{$startTag}');
        }
        for (final line in section.lines) {
          buf.writeln(_writeLine(line));
        }
        buf.writeln('{$endTag}');
      } else if (cleanName.isNotEmpty) {
        buf.writeln('{start_of_part: $cleanName}');
        for (final line in section.lines) {
          buf.writeln(_writeLine(line));
        }
        buf.writeln('{end_of_part}');
      } else {
        for (final line in section.lines) {
          buf.writeln(_writeLine(line));
        }
      }
    }

    return buf.toString();
  }

  static List<String> _formatTabLines(
    List<TabNote> notes, {
    required List<int> tuning,
    required List<double> barStarts,
    required int maxLineWidth,
  }) {
    final labels = TabMapper.stringLabels(tuning: tuning);
    if (maxLineWidth < 16) {
      throw ArgumentError.value(maxLineWidth, 'maxLineWidth', 'must be >= 16');
    }

    final playable = [for (final n in notes) if (n.isPlayable) n];
    if (playable.isEmpty) return const [];
    playable.sort((a, b) {
      final c = a.start.compareTo(b.start);
      return c != 0 ? c : a.end.compareTo(b.end);
    });

    final sortedBars = [for (final b in barStarts) if (b.isFinite && b >= 0) b]..sort();
    int barIndexFor(double t) {
      var lo = 0;
      var hi = sortedBars.length;
      final limit = t + 1e-6;
      while (lo < hi) {
        final mid = (lo + hi) >>> 1;
        if (sortedBars[mid] <= limit) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      return lo;
    }

    // Build chronological tokens: either a bar line (`string == -1`) or a note column.
    final tokens = <({int string, String text})>[];
    int? prevBar;
    for (final note in playable) {
      if (sortedBars.isNotEmpty) {
        final bar = barIndexFor(note.start);
        if (prevBar != null && bar > prevBar) {
          tokens.add((string: -1, text: '|-'));
        }
        prevBar = bar;
      }
      tokens.add((string: note.string, text: '${note.fret}-'));
    }

    final labelWidth = labels.map((l) => l.length).reduce((a, b) => a > b ? a : b);
    final prefixes = List<String>.generate(
      6,
      (s) => '${labels[s].padRight(labelWidth)}|-',
      growable: false,
    );
    final prefixLen = prefixes[0].length;
    const suffixLen = 1; // trailing '|'

    // Partition tokens into staves fitting within `maxLineWidth`.
    final staves = <List<({int string, String text})>>[];
    var current = <({int string, String text})>[];
    var width = prefixLen + suffixLen;

    void flushStave(List<({int string, String text})> stave) {
      var start = 0;
      var end = stave.length;
      while (start < end && stave[start].string < 0) {
        start++;
      }
      while (end > start && stave[end - 1].string < 0) {
        end--;
      }
      if (start < end) {
        staves.add(stave.sublist(start, end));
      }
    }

    for (final tok in tokens) {
      final tokLen = tok.text.length;
      if (current.isEmpty && tok.string < 0) continue;

      if (width + tokLen > maxLineWidth && current.any((t) => t.string >= 0)) {
        // Prefer breaking at the last bar line in the current stave.
        var lastBar = -1;
        for (var i = current.length - 1; i >= 0; i--) {
          if (current[i].string < 0) {
            lastBar = i;
            break;
          }
        }
        if (lastBar > 0) {
          flushStave(current.sublist(0, lastBar));
          current = current.sublist(lastBar + 1);
          width = prefixLen + suffixLen;
          for (final t in current) {
            width += t.text.length;
          }
          if (tok.string < 0 && current.isEmpty) continue;
        } else {
          flushStave(current);
          current = [];
          width = prefixLen + suffixLen;
          if (tok.string < 0) continue;
        }
      }

      current.add(tok);
      width += tokLen;
    }
    flushStave(current);

    final out = <String>[];
    for (var staveIdx = 0; staveIdx < staves.length; staveIdx++) {
      if (staveIdx > 0) out.add('');
      final stave = staves[staveIdx];
      // High string (5 = e) on top down to low string (0 = E) on bottom.
      for (var s = 5; s >= 0; s--) {
        final buf = StringBuffer(prefixes[s]);
        for (final tok in stave) {
          if (tok.string < 0) {
            buf.write('|-');
          } else if (tok.string == s) {
            buf.write(tok.text);
          } else {
            buf.write('-' * tok.text.length);
          }
        }
        buf.write('|');
        out.add(buf.toString());
      }
    }
    return out;
  }

  static (String, String, String, bool)? _sectionTags(SectionKind kind) => switch (kind) {
    SectionKind.verse => ('start_of_verse', 'end_of_verse', 'Verse', false),
    SectionKind.chorus => ('start_of_chorus', 'end_of_chorus', 'Chorus', false),
    SectionKind.bridge => ('start_of_bridge', 'end_of_bridge', 'Bridge', false),
    SectionKind.tab => ('start_of_tab', 'end_of_tab', 'Tab', false),
    SectionKind.grid => ('start_of_grid', 'end_of_grid', 'Grid', false),
    SectionKind.intro => ('start_of_part', 'end_of_part', 'Intro', true),
    SectionKind.outro => ('start_of_part', 'end_of_part', 'Outro', true),
    SectionKind.solo => ('start_of_part', 'end_of_part', 'Solo', true),
    SectionKind.preChorus => ('start_of_part', 'end_of_part', 'Pre-Chorus', true),
    SectionKind.other => null,
  };

  static String _writeLine(SongLine line) {
    if (line.comment != null) {
      return '{comment: ${_sanitizeDirectiveValue(line.comment!)}}';
    }
    if (line.chords.isEmpty) return line.lyrics;

    final buf = StringBuffer();
    final clusters = _splitGraphemes(line.lyrics);
    var cursor = 0;

    for (final p in line.chords) {
      final target = p.offset;
      if (target > cursor) {
        if (cursor < clusters.length) {
          final end = target < clusters.length ? target : clusters.length;
          for (var i = cursor; i < end; i++) {
            buf.write(clusters[i]);
          }
          cursor = end;
        }
        if (target > cursor) {
          buf.write(' ' * (target - cursor));
          cursor = target;
        }
      }
      buf
        ..write('[')
        ..write(p.chord)
        ..write(']');
    }
    for (var i = cursor; i < clusters.length; i++) {
      buf.write(clusters[i]);
    }
    return buf.toString();
  }
}

/// Parser for the "chords line above lyrics line" format found on chord websites.
abstract final class ChordsOverLyrics {
  static final _metaLine = RegExp(
    r'^\s*(Title|Artist|Key|Capo|Tempo|BPM)\s*:\s*(.+?)\s*$',
    caseSensitive: false,
  );

  /// Parses chords-over-lyrics [text] into a [Song].
  static Song parse(String text, {NoteNaming naming = NoteNaming.standard}) {
    final rawLines = text
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .split('\n')
        .map(_expandTabs)
        .toList();

    var title = '';
    var artist = '';
    MusicalKey? key;
    var capo = 0;
    double? tempo;
    TimeSignature? timeSignature;

    // Parse optional top metadata lines until first non-metadata content.
    var startIndex = 0;
    while (startIndex < rawLines.length) {
      final line = rawLines[startIndex];
      if (line.trim().isEmpty) {
        startIndex++;
        continue;
      }
      final mm = _metaLine.firstMatch(line);
      if (mm == null) break;
      final field = mm[1]!.toLowerCase();
      final value = mm[2]!.trim();
      switch (field) {
        case 'title':
          title = value;
        case 'artist':
          artist = value;
        case 'key':
          key = MusicalKey.tryParse(value, naming: naming) ?? key;
        case 'capo':
          final c = int.tryParse(RegExp(r'\d+').firstMatch(value)?.group(0) ?? '');
          if (c != null && c >= 0 && c <= 12) capo = c;
        case 'tempo' || 'bpm':
          final t = double.tryParse(RegExp(r'\d+(?:\.\d+)?').firstMatch(value)?.group(0) ?? '');
          if (t != null && t.isFinite && t > 0) tempo = t; // 400 nines parse to infinity
        case 'time' || 'time_signature':
          timeSignature = TimeSignature.tryParse(value) ?? timeSignature;
      }
      startIndex++;
    }

    final sections = <SongSection>[];
    String? currentName;
    SectionKind? currentKind;
    var currentLines = <SongLine>[];

    void flushSection() {
      while (currentLines.isNotEmpty && currentLines.last.isEmpty) {
        currentLines.removeLast();
      }
      if (currentLines.isEmpty && currentName == null) return;
      sections.add(
        SongSection(
          name: currentName ?? '',
          kind: currentKind ?? SectionKind.other,
          lines: currentLines,
        ),
      );
      currentName = null;
      currentKind = null;
      currentLines = <SongLine>[];
    }

    var i = startIndex;
    while (i < rawLines.length) {
      final line = rawLines[i];
      final trimmed = line.trim();

      if (trimmed.isEmpty) {
        if (currentLines.isNotEmpty && currentName == null) {
          flushSection();
        } else if (currentLines.isNotEmpty && !currentLines.last.isEmpty) {
          currentLines.add(SongLine());
        }
        i++;
        continue;
      }

      // Section headers: `[Verse 1]`, `[Chorus]`, `Verse 1:`, `Chorus:`
      final bracketHeader = _sectionBracketLine.firstMatch(line);
      if (bracketHeader != null && Chord.tryParse(bracketHeader[1]!, naming: naming) == null) {
        flushSection();
        currentName = bracketHeader[1]!.trim();
        currentKind = SectionKind.fromName(currentName);
        i++;
        continue;
      }
      final colonHeader = _sectionColonLine.firstMatch(line);
      if (colonHeader != null) {
        flushSection();
        currentName = colonHeader[1]!.trim();
        currentKind = SectionKind.fromName(currentName);
        i++;
        continue;
      }

      final nextLine = i + 1 < rawLines.length ? rawLines[i + 1] : null;
      if (_isChordLine(line, nextLine: nextLine, naming: naming)) {
        final placements = _extractChordLinePlacements(line, naming: naming);
        // Pair with the next line if it is a lyric line (not empty, not a header, not a chord line).
        if (nextLine != null &&
            nextLine.trim().isNotEmpty &&
            !_isHeaderLine(nextLine, naming: naming) &&
            !_isChordLine(
              nextLine,
              nextLine: i + 2 < rawLines.length ? rawLines[i + 2] : null,
              naming: naming,
            )) {
          currentLines.add(SongLine(lyrics: nextLine, chords: placements));
          i += 2;
        } else {
          currentLines.add(SongLine(lyrics: '', chords: placements));
          i++;
        }
        continue;
      }

      currentLines.add(SongLine(lyrics: line));
      i++;
    }

    flushSection();

    return Song(
      title: title,
      artist: artist,
      key: key,
      capo: capo,
      tempo: tempo,
      timeSignature: timeSignature,
      sections: sections,
    );
  }
}

String _expandTabs(String line) {
  if (!line.contains('\t')) return line;
  final buf = StringBuffer();
  var col = 0;
  for (final cluster in _splitGraphemes(line)) {
    if (cluster == '\t') {
      final spaces = 4 - (col % 4);
      buf.write(' ' * spaces);
      col += spaces;
    } else {
      buf.write(cluster);
      col++;
    }
  }
  return buf.toString();
}

bool _isHeaderLine(String line, {NoteNaming naming = NoteNaming.standard}) {
  final bm = _sectionBracketLine.firstMatch(line);
  if (bm != null && Chord.tryParse(bm[1]!, naming: naming) == null) return true;
  return _sectionColonLine.hasMatch(line);
}

final _chordSeparatorToken = RegExp(r'^(:|/|-|x\d+|\(\d+x\)|\d+x|\.{2,})$', caseSensitive: false);
final _barDelimiter = RegExp(r'\|{1,2}:?|:\|{1,2}');

bool _isNoChordToken(String tok) {
  final upper = tok.toUpperCase();
  return upper == 'N.C.' || tok == 'NC';
}

bool _isRepeatToken(String tok) => tok == '%';

typedef _LineToken = ({String text, int utf16Start, bool isBar});

List<_LineToken> _tokenizeChordLine(String line) {
  final out = <_LineToken>[];
  for (final m in RegExp(r'\S+').allMatches(line)) {
    final chunk = m[0]!;
    final base = m.start;
    var pos = 0;
    for (final bm in _barDelimiter.allMatches(chunk)) {
      if (bm.start > pos) {
        out.add((
          text: chunk.substring(pos, bm.start),
          utf16Start: base + pos,
          isBar: false,
        ));
      }
      out.add((text: bm[0]!, utf16Start: base + bm.start, isBar: true));
      pos = bm.end;
    }
    if (pos < chunk.length) {
      out.add((text: chunk.substring(pos), utf16Start: base + pos, isBar: false));
    }
  }
  return out;
}

/// Returns `true` if [line] looks like a chord-only line in chords-over-lyrics format.
bool _isChordLine(
  String line, {
  String? nextLine,
  NoteNaming naming = NoteNaming.standard,
}) {
  final trimmed = line.trim();
  if (trimmed.isEmpty) return false;
  if (_isHeaderLine(line, naming: naming)) return false;

  final tokens = _tokenizeChordLine(line);
  var chordCount = 0;
  var noChordCount = 0;
  var repeatCount = 0;
  var barCount = 0;
  var firstChordToken = '';

  for (final item in tokens) {
    if (item.isBar) {
      barCount++;
      continue;
    }
    final rawTok = item.text;
    if (_chordSeparatorToken.hasMatch(rawTok)) continue;
    // Strip optional enclosing parentheses like `(G)` or trailing punctuation `,`
    var tok = rawTok;
    if (tok.startsWith('(') && tok.endsWith(')') && tok.length > 2) {
      tok = tok.substring(1, tok.length - 1);
    }
    if (tok.endsWith(',') && tok.length > 1) {
      tok = tok.substring(0, tok.length - 1);
    }
    if (_isNoChordToken(tok)) {
      noChordCount++;
      continue;
    }
    if (_isRepeatToken(tok)) {
      repeatCount++;
      continue;
    }
    if (Chord.tryParse(tok, naming: naming) == null) return false;
    if (chordCount == 0) firstChordToken = tok;
    chordCount++;
  }

  if (chordCount == 0 && noChordCount == 0) return false;
  if (chordCount + noChordCount + repeatCount >= 2) return true;
  if (noChordCount >= 1) return true;
  if (barCount > 0) return true;

  // Single-token chord line: distinguish `"G"` or `"Am"` above lyrics from a
  // single-word lyric like `"A"`.
  if (firstChordToken.length >= 2) return true;
  if (line.startsWith(' ')) return true;
  if (nextLine != null &&
      nextLine.trim().isNotEmpty &&
      !_isHeaderLine(nextLine, naming: naming)) {
    return true;
  }
  return false;
}

List<ChordPlacement> _extractChordLinePlacements(
  String line, {
  NoteNaming naming = NoteNaming.standard,
}) {
  final placements = <ChordPlacement>[];
  Chord? lastChord;
  var currentBarChords = <Chord>[];
  var lastBarChords = <Chord>[];
  var sawBar = false;

  for (final item in _tokenizeChordLine(line)) {
    if (item.isBar) {
      sawBar = true;
      if (currentBarChords.isNotEmpty) {
        lastBarChords = currentBarChords;
        currentBarChords = <Chord>[];
      }
      continue;
    }
    var tok = item.text;
    if (_chordSeparatorToken.hasMatch(tok)) continue;
    var utf16Start = item.utf16Start;
    if (tok.startsWith('(') && tok.endsWith(')') && tok.length > 2) {
      tok = tok.substring(1, tok.length - 1);
      utf16Start++;
    }
    if (tok.endsWith(',') && tok.length > 1) {
      tok = tok.substring(0, tok.length - 1);
    }
    if (_isNoChordToken(tok)) {
      lastChord = null;
      currentBarChords = <Chord>[];
      lastBarChords = <Chord>[];
      continue;
    }
    final offset = _graphemeCount(line.substring(0, utf16Start));
    if (_isRepeatToken(tok)) {
      if (sawBar && lastBarChords.isNotEmpty) {
        for (final c in lastBarChords) {
          placements.add(ChordPlacement(offset: offset, chord: c));
        }
        currentBarChords = List<Chord>.of(lastBarChords);
        lastChord = lastBarChords.last;
      } else if (lastChord != null) {
        placements.add(ChordPlacement(offset: offset, chord: lastChord));
        currentBarChords.add(lastChord);
      }
      continue;
    }
    final chord = Chord.tryParse(tok, naming: naming);
    if (chord != null) {
      placements.add(ChordPlacement(offset: offset, chord: chord));
      lastChord = chord;
      currentBarChords.add(chord);
    }
  }
  return placements;
}
