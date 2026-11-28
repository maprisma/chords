/// Guitar tab position mapper (dynamic programming over playable fretboard
/// positions), beginner melody simplification, and 6-string tab helpers.
library;

import 'dart:typed_data';

import 'melody.dart';
import 'theory.dart';

/// Standard 6-string guitar open-string MIDI pitches, low E2 (string 0) to high E4 (string 5).
const List<int> standardGuitarTuning = [40, 45, 50, 55, 59, 64];

/// One melody note mapped to a 6-string guitar fretboard position (`string` `0..5`
/// from low E to high e, `fret` relative to the capo), or flagged [outOfRange].
final class TabNote {
  factory TabNote({
    required double start,
    required double end,
    required int string,
    required int fret,
    required int midi,
    double confidence = 1.0,
    bool outOfRange = false,
  }) {
    if (!start.isFinite || start < 0) {
      throw ArgumentError.value(start, 'start', 'must be finite and >= 0');
    }
    if (!end.isFinite || end < start) {
      throw ArgumentError.value(end, 'end', 'must be finite and >= start');
    }
    if (!confidence.isFinite || confidence < 0.0 || confidence > 1.0) {
      throw ArgumentError.value(confidence, 'confidence', 'must be finite and in 0..1');
    }
    if (outOfRange) {
      return TabNote._(
        start: start,
        end: end,
        string: -1,
        fret: -1,
        midi: midi,
        confidence: confidence,
        outOfRange: true,
      );
    }
    if (string < 0 || string > 5) {
      throw RangeError.range(string, 0, 5, 'string');
    }
    if (fret < 0 || fret > 24) {
      throw RangeError.range(fret, 0, 24, 'fret');
    }
    if (midi < 0 || midi > 127) {
      throw RangeError.range(midi, 0, 127, 'midi');
    }
    return TabNote._(
      start: start,
      end: end,
      string: string,
      fret: fret,
      midi: midi,
      confidence: confidence,
      outOfRange: false,
    );
  }

  /// Creates a flagged out-of-range [TabNote] (`string == -1`, `fret == -1`).
  factory TabNote.outOfRange({
    required double start,
    required double end,
    required int midi,
    double confidence = 1.0,
  }) => TabNote(
    start: start,
    end: end,
    string: -1,
    fret: -1,
    midi: midi,
    confidence: confidence,
    outOfRange: true,
  );

  const TabNote._({
    required this.start,
    required this.end,
    required this.string,
    required this.fret,
    required this.midi,
    required this.confidence,
    required this.outOfRange,
  });

  final double start;
  final double end;

  /// String index `0..5` (`0` = low E, `5` = high e), or `-1` when [outOfRange].
  final int string;

  /// Fret number relative to the capo (`0` = open string at capo), or `-1` when [outOfRange].
  final int fret;

  /// Target sounding MIDI pitch.
  final int midi;

  /// Detection confidence (`0..1`).
  final double confidence;

  /// `true` when no playable `(string, fret)` position exists for this note under
  /// the requested tuning, capo, and max fret.
  final bool outOfRange;

  /// Whether this note has a valid fretboard position (`!outOfRange`).
  bool get isPlayable => !outOfRange;

  /// Note duration in seconds.
  double get duration => end - start;

  /// Sounding MIDI pitch produced by playing `(string, fret)` under [tuning] and [capo],
  /// or `null` when [outOfRange].
  int? soundingMidi({
    List<int> tuning = standardGuitarTuning,
    int capo = 0,
  }) {
    if (outOfRange) return null;
    if (tuning.length != 6) {
      throw ArgumentError.value(tuning, 'tuning', 'must have 6 string MIDI pitches');
    }
    return tuning[string] + capo + fret;
  }

  Map<String, Object?> toJson() => {
    'start': start,
    'end': end,
    'string': string,
    'fret': fret,
    'midi': midi,
    'confidence': confidence,
    if (outOfRange) 'out_of_range': true,
  };

  factory TabNote.fromJson(Map<String, Object?> json) {
    final rawStart = json['start'];
    final rawEnd = json['end'];
    final rawString = json['string'];
    final rawFret = json['fret'];
    final rawMidi = json['midi'];
    final rawConf = json['confidence'];
    final rawOor = json['out_of_range'];
    if (rawStart is! num ||
        rawEnd is! num ||
        rawString is! int ||
        rawFret is! int ||
        rawMidi is! int) {
      throw FormatException('Invalid TabNote JSON: $json');
    }
    if (rawConf != null && rawConf is! num) {
      throw FormatException('Invalid TabNote confidence: $json');
    }
    if (rawOor != null && rawOor is! bool) {
      throw FormatException('Invalid TabNote out_of_range: $json');
    }
    final start = rawStart.toDouble();
    final end = rawEnd.toDouble();
    final confidence = rawConf is num ? rawConf.toDouble() : 1.0;
    final outOfRange = (rawOor as bool?) ?? false;
    if (!start.isFinite ||
        start < 0 ||
        !end.isFinite ||
        end < start ||
        !confidence.isFinite ||
        confidence < 0.0 ||
        confidence > 1.0) {
      throw FormatException('TabNote values out of range: $json');
    }
    if (outOfRange) {
      if (rawString != -1 || rawFret != -1) {
        throw FormatException('Out-of-range TabNote must use string/fret -1: $json');
      }
      return TabNote._(
        start: start,
        end: end,
        string: -1,
        fret: -1,
        midi: rawMidi,
        confidence: confidence,
        outOfRange: true,
      );
    }
    if (rawString < 0 || rawString > 5 || rawFret < 0 || rawFret > 24 || rawMidi < 0 || rawMidi > 127) {
      throw FormatException('TabNote position out of range: $json');
    }
    return TabNote._(
      start: start,
      end: end,
      string: rawString,
      fret: rawFret,
      midi: rawMidi,
      confidence: confidence,
      outOfRange: false,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is TabNote &&
      start == other.start &&
      end == other.end &&
      string == other.string &&
      fret == other.fret &&
      midi == other.midi &&
      confidence == other.confidence &&
      outOfRange == other.outOfRange;

  @override
  int get hashCode => Object.hash(start, end, string, fret, midi, confidence, outOfRange);

  @override
  String toString() => outOfRange
      ? 'TabNote($start..$end, midi: $midi, outOfRange)'
      : 'TabNote($start..$end, s$string:f$fret, midi: $midi)';
}

final class _State {
  const _State(this.string, this.fret, this.anchor);

  final int string;
  final int fret;
  final int anchor;
}

/// Maps [MelodyNote] sequences onto playable 6-string guitar tab positions using
/// dynamic programming, and provides beginner melody simplification.
abstract final class TabMapper {
  /// Returns 6 string display labels indexed `0..5` (low string to high string),
  /// e.g. `['E', 'A', 'D', 'G', 'B', 'e']` for [standardGuitarTuning].
  static List<String> stringLabels({List<int> tuning = standardGuitarTuning}) {
    _validateTuning(tuning);
    final raw = [for (final m in tuning) Note(m % 12).name];
    // Conventionally lowercase the top treble string when it is a natural note
    // (e.g. `e` in standard/Drop D, `d` in DADGAD/Open G).
    if (raw[5].length == 1 && tuning[5] >= 60) {
      raw[5] = raw[5].toLowerCase();
    }
    return raw;
  }

  /// Simplifies [notes] for beginners:
  /// - Drops notes shorter than an eighth note (`30 / tempoBpm` seconds).
  /// - Merges consecutive notes of the same pitch separated by at most
  ///   [maxRepeatGap] seconds (defaults to half an eighth note).
  /// - Optionally shifts sounding pitches by [transpose] semitones (notes shifted
  ///   outside valid MIDI `0..127` are omitted).
  ///
  /// When paired with [map] using the sheet's `capo` (and `transpose: 0` when
  /// keeping the original recording's sounding key), every mapped note keeps its
  /// sounding pitch (`tuning[string] + capo + fret == midi`).
  static List<MelodyNote> simplify(
    List<MelodyNote> notes, {
    required double tempoBpm,
    double? maxRepeatGap,
    int transpose = 0,
  }) {
    if (!tempoBpm.isFinite || tempoBpm <= 0) {
      throw ArgumentError.value(tempoBpm, 'tempoBpm', 'must be finite and > 0');
    }
    if (maxRepeatGap != null && (!maxRepeatGap.isFinite || maxRepeatGap < 0)) {
      throw ArgumentError.value(maxRepeatGap, 'maxRepeatGap', 'must be finite and >= 0');
    }
    if (transpose < -24 || transpose > 24) {
      throw RangeError.range(transpose, -24, 24, 'transpose');
    }
    if (notes.isEmpty) return const [];

    final eighthSeconds = 30.0 / tempoBpm;
    final repeatGap = maxRepeatGap ?? (eighthSeconds * 0.5);

    final sorted = _sortChronologically(notes);
    final kept = <MelodyNote>[];

    for (final note in sorted) {
      // Allow a 1 ns epsilon so exact eighth-note subtractions survive IEEE-754 rounding.
      if (note.duration + 1e-9 < eighthSeconds) continue;
      final targetMidi = note.midi + transpose;
      if (targetMidi < 0 || targetMidi > 127) continue;

      final shifted = transpose == 0 ? note : note.copyWith(midi: targetMidi);
      if (kept.isNotEmpty) {
        final prev = kept.last;
        final gap = shifted.start - prev.end;
        if (prev.midi == shifted.midi && gap <= repeatGap + 1e-9) {
          final mergedEnd = shifted.end > prev.end ? shifted.end : prev.end;
          final wPrev = prev.duration > 0 ? prev.duration : 1.0;
          final wCur = shifted.duration > 0 ? shifted.duration : 1.0;
          final wTotal = wPrev + wCur;
          kept[kept.length - 1] = MelodyNote(
            start: prev.start,
            end: mergedEnd,
            midi: prev.midi,
            cents: ((prev.cents * wPrev + shifted.cents * wCur) / wTotal).clamp(-100.0, 100.0),
            velocity: prev.velocity > shifted.velocity ? prev.velocity : shifted.velocity,
            confidence:
                ((prev.confidence * wPrev + shifted.confidence * wCur) / wTotal).clamp(0.0, 1.0),
          );
          continue;
        }
      }
      kept.add(shifted);
    }

    return kept;
  }

  /// Maps [notes] onto playable 6-string guitar `(string, fret)` positions using
  /// dynamic programming to minimise hand movement.
  ///
  /// - Hand positions stay within a ≤ 4-fret span inside each phrase whenever
  ///   physically possible; phrases are separated by rests of at least
  ///   [phraseGapSeconds].
  /// - In [beginner] mode, open strings (`fret == 0`) and low positions are
  ///   strongly preferred.
  /// - String jumps are penalised progressively (`|s1 - s0|`).
  /// - Notes with no playable position under [tuning], [capo], [maxFret], and
  ///   [transpose] are returned as flagged [TabNote.outOfRange] entries (or
  ///   omitted when [dropOutOfRange] is `true`), never crashing.
  /// - For every playable note, `tuning[note.string] + capo + note.fret == note.midi`
  ///   (`== original.midi + transpose`).
  static List<TabNote> map(
    List<MelodyNote> notes, {
    List<int> tuning = standardGuitarTuning,
    int capo = 0,
    int maxFret = 15,
    bool beginner = true,
    int transpose = 0,
    double phraseGapSeconds = 0.5,
    bool dropOutOfRange = false,
  }) {
    _validateTuning(tuning);
    if (capo < 0 || capo > 12) {
      throw RangeError.range(capo, 0, 12, 'capo');
    }
    if (maxFret < 0 || maxFret > 24) {
      throw RangeError.range(maxFret, 0, 24, 'maxFret');
    }
    if (transpose < -24 || transpose > 24) {
      throw RangeError.range(transpose, -24, 24, 'transpose');
    }
    if (!phraseGapSeconds.isFinite || phraseGapSeconds < 0) {
      throw ArgumentError.value(phraseGapSeconds, 'phraseGapSeconds', 'must be finite and >= 0');
    }
    if (notes.isEmpty) return const [];

    final sorted = _sortChronologically(notes);
    final openMidi = List<int>.generate(6, (s) => tuning[s] + capo, growable: false);
    final maxAnchor = maxFret <= 3 ? 1 : maxFret - 3;

    // Collect playable notes and their DP state lists, recording indices back into `sorted`.
    final playableOrder = <int>[];
    final playableStates = <List<_State>>[];
    final targetMidis = Int32List(sorted.length);

    for (var i = 0; i < sorted.length; i++) {
      final targetMidi = sorted[i].midi + transpose;
      targetMidis[i] = targetMidi;

      if (targetMidi < 0 || targetMidi > 127) continue;

      final states = <_State>[];
      for (var s = 0; s < 6; s++) {
        final f = targetMidi - openMidi[s];
        if (f < 0 || f > maxFret) continue;
        if (f == 0) {
          // Open string: natural in open position (anchor 1), also reachable from higher anchors.
          for (var a = 1; a <= maxAnchor; a++) {
            states.add(_State(s, 0, a));
          }
        } else if (f <= 4) {
          // Fits comfortably inside open position (anchor 1, frets 0..4 => span <= 4).
          states.add(_State(s, f, 1));
          final hi = f < maxAnchor ? f : maxAnchor;
          for (var a = 2; a <= hi; a++) {
            states.add(_State(s, f, a));
          }
        } else {
          // Fretted above 4: anchors in [max(2, f - 4), min(maxAnchor, f)] keep fretted span <= 4.
          final lo = f - 4 > 2 ? f - 4 : 2;
          final hi = f < maxAnchor ? f : maxAnchor;
          for (var a = lo; a <= hi; a++) {
            states.add(_State(s, f, a));
          }
        }
      }

      if (states.isNotEmpty) {
        playableOrder.add(i);
        playableStates.add(states);
      }
    }

    // Run Viterbi dynamic programming over playable notes.
    final chosen = List<_State?>.filled(sorted.length, null);
    if (playableOrder.isNotEmpty) {
      final pCount = playableOrder.length;
      final backPointers = List<Int32List>.filled(pCount, Int32List(0));

      var prevStates = playableStates[0];
      var prevCost = Float64List(prevStates.length);
      for (var j = 0; j < prevStates.length; j++) {
        prevCost[j] = _unaryCost(prevStates[j], beginner: beginner);
      }

      for (var k = 1; k < pCount; k++) {
        final prevNote = sorted[playableOrder[k - 1]];
        final currNote = sorted[playableOrder[k]];
        final isPhraseBreak = (currNote.start - prevNote.end) >= phraseGapSeconds;
        final sameMidi = targetMidis[playableOrder[k]] == targetMidis[playableOrder[k - 1]];

        final currStates = playableStates[k];
        final currCost = Float64List(currStates.length);
        final back = Int32List(currStates.length);

        for (var j = 0; j < currStates.length; j++) {
          final cs = currStates[j];
          final unary = _unaryCost(cs, beginner: beginner);
          var best = double.infinity;
          var bestPrev = 0;

          for (var p = 0; p < prevStates.length; p++) {
            final total =
                prevCost[p] +
                _transitionCost(
                  prevStates[p],
                  cs,
                  sameMidi: sameMidi,
                  isPhraseBreak: isPhraseBreak,
                  beginner: beginner,
                );
            if (total < best) {
              best = total;
              bestPrev = p;
            }
          }

          currCost[j] = best + unary;
          back[j] = bestPrev;
        }

        backPointers[k] = back;
        prevStates = currStates;
        prevCost = currCost;
      }

      // Backtrack from minimum-cost final state.
      var bestLast = 0;
      var bestLastCost = prevCost[0];
      for (var j = 1; j < prevCost.length; j++) {
        if (prevCost[j] < bestLastCost) {
          bestLastCost = prevCost[j];
          bestLast = j;
        }
      }

      var idx = bestLast;
      for (var k = pCount - 1; k >= 0; k--) {
        chosen[playableOrder[k]] = playableStates[k][idx];
        if (k > 0) idx = backPointers[k][idx];
      }
    }

    final result = <TabNote>[];
    for (var i = 0; i < sorted.length; i++) {
      final note = sorted[i];
      final targetMidi = targetMidis[i];
      final st = chosen[i];
      if (st == null) {
        if (!dropOutOfRange) {
          result.add(
            TabNote.outOfRange(
              start: note.start,
              end: note.end,
              midi: targetMidi,
              confidence: note.confidence,
            ),
          );
        }
      } else {
        result.add(
          TabNote(
            start: note.start,
            end: note.end,
            string: st.string,
            fret: st.fret,
            midi: targetMidi,
            confidence: note.confidence,
          ),
        );
      }
    }

    return result;
  }

  /// Convenience helper combining [simplify] and [map] in one call.
  static List<TabNote> mapSimplified(
    List<MelodyNote> notes, {
    required double tempoBpm,
    List<int> tuning = standardGuitarTuning,
    int capo = 0,
    int maxFret = 15,
    bool beginner = true,
    int transpose = 0,
    double? maxRepeatGap,
    double phraseGapSeconds = 0.5,
    bool dropOutOfRange = false,
  }) {
    final simplified = simplify(
      notes,
      tempoBpm: tempoBpm,
      maxRepeatGap: maxRepeatGap,
    );
    return map(
      simplified,
      tuning: tuning,
      capo: capo,
      maxFret: maxFret,
      beginner: beginner,
      transpose: transpose,
      phraseGapSeconds: phraseGapSeconds,
      dropOutOfRange: dropOutOfRange,
    );
  }

  static double _unaryCost(_State st, {required bool beginner}) {
    if (st.fret == 0) {
      final base = beginner ? 0.0 : 0.2;
      final anchorPenalty = st.anchor == 1 ? 0.0 : (beginner ? 1.5 : 0.8) * (st.anchor - 1);
      return base + anchorPenalty;
    }
    final offset = st.fret - st.anchor;
    final stretchPenalty = offset >= 4 ? 2.0 : 0.0;
    if (beginner) {
      final highPenalty = st.fret > 7 ? 0.25 * (st.fret - 7) : 0.0;
      return 0.6 + 0.18 * st.fret + highPenalty + stretchPenalty;
    }
    return 0.05 * st.fret + stretchPenalty;
  }

  static double _transitionCost(
    _State prev,
    _State curr, {
    required bool sameMidi,
    required bool isPhraseBreak,
    required bool beginner,
  }) {
    final ds = (curr.string - prev.string).abs();
    final da = (curr.anchor - prev.anchor).abs();

    if (isPhraseBreak) {
      return 0.15 * da + 0.1 * ds;
    }

    final shiftCost = da == 0 ? 0.0 : (beginner ? 22.0 : 18.0) + 3.5 * da;
    final stringCost = ds == 0 ? 0.0 : (ds == 1 ? 0.5 : 0.5 + 1.8 * (ds - 1));
    final fretMove = (prev.fret > 0 && curr.fret > 0) ? 0.2 * (curr.fret - prev.fret).abs() : 0.0;
    final repeatSwitch =
        (sameMidi && (prev.string != curr.string || prev.fret != curr.fret)) ? 3.0 : 0.0;
    return shiftCost + stringCost + fretMove + repeatSwitch;
  }

  static List<MelodyNote> _sortChronologically(List<MelodyNote> notes) {
    var sorted = true;
    for (var i = 1; i < notes.length; i++) {
      final a = notes[i - 1];
      final b = notes[i];
      if (b.start < a.start || (b.start == a.start && b.end < a.end)) {
        sorted = false;
        break;
      }
    }
    if (sorted) return notes;
    final indexed = [for (var i = 0; i < notes.length; i++) (i, notes[i])];
    indexed.sort((a, b) {
      final c = a.$2.start.compareTo(b.$2.start);
      if (c != 0) return c;
      final e = a.$2.end.compareTo(b.$2.end);
      if (e != 0) return e;
      return a.$1.compareTo(b.$1);
    });
    return [for (final pair in indexed) pair.$2];
  }

  static void _validateTuning(List<int> tuning) {
    if (tuning.length != 6) {
      throw ArgumentError.value(tuning, 'tuning', 'must have 6 string MIDI pitches');
    }
    for (var i = 0; i < 6; i++) {
      if (tuning[i] < 0 || tuning[i] > 127) {
        throw RangeError.range(tuning[i], 0, 127, 'tuning[$i]');
      }
    }
  }
}
