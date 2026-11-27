// Main chords only: stray detected chords folded into the song's main chords.
import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:test/test.dart';

/// The engine's timeline of a real recording (Stand By Me, A major, 119 BPM), 2026-11-28.
const standByMe = <(double, double, String)>[(0.00, 4.19, 'A'), (4.19, 8.20, 'F#m'), (8.20, 10.19, 'Bm'), (10.19, 12.14, 'Em'), (12.14, 13.64, 'Am7'), (13.64, 14.14, 'Asus2'), (14.14, 16.16, 'Am'), (16.16, 20.16, 'A'), (20.16, 21.71, 'F#m'), (21.71, 22.25, 'Asus2'), (22.25, 23.84, 'F#m'), (23.84, 24.36, 'F#sus4'), (24.36, 26.41, 'Bm'), (26.41, 26.92, 'Asus2'), (26.92, 28.42, 'E'), (28.42, 36.39, 'A'), (36.39, 37.87, 'F#m'), (37.87, 38.39, 'E'), (38.39, 39.91, 'F#m'), (39.91, 40.40, 'Bm'), (40.40, 42.35, 'D'), (42.35, 44.41, 'E'), (44.41, 47.40, 'A'), (47.40, 48.40, 'E'), (48.40, 52.43, 'A'), (52.43, 53.93, 'F#m'), (53.93, 54.44, 'Esus2'), (54.44, 56.48, 'F#m'), (56.48, 58.47, 'D'), (58.47, 60.45, 'E'), (60.45, 62.46, 'Am7'), (62.46, 68.50, 'A'), (68.50, 72.50, 'F#m'), (72.50, 74.54, 'D'), (74.54, 76.56, 'E'), (76.56, 84.61, 'A'), (84.61, 86.15, 'F#m'), (86.15, 86.63, 'E'), (86.63, 88.54, 'F#m'), (88.54, 90.59, 'D'), (90.59, 92.66, 'E'), (92.66, 96.21, 'A'), (96.21, 96.70, 'E'), (96.70, 100.74, 'A'), (100.74, 102.21, 'F#m'), (102.21, 102.74, 'Esus2'), (102.74, 104.75, 'F#m'), (104.75, 106.75, 'D'), (106.75, 108.76, 'E'), (108.76, 116.82, 'A'), (116.82, 118.32, 'F#m'), (118.32, 118.84, 'C#m'), (118.84, 120.85, 'F#m'), (120.85, 122.83, 'D'), (122.83, 124.84, 'E'), (124.84, 132.90, 'A'), (132.90, 136.94, 'F#m'), (136.94, 138.91, 'D'), (138.91, 140.93, 'E'), (140.93, 142.93, 'A'), (142.93, 144.95, 'Amaj7'), (144.95, 148.96, 'A'), (148.96, 152.99, 'F#m'), (152.99, 154.97, 'D'), (154.97, 156.97, 'E'), (156.97, 160.45, 'A'), (160.45, 160.95, 'E'), (160.95, 163.93, 'A'), (163.93, 168.94, 'F#m'), (168.94, 170.92, 'D'), (170.92, 172.94, 'E'), (172.94, 175.96, 'A'), (175.96, 177.52, 'N')];

List<TimedChord> timeline(List<(double, double, String)> rows) => [for (final (a, b, l) in rows) TimedChord(start: a, end: b, label: l)];

void main() {
  test('a real detection: A F#m D E, not eleven chords', () {
    final t = timeline(standByMe);
    expect(t.map((x) => x.label).toSet(), hasLength(greaterThan(8)));
    final bar = 1.9960;
    expect(Simplifier.mainChords(t, barSeconds: bar, key: MusicalKey.parse('A')).map((c) => '$c'), ['A', 'F#m', 'D', 'E']);
    final clean = Simplifier.cleanTimeline(t, barSeconds: bar, key: MusicalKey.parse('A'));
    // the song's time is all still there, without gaps or overlaps, equal neighbours joined
    expect(clean.first.start, t.first.start);
    expect(clean.last.end, t.last.end);
    for (var i = 1; i < clean.length; i++) {
      expect(clean[i].start, closeTo(clean[i - 1].end, 1e-6));
      expect(clean[i].chord == clean[i - 1].chord && clean[i].chord != null, isFalse);
    }
  });

  test('folding: most shared tones, then the key, then a neighbour; a blip inside one chord is that chord', () {
    // G for 8 bars, C and D for 4 each, Em for 4; strays: Bm (half a bar), Am7 (one bar), Gsus4 inside G
    final rows = <(double, double, String)>[
      (0, 8, 'G'), (8, 9, 'Gsus4'), (9, 16, 'G'), (16, 24, 'C'), (24, 25, 'Bm'), (25, 32, 'D'), (32, 34, 'Am7'), (34, 42, 'Em'), (42, 50, 'C'), (50, 58, 'D'),
    ];
    final clean = Simplifier.cleanTimeline(timeline(rows), barSeconds: 2, key: MusicalKey.parse('G'));
    expect(clean.map((t) => '${t.label}@${t.start.toStringAsFixed(0)}'), ['G@0', 'C@16', 'D@24', 'C@32', 'Em@34', 'C@42', 'D@50']);
    // Bm (B D F#) shares two tones with D and G; next to D it goes to D. Am7 (A C E G) shares three with C.
  });

  test('a chord heard two bars in a row stays, however short the song; no chords: unchanged', () {
    final rows = <(double, double, String)>[(0, 40, 'A'), (40, 44, 'Bb'), (44, 100, 'D')];
    expect(Simplifier.mainChords(timeline(rows), barSeconds: 2).map((c) => '$c'), ['A', 'Bb', 'D']);
    final none = timeline([(0, 2, 'N'), (2, 4, 'N')]);
    expect(Simplifier.cleanTimeline(none, barSeconds: 2).map((t) => t.label), ['N', 'N']);
    expect(Simplifier.barSeconds([0, .5, 1, 1.5, 2]), 2.0);
    expect(Simplifier.barSeconds(const [], tempo: 120), 2.0);
  });

  test('practice.json keeps "main chords only" (null: the window decides by the source)', () {
    expect(const PracticeState().mainChords, isNull);
    const on = PracticeState(mainChords: true);
    expect(PracticeState.fromJson(on.toJson()).mainChords, isTrue);
    expect(PracticeState.fromJson(const PracticeState(mainChords: false).toJson()).mainChords, isFalse);
    expect(PracticeState.fromJson({'main_chords': 'yes'}).mainChords, isNull);
    expect(on.copyWith(mainChords: false).mainChords, isFalse);
  });
}
