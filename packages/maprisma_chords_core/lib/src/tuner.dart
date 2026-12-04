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

/// Lowest and highest frequency (Hz) the Rust pitch detector supports.
const double engineMinTunerHz = 28.0;
const double engineMaxTunerHz = 1400.0;

/// Maximum cent distance from the nearest string accepted in Auto preset mode
/// before treating a pitch as out-of-band noise/harmonics (~5.5 semitones).
const double autoModeMaxCentsOff = 550.0;

/// Computes the recommended pitch-detection frequency bounds `[minHz, maxHz]`
/// for the engine given the active [preset], concert pitch [a4Hz], and whether
/// [chromatic] mode is enabled.
///
/// Gives 5 semitones of tuning headroom below the lowest string and above the
/// highest string in preset mode (blocking 50/60 Hz mains hum and high-order
/// harmonic octave jumps on Guitar/Violin/Ukulele), and the full engine range
/// in Chromatic mode.
({double minHz, double maxHz}) tunerDetectionRange(
  TuningPreset preset, {
  double a4Hz = defaultTunerA4Hz,
  bool chromatic = false,
}) {
  if (chromatic || preset.strings.isEmpty || !tunerHzInRange(a4Hz)) {
    return (minHz: engineMinTunerHz, maxHz: engineMaxTunerHz);
  }
  var lowHz = double.infinity;
  var highHz = 0.0;
  for (final s in preset.strings) {
    final hz = s.hz(a4Hz: a4Hz);
    if (hz < lowHz) lowHz = hz;
    if (hz > highHz) highHz = hz;
  }
  final factor = math.pow(2.0, 5.0 / 12.0).toDouble();
  final minHz = (lowHz / factor).clamp(engineMinTunerHz, engineMaxTunerHz - 1.0);
  final maxHz = (highHz * factor).clamp(minHz + 1.0, engineMaxTunerHz);
  return (minHz: minHz, maxHz: maxHz);
}

/// Stateful pitch & string stabilizer that turns raw 45 ms engine readings into
/// a rock-steady [TunerMatch]:
/// - rejects out-of-band pitches in Auto preset mode (> ±550¢ from every string);
/// - requires brief confirmation (2 frames, or 3 frames for octave/harmonic jumps
///   like E2 ↔ E4 without a fresh pluck onset) before switching away from an
///   already ringing string;
/// - applies median + adaptive exponential smoothing within the active string
///   (smooth when fine-tuning, instant when turning the peg fast);
/// - holds the last valid match across brief unvoiced dropouts (~180 ms) so
///   fast-decaying strings like high E4 do not flicker out mid-tuning.
final class TunerStabilizer {
  TunerStabilizer({this.maxUnvoicedHold = 4});

  /// Consecutive unvoiced frames to bridge before clearing to idle.
  final int maxUnvoicedHold;

  String? _configKey;
  int? _activeKey;
  int? _pendingKey;
  int _pendingCount = 0;
  int _unvoicedCount = 0;
  double? _smoothedHz;
  double _lastRms = 0.0;
  TunerMatch? _lastMatch;
  final List<double> _hzWindow = <double>[];

  /// The current stabilized match, or `null` when idle/silent.
  TunerMatch? get currentMatch => _lastMatch;

  /// True while bridging a brief unvoiced dropout (1..[maxUnvoicedHold] frames).
  bool get isHoldingDropout => _lastMatch != null && _unvoicedCount > 0;

  /// Clears all stabilization state (call on stop, mic suppression, or mode change).
  void reset() {
    _activeKey = null;
    _pendingKey = null;
    _pendingCount = 0;
    _unvoicedCount = 0;
    _smoothedHz = null;
    _lastRms = 0.0;
    _lastMatch = null;
    _hzWindow.clear();
  }

  /// Processes one live reading (or an unvoiced frame when [hz] is `null`).
  TunerMatch? update({
    required double? hz,
    required double rms,
    required double clarity,
    required TuningPreset preset,
    double a4Hz = defaultTunerA4Hz,
    bool chromatic = false,
    int? lockedIndex,
  }) {
    final cfg = '${preset.id}|$a4Hz|$chromatic|$lockedIndex';
    if (_configKey != cfg) {
      _configKey = cfg;
      reset();
    }

    if (hz == null || !tunerHzInRange(hz)) {
      return _handleUnvoiced();
    }

    final raw = chromatic
        ? matchChromatic(hz: hz, a4Hz: a4Hz)
        : matchPresetString(hz: hz, preset: preset, a4Hz: a4Hz, lockedIndex: lockedIndex);
    if (raw == null) {
      return _handleUnvoiced();
    }

    // In Auto preset mode, ignore stray pitches far outside the instrument's strings.
    if (!chromatic && lockedIndex == null && raw.cents.abs() > autoModeMaxCentsOff) {
      return _handleUnvoiced();
    }

    final rawKey = chromatic ? raw.detectedMidi : raw.string.index;
    final wasHoldingDropout = _unvoicedCount > 0;

    if (_activeKey == null) {
      _commitSwitch(rawKey, hz);
    } else if (rawKey == _activeKey) {
      _pendingKey = null;
      _pendingCount = 0;
      _updatePitch(hz);
    } else {
      // Candidate switch to a different string/note: apply hysteresis so a single
      // transient or harmonic glitch never hijacks the guitar string animation.
      final freshOnset = wasHoldingDropout && _unvoicedCount >= 2 || (rms > _lastRms * 1.6 && rms >= 0.015);
      final isHarmonicJump = !chromatic && lockedIndex == null && _isHarmonicJump(hz);
      final needed = (isHarmonicJump && !freshOnset) ? 3 : 2;
      if (_pendingKey == rawKey) {
        _pendingCount++;
      } else {
        _pendingKey = rawKey;
        _pendingCount = 1;
      }
      if (_pendingCount >= needed) {
        _commitSwitch(rawKey, hz);
      } else {
        // Hold the active string while confirming whether the switch is real.
        return _lastMatch;
      }
    }

    _unvoicedCount = 0;
    _lastRms = rms;
    final outHz = _smoothedHz ?? hz;
    final stabilized = chromatic
        ? matchChromatic(hz: outHz, a4Hz: a4Hz)
        : matchPresetString(
            hz: outHz,
            preset: preset,
            a4Hz: a4Hz,
            lockedIndex: lockedIndex ?? _activeKey,
          );
    _lastMatch = stabilized;
    return stabilized;
  }

  TunerMatch? _handleUnvoiced() {
    _pendingKey = null;
    _pendingCount = 0;
    if (_lastMatch != null && _unvoicedCount < maxUnvoicedHold) {
      _unvoicedCount++;
      return _lastMatch;
    }
    reset();
    return null;
  }

  void _commitSwitch(int key, double hz) {
    _activeKey = key;
    _pendingKey = null;
    _pendingCount = 0;
    _hzWindow
      ..clear()
      ..add(hz);
    _smoothedHz = hz;
  }

  void _updatePitch(double hz) {
    final prev = _smoothedHz;
    if (prev == null) {
      _hzWindow
        ..clear()
        ..add(hz);
      _smoothedHz = hz;
      return;
    }
    final deltaCents = centsBetween(hz, prev).abs();
    if (deltaCents >= 15.0) {
      // Fast peg turn or large shift: track immediately without lag.
      _hzWindow
        ..clear()
        ..add(hz);
      _smoothedHz = hz;
      return;
    }
    _hzWindow.add(hz);
    if (_hzWindow.length > 5) _hzWindow.removeAt(0);
    final sorted = List<double>.of(_hzWindow)..sort();
    final mid = sorted.length ~/ 2;
    final medianHz = sorted.length.isOdd ? sorted[mid] : 0.5 * (sorted[mid - 1] + sorted[mid]);
    _smoothedHz = prev * 0.45 + medianHz * 0.55;
  }

  bool _isHarmonicJump(double hz) {
    final prev = _smoothedHz;
    if (prev == null || prev <= 0) return false;
    final diff = centsBetween(hz, prev).abs();
    // Octave (~1200¢), twelfth (~1902¢, e.g. E2↔B3 or A2↔E4), or two octaves (~2400¢, E2↔E4).
    return (diff >= 1100.0 && diff <= 1300.0) ||
        (diff >= 1820.0 && diff <= 1980.0) ||
        (diff >= 2300.0 && diff <= 2500.0);
  }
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
