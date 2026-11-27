/// Music theory primitives for guitar chords: notes, keys, chord parsing,
/// spelling, transposition, reduction, and pitch-class computation.
library;

/// Display convention for note names.
enum NoteNaming {
  /// Standard English/international: C, D, E, F, G, A, B.
  standard,

  /// German: C, D, E, F, G, A, B (= Bb), H (= B natural).
  german,

  /// Fixed-do solfège: Do, Re, Mi, Fa, Sol, La, Si.
  solfege,
}

const _sharpNames = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];
const _flatNames = ['C', 'Db', 'D', 'Eb', 'E', 'F', 'Gb', 'G', 'Ab', 'A', 'Bb', 'B'];
const _solfegeSharp = ['Do', 'Do#', 'Re', 'Re#', 'Mi', 'Fa', 'Fa#', 'Sol', 'Sol#', 'La', 'La#', 'Si'];
const _solfegeFlat = ['Do', 'Reb', 'Re', 'Mib', 'Mi', 'Fa', 'Solb', 'Sol', 'Lab', 'La', 'Sib', 'Si'];
const _germanSharp = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'H'];
const _germanFlat = ['C', 'Db', 'D', 'Eb', 'E', 'F', 'Gb', 'G', 'Ab', 'A', 'B', 'H'];

const _naturalPitchClasses = {0, 2, 4, 5, 7, 9, 11};

const _letterPitchClass = <String, int>{
  'C': 0,
  'D': 2,
  'E': 4,
  'F': 5,
  'G': 7,
  'A': 9,
  'B': 11,
};

int _mod12(int n) {
  final r = n % 12;
  return r < 0 ? r + 12 : r;
}

/// A pitch class (`0` = C .. `11` = B) with sharp/flat spelling preference.
final class Note {
  factory Note(int pitchClass, {bool preferFlat = false}) {
    final pc = _mod12(pitchClass);
    return Note._(pc, _naturalPitchClasses.contains(pc) ? false : preferFlat);
  }

  const Note._(this.pitchClass, this.preferFlat);

  /// Parses a note name like `C`, `F#`, `Bb`, `F♯`, `B♭`, `Cb`, `E#`, or German `H`.
  ///
  /// `H` is always accepted as B natural; `B` is interpreted as Bb only when
  /// [naming] is [NoteNaming.german].
  factory Note.parse(String input, {NoteNaming naming = NoteNaming.standard}) {
    final parsed = tryParse(input, naming: naming);
    if (parsed == null) {
      throw FormatException('Invalid note: "$input"');
    }
    return parsed;
  }

  /// Parses a note name or returns `null` if invalid.
  ///
  /// `H` is always accepted as B natural; `B` is interpreted as Bb only when
  /// [naming] is [NoteNaming.german].
  static Note? tryParse(String input, {NoteNaming naming = NoteNaming.standard}) {
    final s = input.trim();
    if (s.isEmpty || s.length > 3) return null;
    final letter = s[0].toUpperCase();
    int? base;
    var defaultFlat = false;
    if (letter == 'H') {
      base = 11;
    } else if (letter == 'B' && naming == NoteNaming.german) {
      base = 10;
      defaultFlat = true;
    } else {
      base = _letterPitchClass[letter];
    }
    if (base == null) return null;
    if (s.length == 1) return Note(base, preferFlat: defaultFlat);

    var pc = base;
    var sawFlat = false;
    var sawSharp = false;
    for (var i = 1; i < s.length; i++) {
      final ch = s[i];
      if (ch == '#' || ch == '♯') {
        if (sawFlat) return null;
        pc++;
        sawSharp = true;
      } else if (ch == 'b' || ch == '♭') {
        if (sawSharp) return null;
        pc--;
        sawFlat = true;
      } else {
        return null;
      }
    }
    return Note(pc, preferFlat: sawFlat || (defaultFlat && !sawSharp));
  }

  /// Pitch class in `0..11` (`0` = C, `1` = C#/Db, ..., `11` = B).
  final int pitchClass;

  /// Whether accidentals spell with flats (`Db`, `Eb`, `Gb`, `Ab`, `Bb`)
  /// instead of sharps (`C#`, `D#`, `F#`, `G#`, `A#`). Always `false` for
  /// natural pitch classes.
  final bool preferFlat;

  /// Alias for [pitchClass].
  int get semitone => pitchClass;

  /// Canonical standard spelling (e.g. `F#`, `Bb`, `C`).
  String get name => spell();

  /// Spells this note according to [preferFlat] and [naming].
  String spell({bool? preferFlat, NoteNaming naming = NoteNaming.standard}) {
    final flat = preferFlat ?? this.preferFlat;
    return switch (naming) {
      NoteNaming.standard => flat ? _flatNames[pitchClass] : _sharpNames[pitchClass],
      NoteNaming.german => flat ? _germanFlat[pitchClass] : _germanSharp[pitchClass],
      NoteNaming.solfege => flat ? _solfegeFlat[pitchClass] : _solfegeSharp[pitchClass],
    };
  }

  /// Returns a new note shifted by [semitones] (positive or negative).
  Note transpose(int semitones, {bool? preferFlat}) {
    if (semitones == 0 && preferFlat == null) return this;
    return Note(pitchClass + semitones, preferFlat: preferFlat ?? this.preferFlat);
  }

  /// Ascending semitone distance in `0..11` from `this` to [other].
  int intervalTo(Note other) => _mod12(other.pitchClass - pitchClass);

  /// Whether `this` and [other] represent the same pitch class.
  bool isEnharmonic(Note other) => pitchClass == other.pitchClass;

  @override
  String toString() => name;

  @override
  bool operator ==(Object other) =>
      other is Note && pitchClass == other.pitchClass && preferFlat == other.preferFlat;

  @override
  int get hashCode => Object.hash(pitchClass, preferFlat);
}

/// Mode of a [MusicalKey].
enum KeyMode { major, minor }

/// Canonical flat preference for a tonic pitch class + mode (circle of fifths).
bool _canonicalKeyPrefersFlats(int pc, KeyMode mode) {
  if (mode == KeyMode.major) {
    // Major flat keys: Db(1), Eb(3), F(5), Ab(8), Bb(10)
    // Sharp/natural major keys: C(0), D(2), E(4), F#(6), G(7), A(9), B(11)
    return pc == 1 || pc == 3 || pc == 5 || pc == 8 || pc == 10;
  }
  // Minor flat keys: Cm(0), Dm(2), Ebm(3), Fm(5), Gm(7), Bbm(10)
  // Sharp/natural minor keys: C#m(1), Em(4), F#m(6), G#m(8), Am(9), Bm(11)
  return pc == 0 || pc == 2 || pc == 3 || pc == 5 || pc == 7 || pc == 10;
}

/// A musical key (root note + major/minor mode) used for key signatures and
/// sharp/flat spelling during transposition.
final class MusicalKey {
  const MusicalKey(this.root, [this.mode = KeyMode.major]);

  /// Creates the canonical key for [pitchClass] and [mode] minimizing accidentals.
  factory MusicalKey.canonical(int pitchClass, [KeyMode mode = KeyMode.major]) {
    final pc = _mod12(pitchClass);
    final flats = _canonicalKeyPrefersFlats(pc, mode);
    return MusicalKey(Note(pc, preferFlat: flats), mode);
  }

  /// Parses a key like `G`, `Em`, `F#m`, `Bb major`, `D minor`, `C# min`, `CM`.
  factory MusicalKey.parse(String input, {NoteNaming naming = NoteNaming.standard}) {
    final parsed = tryParse(input, naming: naming);
    if (parsed == null) {
      throw FormatException('Invalid musical key: "$input"');
    }
    return parsed;
  }

  /// Parses a key string or returns `null`.
  static MusicalKey? tryParse(String input, {NoteNaming naming = NoteNaming.standard}) {
    final s = input.trim();
    if (s.isEmpty) return null;
    final m = RegExp(
      r'^([A-Ha-h][#♯b♭]?)\s*(major|maj|minor|min|m)?$',
      caseSensitive: false,
    ).firstMatch(s);
    if (m == null) return null;
    final root = Note.tryParse(m[1]!, naming: naming);
    if (root == null) return null;
    final modeRaw = m[2];
    final mode = switch (modeRaw) {
      null || '' || 'M' => KeyMode.major,
      'm' => KeyMode.minor,
      _ => switch (modeRaw.toLowerCase()) {
        'major' || 'maj' => KeyMode.major,
        'minor' || 'min' => KeyMode.minor,
        _ => null,
      },
    };
    if (mode == null) return null;
    return MusicalKey(root, mode);
  }

  final Note root;
  final KeyMode mode;

  /// Whether accidentals in this key are conventionally spelled with flats.
  bool get prefersFlats {
    if (mode == KeyMode.major) {
      // Explicit Gb major prefers flats; F# major prefers sharps.
      if (root.pitchClass == 6) return root.preferFlat;
      return root.preferFlat || root.pitchClass == 5;
    }
    // Minor: explicit D#m/G#m prefer sharps, Ebm/Abm prefer flats.
    if (root.pitchClass == 3 || root.pitchClass == 8) return root.preferFlat;
    return root.preferFlat ||
        root.pitchClass == 0 ||
        root.pitchClass == 2 ||
        root.pitchClass == 5 ||
        root.pitchClass == 7;
  }

  /// Transposes the key by [semitones], choosing the canonical enharmonic
  /// spelling (circle of fifths).
  MusicalKey transpose(int semitones) {
    if (semitones == 0) return this;
    return MusicalKey.canonical(root.pitchClass + semitones, mode);
  }

  String spell({NoteNaming naming = NoteNaming.standard}) =>
      '${root.spell(naming: naming)}${mode == KeyMode.minor ? 'm' : ''}';

  Map<String, Object?> toJson() => {
    'root': root.name,
    'mode': mode.name,
  };

  factory MusicalKey.fromJson(Object? json) {
    if (json is String) return MusicalKey.parse(json);
    if (json is Map) {
      final rootStr = json['root'];
      final modeStr = json['mode'];
      if (rootStr is! String) {
        throw FormatException('Key JSON missing "root"');
      }
      final root = Note.parse(rootStr);
      final mode = switch (modeStr) {
        null || 'major' => KeyMode.major,
        'minor' => KeyMode.minor,
        _ => throw FormatException('Invalid key mode: $modeStr'),
      };
      return MusicalKey(root, mode);
    }
    throw FormatException('Invalid key JSON: $json');
  }

  @override
  String toString() => '${root.name}${mode == KeyMode.minor ? 'm' : ''}';

  @override
  bool operator ==(Object other) =>
      other is MusicalKey && root == other.root && mode == other.mode;

  @override
  int get hashCode => Object.hash(root, mode);
}

/// Core triad/base quality of a [Chord].
enum ChordQuality {
  major,
  minor,
  diminished,
  augmented,
  suspended2,
  suspended4,
  power,
}

/// Canonical chord representation: `root`, `quality`, `extensions`, optional `bass`.
final class Chord {
  Chord({
    required this.root,
    this.quality = ChordQuality.major,
    List<String> extensions = const [],
    this.bass,
  }) : extensions = List<String>.unmodifiable(extensions);

  /// Parses a chord symbol such as `C`, `Am`, `F#m7/C#`, `Cmaj7`, `G7sus4`,
  /// `Bbm7b5`, `Dadd9`, `E5`, `C6/9`, `C°7`, `D/F#`, `CmMaj7`, `C7-5`, `Hm`.
  factory Chord.parse(String input, {NoteNaming naming = NoteNaming.standard}) {
    final parsed = tryParse(input, naming: naming);
    if (parsed == null) {
      throw FormatException('Invalid chord: "$input"');
    }
    return parsed;
  }

  /// Parses a chord symbol or returns `null` if invalid.
  static Chord? tryParse(String input, {NoteNaming naming = NoteNaming.standard}) {
    final raw = input.trim();
    if (raw.isEmpty || raw.length > 24) return null;

    // Split optional slash bass only when the suffix after the LAST '/' is a valid Note.
    // This keeps `C6/9` intact while parsing `F#m7/C#` and `C6/9/G`.
    String body = raw;
    Note? bass;
    final slash = raw.lastIndexOf('/');
    if (slash > 0 && slash < raw.length - 1) {
      final candidate = raw.substring(slash + 1);
      final bassNote = Note.tryParse(candidate, naming: naming);
      if (bassNote != null) {
        bass = bassNote;
        body = raw.substring(0, slash);
      }
    }

    // Parse root note at start of body (must start with uppercase A-H to avoid
    // misparsing lowercase English words as chords).
    if (body.isEmpty) return null;
    final first = body[0];
    if (!_letterPitchClass.containsKey(first) && first != 'H') return null;

    var pos = 1;
    if (pos < body.length &&
        (body[pos] == '#' || body[pos] == '♯' || body[pos] == 'b' || body[pos] == '♭')) {
      pos++;
    }
    final root = Note.tryParse(body.substring(0, pos), naming: naming);
    if (root == null) return null;

    final rest = body.substring(pos);
    if (rest.isEmpty) {
      return Chord(root: root, bass: bass);
    }

    var quality = ChordQuality.major;
    final exts = <String>[];
    var i = 0;

    bool eat(String lit, {bool caseSensitive = true}) {
      if (i + lit.length > rest.length) return false;
      final slice = rest.substring(i, i + lit.length);
      final match = caseSensitive ? slice == lit : slice.toLowerCase() == lit.toLowerCase();
      if (match) i += lit.length;
      return match;
    }

    // 1. Leading quality tokens.
    if (eat('dim') || eat('°') || eat('o')) {
      quality = ChordQuality.diminished;
    } else if (eat('ø')) {
      quality = ChordQuality.minor;
      exts.addAll(const ['7', 'b5']);
      eat('7');
    } else if (eat('aug') || eat('+')) {
      quality = ChordQuality.augmented;
    } else if (eat('maj') || eat('Maj') || eat('MAJ') || eat('Δ')) {
      // `Cmaj` = major triad, `Cmaj7`/`Cmaj9`/`Cmaj11`/`Cmaj13` handled below.
      final numMatch = RegExp(r'^(7|9|11|13)').firstMatch(rest.substring(i));
      if (numMatch != null) {
        exts.add('maj${numMatch[1]}');
        i += numMatch[1]!.length;
      } else if (rest.substring(i - 1, i) == 'Δ') {
        exts.add('maj7');
      }
    } else if (rest.startsWith('M', i)) {
      i++;
      final numMatch = RegExp(r'^(7|9|11|13)').firstMatch(rest.substring(i));
      if (numMatch != null) {
        exts.add('maj${numMatch[1]}');
        i += numMatch[1]!.length;
      }
    } else if (eat('min') || eat('m') || eat('-')) {
      quality = ChordQuality.minor;
    } else if (eat('sus2')) {
      quality = ChordQuality.suspended2;
    } else if (eat('sus4')) {
      quality = ChordQuality.suspended4;
    } else if (eat('sus')) {
      quality = ChordQuality.suspended4;
    } else if (rest == '5') {
      quality = ChordQuality.power;
      i = 1;
    }

    // 2. Remaining extensions / alterations / trailing sus.
    while (i < rest.length) {
      final sub = rest.substring(i);
      // Optional parentheses around an extension like `(maj7)`, `(b5)`, `(add9)`
      if (sub.startsWith('(')) {
        final close = sub.indexOf(')');
        if (close <= 1) return null;
        final inner = sub.substring(1, close);
        final parsedInner = _parseExtensionToken(inner, quality, exts);
        if (parsedInner == null) return null;
        quality = parsedInner;
        i += close + 1;
        continue;
      }

      if (sub.startsWith('6/9')) {
        exts.add('6/9');
        i += 3;
        continue;
      }
      final majExt = RegExp(r'^(?:maj|Maj|MAJ|M|Δ)(7|9|11|13)').firstMatch(sub);
      if (majExt != null) {
        exts.add('maj${majExt[1]}');
        i += majExt[0]!.length;
        continue;
      }
      final addExt = RegExp(r'^add(2|4|6|9|11|13)').firstMatch(sub);
      if (addExt != null) {
        final deg = addExt[1]!;
        exts.add(deg == '2' ? 'add9' : (deg == '4' ? 'add11' : 'add$deg'));
        i += addExt[0]!.length;
        continue;
      }
      final susExt = RegExp(r'^sus(2|4)?').firstMatch(sub);
      if (susExt != null) {
        final which = susExt[1] ?? '4';
        if (quality == ChordQuality.major && exts.isEmpty) {
          quality = which == '2' ? ChordQuality.suspended2 : ChordQuality.suspended4;
        } else {
          exts.add('sus$which');
        }
        i += susExt[0]!.length;
        continue;
      }
      final altExt = RegExp(r'^([b♭\-+#♯])(5|9|11|13)').firstMatch(sub);
      if (altExt != null) {
        final acc = (altExt[1] == '#' || altExt[1] == '♯' || altExt[1] == '+') ? '#' : 'b';
        exts.add('$acc${altExt[2]}');
        i += altExt[0]!.length;
        continue;
      }
      final degExt = RegExp(r'^(13|11|9|7|6|2|4)').firstMatch(sub);
      if (degExt != null) {
        final d = degExt[1]!;
        if (d == '2') {
          exts.add('add9');
        } else if (d == '4') {
          exts.add('add11');
        } else {
          exts.add(d);
        }
        i += d.length;
        continue;
      }
      if (sub.startsWith('+')) {
        exts.add('#5');
        i++;
        continue;
      }
      return null;
    }

    // Deduplicate extensions preserving order.
    final uniqueExts = <String>[];
    for (final e in exts) {
      if (!uniqueExts.contains(e)) uniqueExts.add(e);
    }

    return Chord(root: root, quality: quality, extensions: uniqueExts, bass: bass);
  }

  static ChordQuality? _parseExtensionToken(
    String inner,
    ChordQuality quality,
    List<String> exts,
  ) {
    final majExt = RegExp(r'^(?:maj|Maj|MAJ|M|Δ)(7|9|11|13)$').firstMatch(inner);
    if (majExt != null) {
      exts.add('maj${majExt[1]}');
      return quality;
    }
    final addExt = RegExp(r'^add(2|4|6|9|11|13)$').firstMatch(inner);
    if (addExt != null) {
      final deg = addExt[1]!;
      exts.add(deg == '2' ? 'add9' : (deg == '4' ? 'add11' : 'add$deg'));
      return quality;
    }
    final altExt = RegExp(r'^([b♭\-+#♯])(5|9|11|13)$').firstMatch(inner);
    if (altExt != null) {
      final acc = (altExt[1] == '#' || altExt[1] == '♯' || altExt[1] == '+') ? '#' : 'b';
      exts.add('$acc${altExt[2]}');
      return quality;
    }
    final susExt = RegExp(r'^sus(2|4)?$').firstMatch(inner);
    if (susExt != null) {
      exts.add('sus${susExt[1] ?? '4'}');
      return quality;
    }
    return null;
  }

  final Note root;
  final ChordQuality quality;
  final List<String> extensions;
  final Note? bass;

  /// All pitch classes belonging to this chord (including slash [bass] if any).
  Set<int> get pitchClasses {
    final intervals = <int>{};
    switch (quality) {
      case ChordQuality.major:
        intervals.addAll(const [0, 4, 7]);
      case ChordQuality.minor:
        intervals.addAll(const [0, 3, 7]);
      case ChordQuality.diminished:
        intervals.addAll(const [0, 3, 6]);
      case ChordQuality.augmented:
        intervals.addAll(const [0, 4, 8]);
      case ChordQuality.suspended2:
        intervals.addAll(const [0, 2, 7]);
      case ChordQuality.suspended4:
        intervals.addAll(const [0, 5, 7]);
      case ChordQuality.power:
        intervals.addAll(const [0, 7]);
    }

    for (final ext in extensions) {
      switch (ext) {
        case '6':
        case 'add6':
          intervals.add(9);
        case '6/9':
          intervals.addAll(const [9, 2]);
        case '7':
          intervals.add(quality == ChordQuality.diminished ? 9 : 10);
        case 'maj7':
          intervals.add(11);
        case '9':
          if (!intervals.contains(11)) intervals.add(10);
          intervals.add(2);
        case 'maj9':
          intervals.addAll(const [11, 2]);
        case '11':
          if (!intervals.contains(11)) intervals.add(10);
          intervals.addAll(const [2, 5]);
        case 'maj11':
          intervals.addAll(const [11, 2, 5]);
        case '13':
          if (!intervals.contains(11)) intervals.add(10);
          intervals.addAll(const [2, 5, 9]);
        case 'maj13':
          intervals.addAll(const [11, 2, 5, 9]);
        case 'add9':
          intervals.add(2);
        case 'add11':
          intervals.add(5);
        case 'add13':
          intervals.add(9);
        case 'b5':
          intervals
            ..remove(7)
            ..add(6);
        case '#5':
          intervals
            ..remove(7)
            ..add(8);
        case 'b9':
          intervals.add(1);
        case '#9':
          intervals.add(3);
        case '#11':
          intervals.add(6);
        case 'b13':
          intervals.add(8);
        case 'sus4':
          intervals
            ..remove(4)
            ..remove(3)
            ..add(5);
        case 'sus2':
          intervals
            ..remove(4)
            ..remove(3)
            ..add(2);
      }
    }

    final pcs = <int>{
      for (final iv in intervals) _mod12(root.pitchClass + iv),
    };
    if (bass != null) pcs.add(bass!.pitchClass);
    return pcs;
  }

  /// Pitch classes required to define the chord's harmonic identity (for 4+
  /// tone chords with an unaltered perfect 5th, the 5th is harmonically
  /// optional in standard guitar voicings such as open C7 `x32310`).
  Set<int> get essentialPitchClasses {
    final all = pitchClasses;
    final fifth = _mod12(root.pitchClass + 7);
    final hasUnalteredFifth =
        all.length >= 4 &&
        all.contains(fifth) &&
        quality != ChordQuality.power &&
        !extensions.contains('b5') &&
        !extensions.contains('#5') &&
        bass?.pitchClass != fifth;
    if (!hasUnalteredFifth) return all;
    return Set<int>.of(all)..remove(fifth);
  }

  /// Transposes the chord (root and optional bass) by [semitones], spelling
  /// each chord root and slash bass functionally in [key] (or relative to the
  /// chord root when no [key] is given), unless [preferFlat] is explicitly set.
  Chord transpose(int semitones, {MusicalKey? key, bool? preferFlat}) {
    if (semitones == 0 && key == null && preferFlat == null) return this;
    final newRootPc = _mod12(root.pitchClass + semitones);
    final useFlatRoot =
        preferFlat ??
        (key != null
            ? _preferFlatForRootInKey(newRootPc, quality, extensions, key)
            : _canonicalKeyPrefersFlats(
                newRootPc,
                (quality == ChordQuality.minor || quality == ChordQuality.diminished)
                    ? KeyMode.minor
                    : KeyMode.major,
              ));
    final newRoot = Note(newRootPc, preferFlat: useFlatRoot);
    Note? newBass;
    if (bass != null) {
      final newBassPc = _mod12(bass!.pitchClass + semitones);
      final useFlatBass =
          preferFlat ??
          _preferFlatForBass(newBassPc, newRoot, quality, extensions, key);
      newBass = Note(newBassPc, preferFlat: useFlatBass);
    }
    return Chord(
      root: newRoot,
      quality: quality,
      extensions: extensions,
      bass: newBass,
    );
  }

  static bool _preferFlatForRootInKey(
    int rootPc,
    ChordQuality quality,
    List<String> extensions,
    MusicalKey key,
  ) {
    if (_naturalPitchClasses.contains(rootPc)) return false;
    final interval = _mod12(rootPc - key.root.pitchClass);
    final isDimOrHalfDim =
        quality == ChordQuality.diminished ||
        (quality == ChordQuality.minor && extensions.contains('b5'));

    if (key.mode == KeyMode.major) {
      if (const {0, 2, 4, 5, 7, 9, 11}.contains(interval)) {
        return key.prefersFlats;
      }
      return switch (interval) {
        1 || 3 || 8 => !isDimOrHalfDim,
        6 => false,
        10 => true,
        _ => key.prefersFlats,
      };
    }

    // Minor key
    if (const {0, 2, 3, 5, 7, 8, 10}.contains(interval)) {
      return key.prefersFlats;
    }
    return switch (interval) {
      11 || 9 || 4 => false,
      6 => isDimOrHalfDim ? false : key.prefersFlats,
      1 => !isDimOrHalfDim,
      _ => key.prefersFlats,
    };
  }

  static bool _preferFlatForBass(
    int bassPc,
    Note spelledRoot,
    ChordQuality quality,
    List<String> extensions,
    MusicalKey? key,
  ) {
    if (_naturalPitchClasses.contains(bassPc)) return false;
    final bassInterval = _mod12(bassPc - spelledRoot.pitchClass);
    final rootIsSharpAccidental =
        !_naturalPitchClasses.contains(spelledRoot.pitchClass) && !spelledRoot.preferFlat;
    switch (bassInterval) {
      case 4: // Major 3rd (D/F#, A/C#, E/G#, B/D#, F#/A#, Gb/Bb)
        return spelledRoot.preferFlat;
      case 3: // Minor 3rd (Cm/Eb, Gm/Bb, Fm/Ab, D#m/F#, Ebm/Gb)
        return !rootIsSharpAccidental;
      case 7: // Perfect 5th (B/F#, Eb/Bb, F#/C#, Gb/Db)
        return spelledRoot.preferFlat;
      case 5: // Perfect 4th (F/Bb, C/F, Bb/Eb, F#/B)
        return !rootIsSharpAccidental;
      case 10: // Minor 7th (C/Bb, F/Eb, Bb/Ab, G#/F#)
        return !rootIsSharpAccidental;
      case 11: // Major 7th (D/C#, G/F#, A/G#, E/D#, B/A#)
        return false;
      case 2: // Major 2nd / 9th (E/F#, B/C#, Ab/Bb, Db/Eb)
        return spelledRoot.preferFlat;
      case 6: // Diminished 5th / #4
        if (quality == ChordQuality.diminished || extensions.contains('b5')) {
          return !rootIsSharpAccidental;
        }
        return key != null
            ? _preferFlatForRootInKey(bassPc, ChordQuality.major, const [], key)
            : false;
      default:
        if (key != null) {
          return _preferFlatForRootInKey(bassPc, ChordQuality.major, const [], key);
        }
        if (bassInterval == 8) return quality != ChordQuality.augmented;
        if (bassInterval == 1) return true;
        return spelledRoot.preferFlat;
    }
  }

  /// Beginner chord reduction:
  /// - `Cmaj7` -> `C`, `Gsus4`/`Gsus2` -> `G`, `Em7` -> `Em`, `Cm7b5` -> `Cdim`
  /// - Slash chords drop the bass (`D/F#` -> `D`, `F#m7/C#` -> `F#m`)
  /// - Dominant `9`/`11`/`13` (and `7sus4`) -> dominant `7`
  /// - Major/minor `9`/`11`/`13`/`6`/`add9` -> triad
  Chord reduce() {
    var q = quality;
    if (q == ChordQuality.suspended2 || q == ChordQuality.suspended4) {
      q = ChordQuality.major;
    } else if (q == ChordQuality.minor && extensions.contains('b5')) {
      q = ChordQuality.diminished;
    }

    final reducedExts = <String>[];
    if (q == ChordQuality.major) {
      final hasDominant =
          extensions.contains('7') ||
          extensions.contains('9') ||
          extensions.contains('11') ||
          extensions.contains('13');
      if (hasDominant) {
        reducedExts.add('7');
      }
    }

    return Chord(root: root, quality: q, extensions: reducedExts);
  }

  /// Formats this chord with [naming] convention.
  String spell({NoteNaming naming = NoteNaming.standard}) {
    final buf = StringBuffer()..write(root.spell(naming: naming));
    switch (quality) {
      case ChordQuality.major:
        break;
      case ChordQuality.minor:
        buf.write('m');
      case ChordQuality.diminished:
        buf.write('dim');
      case ChordQuality.augmented:
        buf.write('aug');
      case ChordQuality.suspended2:
        buf.write('sus2');
      case ChordQuality.suspended4:
        buf.write('sus4');
      case ChordQuality.power:
        buf.write('5');
    }
    for (final ext in extensions) {
      buf.write(ext);
    }
    if (bass != null) {
      buf
        ..write('/')
        ..write(bass!.spell(naming: naming));
    }
    return buf.toString();
  }

  @override
  String toString() => spell();

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! Chord) return false;
    if (root != other.root || quality != other.quality || bass != other.bass) {
      return false;
    }
    if (extensions.length != other.extensions.length) return false;
    for (var i = 0; i < extensions.length; i++) {
      if (extensions[i] != other.extensions[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(root, quality, Object.hashAll(extensions), bass);
}
