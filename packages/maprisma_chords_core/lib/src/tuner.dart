/// Instrument tuner definitions, tuning presets, pitch math, and string matching
/// for Guitar, Violin, Bass, and Ukulele (plus Chromatic mode).
library;

import 'dart:math' as math;

import 'theory.dart';

/// Supported concert-pitch (A4) range in the UI settings (Hz).
const double minTunerA4Hz = 430.0;
const double maxTunerA4Hz = 450.0;
const double defaultTunerA4Hz = 440.0;

/// Cents tolerance within which a string counts as in tune.
const double inTuneToleranceCents = 4.0;

/// Instruments supported by the Maprisma Chords Tuner page.
enum TunerInstrument {
  guitar('guitar'),
  violin('violin'),
  bass('bass'),
  ukulele('ukulele');

  const TunerInstrument(this.id);

  /// Wire/settings identifier (`'guitar'`, `'violin'`, `'bass'`, `'ukulele'`).
  final String id;

  /// Engine synthesis voice passed to `play_tone` (`ukulele` reuses plucked `'guitar'`).
  String get toneInstrument => this == TunerInstrument.ukulele ? 'guitar' : id;

  static TunerInstrument parse(String? raw) {
    for (final v in values) {
      if (v.id == raw) return v;
    }
    return TunerInstrument.guitar;
  }
}

/// Tuning adjustment direction relative to the target string pitch.
enum TunerDirection {
  /// Pitch is too low — tighten the string / turn peg up.
  flat,

  /// Pitch is within [inTuneToleranceCents] of the target.
  inTune,

  /// Pitch is too high — loosen the string / turn peg down.
  sharp,
}

/// One open string in a [TuningPreset].
final class TunerString {
  const TunerString({
    required this.index,
    required this.stringNumber,
    required this.midi,
    this.preferFlat = false,
  });

  /// Zero-based index from lowest-pitched string (`0`) to highest (`count - 1`).
  final int index;

  /// Traditional musician string number (`1` = highest/thinnest string).
  final int stringNumber;

  /// MIDI note number of the open string (e.g. `40` = E2, `69` = A4).
  final int midi;

  /// Whether accidentals spell with flats (e.g. `Eb` in half-step-down tunings).
  final bool preferFlat;

  /// Pitch class in `0..11`.
  int get pitchClass => ((midi % 12) + 12) % 12;

  /// Scientific pitch octave (`C4` = MIDI 60 → octave `4`).
  int get octave => ((midi - pitchClass) ~/ 12) - 1; // floored: MIDI -1 is B-2, not B-1

  /// Target frequency in Hz for the given concert pitch [a4Hz].
  double hz({double a4Hz = defaultTunerA4Hz}) => midiToHz(midi, a4Hz: a4Hz);

  /// Note name without octave in the requested [naming] convention.
  String noteName({NoteNaming naming = NoteNaming.standard}) =>
      Note(pitchClass, preferFlat: preferFlat).spell(preferFlat: preferFlat, naming: naming);

  /// Note name with scientific octave (e.g. `E2`, `H3` in German, `Mi2` in Solfège).
  String label({NoteNaming naming = NoteNaming.standard}) => '${noteName(naming: naming)}$octave';

  @override
  bool operator ==(Object other) =>
      other is TunerString &&
      index == other.index &&
      stringNumber == other.stringNumber &&
      midi == other.midi &&
      preferFlat == other.preferFlat;

  @override
  int get hashCode => Object.hash(index, stringNumber, midi, preferFlat);
}

/// A named open-string tuning for a [TunerInstrument].
final class TuningPreset {
  TuningPreset({
    required this.id,
    required this.instrument,
    required this.name,
    required List<int> midiNotes,
    this.preferFlat = false,
  }) : strings = List<TunerString>.unmodifiable([
         for (var i = 0; i < midiNotes.length; i++)
           TunerString(
             index: i,
             stringNumber: midiNotes.length - i,
             midi: midiNotes[i],
             preferFlat: preferFlat,
           ),
       ]);

  final String id;
  final TunerInstrument instrument;

  /// English key/display name (translated via `tr(preset.name)` in the UI).
  final String name;

  /// Strings ordered from lowest-pitched (`0`) to highest-pitched (`length - 1`).
  final List<TunerString> strings;

  final bool preferFlat;

  /// Compact note summary (e.g. `E A D G B E` or `G D A E`).
  String summary({NoteNaming naming = NoteNaming.standard}) =>
      strings.map((s) => s.noteName(naming: naming)).join(' ');
}

/// Built-in tuning presets for Guitar, Violin, and Bass.
final List<TuningPreset> tunerPresets = List<TuningPreset>.unmodifiable([
  // Guitar (6-string)
  TuningPreset(
    id: 'guitar_standard',
    instrument: TunerInstrument.guitar,
    name: 'Standard',
    midiNotes: const [40, 45, 50, 55, 59, 64], // E2 A2 D3 G3 B3 E4
  ),
  TuningPreset(
    id: 'guitar_drop_d',
    instrument: TunerInstrument.guitar,
    name: 'Drop D',
    midiNotes: const [38, 45, 50, 55, 59, 64], // D2 A2 D3 G3 B3 E4
  ),
  TuningPreset(
    id: 'guitar_eb',
    instrument: TunerInstrument.guitar,
    name: 'Half-step down (Eb)',
    midiNotes: const [39, 44, 49, 54, 58, 63], // Eb2 Ab2 Db3 Gb3 Bb3 Eb4
    preferFlat: true,
  ),
  TuningPreset(
    id: 'guitar_open_g',
    instrument: TunerInstrument.guitar,
    name: 'Open G',
    midiNotes: const [38, 43, 50, 55, 59, 62], // D2 G2 D3 G3 B3 D4
  ),
  TuningPreset(
    id: 'guitar_dadgad',
    instrument: TunerInstrument.guitar,
    name: 'DADGAD',
    midiNotes: const [38, 45, 50, 55, 57, 62], // D2 A2 D3 G3 A3 D4
  ),

  // Violin (4-string)
  TuningPreset(
    id: 'violin_standard',
    instrument: TunerInstrument.violin,
    name: 'Standard',
    midiNotes: const [55, 62, 69, 76], // G3 D4 A4 E5
  ),
  TuningPreset(
    id: 'violin_cross_a',
    instrument: TunerInstrument.violin,
    name: 'Cross A (AEAE)',
    midiNotes: const [57, 64, 69, 76], // A3 E4 A4 E5
  ),
  TuningPreset(
    id: 'violin_gdad',
    instrument: TunerInstrument.violin,
    name: 'GDAD',
    midiNotes: const [55, 62, 69, 74], // G3 D4 A4 D5
  ),

  // Bass (4-string & 5-string)
  TuningPreset(
    id: 'bass_standard_4',
    instrument: TunerInstrument.bass,
    name: 'Standard (4-string)',
    midiNotes: const [28, 33, 38, 43], // E1 A1 D2 G2
  ),
  TuningPreset(
    id: 'bass_drop_d_4',
    instrument: TunerInstrument.bass,
    name: 'Drop D (4-string)',
    midiNotes: const [26, 33, 38, 43], // D1 A1 D2 G2
  ),
  TuningPreset(
    id: 'bass_eb_4',
    instrument: TunerInstrument.bass,
    name: 'Half-step down (4-string)',
    midiNotes: const [27, 32, 37, 42], // Eb1 Ab1 Db2 Gb2
    preferFlat: true,
  ),
  TuningPreset(
    id: 'bass_standard_5',
    instrument: TunerInstrument.bass,
    name: 'Standard (5-string)',
    midiNotes: const [23, 28, 33, 38, 43], // B0 E1 A1 D2 G2
  ),

  // Ukulele (4-string: Standard High-G re-entrant & Low-G)
  TuningPreset(
    id: 'ukulele_standard',
    instrument: TunerInstrument.ukulele,
    name: 'Standard',
    midiNotes: const [67, 60, 64, 69], // G4 C4 E4 A4
  ),
  TuningPreset(
    id: 'ukulele_low_g',
    instrument: TunerInstrument.ukulele,
    name: 'Low-G',
    midiNotes: const [55, 60, 64, 69], // G3 C4 E4 A4
  ),
]);

/// All presets belonging to [instrument].
List<TuningPreset> presetsForInstrument(TunerInstrument instrument) =>
    tunerPresets.where((p) => p.instrument == instrument).toList(growable: false);

/// The default (Standard) preset for [instrument].
TuningPreset defaultPresetFor(TunerInstrument instrument) =>
    tunerPresets.firstWhere((p) => p.instrument == instrument);

/// Looks up a preset by [id], falling back to the default preset for [fallbackInstrument].
TuningPreset presetById(String? id, {TunerInstrument fallbackInstrument = TunerInstrument.guitar}) {
  if (id != null) {
    for (final p in tunerPresets) {
      if (p.id == id) return p;
    }
  }
  return defaultPresetFor(fallbackInstrument);
}

/// Converts a MIDI note number to frequency in Hz for concert pitch [a4Hz].
double midiToHz(int midi, {double a4Hz = defaultTunerA4Hz}) =>
    a4Hz * math.pow(2.0, (midi - 69) / 12.0);

/// Converts a positive frequency [hz] to a continuous MIDI note number.
double hzToMidiFloat(double hz, {double a4Hz = defaultTunerA4Hz}) {
  if (!hz.isFinite || hz <= 0 || !a4Hz.isFinite || a4Hz <= 0) {
    throw ArgumentError('hz and a4Hz must be finite and positive');
  }
  // log difference instead of log(hz / a4Hz): the quotient of two extreme finite values can
  // underflow to 0 or overflow to Infinity
  return 69.0 + 12.0 * ((math.log(hz) - math.log(a4Hz)) / math.ln2);
}

/// Signed distance in cents from [targetHz] to [hz] (positive = sharp, negative = flat).
double centsBetween(double hz, double targetHz) {
  if (!hz.isFinite || hz <= 0 || !targetHz.isFinite || targetHz <= 0) {
    return 0.0;
  }
  return 1200.0 * ((math.log(hz) - math.log(targetHz)) / math.ln2);
}

/// Lowest and highest frequency (Hz) a tuner reading or concert pitch may have: far outside any
/// instrument, but an absurd reading (1e308, a denormal) never becomes a MIDI note thousands of
/// octaves away.
const double minTunerHz = 1.0;
const double maxTunerHz = 100000.0;

/// Whether [hz] is a finite frequency within [minTunerHz]..[maxTunerHz].
bool tunerHzInRange(double hz) => hz.isFinite && hz >= minTunerHz && hz <= maxTunerHz;

/// Formats a MIDI note number with scientific octave (e.g. `A4`, `H3`, `La4`).
String formatMidiNote(
  int midi, {
  NoteNaming naming = NoteNaming.standard,
  bool preferFlat = false,
}) {
  final pc = ((midi % 12) + 12) % 12;
  final oct = ((midi - pc) ~/ 12) - 1; // floored for notes below C-1
  final name = Note(pc, preferFlat: preferFlat).spell(preferFlat: preferFlat, naming: naming);
  return '$name$oct';
}

/// Result of matching a detected frequency [hz] against a [TuningPreset] or chromatic scale.
final class TunerMatch {
  const TunerMatch({
    required this.string,
    required this.hz,
    required this.targetHz,
    required this.cents,
    required this.gaugeCents,
    required this.detectedMidi,
    required this.direction,
    this.isChromatic = false,
  });

  /// Matched open string (either the nearest string, the user-locked string, or a synthetic
  /// chromatic note when [isChromatic] is `true`).
  final TunerString string;

  /// Measured frequency in Hz.
  final double hz;

  /// Target open-string (or nearest chromatic note) frequency in Hz.
  final double targetHz;

  /// Signed cents offset from [targetHz] (unclamped; e.g. `-120` = more than a semitone flat).
  final double cents;

  /// Cents clamped to `-50..+50` for analog gauge needle rendering.
  final double gaugeCents;

  /// Nearest chromatic MIDI note to [hz].
  final int detectedMidi;

  /// Flat / in-tune / sharp verdict against [inTuneToleranceCents].
  final TunerDirection direction;

  /// Whether this match was produced in Chromatic mode (not snapped to a preset string).
  final bool isChromatic;

  bool get inTune => direction == TunerDirection.inTune;
}

/// Evaluates a detected pitch [hz] directly against the nearest chromatic MIDI note
/// across the engine's full pitch range without snapping to preset strings.
TunerMatch? matchChromatic({
  required double hz,
  double a4Hz = defaultTunerA4Hz,
  bool preferFlat = false,
}) {
  if (!tunerHzInRange(hz) || !tunerHzInRange(a4Hz)) return null;
  final detectedMidi = hzToMidiFloat(hz, a4Hz: a4Hz).round();
  final targetHz = midiToHz(detectedMidi, a4Hz: a4Hz);
  final cents = centsBetween(hz, targetHz);
  final gaugeCents = cents.clamp(-50.0, 50.0);
  final direction = cents.abs() <= inTuneToleranceCents
      ? TunerDirection.inTune
      : (cents < 0 ? TunerDirection.flat : TunerDirection.sharp);

  return TunerMatch(
    string: TunerString(
      index: -1,
      stringNumber: 0,
      midi: detectedMidi,
      preferFlat: preferFlat,
    ),
    hz: hz,
    targetHz: targetHz,
    cents: cents,
    gaugeCents: gaugeCents,
    detectedMidi: detectedMidi,
    direction: direction,
    isChromatic: true,
  );
}

/// Matches a detected pitch [hz] to a string in [preset].
///
/// When [lockedIndex] is provided and in range, compares directly against that string
/// (manual string tuning mode). Otherwise picks the string with the smallest absolute
/// cent distance (auto-detect mode). Returns `null` if [hz] or [a4Hz] is outside
/// [minTunerHz]..[maxTunerHz].
TunerMatch? matchPresetString({
  required double hz,
  required TuningPreset preset,
  double a4Hz = defaultTunerA4Hz,
  int? lockedIndex,
}) {
  if (!tunerHzInRange(hz) || !tunerHzInRange(a4Hz) || preset.strings.isEmpty) return null;
  final TunerString target;
  if (lockedIndex != null && lockedIndex >= 0 && lockedIndex < preset.strings.length) {
    target = preset.strings[lockedIndex];
  } else {
    var best = preset.strings.first;
    var bestDist = centsBetween(hz, best.hz(a4Hz: a4Hz)).abs();
    for (var i = 1; i < preset.strings.length; i++) {
      final s = preset.strings[i];
      final d = centsBetween(hz, s.hz(a4Hz: a4Hz)).abs();
      if (d < bestDist) {
        best = s;
        bestDist = d;
      }
    }
    target = best;
  }

  final targetHz = target.hz(a4Hz: a4Hz);
  final cents = centsBetween(hz, targetHz);
  final gaugeCents = cents.clamp(-50.0, 50.0);
  final detectedMidi = hzToMidiFloat(hz, a4Hz: a4Hz).round();
  final direction = cents.abs() <= inTuneToleranceCents
      ? TunerDirection.inTune
      : (cents < 0 ? TunerDirection.flat : TunerDirection.sharp);

  return TunerMatch(
    string: target,
    hz: hz,
    targetHz: targetHz,
    cents: cents,
    gaugeCents: gaugeCents,
    detectedMidi: detectedMidi,
    direction: direction,
  );
}
