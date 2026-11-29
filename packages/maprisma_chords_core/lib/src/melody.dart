/// Detected lead melody / solo notes and sections from the audio engine,
/// with strict JSON parsing, bounded counts, and lossless JSON round-trip.
library;

/// Maximum number of melody notes accepted from the engine or `analysis.json`.
const int maxMelodyNotes = 20000;

/// Maximum number of melody sections accepted from the engine or `analysis.json`.
const int maxMelodySections = 4096;

/// Classification of a time span in a detected [Melody].
enum MelodySectionKind {
  solo,
  rhythm,

  /// Talking (e.g. a teacher in a lesson) for at least a second; never shown as notes.
  speech;

  /// Parses `"solo"`, `"rhythm"` or `"speech"`, throwing [FormatException] for anything else.
  static MelodySectionKind parse(String value) {
    for (final k in values) {
      if (k.name == value) return k;
    }
    throw FormatException('Invalid melody section kind: "$value"');
  }
}

/// One detected lead note (`[start, end)` in seconds) from the audio engine.
final class MelodyNote {
  factory MelodyNote({
    required double start,
    required double end,
    required int midi,
    double cents = 0.0,
    double velocity = 1.0,
    double confidence = 1.0,
    String? instrument,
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
    if (!cents.isFinite || cents < -100.0 || cents > 100.0) {
      throw ArgumentError.value(cents, 'cents', 'must be finite and in -100..100');
    }
    if (!velocity.isFinite || velocity < 0.0 || velocity > 1.0) {
      throw ArgumentError.value(velocity, 'velocity', 'must be finite and in 0..1');
    }
    if (!confidence.isFinite || confidence < 0.0 || confidence > 1.0) {
      throw ArgumentError.value(confidence, 'confidence', 'must be finite and in 0..1');
    }
    return MelodyNote._(
      start: start,
      end: end,
      midi: midi,
      cents: cents,
      velocity: velocity,
      confidence: confidence,
      instrument: instrument,
    );
  }

  const MelodyNote._({
    required this.start,
    required this.end,
    required this.midi,
    required this.cents,
    required this.velocity,
    required this.confidence,
    this.instrument,
  });

  final double start;
  final double end;

  /// Rounded MIDI note number (`0..127`, e.g. `40` = E2, `64` = E4).
  final int midi;

  /// Fine pitch offset in cents from [midi] (`-100..100`).
  final double cents;

  /// Relative note loudness/attack intensity (`0..1`).
  final double velocity;

  /// Detection confidence (`0..1`).
  final double confidence;

  /// Optional detected solo instrument (`"guitar"`, `"violin"`, `"keys"`, `"lead"`).
  final String? instrument;

  /// Note length in seconds (`end - start`).
  double get duration => end - start;

  /// Continuous MIDI pitch including [cents] offset.
  double get exactMidi => midi + cents / 100.0;

  /// Pitch class in `0..11` (`0` = C .. `11` = B).
  int get pitchClass => midi % 12;

  MelodyNote copyWith({
    double? start,
    double? end,
    int? midi,
    double? cents,
    double? velocity,
    double? confidence,
    String? instrument,
  }) => MelodyNote(
    start: start ?? this.start,
    end: end ?? this.end,
    midi: midi ?? this.midi,
    cents: cents ?? this.cents,
    velocity: velocity ?? this.velocity,
    confidence: confidence ?? this.confidence,
    instrument: instrument ?? this.instrument,
  );

  /// Returns a copy transposed by [semitones] (throws [RangeError] if outside `0..127`).
  MelodyNote transpose(int semitones) {
    if (semitones == 0) return this;
    return copyWith(midi: midi + semitones);
  }

  Map<String, Object?> toJson() => {
    'start': start,
    'end': end,
    'midi': midi,
    'cents': cents,
    'velocity': velocity,
    'confidence': confidence,
    if (instrument != null) 'instrument': instrument,
  };

  factory MelodyNote.fromJson(Map<String, Object?> json) {
    final rawStart = json['start'];
    final rawEnd = json['end'];
    final rawMidi = json['midi'];
    final rawCents = json['cents'];
    final rawVelocity = json['velocity'];
    final rawConfidence = json['confidence'];
    final rawInst = json['instrument'];

    if (rawStart is! num || rawEnd is! num || rawMidi is! int) {
      throw FormatException('Invalid MelodyNote JSON: $json');
    }
    if (rawCents != null && rawCents is! num) {
      throw FormatException('Invalid MelodyNote cents: $json');
    }
    if (rawVelocity != null && rawVelocity is! num) {
      throw FormatException('Invalid MelodyNote velocity: $json');
    }
    if (rawConfidence != null && rawConfidence is! num) {
      throw FormatException('Invalid MelodyNote confidence: $json');
    }
    final inst = rawInst is String && rawInst.isNotEmpty ? rawInst.toLowerCase() : null;

    final start = rawStart.toDouble();
    final end = rawEnd.toDouble();
    final cents = rawCents is num ? rawCents.toDouble() : 0.0;
    final velocity = rawVelocity is num ? rawVelocity.toDouble() : 1.0;
    final confidence = rawConfidence is num ? rawConfidence.toDouble() : 1.0;

    if (!start.isFinite ||
        start < 0 ||
        !end.isFinite ||
        end < start ||
        rawMidi < 0 ||
        rawMidi > 127 ||
        !cents.isFinite ||
        cents < -100.0 ||
        cents > 100.0 ||
        !velocity.isFinite ||
        velocity < 0.0 ||
        velocity > 1.0 ||
        !confidence.isFinite ||
        confidence < 0.0 ||
        confidence > 1.0) {
      throw FormatException('MelodyNote values out of range: $json');
    }

    return MelodyNote._(
      start: start,
      end: end,
      midi: rawMidi,
      cents: cents,
      velocity: velocity,
      confidence: confidence,
      instrument: inst,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is MelodyNote &&
      start == other.start &&
      end == other.end &&
      midi == other.midi &&
      cents == other.cents &&
      velocity == other.velocity &&
      confidence == other.confidence &&
      instrument == other.instrument;

  @override
  int get hashCode => Object.hash(start, end, midi, cents, velocity, confidence, instrument);

  @override
  String toString() =>
      'MelodyNote($start..$end, midi: $midi, cents: $cents, vel: $velocity, conf: $confidence${instrument == null ? '' : ', inst: $instrument'})';
}

/// One detected melody section (`solo` or `rhythm`) spanning `[start, end)` in seconds.
final class MelodySection {
  factory MelodySection({
    required double start,
    required double end,
    required MelodySectionKind kind,
    String? instrument,
  }) {
    if (!start.isFinite || start < 0) {
      throw ArgumentError.value(start, 'start', 'must be finite and >= 0');
    }
    if (!end.isFinite || end < start) {
      throw ArgumentError.value(end, 'end', 'must be finite and >= start');
    }
    return MelodySection._(start: start, end: end, kind: kind, instrument: instrument);
  }

  const MelodySection._({
    required this.start,
    required this.end,
    required this.kind,
    this.instrument,
  });

  final double start;
  final double end;
  final MelodySectionKind kind;
  final String? instrument;

  double get duration => end - start;
  bool get isSolo => kind == MelodySectionKind.solo;

  /// Returns `true` when [timeSeconds] falls inside `[start, end)`.
  bool containsTime(double timeSeconds) => timeSeconds >= start && timeSeconds < end;

  Map<String, Object?> toJson() => {
    'start': start,
    'end': end,
    'kind': kind.name,
    if (instrument != null) 'instrument': instrument,
  };

  factory MelodySection.fromJson(Map<String, Object?> json) {
    final rawStart = json['start'];
    final rawEnd = json['end'];
    final rawKind = json['kind'];
    final rawInst = json['instrument'];
    if (rawStart is! num || rawEnd is! num || rawKind is! String) {
      throw FormatException('Invalid MelodySection JSON: $json');
    }
    final start = rawStart.toDouble();
    final end = rawEnd.toDouble();
    if (!start.isFinite || start < 0 || !end.isFinite || end < start) {
      throw FormatException('Invalid MelodySection range: $json');
    }
    final kind = MelodySectionKind.parse(rawKind);
    final inst = rawInst is String && rawInst.isNotEmpty ? rawInst.toLowerCase() : null;
    return MelodySection._(start: start, end: end, kind: kind, instrument: inst);
  }

  @override
  bool operator ==(Object other) =>
      other is MelodySection &&
      start == other.start &&
      end == other.end &&
      kind == other.kind &&
      instrument == other.instrument;

  @override
  int get hashCode => Object.hash(start, end, kind, instrument);

  @override
  String toString() => 'MelodySection($start..$end, ${kind.name}${instrument == null ? '' : ', $instrument'})';
}

/// Valid note-capture sensitivity / density levels accepted by the engine.
const noteCaptureLevels = {'standard', 'high', 'max'};

/// Detected melody / solo transcription attached to an [AnalysisResult].
final class Melody {
  factory Melody({
    List<MelodyNote> notes = const [],
    List<MelodySection> sections = const [],
    List<String> instruments = const [],
    int version = 0,
    String? capture,
  }) {
    if (notes.length > maxMelodyNotes) {
      throw RangeError.range(notes.length, 0, maxMelodyNotes, 'notes.length');
    }
    if (sections.length > maxMelodySections) {
      throw RangeError.range(sections.length, 0, maxMelodySections, 'sections.length');
    }
    final normalizedCapture = capture != null && noteCaptureLevels.contains(capture.toLowerCase())
        ? capture.toLowerCase()
        : null;
    return Melody._(
      notes: List<MelodyNote>.unmodifiable(notes),
      sections: List<MelodySection>.unmodifiable(sections),
      instruments: List<String>.unmodifiable(instruments),
      version: version,
      capture: normalizedCapture,
    );
  }

  const Melody._({
    required this.notes,
    required this.sections,
    this.instruments = const [],
    this.version = 0,
    this.capture,
  });

  /// Empty melody with no notes or sections.
  static const empty = Melody._(notes: [], sections: []);

  final List<MelodyNote> notes;
  final List<MelodySection> sections;

  /// Solo instruments detected in [notes], ordered by note count (e.g. `['guitar', 'violin']`).
  final List<String> instruments;

  /// Classifier schema version (`0` = legacy, `2` = pitch-segmented multi-instrument classifier).
  final int version;

  /// Note-capture density level used (`'standard'`, `'high'`, `'max'`, or `null` for legacy data).
  final String? capture;

  bool get isEmpty => notes.isEmpty && sections.isEmpty;
  bool get isNotEmpty => !isEmpty;

  /// All sections classified as [MelodySectionKind.solo].
  List<MelodySection> get soloSections => [
    for (final s in sections)
      if (s.isSolo) s,
  ];

  /// Whether at least one [MelodySectionKind.solo] section was detected.
  bool get hasSolo => sections.any((s) => s.isSolo);

  /// Notes whose start time falls within `[section.start, section.end)`.
  List<MelodyNote> notesIn(MelodySection section) => [
    for (final n in notes)
      if (section.containsTime(n.start)) n,
  ];

  /// Notes matching [instrument] (`null` or `'all'` returns all notes; untagged notes match `'guitar'`).
  List<MelodyNote> notesForInstrument(String? instrument) {
    if (instrument == null || instrument == 'all') return notes;
    return [
      for (final n in notes)
        if (n.instrument == instrument || (n.instrument == null && instrument == 'guitar')) n,
    ];
  }

  Map<String, Object?> toJson() => {
    'notes': [for (final n in notes) n.toJson()],
    'sections': [for (final s in sections) s.toJson()],
    if (instruments.isNotEmpty) 'instruments': instruments,
    if (version > 0) 'version': version,
    if (capture != null) 'capture': capture,
  };

  factory Melody.fromJson(Map<String, Object?> json) {
    final rawNotes = json['notes'];
    final rawSections = json['sections'];
    final rawInstruments = json['instruments'];
    if (rawNotes is! List) {
      throw FormatException('Expected list for melody.notes: $rawNotes');
    }
    if (rawSections is! List) {
      throw FormatException('Expected list for melody.sections: $rawSections');
    }
    if (rawNotes.length > maxMelodyNotes) {
      throw FormatException(
        'Too many melody notes: ${rawNotes.length} (max $maxMelodyNotes)',
      );
    }
    if (rawSections.length > maxMelodySections) {
      throw FormatException(
        'Too many melody sections: ${rawSections.length} (max $maxMelodySections)',
      );
    }

    final notes = <MelodyNote>[];
    for (final item in rawNotes) {
      if (item is! Map) {
        throw FormatException('Invalid MelodyNote entry: $item');
      }
      notes.add(MelodyNote.fromJson(Map<String, Object?>.from(item)));
    }

    final sections = <MelodySection>[];
    for (final item in rawSections) {
      if (item is! Map) {
        throw FormatException('Invalid MelodySection entry: $item');
      }
      sections.add(MelodySection.fromJson(Map<String, Object?>.from(item)));
    }

    final instruments = <String>[];
    if (rawInstruments is List) {
      for (final item in rawInstruments) {
        if (item is String && item.isNotEmpty && !instruments.contains(item.toLowerCase())) {
          instruments.add(item.toLowerCase());
        }
      }
    }

    final rawVer = json['version'];
    final ver = rawVer is int && rawVer >= 0 ? rawVer : 0;
    final rawCapture = json['capture'];
    final cap = rawCapture is String && noteCaptureLevels.contains(rawCapture.toLowerCase())
        ? rawCapture.toLowerCase()
        : null;

    return Melody._(
      notes: List<MelodyNote>.unmodifiable(notes),
      sections: List<MelodySection>.unmodifiable(sections),
      instruments: List<String>.unmodifiable(instruments),
      version: ver,
      capture: cap,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! Melody) return false;
    if (notes.length != other.notes.length ||
        sections.length != other.sections.length ||
        instruments.length != other.instruments.length ||
        version != other.version ||
        capture != other.capture) {
      return false;
    }
    for (var i = 0; i < notes.length; i++) {
      if (notes[i] != other.notes[i]) return false;
    }
    for (var i = 0; i < sections.length; i++) {
      if (sections[i] != other.sections[i]) return false;
    }
    for (var i = 0; i < instruments.length; i++) {
      if (instruments[i] != other.instruments[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(notes), Object.hashAll(sections), Object.hashAll(instruments), version, capture);

  @override
  String toString() =>
      'Melody(notes: ${notes.length}, sections: ${sections.length}${instruments.isEmpty ? '' : ', instruments: $instruments'})';
}
