// Detected notes on the beat grid, as written music (pure Dart: the core of the Notes PDF).
//
// The steps (the same as omarchy-chords' ui/notes_quantise.py):
//
// 1. **The grid** ([BeatGrid]). The analysis' beats (seconds) are the grid; every beat has
//    [notesSlotsPerBeat] = 4 slots, so one slot is a 16th note at the beat's own length (the
//    tempo may drift: each beat is divided on its own). Bars are [BeatGrid.beatsPerBar] beats;
//    bar 0 starts on the analysis' first downbeat, or earlier: the beats before it are padded
//    back to a whole bar (a pick-up starts with rests), and beats are extrapolated at the median
//    beat length before the first and after the last beat, so every note has a place. Without
//    beats the grid is the song's tempo from 0 s (120 BPM when that is unknown).
// 2. **Snap** ([quantiseNotes]). Onset and end of a note go to the nearest slot. A note shorter
//    than [notesMinNoteSlots] of a slot (well under a 16th) is dropped: it cannot be written on
//    a 16th grid and is mostly detection noise. A note that snaps to no length gets one slot.
// 3. **One line** per staff. Notes starting on the same slot: the highest one is kept (the
//    melody is the top voice: "skyline"). A note still sounding when the next one starts ends
//    there. A gap of up to [notesLegatoSlots] before the next note is given to the note (played
//    legato, read as held: no 16th rests between every note of a phrase).
// 4. **Bars** ([barsOf]). Notes crossing a bar line are cut there and tied. The time nothing
//    sounds becomes rests.
// 5. **Writable values** ([splitValue]). A length in a bar is written as the largest value that
//    keeps the beat visible: notes off the beat stay inside their beat, a note on a beat may be
//    1–4 beats long but crosses the middle of a 4/4 bar only from beat 1; dotted values (dotted
//    8th, quarter, half) where they fit exactly; what is left is tied on. Rests are never dotted
//    and start on a multiple of their own value; an empty bar is one whole-bar rest.
//
// Everything is in slots (int); times in seconds only go in through [BeatGrid].
import 'dart:math' as math;

/// Slots per beat: one slot is a 16th note when the beat is a quarter note.
const notesSlotsPerBeat = 4;

/// A note shorter than this (in slots) is dropped.
const notesMinNoteSlots = 0.6;

/// A rest of at most this many slots before the next note is given to the note before it.
const notesLegatoSlots = 1;

/// The note values (in slots) with their dots: 16 whole … 1 sixteenth; 12/6/3 dotted.
const notesNoteValues = [16, 12, 8, 6, 4, 3, 2, 1];
const notesRestValues = [16, 8, 4, 2, 1];

/// Dotted value → its undotted base.
const notesDotted = {12: 8, 6: 4, 3: 2};

/// The longest stretch a grid covers (seconds): the 2 h import ceiling with room to spare.
/// Times outside ±this are clamped, so a broken time can never grow the grid without end.
const notesMaxGridSeconds = 3 * 3600.0;

/// The most beats a grid extrapolates (before the first and after the last analysis beat).
const notesMaxExtraBeats = 60000;

/// The most bars [barsOf] makes.
const notesMaxBarCount = 20000;

/// Half up: 2.5 → 3.
int _round(double x) => (x + 0.5).floor();

/// [t] finite within ±[notesMaxGridSeconds] ([fallback] for NaN).
double _clampTime(double? t, double fallback) {
  if (t == null || t.isNaN) return fallback;
  return t.clamp(-notesMaxGridSeconds, notesMaxGridSeconds).toDouble();
}

/// Seconds ↔ slots on the analysis' beats (step 1 above).
final class BeatGrid {
  factory BeatGrid(
    Iterable<double> beats, {
    int beatsPerBar = 4,
    double? firstDownbeat,
    double? tempoBpm,
    double start = 0.0,
    double end = 0.0,
  }) {
    final bpb = beatsPerBar.clamp(1, 16);
    final finite = [
      for (final b in beats)
        if (b.isFinite && b.abs() <= notesMaxGridSeconds) b,
    ]..sort();
    var clean = <double>[];
    for (final b in finite) {
      if (clean.isEmpty || b > clean.last + 1e-3) clean.add(b);
    }
    if (clean.length < 2) {
      var bpm = tempoBpm ?? 0;
      bpm = bpm.isFinite && bpm > 0 ? bpm : 120.0;
      bpm = bpm.clamp(20.0, 400.0);
      clean = [0.0, 60.0 / bpm];
      firstDownbeat = 0.0;
    }
    final diffs = [for (var i = 0; i < clean.length - 1; i++) clean[i + 1] - clean[i]]..sort();
    final beatLength = math.max(0.05, diffs[diffs.length ~/ 2]);
    // the downbeat phase: the beat nearest the first downbeat starts a bar
    var d = 0;
    final fd = firstDownbeat;
    if (fd != null && fd.isFinite) {
      var k = 0;
      for (var i = 1; i < clean.length; i++) {
        if ((clean[i] - fd).abs() < (clean[k] - fd).abs()) k = i;
      }
      if ((clean[k] - fd).abs() <= beatLength / 2) d = k;
    }
    var pre = (-d) % bpb;
    final s0 = _clampTime(start, 0.0), e0 = _clampTime(end, 0.0);
    final barS = bpb * beatLength;
    final lead = clean.first - pre * beatLength;
    if (lead > s0 + 1e-6) {
      // whole bars more (counted, not looped: a far-off start cannot spin), capped
      final more = math.min(((lead - s0 - 1e-6) / barS).ceil(), notesMaxExtraBeats ~/ bpb);
      pre += math.max(0, more) * bpb;
    }
    final grid = <double>[for (var i = 0; i < pre; i++) clean.first - (pre - i) * beatLength, ...clean];
    if (grid.last < e0 + beatLength) {
      final more = math.min(((e0 + beatLength - grid.last) / beatLength).ceil(), notesMaxExtraBeats);
      final last = grid.last;
      for (var i = 0; i < math.max(0, more); i++) {
        grid.add(last + (i + 1) * beatLength);
      }
    }
    // the last bar complete
    while ((grid.length - 1) % bpb != 0) {
      grid.add(grid.last + beatLength);
    }
    return BeatGrid._(List.unmodifiable(grid), bpb, beatLength);
  }

  BeatGrid._(this.beats, this.beatsPerBar, this.beatLength);

  /// The beats (seconds) of the grid, from the start of bar 0, the last bar complete.
  final List<double> beats;
  final int beatsPerBar;

  /// The median beat length (seconds).
  final double beatLength;

  int get barSlots => beatsPerBar * notesSlotsPerBeat;
  int get barCount => math.max(1, (beats.length - 1) ~/ beatsPerBar);

  /// The last index i with beats[i] <= t (−1 before the first).
  int _bisect(double t) {
    var lo = 0, hi = beats.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (beats[mid] <= t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo - 1;
  }

  double timeToSlot(double t) {
    final b = beats;
    final tt = _clampTime(t, b.first);
    final k = _bisect(tt).clamp(0, b.length - 2);
    final frac = (tt - b[k]) / (b[k + 1] - b[k]);
    return (k + frac) * notesSlotsPerBeat;
  }

  double slotToTime(double slot) {
    final b = beats;
    // floor() throws on NaN / ±Infinity: the grid's start (NaN, -Inf) or end (+Inf)
    if (slot.isNaN) return b.first;
    if (slot.isInfinite) return slot > 0 ? b.last : b.first;
    final k = (slot / notesSlotsPerBeat).floor().clamp(0, b.length - 2);
    final frac = slot / notesSlotsPerBeat - k;
    return b[k] + frac * (b[k + 1] - b[k]);
  }
}

/// A note on the grid: [onset] and [end] in slots from the start of bar 0; [source] is the
/// index of the note it came from (to find its tab position).
final class GridNote {
  const GridNote(this.onset, this.end, this.midi, [this.source = -1]);
  final int onset, end, midi, source;
  int get length => end - onset;

  @override
  bool operator ==(Object other) => other is GridNote && other.onset == onset && other.end == end && other.midi == midi && other.source == source;

  @override
  int get hashCode => Object.hash(onset, end, midi, source);

  @override
  String toString() => 'GridNote($onset, $end, $midi)';
}

/// A note in seconds as [quantiseNotes] reads it.
typedef TimedPitch = ({double start, double end, int midi});

/// [notes] as one line on the grid (steps 2 and 3), in time order.
List<GridNote> quantiseNotes(List<TimedPitch> notes, BeatGrid grid) {
  final snapped = <GridNote>[];
  for (var i = 0; i < notes.length; i++) {
    final n = notes[i];
    final s = n.start, e = n.end, midi = n.midi;
    if (!s.isFinite || !e.isFinite || e <= s || midi < 0 || midi > 127) continue;
    // no song is that long: a broken time
    if (s.abs() > notesMaxGridSeconds || e.abs() > notesMaxGridSeconds) continue;
    final a = grid.timeToSlot(s), b = grid.timeToSlot(e);
    if (b - a < notesMinNoteSlots) continue;
    final on = _round(a);
    snapped.add(GridNote(on, math.max(on + 1, _round(b)), midi, i));
  }
  // the highest note of those starting together
  snapped.sort((x, y) => x.onset != y.onset ? x.onset.compareTo(y.onset) : y.midi.compareTo(x.midi));
  final line = <GridNote>[];
  for (final g in snapped) {
    if (line.isNotEmpty && line.last.onset == g.onset) continue;
    line.add(g);
  }
  final out = <GridNote>[];
  for (var k = 0; k < line.length; k++) {
    final g = line[k];
    var end = g.end;
    if (k + 1 < line.length) {
      final next = line[k + 1].onset;
      if (end > next || (next - end > 0 && next - end <= notesLegatoSlots)) end = next;
    }
    out.add(GridNote(g.onset, end, g.midi, g.source));
  }
  return out;
}

/// One written note or rest in a bar: [slot] from the bar's start, [value] in slots (one of
/// [notesNoteValues] / [notesRestValues], or the whole bar for a whole-bar rest), [midi] null for
/// a rest. [tie] = tied to the next event (the same pitch); [tied] = the tie ends here.
final class NoteEvent {
  const NoteEvent(this.slot, this.value, {this.midi, this.tie = false, this.tied = false, this.source = -1, this.barRest = false});
  final int slot, value;
  final int? midi;
  final bool tie, tied, barRest;
  final int source;

  bool get isRest => midi == null;
  int get dots => notesDotted.containsKey(value) && !barRest ? 1 : 0;

  /// The undotted value: 16 whole, 8 half, 4 quarter, 2 eighth, 1 sixteenth.
  int get base => barRest ? 16 : (notesDotted[value] ?? value);
  int get beat => slot ~/ notesSlotsPerBeat;

  @override
  String toString() => 'NoteEvent($slot, $value, $midi${tie ? ', tie' : ''}${tied ? ', tied' : ''}${barRest ? ', bar rest' : ''})';
}

/// One bar of written events.
final class NoteBar {
  NoteBar(this.index);
  final int index;
  final events = <NoteEvent>[];
  List<NoteEvent> get notes => [for (final e in events) if (!e.isRest) e];
}

bool _fits(int s, int v, int bar, int beatsPerBar, bool rest) {
  final end = s + v;
  if (end > bar) return false;
  if (rest && s % (notesDotted[v] ?? v) != 0) return false;
  if (s % notesSlotsPerBeat != 0) {
    // off the beat: stays inside its beat
    return end <= (s ~/ notesSlotsPerBeat + 1) * notesSlotsPerBeat;
  }
  if (beatsPerBar % 2 == 0) {
    final half = bar ~/ 2;
    if (s < half && half < end) {
      // across the middle of the bar only from beat 1: the whole bar or a dotted half
      return s == 0 && (v == bar || v == bar - notesSlotsPerBeat) && (!rest || v == bar);
    }
  }
  return true;
}

/// [length] slots from [slot] in a bar as writable values (step 5).
List<int> splitValue(int slot, int length, {int beatsPerBar = 4, bool rest = false}) {
  final bar = beatsPerBar * notesSlotsPerBeat;
  final values = rest ? notesRestValues : notesNoteValues;
  final out = <int>[];
  var s = slot, left = length;
  while (left > 0) {
    var v = 1;
    for (final c in values) {
      if (c <= left && _fits(s, c, bar, beatsPerBar, rest)) {
        v = c;
        break;
      }
    }
    out.add(v);
    s += v;
    left -= v;
  }
  return out;
}

/// The line cut into bars with ties and rests (steps 4 and 5).
List<NoteBar> barsOf(List<GridNote> line, BeatGrid grid, {int? barCount}) {
  final barLen = grid.barSlots;
  final bpb = grid.beatsPerBar;
  final last = line.fold<int>(0, (m, g) => math.max(m, g.end));
  var n = barCount ?? math.max(1, (last + barLen - 1) ~/ barLen);
  n = n.clamp(1, notesMaxBarCount);
  final bars = [for (var i = 0; i < n; i++) NoteBar(i)];
  var k = 0;
  for (final b in bars) {
    final b0 = b.index * barLen, b1 = (b.index + 1) * barLen;
    var at = b0;
    final pieces = <(int, int, GridNote?)>[];
    while (k < line.length && line[k].end <= b0) {
      k++;
    }
    var j = k;
    while (j < line.length && line[j].onset < b1) {
      final g = line[j];
      final s = math.max(g.onset, b0), e = math.min(g.end, b1);
      if (s > at) pieces.add((at, s, null));
      pieces.add((s, e, g));
      at = e;
      j++;
    }
    if (at < b1) pieces.add((at, b1, null));
    if (pieces.length == 1 && pieces.first.$3 == null) {
      b.events.add(NoteEvent(0, barLen, barRest: true));
      continue;
    }
    for (final (s, e, g) in pieces) {
      final vals = splitValue(s - b0, e - s, beatsPerBar: bpb, rest: g == null);
      var pos = s - b0;
      for (var idx = 0; idx < vals.length; idx++) {
        final v = vals[idx];
        if (g == null) {
          b.events.add(NoteEvent(pos, v));
        } else {
          final first = idx == 0, isFinal = idx == vals.length - 1;
          // a tie only to a bar that is written: none into bar -1 (a note before bar 0) or past
          // the last bar (a note cut at barCount / notesMaxBarCount)
          final tie = !isFinal || (g.end > b1 && b.index + 1 < n);
          final tied = !first || (g.onset < b0 && b.index > 0);
          b.events.add(NoteEvent(pos, v, midi: g.midi, tie: tie, tied: tied, source: g.source));
        }
        pos += v;
      }
    }
  }
  return bars;
}

/// Indices of the events beamed together: 8ths and 16ths (dotted 8ths too) in a row inside one
/// beat, two or more.
List<List<int>> beamGroups(NoteBar bar) {
  final groups = <List<int>>[];
  var cur = <int>[];
  for (var i = 0; i < bar.events.length; i++) {
    final e = bar.events[i];
    final ok = !e.isRest && e.base <= 2;
    if (ok && cur.isNotEmpty && bar.events[cur.last].beat == e.beat) {
      cur.add(i);
      continue;
    }
    if (cur.length > 1) groups.add(cur);
    cur = ok ? [i] : [];
  }
  if (cur.length > 1) groups.add(cur);
  return groups;
}

/// A chord change on the grid: [bar], [slot] in the bar, the [chord].
typedef ChordMark<T> = ({int bar, int slot, T chord});

/// The chord changes: each chord at the beat nearest its start, a chord the same as the one
/// before left out (also when it was cut by a section); a null chord breaks the run.
List<ChordMark<T>> chordMarks<T extends Object>(Iterable<({double start, T? chord})> timeline, BeatGrid grid, int barCount) {
  final out = <ChordMark<T>>[];
  String? last;
  final barLen = grid.barSlots;
  for (final c in timeline) {
    final chord = c.chord;
    if (chord == null) {
      last = null;
      continue;
    }
    if (!c.start.isFinite) continue;
    final name = '$chord';
    if (name == last) continue;
    final slot = math.max(0, _round(grid.timeToSlot(c.start) / notesSlotsPerBeat) * notesSlotsPerBeat);
    final bar = slot ~/ barLen, at = slot % barLen;
    if (bar >= barCount) break;
    if (out.isNotEmpty && out.last.bar == bar && out.last.slot == at) {
      out[out.length - 1] = (bar: bar, slot: at, chord: chord);
    } else {
      out.add((bar: bar, slot: at, chord: chord));
    }
    last = name;
  }
  return out;
}
