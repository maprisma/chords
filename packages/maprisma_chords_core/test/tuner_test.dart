import 'dart:math' as math;

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:test/test.dart';

void main() {
  group('Tuner presets & math', () {
    test('default presets cover Guitar (6), Violin (4), and Bass (4 & 5)', () {
      final g = defaultPresetFor(TunerInstrument.guitar);
      expect(g.strings.map((s) => s.label()).toList(), ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
      expect(g.strings.map((s) => s.stringNumber).toList(), [6, 5, 4, 3, 2, 1]);

      final v = defaultPresetFor(TunerInstrument.violin);
      expect(v.strings.map((s) => s.label()).toList(), ['G3', 'D4', 'A4', 'E5']);
      expect(v.strings.map((s) => s.stringNumber).toList(), [4, 3, 2, 1]);

      final b4 = defaultPresetFor(TunerInstrument.bass);
      expect(b4.strings.map((s) => s.label()).toList(), ['E1', 'A1', 'D2', 'G2']);

      final b5 = presetById('bass_standard_5');
      expect(b5.strings.map((s) => s.label()).toList(), ['B0', 'E1', 'A1', 'D2', 'G2']);
      expect(b5.strings.first.hz(), closeTo(30.8677, 0.01));
    });

    test('note naming conventions (letters, German H/B, solfège)', () {
      final g = defaultPresetFor(TunerInstrument.guitar);
      final bString = g.strings[4]; // B3
      expect(bString.label(naming: NoteNaming.standard), 'B3');
      expect(bString.label(naming: NoteNaming.german), 'H3');
      expect(bString.label(naming: NoteNaming.solfege), 'Si3');

      final eb = presetById('guitar_eb');
      expect(eb.strings[4].label(naming: NoteNaming.standard), 'Bb3');
      expect(eb.strings[4].label(naming: NoteNaming.german), 'B3');
      expect(eb.strings[4].label(naming: NoteNaming.solfege), 'Sib3');
    });

    test('midiToHz and hzToMidiFloat respect concert pitch A4', () {
      expect(midiToHz(69, a4Hz: 440.0), closeTo(440.0, 1e-6));
      expect(midiToHz(69, a4Hz: 442.0), closeTo(442.0, 1e-6));
      expect(midiToHz(40, a4Hz: 440.0), closeTo(82.4069, 0.001));
      expect(hzToMidiFloat(440.0, a4Hz: 440.0), closeTo(69.0, 1e-6));
      expect(hzToMidiFloat(442.0, a4Hz: 442.0), closeTo(69.0, 1e-6));
    });

    test('matchPresetString auto-detects nearest string and reports flat/inTune/sharp', () {
      final g = defaultPresetFor(TunerInstrument.guitar);

      // Exact A2 (110 Hz)
      final exact = matchPresetString(hz: 110.0, preset: g)!;
      expect(exact.string.index, 1);
      expect(exact.direction, TunerDirection.inTune);
      expect(exact.cents, closeTo(0.0, 0.01));
      expect(exact.inTune, isTrue);

      // 20 cents flat of E2
      final e2 = midiToHz(40);
      final flatHz = e2 * math.pow(2.0, -20.0 / 1200.0);
      final flat = matchPresetString(hz: flatHz, preset: g)!;
      expect(flat.string.index, 0);
      expect(flat.direction, TunerDirection.flat);
      expect(flat.cents, closeTo(-20.0, 0.05));

      // 15 cents sharp of Violin E5 at A4=442
      final v = defaultPresetFor(TunerInstrument.violin);
      final e5 = midiToHz(76, a4Hz: 442.0);
      final sharpHz = e5 * math.pow(2.0, 15.0 / 1200.0);
      final sharp = matchPresetString(hz: sharpHz, preset: v, a4Hz: 442.0)!;
      expect(sharp.string.index, 3);
      expect(sharp.direction, TunerDirection.sharp);
      expect(sharp.cents, closeTo(15.0, 0.05));
    });

    test('matchPresetString honours lockedIndex even when pitch is far away', () {
      final g = defaultPresetFor(TunerInstrument.guitar);
      // Playing A2 (110 Hz) while locked to low E2 (82.4 Hz) -> very sharp, gauge clamped to +50
      final locked = matchPresetString(hz: 110.0, preset: g, lockedIndex: 0)!;
      expect(locked.string.index, 0);
      expect(locked.direction, TunerDirection.sharp);
      expect(locked.cents, closeTo(500.0, 0.1));
      expect(locked.gaugeCents, 50.0);
    });

    test('matchPresetString rejects non-positive / non-finite Hz', () {
      final g = defaultPresetFor(TunerInstrument.guitar);
      expect(matchPresetString(hz: 0, preset: g), isNull);
      expect(matchPresetString(hz: -10, preset: g), isNull);
      expect(matchPresetString(hz: double.nan, preset: g), isNull);
      expect(matchPresetString(hz: double.infinity, preset: g), isNull);
    });

    test('Ukulele Standard (G4 C4 E4 A4) and Low-G (G3 C4 E4 A4) presets & tone mapping', () {
      expect(TunerInstrument.parse('ukulele'), TunerInstrument.ukulele);
      expect(TunerInstrument.ukulele.toneInstrument, 'guitar');
      final std = defaultPresetFor(TunerInstrument.ukulele);
      expect(std.id, 'ukulele_standard');
      expect(std.strings.map((s) => s.label()).toList(), ['G4', 'C4', 'E4', 'A4']);
      expect(std.strings.map((s) => s.stringNumber).toList(), [4, 3, 2, 1]);
      expect(std.strings.first.hz(), closeTo(392.0, 0.05));

      final lowG = presetById('ukulele_low_g');
      expect(lowG.instrument, TunerInstrument.ukulele);
      expect(lowG.strings.map((s) => s.label()).toList(), ['G3', 'C4', 'E4', 'A4']);
      expect(lowG.strings.first.hz(), closeTo(196.0, 0.05));
    });

    test('matchChromatic ignores readings outside 1 Hz-100 kHz (1.7.2 review port)', () {
      for (final hz in [1.7e308, 0.5, 5e-324, -1.0, double.nan, double.infinity, 100000.5]) {
        expect(matchChromatic(hz: hz), isNull, reason: '$hz');
      }
      expect(matchChromatic(hz: 440.0, a4Hz: 1e300), isNull);
      expect(matchChromatic(hz: 440.0, a4Hz: 0.5), isNull);
      expect(matchChromatic(hz: 440.0)!.detectedMidi, 69);
    });

    test('matchChromatic evaluates any pitch across 28..1400 Hz without snapping to presets', () {
      // Exact F#4 (MIDI 66, ~369.994 Hz)
      final fSharp4Hz = midiToHz(66, a4Hz: 440.0);
      final exact = matchChromatic(hz: fSharp4Hz)!;
      expect(exact.isChromatic, isTrue);
      expect(exact.detectedMidi, 66);
      expect(exact.direction, TunerDirection.inTune);
      expect(exact.cents, closeTo(0.0, 0.01));

      // 18 cents flat of C2 (MIDI 36)
      final c2Flat = midiToHz(36) * math.pow(2.0, -18.0 / 1200.0);
      final flat = matchChromatic(hz: c2Flat)!;
      expect(flat.detectedMidi, 36);
      expect(flat.direction, TunerDirection.flat);
      expect(flat.cents, closeTo(-18.0, 0.05));

      // 12 cents sharp of F6 (MIDI 89, ~1396.9 Hz) at A4=442
      final f6Sharp = midiToHz(89, a4Hz: 442.0) * math.pow(2.0, 12.0 / 1200.0);
      final sharp = matchChromatic(hz: f6Sharp, a4Hz: 442.0)!;
      expect(sharp.detectedMidi, 89);
      expect(sharp.direction, TunerDirection.sharp);
      expect(sharp.cents, closeTo(12.0, 0.05));

      expect(matchChromatic(hz: 0), isNull);
      expect(matchChromatic(hz: double.nan), isNull);
    });

    test('tunerDetectionRange computes instrument-appropriate bounds with 5-semitone headroom', () {
      final guitar = defaultPresetFor(TunerInstrument.guitar);
      final gRange = tunerDetectionRange(guitar);
      // E2=82.41 - 5 semitones ≈ 61.74 Hz (above 50 Hz mains hum!), E4=329.63 + 5 semitones ≈ 440 Hz.
      expect(gRange.minHz, closeTo(61.74, 0.1));
      expect(gRange.maxHz, closeTo(440.0, 0.1));

      // Re-entrant Ukulele Standard (G4 C4 E4 A4): lowest string is C4 (~261.6 Hz), highest is A4 (440 Hz).
      final uke = defaultPresetFor(TunerInstrument.ukulele);
      final uRange = tunerDetectionRange(uke);
      expect(uRange.minHz, closeTo(196.0, 0.2));
      expect(uRange.maxHz, closeTo(587.33, 0.2));

      // Chromatic mode uses the full engine range.
      final cRange = tunerDetectionRange(guitar, chromatic: true);
      expect(cRange.minHz, engineMinTunerHz);
      expect(cRange.maxHz, engineMaxTunerHz);
    });

    test('TunerStabilizer prevents E2/E4 flicker, holds brief dropouts, and tracks peg turns smoothly', () {
      final guitar = defaultPresetFor(TunerInstrument.guitar);
      final stab = TunerStabilizer();

      // 1. Out-of-band 50 Hz hum in Auto mode is ignored.
      expect(stab.update(hz: 50.0, rms: 0.05, clarity: 0.9, preset: guitar), isNull);

      // 2. Pluck high E4 (329.63 Hz) -> immediately animates string 5 (E4).
      final m1 = stab.update(hz: 329.63, rms: 0.08, clarity: 0.92, preset: guitar)!;
      expect(m1.string.index, 5);
      expect(m1.inTune, isTrue);

      // 3. Single or double sympathetic E2 glitch (82.41 Hz, 2400¢ jump without fresh pluck)
      // must NOT hijack E4!
      final g1 = stab.update(hz: 82.41, rms: 0.07, clarity: 0.90, preset: guitar)!;
      expect(g1.string.index, 5);
      final g2 = stab.update(hz: 82.41, rms: 0.07, clarity: 0.90, preset: guitar)!;
      expect(g2.string.index, 5);

      // Returning to E4 resets the pending glitch counter.
      final back = stab.update(hz: 329.50, rms: 0.06, clarity: 0.91, preset: guitar)!;
      expect(back.string.index, 5);

      // 4. Brief unvoiced dropout (1-2 frames while high E4 decays) holds E4 instead of flickering off.
      final d1 = stab.update(hz: null, rms: 0.01, clarity: 0.50, preset: guitar)!;
      expect(d1.string.index, 5);
      expect(stab.isHoldingDropout, isTrue);

      // 5. Switching intentionally to G3 (196.0 Hz) confirms in 2 frames and animates string 3 (G3).
      final s1 = stab.update(hz: 196.0, rms: 0.14, clarity: 0.94, preset: guitar)!;
      expect(s1.string.index, 5); // 1st frame confirms
      final s2 = stab.update(hz: 196.0, rms: 0.14, clarity: 0.95, preset: guitar)!;
      expect(s2.string.index, 3); // 2nd frame switches cleanly to G3!
      expect(stab.isHoldingDropout, isFalse);

      // 6. Extended silence clears the match back to idle.
      for (var i = 0; i < 4; i++) {
        expect(stab.update(hz: null, rms: 0.0, clarity: 0.0, preset: guitar), isNotNull);
      }
      expect(stab.update(hz: null, rms: 0.0, clarity: 0.0, preset: guitar), isNull);
    });
  });

  group('downbeatPhase', () {
    test('detects shifted downbeat phase from beats & downbeats', () {
      final beats = [0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0, 4.5];
      expect(downbeatPhase(beats, const [1.0, 3.0]), 1);
      expect(downbeatPhase(beats, const [1.51, 3.49]), 2);
      expect(downbeatPhase(beats, const []), 0);
      expect(downbeatPhase(const [], const [1.0]), 0);
    });
  });

  group('FakeEngine tuner & tone commands', () {
    test('tunerStart/Stop, playTone/stopTone, and events', () async {
      final engine = FakeEngine();
      final seen = <EngineEvent>[];
      final sub = engine.events.listen(seen.add);

      await engine.tunerStart(a4Hz: 442.0);
      expect(engine.tuning, isTrue);
      expect(engine.tunerA4Hz, 442.0);

      engine.emitTuner(hz: 442.0, midi: 69, cents: 0.0, clarity: 0.95, rms: 0.2);
      await engine.playTone(hz: 82.41, instrument: 'guitar', duration: 2.0);
      expect(engine.playingToneHz, 82.41);
      expect(engine.playingToneInstrument, 'guitar');

      await engine.stopTone();
      expect(engine.playingToneHz, isNull);

      await engine.tunerStop();
      expect(engine.tuning, isFalse);

      await Future<void>.delayed(Duration.zero);
      expect(seen.whereType<TunerEvent>().single.hz, 442.0);
      await sub.cancel();
      await engine.dispose();
    });

    test('validates bounds and busy rules on tunerStart and playTone', () async {
      final engine = FakeEngine();
      await expectLater(engine.tunerStart(a4Hz: 300.0), throwsRangeError);
      await expectLater(engine.playTone(hz: 10.0), throwsRangeError);
      await expectLater(engine.playTone(hz: 110.0, instrument: 'banjo'), throwsArgumentError);
      await expectLater(engine.playTone(hz: 110.0, duration: 99.0), throwsRangeError);

      await engine.tunerStart();
      await expectLater(
        engine.tunerStart(),
        throwsA(isA<EngineError>().having((e) => e.code, 'code', 'busy')),
      );
      await expectLater(
        engine.captureStart(destDir: '/tmp'),
        throwsA(isA<EngineError>().having((e) => e.code, 'code', 'busy')),
      );
      await engine.tunerStop();
      await engine.dispose();
    });
  });
}
