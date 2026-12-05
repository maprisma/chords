/// Rhythm presets, bar-step patterns, pure-Dart rhythm extraction from song analyses,
/// file-backed preset library (`~/.local/share/maprisma-chords/rhythms/`), JSON
/// import/export, curated starter packs, and hardened HTTPS pack downloads.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data' show BytesBuilder;

import 'package:maprisma_core_kit/files.dart'
    show
        StagingFile,
        chmodPath,
        makePrivateFolder,
        readRegularNoFollow,
        requirePrivateFolder,
        PrivateFolder,
        withFileLock;
import 'package:path/path.dart' as p;

import 'ai/sanitize.dart' show clipLine, dropInvisible;
import 'band.dart';
import 'song.dart';
import 'styles.dart';

// ---------------------------------------------------------------------------
// Bounds & constants
// ---------------------------------------------------------------------------

/// Minimum and maximum tempo (BPM) accepted for a [RhythmPreset].
const double minRhythmBpm = 30.0;
const double maxRhythmBpm = 240.0;

/// Allowed time-signature numerator (`beatsPerBar`) bounds.
const int minBeatsPerBar = 2;
const int maxBeatsPerBar = 12;

/// Allowed steps per beat (`subdivision`) bounds.
const int minSubdivision = 1;
const int maxSubdivision = 4;

/// Allowed swing feel ratio (`0.0` straight .. `0.5` heavy shuffle).
const double minRhythmSwing = 0.0;
const double maxRhythmSwing = 0.5;

/// Allowed bar count per looping pattern (`1..4`).
const int minRhythmBars = 1;
const int maxRhythmBars = 4;

/// Maximum local rhythm JSON file size read by [RhythmLibrary] (256 KiB).
const int maxRhythmFileBytes = 256 * 1024;

/// Maximum built-in favourites metadata file size (64 KiB).
const int _maxFavouritesBytes = 64 * 1024;

/// Hard byte cap for HTTPS rhythm preset/pack downloads (512 KiB).
const int maxRhythmDownloadBytes = 512 * 1024;

/// Maximum number of presets imported from a single pack file or URL.
const int maxRhythmImportPresets = 100;

/// Text bounds for sanitized preset metadata.
const int maxRhythmNameChars = 80;
const int maxRhythmDescriptionChars = 400;
const int maxRhythmTags = 24;
const int maxRhythmTagChars = 32;

final _validPresetId = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');

/// A song library entry id (the library's own id format).
final _validSongId = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
final _tempRandom = math.Random.secure();

// ---------------------------------------------------------------------------
// Error type
// ---------------------------------------------------------------------------

/// Error thrown by [RhythmLibrary] and [fetchRhythmPresetsFromUrl].
final class RhythmError implements Exception {
  RhythmError(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'RhythmError($code): $message';
}

// ---------------------------------------------------------------------------
// Core enums & value types
// ---------------------------------------------------------------------------

/// Origin of a [RhythmPreset].
enum RhythmSource {
  builtin('builtin'),
  custom('custom'),
  song('song'),
  ai('ai'),
  web('web'),
  file('file');

  const RhythmSource(this.id);

  /// Wire/JSON identifier (`'builtin'`, `'custom'`, `'song'`, `'ai'`, `'web'`, `'file'`).
  final String id;

  static RhythmSource? tryParse(Object? raw) {
    if (raw is! String) return null;
    final low = raw.trim().toLowerCase();
    for (final v in values) {
      if (v.id == low) return v;
    }
    return null;
  }
}

/// Selectable percussion instrument sound kit for a [RhythmPreset].
enum RhythmKit {
  acoustic('acoustic', 'Acoustic Kit'),
  cajon('cajon', 'Cajón & Shaker'),
  latin('latin', 'Latin Percussion'),
  jazz('jazz', 'Jazz Brushes'),
  electronic('electronic', 'Electronic 808'),
  woodblock('woodblock', 'Woodblock'),
  tabla('tabla', 'Tabla & Manjira'),
  djembe('djembe', 'Djembe & Shekere'),
  darbuka('darbuka', 'Darbuka & Riq'),
  taiko('taiko', 'Taiko & Hyōshigi');

  const RhythmKit(this.id, this.label);

  /// Wire/JSON identifier (`'acoustic'`, `'cajon'`, `'latin'`, `'jazz'`, `'electronic'`, `'woodblock'`, `'tabla'`, `'djembe'`, `'darbuka'`, `'taiko'`).
  final String id;

  /// English UI label / translation key.
  final String label;

  static RhythmKit? tryParse(Object? raw) {
    if (raw is RhythmKit) return raw;
    if (raw is! String) return null;
    final low = raw.trim().toLowerCase();
    for (final v in values) {
      if (v.id == low) return v;
    }
    return null;
  }

  static RhythmKit parse(Object? raw) => tryParse(raw) ?? RhythmKit.acoustic;
}

/// Guitar strumming stroke on one rhythmic step.
enum StrumStroke {
  rest('-'),
  down('D'),
  up('U'),
  mute('X');

  const StrumStroke(this.wire);

  /// Single-character wire representation (`'-'`, `'D'`, `'U'`, `'X'`).
  final String wire;

  /// Whether this stroke produces a strum or percussive chuck (not a rest).
  bool get isAudible => this != rest;

  static StrumStroke? tryParse(Object? raw) {
    if (raw is! String) return null;
    switch (raw.trim().toUpperCase()) {
      case '-':
      case '.':
      case 'REST':
        return StrumStroke.rest;
      case 'D':
      case 'DOWN':
        return StrumStroke.down;
      case 'U':
      case 'UP':
        return StrumStroke.up;
      case 'X':
      case 'MUTE':
      case 'CHUCK':
        return StrumStroke.mute;
      default:
        return null;
    }
  }
}

double _clampVel(double v) => v.isFinite ? v.clamp(0.0, 1.0) : 0.0;
double _round2(double v) => (v * 100.0).round() / 100.0;
double _round3(double v) => (v * 1000.0).round() / 1000.0;

/// One grid step in a [RhythmPreset] carrying guitar strum, drum kit velocities,
/// metronome click, and accent flag.
final class RhythmStep {
  factory RhythmStep({
    StrumStroke strum = StrumStroke.rest,
    double kick = 0.0,
    double snare = 0.0,
    double hat = 0.0,
    double click = 0.0,
    bool accent = false,
  }) => RhythmStep._(
    strum: strum,
    kick: _clampVel(kick),
    snare: _clampVel(snare),
    hat: _clampVel(hat),
    click: _clampVel(click),
    accent: accent,
  );

  const RhythmStep._({
    required this.strum,
    required this.kick,
    required this.snare,
    required this.hat,
    required this.click,
    required this.accent,
  });

  /// A silent step with all velocities zeroed.
  static const empty = RhythmStep._(
    strum: StrumStroke.rest,
    kick: 0.0,
    snare: 0.0,
    hat: 0.0,
    click: 0.0,
    accent: false,
  );

  final StrumStroke strum;
  final double kick;
  final double snare;
  final double hat;
  final double click;
  final bool accent;

  RhythmStep copyWith({
    StrumStroke? strum,
    double? kick,
    double? snare,
    double? hat,
    double? click,
    bool? accent,
  }) => RhythmStep(
    strum: strum ?? this.strum,
    kick: kick ?? this.kick,
    snare: snare ?? this.snare,
    hat: hat ?? this.hat,
    click: click ?? this.click,
    accent: accent ?? this.accent,
  );

  Map<String, Object?> toJson() => {
    'strum': strum.wire,
    'kick': _round3(kick),
    'snare': _round3(snare),
    'hat': _round3(hat),
    'click': _round3(click),
    'accent': accent,
  };

  factory RhythmStep.fromJson(Map<String, Object?> json) {
    final rawStrum = json['strum'];
    final strum = rawStrum == null ? StrumStroke.rest : StrumStroke.tryParse(rawStrum);
    if (strum == null) {
      throw FormatException('Invalid RhythmStep strum: $rawStrum');
    }
    double readVel(String field) {
      final raw = json[field];
      if (raw == null) return 0.0;
      if (raw is! num) throw FormatException('Invalid RhythmStep $field: $raw');
      final v = raw.toDouble();
      if (!v.isFinite || v < 0.0 || v > 1.0) {
        throw FormatException('RhythmStep $field out of range 0..1: $raw');
      }
      return v;
    }

    final rawAccent = json['accent'];
    if (rawAccent != null && rawAccent is! bool) {
      throw FormatException('Invalid RhythmStep accent: $rawAccent');
    }
    return RhythmStep._(
      strum: strum,
      kick: readVel('kick'),
      snare: readVel('snare'),
      hat: readVel('hat'),
      click: readVel('click'),
      accent: (rawAccent as bool?) ?? false,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is RhythmStep &&
      strum == other.strum &&
      kick == other.kick &&
      snare == other.snare &&
      hat == other.hat &&
      click == other.click &&
      accent == other.accent;

  @override
  int get hashCode => Object.hash(strum, kick, snare, hat, click, accent);

  @override
  String toString() =>
      'RhythmStep(${strum.wire}, k:${_round2(kick)}, s:${_round2(snare)}, h:${_round2(hat)}, c:${_round2(click)}${accent ? ', !' : ''})';
}

/// A complete rhythm groove preset (time signature, tempo, swing, drums, strums, click).
final class RhythmPreset {
  factory RhythmPreset({
    required String id,
    required String name,
    String description = '',
    RhythmSource source = RhythmSource.custom,
    String? sourceSongId,
    String? sourceUrl,
    String style = 'other',
    String kit = 'acoustic',
    List<String> tags = const [],
    bool favourite = false,
    required double bpm,
    required int beatsPerBar,
    int beatUnit = 4,
    required int subdivision,
    double swing = 0.0,
    int bars = 1,
    required List<RhythmStep> steps,
    DateTime? addedAt,
    DateTime? lastPlayedAt,
  }) {
    if (!bpm.isFinite || bpm < minRhythmBpm || bpm > maxRhythmBpm) {
      throw ArgumentError.value(bpm, 'bpm', 'must be finite and in $minRhythmBpm..$maxRhythmBpm');
    }
    if (beatsPerBar < minBeatsPerBar || beatsPerBar > maxBeatsPerBar) {
      throw RangeError.range(beatsPerBar, minBeatsPerBar, maxBeatsPerBar, 'beatsPerBar');
    }
    if (beatUnit != 4 && beatUnit != 8) {
      throw ArgumentError.value(beatUnit, 'beatUnit', 'must be 4 or 8');
    }
    if (subdivision < minSubdivision || subdivision > maxSubdivision) {
      throw RangeError.range(subdivision, minSubdivision, maxSubdivision, 'subdivision');
    }
    if (!swing.isFinite || swing < minRhythmSwing || swing > maxRhythmSwing) {
      throw ArgumentError.value(swing, 'swing', 'must be finite and in $minRhythmSwing..$maxRhythmSwing');
    }
    if (bars < minRhythmBars || bars > maxRhythmBars) {
      throw RangeError.range(bars, minRhythmBars, maxRhythmBars, 'bars');
    }
    final expectedSteps = beatsPerBar * subdivision * bars;
    if (steps.length != expectedSteps) {
      throw ArgumentError.value(
        steps.length,
        'steps.length',
        'expected $expectedSteps ($beatsPerBar * $subdivision * $bars)',
      );
    }
    return RhythmPreset._(
      id: id,
      name: name,
      description: description,
      source: source,
      sourceSongId: sourceSongId,
      sourceUrl: sourceUrl,
      style: style,
      kit: RhythmKit.parse(kit).id,
      tags: List<String>.unmodifiable(tags),
      favourite: favourite,
      bpm: bpm,
      beatsPerBar: beatsPerBar,
      beatUnit: beatUnit,
      subdivision: subdivision,
      swing: swing,
      bars: bars,
      steps: List<RhythmStep>.unmodifiable(steps),
      addedAt: addedAt?.toUtc(),
      lastPlayedAt: lastPlayedAt?.toUtc(),
    );
  }

  const RhythmPreset._({
    required this.id,
    required this.name,
    required this.description,
    required this.source,
    required this.sourceSongId,
    required this.sourceUrl,
    required this.style,
    required this.kit,
    required this.tags,
    required this.favourite,
    required this.bpm,
    required this.beatsPerBar,
    required this.beatUnit,
    required this.subdivision,
    required this.swing,
    required this.bars,
    required this.steps,
    required this.addedAt,
    required this.lastPlayedAt,
  });

  final String id;
  final String name;
  final String description;
  final RhythmSource source;
  final String? sourceSongId;
  final String? sourceUrl;
  final String style;
  final String kit;
  final List<String> tags;
  final bool favourite;
  final double bpm;
  final int beatsPerBar;
  final int beatUnit;
  final int subdivision;
  final double swing;
  final int bars;
  final List<RhythmStep> steps;
  final DateTime? addedAt;
  final DateTime? lastPlayedAt;

  /// Human-readable time signature (e.g. `'4/4'`, `'5/4'`, `'6/8'`, `'7/8'`).
  String get timeSignatureLabel => '$beatsPerBar/$beatUnit';

  /// Number of grid steps in one bar (`beatsPerBar * subdivision`).
  int get stepsPerBar => beatsPerBar * subdivision;

  /// Total steps across all bars (`stepsPerBar * bars`).
  int get totalSteps => stepsPerBar * bars;

  /// Whether this preset ships as a read-only built-in preset.
  bool get isBuiltIn => source == RhythmSource.builtin;

  /// Compact strum summary (e.g. `'D - D U - U D U'`, or bars separated by `' | '`).
  String get strumSummary {
    if (bars <= 1) {
      return [for (final s in steps) s.strum.wire].join(' ');
    }
    final perBar = stepsPerBar;
    final barParts = <String>[];
    for (var b = 0; b < bars; b++) {
      final start = b * perBar;
      barParts.add([for (var i = 0; i < perBar; i++) steps[start + i].strum.wire].join(' '));
    }
    return barParts.join(' | ');
  }

  /// Serializes [steps] into the compact step list expected by the audio rhythm engine.
  List<Map<String, Object?>> toEngineStepsJson() => [for (final s in steps) s.toJson()];

  RhythmPreset copyWith({
    String? id,
    String? name,
    String? description,
    RhythmSource? source,
    String? sourceSongId,
    bool clearSourceSongId = false,
    String? sourceUrl,
    bool clearSourceUrl = false,
    String? style,
    String? kit,
    List<String>? tags,
    bool? favourite,
    double? bpm,
    int? beatsPerBar,
    int? beatUnit,
    int? subdivision,
    double? swing,
    int? bars,
    List<RhythmStep>? steps,
    DateTime? addedAt,
    bool clearAddedAt = false,
    DateTime? lastPlayedAt,
    bool clearLastPlayedAt = false,
  }) {
    final nextBeats = (beatsPerBar ?? this.beatsPerBar).clamp(minBeatsPerBar, maxBeatsPerBar);
    final nextUnit = beatUnit ?? this.beatUnit;
    final nextSub = (subdivision ?? this.subdivision).clamp(minSubdivision, maxSubdivision);
    final nextBars = (bars ?? this.bars).clamp(minRhythmBars, maxRhythmBars);
    final nextTotal = nextBeats * nextSub * nextBars;
    List<RhythmStep> nextSteps;
    if (steps != null) {
      nextSteps = steps;
    } else if (nextTotal == this.steps.length) {
      nextSteps = this.steps;
    } else {
      // Resize smoothly when grid dimensions change without explicit replacement steps.
      nextSteps = List<RhythmStep>.generate(
        nextTotal,
        (i) => i < this.steps.length ? this.steps[i] : this.steps[i % this.steps.length],
      );
    }
    final nextBpm = bpm == null ? this.bpm : (bpm.isFinite ? bpm.clamp(minRhythmBpm, maxRhythmBpm) : this.bpm);
    final nextSwing =
        swing == null ? this.swing : (swing.isFinite ? swing.clamp(minRhythmSwing, maxRhythmSwing) : this.swing);

    return RhythmPreset(
      id: id ?? this.id,
      name: name ?? this.name,
      description: description ?? this.description,
      source: source ?? this.source,
      sourceSongId: clearSourceSongId ? null : (sourceSongId ?? this.sourceSongId),
      sourceUrl: clearSourceUrl ? null : (sourceUrl ?? this.sourceUrl),
      style: style ?? this.style,
      kit: kit ?? this.kit,
      tags: tags ?? this.tags,
      favourite: favourite ?? this.favourite,
      bpm: nextBpm,
      beatsPerBar: nextBeats,
      beatUnit: nextUnit,
      subdivision: nextSub,
      swing: nextSwing,
      bars: nextBars,
      steps: nextSteps,
      addedAt: clearAddedAt ? null : (addedAt ?? this.addedAt),
      lastPlayedAt: clearLastPlayedAt ? null : (lastPlayedAt ?? this.lastPlayedAt),
    );
  }

  Map<String, Object?> toJson() => {
    'version': 1,
    'id': id,
    'name': name,
    'description': description,
    'source': source.id,
    if (sourceSongId != null) 'source_song_id': sourceSongId,
    if (sourceUrl != null) 'source_url': sourceUrl,
    'style': style,
    'kit': kit,
    'tags': tags,
    'favourite': favourite,
    'bpm': _round2(bpm),
    'beats_per_bar': beatsPerBar,
    'beat_unit': beatUnit,
    'subdivision': subdivision,
    'swing': _round3(swing),
    'bars': bars,
    'steps': [for (final s in steps) s.toJson()],
    if (addedAt != null) 'added_at': addedAt!.toUtc().toIso8601String(),
    if (lastPlayedAt != null) 'last_played_at': lastPlayedAt!.toUtc().toIso8601String(),
  };

  factory RhythmPreset.fromJson(Map<String, Object?> json) {
    final version = json['version'];
    if (version != null && version != 1) {
      throw FormatException('Unsupported RhythmPreset version: $version');
    }
    final rawId = json['id'];
    final rawName = json['name'];
    if (rawId is! String || rawId.trim().isEmpty) {
      throw FormatException('Invalid RhythmPreset id: $rawId');
    }
    if (rawName is! String || rawName.trim().isEmpty) {
      throw FormatException('Invalid RhythmPreset name: $rawName');
    }

    final rawDesc = json['description'];
    if (rawDesc != null && rawDesc is! String) {
      throw FormatException('Invalid RhythmPreset description: $rawDesc');
    }

    final rawSource = json['source'];
    final source = rawSource == null ? RhythmSource.custom : RhythmSource.tryParse(rawSource);
    if (source == null) {
      throw FormatException('Invalid RhythmPreset source: $rawSource');
    }

    final rawSongId = json['source_song_id'];
    if (rawSongId != null && rawSongId is! String) {
      throw FormatException('Invalid RhythmPreset source_song_id: $rawSongId');
    }

    final rawUrl = json['source_url'];
    if (rawUrl != null && rawUrl is! String) {
      throw FormatException('Invalid RhythmPreset source_url: $rawUrl');
    }

    final rawStyle = json['style'];
    if (rawStyle != null && rawStyle is! String) {
      throw FormatException('Invalid RhythmPreset style: $rawStyle');
    }

    final rawKit = json['kit'];
    if (rawKit != null && rawKit is! String) {
      throw FormatException('Invalid RhythmPreset kit: $rawKit');
    }

    final rawTags = json['tags'];
    if (rawTags != null && rawTags is! List) {
      throw FormatException('Invalid RhythmPreset tags: $rawTags');
    }
    final tags = <String>[];
    if (rawTags is List) {
      for (final t in rawTags) {
        if (t is! String) throw FormatException('Invalid tag in RhythmPreset: $t');
        final clean = clipLine(t, maxRhythmTagChars);
        if (clean.isNotEmpty && !tags.contains(clean) && tags.length < maxRhythmTags) {
          tags.add(clean);
        }
      }
    }

    final rawFav = json['favourite'];
    if (rawFav != null && rawFav is! bool) {
      throw FormatException('Invalid RhythmPreset favourite: $rawFav');
    }

    final rawBpm = json['bpm'];
    if (rawBpm is! num) throw FormatException('Invalid RhythmPreset bpm: $rawBpm');
    final bpm = rawBpm.toDouble();
    if (!bpm.isFinite || bpm < minRhythmBpm || bpm > maxRhythmBpm) {
      throw FormatException('RhythmPreset bpm out of range ($minRhythmBpm..$maxRhythmBpm): $bpm');
    }

    final rawBeats = json['beats_per_bar'];
    if (rawBeats is! int || rawBeats < minBeatsPerBar || rawBeats > maxBeatsPerBar) {
      throw FormatException('Invalid RhythmPreset beats_per_bar: $rawBeats');
    }

    final rawUnit = json['beat_unit'];
    final beatUnit = rawUnit ?? 4;
    if (beatUnit is! int || (beatUnit != 4 && beatUnit != 8)) {
      throw FormatException('Invalid RhythmPreset beat_unit (must be 4 or 8): $rawUnit');
    }

    final rawSub = json['subdivision'];
    if (rawSub is! int || rawSub < minSubdivision || rawSub > maxSubdivision) {
      throw FormatException('Invalid RhythmPreset subdivision: $rawSub');
    }

    final rawSwing = json['swing'];
    if (rawSwing != null && rawSwing is! num) {
      throw FormatException('Invalid RhythmPreset swing: $rawSwing');
    }
    final swing = rawSwing is num ? rawSwing.toDouble() : 0.0;
    if (!swing.isFinite || swing < minRhythmSwing || swing > maxRhythmSwing) {
      throw FormatException('RhythmPreset swing out of range ($minRhythmSwing..$maxRhythmSwing): $swing');
    }

    final rawBars = json['bars'];
    final bars = rawBars ?? 1;
    if (bars is! int || bars < minRhythmBars || bars > maxRhythmBars) {
      throw FormatException('Invalid RhythmPreset bars: $rawBars');
    }

    final rawSteps = json['steps'];
    final expectedSteps = rawBeats * rawSub * bars;
    if (rawSteps is! List || rawSteps.length != expectedSteps) {
      throw FormatException(
        'Invalid RhythmPreset steps length: expected $expectedSteps, got ${rawSteps is List ? rawSteps.length : rawSteps.runtimeType}',
      );
    }
    final steps = <RhythmStep>[];
    for (final item in rawSteps) {
      if (item is! Map) throw FormatException('Invalid RhythmStep entry: $item');
      steps.add(RhythmStep.fromJson(Map<String, Object?>.from(item)));
    }

    DateTime? parseOptDate(String field) {
      final raw = json[field];
      if (raw == null) return null;
      if (raw is! String) throw FormatException('Invalid RhythmPreset $field: $raw');
      return DateTime.parse(raw).toUtc();
    }

    final name = clipLine(rawName, maxRhythmNameChars);
    if (name.isEmpty) {
      throw FormatException('RhythmPreset name is empty after sanitization');
    }

    return RhythmPreset(
      id: rawId.trim(),
      name: name,
      description: clipLine((rawDesc as String?) ?? '', maxRhythmDescriptionChars),
      source: source,
      // a stored file is untrusted too: only a library entry id and a clean https URL stay
      sourceSongId: (rawSongId is String && _validSongId.hasMatch(rawSongId.trim())) ? rawSongId.trim() : null,
      sourceUrl: _sanitizeHttpsUrl(rawUrl),
      style: normalizeStyle(rawStyle) ?? 'other',
      kit: RhythmKit.parse(rawKit).id,
      tags: tags,
      favourite: (rawFav as bool?) ?? false,
      bpm: bpm,
      beatsPerBar: rawBeats,
      beatUnit: beatUnit,
      subdivision: rawSub,
      swing: swing,
      bars: bars,
      steps: steps,
      addedAt: parseOptDate('added_at'),
      lastPlayedAt: parseOptDate('last_played_at'),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! RhythmPreset) return false;
    if (id != other.id ||
        name != other.name ||
        description != other.description ||
        source != other.source ||
        sourceSongId != other.sourceSongId ||
        sourceUrl != other.sourceUrl ||
        style != other.style ||
        kit != other.kit ||
        favourite != other.favourite ||
        bpm != other.bpm ||
        beatsPerBar != other.beatsPerBar ||
        beatUnit != other.beatUnit ||
        subdivision != other.subdivision ||
        swing != other.swing ||
        bars != other.bars ||
        addedAt != other.addedAt ||
        lastPlayedAt != other.lastPlayedAt ||
        tags.length != other.tags.length ||
        steps.length != other.steps.length) {
      return false;
    }
    for (var i = 0; i < tags.length; i++) {
      if (tags[i] != other.tags[i]) return false;
    }
    for (var i = 0; i < steps.length; i++) {
      if (steps[i] != other.steps[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    id,
    name,
    description,
    source,
    sourceSongId,
    sourceUrl,
    style,
    kit,
    favourite,
    bpm,
    beatsPerBar,
    beatUnit,
    subdivision,
    swing,
    bars,
    addedAt,
    lastPlayedAt,
    Object.hashAll(tags),
    Object.hashAll(steps),
  );

  @override
  String toString() => 'RhythmPreset($id, "$name", $timeSignatureLabel @ ${_round2(bpm)} BPM)';
}

// ---------------------------------------------------------------------------
// Step builder helper for concise, readable preset definitions
// ---------------------------------------------------------------------------

List<RhythmStep> _buildSteps({
  required String strums,
  required List<double> kick,
  required List<double> snare,
  required List<double> hat,
  required List<double> click,
  Set<int> accents = const {0},
}) {
  final tokens = strums.trim().split(RegExp(r'\s+'));
  final n = tokens.length;
  assert(kick.length == n && snare.length == n && hat.length == n && click.length == n);
  return [
    for (var i = 0; i < n; i++)
      RhythmStep(
        strum: StrumStroke.tryParse(tokens[i]) ?? StrumStroke.rest,
        kick: kick[i],
        snare: snare[i],
        hat: hat[i],
        click: click[i],
        accent: accents.contains(i),
      ),
  ];
}

// ---------------------------------------------------------------------------
// 14 Built-in Rhythm Presets
// ---------------------------------------------------------------------------

/// The 14 musically authentic built-in rhythm presets shipped with Maprisma Chords.
final List<RhythmPreset> builtInRhythmPresets = List<RhythmPreset>.unmodifiable([
  // 1. Basic Rock (4/4, 112 BPM)
  RhythmPreset(
    id: 'builtin_basic_rock',
    name: 'Basic Rock',
    description: 'Driving 4/4 rock beat with steady eighth-note hi-hat, kick on 1 & 3+, and crisp backbeat on 2 & 4.',
    source: RhythmSource.builtin,
    style: 'rock',
    kit: 'acoustic',
    tags: const ['4/4', 'rock', 'backbeat', 'beginner'],
    bpm: 112,
    beatsPerBar: 4,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.0,
    bars: 1,
    steps: _buildSteps(
      strums: 'D - D U D - D U',
      kick:   [1.00, 0.00, 0.00, 0.00, 0.92, 0.60, 0.00, 0.00],
      snare:  [0.00, 0.00, 0.95, 0.00, 0.00, 0.00, 1.00, 0.00],
      hat:    [0.85, 0.55, 0.78, 0.55, 0.82, 0.55, 0.78, 0.62],
      click:  [1.00, 0.00, 0.60, 0.00, 0.75, 0.00, 0.60, 0.00],
      accents: const {0},
    ),
  ),

  // 2. Campfire Folk (4/4, 100 BPM — classic D - D U - U D U)
  RhythmPreset(
    id: 'builtin_campfire_folk',
    name: 'Campfire Folk',
    description: 'The iconic acoustic campfire strumming pattern (D - D U - U D U) with warm acoustic pulse.',
    source: RhythmSource.builtin,
    style: 'folk',
    kit: 'cajon',
    tags: const ['4/4', 'folk', 'campfire', 'acoustic', 'beginner'],
    bpm: 100,
    beatsPerBar: 4,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.0,
    bars: 1,
    steps: _buildSteps(
      strums: 'D - D U - U D U',
      kick:   [0.92, 0.00, 0.00, 0.45, 0.00, 0.72, 0.00, 0.00],
      snare:  [0.00, 0.00, 0.68, 0.00, 0.00, 0.00, 0.74, 0.00],
      hat:    [0.58, 0.35, 0.52, 0.38, 0.55, 0.42, 0.52, 0.40],
      click:  [1.00, 0.00, 0.55, 0.00, 0.72, 0.00, 0.55, 0.00],
      accents: const {0},
    ),
  ),

  // 3. Pop Ballad (4/4, 82 BPM)
  RhythmPreset(
    id: 'builtin_pop_ballad',
    name: 'Pop Ballad',
    description: 'Spacious slow 4/4 pop ballad groove with gentle eighth-note motion and lyrical backbeat.',
    source: RhythmSource.builtin,
    style: 'pop',
    kit: 'acoustic',
    tags: const ['4/4', 'pop', 'ballad', 'slow'],
    bpm: 82,
    beatsPerBar: 4,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.0,
    bars: 1,
    steps: _buildSteps(
      strums: 'D - D - D U D U',
      kick:   [0.90, 0.00, 0.00, 0.00, 0.78, 0.50, 0.00, 0.00],
      snare:  [0.00, 0.00, 0.78, 0.00, 0.00, 0.00, 0.85, 0.00],
      hat:    [0.62, 0.36, 0.54, 0.36, 0.58, 0.36, 0.54, 0.42],
      click:  [1.00, 0.00, 0.55, 0.00, 0.70, 0.00, 0.55, 0.00],
      accents: const {0},
    ),
  ),

  // 4. Blues Shuffle (4/4, 96 BPM, swing 0.33)
  RhythmPreset(
    id: 'builtin_blues_shuffle',
    name: 'Blues Shuffle',
    description: 'Classic 12-bar triplet shuffle groove with swung eighth notes, crisp backbeat, and percussive chucks.',
    source: RhythmSource.builtin,
    style: 'blues',
    kit: 'acoustic',
    tags: const ['4/4', 'blues', 'shuffle', 'swing'],
    bpm: 96,
    beatsPerBar: 4,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.33,
    bars: 1,
    steps: _buildSteps(
      strums: 'D U X U D U X U',
      kick:   [0.95, 0.00, 0.00, 0.45, 0.88, 0.00, 0.00, 0.50],
      snare:  [0.00, 0.00, 0.90, 0.00, 0.00, 0.00, 0.95, 0.00],
      hat:    [0.85, 0.55, 0.75, 0.62, 0.82, 0.55, 0.75, 0.65],
      click:  [1.00, 0.00, 0.65, 0.00, 0.75, 0.00, 0.65, 0.00],
      accents: const {0},
    ),
  ),

  // 5. Take Five Jazz (5/4, 170 BPM, swing 0.30, 3+2 grouping!)
  RhythmPreset(
    id: 'builtin_take_five_5_4',
    name: 'Take Five Jazz',
    description: 'Iconic 5/4 jazz groove in 3+2 grouping (accents on beats 1 & 4) with swung ride and syncopated comping.',
    source: RhythmSource.builtin,
    style: 'jazz',
    kit: 'jazz',
    tags: const ['5/4', 'odd-meter', 'jazz', 'swing', 'take-five'],
    bpm: 170,
    beatsPerBar: 5,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.30,
    bars: 1,
    steps: _buildSteps(
      strums: 'D - D U D - D - D U',
      kick:   [0.90, 0.00, 0.00, 0.00, 0.00, 0.00, 0.82, 0.00, 0.00, 0.00],
      snare:  [0.00, 0.00, 0.75, 0.00, 0.52, 0.00, 0.00, 0.00, 0.80, 0.00],
      hat:    [0.90, 0.00, 0.80, 0.65, 0.75, 0.00, 0.88, 0.65, 0.76, 0.52],
      click:  [1.00, 0.00, 0.50, 0.00, 0.50, 0.00, 0.85, 0.00, 0.50, 0.00],
      accents: const {0, 6}, // Beat 1 and Beat 4 (3+2 grouping)
    ),
  ),

  // 6. Jazz Swing Ride (4/4, 132 BPM, swing 0.33)
  RhythmPreset(
    id: 'builtin_jazz_swing',
    name: 'Jazz Swing Ride',
    description: 'Classic jazz swing ride pattern (spang-a-lang) with feathered kick, 2 & 4 chick, and Freddie Green comping.',
    source: RhythmSource.builtin,
    style: 'jazz',
    kit: 'jazz',
    tags: const ['4/4', 'jazz', 'swing', 'ride'],
    bpm: 132,
    beatsPerBar: 4,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.33,
    bars: 1,
    steps: _buildSteps(
      strums: 'D - - U D - - U',
      kick:   [0.48, 0.00, 0.00, 0.00, 0.42, 0.00, 0.00, 0.00],
      snare:  [0.00, 0.00, 0.38, 0.00, 0.00, 0.00, 0.35, 0.48],
      hat:    [0.86, 0.00, 0.92, 0.66, 0.82, 0.00, 0.92, 0.70],
      click:  [1.00, 0.00, 0.72, 0.00, 0.65, 0.00, 0.72, 0.00],
      accents: const {0},
    ),
  ),

  // 7. Classic Waltz (3/4, 108 BPM, boom-chick-chick)
  RhythmPreset(
    id: 'builtin_waltz_3_4',
    name: 'Classic Waltz',
    description: 'Traditional 3/4 waltz feel (boom-chick-chick) with strong beat 1 and light beats 2 & 3.',
    source: RhythmSource.builtin,
    style: 'folk',
    kit: 'acoustic',
    tags: const ['3/4', 'waltz', 'folk', 'acoustic'],
    bpm: 108,
    beatsPerBar: 3,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.0,
    bars: 1,
    steps: _buildSteps(
      strums: 'D - D U D U',
      kick:   [0.95, 0.00, 0.00, 0.00, 0.00, 0.00],
      snare:  [0.00, 0.00, 0.68, 0.00, 0.62, 0.00],
      hat:    [0.72, 0.00, 0.62, 0.36, 0.60, 0.38],
      click:  [1.00, 0.00, 0.55, 0.00, 0.55, 0.00],
      accents: const {0},
    ),
  ),

  // 8. 6/8 Ballad & Folk (6/8, 138 BPM, 1-2-3 4-5-6 with accent on 1 & 4)
  RhythmPreset(
    id: 'builtin_irish_6_8',
    name: '6/8 Ballad & Folk',
    description: 'Compound 6/8 feel (1-2-3 4-5-6) with accents on beats 1 & 4, great for Celtic folk and slow rock ballads.',
    source: RhythmSource.builtin,
    style: 'folk',
    kit: 'acoustic',
    tags: const ['6/8', 'compound', 'folk', 'irish', 'ballad'],
    bpm: 138,
    beatsPerBar: 6,
    beatUnit: 8,
    subdivision: 1,
    swing: 0.0,
    bars: 1,
    steps: _buildSteps(
      strums: 'D U D D U D',
      kick:   [0.95, 0.00, 0.45, 0.60, 0.00, 0.00],
      snare:  [0.00, 0.00, 0.00, 0.90, 0.00, 0.00],
      hat:    [0.85, 0.45, 0.50, 0.82, 0.45, 0.55],
      click:  [1.00, 0.40, 0.40, 0.85, 0.40, 0.40],
      accents: const {0, 3}, // Beats 1 and 4
    ),
  ),

  // 9. Reggae Off-Beat Skank (4/4, 84 BPM, one-drop on 3, skank upstrokes on &)
  RhythmPreset(
    id: 'builtin_reggae_skank',
    name: 'Reggae Off-Beat Skank',
    description: 'Roots reggae one-drop groove with kick & rimshot on beat 3 and choppy guitar skank upstrokes on the off-beats.',
    source: RhythmSource.builtin,
    style: 'reggae',
    kit: 'latin',
    tags: const ['4/4', 'reggae', 'one-drop', 'skank'],
    bpm: 84,
    beatsPerBar: 4,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.12,
    bars: 1,
    steps: _buildSteps(
      strums: '- U - U - U - U',
      kick:   [0.00, 0.00, 0.00, 0.00, 1.00, 0.00, 0.00, 0.00],
      snare:  [0.00, 0.00, 0.00, 0.00, 0.95, 0.00, 0.00, 0.00],
      hat:    [0.52, 0.78, 0.48, 0.78, 0.65, 0.78, 0.48, 0.82],
      click:  [0.95, 0.00, 0.55, 0.00, 0.88, 0.00, 0.55, 0.00],
      accents: const {0, 4},
    ),
  ),

  // 10. Bossa Nova Groove (4/4, 128 BPM, 2-bar syncopated Brazilian clave)
  RhythmPreset(
    id: 'builtin_bossa_nova',
    name: 'Bossa Nova Groove',
    description: 'Authentic two-bar Brazilian bossa nova with surdo bass pulse and syncopated cross-stick clave.',
    source: RhythmSource.builtin,
    style: 'latin',
    kit: 'latin',
    tags: const ['4/4', 'latin', 'bossa-nova', 'clave', 'syncopated'],
    bpm: 128,
    beatsPerBar: 4,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.0,
    bars: 2,
    steps: _buildSteps(
      //        Bar 1: 1  &  2  &  3  &  4  &   Bar 2: 1  &  2  &  3  &  4  &
      strums: 'D - - U - D - U - - D - - U D -',
      kick:   [0.90, 0.00, 0.00, 0.65, 0.85, 0.00, 0.00, 0.65, 0.90, 0.00, 0.00, 0.65, 0.85, 0.00, 0.00, 0.65],
      snare:  [0.82, 0.00, 0.00, 0.82, 0.00, 0.00, 0.82, 0.00, 0.00, 0.00, 0.82, 0.00, 0.00, 0.82, 0.00, 0.00],
      hat:    [0.58, 0.40, 0.52, 0.40, 0.56, 0.40, 0.52, 0.42, 0.58, 0.40, 0.52, 0.40, 0.56, 0.40, 0.52, 0.42],
      click:  [1.00, 0.00, 0.55, 0.00, 0.70, 0.00, 0.55, 0.00, 1.00, 0.00, 0.55, 0.00, 0.70, 0.00, 0.55, 0.00],
      accents: const {0, 8},
    ),
  ),

  // 11. Funk 16th Groove (4/4, 102 BPM, subdivision=4 with muted X chucks!)
  RhythmPreset(
    id: 'builtin_funk_16th',
    name: 'Funk 16th Groove',
    description: 'Tight sixteenth-note funk pocket with ghosted snare, syncopated kick, and crisp muted X guitar chucks.',
    source: RhythmSource.builtin,
    style: 'funk',
    kit: 'electronic',
    tags: const ['4/4', 'funk', '16th', 'groove', 'chucks'],
    bpm: 102,
    beatsPerBar: 4,
    beatUnit: 4,
    subdivision: 4,
    swing: 0.08,
    bars: 1,
    steps: _buildSteps(
      //        1  e  &  a  2  e  &  a  3  e  &  a  4  e  &  a
      strums: 'D X U X D X U X X U D X D X U X',
      kick:   [1.00, 0.00, 0.00, 0.65, 0.00, 0.00, 0.00, 0.00, 0.90, 0.00, 0.72, 0.00, 0.00, 0.00, 0.00, 0.00],
      snare:  [0.00, 0.00, 0.00, 0.00, 1.00, 0.00, 0.00, 0.35, 0.00, 0.00, 0.00, 0.00, 1.00, 0.30, 0.00, 0.00],
      hat:    [0.85, 0.40, 0.68, 0.45, 0.80, 0.40, 0.68, 0.45, 0.82, 0.40, 0.68, 0.45, 0.80, 0.40, 0.72, 0.50],
      click:  [1.00, 0.00, 0.00, 0.00, 0.65, 0.00, 0.00, 0.00, 0.75, 0.00, 0.00, 0.00, 0.65, 0.00, 0.00, 0.00],
      accents: const {0},
    ),
  ),

  // 12. Country Boom-Chick (4/4, 118 BPM)
  RhythmPreset(
    id: 'builtin_country_boom_chick',
    name: 'Country Boom-Chick',
    description: 'Classic country train beat with alternating bass-kick on 1 & 3 and snappy brushed snare chick on 2 & 4.',
    source: RhythmSource.builtin,
    style: 'country',
    kit: 'cajon',
    tags: const ['4/4', 'country', 'train-beat', 'boom-chick'],
    bpm: 118,
    beatsPerBar: 4,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.0,
    bars: 1,
    steps: _buildSteps(
      strums: 'D - D U D - D U',
      kick:   [0.95, 0.00, 0.00, 0.00, 0.90, 0.00, 0.00, 0.00],
      snare:  [0.00, 0.35, 0.92, 0.40, 0.00, 0.35, 0.92, 0.45],
      hat:    [0.65, 0.45, 0.78, 0.45, 0.65, 0.45, 0.78, 0.50],
      click:  [1.00, 0.00, 0.65, 0.00, 0.75, 0.00, 0.65, 0.00],
      accents: const {0},
    ),
  ),

  // 13. Odd 7/8 Groove (7/8, 156 BPM, 2+2+3 Balkan grouping!)
  RhythmPreset(
    id: 'builtin_balkan_7_8',
    name: 'Odd 7/8 Groove',
    description: 'Balkan Rachenitsa 7/8 dance groove in 2+2+3 grouping (accents on 1, 3 & 5) with pulsing percussion.',
    source: RhythmSource.builtin,
    style: 'world',
    kit: 'darbuka',
    tags: const ['7/8', 'odd-meter', 'balkan', 'world', 'folk'],
    bpm: 156,
    beatsPerBar: 7,
    beatUnit: 8,
    subdivision: 1,
    swing: 0.0,
    bars: 1,
    steps: _buildSteps(
      strums: 'D U D U D U D',
      kick:   [1.00, 0.00, 0.80, 0.00, 0.95, 0.00, 0.00],
      snare:  [0.00, 0.55, 0.00, 0.72, 0.00, 0.55, 0.75],
      hat:    [0.85, 0.45, 0.75, 0.45, 0.88, 0.45, 0.62],
      click:  [1.00, 0.35, 0.80, 0.35, 0.88, 0.35, 0.40],
      accents: const {0, 2, 4}, // 2+2+3 grouping (1, 3, 5)
    ),
  ),

  // 14. Acoustic Pulse (4/4, 92 BPM)
  RhythmPreset(
    id: 'builtin_acoustic_arpeggio',
    name: 'Acoustic Pulse',
    description: 'Warm singer-songwriter acoustic pulse with soft rim backbeat and airy eighth-note strum motion.',
    source: RhythmSource.builtin,
    style: 'acoustic',
    kit: 'cajon',
    tags: const ['4/4', 'acoustic', 'singer-songwriter', 'gentle'],
    bpm: 92,
    beatsPerBar: 4,
    beatUnit: 4,
    subdivision: 2,
    swing: 0.0,
    bars: 1,
    steps: _buildSteps(
      strums: 'D - - U D - D U',
      kick:   [0.78, 0.00, 0.00, 0.00, 0.68, 0.00, 0.00, 0.00],
      snare:  [0.00, 0.00, 0.46, 0.00, 0.00, 0.00, 0.52, 0.00],
      hat:    [0.52, 0.32, 0.46, 0.32, 0.50, 0.32, 0.46, 0.36],
      click:  [0.95, 0.00, 0.50, 0.00, 0.65, 0.00, 0.50, 0.00],
      accents: const {0},
    ),
  ),
]);

final Map<String, RhythmPreset> _builtInById = {
  for (final p in builtInRhythmPresets) p.id: p,
};

// ---------------------------------------------------------------------------
// Pure-Dart Rhythm Extraction from AnalysisResult
// ---------------------------------------------------------------------------

/// Extracts a playable [RhythmPreset] purely in Dart from an audio [AnalysisResult].
///
/// - Detects meter `M in [3, 4, 5, 6, 7]` from drum periodicity, chord-change periodicity,
///   and downbeat spacing when [overrideBeatsPerBar] is omitted.
/// - Detects swing ratio from off-beat drum/onset placement (`0.58..0.68` -> swing).
/// - Bar-folds `analysis.band?.drums` across the main body of the track, or synthesizes a
///   musical acoustic groove from chord changes when no drums are present.
/// - Maps [existingStrum] when provided, otherwise synthesizes guitar `D/U/X/-` strokes
///   matching the folded kick/snare/hat groove.
RhythmPreset extractRhythmPreset({
  required String title,
  required AnalysisResult analysis,
  String? songId,
  String? style,
  String? existingStrum,
  double tempoFactor = 1.0,
  int? overrideBeatsPerBar,
  int? overrideBeatUnit,
}) {
  final factor = (tempoFactor.isFinite && tempoFactor > 0) ? tempoFactor : 1.0;

  // 1. Build effective beat timeline and BPM.
  final rawBeats = [
    for (final b in analysis.beats)
      if (b.isFinite && b >= 0) b,
  ]..sort();

  var beats = _applyTempoFactorToBeats(rawBeats, factor);
  var bpm = _resolveEffectiveBpm(analysis.tempoBpm, beats, factor);
  final beatPeriod = 60.0 / bpm;

  if (beats.length < 2) {
    final maxT = _estimateDuration(analysis, beatPeriod * 16);
    final count = math.max(8, (maxT / beatPeriod).ceil());
    beats = List<double>.generate(count, (i) => i * beatPeriod);
  }

  final drums = analysis.band?.drums ?? const <DrumHit>[];
  final hasDrums = drums.isNotEmpty;

  // 2. Detect or apply meter (beatsPerBar / beatUnit).
  final int beatsPerBar;
  if (overrideBeatsPerBar != null) {
    beatsPerBar = overrideBeatsPerBar.clamp(minBeatsPerBar, maxBeatsPerBar);
  } else {
    beatsPerBar = _detectMeter(
      beats: beats,
      downbeats: analysis.downbeats,
      chords: analysis.chords,
      drums: drums,
      beatPeriod: beatPeriod,
    );
  }

  final int beatUnit;
  if (overrideBeatUnit != null) {
    beatUnit = overrideBeatUnit == 8 ? 8 : 4;
  } else if (beatsPerBar == 6 || beatsPerBar == 7 || (beatsPerBar >= 9 && bpm >= 115)) {
    beatUnit = 8;
  } else {
    beatUnit = 4;
  }

  // 3. Align bar start (beat 1 phase within 0..beatsPerBar-1).
  final phase = _detectDownbeatPhase(
    beats: beats,
    beatsPerBar: beatsPerBar,
    downbeats: analysis.downbeats,
    chords: analysis.chords,
    drums: drums,
    beatPeriod: beatPeriod,
  );

  // 4. Detect swing from off-beat drum hits (or chord onsets if drumless).
  final swing = _detectSwing(beats: beats, drums: drums, chords: analysis.chords);

  // 5. Pick subdivision (1 for 6/8 & 7/8, 4 for dense 16th-note straight 4/4, else 2).
  final subdivision = _pickSubdivision(
    beatsPerBar: beatsPerBar,
    beatUnit: beatUnit,
    bpm: bpm,
    swing: swing,
    beats: beats,
    drums: drums,
  );

  final stepsPerBar = beatsPerBar * subdivision;

  // 6. Fold drums (or derive acoustic pulse from chord changes if drumless).
  final chordChangeDensity = _foldChordChanges(
    beats: beats,
    chords: analysis.chords,
    beatsPerBar: beatsPerBar,
    subdivision: subdivision,
    phase: phase,
  );

  final List<double> kick;
  final List<double> snare;
  final List<double> hat;
  if (hasDrums) {
    final folded = _foldDrumsAcrossBars(
      beats: beats,
      drums: drums,
      beatsPerBar: beatsPerBar,
      subdivision: subdivision,
      phase: phase,
      swing: swing,
    );
    kick = folded.kick;
    snare = folded.snare;
    hat = folded.hat;
  } else {
    final derived = _deriveDrumlessGroove(
      beatsPerBar: beatsPerBar,
      beatUnit: beatUnit,
      subdivision: subdivision,
      chordChangeDensity: chordChangeDensity,
    );
    kick = derived.kick;
    snare = derived.snare;
    hat = derived.hat;
  }

  // 7. Build clicks and accents based on meter grouping.
  final accentSteps = _meterAccentSteps(beatsPerBar, beatUnit, subdivision);
  final click = List<double>.filled(stepsPerBar, 0.0);
  for (var s = 0; s < stepsPerBar; s++) {
    if (s == 0) {
      click[s] = 1.0;
    } else if (accentSteps.contains(s)) {
      click[s] = 0.85;
    } else if (s % subdivision == 0) {
      final beatIdx = s ~/ subdivision;
      click[s] = (beatsPerBar == 4 && beatIdx == 2) ? 0.72 : 0.55;
    }
  }

  // 8. Map existingStrum or synthesize authentic strokes from the groove.
  final strums = _parseExistingStrum(existingStrum, stepsPerBar) ??
      _synthesizeStrums(
        beatsPerBar: beatsPerBar,
        beatUnit: beatUnit,
        subdivision: subdivision,
        swing: swing,
        kick: kick,
        snare: snare,
        hat: hat,
        chordChangeDensity: chordChangeDensity,
        accentSteps: accentSteps,
      );

  final steps = [
    for (var s = 0; s < stepsPerBar; s++)
      RhythmStep(
        strum: strums[s],
        kick: kick[s],
        snare: snare[s],
        hat: hat[s],
        click: click[s],
        accent: accentSteps.contains(s),
      ),
  ];

  final cleanTitle = clipLine(title, maxRhythmNameChars);
  final displayTitle = cleanTitle.isEmpty ? 'Song Rhythm' : cleanTitle;
  final resolvedStyle = normalizeStyle(style) ?? (hasDrums ? 'rock' : 'acoustic');
  final timeSig = '$beatsPerBar/$beatUnit';
  final tags = <String>[
    timeSig,
    if (swing >= 0.14) 'swing',
    hasDrums ? 'drums' : 'acoustic',
    if (resolvedStyle != 'other' && resolvedStyle != 'acoustic') resolvedStyle,
  ];

  final slugBase = _slugify(songId ?? displayTitle);
  final id = _truncateId('song_$slugBase');

  return RhythmPreset(
    id: id,
    name: displayTitle,
    description: 'Extracted from "$displayTitle" ($timeSig, ${bpm.round()} BPM${swing >= 0.14 ? ', swung' : ''}).',
    source: RhythmSource.song,
    sourceSongId: songId,
    style: resolvedStyle,
    tags: tags,
    bpm: _round2(bpm),
    beatsPerBar: beatsPerBar,
    beatUnit: beatUnit,
    subdivision: subdivision,
    swing: _round2(swing),
    bars: 1,
    steps: steps,
  );
}

List<double> _applyTempoFactorToBeats(List<double> beats, double factor) {
  if (beats.length < 2) return beats;
  if ((factor - 0.5).abs() < 0.05) {
    return [for (var i = 0; i < beats.length; i += 2) beats[i]];
  }
  if ((factor - 2.0).abs() < 0.05) {
    final out = <double>[];
    for (var i = 0; i < beats.length - 1; i++) {
      out.add(beats[i]);
      out.add((beats[i] + beats[i + 1]) * 0.5);
    }
    out.add(beats.last);
    return out;
  }
  return beats;
}

double _resolveEffectiveBpm(double tempoBpm, List<double> beats, double factor) {
  double? bpm;
  if (tempoBpm.isFinite && tempoBpm > 0) {
    bpm = tempoBpm * factor;
  } else if (beats.length >= 2) {
    final diffs = [
      for (var i = 0; i < beats.length - 1; i++)
        if (beats[i + 1] > beats[i]) beats[i + 1] - beats[i],
    ]..sort();
    if (diffs.isNotEmpty) {
      final med = diffs[diffs.length ~/ 2];
      if (med > 0.05) bpm = 60.0 / med;
    }
  }
  return (bpm ?? 100.0).clamp(minRhythmBpm, maxRhythmBpm);
}

double _estimateDuration(AnalysisResult analysis, double fallback) {
  var maxT = 0.0;
  for (final c in analysis.chords) {
    if (c.end > maxT) maxT = c.end;
  }
  for (final h in analysis.band?.drums ?? const <DrumHit>[]) {
    if (h.time > maxT) maxT = h.time;
  }
  return maxT > 1.0 ? maxT : fallback;
}

int _nearestBeatIndex(List<double> beats, double t) {
  var lo = 0;
  var hi = beats.length - 1;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (beats[mid] < t) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  if (lo > 0 && (t - beats[lo - 1]).abs() < (beats[lo] - t).abs()) {
    return lo - 1;
  }
  return lo;
}

int _detectMeter({
  required List<double> beats,
  required List<double> downbeats,
  required List<TimedChord> chords,
  required List<DrumHit> drums,
  required double beatPeriod,
}) {
  const candidates = [3, 4, 5, 6, 7];
  if (beats.length < 6) return 4;

  // --- Signal A: Downbeat spacing consistency ---
  final downbeatScores = <int, double>{for (final m in candidates) m: 0.0};
  if (downbeats.length >= 3) {
    final dbIdx = [for (final d in downbeats) _nearestBeatIndex(beats, d)];
    final counts = <int, int>{};
    var totalDiffs = 0;
    for (var i = 0; i < dbIdx.length - 1; i++) {
      final d = dbIdx[i + 1] - dbIdx[i];
      if (d >= 3 && d <= 7) {
        counts[d] = (counts[d] ?? 0) + 1;
        totalDiffs++;
      }
    }
    if (totalDiffs >= 2) {
      for (final m in candidates) {
        final frac = (counts[m] ?? 0) / totalDiffs;
        // Engines often default to 4-beat downbeats even for odd meters, so non-4
        // downbeat spacing carries stronger confidence than 4-beat downbeats.
        downbeatScores[m] = m == 4 ? frac * 0.28 : frac * 0.70;
      }
    }
  }

  // --- Signal B: Chord-change beat periodicity & label autocorrelation ---
  final chordScores = <int, double>{for (final m in candidates) m: 0.0};
  final changeBeatIndices = <int>[];
  String? prevLabel;
  for (final c in chords) {
    if (c.isNoChord) continue;
    if (c.label == prevLabel) continue;
    prevLabel = c.label;
    final idx = _nearestBeatIndex(beats, c.start);
    if (changeBeatIndices.isEmpty || idx != changeBeatIndices.last) {
      changeBeatIndices.add(idx);
    }
  }

  // Per-beat active chord label for autocorrelation.
  final beatLabels = List<String?>.filled(beats.length, null);
  var chordCursor = 0;
  for (var b = 0; b < beats.length; b++) {
    final probe = beats[b] + beatPeriod * 0.15;
    while (chordCursor < chords.length && chords[chordCursor].end <= probe) {
      chordCursor++;
    }
    if (chordCursor < chords.length && chords[chordCursor].start <= probe && !chords[chordCursor].isNoChord) {
      beatLabels[b] = chords[chordCursor].label;
    }
  }

  if (changeBeatIndices.length >= 3) {
    for (final m in candidates) {
      // Normalized inverse Shannon entropy of chord-change positions mod m.
      final bins = List<int>.filled(m, 0);
      for (final idx in changeBeatIndices) {
        bins[idx % m]++;
      }
      final n = changeBeatIndices.length.toDouble();
      var entropy = 0.0;
      for (final count in bins) {
        if (count > 0) {
          final p = count / n;
          entropy -= p * math.log(p);
        }
      }
      final concentration = 1.0 - (entropy / math.log(m));

      // Chord-label autocorrelation at lag m beats.
      var matches = 0;
      var pairs = 0;
      for (var b = 0; b + m < beatLabels.length; b++) {
        final a = beatLabels[b];
        final c = beatLabels[b + m];
        if (a != null && c != null) {
          pairs++;
          if (a == c) matches++;
        }
      }
      final labelAuto = pairs >= 4 ? matches / pairs : 0.0;

      // Also check chord-change lag-1 / lag-2 multiples of m.
      var lagMatches = 0;
      var lagTotal = 0;
      for (var i = 0; i < changeBeatIndices.length - 1; i++) {
        final d1 = changeBeatIndices[i + 1] - changeBeatIndices[i];
        if (d1 > 0) {
          lagTotal++;
          if (d1 % m == 0) lagMatches++;
        }
        if (i + 2 < changeBeatIndices.length) {
          final d2 = changeBeatIndices[i + 2] - changeBeatIndices[i];
          if (d2 > 0) {
            lagTotal++;
            if (d2 % m == 0) lagMatches++;
          }
        }
      }
      final lagScore = lagTotal > 0 ? lagMatches / lagTotal : 0.0;

      chordScores[m] = concentration * 0.55 + labelAuto * 0.30 + lagScore * 0.15;
    }
  }

  // --- Signal C: Drum onset beat-vector autocorrelation ---
  final drumScores = <int, double>{for (final m in candidates) m: 0.0};
  if (drums.length >= 6 && beats.length >= 8) {
    // 6 features per beat: [kick_on, kick_off, snare_on, snare_off, hat_on, hat_off].
    final feats = List<List<double>>.generate(beats.length, (_) => List<double>.filled(6, 0.0));
    var bCur = 0;
    for (final h in drums) {
      if (h.time < beats.first - beatPeriod * 0.3 || h.time > beats.last + beatPeriod) continue;
      while (bCur + 1 < beats.length && beats[bCur + 1] <= h.time) {
        bCur++;
      }
      final dur = (bCur + 1 < beats.length) ? (beats[bCur + 1] - beats[bCur]) : beatPeriod;
      if (dur <= 0.05) continue;
      final frac = (h.time - beats[bCur]) / dur;
      int targetBeat;
      bool isOff;
      if (frac < 0.28) {
        targetBeat = bCur;
        isOff = false;
      } else if (frac > 0.78 && bCur + 1 < beats.length) {
        targetBeat = bCur + 1;
        isOff = false;
      } else {
        targetBeat = bCur;
        isOff = true;
      }
      final base = switch (h.kind) {
        DrumKind.kick => 0,
        DrumKind.snare => 2,
        DrumKind.hat => 4,
      };
      final slot = base + (isOff ? 1 : 0);
      if (h.velocity > feats[targetBeat][slot]) {
        feats[targetBeat][slot] = h.velocity;
      }
    }

    const weights = [2.2, 1.4, 2.2, 1.2, 0.7, 0.6];
    for (final m in candidates) {
      var dot = 0.0;
      var normA = 0.0;
      var normB = 0.0;
      for (var b = 0; b + m < feats.length; b++) {
        final fa = feats[b];
        final fb = feats[b + m];
        for (var k = 0; k < 6; k++) {
          final wa = fa[k] * weights[k];
          final wb = fb[k] * weights[k];
          dot += wa * wb;
          normA += wa * wa;
          normB += wb * wb;
        }
      }
      final denom = math.sqrt(normA * normB);
      drumScores[m] = denom > 1e-6 ? dot / denom : 0.0;
    }
  }

  // Combine weighted scores.
  final hasDrumSignal = drumScores.values.any((v) => v > 0.15);
  final hasChordSignal = changeBeatIndices.length >= 3;
  final total = <int, double>{};
  for (final m in candidates) {
    var s = downbeatScores[m]!;
    if (hasDrumSignal) s += drumScores[m]! * 1.15;
    if (hasChordSignal) s += chordScores[m]! * 1.00;
    // Slight tie-breaker towards 4/4 when evidence is sparse or flat.
    if (m == 4) s += 0.05;
    total[m] = s;
  }

  // Avoid doubling 3/4 into 6/8 when a 3-beat loop trivially repeats every 6 beats:
  // only keep 6 over 3 if 6 has genuinely stronger drum or downbeat evidence.
  if (hasDrumSignal && (drumScores[3]! >= drumScores[6]! - 0.06) && chordScores[3]! >= chordScores[6]! - 0.05) {
    total[6] = total[6]! - 0.12;
  }

  var bestM = 4;
  var bestScore = -1.0;
  for (final m in candidates) {
    if (total[m]! > bestScore) {
      bestScore = total[m]!;
      bestM = m;
    }
  }
  return bestM;
}

int _detectDownbeatPhase({
  required List<double> beats,
  required int beatsPerBar,
  required List<double> downbeats,
  required List<TimedChord> chords,
  required List<DrumHit> drums,
  required double beatPeriod,
}) {
  final scores = List<double>.filled(beatsPerBar, 0.0);

  // Downbeat votes (only when downbeat spacing agrees with detected beatsPerBar).
  if (downbeats.length >= 2) {
    final dbIdx = [for (final d in downbeats) _nearestBeatIndex(beats, d)];
    var agreeing = 0;
    for (var i = 0; i < dbIdx.length - 1; i++) {
      if (dbIdx[i + 1] - dbIdx[i] == beatsPerBar) agreeing++;
    }
    if (agreeing * 2 >= dbIdx.length - 1) {
      for (final idx in dbIdx) {
        scores[idx % beatsPerBar] += 2.0 / dbIdx.length;
      }
    }
  }

  // Chord-change onset votes (beat 1 strongly attracts harmonic changes).
  String? prev;
  var changes = 0;
  final changeCounts = List<int>.filled(beatsPerBar, 0);
  for (final c in chords) {
    if (c.isNoChord || c.label == prev) continue;
    prev = c.label;
    changeCounts[_nearestBeatIndex(beats, c.start) % beatsPerBar]++;
    changes++;
  }
  if (changes > 0) {
    for (var r = 0; r < beatsPerBar; r++) {
      scores[r] += (changeCounts[r] / changes) * 1.8;
    }
  }

  // Kick vs snare votes (beat 1 favors kick over backbeat snare).
  if (drums.isNotEmpty) {
    final kickSum = List<double>.filled(beatsPerBar, 0.0);
    final snareSum = List<double>.filled(beatsPerBar, 0.0);
    for (final h in drums) {
      final idx = _nearestBeatIndex(beats, h.time);
      if ((h.time - beats[idx]).abs() > beatPeriod * 0.28) continue;
      final r = idx % beatsPerBar;
      if (h.kind == DrumKind.kick) kickSum[r] += h.velocity;
      if (h.kind == DrumKind.snare) snareSum[r] += h.velocity;
    }
    final maxK = kickSum.reduce(math.max);
    final maxS = snareSum.reduce(math.max);
    for (var r = 0; r < beatsPerBar; r++) {
      if (maxK > 0) scores[r] += (kickSum[r] / maxK) * 1.1;
      if (maxS > 0) scores[r] -= (snareSum[r] / maxS) * 0.55;
    }
  }

  // Slight tie-breaker for phase 0 (first beat of song).
  scores[0] += 0.08;

  var bestPhase = 0;
  for (var r = 1; r < beatsPerBar; r++) {
    if (scores[r] > scores[bestPhase]) bestPhase = r;
  }
  return bestPhase;
}

double _detectSwing({
  required List<double> beats,
  required List<DrumHit> drums,
  required List<TimedChord> chords,
}) {
  if (beats.length < 4) return 0.0;
  final samples = <(double frac, double weight)>[];

  void addTime(double t, double weight) {
    if (t < beats.first || t >= beats.last) return;
    // Binary search interval beats[i] <= t < beats[i + 1].
    var lo = 0;
    var hi = beats.length - 1;
    while (lo + 1 < hi) {
      final mid = (lo + hi) >> 1;
      if (beats[mid] <= t) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    final dur = beats[lo + 1] - beats[lo];
    if (dur <= 0.12) return;
    final frac = (t - beats[lo]) / dur;
    // Only inspect off-beat interior region around straight 8th (0.50) to swung 8th (0.67).
    if (frac >= 0.40 && frac <= 0.76) {
      samples.add((frac, weight));
    }
  }

  for (final h in drums) {
    final w = h.kind == DrumKind.hat ? h.velocity * 1.2 : h.velocity;
    addTime(h.time, w);
  }
  if (samples.length < 4) {
    for (final c in chords) {
      if (!c.isNoChord) addTime(c.start, 0.7);
    }
  }
  if (samples.length < 4) return 0.0;

  // Weighted median fraction.
  samples.sort((a, b) => a.$1.compareTo(b.$1));
  final totalW = samples.fold<double>(0.0, (sum, e) => sum + e.$2);
  if (totalW <= 0) return 0.0;
  var acc = 0.0;
  var median = 0.5;
  for (final s in samples) {
    acc += s.$2;
    if (acc >= totalW * 0.5) {
      median = s.$1;
      break;
    }
  }

  if (median < 0.56) return 0.0;
  // Map 0.50 -> 0.0, 0.667 (triplet swing) -> 0.333, 0.75 -> 0.50.
  return ((median - 0.50) * 2.0).clamp(minRhythmSwing, maxRhythmSwing);
}

int _pickSubdivision({
  required int beatsPerBar,
  required int beatUnit,
  required double bpm,
  required double swing,
  required List<double> beats,
  required List<DrumHit> drums,
}) {
  if (beatUnit == 8) return 1;
  if (beatsPerBar == 4 && bpm <= 118 && swing < 0.12 && drums.length >= 16 && beats.length >= 8) {
    var sixteenthHits = 0;
    var totalHits = 0;
    var bCur = 0;
    for (final h in drums) {
      if (h.time < beats.first || h.time >= beats.last) continue;
      while (bCur + 1 < beats.length && beats[bCur + 1] <= h.time) {
        bCur++;
      }
      final dur = beats[bCur + 1] - beats[bCur];
      if (dur <= 0.15) continue;
      final frac = (h.time - beats[bCur]) / dur;
      totalHits++;
      if ((frac - 0.25).abs() < 0.08 || (frac - 0.75).abs() < 0.08) {
        sixteenthHits++;
      }
    }
    if (totalHits >= 12 && sixteenthHits / totalHits >= 0.22) {
      return 4;
    }
  }
  return 2;
}

List<double> _foldChordChanges({
  required List<double> beats,
  required List<TimedChord> chords,
  required int beatsPerBar,
  required int subdivision,
  required int phase,
}) {
  final stepsPerBar = beatsPerBar * subdivision;
  final counts = List<double>.filled(stepsPerBar, 0.0);
  if (beats.length < 2 || chords.isEmpty) return counts;

  String? prev;
  var total = 0;
  for (final c in chords) {
    if (c.isNoChord || c.label == prev) continue;
    prev = c.label;
    final idx = _nearestBeatIndex(beats, c.start);
    final beatInBar = ((idx - phase) % beatsPerBar + beatsPerBar) % beatsPerBar;
    counts[beatInBar * subdivision] += 1.0;
    total++;
  }
  if (total > 0) {
    final maxC = counts.reduce(math.max);
    if (maxC > 0) {
      for (var i = 0; i < counts.length; i++) {
        counts[i] /= maxC;
      }
    }
  }
  return counts;
}

({List<double> kick, List<double> snare, List<double> hat}) _foldDrumsAcrossBars({
  required List<double> beats,
  required List<DrumHit> drums,
  required int beatsPerBar,
  required int subdivision,
  required int phase,
  required double swing,
}) {
  final stepsPerBar = beatsPerBar * subdivision;
  // Build bar start indices aligned to `phase`.
  final barStarts = <int>[];
  for (var i = phase; i + beatsPerBar <= beats.length; i += beatsPerBar) {
    barStarts.add(i);
  }
  if (barStarts.isEmpty) {
    return (
      kick: List<double>.filled(stepsPerBar, 0.0),
      snare: List<double>.filled(stepsPerBar, 0.0),
      hat: List<double>.filled(stepsPerBar, 0.0),
    );
  }

  // Focus on the main body (middle 80% of bars) when there are at least 4 bars.
  final int firstBar;
  final int lastBar;
  if (barStarts.length >= 4) {
    firstBar = (barStarts.length * 0.1).floor();
    lastBar = math.max(firstBar + 1, (barStarts.length * 0.9).ceil());
  } else {
    firstBar = 0;
    lastBar = barStarts.length;
  }
  final activeBars = lastBar - firstBar;

  final kickSum = List<double>.filled(stepsPerBar, 0.0);
  final snareSum = List<double>.filled(stepsPerBar, 0.0);
  final hatSum = List<double>.filled(stepsPerBar, 0.0);
  final kickHits = List<int>.filled(stepsPerBar, 0);
  final snareHits = List<int>.filled(stepsPerBar, 0);
  final hatHits = List<int>.filled(stepsPerBar, 0);

  // Pre-sort drums by time for efficient sliding scan.
  final sortedDrums = [...drums]..sort((a, b) => a.time.compareTo(b.time));
  var cursor = 0;

  for (var barIdx = firstBar; barIdx < lastBar; barIdx++) {
    final b0 = barStarts[barIdx];
    final bEndIdx = b0 + beatsPerBar;
    final lastBeatDur = (bEndIdx < beats.length)
        ? (beats[bEndIdx] - beats[bEndIdx - 1])
        : (beats[bEndIdx - 1] - beats[bEndIdx - 2]);
    final barStartT = beats[b0];
    final barEndT = (bEndIdx < beats.length) ? beats[bEndIdx] : (beats[bEndIdx - 1] + lastBeatDur);
    final avgStepDur = (barEndT - barStartT) / stepsPerBar;
    final tol = avgStepDur * 0.45;

    // Advance cursor near barStartT - tol.
    while (cursor < sortedDrums.length && sortedDrums[cursor].time < barStartT - tol) {
      cursor++;
    }

    // Compute exact expected timestamp of each step in this bar.
    final stepTimes = List<double>.filled(stepsPerBar, 0.0);
    for (var s = 0; s < stepsPerBar; s++) {
      final bi = s ~/ subdivision;
      final sub = s % subdivision;
      final tStart = beats[b0 + bi];
      final tNext = (b0 + bi + 1 < beats.length) ? beats[b0 + bi + 1] : (tStart + lastBeatDur);
      var frac = sub / subdivision;
      if (subdivision == 2 && sub == 1 && swing > 0) {
        frac = 0.5 + swing * 0.5;
      } else if (subdivision == 4 && sub % 2 == 1 && swing > 0) {
        frac += swing * 0.25;
      }
      stepTimes[s] = tStart + (tNext - tStart) * frac;
    }

    final barKick = List<double>.filled(stepsPerBar, 0.0);
    final barSnare = List<double>.filled(stepsPerBar, 0.0);
    final barHat = List<double>.filled(stepsPerBar, 0.0);

    var j = cursor;
    while (j < sortedDrums.length && sortedDrums[j].time <= barEndT + tol) {
      final h = sortedDrums[j++];
      // Find nearest step in this bar.
      var bestS = -1;
      var bestDist = tol;
      for (var s = 0; s < stepsPerBar; s++) {
        final d = (h.time - stepTimes[s]).abs();
        if (d < bestDist) {
          bestDist = d;
          bestS = s;
        }
      }
      if (bestS < 0) continue;
      switch (h.kind) {
        case DrumKind.kick:
          if (h.velocity > barKick[bestS]) barKick[bestS] = h.velocity;
        case DrumKind.snare:
          if (h.velocity > barSnare[bestS]) barSnare[bestS] = h.velocity;
        case DrumKind.hat:
          if (h.velocity > barHat[bestS]) barHat[bestS] = h.velocity;
      }
    }

    for (var s = 0; s < stepsPerBar; s++) {
      if (barKick[s] > 0) {
        kickSum[s] += barKick[s];
        kickHits[s]++;
      }
      if (barSnare[s] > 0) {
        snareSum[s] += barSnare[s];
        snareHits[s]++;
      }
      if (barHat[s] > 0) {
        hatSum[s] += barHat[s];
        hatHits[s]++;
      }
    }
  }

  List<double> finalize(List<double> sums, List<int> hits, double minPresence, double targetPeak) {
    final raw = List<double>.filled(stepsPerBar, 0.0);
    var peak = 0.0;
    for (var s = 0; s < stepsPerBar; s++) {
      final presence = hits[s] / activeBars;
      if (presence < minPresence || hits[s] == 0) continue;
      final meanVel = sums[s] / hits[s];
      final v = meanVel * (0.55 + 0.45 * presence);
      raw[s] = v;
      if (v > peak) peak = v;
    }
    if (peak > 0.05 && peak < targetPeak) {
      final scale = targetPeak / peak;
      for (var s = 0; s < stepsPerBar; s++) {
        raw[s] = (raw[s] * scale).clamp(0.0, 1.0);
      }
    }
    return [for (final v in raw) _round2(v.clamp(0.0, 1.0))];
  }

  return (
    kick: finalize(kickSum, kickHits, 0.25, 0.92),
    snare: finalize(snareSum, snareHits, 0.25, 0.90),
    hat: finalize(hatSum, hatHits, 0.22, 0.80),
  );
}

({List<double> kick, List<double> snare, List<double> hat}) _deriveDrumlessGroove({
  required int beatsPerBar,
  required int beatUnit,
  required int subdivision,
  required List<double> chordChangeDensity,
}) {
  final n = beatsPerBar * subdivision;
  final kick = List<double>.filled(n, 0.0);
  final snare = List<double>.filled(n, 0.0);
  final hat = List<double>.filled(n, 0.0);

  kick[0] = 0.80;
  if (beatsPerBar == 3) {
    snare[1 * subdivision] = 0.55;
    snare[2 * subdivision] = 0.50;
  } else if (beatsPerBar == 4) {
    kick[2 * subdivision] = 0.68;
    snare[1 * subdivision] = 0.58;
    snare[3 * subdivision] = 0.62;
  } else if (beatsPerBar == 5) {
    kick[3 * subdivision] = 0.72;
    snare[1 * subdivision] = 0.55;
    snare[4 * subdivision] = 0.60;
  } else if (beatsPerBar == 6 && beatUnit == 8) {
    kick[3 * subdivision] = 0.55;
    snare[3 * subdivision] = 0.75;
  } else if (beatsPerBar == 7 && beatUnit == 8) {
    kick[2 * subdivision] = 0.68;
    kick[4 * subdivision] = 0.76;
    snare[1 * subdivision] = 0.48;
    snare[3 * subdivision] = 0.55;
    snare[6 * subdivision] = 0.60;
  } else {
    for (var b = 1; b < beatsPerBar; b++) {
      if (b.isOdd) {
        snare[b * subdivision] = 0.55;
      } else {
        kick[b * subdivision] = 0.65;
      }
    }
  }

  for (var s = 0; s < n; s++) {
    if (s % subdivision == 0) {
      hat[s] = s == 0 ? 0.58 : 0.46;
      if (chordChangeDensity[s] >= 0.4 && kick[s] < 0.55 && snare[s] < 0.55) {
        kick[s] = 0.55;
      }
    } else if (subdivision == 2) {
      hat[s] = 0.30;
    } else if (subdivision == 4 && s % 2 == 0) {
      hat[s] = 0.32;
    }
  }

  return (kick: kick, snare: snare, hat: hat);
}

Set<int> _meterAccentSteps(int beatsPerBar, int beatUnit, int subdivision) {
  if (beatsPerBar == 5) return {0, 3 * subdivision}; // 3+2
  if (beatsPerBar == 6 && beatUnit == 8) return {0, 3 * subdivision}; // 3+3
  if (beatsPerBar == 7 && beatUnit == 8) return {0, 2 * subdivision, 4 * subdivision}; // 2+2+3
  if (beatsPerBar == 9 && beatUnit == 8) {
    return {0, 2 * subdivision, 4 * subdivision, 6 * subdivision}; // 2+2+2+3
  }
  return {0};
}

List<StrumStroke>? _parseExistingStrum(String? raw, int stepsPerBar) {
  if (raw == null || raw.trim().isEmpty) return null;
  final parsed = <StrumStroke>[];
  for (var i = 0; i < raw.length; i++) {
    final ch = raw[i];
    if (ch == ' ' || ch == '\t' || ch == '|') continue;
    final stroke = StrumStroke.tryParse(ch);
    if (stroke == null) return null;
    parsed.add(stroke);
  }
  if (!parsed.any((s) => s == StrumStroke.down || s == StrumStroke.up)) return null;
  if (parsed.length == stepsPerBar) return parsed;
  if (parsed.length < stepsPerBar && stepsPerBar % parsed.length == 0) {
    final ratio = stepsPerBar ~/ parsed.length;
    // Spread strokes onto primary grid slots if the pattern is half-density (e.g. 4 chars in 8 steps).
    return List<StrumStroke>.generate(stepsPerBar, (i) => i % ratio == 0 ? parsed[i ~/ ratio] : StrumStroke.rest);
  }
  return List<StrumStroke>.generate(stepsPerBar, (i) => parsed[i % parsed.length]);
}

List<StrumStroke> _synthesizeStrums({
  required int beatsPerBar,
  required int beatUnit,
  required int subdivision,
  required double swing,
  required List<double> kick,
  required List<double> snare,
  required List<double> hat,
  required List<double> chordChangeDensity,
  required Set<int> accentSteps,
}) {
  final n = beatsPerBar * subdivision;
  final out = List<StrumStroke>.filled(n, StrumStroke.rest);

  if (subdivision == 1) {
    for (var s = 0; s < n; s++) {
      if (accentSteps.contains(s) || kick[s] >= 0.45) {
        out[s] = StrumStroke.down;
      } else if (snare[s] >= 0.45 || hat[s] >= 0.40 || chordChangeDensity[s] >= 0.4) {
        out[s] = s.isOdd ? StrumStroke.up : StrumStroke.down;
      }
    }
  } else if (subdivision == 2) {
    // Detect reggae one-drop: silent beat 1 kick, heavy beat 3 kick+snare, strong off-beat hats.
    final isOneDrop = beatsPerBar == 4 &&
        kick[0] < 0.15 &&
        kick[4] >= 0.65 &&
        snare[4] >= 0.65 &&
        hat[1] > hat[0] &&
        hat[3] > hat[2];
    if (isOneDrop) {
      for (var s = 0; s < n; s++) {
        out[s] = s.isOdd ? StrumStroke.up : StrumStroke.rest;
      }
      return out;
    }

    for (var s = 0; s < n; s++) {
      final isOnBeat = s.isEven;
      if (s == 0) {
        out[s] = StrumStroke.down;
      } else if (isOnBeat) {
        if (accentSteps.contains(s) || kick[s] >= 0.35 || chordChangeDensity[s] >= 0.35) {
          out[s] = StrumStroke.down;
        } else if (snare[s] >= 0.45) {
          out[s] = swing >= 0.25 ? StrumStroke.mute : StrumStroke.down;
        }
      } else {
        // Off-beat '&': natural upstroke when hat/kick/snare pulses or before next downbeat.
        final active = kick[s] >= 0.35 || snare[s] >= 0.35 || hat[s] >= 0.48;
        final turnaround = s == n - 1 && hat[s] >= 0.30;
        if (active || turnaround) {
          out[s] = StrumStroke.up;
        }
      }
    }
  } else {
    // 16th-note (or triplet) subdivisions: crisp funk/driving strums with X chucks.
    for (var s = 0; s < n; s++) {
      if (s == 0 || accentSteps.contains(s) || kick[s] >= 0.55) {
        out[s] = StrumStroke.down;
      } else if (snare[s] >= 0.60) {
        out[s] = s % subdivision == 0 ? StrumStroke.down : StrumStroke.mute;
      } else if (s % 2 == 0 && (hat[s] >= 0.55 || kick[s] >= 0.35)) {
        out[s] = StrumStroke.up;
      } else if (hat[s] >= 0.38) {
        out[s] = StrumStroke.mute;
      }
    }
  }

  // Guarantee at least 2 audible strokes so the pattern always feels musical.
  final audibleCount = out.where((s) => s == StrumStroke.down || s == StrumStroke.up).length;
  if (audibleCount < 2) {
    out[0] = StrumStroke.down;
    final mid = (n ~/ 2).clamp(1, n - 1);
    out[mid] = StrumStroke.down;
    if (n > 2) out[n - 1] = StrumStroke.up;
  }
  return out;
}

String _slugify(String raw) {
  final clean = raw
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
      .replaceAll(RegExp(r'^_+|_+$'), '');
  return clean.isEmpty ? 'preset' : clean;
}

String _truncateId(String id) {
  final stripped = id.length > 64 ? id.substring(0, 64) : id;
  final trimmed = stripped.replaceAll(RegExp(r'[_-]+$'), '');
  return trimmed.isEmpty ? 'rhythm' : trimmed;
}

// ---------------------------------------------------------------------------
// File-backed RhythmLibrary (`~/.local/share/maprisma-chords/rhythms/`)
// ---------------------------------------------------------------------------

String _barePath(String path) {
  var end = path.length;
  while (end > 1 && path.codeUnitAt(end - 1) == 0x2f) {
    end--;
  }
  return path.substring(0, end);
}

StagingFile _stagingFor(String dir, String name) {
  for (var attempt = 0;; attempt++) {
    final suffix = List.generate(16, (_) => _tempRandom.nextInt(16).toRadixString(16)).join();
    try {
      return StagingFile(p.join(dir, '.$name.$pid.$suffix.tmp'), exclusive: true);
    } on FileSystemException catch (e) {
      if (e.osError?.errorCode != 17 || attempt >= 7) rethrow;
    }
  }
}

void _atomicWriteText(String path, String text) {
  final dir = p.dirname(path);
  if (FileSystemEntity.typeSync(dir, followLinks: false) == FileSystemEntityType.notFound) {
    makePrivateFolder(dir);
  }
  requirePrivateFolder(dir);
  final out = _stagingFor(dir, p.basename(path));
  try {
    out.add(utf8.encode(text));
    out.publish(path);
  } finally {
    out.close();
  }
}

/// Manages built-in + user-saved [RhythmPreset]s under [rootDir] (`paths.rhythmsDir`).
///
/// User presets live at `<rootDir>/<id>.json` (`0600` in a `0700` folder, atomic writes,
/// bounded 256 KiB reads with `O_NOFOLLOW`), soft-deleted files move to `.trash/`, and
/// built-in favourite / last-played overrides live in `_favourites.json`.
final class RhythmLibrary {
  RhythmLibrary(String rootDir, {DateTime Function()? clock})
    : rootDir = _barePath(_noNul(rootDir)),
      _clock = clock ?? DateTime.now;

  static String _noNul(String path) {
    if (path.isEmpty || path.contains('\x00')) {
      throw ArgumentError.value(path, 'rootDir', 'invalid folder');
    }
    return path;
  }

  final String rootDir;
  final DateTime Function() _clock;
  static final _lockDepth = <String, int>{};

  String get trashDir => p.join(rootDir, '.trash');
  String get favouritesFile => p.join(rootDir, '_favourites.json');

  /// Runs [body] holding the exclusive re-entrant flock on `<rootDir>/.lock`.
  T lock<T>(T Function() body) {
    _ensureRoot();
    String key;
    try {
      key = Directory(rootDir).resolveSymbolicLinksSync();
    } on FileSystemException {
      key = p.canonicalize(rootDir);
    }
    final depth = _lockDepth[key] ?? 0;
    if (depth > 0) {
      _lockDepth[key] = depth + 1;
      try {
        return body();
      } finally {
        _lockDepth[key] = depth;
      }
    }
    return withFileLock(p.join(rootDir, '.lock'), () {
      _lockDepth[key] = 1;
      try {
        return body();
      } finally {
        _lockDepth.remove(key);
      }
    });
  }

  void _ensureRoot() {
    makePrivateFolder(rootDir);
    chmodPath(rootDir, 0x1c0);
  }

  void _ensureTrash() {
    _ensureRoot();
    makePrivateFolder(trashDir);
    chmodPath(trashDir, 0x1c0);
  }

  static void _validateId(String id) {
    if (!_validPresetId.hasMatch(id)) {
      throw RhythmError('invalid_id', 'Invalid rhythm preset id: "$id"');
    }
  }

  String _presetPath(String id) {
    _validateId(id);
    return p.join(rootDir, '$id.json');
  }

  String _trashPath(String id) {
    _validateId(id);
    return p.join(trashDir, '$id.json');
  }

  /// Generates a unique safe preset ID not colliding with built-ins, saved presets, or trash.
  String generateId({String prefix = 'rhythm'}) {
    final cleanPrefix = _slugify(prefix);
    final basePrefix = cleanPrefix.length > 32 ? cleanPrefix.substring(0, 32) : cleanPrefix;
    for (var attempt = 0; attempt < 32; attempt++) {
      final ts = _clock().toUtc().millisecondsSinceEpoch.toRadixString(36);
      final rand = List.generate(6, (_) => _tempRandom.nextInt(36).toRadixString(36)).join();
      final id = _truncateId('${basePrefix}_${ts}_$rand');
      if (_builtInById.containsKey(id)) continue;
      if (FileSystemEntity.typeSync(_presetPath(id), followLinks: false) ==
              FileSystemEntityType.notFound &&
          FileSystemEntity.typeSync(_trashPath(id), followLinks: false) ==
              FileSystemEntityType.notFound) {
        return id;
      }
    }
    throw RhythmError('id_collision', 'Could not allocate unique rhythm preset id');
  }

  ({Set<String> favourites, Map<String, DateTime> lastPlayed}) _readBuiltInMeta() {
    if (FileSystemEntity.typeSync(favouritesFile, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return (favourites: <String>{}, lastPlayed: <String, DateTime>{});
    }
    final raw = readRegularNoFollow(favouritesFile, maxBytes: _maxFavouritesBytes);
    if (raw.isEmpty) {
      return (favourites: <String>{}, lastPlayed: <String, DateTime>{});
    }
    try {
      final data = jsonDecode(raw);
      if (data is! Map) {
        return (favourites: <String>{}, lastPlayed: <String, DateTime>{});
      }
      final favs = <String>{};
      final rawFavs = data['favourites'];
      if (rawFavs is List) {
        for (final item in rawFavs) {
          if (item is String && _builtInById.containsKey(item)) {
            favs.add(item);
          }
        }
      }
      final played = <String, DateTime>{};
      final rawPlayed = data['last_played'];
      if (rawPlayed is Map) {
        for (final entry in rawPlayed.entries) {
          if (entry.key is String &&
              _builtInById.containsKey(entry.key) &&
              entry.value is String) {
            final dt = DateTime.tryParse(entry.value as String);
            if (dt != null) played[entry.key as String] = dt.toUtc();
          }
        }
      }
      return (favourites: favs, lastPlayed: played);
    } on FormatException {
      return (favourites: <String>{}, lastPlayed: <String, DateTime>{});
    }
  }

  void _writeBuiltInMeta(Set<String> favourites, Map<String, DateTime> lastPlayed) {
    _ensureRoot();
    final payload = <String, Object?>{
      'version': 1,
      'favourites': favourites.toList()..sort(),
      if (lastPlayed.isNotEmpty)
        'last_played': {
          for (final e in lastPlayed.entries) e.key: e.value.toUtc().toIso8601String(),
        },
    };
    _atomicWriteText(favouritesFile, '${const JsonEncoder.withIndent('  ').convert(payload)}\n');
  }

  RhythmPreset _applyBuiltInMeta(
    RhythmPreset preset,
    Set<String> favs,
    Map<String, DateTime> played,
  ) {
    final isFav = favs.contains(preset.id);
    final last = played[preset.id];
    if (isFav == preset.favourite && last == preset.lastPlayedAt) return preset;
    return preset.copyWith(favourite: isFav, lastPlayedAt: last);
  }

  RhythmPreset? _readPresetFile(String path, {String? expectedId}) {
    final raw = readRegularNoFollow(path, maxBytes: maxRhythmFileBytes);
    if (raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final parsed = RhythmPreset.fromJson(Map<String, Object?>.from(decoded));
      if (expectedId != null && parsed.id != expectedId) {
        return parsed.copyWith(id: expectedId);
      }
      return parsed;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    } on TypeError {
      return null;
    }
  }

  List<RhythmPreset> _readUserPresets(String dir) {
    if (FileSystemEntity.typeSync(dir, followLinks: false) != FileSystemEntityType.directory) {
      return const [];
    }
    final out = <RhythmPreset>[];
    for (final entity in Directory(dir).listSync(followLinks: false)) {
      if (entity is! File) continue;
      final fileName = p.basename(entity.path);
      if (fileName.startsWith('.') || fileName.startsWith('_') || !fileName.endsWith('.json')) {
        continue;
      }
      final id = fileName.substring(0, fileName.length - 5);
      if (!_validPresetId.hasMatch(id) || _builtInById.containsKey(id)) continue;
      try {
        final preset = _readPresetFile(entity.path, expectedId: id);
        if (preset != null) out.add(preset);
      } on Object {
        // Skip unreadable, symlinked, or oversized single preset files without hiding the rest.
        continue;
      }
    }
    out.sort((a, b) {
      final ad = a.addedAt;
      final bd = b.addedAt;
      if (ad != null && bd != null) {
        final cmp = bd.compareTo(ad);
        if (cmp != 0) return cmp;
      } else if (bd != null) {
        return 1;
      } else if (ad != null) {
        return -1;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return out;
  }

  /// Gets one preset by [id] (built-in or user-saved), or `null` if not found.
  RhythmPreset? get(String id) {
    final builtIn = _builtInById[id];
    if (builtIn != null) {
      final meta = _readBuiltInMeta();
      return _applyBuiltInMeta(builtIn, meta.favourites, meta.lastPlayed);
    }
    if (!_validPresetId.hasMatch(id)) return null;
    return _readPresetFile(_presetPath(id), expectedId: id);
  }

  /// Lists built-ins + user presets with optional search, style, source, favourite, and meter filters.
  List<RhythmPreset> list({
    String? search,
    String? style,
    RhythmSource? source,
    bool? favouriteOnly,
    int? beatsPerBar,
    bool includeBuiltIns = true,
  }) {
    final meta = _readBuiltInMeta();
    final combined = <RhythmPreset>[
      if (includeBuiltIns)
        for (final b in builtInRhythmPresets)
          _applyBuiltInMeta(b, meta.favourites, meta.lastPlayed),
      ..._readUserPresets(rootDir),
    ];

    var filtered = combined;
    if (source != null) {
      filtered = filtered.where((p) => p.source == source).toList();
    }
    if (favouriteOnly == true) {
      filtered = filtered.where((p) => p.favourite).toList();
    }
    if (beatsPerBar != null) {
      filtered = filtered.where((p) => p.beatsPerBar == beatsPerBar).toList();
    }
    if (style != null && style.trim().isNotEmpty) {
      final want = styleKey(normalizeStyle(style) ?? style);
      filtered = filtered.where((p) => styleKey(p.style) == want).toList();
    }
    if (search != null && search.trim().isNotEmpty) {
      final q = search.trim().toLowerCase();
      filtered = filtered.where((p) {
        return p.name.toLowerCase().contains(q) ||
            p.description.toLowerCase().contains(q) ||
            p.style.toLowerCase().contains(q) ||
            p.timeSignatureLabel.toLowerCase().contains(q) ||
            p.strumSummary.toLowerCase().contains(q) ||
            p.tags.any((t) => t.toLowerCase().contains(q));
      }).toList();
    }
    return filtered;
  }

  /// Atomically saves a user [preset] to `<rootDir>/<id>.json` (`0600`).
  ///
  /// Built-in preset IDs cannot be overwritten (duplicate with a new ID first).
  RhythmPreset save(RhythmPreset preset) => lock(() {
    final id = preset.id.trim().isEmpty ? generateId(prefix: preset.name) : preset.id.trim();
    if (_builtInById.containsKey(id)) {
      throw RhythmError('builtin_readonly', 'Built-in rhythm preset "$id" cannot be overwritten');
    }
    _validateId(id);
    final now = _clock().toUtc();
    final normalized = preset.copyWith(
      id: id,
      source: preset.source == RhythmSource.builtin ? RhythmSource.custom : preset.source,
      addedAt: preset.addedAt ?? now,
    );
    _ensureRoot();
    _atomicWriteText(_presetPath(id), exportPresetJson(normalized));
    return normalized;
  });

  /// Saves imported [presets] as new library presets (fresh ids, [source], and [sourceUrl]
  /// when given) in one locked batch on a background isolate, so up to
  /// [maxRhythmImportPresets] fsync'ed writes never block the caller's (UI) isolate.
  Future<List<RhythmPreset>> importInBackground(
    List<RhythmPreset> presets, {
    required RhythmSource source,
    String? sourceUrl,
  }) {
    final root = rootDir;
    final batch = presets.take(maxRhythmImportPresets).toList(growable: false);
    return Isolate.run(() => _importPresetsSync(root, batch, source, sourceUrl));
  }

  String _allocateUniqueTrashPath(String id) {
    for (var n = 2; n < 10000; n++) {
      final suffix = '_$n';
      final maxPrefix = 64 - suffix.length;
      final prefix = id.length > maxPrefix ? id.substring(0, maxPrefix) : id;
      final candidate = p.join(trashDir, '$prefix$suffix.json');
      if (FileSystemEntity.typeSync(candidate, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return candidate;
      }
    }
    throw RhythmError('trash_collision', 'Could not allocate unique trash file for "$id"');
  }

  /// Soft-deletes a user preset by moving `<id>.json` to `.trash/<id>.json`.
  void delete(String id) => lock(() {
    if (_builtInById.containsKey(id)) {
      throw RhythmError('builtin_readonly', 'Built-in rhythm preset "$id" cannot be deleted');
    }
    _validateId(id);
    final src = _presetPath(id);
    if (FileSystemEntity.typeSync(src, followLinks: false) != FileSystemEntityType.file) {
      throw RhythmError('not_found', 'Rhythm preset not found: "$id"');
    }
    _ensureTrash();
    final dst = _trashPath(id);
    if (FileSystemEntity.typeSync(dst, followLinks: false) != FileSystemEntityType.notFound) {
      File(dst).renameSync(_allocateUniqueTrashPath(id));
    }
    File(src).renameSync(dst);
  });

  /// Restores a previously soft-deleted preset from `.trash/<id>.json`.
  RhythmPreset restore(String id) => lock(() {
    _validateId(id);
    final src = _trashPath(id);
    if (FileSystemEntity.typeSync(src, followLinks: false) != FileSystemEntityType.file) {
      throw RhythmError('not_in_trash', 'Rhythm preset "$id" is not in trash');
    }
    final dst = _presetPath(id);
    if (FileSystemEntity.typeSync(dst, followLinks: false) != FileSystemEntityType.notFound) {
      throw RhythmError('already_exists', 'Rhythm preset "$id" already exists');
    }
    final trashed = _readPresetFile(src, expectedId: id);
    if (trashed == null) {
      throw RhythmError('not_found', 'Trashed rhythm preset "$id" is unreadable');
    }
    File(src).renameSync(dst);
    return trashed;
  });

  /// Lists soft-deleted user presets in `.trash/`.
  List<RhythmPreset> listTrash() => _readUserPresets(trashDir);

  /// Permanently removes all trashed presets.
  void emptyTrash() => lock(() {
    if (FileSystemEntity.typeSync(trashDir, followLinks: false) != FileSystemEntityType.directory) {
      return;
    }
    for (final entity in Directory(trashDir).listSync(followLinks: false)) {
      entity.deleteSync(recursive: true);
    }
  });

  /// Toggles the favourite star on either a built-in preset (via `_favourites.json`)
  /// or a saved user preset.
  RhythmPreset toggleFavourite(String id) => lock(() {
    final builtIn = _builtInById[id];
    if (builtIn != null) {
      final meta = _readBuiltInMeta();
      final nextFavs = {...meta.favourites};
      if (!nextFavs.add(id)) {
        nextFavs.remove(id);
      }
      _writeBuiltInMeta(nextFavs, meta.lastPlayed);
      return _applyBuiltInMeta(builtIn, nextFavs, meta.lastPlayed);
    }
    _validateId(id);
    final existing = _readPresetFile(_presetPath(id), expectedId: id);
    if (existing == null) {
      throw RhythmError('not_found', 'Rhythm preset not found: "$id"');
    }
    final updated = existing.copyWith(favourite: !existing.favourite);
    _atomicWriteText(_presetPath(id), exportPresetJson(updated));
    return updated;
  });

  /// Records `lastPlayedAt = now` for either a built-in preset or a saved user preset.
  RhythmPreset touchPlayed(String id) => lock(() {
    final now = _clock().toUtc();
    final builtIn = _builtInById[id];
    if (builtIn != null) {
      final meta = _readBuiltInMeta();
      final nextPlayed = {...meta.lastPlayed, id: now};
      _writeBuiltInMeta(meta.favourites, nextPlayed);
      return _applyBuiltInMeta(builtIn, meta.favourites, nextPlayed);
    }
    _validateId(id);
    final existing = _readPresetFile(_presetPath(id), expectedId: id);
    if (existing == null) {
      throw RhythmError('not_found', 'Rhythm preset not found: "$id"');
    }
    final updated = existing.copyWith(lastPlayedAt: now);
    _atomicWriteText(_presetPath(id), exportPresetJson(updated));
    return updated;
  });
}

// ---------------------------------------------------------------------------
// Export / Import JSON helpers
// ---------------------------------------------------------------------------

/// Pretty-printed JSON export of a single [RhythmPreset].
String exportPresetJson(RhythmPreset preset) =>
    '${const JsonEncoder.withIndent('  ').convert(preset.toJson())}\n';

List<RhythmPreset> _importPresetsSync(
  String root,
  List<RhythmPreset> presets,
  RhythmSource source,
  String? sourceUrl,
) {
  final lib = RhythmLibrary(root);
  final cleanUrl = _sanitizeHttpsUrl(sourceUrl);
  return lib.lock(
    () => [
      for (final p in presets)
        lib.save(
          cleanUrl == null
              ? p.copyWith(id: lib.generateId(), source: source)
              : p.copyWith(id: lib.generateId(), source: source, sourceUrl: cleanUrl),
        ),
    ],
  );
}

/// Bytes of the file-name stem of a rhythm export (before ` (999).rhythm.json`).
const int rhythmExportNameBytes = 100;

/// A rhythm export's file-name stem: no path or control characters, no leading dots,
/// at most 80 characters and [rhythmExportNameBytes] bytes; `rhythm` when nothing is left.
String rhythmExportStem(String name) {
  var t = dropInvisible(name).replaceAll(RegExp(r'[/\\\x00-\x1f\x7f-\x9f]'), ' ').trim().replaceAll(RegExp(r'\s+'), ' ');
  t = t.replaceFirst(RegExp(r'^[.\s]+'), '');
  final runes = t.runes.toList();
  if (runes.length > 80) t = String.fromCharCodes(runes.take(80));
  while (utf8.encode(t).length > rhythmExportNameBytes) {
    final r = t.runes.toList();
    t = String.fromCharCodes(r.take(r.length - 1));
  }
  t = t.trimRight();
  return t.isEmpty ? 'rhythm' : t;
}

/// Writes [preset] as a new private (`0600`) `<name>.rhythm.json` in [folder] (made
/// private `0700` when missing), else `<name> (2).rhythm.json` …: never over an existing
/// file, never through a symlink. Returns the path written.
String saveRhythmExport(String folder, RhythmPreset preset) {
  // the folder is checked (ours, not group/other-writable) and pinned by its descriptor
  final dir = PrivateFolder.open(folder);
  try {
    final stem = rhythmExportStem(preset.name);
    final data = utf8.encode(exportPresetJson(preset));
    for (var n = 1; n < 1000; n++) {
      final name = n == 1 ? '$stem.rhythm.json' : '$stem ($n).rhythm.json';
      if (dir.taken(name)) continue;
      try {
        dir.writeNew(name, data);
        return p.join(dir.path, name);
      } on FileSystemException catch (e) {
        if (e.osError?.errorCode == 17) continue; // made meanwhile: the next number
        rethrow;
      }
    }
    throw FileSystemException('too many files with this name', p.join(dir.path, '$stem.rhythm.json'));
  } finally {
    dir.close();
  }
}

/// Pretty-printed JSON export of a named pack of [presets].
String exportPackJson(
  String packName,
  List<RhythmPreset> presets, {
  String description = '',
}) {
  final payload = <String, Object?>{
    'version': 1,
    'pack': clipLine(packName, maxRhythmNameChars),
    if (description.trim().isNotEmpty)
      'description': clipLine(description, maxRhythmDescriptionChars),
    'presets': [for (final p in presets) p.toJson()],
  };
  return '${const JsonEncoder.withIndent('  ').convert(payload)}\n';
}

String _freshImportId(String name) {
  final slug = _slugify(name);
  final prefix = slug.length > 28 ? slug.substring(0, 28) : slug;
  final rand = List.generate(8, (_) => _tempRandom.nextInt(36).toRadixString(36)).join();
  return _truncateId('imp_${prefix}_$rand');
}

/// The longest rhythm-pack URL accepted (typed, imported or redirected to).
const int maxRhythmUrlChars = 2048;

/// True when [s] is printable ASCII without spaces (`!`..`~`): no control characters,
/// whitespace, DEL, C1 controls or non-ASCII text can hide in a stored or requested URL.
bool _isCleanUrlText(String s) {
  for (final c in s.codeUnits) {
    if (c < 0x21 || c > 0x7e) return false;
  }
  return true;
}

String? _sanitizeHttpsUrl(Object? raw) {
  if (raw is! String) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > maxRhythmUrlChars || !_isCleanUrlText(trimmed)) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.scheme.toLowerCase() != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return null;
  }
  final out = uri.toString();
  if (out.length > maxRhythmUrlChars || !_isCleanUrlText(out)) return null;
  return out;
}

/// Parses either a single [RhythmPreset] JSON object OR a pack object
/// `{"version": 1, "pack": "...", "presets": [...]}`.
///
/// Caps imported packs at [maxRhythmImportPresets] (100), enforces [maxRhythmDownloadBytes]
/// (512 KiB), validates every preset strictly, and sanitizes metadata & regenerates fresh IDs
/// (imported presets never retain `builtin_*` IDs or `RhythmSource.builtin`).
List<RhythmPreset> parseRhythmImportJson(
  String raw, {
  RhythmSource defaultSource = RhythmSource.file,
  String? sourceUrl,
  String Function()? idGenerator,
}) {
  if (raw.trim().isEmpty) {
    throw const FormatException('Rhythm import JSON is empty');
  }
  if (utf8.encode(raw).length > maxRhythmDownloadBytes) {
    throw FormatException('Rhythm import JSON exceeds $maxRhythmDownloadBytes bytes');
  }

  final decoded = jsonDecode(raw);
  if (decoded is! Map) {
    throw const FormatException('Rhythm import JSON must be an object');
  }
  final root = Map<String, Object?>.from(decoded);

  final List<Map<String, Object?>> rawPresets;
  if (root.containsKey('presets')) {
    final version = root['version'];
    if (version != null && version != 1) {
      throw FormatException('Unsupported rhythm pack version: $version');
    }
    final list = root['presets'];
    if (list is! List || list.isEmpty) {
      throw const FormatException('Rhythm pack "presets" must be a non-empty list');
    }
    rawPresets = <Map<String, Object?>>[];
    for (final item in list.take(maxRhythmImportPresets)) {
      if (item is! Map) throw FormatException('Invalid preset entry in pack: $item');
      rawPresets.add(Map<String, Object?>.from(item));
    }
  } else {
    rawPresets = [root];
  }

  final effectiveSource =
      defaultSource == RhythmSource.builtin ? RhythmSource.file : defaultSource;
  final cleanSourceUrl = _sanitizeHttpsUrl(sourceUrl);
  final seenIds = <String>{};
  final out = <RhythmPreset>[];

  for (final item in rawPresets) {
    final sanitized = Map<String, Object?>.from(item);
    final rawName = sanitized['name'];
    if (rawName is! String || clipLine(rawName, maxRhythmNameChars).isEmpty) {
      throw FormatException('Imported rhythm preset missing valid name: $rawName');
    }
    final cleanName = clipLine(rawName, maxRhythmNameChars);
    String freshId;
    do {
      freshId = idGenerator?.call() ?? _freshImportId(cleanName);
    } while (!_validPresetId.hasMatch(freshId) ||
        _builtInById.containsKey(freshId) ||
        !seenIds.add(freshId));

    sanitized['id'] = freshId;
    sanitized['name'] = cleanName;
    sanitized['source'] = effectiveSource.id;
    if (sanitized['description'] is String) {
      sanitized['description'] = clipLine(sanitized['description'], maxRhythmDescriptionChars);
    }
    final itemUrl = cleanSourceUrl ?? _sanitizeHttpsUrl(sanitized['source_url']);
    if (itemUrl != null) {
      sanitized['source_url'] = itemUrl;
    } else {
      sanitized.remove('source_url');
    }
    sanitized.remove('source_song_id');

    final parsed = RhythmPreset.fromJson(sanitized);
    out.add(parsed);
  }
  return out;
}

// ---------------------------------------------------------------------------
// Curated Web Rhythm Packs & Hardened HTTPS Download
// ---------------------------------------------------------------------------

/// A curated rhythm pack available for one-click install or HTTPS download.
final class WebRhythmPack {
  WebRhythmPack({
    required this.id,
    required this.name,
    required this.description,
    required this.style,
    required this.url,
    required List<RhythmPreset> previewPresets,
  }) : previewPresets = List<RhythmPreset>.unmodifiable(previewPresets);

  final String id;
  final String name;
  final String description;
  final String style;
  final String url;
  final List<RhythmPreset> previewPresets;
}

/// Curated downloadable starter packs (usable offline via [WebRhythmPack.previewPresets]
/// or fetched via HTTPS).
final List<WebRhythmPack> curatedWebRhythmPacks = List<WebRhythmPack>.unmodifiable([
  WebRhythmPack(
    id: 'pack_odd_meters_jazz',
    name: 'Odd Meters & Jazz Classics (5/4, 7/8, 9/8)',
    description: 'Essential asymmetrical jazz and prog meters including 9/8 Blue Rondo, 5/4 pulse, 7/8 fusion, and jazz waltz.',
    style: 'jazz',
    url: 'https://maprisma.com/chords/rhythms/odd-meters-jazz.json',
    previewPresets: [
      RhythmPreset(
        id: 'web_blue_rondo_9_8',
        name: 'Blue Rondo 9/8',
        description: 'Classic 9/8 jazz-folk grouping (2+2+2+3) with accents on beats 1, 3, 5 & 7.',
        source: RhythmSource.web,
        sourceUrl: 'https://maprisma.com/chords/rhythms/odd-meters-jazz.json',
        style: 'jazz',
        tags: const ['9/8', 'odd-meter', 'jazz', '2+2+2+3'],
        bpm: 168,
        beatsPerBar: 9,
        beatUnit: 8,
        subdivision: 1,
        swing: 0.0,
        bars: 1,
        steps: _buildSteps(
          strums: 'D U D U D U D U D',
          kick:   [0.95, 0.00, 0.78, 0.00, 0.80, 0.00, 0.92, 0.00, 0.00],
          snare:  [0.00, 0.50, 0.00, 0.55, 0.00, 0.55, 0.00, 0.60, 0.72],
          hat:    [0.85, 0.45, 0.75, 0.45, 0.75, 0.45, 0.88, 0.48, 0.55],
          click:  [1.00, 0.35, 0.80, 0.35, 0.80, 0.35, 0.88, 0.35, 0.40],
          accents: const {0, 2, 4, 6},
        ),
      ),
      RhythmPreset(
        id: 'web_mission_5_4',
        name: 'Driving 5/4 Pulse',
        description: 'Energetic 5/4 rock-jazz groove with punchy 3+2 bassline pulse.',
        source: RhythmSource.web,
        sourceUrl: 'https://maprisma.com/chords/rhythms/odd-meters-jazz.json',
        style: 'jazz',
        tags: const ['5/4', 'odd-meter', 'driving'],
        bpm: 144,
        beatsPerBar: 5,
        beatUnit: 4,
        subdivision: 2,
        swing: 0.0,
        bars: 1,
        steps: _buildSteps(
          strums: 'D - - U D - D - D U',
          kick:   [1.00, 0.00, 0.00, 0.78, 0.00, 0.00, 0.85, 0.00, 0.65, 0.00],
          snare:  [0.00, 0.00, 0.85, 0.00, 0.00, 0.00, 0.00, 0.00, 0.90, 0.00],
          hat:    [0.85, 0.50, 0.75, 0.55, 0.78, 0.50, 0.82, 0.50, 0.75, 0.55],
          click:  [1.00, 0.00, 0.55, 0.00, 0.55, 0.00, 0.85, 0.00, 0.55, 0.00],
          accents: const {0, 6},
        ),
      ),
      RhythmPreset(
        id: 'web_jazz_waltz_3_4',
        name: 'Jazz Waltz 3/4',
        description: 'Swung 3/4 jazz ride feel with crisp hi-hat chick on beat 2.',
        source: RhythmSource.web,
        sourceUrl: 'https://maprisma.com/chords/rhythms/odd-meters-jazz.json',
        style: 'jazz',
        tags: const ['3/4', 'jazz', 'waltz', 'swing'],
        bpm: 148,
        beatsPerBar: 3,
        beatUnit: 4,
        subdivision: 2,
        swing: 0.33,
        bars: 1,
        steps: _buildSteps(
          strums: 'D - - U D U',
          kick:   [0.65, 0.00, 0.00, 0.00, 0.35, 0.00],
          snare:  [0.00, 0.00, 0.45, 0.00, 0.42, 0.38],
          hat:    [0.85, 0.00, 0.90, 0.65, 0.80, 0.62],
          click:  [1.00, 0.00, 0.65, 0.00, 0.60, 0.00],
          accents: const {0},
        ),
      ),
    ],
  ),

  WebRhythmPack(
    id: 'pack_acoustic_strumming',
    name: 'Acoustic Strumming Essentials',
    description: 'Versatile acoustic guitar grooves from sunny island strums to 16th-note folk and slow 6/8 ballads.',
    style: 'folk',
    url: 'https://maprisma.com/chords/rhythms/acoustic-strumming.json',
    previewPresets: [
      RhythmPreset(
        id: 'web_island_strum',
        name: 'Island Strum',
        description: 'Upbeat acoustic island/ukulele groove with airy syncopation on the 2& and 3&.',
        source: RhythmSource.web,
        sourceUrl: 'https://maprisma.com/chords/rhythms/acoustic-strumming.json',
        style: 'folk',
        tags: const ['4/4', 'acoustic', 'island', 'ukulele'],
        bpm: 106,
        beatsPerBar: 4,
        beatUnit: 4,
        subdivision: 2,
        swing: 0.0,
        bars: 1,
        steps: _buildSteps(
          strums: 'D - D U - U D U',
          kick:   [0.82, 0.00, 0.00, 0.55, 0.00, 0.62, 0.00, 0.00],
          snare:  [0.00, 0.00, 0.52, 0.00, 0.00, 0.00, 0.58, 0.00],
          hat:    [0.65, 0.40, 0.60, 0.52, 0.55, 0.52, 0.60, 0.45],
          click:  [1.00, 0.00, 0.55, 0.00, 0.70, 0.00, 0.55, 0.00],
          accents: const {0},
        ),
      ),
      RhythmPreset(
        id: 'web_folk_16th_drive',
        name: 'Driving Folk 16th',
        description: 'Crisp sixteenth-note acoustic strumming pattern with subtle muted accents.',
        source: RhythmSource.web,
        sourceUrl: 'https://maprisma.com/chords/rhythms/acoustic-strumming.json',
        style: 'folk',
        tags: const ['4/4', 'folk', '16th', 'acoustic'],
        bpm: 94,
        beatsPerBar: 4,
        beatUnit: 4,
        subdivision: 4,
        swing: 0.0,
        bars: 1,
        steps: _buildSteps(
          strums: 'D - D U D X D U - U D U D X D U',
          kick:   [0.88, 0.00, 0.00, 0.00, 0.00, 0.00, 0.45, 0.00, 0.78, 0.00, 0.00, 0.00, 0.00, 0.00, 0.45, 0.00],
          snare:  [0.00, 0.00, 0.00, 0.00, 0.72, 0.00, 0.00, 0.00, 0.00, 0.00, 0.00, 0.00, 0.76, 0.00, 0.00, 0.00],
          hat:    [0.65, 0.30, 0.50, 0.35, 0.60, 0.30, 0.50, 0.35, 0.62, 0.30, 0.50, 0.35, 0.60, 0.30, 0.52, 0.38],
          click:  [1.00, 0.00, 0.00, 0.00, 0.55, 0.00, 0.00, 0.00, 0.70, 0.00, 0.00, 0.00, 0.55, 0.00, 0.00, 0.00],
          accents: const {0},
        ),
      ),
    ],
  ),

  WebRhythmPack(
    id: 'pack_latin_world',
    name: 'Latin & World Grooves',
    description: 'Vibrant percussion-driven grooves: Rumba Flamenca, Tango Habanera, and 12/8 Afrobeat.',
    style: 'latin',
    url: 'https://maprisma.com/chords/rhythms/latin-world.json',
    previewPresets: [
      RhythmPreset(
        id: 'web_rumba_flamenca',
        name: 'Rumba Flamenca',
        description: 'Energetic Spanish rumba with golpe accents on beat 2& and beat 4.',
        source: RhythmSource.web,
        sourceUrl: 'https://maprisma.com/chords/rhythms/latin-world.json',
        style: 'flamenco',
        tags: const ['4/4', 'flamenco', 'rumba', 'latin'],
        bpm: 116,
        beatsPerBar: 4,
        beatUnit: 4,
        subdivision: 2,
        swing: 0.0,
        bars: 1,
        steps: _buildSteps(
          strums: 'D U X U - U X U',
          kick:   [0.92, 0.00, 0.00, 0.75, 0.00, 0.00, 0.80, 0.00],
          snare:  [0.00, 0.00, 0.88, 0.00, 0.00, 0.45, 0.90, 0.00],
          hat:    [0.72, 0.50, 0.78, 0.58, 0.62, 0.52, 0.78, 0.55],
          click:  [1.00, 0.00, 0.65, 0.00, 0.75, 0.00, 0.65, 0.00],
          accents: const {0, 3},
        ),
      ),
      RhythmPreset(
        id: 'web_tango_habanera',
        name: 'Tango Habanera',
        description: 'Classic habanera dotted-rhythm pulse (1, 2&, 3, 4) with dramatic articulation.',
        source: RhythmSource.web,
        sourceUrl: 'https://maprisma.com/chords/rhythms/latin-world.json',
        style: 'latin',
        tags: const ['4/4', 'latin', 'tango', 'habanera'],
        bpm: 108,
        beatsPerBar: 4,
        beatUnit: 4,
        subdivision: 2,
        swing: 0.0,
        bars: 1,
        steps: _buildSteps(
          strums: 'D - - U D - X -',
          kick:   [1.00, 0.00, 0.00, 0.78, 0.85, 0.00, 0.70, 0.00],
          snare:  [0.00, 0.00, 0.00, 0.62, 0.00, 0.00, 0.88, 0.00],
          hat:    [0.70, 0.35, 0.45, 0.68, 0.65, 0.35, 0.75, 0.40],
          click:  [1.00, 0.00, 0.55, 0.00, 0.75, 0.00, 0.65, 0.00],
          accents: const {0, 4},
        ),
      ),
    ],
  ),

  WebRhythmPack(
    id: 'pack_funk_soul',
    name: 'Funk & Soul Pocket',
    description: 'Deep pocket grooves: Motown four-on-the-floor, Neo-Soul swung 16ths, and Gospel 6/8.',
    style: 'funk',
    url: 'https://maprisma.com/chords/rhythms/funk-soul.json',
    previewPresets: [
      RhythmPreset(
        id: 'web_motown_soul',
        name: 'Motown Four-on-the-Floor',
        description: 'Joyful 1960s Detroit soul beat with kick on every quarter note and tambourine backbeat.',
        source: RhythmSource.web,
        sourceUrl: 'https://maprisma.com/chords/rhythms/funk-soul.json',
        style: 'soul',
        tags: const ['4/4', 'soul', 'motown', 'groove'],
        bpm: 118,
        beatsPerBar: 4,
        beatUnit: 4,
        subdivision: 2,
        swing: 0.0,
        bars: 1,
        steps: _buildSteps(
          strums: 'D - X U D - X U',
          kick:   [0.95, 0.00, 0.82, 0.00, 0.90, 0.00, 0.82, 0.00],
          snare:  [0.00, 0.00, 0.95, 0.00, 0.00, 0.00, 0.98, 0.00],
          hat:    [0.75, 0.55, 0.88, 0.55, 0.75, 0.55, 0.88, 0.60],
          click:  [1.00, 0.00, 0.70, 0.00, 0.75, 0.00, 0.70, 0.00],
          accents: const {0},
        ),
      ),
      RhythmPreset(
        id: 'web_neosoul_16th',
        name: 'Neo-Soul Swung 16th',
        description: 'Laid-back swung 16th-note neo-soul pocket with syncopated kick and soft ghosted snare.',
        source: RhythmSource.web,
        sourceUrl: 'https://maprisma.com/chords/rhythms/funk-soul.json',
        style: 'soul',
        tags: const ['4/4', 'soul', 'neo-soul', '16th', 'swing'],
        bpm: 86,
        beatsPerBar: 4,
        beatUnit: 4,
        subdivision: 4,
        swing: 0.24,
        bars: 1,
        steps: _buildSteps(
          strums: 'D - - U X - D - - U X - D - U X',
          kick:   [0.95, 0.00, 0.00, 0.62, 0.00, 0.00, 0.00, 0.52, 0.00, 0.00, 0.85, 0.00, 0.00, 0.00, 0.00, 0.00],
          snare:  [0.00, 0.00, 0.00, 0.00, 0.92, 0.00, 0.00, 0.30, 0.00, 0.00, 0.00, 0.00, 0.95, 0.00, 0.28, 0.00],
          hat:    [0.72, 0.35, 0.58, 0.42, 0.70, 0.35, 0.58, 0.40, 0.72, 0.35, 0.58, 0.42, 0.70, 0.35, 0.62, 0.45],
          click:  [1.00, 0.00, 0.00, 0.00, 0.62, 0.00, 0.00, 0.00, 0.72, 0.00, 0.00, 0.00, 0.62, 0.00, 0.00, 0.00],
          accents: const {0},
        ),
      ),
    ],
  ),
]);

bool _isBlockedIpv4Bytes(List<int> b) {
  if (b.length != 4) return true;
  final a = b[0], c = b[1], d = b[2];
  if (a == 0) return true; // 0.0.0.0/8
  if (a == 10) return true; // 10.0.0.0/8 private
  if (a == 100 && c >= 64 && c <= 127) return true; // 100.64.0.0/10 CGNAT
  if (a == 127) return true; // 127.0.0.0/8 loopback
  if (a == 169 && c == 254) return true; // 169.254.0.0/16 link-local / cloud metadata
  if (a == 172 && c >= 16 && c <= 31) return true; // 172.16.0.0/12 private
  if (a == 192 && c == 0 && (d == 0 || d == 2)) return true; // 192.0.0.0/24, 192.0.2.0/24
  if (a == 192 && c == 88 && d == 99) return true; // 192.88.99.0/24 6to4 relay anycast
  if (a == 192 && c == 168) return true; // 192.168.0.0/16 private
  if (a == 198 && (c == 18 || c == 19)) return true; // 198.18.0.0/15 benchmarking
  if (a == 198 && c == 51 && d == 100) return true; // 198.51.100.0/24 documentation
  if (a == 203 && c == 0 && d == 113) return true; // 203.0.113.0/24 documentation
  if (a >= 224) return true; // multicast & reserved/broadcast
  return false;
}

/// True for every address a rhythm-pack download must not reach.
///
/// IPv4: private, loopback, link-local, CGNAT, documentation, benchmarking, multicast and
/// reserved ranges. IPv6 is an allow-list: only global unicast `2000::/3` passes (so NAT64
/// `64:ff9b::/96` and `64:ff9b:1::/48`, ULA, link-local, multicast, `::`, `::1` and
/// IPv4-compatible addresses are refused), minus the special `2001::/23` block (Teredo
/// `2001::/32`, benchmarking, ORCHID), documentation `2001:db8::/32` and `3fff::/20`, and
/// 6to4 `2002::/16` (which tunnels to an IPv4 address). An IPv4-mapped `::ffff:a.b.c.d`
/// is judged by its IPv4 address. Anything that is not an IPv4/IPv6 address is refused.
bool _isBlockedAddress(InternetAddress addr) {
  final raw = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4) {
    return _isBlockedIpv4Bytes(raw);
  }
  if (addr.type != InternetAddressType.IPv6 || raw.length != 16) return true;
  // IPv4-mapped ::ffff:a.b.c.d → the IPv4 rules
  var v4Mapped = true;
  for (var i = 0; i < 10; i++) {
    if (raw[i] != 0) {
      v4Mapped = false;
      break;
    }
  }
  if (v4Mapped && raw[10] == 0xff && raw[11] == 0xff) {
    return _isBlockedIpv4Bytes(raw.sublist(12, 16));
  }
  // only global unicast 2000::/3
  if ((raw[0] & 0xe0) != 0x20) return true;
  // 2001::/23 IETF special-purpose block (Teredo 2001::/32, benchmarking, ORCHID …)
  if (raw[0] == 0x20 && raw[1] == 0x01 && (raw[2] & 0xfe) == 0x00) return true;
  // 2001:db8::/32 documentation
  if (raw[0] == 0x20 && raw[1] == 0x01 && raw[2] == 0x0d && raw[3] == 0xb8) return true;
  // 2002::/16 6to4
  if (raw[0] == 0x20 && raw[1] == 0x02) return true;
  // 3fff::/20 documentation
  if (raw[0] == 0x3f && raw[1] == 0xff && (raw[2] & 0xf0) == 0x00) return true;
  return false;
}

/// Exposed for tests: whether a rhythm-pack download would refuse [addr].
bool debugIsBlockedRhythmAddress(InternetAddress addr) => _isBlockedAddress(addr);

final _asciiHostname = RegExp(r'^[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?\.?$');

/// Validates [uri] and resolves its host once; returns the single address the download
/// connects to (pinned, so a second DNS answer cannot point the connection elsewhere).
Future<InternetAddress> _validateDownloadUri(Uri uri, {required bool allowLoopbackForTest}) async {
  final String text;
  try {
    text = uri.toString();
  } on Object {
    throw RhythmError('invalid_url', 'Invalid URL');
  }
  if (text.length > maxRhythmUrlChars) {
    throw RhythmError('invalid_url', 'URL is longer than $maxRhythmUrlChars characters');
  }
  if (!_isCleanUrlText(text)) {
    throw RhythmError('invalid_url', 'URL contains spaces, control or non-ASCII characters');
  }
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.toLowerCase();
  // `localhost.` is `localhost`: the local-name checks look at the name without the root dot
  final bareHost = host.endsWith('.') ? host.substring(0, host.length - 1) : host;
  if (uri.userInfo.isNotEmpty) {
    throw RhythmError('invalid_url', 'URLs with embedded credentials are not allowed');
  }
  if (host.isEmpty) {
    throw RhythmError('invalid_url', 'URL must include a hostname');
  }

  final allowedScheme = scheme == 'https' || (allowLoopbackForTest && scheme == 'http');
  if (!allowedScheme) {
    throw RhythmError('invalid_url', 'Only HTTPS URLs are allowed (got "${uri.scheme}")');
  }

  if (!allowLoopbackForTest) {
    if (bareHost == 'localhost' ||
        bareHost.endsWith('.localhost') ||
        bareHost.endsWith('.local') ||
        bareHost.endsWith('.internal')) {
      throw RhythmError('blocked_host', 'Local/private host "$host" is not allowed');
    }
  }

  final literal = InternetAddress.tryParse(host);
  if (literal == null && !_asciiHostname.hasMatch(host)) {
    throw RhythmError('invalid_url', 'Invalid host name "$host"');
  }
  final List<InternetAddress> addrs;
  if (literal != null) {
    addrs = [literal];
  } else {
    try {
      addrs = await _boundedLookup(host, const Duration(seconds: 5));
    } on SocketException catch (e) {
      throw RhythmError('network', 'Could not resolve "$host": ${e.message}');
    } on TimeoutException {
      throw RhythmError('timeout', 'DNS lookup timed out for "$host"');
    } on ArgumentError {
      throw RhythmError('invalid_url', 'Invalid host name "$host"');
    }
  }
  if (addrs.isEmpty) {
    throw RhythmError('network', 'No addresses resolved for "$host"');
  }

  for (final addr in addrs) {
    if (allowLoopbackForTest && addr.isLoopback) continue;
    if (_isBlockedAddress(addr)) {
      throw RhythmError('blocked_host', 'Private, loopback, or link-local host "$host" is blocked');
    }
  }
  if (allowLoopbackForTest && scheme == 'http' && !addrs.every((a) => a.isLoopback)) {
    throw RhythmError('invalid_url', 'Plain HTTP is only allowed for loopback addresses in tests');
  }
  return addrs.first;
}

/// `InternetAddress.lookup` cannot be cancelled: a lookup past its deadline keeps its resolver
/// thread until the system resolver gives up. At most this many lookups run at once in the app
/// (every rhythm download, URL dialog and redirect hop together); one that timed out keeps its
/// place until the lookup has really ended, and a lookup that finds no free place fails at once
/// with `RhythmError('busy')` without resolving anything.
const maxRhythmDnsLookups = 2;

var _rhythmDnsLookups = 0;

/// Tests only: the lookup rhythm downloads resolve host names with (null: `InternetAddress.lookup`).
Future<List<InternetAddress>> Function(String host)? debugRhythmDnsLookup;

/// [host]'s addresses within [timeout], holding one of the [maxRhythmDnsLookups] places until the
/// lookup itself ends (also after a timeout).
Future<List<InternetAddress>> _boundedLookup(String host, Duration timeout) {
  if (_rhythmDnsLookups >= maxRhythmDnsLookups) {
    throw RhythmError('busy', 'Too many DNS lookups are still running; try again in a moment');
  }
  _rhythmDnsLookups++;
  final Future<List<InternetAddress>> lookup;
  try {
    lookup = (debugRhythmDnsLookup ?? InternetAddress.lookup)(host);
  } on Object {
    _rhythmDnsLookups--; // no lookup started: the place was never used
    rethrow;
  }
  // only now is the place free again: the lookup has really ended
  lookup.whenComplete(() => _rhythmDnsLookups--).ignore();
  return lookup.timeout(timeout);
}

/// Opens the connection to the [pinned] address checked by [_validateDownloadUri]; for
/// HTTPS the TLS handshake (SNI and certificate check) uses the URL's host name.
Future<ConnectionTask<Socket>> _pinnedConnection(Uri uri, InternetAddress pinned, Duration handshake) async {
  final https = uri.scheme.toLowerCase() == 'https';
  final port = uri.hasPort ? uri.port : (https ? 443 : 80);
  final task = await Socket.startConnect(pinned, port);
  if (!https) return task;
  // A download that gave up (its deadline, or `close(force: true)` cancelling this task) must
  // not keep a TLS connection: a handshake that ends later is destroyed at once. While a
  // server stalls the handshake itself, dart:io offers no way to close the socket that
  // `SecureSocket.secure` took over (the VM's ConnectionTask.cancel is a no-op once TCP is
  // connected); the handshake has the download's remaining time, so the download fails on
  // time, and only that one connection lingers until the server or the app closes it.
  var abandoned = false;
  final secured = task.socket.then((s) {
    if (abandoned) {
      s.destroy();
      throw const SocketException('Connection cancelled');
    }
    final handshaking = SecureSocket.secure(s, host: uri.host);
    handshaking.then((ss) {
      if (abandoned) ss.destroy();
    }, onError: (_) {}).ignore();
    return handshaking.timeout(
      handshake,
      onTimeout: () {
        abandoned = true;
        throw TimeoutException('TLS handshake timed out', handshake);
      },
    );
  });
  return ConnectionTask.fromSocket(secured, () {
    abandoned = true;
    task.cancel();
  });
}

/// Tests only: the gzip filter a rhythm-pack download inflates with (null: zlib's).
RawZLibFilter Function()? debugRhythmGzipFilter;

/// Safely downloads and parses a rhythm preset or pack JSON from [url].
///
/// Enforces:
/// - HTTPS only (rejects `http://`, `file://`, and embedded URL userinfo).
/// - At most [maxRhythmUrlChars] printable ASCII characters (initial URL and every redirect).
/// - DNS/IP validation rejecting every non-global address (see [_isBlockedAddress]; unless
///   [allowLoopbackForTest] is explicitly enabled for local test servers), on the initial URL
///   and every redirect, and the connection goes to the checked address (no DNS rebinding).
/// - One overall [timeout] (default 15 s) for connect, TLS, headers and body, at most
///   [maxRedirects] (default 3) validated hops; headers are capped by `dart:io` (1 MiB).
/// - Hard streaming byte cap [maxBytes] (default 512 KiB) that aborts immediately if exceeded;
///   asks for an uncompressed body (`Accept-Encoding: identity`, no auto-gzip); a gzip body a
///   host sends anyway is inflated block by block with the same cap on input and output; any
///   other `Content-Encoding` is refused.
/// - Full schema validation via [parseRhythmImportJson].
Future<List<RhythmPreset>> fetchRhythmPresetsFromUrl(
  Uri url, {
  HttpClient? client,
  bool allowLoopbackForTest = false,
  int maxBytes = maxRhythmDownloadBytes,
  Duration timeout = const Duration(seconds: 15),
  int maxRedirects = 3,
}) async {
  if (maxBytes <= 0 || maxBytes > maxRhythmDownloadBytes) {
    throw ArgumentError.value(maxBytes, 'maxBytes', 'must be in 1..$maxRhythmDownloadBytes');
  }

  final ownsClient = client == null;
  final httpClient = client ?? HttpClient();
  if (ownsClient) {
    httpClient.connectionTimeout = timeout;
  }
  final stopwatch = Stopwatch()..start();
  // Direct connections only, always to the address checked for that host.
  final pinned = <String, InternetAddress>{};
  httpClient.findProxy = (_) => 'DIRECT';
  // No transparent gzip: the byte cap counts what arrives, and a compressed bomb is refused
  // instead of being inflated in bursts on the caller's isolate.
  httpClient.autoUncompress = false;
  httpClient.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) {
    final addr = pinned[uri.host.toLowerCase()];
    if (addr == null || proxyHost != null) {
      return Future.error(RhythmError('blocked_host', 'Connection to an unchecked host refused'));
    }
    final left = timeout - stopwatch.elapsed;
    if (left <= Duration.zero) {
      return Future.error(RhythmError('timeout', 'Download timed out after ${timeout.inSeconds}s'));
    }
    return _pinnedConnection(uri, addr, left);
  };

  Duration remaining() {
    final left = timeout - stopwatch.elapsed;
    if (left <= Duration.zero) {
      throw RhythmError('timeout', 'Download timed out after ${timeout.inSeconds}s');
    }
    return left;
  }

  try {
    var currentUri = url;
    HttpClientResponse? response;

    for (var hop = 0; hop <= maxRedirects; hop++) {
      final addr = await _validateDownloadUri(currentUri, allowLoopbackForTest: allowLoopbackForTest)
          .timeout(remaining());
      pinned[currentUri.host.toLowerCase()] = addr;

      final HttpClientRequest request;
      try {
        request = await httpClient.getUrl(currentUri).timeout(remaining());
      } on TimeoutException {
        throw RhythmError('timeout', 'Connection timed out');
      } on SocketException catch (e) {
        throw RhythmError('network', 'Connection failed: ${e.message}');
      } on HttpException catch (e) {
        throw RhythmError('network', 'HTTP error: ${e.message}');
      }

      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      request.headers.set(HttpHeaders.userAgentHeader, 'MaprismaChords/1.0');

      final HttpClientResponse res;
      try {
        res = await request.close().timeout(remaining());
      } on TimeoutException {
        throw RhythmError('timeout', 'Response timed out');
      } on SocketException catch (e) {
        throw RhythmError('network', 'Network error: ${e.message}');
      } on HttpException catch (e) {
        throw RhythmError('network', 'HTTP error: ${e.message}');
      }

      if (res.statusCode == 301 ||
          res.statusCode == 302 ||
          res.statusCode == 303 ||
          res.statusCode == 307 ||
          res.statusCode == 308) {
        final location = res.headers.value(HttpHeaders.locationHeader);
        await res.listen((_) {}).cancel().catchError((_) {});
        if (location == null || location.trim().isEmpty) {
          throw RhythmError('http_error', 'Redirect missing Location header');
        }
        if (hop == maxRedirects) {
          throw RhythmError('too_many_redirects', 'Exceeded maximum redirects ($maxRedirects)');
        }
        final target = location.trim();
        if (target.length > maxRhythmUrlChars || !_isCleanUrlText(target)) {
          throw RhythmError('invalid_url', 'Redirect target is not a valid URL');
        }
        try {
          currentUri = currentUri.resolve(target);
        } on FormatException {
          throw RhythmError('invalid_url', 'Redirect target is not a valid URL');
        }
        continue;
      }

      response = res;
      break;
    }

    if (response == null) {
      throw RhythmError('too_many_redirects', 'Exceeded maximum redirects ($maxRedirects)');
    }

    if (response.statusCode != HttpStatus.ok) {
      await response.listen((_) {}).cancel().catchError((_) {});
      throw RhythmError('http_error', 'Server returned HTTP ${response.statusCode}');
    }

    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader)?.trim().toLowerCase() ?? '';
    final gzipped = encoding == 'gzip' || encoding == 'x-gzip';
    if (encoding.isNotEmpty && encoding != 'identity' && !gzipped) {
      await response.listen((_) {}).cancel().catchError((_) {});
      throw RhythmError('invalid_payload', 'Unexpected Content-Encoding "${clipLine(encoding, 32)}"');
    }
    // A host that sends gzip anyway is inflated here, one bounded block at a time: both the
    // compressed input and the inflated output are held to [maxBytes], and the download
    // stops as soon as either is exceeded (a gzip bomb never grows past the cap).
    final inflater = gzipped ? (debugRhythmGzipFilter?.call() ?? RawZLibFilter.inflateFilter(gzip: true)) : null;

    if (response.contentLength > maxBytes) {
      await response.listen((_) {}).cancel().catchError((_) {});
      throw RhythmError('response_too_large', 'Response exceeds $maxBytes bytes');
    }

    final buffer = BytesBuilder(copy: false);
    var total = 0; // bytes received
    var inflated = 0; // bytes after gzip
    final completer = Completer<List<int>>();
    late final StreamSubscription<List<int>> sub;
    void tooLarge() {
      sub.cancel();
      completer.completeError(RhythmError('response_too_large', 'Response exceeded $maxBytes bytes'));
    }

    /// Moves the inflater's output into [buffer]; false once the cap is exceeded.
    bool drain({bool end = false}) {
      while (true) {
        final List<int>? out;
        try {
          out = inflater!.processed(flush: end, end: end);
        } on Object {
          throw RhythmError('invalid_payload', 'The gzip body is damaged');
        }
        if (out == null) return true;
        inflated += out.length;
        if (inflated > maxBytes) return false;
        buffer.add(out);
      }
    }

    sub = response.listen(
      (chunk) {
        if (completer.isCompleted) return;
        total += chunk.length;
        if (total > maxBytes) {
          tooLarge();
          return;
        }
        if (inflater == null) {
          buffer.add(chunk);
          return;
        }
        try {
          try {
            inflater.process(chunk, 0, chunk.length);
          } on Object {
            throw RhythmError('invalid_payload', 'The gzip body is damaged');
          }
          if (!drain()) tooLarge();
        } on RhythmError catch (e) {
          sub.cancel();
          completer.completeError(e);
        }
      },
      onError: (Object err, StackTrace st) {
        if (!completer.isCompleted) {
          completer.completeError(RhythmError('network', 'Read failed: $err'), st);
        }
      },
      onDone: () {
        if (completer.isCompleted) return;
        if (inflater != null) {
          try {
            if (!drain(end: true)) {
              completer.completeError(RhythmError('response_too_large', 'Response exceeded $maxBytes bytes'));
              return;
            }
          } on RhythmError catch (e) {
            completer.completeError(e);
            return;
          }
        }
        completer.complete(buffer.takeBytes());
      },
      cancelOnError: true,
    );

    final List<int> bytes;
    try {
      bytes = await completer.future.timeout(
        remaining(),
        onTimeout: () {
          sub.cancel();
          throw RhythmError('timeout', 'Body read timed out');
        },
      );
    } on RhythmError {
      rethrow;
    }

    final String text;
    try {
      text = utf8.decode(bytes, allowMalformed: false);
    } on FormatException {
      throw RhythmError('invalid_payload', 'Downloaded rhythm payload is not valid UTF-8');
    }

    try {
      return parseRhythmImportJson(
        text,
        defaultSource: RhythmSource.web,
        sourceUrl: currentUri.scheme.toLowerCase() == 'https' ? currentUri.toString() : null,
      );
    } on FormatException catch (e) {
      throw RhythmError('invalid_payload', 'Invalid rhythm JSON: ${e.message}');
    }
  } on RhythmError {
    rethrow;
  } on TimeoutException {
    throw RhythmError('timeout', 'Download timed out after ${timeout.inSeconds}s');
  } on SocketException catch (e) {
    throw RhythmError('network', 'Network error: ${e.message}');
  } on HandshakeException catch (e) {
    throw RhythmError('network', 'TLS error: ${e.message}');
  } on HttpException catch (e) {
    throw RhythmError('network', 'HTTP error: ${e.message}');
  } on ArgumentError {
    throw RhythmError('invalid_url', 'Invalid URL');
  } on FormatException {
    throw RhythmError('invalid_url', 'Invalid URL');
  } on Object catch (e) {
    throw RhythmError('network', 'Download failed: ${e.runtimeType}');
  } finally {
    if (ownsClient) {
      httpClient.close(force: true);
    }
  }
}
