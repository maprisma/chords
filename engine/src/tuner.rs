//! Instrument tuner: pitch of the microphone signal, live.
//!
//! Split like `capture.rs`, so the logic is testable without PipeWire:
//! - [`PitchDetector`]: pure YIN pitch detector (de Cheveigné & Kawahara
//!   2002) over a rolling window (4096 samples at 48 kHz ≈ 85.3 ms) with
//!   silence and clarity gates and `midi`/`cents` relative to `a4_hz`;
//! - [`TunerMeter`]: feeds the detector with interleaved blocks and yields a
//!   [`Reading`] every ~45 ms of audio;
//! - [`run_session`]: the session thread loop between a
//!   [`capture::Backend`](crate::capture::Backend) (the PipeWire microphone
//!   for real, a synthetic one in tests) and a [`TunerSink`].

use crate::capture::{Backend, Format};
use rustfft::num_complex::Complex;
use rustfft::{Fft, FftPlanner};
use serde_json::{Value, json};
use std::sync::Arc;
use std::sync::mpsc::{Receiver, RecvTimeoutError, TryRecvError};
use std::time::Duration;

/// Window length in seconds: 4096 samples at 48 kHz.
pub const WINDOW_SECONDS: f64 = 4096.0 / 48000.0;
/// Lowest detectable fundamental (5-string bass B0 = 30.87 Hz).
pub const MIN_HZ: f64 = 28.0;
/// Highest detectable fundamental (violin E5 = 659.25 Hz and well above).
pub const MAX_HZ: f64 = 1400.0;
/// RMS below this counts as silence (no pitch).
pub const SILENCE_RMS: f64 = 0.002;
/// Readings with a lower clarity (1 − CMND minimum) report no pitch.
pub const MIN_CLARITY: f64 = 0.72;
/// YIN absolute threshold: the first CMND dip below it is the period.
const YIN_THRESHOLD: f64 = 0.15;
/// Reading interval (~22 readings per second).
pub const READING_SECONDS: f64 = 0.045;
pub const DEFAULT_A4_HZ: f64 = 440.0;
pub const MIN_A4_HZ: f64 = 415.0;
pub const MAX_A4_HZ: f64 = 466.0;

fn round_to(x: f64, decimals: i32) -> f64 {
    let f = 10f64.powi(decimals);
    let r = (x * f).round() / f;
    // No `-0.0` in the JSON (e.g. cents of −0.04).
    if r == 0.0 { 0.0 } else { r }
}

/// One tuner reading. `hz`, `midi` and `cents` are `None` when the signal is
/// silent or not clearly pitched.
#[derive(Clone, Debug, PartialEq)]
pub struct Reading {
    pub hz: Option<f64>,
    pub midi: Option<i32>,
    pub cents: Option<f64>,
    pub clarity: f64,
    pub rms: f64,
}

impl Reading {
    fn unpitched(clarity: f64, rms: f64) -> Self {
        Reading { hz: None, midi: None, cents: None, clarity: round_to(clarity.clamp(0.0, 1.0), 3), rms: round_to(rms.clamp(0.0, 1.0), 3) }
    }

    /// The `tuner` event fields.
    pub fn to_json(&self) -> Value {
        json!({"hz": self.hz, "midi": self.midi, "cents": self.cents, "clarity": self.clarity, "rms": self.rms})
    }
}

/// Nearest MIDI note and the offset from it in cents (−50…+50, one decimal).
pub fn midi_and_cents(hz: f64, a4_hz: f64) -> (i32, f64) {
    let midi_float = 69.0 + 12.0 * (hz / a4_hz).log2();
    let midi = midi_float.round() as i32;
    let cents = round_to(((midi_float - midi as f64) * 100.0).clamp(-50.0, 50.0), 1);
    (midi, cents)
}

/// YIN pitch detector over a rolling mono window.
pub struct PitchDetector {
    rate: u32,
    a4_hz: f64,
    ring: Vec<f32>,
    /// Next write index in `ring`.
    head: usize,
    filled: usize,
    tau_min: usize,
    tau_max: usize,
    fft_len: usize,
    fft: Arc<dyn Fft<f64>>,
    ifft: Arc<dyn Fft<f64>>,
    // Scratch buffers (no allocation per reading).
    frame: Vec<f64>,
    spec_a: Vec<Complex<f64>>,
    spec_b: Vec<Complex<f64>>,
    fft_scratch: Vec<Complex<f64>>,
    prefix: Vec<f64>,
    diff: Vec<f64>,
    cmnd: Vec<f64>,
}

impl PitchDetector {
    /// A detector for `rate` (the window is [`WINDOW_SECONDS`] long:
    /// 4096 samples at 48 kHz). `a4_hz` is clamped to 415…466.
    pub fn new(rate: u32, a4_hz: f64) -> Self {
        let rate = rate.max(4000);
        let window = ((rate as f64 * WINDOW_SECONDS).round() as usize).max(64);
        let tau_max = ((rate as f64 / MIN_HZ).ceil() as usize).min(window / 2);
        let tau_min = ((rate as f64 / MAX_HZ).floor() as usize).max(2);
        let fft_len = (2 * window).next_power_of_two();
        let mut planner = FftPlanner::new();
        let fft = planner.plan_fft_forward(fft_len);
        let ifft = planner.plan_fft_inverse(fft_len);
        let scratch_len = fft.get_inplace_scratch_len().max(ifft.get_inplace_scratch_len());
        PitchDetector {
            rate,
            a4_hz: a4_hz.clamp(MIN_A4_HZ, MAX_A4_HZ),
            ring: vec![0.0; window],
            head: 0,
            filled: 0,
            tau_min,
            tau_max,
            fft_len,
            fft,
            ifft,
            frame: vec![0.0; window],
            spec_a: vec![Complex::default(); fft_len],
            spec_b: vec![Complex::default(); fft_len],
            fft_scratch: vec![Complex::default(); scratch_len],
            prefix: vec![0.0; window + 1],
            diff: vec![0.0; tau_max + 2],
            cmnd: vec![0.0; tau_max + 2],
        }
    }

    #[cfg(test)]
    pub fn window(&self) -> usize {
        self.ring.len()
    }

    #[cfg(test)]
    pub fn a4_hz(&self) -> f64 {
        self.a4_hz
    }

    /// Append mono samples (non-finite ones count as 0).
    pub fn push(&mut self, samples: &[f32]) {
        let n = self.ring.len();
        for &s in samples {
            self.ring[self.head] = if s.is_finite() { s } else { 0.0 };
            self.head = (self.head + 1) % n;
        }
        self.filled = (self.filled + samples.len()).min(n);
    }

    /// Analyse the current window.
    pub fn analyze(&mut self) -> Reading {
        let n = self.ring.len();
        // Oldest sample first; only the filled part counts.
        let start = (self.head + n - self.filled) % n;
        for i in 0..self.filled {
            self.frame[i] = self.ring[(start + i) % n] as f64;
        }
        let len = self.filled;
        if len == 0 {
            return Reading::unpitched(0.0, 0.0);
        }
        let mean = self.frame[..len].iter().sum::<f64>() / len as f64;
        let rms = (self.frame[..len].iter().map(|x| (x - mean) * (x - mean)).sum::<f64>() / len as f64).sqrt();
        if rms < SILENCE_RMS || len < n {
            return Reading::unpitched(0.0, rms);
        }
        for x in &mut self.frame[..n] {
            *x -= mean;
        }
        match self.yin() {
            Some((tau, cmnd_min)) => {
                let clarity = (1.0 - cmnd_min).clamp(0.0, 1.0);
                let hz = self.rate as f64 / tau;
                if clarity < MIN_CLARITY || !(MIN_HZ * 0.97..=MAX_HZ * 1.03).contains(&hz) {
                    return Reading::unpitched(clarity, rms);
                }
                let (midi, cents) = midi_and_cents(hz, self.a4_hz);
                Reading {
                    hz: Some(round_to(hz, 2)),
                    midi: Some(midi),
                    cents: Some(cents),
                    clarity: round_to(clarity, 3),
                    rms: round_to(rms.min(1.0), 3),
                }
            }
            None => Reading::unpitched(0.0, rms),
        }
    }

    /// YIN on `frame`: the period in samples (sub-sample) and its CMND value.
    fn yin(&mut self) -> Option<(f64, f64)> {
        let n = self.ring.len();
        let w = n - self.tau_max; // integration window
        let x = &self.frame[..n];
        // r(τ) = Σ_{j<w} x_j · x_{j+τ} by FFT cross-correlation (no wrap: j+τ < n ≤ fft_len/2).
        for (i, c) in self.spec_a.iter_mut().enumerate() {
            *c = Complex::new(if i < w { x[i] } else { 0.0 }, 0.0);
        }
        for (i, c) in self.spec_b.iter_mut().enumerate() {
            *c = Complex::new(if i < n { x[i] } else { 0.0 }, 0.0);
        }
        self.fft.process_with_scratch(&mut self.spec_a, &mut self.fft_scratch);
        self.fft.process_with_scratch(&mut self.spec_b, &mut self.fft_scratch);
        for (a, b) in self.spec_a.iter_mut().zip(&self.spec_b) {
            *a = a.conj() * b;
        }
        self.ifft.process_with_scratch(&mut self.spec_a, &mut self.fft_scratch);
        let scale = 1.0 / self.fft_len as f64;
        // Energies of the shifted windows from prefix sums of squares.
        self.prefix[0] = 0.0;
        for i in 0..n {
            self.prefix[i + 1] = self.prefix[i] + x[i] * x[i];
        }
        let e0 = self.prefix[w];
        let tau_max = self.tau_max;
        self.diff[0] = 0.0;
        for tau in 1..=tau_max {
            let et = self.prefix[tau + w] - self.prefix[tau];
            self.diff[tau] = (e0 + et - 2.0 * self.spec_a[tau].re * scale).max(0.0);
        }
        // Cumulative mean normalized difference.
        self.cmnd[0] = 1.0;
        let mut running = 0.0;
        for tau in 1..=tau_max {
            running += self.diff[tau];
            self.cmnd[tau] = if running > 0.0 { self.diff[tau] * tau as f64 / running } else { 1.0 };
        }
        // Absolute threshold: first dip below it, then walk down to its minimum.
        let mut best: Option<usize> = None;
        let mut tau = self.tau_min;
        while tau < tau_max {
            if self.cmnd[tau] < YIN_THRESHOLD {
                while tau + 1 < tau_max && self.cmnd[tau + 1] < self.cmnd[tau] {
                    tau += 1;
                }
                best = Some(tau);
                break;
            }
            tau += 1;
        }
        // Otherwise the global minimum (the clarity gate decides).
        let tau = match best {
            Some(t) => t,
            None => (self.tau_min..tau_max).min_by(|a, b| self.cmnd[*a].total_cmp(&self.cmnd[*b]))?,
        };
        let cmnd_min = self.cmnd[tau];
        // Parabolic interpolation on the raw difference function.
        let refined = if tau > 1 && tau < tau_max {
            let (a, b, c) = (self.diff[tau - 1], self.diff[tau], self.diff[tau + 1]);
            tau as f64 + parabolic_offset(a, b, c)
        } else {
            tau as f64
        };
        Some((refined, cmnd_min))
    }
}

/// Sub-sample offset of the minimum of the parabola through (−1, a), (0, b),
/// (1, c). Only for a true local minimum (convex, `b` lowest); otherwise 0,
/// as a concave fit would push the estimate away from the minimum.
fn parabolic_offset(a: f64, b: f64, c: f64) -> f64 {
    let den = a - 2.0 * b + c;
    if den > 1e-12 && a >= b && c >= b { (0.5 * (a - c) / den).clamp(-0.5, 0.5) } else { 0.0 }
}

/// Feeds a detector with interleaved blocks; a reading every ~45 ms of audio.
pub struct TunerMeter {
    detector: PitchDetector,
    channels: usize,
    hop: usize,
    since: usize,
    mono: Vec<f32>,
}

impl TunerMeter {
    pub fn new(format: Format, a4_hz: f64) -> Self {
        TunerMeter {
            detector: PitchDetector::new(format.rate, a4_hz),
            channels: format.channels.max(1),
            hop: ((format.rate as f64 * READING_SECONDS).round() as usize).max(1),
            since: 0,
            mono: Vec::new(),
        }
    }

    /// Feed interleaved samples; returns the readings that became due.
    pub fn push(&mut self, block: &[f32]) -> Vec<Reading> {
        let ch = self.channels;
        self.mono.clear();
        self.mono.extend(block.chunks_exact(ch).map(|f| f.iter().sum::<f32>() / ch as f32));
        let mut out = Vec::new();
        let mut at = 0;
        while at < self.mono.len() {
            let take = (self.hop - self.since).min(self.mono.len() - at);
            self.detector.push(&self.mono[at..at + take]);
            at += take;
            self.since += take;
            if self.since >= self.hop {
                self.since = 0;
                out.push(self.detector.analyze());
            }
        }
        out
    }
}

/// Why a tuner session ended by itself.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TunerStop {
    SourceEnded,
    Error,
}

impl TunerStop {
    pub fn as_str(self) -> &'static str {
        match self {
            TunerStop::SourceEnded => "source_ended",
            TunerStop::Error => "error",
        }
    }
}

/// What a tuner session reports.
pub trait TunerSink: Send {
    fn reading(&self, r: &Reading);
    /// The source ended without `tuner_stop`.
    fn stopped(&self, reason: TunerStop);
}

/// Run one tuner session until a stop message (or the sender is dropped),
/// or until the source ends (blocking; call on its own thread). `blocks` is
/// the receiving end the already started `backend` writes to.
pub fn run_session(
    mut backend: Box<dyn Backend>,
    blocks: Receiver<Vec<f32>>,
    format: Format,
    a4_hz: f64,
    ctl: &Receiver<()>,
    sink: &dyn TunerSink,
) {
    let mut meter = TunerMeter::new(format, a4_hz);
    loop {
        match ctl.try_recv() {
            Ok(()) | Err(TryRecvError::Disconnected) => {
                backend.stop();
                return;
            }
            Err(TryRecvError::Empty) => {}
        }
        match blocks.recv_timeout(Duration::from_millis(20)) {
            Ok(b) => {
                for r in meter.push(&b) {
                    sink.reading(&r);
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                backend.stop();
                sink.stopped(TunerStop::SourceEnded);
                return;
            }
        }
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use crate::tone::{Instrument, karplus_strong, synthesize};
    use std::f64::consts::PI;

    const RATE: u32 = 48000;

    pub fn sine(hz: f64, secs: f64, rate: u32, amp: f64) -> Vec<f32> {
        (0..(secs * rate as f64) as usize)
            .map(|i| (amp * (2.0 * PI * hz * i as f64 / rate as f64).sin()) as f32)
            .collect()
    }

    /// Plucked string with a harmonic-rich spectrum (guitar / bass voice).
    fn plucked(hz: f64, secs: f64) -> Vec<f32> {
        karplus_strong(hz, secs, RATE, 0.5, 4.0, false, 7)
    }

    /// Pitch of `x` read over the window ending at `at` seconds.
    pub fn detect_at(x: &[f32], rate: u32, at: f64, a4: f64) -> Reading {
        let mut d = PitchDetector::new(rate, a4);
        let end = ((at * rate as f64) as usize).min(x.len());
        let start = end.saturating_sub(d.window());
        d.push(&x[start..end]);
        d.analyze()
    }

    fn cents_off(hz: f64, target: f64) -> f64 {
        1200.0 * (hz / target).log2()
    }

    fn assert_pitch(x: &[f32], target: f64, what: &str) {
        for at in [0.3, 0.6, 1.0] {
            let r = detect_at(x, RATE, at, 440.0);
            let hz = r.hz.unwrap_or_else(|| panic!("{what} at {at}s: no pitch ({r:?})"));
            let off = cents_off(hz, target);
            assert!(off.abs() <= 2.5, "{what} at {at}s: {hz} Hz is {off:.2} cents from {target}");
            assert!(r.clarity >= MIN_CLARITY, "{what}: clarity {}", r.clarity);
        }
    }

    const NOTES: [(&str, f64); 9] = [
        ("bass B0", 30.87),
        ("bass E1", 41.20),
        ("guitar E2", 82.41),
        ("guitar A2", 110.0),
        ("guitar G3", 196.0),
        ("guitar B3", 246.94),
        ("guitar E4", 329.63),
        ("violin A4", 440.0),
        ("violin E5", 659.25),
    ];

    /// A fast decay (−26 dB/s) does not pull the reading off the note.
    #[test]
    fn decaying_notes_stay_on_pitch() {
        for (name, hz) in NOTES {
            let x: Vec<f32> = (0..72000)
                .map(|i| {
                    let t = i as f64 / RATE as f64;
                    ((-3.0 * t).exp() * 0.8 * (2.0 * PI * hz * t).sin()) as f32
                })
                .collect();
            assert_pitch(&x, hz, &format!("decaying {name}"));
        }
    }

    #[test]
    fn window_and_range_match_the_spec() {
        let d = PitchDetector::new(RATE, 440.0);
        assert_eq!(d.window(), 4096);
        assert_eq!(d.tau_max, (48000.0f64 / 28.0).ceil() as usize);
        assert_eq!(d.tau_min, (48000.0f64 / 1400.0).floor() as usize);
    }

    #[test]
    fn sines_across_bass_guitar_and_violin() {
        for (name, hz) in NOTES {
            assert_pitch(&sine(hz, 1.2, RATE, 0.5), hz, &format!("sine {name}"));
        }
    }

    #[test]
    fn plucked_strings_across_bass_guitar_and_violin() {
        for (name, hz) in NOTES {
            assert_pitch(&plucked(hz, 1.2), hz, &format!("plucked {name}"));
        }
    }

    #[test]
    fn reference_tones_are_detected_on_pitch() {
        for inst in [Instrument::Guitar, Instrument::Bass, Instrument::Violin] {
            for (name, hz) in NOTES {
                let x = synthesize(inst, hz, 1.2, RATE);
                // Violin: before the vibrato sets in (and averaged over it below).
                let at = if inst == Instrument::Violin { 0.24 } else { 0.6 };
                let r = detect_at(&x, RATE, at, 440.0);
                let got = r.hz.unwrap_or_else(|| panic!("{inst:?} {name}: no pitch {r:?}"));
                let off = cents_off(got, hz);
                assert!(off.abs() <= 2.5, "{inst:?} {name}: {got} Hz is {off:.2} cents off");
            }
        }
    }

    #[test]
    fn violin_vibrato_averages_to_the_note() {
        let x = synthesize(Instrument::Violin, 440.0, 2.0, RATE);
        let mut meter = TunerMeter::new(Format { rate: RATE, channels: 1 }, 440.0);
        let readings = meter.push(&x[(0.6 * RATE as f64) as usize..(1.8 * RATE as f64) as usize]);
        let cents: Vec<f64> = readings.iter().filter_map(|r| r.cents).collect();
        assert!(cents.len() >= 15, "{} readings", cents.len());
        let mean = cents.iter().sum::<f64>() / cents.len() as f64;
        assert!(mean.abs() <= 2.5, "mean {mean}");
        // ±4 cent vibrato, smoothed by the window.
        assert!(cents.iter().all(|c| c.abs() <= 6.0), "{cents:?}");
    }

    #[test]
    fn detuned_strings_report_cents() {
        // E2 +18 cents, A2 −25 cents (sine and plucked).
        for (base, off) in [(82.41f64, 18.0f64), (110.0, -25.0), (329.63, 18.0), (440.0, -25.0)] {
            let hz = base * 2f64.powf(off / 1200.0);
            for x in [sine(hz, 1.0, RATE, 0.4), plucked(hz, 1.0)] {
                let r = detect_at(&x, RATE, 0.6, 440.0);
                let (midi, exact) = (r.midi.unwrap(), r.cents.unwrap());
                assert_eq!(midi, midi_and_cents(base, 440.0).0, "{base} {off}");
                // `base` itself is a rounded frequency: compare to its own offset.
                let want = off + midi_and_cents(base, 440.0).1;
                assert!((exact - want).abs() <= 2.5, "{base} {off}: cents {exact} want {want}");
            }
        }
    }

    #[test]
    fn alternate_a4_reference() {
        // A4 at 442 Hz: a 442 Hz tone is A4 ±0, 440 Hz is about −7.9 cents.
        let r = detect_at(&sine(442.0, 1.0, RATE, 0.5), RATE, 0.5, 442.0);
        assert_eq!(r.midi, Some(69));
        assert!(r.cents.unwrap().abs() <= 2.5, "{r:?}");
        let r = detect_at(&sine(440.0, 1.0, RATE, 0.5), RATE, 0.5, 442.0);
        assert_eq!(r.midi, Some(69));
        assert!((r.cents.unwrap() + 7.85).abs() <= 2.5, "{r:?}");
        // E2 on a 442 reference.
        let e2 = 442.0 * 2f64.powf((40.0 - 69.0) / 12.0);
        let r = detect_at(&plucked(e2, 1.0), RATE, 0.6, 442.0);
        assert_eq!(r.midi, Some(40));
        assert!(r.cents.unwrap().abs() <= 2.5, "{r:?}");
        // a4_hz is clamped to 415…466.
        assert_eq!(PitchDetector::new(RATE, 300.0).a4_hz(), MIN_A4_HZ);
        assert_eq!(PitchDetector::new(RATE, 500.0).a4_hz(), MAX_A4_HZ);
    }

    #[test]
    fn silence_and_noise_are_rejected() {
        let r = detect_at(&vec![0.0; 8192], RATE, 0.15, 440.0);
        assert_eq!((r.hz, r.midi, r.cents), (None, None, None));
        assert_eq!(r.rms, 0.0);
        // Very quiet tone: below the silence gate.
        let r = detect_at(&sine(110.0, 0.5, RATE, 0.0015), RATE, 0.4, 440.0);
        assert_eq!(r.hz, None, "{r:?}");
        // White noise (deterministic LCG).
        let mut seed = 0x1234_5678u32;
        let noise: Vec<f32> = (0..RATE as usize)
            .map(|_| {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                ((seed >> 8) as f32 / (1u32 << 24) as f32 * 2.0 - 1.0) * 0.3
            })
            .collect();
        for at in [0.2, 0.5, 0.9] {
            let r = detect_at(&noise, RATE, at, 440.0);
            assert_eq!((r.hz, r.midi, r.cents), (None, None, None), "{r:?}");
            assert!(r.clarity < MIN_CLARITY && r.rms > 0.1, "{r:?}");
        }
        // Non-finite samples are treated as silence.
        let mut d = PitchDetector::new(RATE, 440.0);
        d.push(&vec![f32::NAN; 4096]);
        assert_eq!(d.analyze().hz, None);
    }

    #[test]
    fn readings_are_rounded() {
        let r = detect_at(&sine(196.0 * 1.003, 1.0, RATE, 0.5), RATE, 0.5, 440.0);
        let hz = r.hz.unwrap();
        assert_eq!(hz, round_to(hz, 2));
        assert_eq!(r.cents.unwrap(), round_to(r.cents.unwrap(), 1));
        assert_eq!(r.clarity, round_to(r.clarity, 3));
        assert_eq!(r.rms, round_to(r.rms, 3));
        assert!((r.rms - 0.354).abs() < 0.01, "{r:?}");
        let v = r.to_json();
        assert_eq!(v["midi"], json!(55));
        let silent = Reading::unpitched(0.1234, 0.0);
        assert_eq!(silent.to_json(), json!({"hz": null, "midi": null, "cents": null, "clarity": 0.123, "rms": 0.0}));
    }

    #[test]
    fn midi_and_cents_math() {
        assert_eq!(midi_and_cents(440.0, 440.0), (69, 0.0));
        assert_eq!(midi_and_cents(82.40689, 440.0), (40, 0.0));
        let (m, c) = midi_and_cents(440.0 * 2f64.powf(0.49 / 12.0), 440.0);
        assert_eq!((m, c), (69, 49.0));
        let (m, c) = midi_and_cents(440.0 * 2f64.powf(-0.123 / 12.0), 440.0);
        assert_eq!((m, c), (69, -12.3));
        assert_eq!(midi_and_cents(415.0, 415.0), (69, 0.0));
    }

    #[test]
    fn no_negative_zero_in_readings() {
        for x in [-0.0, -0.04, -0.0004, -1e-12] {
            let r = round_to(x, 1);
            assert!(r == 0.0 && r.is_sign_positive(), "{x} → {r:?}");
        }
        assert_eq!(round_to(-0.06, 1), -0.1);
        // Just below the note: cents round to +0.0, serialized as 0.0, not -0.0.
        let (m, c) = midi_and_cents(440.0 * 2f64.powf(-0.0004 / 12.0), 440.0);
        assert_eq!(m, 69);
        assert!(c.is_sign_positive(), "{c:?}");
        let r = Reading { hz: Some(440.0), midi: Some(m), cents: Some(c), clarity: 1.0, rms: round_to(-0.0, 3) };
        let s = r.to_json().to_string();
        assert!(!s.contains("-0"), "{s}");
    }

    #[test]
    fn parabolic_refinement_only_at_a_true_minimum() {
        // Convex with `b` lowest: the vertex (offset toward the lower neighbour).
        assert!((parabolic_offset(2.0, 1.0, 2.0)).abs() < 1e-12);
        assert!((parabolic_offset(3.0, 1.0, 2.0) - 0.1666666).abs() < 1e-6);
        assert!((parabolic_offset(2.0, 1.0, 3.0) + 0.1666666).abs() < 1e-6);
        // Within half a sample of the integer minimum.
        assert!(parabolic_offset(1.0, 1.0, 1e6).abs() <= 0.5);
        // Concave (den < 0): a vertex would be a maximum, pushing the period
        // away from the minimum.
        assert_eq!(parabolic_offset(1.0, 2.0, 1.5), 0.0);
        // Convex but `b` is not the lowest of the three (minimum outside the triple).
        assert_eq!(parabolic_offset(1.0, 2.0, 4.0), 0.0);
        assert_eq!(parabolic_offset(4.0, 2.0, 1.0), 0.0);
        // Flat.
        assert_eq!(parabolic_offset(1.0, 1.0, 1.0), 0.0);
    }

    #[test]
    fn meter_reads_every_45_ms_and_downmixes() {
        let mono = sine(110.0, 1.0, RATE, 0.5);
        let stereo: Vec<f32> = mono.iter().flat_map(|v| [*v, *v]).collect();
        let mut m = TunerMeter::new(Format { rate: RATE, channels: 2 }, 440.0);
        let mut readings = Vec::new();
        for block in stereo.chunks(2 * 1000) {
            readings.extend(m.push(block));
        }
        // 1 s / 45 ms = 22 readings; the first ones (window not full) have no pitch.
        assert_eq!(readings.len(), 22);
        assert_eq!(readings[0].hz, None);
        let last = readings.last().unwrap();
        assert!((cents_off(last.hz.unwrap(), 110.0)).abs() <= 2.5, "{last:?}");
        assert_eq!(last.midi, Some(45));
    }

    #[test]
    fn other_rates_work_too() {
        for rate in [8000u32, 44100] {
            let x = sine(110.0, 1.0, rate, 0.5);
            let r = detect_at(&x, rate, 0.8, 440.0);
            assert!(cents_off(r.hz.unwrap(), 110.0).abs() <= 2.5, "{rate}: {r:?}");
        }
    }

    // ---------------------------------------------------------------- session

    use crate::capture::tests::FakeBackend;
    use std::sync::Mutex;
    use std::sync::mpsc;

    #[derive(Default)]
    struct Log(Mutex<Vec<Reading>>, Mutex<Vec<TunerStop>>);
    impl TunerSink for Log {
        fn reading(&self, r: &Reading) {
            self.0.lock().unwrap().push(r.clone());
        }
        fn stopped(&self, reason: TunerStop) {
            self.1.lock().unwrap().push(reason);
        }
    }

    #[test]
    fn session_reads_then_reports_source_end() {
        let f = Format { rate: RATE, channels: 1 };
        let x = sine(246.94, 0.5, RATE, 0.5);
        let script: Vec<Vec<f32>> = x.chunks(1024).map(<[f32]>::to_vec).collect();
        let mut be = Box::new(FakeBackend::new(script, f, Duration::from_millis(0)));
        let (tx, rx) = mpsc::sync_channel(64);
        be.start(tx).unwrap();
        let (_ctl_tx, ctl_rx) = mpsc::channel();
        let log = Log::default();
        run_session(be, rx, f, 440.0, &ctl_rx, &log);
        assert_eq!(*log.1.lock().unwrap(), vec![TunerStop::SourceEnded]);
        let readings = log.0.lock().unwrap();
        assert!(readings.len() >= 10, "{}", readings.len());
        assert_eq!(readings.last().unwrap().midi, Some(59));
    }

    #[test]
    fn session_stops_on_request_without_event() {
        let f = Format { rate: RATE, channels: 1 };
        let script: Vec<Vec<f32>> = (0..10_000).map(|_| vec![0.0; 1024]).collect();
        let mut be = Box::new(FakeBackend::new(script, f, Duration::from_millis(2)));
        let (tx, rx) = mpsc::sync_channel(64);
        be.start(tx).unwrap();
        let (ctl_tx, ctl_rx) = mpsc::channel();
        let log = Arc::new(Log::default());
        let l2 = log.clone();
        let th = std::thread::spawn(move || run_session(be, rx, f, 440.0, &ctl_rx, &*l2));
        std::thread::sleep(Duration::from_millis(100));
        ctl_tx.send(()).unwrap();
        th.join().unwrap();
        assert!(log.1.lock().unwrap().is_empty());
        assert!(log.0.lock().unwrap().iter().all(|r| r.hz.is_none()));
    }
}
