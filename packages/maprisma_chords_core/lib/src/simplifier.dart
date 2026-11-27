/// Beginner song simplifier: searches `(transpose, capo)` so the sounding key
/// stays the same while the played shapes are as easy as possible, optionally
/// reducing extended/slash chords, and converts audio timelines into bar-per-line sheets.
library;

import 'song.dart';
import 'theory.dart';

/// Result of [Simplifier.simplify].
final class SimplifyResult {
  const SimplifyResult({
    required this.capo,
    required this.shift,
    required this.song,
    required this.beforeScore,
    required this.afterScore,
  });

  /// Recommended capo fret (`0..maxCapo`).
  final int capo;

  /// Semitone shift applied to written chord shapes (`song.capo - capo` when
  /// keeping the sounding key unchanged).
  final int shift;

  /// Simplified song with updated chords, key, and [capo].
  final Song song;

  /// Difficulty score of the input song before simplification.
  final double beforeScore;

  /// Difficulty score of [song] after simplification.
  final double afterScore;

  Map<String, Object?> toJson() => {
    'capo': capo,
    'shift': shift,
    'before_score': beforeScore,
    'after_score': afterScore,
    'song': song.toJson(),
  };
}

/// Beginner chord difficulty table and capo/transpose simplifier.
abstract final class Simplifier {
  // Tier 1: foundational open beginner chords (score 1.0).
  static const _tier1 = {
    'C',
    'G',
    'D',
    'A',
    'E',
    'Am',
    'Em',
    'Dm',
  };

  // Tier 2: comfortable open 7ths, maj7s, sus, add9 (score 1.8).
  static const _tier2 = {
    'A7',
    'D7',
    'E7',
    'G7',
    'C7',
    'Am7',
    'Em7',
    'Dm7',
    'Cmaj7',
    'Dmaj7',
    'Amaj7',
    'Fmaj7',
    'Cadd9',
    'Dsus2',
    'Dsus4',
    'Asus2',
    'Asus4',
    'Esus4',
    'A7sus4',
    'D7sus4',
    'E7sus4',
  };

  // Tier 3: moderate open chords (score 3.0).
  static const _tier3 = {
    'B7',
    'Gmaj7',
    'Emaj7',
    'Gsus4',
    'Csus4',
    'Csus2',
    'G7sus4',
    'G6',
    'D6',
    'A6',
    'E6',
    'Em6',
    'Am6',
    'Dm6',
    'E9',
    'E5',
    'A5',
    'D5',
    'G5',
  };

  // Common playable open slash chords (score 2.5).
  static const _easySlash = {
    'G/B',
    'C/G',
    'C/E',
    'D/F#',
    'D/A',
    'Am/G',
    'Am/E',
    'Em/D',
    'Em/B',
    'Em/G',
    'G/D',
  };

  /// Beginner difficulty score for a single [chord] (lower is easier).
  static double chordDifficulty(Chord chord) {
    final symbol = chord.toString();
    if (_tier1.contains(symbol)) return 1.0;
    if (_tier2.contains(symbol)) return 1.8;
    if (_easySlash.contains(symbol)) return 2.5;
    if (_tier3.contains(symbol)) return 3.0;

    // Also recognize enharmonic spellings (e.g. `Db` vs `C#`).
    final base = Chord(
      root: chord.root,
      quality: chord.quality,
      extensions: chord.extensions,
    );
    final hasSlash = chord.bass != null;
    if (hasSlash) {
      return chordDifficulty(base) + 2.0;
    }

    // Standard major/minor barre chords (F, Bm, Bb, F#, Cm, Gm, etc.).
    if (chord.extensions.isEmpty) {
      return switch (chord.quality) {
        ChordQuality.major || ChordQuality.minor => 6.5,
        ChordQuality.power => 3.5,
        ChordQuality.suspended2 || ChordQuality.suspended4 => 7.0,
        ChordQuality.diminished || ChordQuality.augmented => 8.0,
      };
    }

    // Barre 7th / m7 / maj7 vs extended/altered chords.
    if (chord.extensions.length == 1 &&
        const {'7', 'maj7', '6', 'add9'}.contains(chord.extensions.first)) {
      return 7.5;
    }
    return 8.5;
  }

  /// Overall difficulty score for [song] (lower is easier).
  ///
  /// Combines average chord difficulty with a small penalty for the number of
  /// distinct chord shapes so progressions with fewer distinct shapes are preferred.
  static double scoreSong(Song song) {
    final chords = song.allChords;
    if (chords.isEmpty) return 0.0;
    var sum = 0.0;
    final distinct = <String>{};
    for (final c in chords) {
      sum += chordDifficulty(c);
      distinct.add(c.toString());
    }
    final avg = sum / chords.length;
    return _round4(avg + 0.15 * distinct.length);
  }

  /// Finds the easiest `(transpose, capo)` combination for [song].
  ///
  /// - When [keepSoundingKey] is `true` (default), tries `capo` in `0..maxCapo`
  ///   with `shift = song.capo - capo` so the sounding pitch stays unchanged.
  /// - When [keepSoundingKey] is `false`, searches all 12 transpositions at capo `0`.
  /// - When [reduce] is `true`, simplifies extended/sus/slash chords via [Chord.reduce].
  static SimplifyResult simplify(
    Song song, {
    int maxCapo = 7,
    bool reduce = false,
    bool keepSoundingKey = true,
  }) {
    if (maxCapo < 0 || maxCapo > 12) {
      throw RangeError.range(maxCapo, 0, 12, 'maxCapo');
    }

    final beforeScore = scoreSong(song);
    if (song.allChords.isEmpty) {
      return SimplifyResult(
        capo: song.capo,
        shift: 0,
        song: song,
        beforeScore: beforeScore,
        afterScore: beforeScore,
      );
    }

    final working = reduce ? song.mapChords((c) => c.reduce()) : song;

    // Candidate `(capo, shift)` pairs. Always include the unchanged setup
    // `(song.capo, 0)` even if `song.capo > maxCapo`.
    final candidates = <(int capo, int shift)>[];
    final seenCandidates = <(int, int)>{};
    void addCandidate(int capo, int shift) {
      if (seenCandidates.add((capo, shift))) {
        candidates.add((capo, shift));
      }
    }

    addCandidate(song.capo, 0);
    if (keepSoundingKey) {
      for (var capo = 0; capo <= maxCapo; capo++) {
        addCandidate(capo, song.capo - capo);
      }
    } else {
      for (var shift = -5; shift <= 6; shift++) {
        addCandidate(0, shift);
      }
    }

    Song? bestSong;
    var bestCapo = song.capo;
    var bestShift = 0;
    var bestAfter = double.infinity;

    for (final (capo, shift) in candidates) {
      final Song candidateSong;
      if (capo == song.capo && shift == 0 && !reduce) {
        candidateSong = song;
      } else {
        final soundingDelta = keepSoundingKey ? 0 : (shift + capo - song.capo);
        final nextSoundingKey = song.key?.transpose(soundingDelta);
        final nextPlayedKey = nextSoundingKey?.transpose(-capo);
        candidateSong = Song(
          title: working.title,
          artist: working.artist,
          key: nextSoundingKey,
          capo: capo,
          tempo: working.tempo,
          sections: [
            for (final s in working.sections)
              s.transpose(shift, key: nextPlayedKey),
          ],
          timeline: working.timeline == null
              ? null
              : [
                  for (final t in working.timeline!)
                    t.transpose(soundingDelta, key: nextSoundingKey),
                ],
        );
      }

      final after = scoreSong(candidateSong);
      // Never return a result harder than the input song.
      if (after > beforeScore + 1e-9) continue;

      final isBetter =
          bestSong == null ||
          after < bestAfter - 1e-9 ||
          ((after - bestAfter).abs() <= 1e-9 &&
              (capo < bestCapo || (capo == bestCapo && shift.abs() < bestShift.abs())));
      if (isBetter) {
        bestAfter = after;
        bestCapo = capo;
        bestShift = shift;
        bestSong = candidateSong;
      }
    }

    return SimplifyResult(
      capo: bestCapo,
      shift: bestShift,
      song: bestSong ?? song,
      beforeScore: beforeScore,
      afterScore: bestSong == null ? beforeScore : bestAfter,
    );
  }

  /// Converts an engine [timeline] and [beats] list into a [Song] with one bar per line.
  static Song fromTimeline(
    List<TimedChord> timeline,
    List<double> beats, {
    List<double>? downbeats,
    int beatsPerBar = 4,
    String title = '',
    String artist = '',
    MusicalKey? key,
    double? tempo,
  }) {
    if (beatsPerBar <= 0) {
      throw ArgumentError.value(beatsPerBar, 'beatsPerBar', 'must be > 0');
    }

    final sorted = [...timeline]..sort((a, b) => a.start.compareTo(b.start));
    if (sorted.isEmpty) {
      return Song(
        title: title,
        artist: artist,
        key: key,
        tempo: tempo,
        sections: const [],
        timeline: const [],
      );
    }

    final totalEnd = sorted.map((t) => t.end).reduce((a, b) => a > b ? a : b);
    final barStarts = _computeBarStarts(
      beats: beats,
      downbeats: downbeats,
      beatsPerBar: beatsPerBar,
      totalEnd: totalEnd,
      tempo: tempo,
    );

    // Prepend a pickup bar if any sounding chord starts before the first downbeat/bar.
    double? firstChordStart;
    for (final tc in sorted) {
      if (tc.chord != null) {
        firstChordStart = tc.start;
        break;
      }
    }
    if (barStarts.isNotEmpty && firstChordStart != null && firstChordStart < barStarts.first) {
      barStarts.insert(0, firstChordStart);
    }

    final lines = <SongLine>[];
    for (var b = 0; b < barStarts.length; b++) {
      final barStart = barStarts[b];
      final barEnd = b + 1 < barStarts.length ? barStarts[b + 1] : totalEnd;
      final barLen = barEnd - barStart;
      if (barLen <= 0) continue;

      final barChords = <Chord>[];
      for (final tc in sorted) {
        if (tc.chord == null) continue;
        final overlapStart = tc.start > barStart ? tc.start : barStart;
        final overlapEnd = tc.end < barEnd ? tc.end : barEnd;
        final overlap = overlapEnd - overlapStart;
        if (overlap <= 0) continue;
        // Include chords covering at least 15% of the bar (or >= half their own length).
        if (overlap >= barLen * 0.15 || overlap >= tc.duration * 0.5) {
          if (barChords.isEmpty || barChords.last != tc.chord) {
            barChords.add(tc.chord!);
          }
        }
      }

      if (barChords.isEmpty) continue;
      final placements = <ChordPlacement>[];
      var offset = 0;
      for (final chord in barChords) {
        placements.add(ChordPlacement(offset: offset, chord: chord));
        offset += chord.toString().length + 4;
      }
      lines.add(SongLine(lyrics: '', chords: placements));
    }

    return Song(
      title: title,
      artist: artist,
      key: key,
      tempo: tempo,
      sections: [
        if (lines.isNotEmpty)
          SongSection(name: 'Chords', kind: SectionKind.grid, lines: lines),
      ],
      timeline: sorted,
    );
  }

  /// The length of a bar in seconds from [beats] (the median beat × [beatsPerBar]), else from
  /// [tempo]; 2 s when neither is known.
  static double barSeconds(List<double> beats, {double? tempo, int beatsPerBar = 4}) {
    if (beats.length >= 3) {
      final sorted = [...beats]..sort();
      final gaps = [for (var i = 1; i < sorted.length; i++) sorted[i] - sorted[i - 1]]..sort();
      final median = gaps[gaps.length ~/ 2];
      if (median > 0) return median * beatsPerBar;
    }
    if (tempo != null && tempo > 0) return 60 / tempo * beatsPerBar;
    return 2.0;
  }

  /// The detected timeline with its stray chords folded away: a chord that sounds less than
  /// [minShare] of the song and never [minBars] bars in a row is replaced by the main chord it is
  /// most like (most shared tones; then one in [key]'s scale; then a neighbour in the timeline;
  /// then the longer-sounding one); a blip of at most a bar between two equal main chords
  /// becomes that chord. Equal neighbours are joined. "No chord" stays as it is.
  /// Nothing changes when no chord qualifies as main.
  static List<TimedChord> cleanTimeline(
    List<TimedChord> timeline, {
    required double barSeconds,
    MusicalKey? key,
    double minShare = 0.04,
    int minBars = 2,
  }) {
    final sorted = [...timeline]..sort((a, b) => a.start.compareTo(b.start));
    final sounding = [for (final t in sorted) if (t.chord != null) t];
    if (sounding.isEmpty) return sorted;
    final total = sounding.fold<double>(0, (s, t) => s + t.duration);
    if (total <= 0) return sorted;

    // time per chord and its longest unbroken run
    final time = <Chord, double>{};
    final longest = <Chord, double>{};
    Chord? runChord;
    var run = 0.0;
    double? lastEnd;
    for (final t in sorted) {
      final c = t.chord;
      if (c != null) time[c] = (time[c] ?? 0) + t.duration;
      // a gap in the timeline breaks a run
      final joined = lastEnd != null && (t.start - lastEnd).abs() < 0.05;
      lastEnd = t.end;
      if (c != null && c == runChord && joined) {
        run += t.duration;
      } else {
        runChord = c;
        run = t.duration;
      }
      if (c != null && run > (longest[c] ?? 0)) longest[c] = run;
    }
    final main = {
      for (final c in time.keys)
        if (time[c]! / total >= minShare || longest[c]! >= minBars * barSeconds * 0.9) c,
    };
    if (main.isEmpty || main.length == time.length) return _join(sorted);

    final scale = key == null
        ? null
        : {
            for (final i in key.mode == KeyMode.minor ? const [0, 2, 3, 5, 7, 8, 10] : const [0, 2, 4, 5, 7, 9, 11])
              (key.root.pitchClass + i) % 12,
          };
    final out = <TimedChord>[];
    for (var i = 0; i < sorted.length; i++) {
      final t = sorted[i];
      final c = t.chord;
      if (c == null || main.contains(c)) {
        out.add(t);
        continue;
      }
      Chord? nearMain(int step) {
        for (var j = i + step; j >= 0 && j < sorted.length; j += step) {
          final n = sorted[j].chord;
          // silence ("no chord") ends the search: the chord stands on its own there
          if (n == null) return null;
          if (main.contains(n)) return n;
        }
        return null;
      }

      final before = nearMain(-1), after = nearMain(1);
      // a short blip inside one chord (the same before and after) is that chord
      if (before != null && before == after && t.duration <= barSeconds * 1.05) {
        out.add(TimedChord(start: t.start, end: t.end, chord: before, confidence: t.confidence));
        continue;
      }
      final neighbours = {before, after}..remove(null);
      double score(Chord m) =>
          c.pitchClasses.intersection(m.pitchClasses).length * 10.0 +
          (scale != null && scale.containsAll(m.pitchClasses) ? 3 : 0) +
          (neighbours.contains(m) ? 2 : 0) +
          time[m]! / total;
      final best = main.reduce((a, b) => score(b) > score(a) ? b : a);
      out.add(TimedChord(start: t.start, end: t.end, chord: best, confidence: t.confidence));
    }
    return _join(out);
  }

  /// The chords sounding most in the song, after [cleanTimeline], in order of first appearance.
  static List<Chord> mainChords(List<TimedChord> timeline, {required double barSeconds, MusicalKey? key}) {
    final seen = <Chord>{};
    return [
      for (final t in cleanTimeline(timeline, barSeconds: barSeconds, key: key))
        if (t.chord != null && seen.add(t.chord!)) t.chord!,
    ];
  }

  static List<TimedChord> _join(List<TimedChord> list) {
    final out = <TimedChord>[];
    for (final t in list) {
      final last = out.isEmpty ? null : out.last;
      // only sounding chords are joined ("no chord" stays as the engine gave it)
      if (last != null && t.chord != null && last.chord == t.chord && (t.start - last.end).abs() < 1e-6) {
        out[out.length - 1] = TimedChord(start: last.start, end: t.end, chord: last.chord, label: last.label, confidence: last.confidence < t.confidence ? last.confidence : t.confidence);
      } else {
        out.add(t);
      }
    }
    return out;
  }

  static List<double> _computeBarStarts({
    required List<double> beats,
    required List<double>? downbeats,
    required int beatsPerBar,
    required double totalEnd,
    required double? tempo,
  }) {
    if (downbeats != null && downbeats.isNotEmpty) {
      final sorted = [...downbeats]..sort();
      return sorted;
    }
    if (beats.isNotEmpty) {
      final sorted = [...beats]..sort();
      final starts = <double>[];
      for (var i = 0; i < sorted.length; i += beatsPerBar) {
        starts.add(sorted[i]);
      }
      return starts;
    }
    final barDuration = (tempo != null && tempo > 0)
        ? (60.0 / tempo) * beatsPerBar
        : 2.0;
    final starts = <double>[];
    for (var t = 0.0; t < totalEnd; t += barDuration) {
      starts.add(t);
    }
    return starts.isEmpty ? [0.0] : starts;
  }

  static double _round4(double v) => (v * 10000).round() / 10000;
}
