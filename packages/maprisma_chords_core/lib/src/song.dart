/// Core song data model: sections, lines, chord placements, engine timelines,
/// and audio analysis results, with lossless JSON round-trip.
library;

import 'band.dart';
import 'melody.dart';
import 'theory.dart';

/// Structural section kind in a [Song].
enum SectionKind {
  verse,
  chorus,
  bridge,
  intro,
  outro,
  preChorus,
  solo,
  tab,
  grid,
  other;

  static SectionKind fromName(String? value) {
    if (value == null || value.isEmpty) return SectionKind.other;
    for (final k in values) {
      if (k.name == value) return k;
    }
    final lower = value.toLowerCase().trim();
    if (lower.startsWith('verse')) return SectionKind.verse;
    if (lower.startsWith('pre-chorus') || lower.startsWith('prechorus')) {
      return SectionKind.preChorus;
    }
    if (lower.startsWith('chorus') || lower.startsWith('refrain')) {
      return SectionKind.chorus;
    }
    if (lower.startsWith('bridge')) return SectionKind.bridge;
    if (lower.startsWith('intro')) return SectionKind.intro;
    if (lower.startsWith('outro') || lower.startsWith('ending')) {
      return SectionKind.outro;
    }
    if (lower.startsWith('solo') || lower.startsWith('instrumental')) {
      return SectionKind.solo;
    }
    if (lower.startsWith('tab')) return SectionKind.tab;
    if (lower.startsWith('grid')) return SectionKind.grid;
    return SectionKind.other;
  }
}

/// A chord placed at character [offset] within a [SongLine]'s lyrics.
final class ChordPlacement {
  const ChordPlacement({required this.offset, required this.chord});

  final int offset;
  final Chord chord;

  ChordPlacement transpose(int semitones, {MusicalKey? key, bool? preferFlat}) =>
      ChordPlacement(
        offset: offset,
        chord: chord.transpose(semitones, key: key, preferFlat: preferFlat),
      );

  Map<String, Object?> toJson() => {
    'offset': offset,
    'chord': chord.toString(),
  };

  factory ChordPlacement.fromJson(Map<String, Object?> json) {
    final offset = json['offset'];
    final chord = json['chord'];
    if (offset is! int || offset < 0 || chord is! String) {
      throw FormatException('Invalid ChordPlacement JSON: $json');
    }
    return ChordPlacement(offset: offset, chord: Chord.parse(chord));
  }

  @override
  bool operator ==(Object other) =>
      other is ChordPlacement && offset == other.offset && chord == other.chord;

  @override
  int get hashCode => Object.hash(offset, chord);

  @override
  String toString() => 'ChordPlacement($offset, $chord)';
}

/// One line inside a [SongSection]: lyrics with inline chord placements, or a comment line.
final class SongLine {
  SongLine({
    this.lyrics = '',
    List<ChordPlacement> chords = const [],
    this.comment,
  }) : chords = List<ChordPlacement>.unmodifiable(
         [...chords]..sort((a, b) => a.offset.compareTo(b.offset)),
       );

  SongLine.comment(String text)
    : lyrics = '',
      chords = const [],
      comment = text;

  final String lyrics;
  final List<ChordPlacement> chords;
  final String? comment;

  bool get isComment => comment != null;
  bool get isChordsOnly => comment == null && lyrics.trim().isEmpty && chords.isNotEmpty;
  bool get isEmpty => comment == null && lyrics.isEmpty && chords.isEmpty;

  SongLine transpose(int semitones, {MusicalKey? key, bool? preferFlat}) {
    if (chords.isEmpty) return this;
    return SongLine(
      lyrics: lyrics,
      chords: [
        for (final c in chords) c.transpose(semitones, key: key, preferFlat: preferFlat),
      ],
      comment: comment,
    );
  }

  SongLine mapChords(Chord Function(Chord chord) fn) {
    if (chords.isEmpty) return this;
    return SongLine(
      lyrics: lyrics,
      chords: [
        for (final c in chords) ChordPlacement(offset: c.offset, chord: fn(c.chord)),
      ],
      comment: comment,
    );
  }

  Map<String, Object?> toJson() => {
    if (comment != null) 'comment': comment,
    if (comment == null) 'lyrics': lyrics,
    if (chords.isNotEmpty) 'chords': [for (final c in chords) c.toJson()],
  };

  factory SongLine.fromJson(Map<String, Object?> json) {
    final comment = json['comment'];
    if (comment != null) {
      if (comment is! String) throw FormatException('Invalid comment in SongLine JSON: $json');
      return SongLine.comment(comment);
    }
    final rawLyrics = json['lyrics'];
    if (rawLyrics != null && rawLyrics is! String) {
      throw FormatException('Invalid lyrics in SongLine JSON: $json');
    }
    final lyrics = (rawLyrics as String?) ?? '';
    final rawChords = json['chords'];
    final chords = <ChordPlacement>[];
    if (rawChords != null) {
      if (rawChords is! List) throw FormatException('Invalid chords list in SongLine JSON: $json');
      for (final item in rawChords) {
        if (item is! Map) throw FormatException('Invalid chord placement: $item');
        chords.add(ChordPlacement.fromJson(Map<String, Object?>.from(item)));
      }
    }
    return SongLine(lyrics: lyrics, chords: chords);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! SongLine) return false;
    if (lyrics != other.lyrics || comment != other.comment) return false;
    if (chords.length != other.chords.length) return false;
    for (var i = 0; i < chords.length; i++) {
      if (chords[i] != other.chords[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(lyrics, comment, Object.hashAll(chords));
}

/// A named section (Verse, Chorus, Bridge, ...) in a [Song].
final class SongSection {
  SongSection({
    this.name = '',
    this.kind = SectionKind.other,
    List<SongLine> lines = const [],
  }) : lines = List<SongLine>.unmodifiable(lines);

  final String name;
  final SectionKind kind;
  final List<SongLine> lines;

  SongSection transpose(int semitones, {MusicalKey? key, bool? preferFlat}) =>
      SongSection(
        name: name,
        kind: kind,
        lines: [
          for (final l in lines) l.transpose(semitones, key: key, preferFlat: preferFlat),
        ],
      );

  SongSection mapChords(Chord Function(Chord chord) fn) => SongSection(
    name: name,
    kind: kind,
    lines: [for (final l in lines) l.mapChords(fn)],
  );

  Map<String, Object?> toJson() => {
    'name': name,
    'kind': kind.name,
    'lines': [for (final l in lines) l.toJson()],
  };

  factory SongSection.fromJson(Map<String, Object?> json) {
    final rawName = json['name'];
    if (rawName != null && rawName is! String) {
      throw FormatException('Invalid section name JSON: $json');
    }
    final name = (rawName as String?) ?? '';
    final rawKind = json['kind'];
    if (rawKind != null && rawKind is! String) {
      throw FormatException('Invalid section kind JSON: $json');
    }
    final kind = SectionKind.fromName((rawKind as String?) ?? name);
    final rawLines = json['lines'];
    final lines = <SongLine>[];
    if (rawLines != null) {
      if (rawLines is! List) throw FormatException('Invalid lines list JSON: $json');
      for (final item in rawLines) {
        if (item is! Map) throw FormatException('Invalid line JSON: $item');
        lines.add(SongLine.fromJson(Map<String, Object?>.from(item)));
      }
    }
    return SongSection(name: name, kind: kind, lines: lines);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! SongSection) return false;
    if (name != other.name || kind != other.kind || lines.length != other.lines.length) {
      return false;
    }
    for (var i = 0; i < lines.length; i++) {
      if (lines[i] != other.lines[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(name, kind, Object.hashAll(lines));
}

bool _isNoChordLabel(String label) {
  final upper = label.trim().toUpperCase();
  return upper.isEmpty || upper == 'N' || upper == 'NC' || upper == 'N.C.';
}

/// One timed chord interval from the audio engine (`[start, end)` in seconds).
///
/// For "no chord" intervals (`"N"` / `"N.C."`), [chord] is `null` and [label]
/// preserves `"N"`.
final class TimedChord {
  factory TimedChord({
    required double start,
    required double end,
    Chord? chord,
    String? label,
    double confidence = 1.0,
  }) {
    if (start.isNaN || start.isInfinite || start < 0) {
      throw ArgumentError.value(start, 'start', 'must be finite and >= 0');
    }
    if (end.isNaN || end.isInfinite || end < start) {
      throw ArgumentError.value(end, 'end', 'must be finite and >= start');
    }
    final resolvedLabel = label ?? (chord?.toString() ?? 'N');
    final resolvedChord =
        chord ?? (_isNoChordLabel(resolvedLabel) ? null : Chord.tryParse(resolvedLabel));
    return TimedChord._(
      start: start,
      end: end,
      label: resolvedChord?.toString() ?? (_isNoChordLabel(resolvedLabel) ? 'N' : resolvedLabel),
      chord: resolvedChord,
      confidence: confidence.clamp(0.0, 1.0),
    );
  }

  const TimedChord._({
    required this.start,
    required this.end,
    required this.label,
    required this.chord,
    required this.confidence,
  });

  final double start;
  final double end;
  final String label;
  final Chord? chord;
  final double confidence;

  double get duration => end - start;
  bool get isNoChord => chord == null;

  TimedChord transpose(int semitones, {MusicalKey? key, bool? preferFlat}) {
    final c = chord;
    if (c == null) return this;
    final next = c.transpose(semitones, key: key, preferFlat: preferFlat);
    return TimedChord(
      start: start,
      end: end,
      chord: next,
      confidence: confidence,
    );
  }

  TimedChord mapChord(Chord Function(Chord chord) fn) {
    final c = chord;
    if (c == null) return this;
    return TimedChord(
      start: start,
      end: end,
      chord: fn(c),
      confidence: confidence,
    );
  }

  Map<String, Object?> toJson() => {
    'start': start,
    'end': end,
    'label': label,
    'confidence': confidence,
  };

  factory TimedChord.fromJson(Map<String, Object?> json) {
    final rawStart = json['start'];
    final rawEnd = json['end'];
    final rawLabel = json['label'] ?? json['chord'];
    final rawConf = json['confidence'];
    if (rawStart is! num || rawEnd is! num || rawLabel is! String) {
      throw FormatException('Invalid TimedChord JSON: $json');
    }
    if (rawConf != null && rawConf is! num) {
      throw FormatException('Invalid TimedChord confidence: $json');
    }
    final start = rawStart.toDouble();
    final end = rawEnd.toDouble();
    final confidence = rawConf is num ? rawConf.toDouble() : 1.0;
    if (start.isNaN ||
        start.isInfinite ||
        start < 0 ||
        end.isNaN ||
        end.isInfinite ||
        end < start ||
        confidence.isNaN ||
        confidence.isInfinite) {
      throw FormatException('Invalid TimedChord range/confidence: $json');
    }
    return TimedChord(
      start: start,
      end: end,
      label: rawLabel,
      confidence: confidence,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is TimedChord &&
      start == other.start &&
      end == other.end &&
      label == other.label &&
      chord == other.chord &&
      confidence == other.confidence;

  @override
  int get hashCode => Object.hash(start, end, label, chord, confidence);

  @override
  String toString() => 'TimedChord($start..$end, $label)';
}

/// Detected musical key + confidence from the engine's `analyse` command.
final class DetectedKey {
  const DetectedKey({required this.key, required this.confidence});

  final MusicalKey key;
  final double confidence;

  Map<String, Object?> toJson() => {
    'root': key.root.name,
    'mode': key.mode.name,
    'confidence': confidence,
  };

  factory DetectedKey.fromJson(Map<String, Object?> json) {
    final key = MusicalKey.fromJson(json);
    final rawConf = json['confidence'];
    if (rawConf != null && rawConf is! num) {
      throw FormatException('Invalid DetectedKey confidence: $json');
    }
    final confidence = rawConf is num ? rawConf.toDouble() : 0.0;
    if (confidence.isNaN || confidence.isInfinite) {
      throw FormatException('Non-finite DetectedKey confidence: $json');
    }
    return DetectedKey(key: key, confidence: confidence.clamp(0.0, 1.0));
  }

  @override
  bool operator ==(Object other) =>
      other is DetectedKey && key == other.key && confidence == other.confidence;

  @override
  int get hashCode => Object.hash(key, confidence);
}

/// Musical time signature (meter), e.g. `4/4`, `3/4`, `5/4`, `6/8`, `7/8`.
final class TimeSignature {
  const TimeSignature(this.beatsPerBar, this.beatUnit)
    : assert(beatsPerBar >= 2 && beatsPerBar <= 12),
      assert(beatUnit == 4 || beatUnit == 8);

  /// Standard 4/4 common time.
  static const common = TimeSignature(4, 4);

  /// Curated meters offered in time-signature pickers.
  static const List<TimeSignature> presets = [
    TimeSignature(4, 4),
    TimeSignature(3, 4),
    TimeSignature(5, 4),
    TimeSignature(6, 8),
    TimeSignature(7, 8),
    TimeSignature(2, 4),
    TimeSignature(7, 4),
    TimeSignature(12, 8),
  ];

  final int beatsPerBar;
  final int beatUnit;

  /// Wire and display label, e.g. `"5/4"`.
  String get label => '$beatsPerBar/$beatUnit';

  /// 1-based secondary accent beat within the bar, if musically conventional
  /// (e.g. Beat 3 in 4/4, Beat 4 in 5/4 3+2 or 6/8, Beat 5 in 7/8, Beat 7 in 12/8).
  int? get secondaryAccentBeat => switch ((beatsPerBar, beatUnit)) {
    (4, 4) => 3,
    (5, 4) || (5, 8) => 4,
    (6, 8) || (6, 4) => 4,
    (7, 8) || (7, 4) => 5,
    (12, 8) => 7,
    _ => null,
  };

  /// Parses `"5/4"`, `{"beats_per_bar": 5, "beat_unit": 4}`, etc., or returns `null`.
  static TimeSignature? tryParse(Object? raw) {
    if (raw is TimeSignature) return raw;
    if (raw is String) {
      final m = RegExp(r'^\s*(\d{1,2})\s*/\s*(\d{1,2})\s*$').firstMatch(raw);
      if (m == null) return null;
      final numBeats = int.tryParse(m.group(1)!);
      final unit = int.tryParse(m.group(2)!);
      if (numBeats == null || unit == null) return null;
      if (numBeats < 2 || numBeats > 12 || (unit != 4 && unit != 8)) return null;
      return TimeSignature(numBeats, unit);
    }
    if (raw is Map) {
      final b = raw['beats_per_bar'];
      final u = raw['beat_unit'];
      if (b is int && u is int && b >= 2 && b <= 12 && (u == 4 || u == 8)) {
        return TimeSignature(b, u);
      }
    }
    return null;
  }

  @override
  String toString() => label;

  @override
  bool operator ==(Object other) =>
      other is TimeSignature && beatsPerBar == other.beatsPerBar && beatUnit == other.beatUnit;

  @override
  int get hashCode => Object.hash(beatsPerBar, beatUnit);
}

/// Complete result of the engine's `analyse` command (also cached in `analysis.json`).
final class AnalysisResult {
  AnalysisResult({
    this.key,
    required this.tempoBpm,
    this.timeSignature,
    List<double> beats = const [],
    List<double> downbeats = const [],
    List<TimedChord> chords = const [],
    List<double> tempoAlternatives = const [],
    this.melody,
    this.band,
  }) : beats = List<double>.unmodifiable(beats),
       downbeats = List<double>.unmodifiable(downbeats),
       chords = List<TimedChord>.unmodifiable(chords),
       tempoAlternatives = List<double>.unmodifiable(tempoAlternatives);

  final DetectedKey? key;
  final double tempoBpm;

  /// Detected time signature from the engine (`"4/4"`, `"5/4"`, `"3/4"`, `"6/8"`, etc.),
  /// or `null` for older cached analyses.
  final TimeSignature? timeSignature;

  final List<double> beats;
  final List<double> downbeats;
  final List<TimedChord> chords;

  /// Effective time signature: uses [timeSignature] when present, else infers beat spacing
  /// between consecutive [downbeats] when unambiguous, falling back to 4/4.
  TimeSignature get effectiveTimeSignature {
    if (timeSignature != null) return timeSignature!;
    if (downbeats.length >= 2 && beats.length >= 4) {
      final counts = <int, int>{};
      var j = 0;
      int? prevIdx;
      for (final db in downbeats) {
        if (!db.isFinite) continue;
        while (j + 1 < beats.length && (beats[j + 1] - db).abs() <= (beats[j] - db).abs()) {
          j++;
        }
        if ((beats[j] - db).abs() <= 0.06) {
          if (prevIdx != null) {
            final diff = j - prevIdx;
            if (diff >= 2 && diff <= 12) {
              counts[diff] = (counts[diff] ?? 0) + 1;
            }
          }
          prevIdx = j;
        }
      }
      if (counts.isNotEmpty) {
        final best = counts.entries.reduce((a, b) => a.value >= b.value ? a : b);
        if (best.value >= 2) {
          final bpb = best.key;
          final unit = (bpb == 6 || bpb == 12 || (bpb == 7 && tempoBpm >= 140)) ? 8 : 4;
          return TimeSignature(bpb, unit);
        }
      }
    }
    return TimeSignature.common;
  }

  /// Other readings of the tempo the engine offers (`[half, double]`, each only within
  /// 40–240 BPM): slow songs are often detected at double tempo.
  final List<double> tempoAlternatives;

  /// Optional detected lead melody / solo notes and sections (`melody` field).
  final Melody? melody;

  /// Optional detected band / per-instrument analysis (`band` field).
  final BandAnalysis? band;

  AnalysisResult copyWith({
    DetectedKey? key,
    bool clearKey = false,
    double? tempoBpm,
    TimeSignature? timeSignature,
    bool clearTimeSignature = false,
    List<double>? beats,
    List<double>? downbeats,
    List<TimedChord>? chords,
    List<double>? tempoAlternatives,
    Melody? melody,
    bool clearMelody = false,
    BandAnalysis? band,
    bool clearBand = false,
  }) => AnalysisResult(
    key: clearKey ? null : (key ?? this.key),
    tempoBpm: tempoBpm ?? this.tempoBpm,
    timeSignature: clearTimeSignature ? null : (timeSignature ?? this.timeSignature),
    beats: beats ?? this.beats,
    downbeats: downbeats ?? this.downbeats,
    chords: chords ?? this.chords,
    tempoAlternatives: tempoAlternatives ?? this.tempoAlternatives,
    melody: clearMelody ? null : (melody ?? this.melody),
    band: clearBand ? null : (band ?? this.band),
  );

  Map<String, Object?> toJson() => {
    if (key != null) 'key': key!.toJson(),
    'tempo_bpm': tempoBpm,
    if (timeSignature != null) 'time_signature': timeSignature!.label,
    'beats': beats,
    'downbeats': downbeats,
    'chords': [for (final c in chords) c.toJson()],
    if (tempoAlternatives.isNotEmpty) 'tempo_alternatives': tempoAlternatives,
    if (melody != null) 'melody': melody!.toJson(),
    if (band != null) 'band': band!.toJson(),
  };

  factory AnalysisResult.fromJson(Map<String, Object?> json) {
    final rawKey = json['key'];
    DetectedKey? key;
    if (rawKey != null) {
      if (rawKey is! Map) throw FormatException('Invalid key in AnalysisResult: $json');
      key = DetectedKey.fromJson(Map<String, Object?>.from(rawKey));
    }
    final rawTempo = json['tempo_bpm'];
    if (rawTempo is! num) {
      throw FormatException('Invalid tempo_bpm in AnalysisResult: $json');
    }
    final tempoBpm = rawTempo.toDouble();
    if (tempoBpm.isNaN || tempoBpm.isInfinite || tempoBpm < 0) {
      throw FormatException('Invalid tempo_bpm in AnalysisResult: $json');
    }
    List<double> readDoubles(Object? raw, String field) {
      if (raw == null) return const [];
      if (raw is! List) throw FormatException('Expected list for $field: $raw');
      final out = <double>[];
      for (final v in raw) {
        if (v is! num) throw FormatException('Expected number in $field: $v');
        final d = v.toDouble();
        if (d.isNaN || d.isInfinite) throw FormatException('Non-finite number in $field: $v');
        out.add(d);
      }
      return out;
    }

    final rawChords = json['chords'];
    final chords = <TimedChord>[];
    if (rawChords != null) {
      if (rawChords is! List) throw FormatException('Expected list for chords: $rawChords');
      for (final item in rawChords) {
        if (item is! Map) throw FormatException('Invalid TimedChord entry: $item');
        chords.add(TimedChord.fromJson(Map<String, Object?>.from(item)));
      }
    }

    final rawMelody = json['melody'];
    Melody? melody;
    if (rawMelody != null) {
      if (rawMelody is! Map) {
        throw FormatException('Invalid melody in AnalysisResult: $rawMelody');
      }
      melody = Melody.fromJson(Map<String, Object?>.from(rawMelody));
    }
    final rawBand = json['band'];
    BandAnalysis? band;
    if (rawBand is Map) {
      // Band is an optional extra: a malformed or oversized band block must not fail chord loading.
      try {
        band = BandAnalysis.fromJson(Map<String, Object?>.from(rawBand));
      } on FormatException {
        band = null;
      }
    }

    return AnalysisResult(
      key: key,
      tempoBpm: tempoBpm,
      timeSignature: TimeSignature.tryParse(json['time_signature']),
      beats: readDoubles(json['beats'], 'beats'),
      downbeats: readDoubles(json['downbeats'], 'downbeats'),
      chords: chords,
      // an optional extra: anything not a tempo within 40–240 BPM is left out
      tempoAlternatives: [
        if (json['tempo_alternatives'] case final List alts)
          for (final v in alts.take(8))
            if (v is num && v.isFinite && v >= 40 && v <= 240) v.toDouble(),
      ],
      melody: melody,
      band: band,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! AnalysisResult) return false;
    if (key != other.key ||
        tempoBpm != other.tempoBpm ||
        timeSignature != other.timeSignature ||
        melody != other.melody ||
        band != other.band) {
      return false;
    }
    if (tempoAlternatives.length != other.tempoAlternatives.length) return false;
    for (var i = 0; i < tempoAlternatives.length; i++) {
      if (tempoAlternatives[i] != other.tempoAlternatives[i]) return false;
    }
    if (beats.length != other.beats.length ||
        downbeats.length != other.downbeats.length ||
        chords.length != other.chords.length) {
      return false;
    }
    for (var i = 0; i < beats.length; i++) {
      if (beats[i] != other.beats[i]) return false;
    }
    for (var i = 0; i < downbeats.length; i++) {
      if (downbeats[i] != other.downbeats[i]) return false;
    }
    for (var i = 0; i < chords.length; i++) {
      if (chords[i] != other.chords[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    key,
    tempoBpm,
    timeSignature,
    Object.hashAll(beats),
    Object.hashAll(downbeats),
    Object.hashAll(chords),
    Object.hashAll(tempoAlternatives),
    melody,
    band,
  );
}

/// A chord sheet song with metadata, structured sections, and an optional audio timeline.
final class Song {
  Song({
    this.title = '',
    this.artist = '',
    this.key,
    this.capo = 0,
    this.tempo,
    this.timeSignature,
    List<SongSection> sections = const [],
    List<TimedChord>? timeline,
  }) : sections = List<SongSection>.unmodifiable(sections),
       timeline = timeline == null ? null : List<TimedChord>.unmodifiable(timeline);

  final String title;
  final String artist;

  /// The sounding (concert) key of the song, independent of [capo].
  final MusicalKey? key;
  final int capo;
  final double? tempo;
  final TimeSignature? timeSignature;
  final List<SongSection> sections;
  final List<TimedChord>? timeline;

  /// The played key of the written chord shapes (`key − capo`) for display.
  MusicalKey? get playedKey => key?.transpose(-capo);

  /// Every chord occurrence across all sections (or timeline if sections have none).
  List<Chord> get allChords {
    final out = <Chord>[];
    for (final s in sections) {
      for (final l in s.lines) {
        for (final p in l.chords) {
          out.add(p.chord);
        }
      }
    }
    if (out.isEmpty && timeline != null) {
      for (final t in timeline!) {
        if (t.chord != null) out.add(t.chord!);
      }
    }
    return out;
  }

  /// Distinct chords in order of first appearance.
  List<Chord> get distinctChords {
    final seen = <Chord>{};
    final out = <Chord>[];
    for (final c in allChords) {
      if (seen.add(c)) out.add(c);
    }
    return out;
  }

  Song copyWith({
    String? title,
    String? artist,
    MusicalKey? key,
    bool clearKey = false,
    int? capo,
    double? tempo,
    bool clearTempo = false,
    TimeSignature? timeSignature,
    bool clearTimeSignature = false,
    List<SongSection>? sections,
    List<TimedChord>? timeline,
    bool clearTimeline = false,
  }) => Song(
    title: title ?? this.title,
    artist: artist ?? this.artist,
    key: clearKey ? null : (key ?? this.key),
    capo: capo ?? this.capo,
    tempo: clearTempo ? null : (tempo ?? this.tempo),
    timeSignature: clearTimeSignature ? null : (timeSignature ?? this.timeSignature),
    sections: sections ?? this.sections,
    timeline: clearTimeline ? null : (timeline ?? this.timeline),
  );

  /// Transposes sounding key, section chords, and timeline chords by [semitones].
  ///
  /// Written chords in [sections] are spelled in the resulting [playedKey]
  /// (`nextKey - capo`), while sounding chords in [timeline] are spelled in
  /// `nextKey`.
  Song transpose(int semitones, {MusicalKey? targetKey, bool? preferFlat}) {
    if (semitones == 0 && targetKey == null && preferFlat == null) return this;
    final nextKey = targetKey ?? key?.transpose(semitones);
    final chordKey = nextKey?.transpose(-capo);
    return Song(
      title: title,
      artist: artist,
      key: nextKey,
      capo: capo,
      tempo: tempo,
      timeSignature: timeSignature,
      sections: [
        for (final s in sections)
          s.transpose(semitones, key: chordKey, preferFlat: preferFlat),
      ],
      timeline: timeline == null
          ? null
          : [
              for (final t in timeline!)
                t.transpose(semitones, key: nextKey, preferFlat: preferFlat),
            ],
    );
  }

  /// Transforms every chord in sections and timeline using [fn].
  Song mapChords(Chord Function(Chord chord) fn) => Song(
    title: title,
    artist: artist,
    key: key,
    capo: capo,
    tempo: tempo,
    timeSignature: timeSignature,
    sections: [for (final s in sections) s.mapChords(fn)],
    timeline: timeline == null ? null : [for (final t in timeline!) t.mapChord(fn)],
  );

  Map<String, Object?> toJson() => {
    'title': title,
    'artist': artist,
    if (key != null) 'key': key!.toJson(),
    'capo': capo,
    // a non-finite tempo (set by code, never parsed) cannot be JSON: left out, as fromJson refuses it
    if (tempo != null && tempo!.isFinite) 'tempo': tempo,
    if (timeSignature != null) 'time_signature': timeSignature!.label,
    'sections': [for (final s in sections) s.toJson()],
    if (timeline != null) 'timeline': [for (final t in timeline!) t.toJson()],
  };

  factory Song.fromJson(Map<String, Object?> json) {
    final rawTitle = json['title'];
    final rawArtist = json['artist'];
    if (rawTitle != null && rawTitle is! String) {
      throw FormatException('Invalid title in Song JSON: $json');
    }
    if (rawArtist != null && rawArtist is! String) {
      throw FormatException('Invalid artist in Song JSON: $json');
    }
    final title = (rawTitle as String?) ?? '';
    final artist = (rawArtist as String?) ?? '';
    final key = json['key'] == null ? null : MusicalKey.fromJson(json['key']);
    final rawCapo = json['capo'];
    if (rawCapo != null && rawCapo is! num) {
      throw FormatException('Invalid capo in Song JSON: $json');
    }
    // jsonDecode reads 1e400 as Infinity: refused like a wrong type
    if (rawCapo is num && !rawCapo.isFinite) {
      throw FormatException('Invalid capo in Song JSON: $json');
    }
    final capo = rawCapo is num ? rawCapo.toInt() : 0;
    final rawTempo = json['tempo'];
    if (rawTempo != null && (rawTempo is! num || !rawTempo.isFinite)) {
      throw FormatException('Invalid tempo in Song JSON: $json');
    }
    final tempo = rawTempo is num ? rawTempo.toDouble() : null;

    final rawSections = json['sections'];
    final sections = <SongSection>[];
    if (rawSections != null) {
      if (rawSections is! List) throw FormatException('Invalid sections list JSON: $json');
      for (final item in rawSections) {
        if (item is! Map) throw FormatException('Invalid section JSON: $item');
        sections.add(SongSection.fromJson(Map<String, Object?>.from(item)));
      }
    }

    List<TimedChord>? timeline;
    final rawTimeline = json['timeline'];
    if (rawTimeline != null) {
      if (rawTimeline is! List) throw FormatException('Invalid timeline list JSON: $json');
      timeline = [
        for (final item in rawTimeline)
          if (item is Map)
            TimedChord.fromJson(Map<String, Object?>.from(item))
          else
            throw FormatException('Invalid timeline entry JSON: $item'),
      ];
    }

    return Song(
      title: title,
      artist: artist,
      key: key,
      capo: capo,
      tempo: tempo,
      timeSignature: TimeSignature.tryParse(json['time_signature']),
      sections: sections,
      timeline: timeline,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! Song) return false;
    if (title != other.title ||
        artist != other.artist ||
        key != other.key ||
        capo != other.capo ||
        tempo != other.tempo ||
        timeSignature != other.timeSignature ||
        sections.length != other.sections.length) {
      return false;
    }
    for (var i = 0; i < sections.length; i++) {
      if (sections[i] != other.sections[i]) return false;
    }
    if ((timeline == null) != (other.timeline == null)) return false;
    if (timeline != null) {
      if (timeline!.length != other.timeline!.length) return false;
      for (var i = 0; i < timeline!.length; i++) {
        if (timeline![i] != other.timeline![i]) return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    title,
    artist,
    key,
    capo,
    tempo,
    timeSignature,
    Object.hashAll(sections),
    timeline == null ? null : Object.hashAll(timeline!),
  );
}

/// Finds the beat-index phase (`0 .. beatsPerBar - 1`) in [beats] that best matches
/// [downbeats] (within [toleranceSeconds], default 60 ms). Returns `0` when either list
/// is empty or no downbeat aligns with a beat.
int downbeatPhase(
  List<double> beats,
  List<double> downbeats, {
  int beatsPerBar = 4,
  double toleranceSeconds = 0.06,
}) {
  if (beats.isEmpty || downbeats.isEmpty || beatsPerBar <= 1) return 0;
  final votes = List<int>.filled(beatsPerBar, 0);
  var j = 0;
  for (final db in downbeats) {
    if (!db.isFinite) continue;
    while (j + 1 < beats.length && (beats[j + 1] - db).abs() <= (beats[j] - db).abs()) {
      j++;
    }
    if ((beats[j] - db).abs() <= toleranceSeconds) {
      votes[j % beatsPerBar]++;
    }
  }
  var bestPhase = 0;
  var bestVotes = 0;
  for (var p = 0; p < beatsPerBar; p++) {
    if (votes[p] > bestVotes) {
      bestVotes = votes[p];
      bestPhase = p;
    }
  }
  return bestPhase;
}

/// Estimates the beat-index phase (`0 .. beatsPerBar - 1`) directly from chord changes
/// when the user overrides [beatsPerBar] on an existing song whose cached `downbeats`
/// were computed for a different meter.
///
/// Weights chord changes by span dwell length and tonic match (if [key] is given) so
/// asymmetric vamps like Take Five (`Ebm`×3 + `Bbm`×2 in 5/4) lock Beat 1 on the tonic
/// 3-beat start rather than the 2-beat turnaround.
int downbeatPhaseFromChords(
  List<double> beats,
  List<TimedChord> chords, {
  int beatsPerBar = 4,
  MusicalKey? key,
  double toleranceSeconds = 0.12,
}) {
  if (beats.isEmpty || chords.isEmpty || beatsPerBar <= 1) return 0;
  final scores = List<double>.filled(beatsPerBar, 0.0);
  var j = 0;
  for (final c in chords) {
    if (c.chord == null || !c.start.isFinite || !c.end.isFinite) continue;
    while (j + 1 < beats.length && (beats[j + 1] - c.start).abs() <= (beats[j] - c.start).abs()) {
      j++;
    }
    if ((beats[j] - c.start).abs() <= toleranceSeconds) {
      final dwell = (c.end - c.start).clamp(0.1, 8.0);
      final tonicBoost = (key != null && c.chord!.root == key.root) ? 1.35 : 1.0;
      scores[j % beatsPerBar] += (0.5 + dwell) * tonicBoost;
    }
  }
  var bestPhase = 0;
  var bestScore = 0.0;
  for (var p = 0; p < beatsPerBar; p++) {
    if (scores[p] > bestScore) {
      bestScore = scores[p];
      bestPhase = p;
    }
  }
  return bestPhase;
}
