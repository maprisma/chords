/// Guitar chord diagrams for standard tuning (E A D G B E):
/// built-in open voicings for all common beginner/open chords, plus E-shape
/// and A-shape movable barre fallbacks.
library;

import 'theory.dart';

/// Standard 6-string guitar tuning pitch classes, low E (string 0) to high E (string 5).
const standardTuning = [4, 9, 2, 7, 11, 4];

/// A barre spanning [fromString]..[toString] (0 = low E, 5 = high E) at [fret].
final class Barre {
  const Barre({
    required this.fret,
    required this.fromString,
    required this.toStringIndex,
    this.finger = 1,
  });

  final int fret;
  final int fromString;
  final int toStringIndex;
  final int finger;

  Map<String, Object?> toJson() => {
    'fret': fret,
    'from_string': fromString,
    'to_string': toStringIndex,
    'finger': finger,
  };

  factory Barre.fromJson(Map<String, Object?> json) => Barre(
    fret: json['fret'] as int,
    fromString: json['from_string'] as int,
    toStringIndex: json['to_string'] as int,
    finger: json['finger'] as int? ?? 1,
  );

  @override
  bool operator ==(Object other) =>
      other is Barre &&
      fret == other.fret &&
      fromString == other.fromString &&
      toStringIndex == other.toStringIndex &&
      finger == other.finger;

  @override
  int get hashCode => Object.hash(fret, fromString, toStringIndex, finger);
}

/// A playable 6-string guitar chord voicing.
final class GuitarShape {
  GuitarShape({
    required List<int> frets,
    required List<int> fingers,
    required this.baseFret,
    this.barre,
    this.isOpen = false,
    this.bassOmitted = false,
  }) : assert(frets.length == 6, 'frets must have 6 entries'),
       assert(fingers.length == 6, 'fingers must have 6 entries'),
       frets = List<int>.unmodifiable(frets),
       fingers = List<int>.unmodifiable(fingers);

  /// 6 absolute fret numbers, low E to high E (`-1` = mute, `0` = open, `>0` = fret).
  final List<int> frets;

  /// 6 finger assignments (`0` = none/open/mute, `1..4` = index..pinky).
  final List<int> fingers;

  /// First fret shown at the top of the chord box (`1` for open-position shapes).
  final int baseFret;

  /// Optional barre indicator.
  final Barre? barre;

  /// Whether this is an open-position voicing from the open table.
  final bool isOpen;

  /// Whether this shape represents a slash chord whose requested bass note
  /// could not be placed in a playable voicing and was omitted.
  final bool bassOmitted;

  /// Distinct pitch classes (`0..11`) sounded by all unmuted strings in standard tuning.
  Set<int> get soundingPitchClasses {
    final pcs = <int>{};
    for (var s = 0; s < 6; s++) {
      final f = frets[s];
      if (f >= 0) {
        pcs.add((standardTuning[s] + f) % 12);
      }
    }
    return pcs;
  }

  /// Pitch class of the lowest sounding string, or `null` if all strings are muted.
  int? get bassPitchClass {
    for (var s = 0; s < 6; s++) {
      final f = frets[s];
      if (f >= 0) return (standardTuning[s] + f) % 12;
    }
    return null;
  }

  Map<String, Object?> toJson() => {
    'frets': frets,
    'fingers': fingers,
    'base_fret': baseFret,
    if (barre != null) 'barre': barre!.toJson(),
    'is_open': isOpen,
    if (bassOmitted) 'bass_omitted': true,
  };

  factory GuitarShape.fromJson(Map<String, Object?> json) => GuitarShape(
    frets: [for (final v in json['frets'] as List) (v as num).toInt()],
    fingers: [for (final v in json['fingers'] as List) (v as num).toInt()],
    baseFret: (json['base_fret'] as num).toInt(),
    barre: json['barre'] is Map
        ? Barre.fromJson(Map<String, Object?>.from(json['barre'] as Map))
        : null,
    isOpen: json['is_open'] as bool? ?? false,
    bassOmitted: json['bass_omitted'] as bool? ?? false,
  );

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! GuitarShape) return false;
    if (baseFret != other.baseFret ||
        barre != other.barre ||
        isOpen != other.isOpen ||
        bassOmitted != other.bassOmitted) {
      return false;
    }
    for (var i = 0; i < 6; i++) {
      if (frets[i] != other.frets[i] || fingers[i] != other.fingers[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    Object.hashAll(frets),
    Object.hashAll(fingers),
    baseFret,
    barre,
    isOpen,
    bassOmitted,
  );

  @override
  String toString() =>
      'GuitarShape(frets: $frets, fingers: $fingers, baseFret: $baseFret'
      '${barre != null ? ', barre: ${barre!.fret}' : ''}'
      '${bassOmitted ? ', bassOmitted: true' : ''})';
}

/// Canonical lookup key independent of enharmonic spelling (`C#` == `Db`).
String _voicingKey(Chord chord) {
  final exts = [...chord.extensions]..sort();
  final bassPart = chord.bass == null ? '' : '/${chord.bass!.pitchClass}';
  return '${chord.root.pitchClass}:${chord.quality.name}:${exts.join(",")}$bassPart';
}

/// Built-in guitar voicing table and E/A-shape barre generator.
abstract final class GuitarShapes {
  static final Map<String, (Chord, GuitarShape)> _openTable = _buildOpenTable();

  /// Every entry in the built-in open-position chord table.
  static Iterable<(Chord, GuitarShape)> get allOpenChords => _openTable.values;

  /// Returns a [GuitarShape] for [chord] in standard tuning.
  ///
  /// When [preferOpen] is `true` (default), returns a built-in open voicing if
  /// available, then falls back to the lowest-fret E-shape or A-shape movable
  /// barre voicing. Returns `null` only for unsupported exotic chords.
  static GuitarShape? shapeFor(Chord chord, {bool preferOpen = true}) {
    final key = _voicingKey(chord);
    if (preferOpen) {
      final open = _openTable[key];
      if (open != null) return open.$2;
    }

    // Slash chord fallback: try deriving an inversion on low E / A / D if not in open table.
    // If no playable inversion fits, return the plain chord shape flagged `bassOmitted: true`.
    if (chord.bass != null) {
      final slash = _slashFallback(chord, preferOpen: preferOpen);
      if (slash != null) return slash;
      final base = Chord(
        root: chord.root,
        quality: chord.quality,
        extensions: chord.extensions,
      );
      final plain = shapeFor(base, preferOpen: preferOpen);
      if (plain == null) return null;
      if (plain.bassPitchClass == chord.bass!.pitchClass) return plain;
      return GuitarShape(
        frets: plain.frets,
        fingers: plain.fingers,
        baseFret: plain.baseFret,
        barre: plain.barre,
        isOpen: plain.isOpen,
        bassOmitted: true,
      );
    }

    // E-shape / A-shape (and D-shape for dim7) movable voicings.
    final movable = _movableShape(chord);
    if (movable != null) return movable;

    // Fallback to open table if preferOpen was false and no barre template matched.
    final open = _openTable[key];
    if (open != null) return open.$2;

    return null;
  }

  /// Returns all distinct playable voicings for [chord] in ergonomic order
  /// (Open first when available, then movable barre shape).
  static List<({String label, GuitarShape shape})> voicingsFor(Chord chord) {
    final out = <({String label, GuitarShape shape})>[];
    final seen = <String>{};
    void add(String label, GuitarShape? s) {
      if (s == null) return;
      final sig = '${s.frets.join(",")}|${s.baseFret}';
      if (seen.add(sig)) out.add((label: label, shape: s));
    }

    final open = shapeFor(chord, preferOpen: true);
    final barre = shapeFor(chord, preferOpen: false);
    if (open != null) add(open.isOpen ? 'Open' : 'Fret ${open.baseFret}', open);
    if (barre != null) add(barre.isOpen ? 'Open' : 'Barre (${barre.baseFret}fr)', barre);
    return out;
  }

  static Map<String, (Chord, GuitarShape)> _buildOpenTable() {
    final map = <String, (Chord, GuitarShape)>{};
    void add(
      String symbol,
      List<int> frets,
      List<int> fingers, {
      int baseFret = 1,
      Barre? barre,
    }) {
      final chord = Chord.parse(symbol);
      map[_voicingKey(chord)] = (
        chord,
        GuitarShape(
          frets: frets,
          fingers: fingers,
          baseFret: baseFret,
          barre: barre,
          isOpen: true,
        ),
      );
    }

    // Open major triads
    add('C', [-1, 3, 2, 0, 1, 0], [0, 3, 2, 0, 1, 0]);
    add('G', [3, 2, 0, 0, 0, 3], [2, 1, 0, 0, 0, 3]);
    add('D', [-1, -1, 0, 2, 3, 2], [0, 0, 0, 1, 3, 2]);
    add('A', [-1, 0, 2, 2, 2, 0], [0, 0, 1, 2, 3, 0]);
    add('E', [0, 2, 2, 1, 0, 0], [0, 2, 3, 1, 0, 0]);

    // Open minor triads
    add('Am', [-1, 0, 2, 2, 1, 0], [0, 0, 2, 3, 1, 0]);
    add('Em', [0, 2, 2, 0, 0, 0], [0, 2, 3, 0, 0, 0]);
    add('Dm', [-1, -1, 0, 2, 3, 1], [0, 0, 0, 2, 3, 1]);

    // Open dominant 7ths
    add('C7', [-1, 3, 2, 3, 1, 0], [0, 3, 2, 4, 1, 0]);
    add('G7', [3, 2, 0, 0, 0, 1], [3, 2, 0, 0, 0, 1]);
    add('D7', [-1, -1, 0, 2, 1, 2], [0, 0, 0, 2, 1, 3]);
    add('A7', [-1, 0, 2, 0, 2, 0], [0, 0, 2, 0, 3, 0]);
    add('E7', [0, 2, 0, 1, 0, 0], [0, 2, 0, 1, 0, 0]);
    add('B7', [-1, 2, 1, 2, 0, 2], [0, 2, 1, 3, 0, 4]);

    // Open major 7ths
    add('Cmaj7', [-1, 3, 2, 0, 0, 0], [0, 3, 2, 0, 0, 0]);
    add('Gmaj7', [3, 2, 0, 0, 0, 2], [2, 1, 0, 0, 0, 3]);
    add('Dmaj7', [-1, -1, 0, 2, 2, 2], [0, 0, 0, 1, 1, 1],
        barre: const Barre(fret: 2, fromString: 3, toStringIndex: 5));
    add('Amaj7', [-1, 0, 2, 1, 2, 0], [0, 0, 2, 1, 3, 0]);
    add('Emaj7', [0, 2, 1, 1, 0, 0], [0, 3, 1, 2, 0, 0]);
    add('Fmaj7', [-1, -1, 3, 2, 1, 0], [0, 0, 3, 2, 1, 0]);

    // Open minor 7ths
    add('Am7', [-1, 0, 2, 0, 1, 0], [0, 0, 2, 0, 1, 0]);
    add('Em7', [0, 2, 0, 0, 0, 0], [0, 2, 0, 0, 0, 0]);
    add('Dm7', [-1, -1, 0, 2, 1, 1], [0, 0, 0, 2, 1, 1],
        barre: const Barre(fret: 1, fromString: 4, toStringIndex: 5));

    // Open suspended chords
    add('Dsus2', [-1, -1, 0, 2, 3, 0], [0, 0, 0, 1, 3, 0]);
    add('Dsus4', [-1, -1, 0, 2, 3, 3], [0, 0, 0, 1, 3, 4]);
    add('Asus2', [-1, 0, 2, 2, 0, 0], [0, 0, 2, 3, 0, 0]);
    add('Asus4', [-1, 0, 2, 2, 3, 0], [0, 0, 1, 2, 3, 0]);
    add('Esus4', [0, 2, 2, 2, 0, 0], [0, 2, 3, 4, 0, 0]);
    add('Gsus4', [3, 3, 0, 0, 1, 3], [2, 3, 0, 0, 1, 4]);
    add('Csus4', [-1, 3, 3, 0, 1, 1], [0, 3, 4, 0, 1, 1],
        barre: const Barre(fret: 1, fromString: 4, toStringIndex: 5));
    add('Csus2', [-1, 3, 0, 0, 1, 3], [0, 3, 0, 0, 1, 4]);

    // Open 7sus4
    add('A7sus4', [-1, 0, 2, 0, 3, 0], [0, 0, 2, 0, 3, 0]);
    add('D7sus4', [-1, -1, 0, 2, 1, 3], [0, 0, 0, 2, 1, 4]);
    add('E7sus4', [0, 2, 0, 2, 0, 0], [0, 2, 0, 3, 0, 0]);
    add('G7sus4', [3, 3, 0, 0, 1, 1], [3, 4, 0, 0, 1, 1],
        barre: const Barre(fret: 1, fromString: 4, toStringIndex: 5));

    // Open add9 & 9ths
    add('Cadd9', [-1, 3, 2, 0, 3, 0], [0, 2, 1, 0, 3, 0]);
    add('Gadd9', [3, 2, 0, 2, 0, 3], [2, 1, 0, 3, 0, 4]);
    add('Aadd9', [-1, 0, 2, 4, 2, 0], [0, 0, 1, 4, 2, 0]);
    add('Eadd9', [0, 2, 4, 1, 0, 0], [0, 2, 4, 1, 0, 0]);
    add('E9', [0, 2, 0, 1, 0, 2], [0, 2, 0, 1, 0, 3]);
    add('A9', [-1, 0, 2, 4, 2, 3], [0, 0, 1, 4, 2, 3]);

    // Open 6ths
    add('G6', [3, 2, 0, 0, 0, 0], [2, 1, 0, 0, 0, 0]);
    add('D6', [-1, -1, 0, 2, 0, 2], [0, 0, 0, 1, 0, 2]);
    add('A6', [-1, 0, 2, 2, 2, 2], [0, 0, 1, 1, 1, 1],
        barre: const Barre(fret: 2, fromString: 2, toStringIndex: 5));
    add('E6', [0, 2, 2, 1, 2, 0], [0, 2, 3, 1, 4, 0]);
    add('Em6', [0, 2, 2, 0, 2, 0], [0, 1, 2, 0, 3, 0]);
    add('Am6', [-1, 0, 2, 2, 1, 2], [0, 0, 2, 3, 1, 4]);
    add('Dm6', [-1, -1, 0, 2, 0, 1], [0, 0, 0, 2, 0, 1]);

    // Open power, dim, dim7, aug
    add('E5', [0, 2, 2, -1, -1, -1], [0, 1, 2, 0, 0, 0]);
    add('A5', [-1, 0, 2, 2, -1, -1], [0, 0, 1, 2, 0, 0]);
    add('D5', [-1, -1, 0, 2, 3, -1], [0, 0, 0, 1, 3, 0]);
    add('G5', [3, -1, 0, 0, 3, 3], [1, 0, 0, 0, 3, 4]);
    add('Ddim', [-1, -1, 0, 1, 3, 1], [0, 0, 0, 1, 4, 2]);
    add('Ddim7', [-1, -1, 0, 1, 0, 1], [0, 0, 0, 1, 0, 2]);
    add('Caug', [-1, 3, 2, 1, 1, 0], [0, 4, 3, 1, 2, 0]);
    add('Eaug', [0, 3, 2, 1, 1, 0], [0, 4, 3, 1, 2, 0]);
    add('Gaug', [3, 2, 1, 0, 0, 3], [3, 2, 1, 0, 0, 4]);
    add('Daug', [-1, -1, 0, 3, 3, 2], [0, 0, 0, 2, 3, 1]);
    add('Aaug', [-1, 0, 3, 2, 2, 1], [0, 0, 4, 2, 3, 1]);

    // Common open slash chords
    add('G/B', [-1, 2, 0, 0, 0, 3], [0, 1, 0, 0, 0, 3]);
    add('G/F#', [2, 2, 0, 0, 0, 3], [1, 2, 0, 0, 0, 3]);
    add('G/D', [-1, -1, 0, 0, 0, 3], [0, 0, 0, 0, 0, 3]);
    add('C/G', [3, 3, 2, 0, 1, 0], [3, 4, 2, 0, 1, 0]);
    add('C/E', [0, 3, 2, 0, 1, 0], [0, 3, 2, 0, 1, 0]);
    add('C/B', [-1, 2, 2, 0, 1, 0], [0, 2, 3, 0, 1, 0]);
    add('D/F#', [2, 0, 0, 2, 3, 2], [1, 0, 0, 2, 4, 3]);
    add('D/A', [-1, 0, 0, 2, 3, 2], [0, 0, 0, 1, 3, 2]);
    add('Am/G', [3, 0, 2, 2, 1, 0], [3, 0, 2, 4, 1, 0]);
    add('Am/E', [0, 0, 2, 2, 1, 0], [0, 0, 2, 3, 1, 0]);
    add('Em/D', [-1, -1, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0]);
    add('Em/B', [-1, 2, 2, 0, 0, 0], [0, 2, 3, 0, 0, 0]);
    add('Em/G', [3, 2, 2, 0, 0, 0], [3, 1, 2, 0, 0, 0]);
    add('F/C', [-1, 3, 3, 2, 1, 1], [0, 3, 4, 2, 1, 1],
        barre: const Barre(fret: 1, fromString: 4, toStringIndex: 5));

    return map;
  }

  /// Generates an E-shape or A-shape (or D-shape for dim7) movable voicing.
  static GuitarShape? _movableShape(Chord chord) {
    final pc = chord.root.pitchClass;
    var fE = (pc - 4) % 12;
    if (fE <= 0) fE += 12;
    var fA = (pc - 9) % 12;
    if (fA <= 0) fA += 12;

    final exts = Set<String>.of(chord.extensions);
    final q = chord.quality;

    // Normalize 7sus4 / 7sus2
    final is7sus4 =
        (q == ChordQuality.suspended4 && exts.length == 1 && exts.contains('7')) ||
        (q == ChordQuality.major && exts.length == 2 && exts.contains('7') && exts.contains('sus4'));

    if (is7sus4) {
      return fE <= fA ? _eBarre(fE, [0, 2, 0, 2, 0, 0], [1, 3, 1, 4, 1, 1]) : _aBarre(fA, [-1, 0, 2, 0, 3, 0], [0, 1, 3, 1, 4, 1]);
    }

    // Half-diminished: m7b5
    if (q == ChordQuality.minor && exts.length == 2 && exts.contains('7') && exts.contains('b5')) {
      return _shapeAt(
        [-1, fA, fA + 1, fA, fA + 1, -1],
        [0, 1, 3, 2, 4, 0],
        barre: null,
      );
    }

    // Altered dominant 7ths: 7b5 and 7#5
    if (q == ChordQuality.major && exts.length == 2 && exts.contains('7')) {
      if (exts.contains('b5')) {
        if (fA <= fE) {
          return _shapeAt([-1, fA, fA + 1, fA, fA + 2, -1], [0, 1, 3, 2, 4, 0]);
        }
        return _shapeAt(
          [fE, -1, fE, fE + 1, fE - 1, -1],
          fE == 1 ? [1, 0, 2, 3, 0, 0] : [2, 0, 3, 4, 1, 0],
        );
      }
      if (exts.contains('#5')) {
        return _shapeAt([fE, -1, fE, fE + 1, fE + 1, -1], [1, 0, 2, 3, 4, 0]);
      }
    }

    // Pure triads & power
    if (exts.isEmpty) {
      return switch (q) {
        ChordQuality.major =>
          fE <= fA
              ? _eBarre(fE, [0, 2, 2, 1, 0, 0], [1, 3, 4, 2, 1, 1])
              : _aBarre(fA, [-1, 0, 2, 2, 2, 0], [0, 1, 3, 3, 3, 1]),
        ChordQuality.minor =>
          fE <= fA
              ? _eBarre(fE, [0, 2, 2, 0, 0, 0], [1, 3, 4, 1, 1, 1])
              : _aBarre(fA, [-1, 0, 2, 2, 1, 0], [0, 1, 3, 4, 2, 1]),
        ChordQuality.suspended4 =>
          fE <= fA
              ? _eBarre(fE, [0, 2, 2, 2, 0, 0], [1, 2, 3, 4, 1, 1])
              : _aBarre(fA, [-1, 0, 2, 2, 3, 0], [0, 1, 2, 3, 4, 1]),
        ChordQuality.suspended2 => _aBarre(fA, [-1, 0, 2, 2, 0, 0], [0, 1, 3, 4, 1, 1]),
        ChordQuality.diminished =>
          fA <= fE
              ? _shapeAt([-1, fA, fA + 1, fA + 2, fA + 1, -1], [0, 1, 2, 4, 3, 0])
              : _shapeAt([fE, fE + 1, fE + 2, fE, -1, -1], [1, 2, 4, 1, 0, 0]),
        ChordQuality.augmented =>
          fE <= fA
              ? _shapeAt([fE, fE + 3, fE + 2, fE + 1, fE + 1, -1], [1, 4, 3, 2, 2, 0])
              : _shapeAt([-1, fA, fA + 3, fA + 2, fA + 2, -1], [0, 1, 4, 2, 3, 0]),
        ChordQuality.power =>
          fE <= fA
              ? _shapeAt([fE, fE + 2, fE + 2, -1, -1, -1], [1, 3, 4, 0, 0, 0])
              : _shapeAt([-1, fA, fA + 2, fA + 2, -1, -1], [0, 1, 3, 4, 0, 0]),
      };
    }

    // Single extensions
    if (exts.length == 1) {
      final ext = exts.first;
      if (ext == '7') {
        if (q == ChordQuality.major) {
          return fE <= fA
              ? _eBarre(fE, [0, 2, 0, 1, 0, 0], [1, 3, 1, 2, 1, 1])
              : _aBarre(fA, [-1, 0, 2, 0, 2, 0], [0, 1, 3, 1, 4, 1]);
        }
        if (q == ChordQuality.minor) {
          return fE <= fA
              ? _eBarre(fE, [0, 2, 0, 0, 0, 0], [1, 3, 1, 1, 1, 1])
              : _aBarre(fA, [-1, 0, 2, 0, 1, 0], [0, 1, 3, 1, 2, 1]);
        }
        if (q == ChordQuality.diminished) {
          var fD = (pc - 2) % 12;
          if (fD < 0) fD += 12;
          return _shapeAt([-1, -1, fD, fD + 1, fD, fD + 1], [0, 0, 1, 3, 2, 4]);
        }
      }

      if (ext == 'maj7') {
        if (q == ChordQuality.major) {
          return fA <= 7
              ? _aBarre(fA, [-1, 0, 2, 1, 2, 0], [0, 1, 3, 2, 4, 1])
              : _shapeAt(
                  [fE, fE + 2, fE + 1, fE + 1, fE, -1],
                  [1, 4, 2, 3, 1, 0],
                  barre: Barre(fret: fE, fromString: 0, toStringIndex: 4),
                );
        }
        if (q == ChordQuality.minor) {
          return _aBarre(fA, [-1, 0, 2, 1, 1, 0], [0, 1, 4, 2, 3, 1]);
        }
      }

      if (ext == '6') {
        if (q == ChordQuality.major) {
          return _eBarre(fE, [0, 2, 2, 1, 2, 0], [1, 2, 3, 1, 4, 1]);
        }
        if (q == ChordQuality.minor) {
          return _eBarre(fE, [0, 2, 2, 0, 2, 0], [1, 2, 3, 1, 4, 1]);
        }
      }

      if (ext == '9') {
        if (q == ChordQuality.major) {
          return _shapeAt(
            [-1, fA, fA - 1, fA, fA, fA],
            [0, 2, 1, 3, 3, 3],
            barre: Barre(fret: fA, fromString: 3, toStringIndex: 5, finger: 3),
          );
        }
        if (q == ChordQuality.minor) {
          final f = fA >= 2 ? fA : fA + 12;
          return _shapeAt(
            [-1, f, f - 2, f, f, f],
            [0, 2, 1, 3, 3, 3],
            barre: Barre(fret: f, fromString: 3, toStringIndex: 5, finger: 3),
          );
        }
      }

      if (ext == 'add9') {
        if (q == ChordQuality.major) {
          return fE <= fA
              ? _eBarre(fE, [0, 2, 4, 1, 0, 0], [1, 3, 4, 2, 1, 1])
              : _aBarre(fA, [-1, 0, 2, 4, 2, 0], [0, 1, 2, 4, 3, 1]);
        }
      }
    }

    // Fallback for complex extensions (11, 13, altered 7ths): reduce to playable base voicing.
    final reduced = chord.reduce();
    if (reduced != chord) {
      return shapeFor(reduced, preferOpen: false);
    }
    return null;
  }

  static GuitarShape? _slashFallback(Chord chord, {required bool preferOpen}) {
    final base = Chord(
      root: chord.root,
      quality: chord.quality,
      extensions: chord.extensions,
    );
    final wantBass = chord.bass!.pitchClass;

    final baseShapes = <GuitarShape>[];
    final primary = shapeFor(base, preferOpen: preferOpen);
    if (primary != null) baseShapes.add(primary);
    if (preferOpen) {
      final movable = _movableShape(base);
      if (movable != null && !baseShapes.contains(movable)) {
        baseShapes.add(movable);
      }
    }

    GuitarShape? best;
    (int, int, int, int)? bestRank;

    for (final baseShape in baseShapes) {
      if (baseShape.bassPitchClass == wantBass) return baseShape;

      for (final s in const [0, 1, 2]) {
        final rawF = (wantBass - standardTuning[s]) % 12;
        final fretOptions = [
          rawF,
          if (rawF > 0 && rawF + 12 <= 15) rawF + 12,
        ];
        for (final f in fretOptions) {
          final candidateFrets = List<int>.of(baseShape.frets);
          for (var k = 0; k < s; k++) {
            candidateFrets[k] = -1;
          }
          candidateFrets[s] = f;

          final nextPos = candidateFrets.where((x) => x > 0).toList();
          final nextMin = nextPos.isEmpty ? 0 : nextPos.reduce((a, b) => a < b ? a : b);
          final nextMax = nextPos.isEmpty ? 0 : nextPos.reduce((a, b) => a > b ? a : b);
          final span = nextPos.isEmpty ? 0 : nextMax - nextMin;
          // Enforce a playable max 4-fret span (maxFret - minFret <= 3).
          if (span > 3) continue;

          final sounding = <int>{};
          int? actualBass;
          for (var i = 0; i < 6; i++) {
            if (candidateFrets[i] >= 0) {
              final pc = (standardTuning[i] + candidateFrets[i]) % 12;
              sounding.add(pc);
              actualBass ??= pc;
            }
          }
          if (actualBass != wantBass) continue;
          if (!sounding.containsAll(chord.essentialPitchClasses)) continue;
          if (sounding.difference(chord.pitchClasses).isNotEmpty) continue;

          // Compute valid fingers (every fretted string in 1..4) and optional barre.
          final fingered = _fingersForSlash(baseShape, candidateFrets, bassString: s);
          if (fingered == null) continue;
          final (candidateFingers, candidateBarre) = fingered;

          final candidate = _shapeAt(
            candidateFrets,
            candidateFingers,
            barre: candidateBarre,
          );
          final unchangedOrOpen = (f == 0 || f == baseShape.frets[s]) ? 0 : 1;
          final rank = (unchangedOrOpen, span, nextMax, s);
          if (bestRank == null || _compareRank4(rank, bestRank) < 0) {
            bestRank = rank;
            best = candidate;
          }
        }
      }
      if (best != null) return best;
    }

    return null;
  }

  static int _compareRank4((int, int, int, int) a, (int, int, int, int) b) {
    if (a.$1 != b.$1) return a.$1.compareTo(b.$1);
    if (a.$2 != b.$2) return a.$2.compareTo(b.$2);
    if (a.$3 != b.$3) return a.$3.compareTo(b.$3);
    return a.$4.compareTo(b.$4);
  }

  static (List<int>, Barre?)? _fingersForSlash(
    GuitarShape baseShape,
    List<int> frets, {
    required int bassString,
  }) {
    final f = frets[bassString];
    // Reuse base fingering when only muting lower strings or adding an open bass string.
    if (f == 0 || f == baseShape.frets[bassString]) {
      final fingers = List<int>.of(baseShape.fingers);
      for (var k = 0; k < bassString; k++) {
        fingers[k] = 0;
      }
      if (f == 0) fingers[bassString] = 0;
      var valid = true;
      for (var i = 0; i < 6; i++) {
        if (frets[i] > 0 && (fingers[i] < 1 || fingers[i] > 4)) {
          valid = false;
          break;
        }
        if (frets[i] <= 0 && fingers[i] != 0) {
          fingers[i] = 0;
        }
      }
      if (valid) {
        Barre? barre = baseShape.barre;
        if (barre != null) {
          var from = barre.fromString < bassString ? bassString : barre.fromString;
          while (from <= barre.toStringIndex && frets[from] != barre.fret) {
            from++;
          }
          var to = barre.toStringIndex;
          while (to >= from && frets[to] != barre.fret) {
            to--;
          }
          var blocked = false;
          for (var k = from; k <= to; k++) {
            if (frets[k] >= 0 && frets[k] < barre.fret) {
              blocked = true;
              break;
            }
          }
          if (!blocked && to > from) {
            barre = Barre(
              fret: barre.fret,
              fromString: from,
              toStringIndex: to,
              finger: barre.finger,
            );
          } else {
            barre = null;
          }
        }
        return (fingers, barre);
      }
    }

    return _assignFingers(frets);
  }

  /// Assigns playable fingers (`1..4`) and an optional [Barre] for [frets], or
  /// returns `null` if the frets cannot be fingered with 4 fingers.
  static (List<int>, Barre?)? _assignFingers(List<int> frets) {
    final fretted = <(int string, int fret)>[];
    for (var s = 0; s < 6; s++) {
      if (frets[s] > 0) fretted.add((s, frets[s]));
    }
    final fingers = List<int>.filled(6, 0);
    if (fretted.isEmpty) return (fingers, null);

    if (fretted.length <= 4) {
      fretted.sort((a, b) => a.$2 != b.$2 ? a.$2.compareTo(b.$2) : a.$1.compareTo(b.$1));
      for (var i = 0; i < fretted.length; i++) {
        fingers[fretted[i].$1] = i + 1;
      }
      return (fingers, null);
    }

    // More than 4 fretted strings: require a valid index-finger barre at minFret.
    final minFret = fretted.map((e) => e.$2).reduce((a, b) => a < b ? a : b);
    final atMin = [for (final e in fretted) if (e.$2 == minFret) e.$1];
    final aboveMin = [for (final e in fretted) if (e.$2 > minFret) e];
    if (atMin.length < 2 || aboveMin.length > 3) return null;

    final firstMin = atMin.first;
    final lastMin = atMin.last;
    for (var s = firstMin; s <= lastMin; s++) {
      // An open string inside the barre span blocks barring across it.
      if (frets[s] == 0) return null;
    }

    for (final s in atMin) {
      fingers[s] = 1;
    }
    aboveMin.sort((a, b) => a.$2 != b.$2 ? a.$2.compareTo(b.$2) : a.$1.compareTo(b.$1));
    for (var i = 0; i < aboveMin.length; i++) {
      fingers[aboveMin[i].$1] = i + 2;
    }
    return (fingers, Barre(fret: minFret, fromString: firstMin, toStringIndex: lastMin));
  }

  static GuitarShape _eBarre(int fret, List<int> relFrets, List<int> fingers) {
    final frets = [for (final r in relFrets) r < 0 ? -1 : fret + r];
    return _shapeAt(
      frets,
      fingers,
      barre: Barre(fret: fret, fromString: 0, toStringIndex: 5),
    );
  }

  static GuitarShape _aBarre(int fret, List<int> relFrets, List<int> fingers) {
    final frets = [for (final r in relFrets) r < 0 ? -1 : fret + r];
    return _shapeAt(
      frets,
      fingers,
      barre: Barre(fret: fret, fromString: 1, toStringIndex: 5),
    );
  }

  static GuitarShape _shapeAt(
    List<int> frets,
    List<int> fingers, {
    Barre? barre,
  }) {
    final fretted = frets.where((f) => f > 0).toList();
    final minFret = fretted.isEmpty ? 1 : fretted.reduce((a, b) => a < b ? a : b);
    final maxFret = fretted.isEmpty ? 1 : fretted.reduce((a, b) => a > b ? a : b);
    final baseFret = maxFret <= 4 ? 1 : minFret;
    return GuitarShape(
      frets: frets,
      fingers: fingers,
      baseFret: baseFret,
      barre: barre,
    );
  }
}
