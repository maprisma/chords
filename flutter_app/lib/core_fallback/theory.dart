// Stand-in for packages/maprisma_chords_core (plan §2) until that package lands: notes and
// chords. Names follow the plan (Chord.parse, transpose, Note arithmetic); see core_bridge.dart.

/// Pitch classes 0 = C … 11 = B, spelled with sharps or flats.
abstract final class Note {
  static const sharps = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];
  static const flats = ['C', 'Db', 'D', 'Eb', 'E', 'F', 'Gb', 'G', 'Ab', 'A', 'Bb', 'B'];

  /// Keys whose music is written with flats (major roots, and minor roots via their relative).
  static const flatKeys = {5, 10, 3, 8, 1, 6}; // F Bb Eb Ab Db Gb

  /// "C", "F#", "Bb", "H" (German B), "Es" style is not accepted. Null when [text] isn't a note.
  static int? parse(String text) {
    final m = RegExp(r'^([A-Ha-h])([#b♯♭]?)$').firstMatch(text.trim());
    if (m == null) return null;
    final letter = m[1]!.toUpperCase();
    var pc = switch (letter) {
      'C' => 0,
      'D' => 2,
      'E' => 4,
      'F' => 5,
      'G' => 7,
      'A' => 9,
      'B' => 11,
      _ => 11, // H
    };
    final acc = m[2]!;
    if (acc == '#' || acc == '♯') pc++;
    if (acc == 'b' || acc == '♭') pc--;
    return pc % 12;
  }

  static int add(int pc, int semitones) => ((pc + semitones) % 12 + 12) % 12;

  static String name(int pc, {bool flats = false}) => (flats ? Note.flats : sharps)[pc % 12];

  /// Whether a key with [root] ([minor]) is spelled with flats.
  static bool keyUsesFlats(int root, {bool minor = false}) => flatKeys.contains(minor ? add(root, 3) : root);
}

/// One chord symbol: root, the suffix as written ("m7", "sus4", "maj7"), an optional bass.
class Chord {
  const Chord(this.root, this.suffix, {this.bass, this.flats = false});

  final int root;
  final String suffix;
  final int? bass;

  /// Spelled with flats (Bb) instead of sharps (A#).
  final bool flats;

  static final _pattern = RegExp(r'^([A-H])([#b♯♭]?)([^/\s]*)(?:/([A-H][#b♯♭]?))?$');

  /// "F#m7/C#", "Bb", "Gsus4", "Hm" (German). Null when [text] is no chord.
  static Chord? tryParse(String text) {
    final t = text.trim();
    if (t.isEmpty || t.length > 16) return null;
    final m = _pattern.firstMatch(t);
    if (m == null) return null;
    final root = Note.parse('${m[1]}${m[2]}');
    if (root == null) return null;
    final suffix = _normalSuffix(m[3]!);
    if (suffix == null) return null;
    int? bass;
    if (m[4] != null) {
      bass = Note.parse(m[4]!);
      if (bass == null) return null;
    }
    final flat = m[2] == 'b' || m[2] == '♭' || (m[4]?.endsWith('b') ?? false);
    return Chord(root, suffix, bass: bass, flats: flat);
  }

  factory Chord.parse(String text) => tryParse(text) ?? (throw FormatException('not a chord', text));

  /// Suffixes as people write them, to one spelling; null for unknown words ("Intro").
  static String? _normalSuffix(String raw) {
    var s = raw.replaceAll('♯', '#').replaceAll('♭', 'b');
    s = s.replaceAll('Δ', 'maj').replaceAll('M7', 'maj7').replaceAll('ø', 'm7b5').replaceAll('°', 'dim');
    if (s.startsWith('min') && !s.startsWith('mi(')) s = 'm${s.substring(3)}';
    if (s.startsWith('mi') && !s.startsWith('mi(') && !s.startsWith('min')) s = 'm${s.substring(2)}';
    if (s == '-') s = 'm';
    if (s.startsWith('-')) s = 'm${s.substring(1)}';
    s = s.replaceAll('(', '').replaceAll(')', '');
    if (s == 'M') s = '';
    if (s == 'maj') s = '';
    return knownSuffixes.containsKey(s) ? s : null;
  }

  /// Every suffix the app knows, with its chord tones as semitones above the root.
  static const knownSuffixes = <String, List<int>>{
    '': [0, 4, 7],
    'm': [0, 3, 7],
    '5': [0, 7],
    '6': [0, 4, 7, 9],
    'm6': [0, 3, 7, 9],
    '7': [0, 4, 7, 10],
    'm7': [0, 3, 7, 10],
    'maj7': [0, 4, 7, 11],
    'mmaj7': [0, 3, 7, 11],
    'sus2': [0, 2, 7],
    'sus4': [0, 5, 7],
    'sus': [0, 5, 7],
    '7sus4': [0, 5, 7, 10],
    'dim': [0, 3, 6],
    'dim7': [0, 3, 6, 9],
    'm7b5': [0, 3, 6, 10],
    'aug': [0, 4, 8],
    '+': [0, 4, 8],
    'add9': [0, 4, 7, 2],
    'madd9': [0, 3, 7, 2],
    '9': [0, 4, 7, 10, 2],
    'm9': [0, 3, 7, 10, 2],
    'maj9': [0, 4, 7, 11, 2],
    '11': [0, 4, 7, 10, 2, 5],
    'm11': [0, 3, 7, 10, 2, 5],
    '13': [0, 4, 7, 10, 2, 9],
    '7#9': [0, 4, 7, 10, 3],
    '7b9': [0, 4, 7, 10, 1],
  };

  bool get isMinor => suffix.startsWith('m') && !suffix.startsWith('maj');

  /// The chord's tones as pitch classes (the bass included).
  Set<int> get tones => {for (final i in knownSuffixes[suffix]!) Note.add(root, i), ?bass};

  Chord transpose(int semitones, {bool? flats}) =>
      Chord(Note.add(root, semitones), suffix, bass: bass == null ? null : Note.add(bass!, semitones), flats: flats ?? this.flats);

  /// The same chord without the bass note.
  Chord withoutBass() => Chord(root, suffix, flats: flats);

  Chord withSuffix(String s) => Chord(root, s, bass: bass, flats: flats);

  @override
  String toString() => '${Note.name(root, flats: flats)}$suffix${bass == null ? '' : '/${Note.name(bass!, flats: flats)}'}';

  @override
  bool operator ==(Object other) => other is Chord && other.root == root && other.suffix == suffix && other.bass == bass;

  @override
  int get hashCode => Object.hash(root, suffix, bass);
}
