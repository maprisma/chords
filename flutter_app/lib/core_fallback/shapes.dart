// Stand-in for the core's GuitarShapes and Simplifier (plan §2).
import 'dart:math';

import 'song.dart';
import 'theory.dart';

/// A barre: [fret] across strings [from]..[to] (0 = low E … 5 = high e).
class Barre {
  const Barre(this.fret, this.from, this.to);
  final int fret, from, to;
}

/// One guitar voicing in standard tuning, low E first. frets: -1 muted, 0 open, else the fret;
/// fingers: 0 none, 1–4 index … little finger.
class Shape {
  const Shape({required this.frets, required this.fingers, this.barre, this.open = false});
  final List<int> frets;
  final List<int> fingers;
  final Barre? barre;

  /// From the open-chord table (no barre to learn).
  final bool open;

  /// The fret the diagram starts at: 1 when everything fits in the first four frets.
  int get baseFret {
    final fretted = frets.where((f) => f > 0);
    if (fretted.isEmpty || fretted.reduce(max) <= 4) return 1;
    return fretted.reduce(min);
  }

  /// The sounding pitch classes, low to high.
  List<int> get notes => [
    for (var s = 0; s < 6; s++)
      if (frets[s] >= 0) Note.add(GuitarShapes.tuning[s], frets[s]),
  ];
}

abstract final class GuitarShapes {
  /// Standard tuning E A D G B E as pitch classes.
  static const tuning = [4, 9, 2, 7, 11, 4];

  static Shape _o(String frets, String fingers, {Barre? barre}) => Shape(
    frets: [for (final c in frets.split('')) c == 'x' ? -1 : int.parse(c)],
    fingers: [for (final c in fingers.split('')) int.parse(c)],
    barre: barre,
    open: true,
  );

  /// Open voicings beginners learn first (key: chord symbol in sharps).
  static final openTable = <String, Shape>{
    'C': _o('x32010', '032010'),
    'D': _o('xx0232', '000132'),
    'E': _o('022100', '023100'),
    'G': _o('320003', '210004'),
    'A': _o('x02220', '001230'),
    'F': _o('xx3211', '003211', barre: const Barre(1, 4, 5)),
    'Am': _o('x02210', '002310'),
    'Em': _o('022000', '023000'),
    'Dm': _o('xx0231', '000231'),
    'A7': _o('x02020', '002030'),
    'B7': _o('x21202', '021304'),
    'C7': _o('x32310', '032410'),
    'D7': _o('xx0212', '000213'),
    'E7': _o('020100', '020100'),
    'G7': _o('320001', '320001'),
    'Am7': _o('x02010', '002010'),
    'Em7': _o('022030', '012030'),
    'Dm7': _o('xx0211', '000211', barre: const Barre(1, 4, 5)),
    'Cmaj7': _o('x32000', '032000'),
    'Fmaj7': _o('xx3210', '003210'),
    'Gmaj7': _o('320002', '210003'),
    'Dmaj7': _o('xx0222', '000123'),
    'Amaj7': _o('x02120', '002130'),
    'Emaj7': _o('021100', '031200'),
    'Dsus2': _o('xx0230', '000130'),
    'Dsus4': _o('xx0233', '000134'),
    'Asus2': _o('x02200', '001200'),
    'Asus4': _o('x02230', '001230'),
    'Esus4': _o('022200', '023400'),
    'Gsus4': _o('330013', '230014'),
    'Csus2': _o('x30033', '010034'),
    'Csus4': _o('x33011', '034011'),
    'Gsus2': _o('300233', '200134'),
    'Cadd9': _o('x32033', '021034'),
    'E5': _o('022xxx', '012000'),
    'A5': _o('x022xx', '001200'),
    'C/G': _o('332010', '342010'),
    'C/E': _o('032010', '032010'),
    'D/F#': _o('200232', '100243'),
    'G/B': _o('x20003', '010004'),
    'A7sus4': _o('x02030', '002030'),
    'Esus2': _o('024400', '013400'),
  };

  /// Barre templates: offsets from the barre fret, root on the low E (E shape) or A string.
  static const _eShape = <String, List<int>>{
    '': [0, 2, 2, 1, 0, 0],
    'm': [0, 2, 2, 0, 0, 0],
    '7': [0, 2, 0, 1, 0, 0],
    'm7': [0, 2, 0, 0, 0, 0],
    'maj7': [0, -1, 1, 1, 0, -1],
    'sus4': [0, 2, 2, 2, 0, 0],
    '7sus4': [0, 2, 0, 2, 0, 0],
    '5': [0, 2, 2, -1, -1, -1],
  };
  static const _aShape = <String, List<int>>{
    '': [-1, 0, 2, 2, 2, 0],
    'm': [-1, 0, 2, 2, 1, 0],
    '7': [-1, 0, 2, 0, 2, 0],
    'm7': [-1, 0, 2, 0, 1, 0],
    'maj7': [-1, 0, 2, 1, 2, 0],
    'sus2': [-1, 0, 2, 2, 0, 0],
    'sus4': [-1, 0, 2, 2, 3, 0],
    '7sus4': [-1, 0, 2, 0, 3, 0],
    '6': [-1, 0, 2, 2, 2, 2],
    'm6': [-1, 0, 2, 2, 1, 2],
    'dim': [-1, 0, 1, 2, 1, -1],
    'dim7': [-1, 0, 1, 2, 1, 2],
    'm7b5': [-1, 0, 1, 0, 1, -1],
    'aug': [-1, 0, 3, 2, 2, 1],
    '5': [-1, 0, 2, 2, -1, -1],
  };

  static String _key(Chord c) => '${Note.name(c.root)}${c.suffix}${c.bass == null ? '' : '/${Note.name(c.bass!)}'}';

  /// The suffix a shape can be drawn for ('sus' → 'sus4', '+' → 'aug'; extensions to their triad/7).
  static String shapeSuffix(String s) => switch (s) {
    'sus' => 'sus4',
    '+' => 'aug',
    _ => s,
  };

  /// A voicing for [chord]: the open one when there is one (and [preferOpen]), else the lower of
  /// the E- and A-shape barres; chords without a template are drawn reduced.
  static Shape shapeFor(Chord chord, {bool preferOpen = true}) {
    final c = chord.withSuffix(shapeSuffix(chord.suffix));
    if (preferOpen) {
      final open = openTable[_key(c)] ?? (c.bass != null ? openTable[_key(c.withoutBass())] : null);
      if (open != null) return open;
    }
    final plain = c.withoutBass();
    final e = _barre(plain, _eShape, 0);
    final a = _barre(plain, _aShape, 1);
    final pick = switch ((e, a)) {
      (null, null) => null,
      (final x?, null) => x,
      (null, final y?) => y,
      (final x?, final y?) => _lowest(x) <= _lowest(y) ? x : y,
    };
    if (pick != null) return pick;
    final reduced = Simplifier.reduceChord(plain);
    if (reduced.suffix != plain.suffix) return shapeFor(reduced, preferOpen: preferOpen);
    return shapeFor(Chord(plain.root, ''), preferOpen: preferOpen);
  }

  static int _lowest(Shape s) => s.frets.where((f) => f >= 0).fold(99, min);

  static Shape? _barre(Chord c, Map<String, List<int>> table, int rootString) {
    final offsets = table[c.suffix];
    if (offsets == null) return null;
    final r = Note.add(c.root, -tuning[rootString]);
    final frets = [for (final o in offsets) o == -1 ? -1 : r + o];
    final fingers = List.filled(6, 0);
    final played = [for (var s = 0; s < 6; s++) if (frets[s] >= 0) s];
    Barre? barre;
    if (r > 0) {
      final atR = played.where((s) => frets[s] == r).toList();
      if (atR.length >= 2) {
        barre = Barre(r, atR.first, played.last);
        for (final s in atR) {
          fingers[s] = 1;
        }
      } else {
        for (final s in atR) {
          fingers[s] = 1;
        }
      }
    }
    var next = r > 0 ? 2 : 1;
    final rest = [for (final s in played) if (frets[s] > r || (r == 0 && frets[s] > 0)) s]..sort((a, b) => frets[a] != frets[b] ? frets[a] - frets[b] : a - b);
    for (final s in rest) {
      fingers[s] = min(next++, 4);
    }
    return Shape(frets: frets, fingers: fingers, barre: barre, open: r == 0);
  }

  /// How hard [chord] is for a beginner: 1 easy open … 6 hard.
  static int difficulty(Chord chord) {
    final c = chord.withSuffix(shapeSuffix(chord.suffix));
    const easy = {'C', 'G', 'D', 'A', 'E', 'Am', 'Em', 'Dm'};
    final k = _key(c.withoutBass());
    if (easy.contains(k)) return c.bass == null || openTable.containsKey(_key(c)) ? 1 : 2;
    if (openTable.containsKey(k)) return k == 'F' || k == 'B7' ? 3 : 2;
    final s = shapeFor(c);
    return s.barre != null ? (s.frets.where((f) => f >= 0).fold(0, max) > 7 ? 6 : 5) : 4;
  }
}

class SimplifyResult {
  const SimplifyResult({required this.capo, required this.shift, required this.song, required this.before, required this.after});

  /// Put the capo here …
  final int capo;

  /// … and play every chord this many semitones lower (−capo): it sounds as before.
  final int shift;

  /// The chords as played (shapes).
  final Song song;
  final double before, after;
}

abstract final class Simplifier {
  /// Cmaj7 → C, Gsus4 → G, Em7 → Em, slash chords lose the bass, 9/11/13 → their 7th.
  static Chord reduceChord(Chord c) {
    final s = switch (c.suffix) {
      'maj7' || 'maj9' || '6' || 'add9' || 'sus2' || 'sus4' || 'sus' || '5' => '',
      'm7' || 'm6' || 'm9' || 'm11' || 'madd9' || 'mmaj7' => 'm',
      '9' || '11' || '13' || '7#9' || '7b9' || '7sus4' => '7',
      '+' => 'aug',
      'm7b5' => 'dim',
      final x => x,
    };
    return Chord(c.root, s, flats: c.flats);
  }

  static Song reduce(Song song) => song.mapChords(reduceChord);

  /// The score of a set of chords: each distinct shape's difficulty, plus a little per shape.
  static double score(Iterable<Chord> chords) {
    final distinct = chords.toSet();
    return distinct.fold<double>(0, (sum, c) => sum + GuitarShapes.difficulty(c)) + distinct.length * .25;
  }

  /// The capo (0–7) whose shapes are easiest while the song sounds the same; ties: the lower capo.
  static SimplifyResult simplify(Song song, {bool reduce = false}) {
    final base = reduce ? Simplifier.reduce(song) : song;
    final chords = base.distinctChords;
    final before = score(chords);
    var best = 0;
    var bestScore = before;
    for (var capo = 1; capo <= 7; capo++) {
      final s = score(chords.map((c) => c.transpose(-capo))) + capo * .05;
      if (s < bestScore - 1e-9) {
        best = capo;
        bestScore = s;
      }
    }
    final played = playedWithCapo(base, best);
    return SimplifyResult(capo: best, shift: -best, song: played, before: before, after: score(played.distinctChords));
  }

  /// The shapes to play with the capo at [capo] for [song] (sharps for shapes, as players read them).
  static Song playedWithCapo(Song song, int capo) {
    if (capo == 0) return song.copyWith(capo: 0);
    return song.mapChords((c) => c.transpose(-capo, flats: false)).copyWith(capo: capo);
  }

  /// A song from the engine's timeline: one bar per line, four beats a bar (by [beats] when
  /// given, else by the chords' own lengths).
  static Song fromTimeline(List<TimedChord> timeline, List<double> beats, {String title = '', String artist = '', String? key, double? tempo}) {
    final lines = <SongLine>[];
    if (beats.length >= 8) {
      final bars = <(double, double)>[];
      for (var i = 0; i + 4 <= beats.length; i += 4) {
        bars.add((beats[i], i + 4 < beats.length ? beats[i + 4] : beats.last + (beats.last - beats[beats.length - 2])));
      }
      Chord? last;
      final row = <ChordAt>[];
      for (final (a, b) in bars) {
        final inBar = timeline.where((t) => t.chord != null && t.end > a + .05 && t.start < b - .05).toList();
        final chords = <Chord>[];
        for (final t in inBar) {
          if (chords.isEmpty || chords.last != t.chord) chords.add(t.chord!);
        }
        if (chords.isEmpty && last != null) chords.add(last);
        for (final c in chords) {
          row.add(ChordAt(row.length, c));
        }
        if (chords.isNotEmpty) last = chords.last;
        if (row.length >= 4) {
          lines.add(SongLine(chords: [...row]));
          row.clear();
        }
      }
      if (row.isNotEmpty) lines.add(SongLine(chords: [...row]));
    } else {
      final row = <ChordAt>[];
      for (final t in timeline) {
        if (t.chord == null) continue;
        row.add(ChordAt(row.length, t.chord!));
        if (row.length == 4) {
          lines.add(SongLine(chords: [...row]));
          row.clear();
        }
      }
      if (row.isNotEmpty) lines.add(SongLine(chords: [...row]));
    }
    return Song(title: title, artist: artist, key: key, tempo: tempo, sections: [SongSection(lines: lines)], timeline: timeline, beats: beats);
  }
}
