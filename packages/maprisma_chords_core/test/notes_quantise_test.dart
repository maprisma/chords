// The Notes PDF's quantiser (lib/src/notes_quantise.dart), ported from omarchy-chords'
// tests/ui_sheet/test_notes_pdf.py (QuantiseTest) and test_review_r2.py (NotesGuardsTest).
import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:test/test.dart';

/// 120 BPM, 8 bars of 4/4.
final beats = [for (var i = 0; i < 33; i++) i * .5];

BeatGrid grid([List<double>? b]) => BeatGrid(b ?? beats, firstDownbeat: 0.0);

List<TimedPitch> notes(List<(double, double, int)> spec) => [for (final (a, b, m) in spec) (start: a, end: b, midi: m)];

List<(int, int, int?, bool, bool)> events(NoteBar bar) => [for (final e in bar.events) (e.slot, e.value, e.midi, e.tie, e.tied)];

List<(int, int, int)> oem(List<GridNote> line) => [for (final x in line) (x.onset, x.end, x.midi)];

void main() {
  group('quantise', () {
    test('on-grid notes keep their slots', () {
      final g = grid();
      final line = quantiseNotes(notes([(0, .5, 60), (.5, .75, 62), (.75, 1.0, 64), (1.0, 2.0, 65)]), g);
      expect(oem(line), [(0, 4, 60), (4, 6, 62), (6, 8, 64), (8, 16, 65)]);
      final bar = barsOf(line, g).first;
      expect(events(bar), [(0, 4, 60, false, false), (4, 2, 62, false, false), (6, 2, 64, false, false), (8, 8, 65, false, false)]);
      expect(beamGroups(bar), [
        [1, 2],
      ]);
    });

    test('slightly early and late onsets snap', () {
      final line = quantiseNotes(notes([(.97, 1.46, 60), (1.53, 2.04, 62), (2.02, 2.49, 64)]), grid());
      expect([for (final x in line) (x.onset, x.end)], [(8, 12), (12, 16), (16, 20)]);
    });

    test('a tie across the bar line', () {
      final g = grid();
      final bars = barsOf(quantiseNotes(notes([(1.5, 2.5, 67)]), g), g);
      expect(events(bars[0]).last, (12, 4, 67, true, false));
      expect(events(bars[1]).first, (0, 4, 67, false, true));
    });

    test('rests fill the gaps and an empty bar is one rest', () {
      final g = grid();
      final bars = barsOf(quantiseNotes(notes([(.25, .5, 60), (4.0, 4.5, 62)]), g), g);
      expect(events(bars[0]).take(3).toList(), [(0, 2, null, false, false), (2, 2, 60, false, false), (4, 4, null, false, false)]);
      expect(events(bars[0]).skip(3).toList(), [(8, 8, null, false, false)]);
      expect(bars[1].events.first.barRest, isTrue);
      expect(bars[1].events, hasLength(1));
      expect(events(bars[2]).first, (0, 4, 62, false, false));
    });

    test('overlaps become one line, the top note wins', () {
      final line = quantiseNotes(notes([(0, 1.0, 60), (0, .5, 67), (.5, 1.5, 64)]), grid());
      expect(oem(line), [(0, 4, 67), (4, 12, 64)]);
    });

    test('too short notes are dropped, small gaps closed', () {
      final line = quantiseNotes(notes([(0, .03, 60), (.5, .69, 62), (.75, 1.0, 64)]), grid());
      expect(oem(line), [(4, 6, 62), (6, 8, 64)]);
    });

    test('written values show the beat', () {
      expect(splitValue(0, 16), [16]);
      expect(splitValue(0, 12), [12]); // dotted half from beat 1
      expect(splitValue(4, 8), [4, 4]); // never a half across the middle
      expect(splitValue(1, 7), [3, 4]); // dotted 8th to the beat, then a quarter
      expect(splitValue(2, 14), [2, 4, 8]);
      expect(splitValue(0, 6), [6]);
      expect(splitValue(1, 3, rest: true), [1, 2]); // rests never dotted, on their grid
      expect(splitValue(0, 12, rest: true), [8, 4]);
      expect(splitValue(0, 12, beatsPerBar: 3), [12]);
    });

    test('the grid pads a pick-up and extends', () {
      final g = BeatGrid([for (var i = 0; i < 10; i++) 1.0 + i * .5], firstDownbeat: 2.0, end: 9.0);
      expect(g.timeToSlot(2.0), closeTo(16, 1e-9)); // bar 1 starts at the first downbeat
      expect(g.slotToTime(0), closeTo(0.0, 1e-9));
      expect(g.beats.last, greaterThanOrEqualTo(9.0));
      expect((g.beats.length - 1) % 4, 0);
      final none = BeatGrid(const [], tempoBpm: 60);
      expect(none.timeToSlot(1.0), closeTo(4, 1e-9));
    });

    test('chord marks at their beat without repeats', () {
      final tl = <({double start, Chord? chord})>[
        (start: 0.02, chord: Chord.parse('G')),
        (start: 1.0, chord: Chord.parse('G')),
        (start: 2.48, chord: Chord.parse('D')),
        (start: 3.0, chord: null),
      ];
      final marks = [for (final m in chordMarks(tl, grid(), 8)) (m.bar, m.slot, '${m.chord}')];
      expect(marks, [(0, 0, 'G'), (1, 4, 'D')]);
    });

    test('grid note length', () => expect(const GridNote(2, 7, 60).length, 5));
  });

  group('guards (NH2)', () {
    test('non-finite and far times keep the grid bounded', () {
      final watch = Stopwatch()..start();
      late BeatGrid g;
      for (final (start, end) in [(double.negativeInfinity, 10.0), (0.0, double.infinity), (double.nan, double.nan), (-1e8, 1e8), (0.0, 1e300)]) {
        g = BeatGrid(beats, firstDownbeat: 0.0, start: start, end: end);
        expect(g.beats.length, lessThanOrEqualTo(beats.length + 2 * notesMaxExtraBeats + 8));
        expect(g.beats.every((b) => b.isFinite), isTrue);
      }
      expect(g.timeToSlot(double.infinity).isFinite, isTrue);
      expect(g.timeToSlot(double.nan).isFinite, isTrue);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('unsorted beats are sorted, not dropped', () {
      final g = BeatGrid([2.0, 0.0, 1.5, 0.5, 1.0, 0.5], firstDownbeat: 0.0, end: 2.0);
      expect(g.beats.take(5).toList(), [0.0, 0.5, 1.0, 1.5, 2.0]);
    });

    test('chord marks skip broken starts', () {
      final tl = <({double start, Chord? chord})>[
        (start: double.nan, chord: Chord.parse('G')),
        (start: double.infinity, chord: Chord.parse('C')),
        (start: 2.0, chord: Chord.parse('Em')),
      ];
      expect([for (final m in chordMarks(tl, grid(), 8)) (m.bar, m.slot, '${m.chord}')], [(1, 0, 'Em')]);
    });

    test('quantise and bars are capped', () {
      final g = grid();
      final line = quantiseNotes(notes([(0, .5, 60), (1e8, 1e8 + 1, 62), (double.nan, 1, 64), (0.5, double.infinity, 65), (1, 2, 200)]), g);
      expect([for (final x in line) x.midi], [60]);
      expect(barsOf(line, g, barCount: 1000000000).length, lessThanOrEqualTo(notesMaxBarCount));
    });
  });
}
