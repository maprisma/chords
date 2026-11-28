/// Band & per-instrument separation results from the audio engine (bass notes,
/// drum hits, active instruments, and 4-string bass tab mapping).
library;

/// Maximum number of bass notes accepted from the engine or `analysis.json`.
const int maxBassNotes = 20000;

/// Maximum number of drum hits accepted from the engine or `analysis.json`.
const int maxDrumHits = 40000;

/// Standard 4-string bass open-string MIDI pitches: E1 (28), A1 (33), D2 (38), G2 (43).
const List<int> standardBassTuning = [28, 33, 38, 43];

/// One detected bass note (`[start, end)` in seconds, MIDI `28..55` = E1..G3).
final class BassNote {
  factory BassNote({
    required double start,
    required double end,
    required int midi,
    double velocity = 1.0,
    double confidence = 1.0,
  }) {
    if (!start.isFinite || start < 0) {
      throw ArgumentError.value(start, 'start', 'must be finite and >= 0');
    }
    if (!end.isFinite || end < start) {
      throw ArgumentError.value(end, 'end', 'must be finite and >= start');
    }
    if (midi < 0 || midi > 127) {
      throw RangeError.range(midi, 0, 127, 'midi');
    }
    if (!velocity.isFinite || velocity < 0.0 || velocity > 1.0) {
      throw ArgumentError.value(velocity, 'velocity', 'must be finite and in 0..1');
    }
    if (!confidence.isFinite || confidence < 0.0 || confidence > 1.0) {
      throw ArgumentError.value(confidence, 'confidence', 'must be finite and in 0..1');
    }
    return BassNote._(start: start, end: end, midi: midi, velocity: velocity, confidence: confidence);
  }

  const BassNote._({
    required this.start,
    required this.end,
    required this.midi,
    required this.velocity,
    required this.confidence,
  });

  final double start;
  final double end;
  final int midi;
  final double velocity;
  final double confidence;

  double get duration => end - start;

  Map<String, Object?> toJson() => {
    'start': start,
    'end': end,
    'midi': midi,
    'velocity': velocity,
    'confidence': confidence,
  };

  factory BassNote.fromJson(Map<String, Object?> json) {
    final rawStart = json['start'];
    final rawEnd = json['end'];
    final rawMidi = json['midi'];
    final rawVel = json['velocity'];
    final rawConf = json['confidence'];
    if (rawStart is! num || rawEnd is! num || rawMidi is! int) {
      throw FormatException('Invalid BassNote JSON: $json');
    }
    final start = rawStart.toDouble();
    final end = rawEnd.toDouble();
    final velocity = rawVel is num ? rawVel.toDouble() : 1.0;
    final confidence = rawConf is num ? rawConf.toDouble() : 1.0;
    if (!start.isFinite ||
        start < 0 ||
        !end.isFinite ||
        end < start ||
        rawMidi < 0 ||
        rawMidi > 127 ||
        !velocity.isFinite ||
        velocity < 0 ||
        velocity > 1 ||
        !confidence.isFinite ||
        confidence < 0 ||
        confidence > 1) {
      throw FormatException('BassNote values out of range: $json');
    }
    return BassNote._(start: start, end: end, midi: rawMidi, velocity: velocity, confidence: confidence);
  }

  @override
  bool operator ==(Object other) =>
      other is BassNote &&
      start == other.start &&
      end == other.end &&
      midi == other.midi &&
      velocity == other.velocity &&
      confidence == other.confidence;

  @override
  int get hashCode => Object.hash(start, end, midi, velocity, confidence);
}

/// One bass note mapped onto a 4-string bass guitar (`string` `0..3`: E, A, D, G; `fret` `0..20`).
final class BassTabNote {
  const BassTabNote({
    required this.start,
    required this.end,
    required this.string,
    required this.fret,
    required this.midi,
    required this.velocity,
  });

  final double start;
  final double end;
  final int string;
  final int fret;
  final int midi;
  final double velocity;
}

/// Maps bass notes onto a 4-string bass (`E1=28, A1=33, D2=38, G2=43`), preferring low frets
/// and minimal fret jumps between consecutive notes.
List<BassTabNote> mapBassTab(List<BassNote> notes, {int transpose = 0, int maxFret = 15}) {
  final out = <BassTabNote>[];
  int? lastFret;
  int? lastString;
  for (final n in notes) {
    final target = n.midi + transpose;
    int? bestStr, bestFret;
    var bestCost = double.infinity;
    for (var s = 0; s < 4; s++) {
      final f = target - standardBassTuning[s];
      if (f < 0 || f > maxFret) continue;
      // Prefer open strings and low positions, plus smooth hand continuity.
      var cost = f == 0 ? 0.0 : (0.5 + f * 0.25);
      if (lastFret != null && lastString != null) {
        cost += (f - lastFret).abs() * 0.45 + (s - lastString).abs() * 0.2;
      }
      if (cost < bestCost) {
        bestCost = cost;
        bestStr = s;
        bestFret = f;
      }
    }
    if (bestStr != null && bestFret != null) {
      out.add(BassTabNote(start: n.start, end: n.end, string: bestStr, fret: bestFret, midi: target, velocity: n.velocity));
      lastFret = bestFret;
      lastString = bestStr;
    }
  }
  return out;
}

/// Standard 4-string violin open strings: G3 (55), D4 (62), A4 (69), E5 (76).
const List<int> standardViolinTuning = [55, 62, 69, 76];

/// One violin note placed on a 4-string violin (`string` `0..3`: G, D, A, E).
final class ViolinNote {
  const ViolinNote({
    required this.start,
    required this.end,
    required this.string,
    required this.semitones,
    required this.midi,
    required this.velocity,
  });

  final double start;
  final double end;
  final int string;

  /// Semitones above the open string (`0` = open string).
  final int semitones;
  final int midi;
  final double velocity;

  double get duration => end - start;

  /// Approximate violin hand position (`0` = open, `1` = 1st pos, `3` = 3rd pos, `5` = 5th pos…).
  int get position {
    if (semitones == 0) return 0;
    if (semitones <= 7) return 1;
    if (semitones <= 11) return 3;
    if (semitones <= 15) return 5;
    return 7;
  }
}

/// Maps melodic notes onto a 4-string violin (`G3, D4, A4, E5`), preferring first position
/// and smooth string continuity.
List<ViolinNote> mapViolinNotes(List<({double start, double end, int midi, double velocity})> notes, {int transpose = 0}) {
  final out = <ViolinNote>[];
  int? lastSemi;
  int? lastString;
  for (final n in notes) {
    final target = n.midi + transpose;
    int? bestStr, bestSemi;
    var bestCost = double.infinity;
    for (var s = 0; s < 4; s++) {
      final semi = target - standardViolinTuning[s];
      if (semi < 0 || semi > 24) continue;
      // Strongly prefer open strings & 1st position (0..7 semitones), then smooth shifts.
      var cost = semi == 0 ? 0.0 : (semi <= 7 ? 0.5 + semi * 0.15 : 2.5 + (semi - 7) * 0.45);
      if (lastSemi != null && lastString != null) {
        cost += (semi - lastSemi).abs() * 0.28 + (s - lastString).abs() * 0.25;
      }
      if (cost < bestCost) {
        bestCost = cost;
        bestStr = s;
        bestSemi = semi;
      }
    }
    if (bestStr != null && bestSemi != null) {
      out.add(ViolinNote(start: n.start, end: n.end, string: bestStr, semitones: bestSemi, midi: target, velocity: n.velocity));
      lastSemi = bestSemi;
      lastString = bestStr;
    }
  }
  return out;
}

/// Percussion kit piece detected by HPSS.
enum DrumKind {
  kick,
  snare,
  hat;

  static DrumKind parse(String value) {
    for (final k in values) {
      if (k.name == value) return k;
    }
    throw FormatException('Invalid drum kind: "$value"');
  }
}

/// One detected drum hit (`time` in seconds, `kind` kick/snare/hat, `velocity` 0..1).
final class DrumHit {
  factory DrumHit({required double time, required DrumKind kind, double velocity = 1.0}) {
    if (!time.isFinite || time < 0) {
      throw ArgumentError.value(time, 'time', 'must be finite and >= 0');
    }
    if (!velocity.isFinite || velocity < 0.0 || velocity > 1.0) {
      throw ArgumentError.value(velocity, 'velocity', 'must be finite and in 0..1');
    }
    return DrumHit._(time: time, kind: kind, velocity: velocity);
  }

  const DrumHit._({required this.time, required this.kind, required this.velocity});

  final double time;
  final DrumKind kind;
  final double velocity;

  Map<String, Object?> toJson() => {
    'time': time,
    'kind': kind.name,
    'velocity': velocity,
  };

  factory DrumHit.fromJson(Map<String, Object?> json) {
    final rawTime = json['time'];
    final rawKind = json['kind'];
    final rawVel = json['velocity'];
    if (rawTime is! num || rawKind is! String) {
      throw FormatException('Invalid DrumHit JSON: $json');
    }
    final time = rawTime.toDouble();
    final velocity = rawVel is num ? rawVel.toDouble() : 1.0;
    if (!time.isFinite || time < 0 || !velocity.isFinite || velocity < 0 || velocity > 1) {
      throw FormatException('DrumHit values out of range: $json');
    }
    return DrumHit._(time: time, kind: DrumKind.parse(rawKind), velocity: velocity);
  }

  @override
  bool operator ==(Object other) =>
      other is DrumHit && time == other.time && kind == other.kind && velocity == other.velocity;

  @override
  int get hashCode => Object.hash(time, kind, velocity);
}

/// Band & per-instrument analysis attached to an [AnalysisResult].
final class BandAnalysis {
  factory BandAnalysis({
    bool isBand = false,
    List<String> instruments = const [],
    List<BassNote> bass = const [],
    List<DrumHit> drums = const [],
  }) {
    if (bass.length > maxBassNotes) {
      throw RangeError.range(bass.length, 0, maxBassNotes, 'bass.length');
    }
    if (drums.length > maxDrumHits) {
      throw RangeError.range(drums.length, 0, maxDrumHits, 'drums.length');
    }
    return BandAnalysis._(
      isBand: isBand,
      instruments: List<String>.unmodifiable(instruments),
      bass: List<BassNote>.unmodifiable(bass),
      drums: List<DrumHit>.unmodifiable(drums),
    );
  }

  const BandAnalysis._({
    required this.isBand,
    required this.instruments,
    required this.bass,
    required this.drums,
  });

  static const empty = BandAnalysis._(isBand: false, instruments: [], bass: [], drums: []);

  final bool isBand;
  final List<String> instruments;
  final List<BassNote> bass;
  final List<DrumHit> drums;

  bool get hasBass => bass.isNotEmpty;
  bool get hasDrums => drums.isNotEmpty;

  Map<String, Object?> toJson() => {
    'is_band': isBand,
    'instruments': instruments,
    'bass': [for (final n in bass) n.toJson()],
    'drums': [for (final h in drums) h.toJson()],
  };

  factory BandAnalysis.fromJson(Map<String, Object?> json) {
    final rawBand = json['is_band'];
    final rawInst = json['instruments'];
    final rawBass = json['bass'];
    final rawDrums = json['drums'];
    if (rawBand != null && rawBand is! bool) {
      throw FormatException('Invalid band.is_band: $rawBand');
    }
    if (rawInst != null && rawInst is! List) {
      throw FormatException('Invalid band.instruments: $rawInst');
    }
    if (rawBass != null && rawBass is! List) {
      throw FormatException('Invalid band.bass: $rawBass');
    }
    if (rawDrums != null && rawDrums is! List) {
      throw FormatException('Invalid band.drums: $rawDrums');
    }
    final insts = <String>[];
    if (rawInst is List) {
      for (final x in rawInst) {
        if (x is! String) throw FormatException('Invalid band instrument: $x');
        insts.add(x);
      }
    }
    final bass = <BassNote>[];
    if (rawBass is List) {
      if (rawBass.length > maxBassNotes) {
        throw FormatException('Too many bass notes: ${rawBass.length}');
      }
      for (final x in rawBass) {
        if (x is! Map) throw FormatException('Invalid BassNote entry: $x');
        bass.add(BassNote.fromJson(Map<String, Object?>.from(x)));
      }
    }
    final drums = <DrumHit>[];
    if (rawDrums is List) {
      if (rawDrums.length > maxDrumHits) {
        throw FormatException('Too many drum hits: ${rawDrums.length}');
      }
      for (final x in rawDrums) {
        if (x is! Map) throw FormatException('Invalid DrumHit entry: $x');
        drums.add(DrumHit.fromJson(Map<String, Object?>.from(x)));
      }
    }
    return BandAnalysis._(
      isBand: (rawBand as bool?) ?? false,
      instruments: List<String>.unmodifiable(insts),
      bass: List<BassNote>.unmodifiable(bass),
      drums: List<DrumHit>.unmodifiable(drums),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! BandAnalysis) return false;
    if (isBand != other.isBand ||
        instruments.length != other.instruments.length ||
        bass.length != other.bass.length ||
        drums.length != other.drums.length) {
      return false;
    }
    for (var i = 0; i < instruments.length; i++) {
      if (instruments[i] != other.instruments[i]) return false;
    }
    for (var i = 0; i < bass.length; i++) {
      if (bass[i] != other.bass[i]) return false;
    }
    for (var i = 0; i < drums.length; i++) {
      if (drums[i] != other.drums[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(isBand, Object.hashAll(instruments), Object.hashAll(bass), Object.hashAll(drums));
}
