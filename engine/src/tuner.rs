//! Instrument tuner: pitch of the microphone signal, live.
//!
//! Split like `capture.rs`, so the logic is testable without PipeWire:
//! - [`PitchDetector`]: zero-phase bandpass pre-filtering + YIN pitch detector
//!   (de Cheveigné & Kawahara 2002) with Hann-windowed spectral harmonic
//!   arbitration over a rolling window (4096 samples at 48 kHz ≈ 85.3 ms),
//!   eliminating octave/harmonic confusions (e.g. guitar E2 ↔ E4, G3 ↔ G4)
//!   and 50/60 Hz hum interference;
//! - [`TunerMeter`]: feeds the detector with interleaved blocks and yields a
//!   [`Reading`] every ~45 ms of audio;
//! - [`run_session`] / [`run_session_with_range`]: the session thread loop
//!   between a [`capture::Backend`](crate::capture::Backend) (the PipeWire
//!   microphone for real, a synthetic one in tests) and a [`TunerSink`].

use crate::capture::{Backend, Format};
use rustfft::num_complex::Complex;
use rustfft::{Fft, FftPlanner};
use serde_json::{Value, json};
use std::f64::consts::{PI, SQRT_2};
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
/// Maximum CMND allowed for a candidate valley to participate in spectral arbitration.
const MAX_CANDIDATE_CMND: f64 = 0.42;
/// Reading interval (~22 readings per second).
pub const READING_SECONDS: f64 = 0.045;
pub const DEFAULT_A4_HZ: f64 = 440.0;
pub const MIN_A4_HZ: f64 = 415.0;
pub const MAX_A4_HZ: f64 = 466.0;

#[derive(Clone, Copy, Debug)]
struct Biquad {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
}

impl Biquad {
    fn lowpass(fc: f64, rate: f64) -> Self {
        let w0 = 2.0 * PI * (fc / rate).clamp(1e-4, 0.48);
        let (sin_w, cos_w) = w0.sin_cos();
        let alpha = sin_w / SQRT_2;
        let a0 = 1.0 + alpha;
        Self {
            b0: ((1.0 - cos_w) * 0.5) / a0,
            b1: (1.0 - cos_w) / a0,
            b2: ((1.0 - cos_w) * 0.5) / a0,
            a1: (-2.0 * cos_w) / a0,
            a2: (1.0 - alpha) / a0,
        }
    }

    fn highpass(fc: f64, rate: f64) -> Self {
        let w0 = 2.0 * PI * (fc / rate).clamp(1e-4, 0.48);
        let (sin_w, cos_w) = w0.sin_cos();
        let alpha = sin_w / SQRT_2;
        let a0 = 1.0 + alpha;
        Self {
            b0: ((1.0 + cos_w) * 0.5) / a0,
            b1: -(1.0 + cos_w) / a0,
            b2: ((1.0 + cos_w) * 0.5) / a0,
            a1: (-2.0 * cos_w) / a0,
            a2: (1.0 - alpha) / a0,
        }
    }

    /// Steady-state transposed Direct Form II states for a constant input `x0`.
    #[inline]
    fn steady_state(&self, x0: f64) -> (f64, f64) {
        let den = 1.0 + self.a1 + self.a2;
        let y_ss = if den.abs() > 1e-12 { x0 * (self.b0 + self.b1 + self.b2) / den } else { 0.0 };
        let z2 = self.b2 * x0 - self.a2 * y_ss;
        let z1 = (self.b1 + self.b2) * x0 - (self.a1 + self.a2) * y_ss;
        (z1, z2)
    }

    /// Zero-phase forward-backward filter on `data[..n]` using `work` as scratch.
    fn filtfilt(&self, data: &mut [f64], work: &mut [f64]) {
        let n = data.len();
        if n < 4 {
            return;
        }
        let pad = (work.len().saturating_sub(n) / 2).min(n - 1);
        let total = n + 2 * pad;
        let buf = &mut work[..total];
        for k in 0..pad {
            buf[pad - 1 - k] = 2.0 * data[0] - data[k + 1];
        }
        buf[pad..pad + n].copy_from_slice(data);
        for k in 0..pad {
            buf[pad + n + k] = 2.0 * data[n - 1] - data[n - 2 - k];
        }
        // Forward pass.
        let (mut z1, mut z2) = self.steady_state(buf[0]);
        for s in buf.iter_mut() {
            let x = *s;
            let y = self.b0 * x + z1;
            z1 = self.b1 * x - self.a1 * y + z2;
            z2 = self.b2 * x - self.a2 * y;
            *s = y;
        }
        // Backward pass.
        let (mut z1, mut z2) = self.steady_state(buf[total - 1]);
        for s in buf.iter_mut().rev() {
            let x = *s;
            let y = self.b0 * x + z1;
            z1 = self.b1 * x - self.a1 * y + z2;
            z2 = self.b2 * x - self.a2 * y;
            *s = y;
        }
        data.copy_from_slice(&buf[pad..pad + n]);
    }
}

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

/// Hybrid YIN + spectral harmonic pitch detector over a rolling mono window.
pub struct PitchDetector {
    rate: u32,
    a4_hz: f64,
    min_hz: f64,
    max_hz: f64,
    ring: Vec<f32>,
    /// Next write index in `ring`.
    head: usize,
    filled: usize,
    tau_min: usize,
    tau_max: usize,
    fft_len: usize,
    fft: Arc<dyn Fft<f64>>,
    ifft: Arc<dyn Fft<f64>>,
    hp: Option<Biquad>,
    lp: Option<Biquad>,
    hann: Vec<f64>,
    // Scratch buffers (no allocation per reading).
    frame: Vec<f64>,
    filter_work: Vec<f64>,
    spec_a: Vec<Complex<f64>>,
    spec_b: Vec<Complex<f64>>,
    fft_scratch: Vec<Complex<f64>>,
    spec_pow: Vec<f64>,
    prefix: Vec<f64>,
    diff: Vec<f64>,
    cmnd: Vec<f64>,
    valleys: Vec<usize>,
}

impl PitchDetector {
    /// A detector for `rate` (the window is [`WINDOW_SECONDS`] long:
    /// 4096 samples at 48 kHz) over the full `[MIN_HZ..MAX_HZ]` range.
    /// `a4_hz` is clamped to 415…466.
    #[cfg(test)]
    pub fn new(rate: u32, a4_hz: f64) -> Self {
        Self::with_range(rate, a4_hz, MIN_HZ, MAX_HZ)
    }

    /// A detector restricted to `[min_hz..max_hz]` (clamped to `[MIN_HZ..MAX_HZ]`).
    /// Restricting to the active instrument's tuning range improves immunity to
    /// 50/60 Hz mains hum and out-of-band overtones.
    pub fn with_range(rate: u32, a4_hz: f64, min_hz: f64, max_hz: f64) -> Self {
        let rate = rate.max(4000);
        let rate_f = rate as f64;
        let min_hz = min_hz.clamp(MIN_HZ, MAX_HZ - 1.0);
        let max_hz = max_hz.clamp((min_hz + 1.0).min(MAX_HZ), MAX_HZ);
        let window = ((rate_f * WINDOW_SECONDS).round() as usize).max(64);
        let tau_max = ((rate_f / min_hz).ceil() as usize).min(window / 2);
        let tau_min = ((rate_f / max_hz).floor() as usize).max(2);
        let fft_len = (2 * window).next_power_of_two();
        let mut planner = FftPlanner::new();
        let fft = planner.plan_fft_forward(fft_len);
        let ifft = planner.plan_fft_inverse(fft_len);
        let scratch_len = fft.get_inplace_scratch_len().max(ifft.get_inplace_scratch_len());
        // High-pass only when `min_hz` is well above sub-bass (e.g. guitar/violin/ukulele),
        // keeping bass B0/E1 and low-rate signals completely free of low-cut edge distortion.
        let hp = if min_hz >= 45.0 {
            let fc_hp = (min_hz * 0.78).clamp(32.0, 0.25 * rate_f);
            Some(Biquad::highpass(fc_hp, rate_f))
        } else {
            None
        };
        // Low-pass cuts fret buzz, pick clicks and inharmonic upper partials (> 2.2–3.4 kHz).
        let fc_lp = (max_hz * 3.5).clamp(2200.0, 3400.0);
        let lp = if fc_lp < 0.38 * rate_f { Some(Biquad::lowpass(fc_lp, rate_f)) } else { None };
        let hann = (0..window)
            .map(|i| 0.5 - 0.5 * (2.0 * PI * i as f64 / (window - 1) as f64).cos())
            .collect();
        let pad = 512usize.min(window / 2);
        PitchDetector {
            rate,
            a4_hz: a4_hz.clamp(MIN_A4_HZ, MAX_A4_HZ),
            min_hz,
            max_hz,
            ring: vec![0.0; window],
            head: 0,
            filled: 0,
            tau_min,
            tau_max,
            fft_len,
            fft,
            ifft,
            hp,
            lp,
            hann,
            frame: vec![0.0; window],
            filter_work: vec![0.0; window + 2 * pad],
            spec_a: vec![Complex::default(); fft_len],
            spec_b: vec![Complex::default(); fft_len],
            fft_scratch: vec![Complex::default(); scratch_len],
            spec_pow: vec![0.0; fft_len / 2 + 1],
            prefix: vec![0.0; window + 1],
            diff: vec![0.0; tau_max + 2],
            cmnd: vec![0.0; tau_max + 2],
            valleys: Vec::with_capacity(64),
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
        // Zero-phase bandpass removes DC drift, sub-rumble / mains hum below the instrument
        // range, and high-frequency pick attack / fret buzz / inharmonic upper partials.
        if let Some(hp) = self.hp {
            hp.filtfilt(&mut self.frame[..n], &mut self.filter_work);
        }
        if let Some(lp) = self.lp {
            lp.filtfilt(&mut self.frame[..n], &mut self.filter_work);
        }
        let filt_mean = self.frame[..n].iter().sum::<f64>() / n as f64;
        for x in &mut self.frame[..n] {
            *x -= filt_mean;
        }
        let filt_rms = (self.frame[..n].iter().map(|x| x * x).sum::<f64>() / n as f64).sqrt();
        if filt_rms < SILENCE_RMS * 0.75 {
            return Reading::unpitched(0.0, rms);
        }
        // Skip half-filled pluck attack transients (silence in first half, sudden loud pluck in second).
        let half = n / 2;
        let e_first: f64 = self.frame[..half].iter().map(|x| x * x).sum();
        let e_second: f64 = self.frame[half..n].iter().map(|x| x * x).sum();
        if e_second > 12.0 * e_first.max(1e-12) {
            return Reading::unpitched(0.0, rms);
        }
        match self.yin_hybrid() {
            Some((tau, clarity)) => {
                let hz = self.rate as f64 / tau;
                if clarity < MIN_CLARITY || !(self.min_hz * 0.97..=self.max_hz * 1.03).contains(&hz) {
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

    /// Refine an integer YIN lag `tau` to sub-sample precision using the raw difference function.
    /// Steps by at most ±1 sample first if CMND's monotonic normalization shifted the integer
    /// minimum by one bin relative to `diff`.
    fn refine_tau(&self, tau: usize) -> f64 {
        let mut t = tau.clamp(self.tau_min, self.tau_max.saturating_sub(1));
        if t > self.tau_min && self.diff[t - 1] < self.diff[t] && self.diff[t - 1] <= self.diff[t + 1] {
            t -= 1;
        } else if t + 1 < self.tau_max && self.diff[t + 1] < self.diff[t] && self.diff[t + 1] < self.diff[t - 1] {
            t += 1;
        }
        if t > 1 && t < self.tau_max {
            let (a, b, c) = (self.diff[t - 1], self.diff[t], self.diff[t + 1]);
            t as f64 + parabolic_offset(a, b, c)
        } else {
            t as f64
        }
    }

    /// 5-bin peak power around a genuine local spectral peak near `fk` Hz in `self.spec_pow`.
    /// Requiring a true local peak (`spec_pow[b]` >= both neighbours) prevents monotonic skirts
    /// of another harmonic from being double-counted at empty harmonic slots.
    fn harmonic_power(&self, f0: f64, k: usize, nyquist_cap: f64) -> f64 {
        let fk = f0 * k as f64;
        if fk <= 0.0 || fk >= nyquist_cap {
            return 0.0;
        }
        let bin_hz = self.rate as f64 / self.fft_len as f64;
        let max_bin = self.spec_pow.len() - 1;
        let hw = (0.032 * fk).max(1.5 * bin_hz).min(0.38 * f0);
        let lo = ((fk - hw) / bin_hz).floor().max(1.0) as usize;
        let hi = (((fk + hw) / bin_hz).ceil() as usize).min(max_bin.saturating_sub(1));
        if lo > hi {
            return 0.0;
        }
        let mut best_b: Option<usize> = None;
        let mut best_v = 0.0;
        for b in lo..=hi {
            let v = self.spec_pow[b];
            if v > best_v && v >= self.spec_pow[b - 1] && v >= self.spec_pow[b + 1] {
                best_v = v;
                best_b = Some(b);
            }
        }
        let Some(b) = best_b else { return 0.0 };
        let b_lo = b.saturating_sub(2);
        let b_hi = (b + 2).min(max_bin);
        self.spec_pow[b_lo..=b_hi].iter().sum()
    }

    /// Spectral log-magnitude parabolic frequency refinement around `approx_hz`.
    /// Used when low-frequency interference (sympathetic lower string or 50/60 Hz hum)
    /// biases the time-domain YIN difference minimum at short lags (e.g. guitar high E4).
    fn refine_hz_spectral(&self, approx_hz: f64) -> Option<f64> {
        let bin_hz = self.rate as f64 / self.fft_len as f64;
        let max_bin = self.spec_pow.len() - 1;
        let hw = (0.035 * approx_hz).max(2.0 * bin_hz);
        let lo = ((approx_hz - hw) / bin_hz).floor().max(2.0) as usize;
        let hi = (((approx_hz + hw) / bin_hz).ceil() as usize).min(max_bin.saturating_sub(2));
        if lo > hi {
            return None;
        }
        let mut best_b = lo;
        let mut best_v = 0.0;
        for b in lo..=hi {
            let v = self.spec_pow[b];
            if v > best_v && v >= self.spec_pow[b - 1] && v >= self.spec_pow[b + 1] {
                best_v = v;
                best_b = b;
            }
        }
        if best_v <= 1e-18 {
            return None;
        }
        let l = self.spec_pow[best_b - 1].max(1e-30).ln();
        let c = self.spec_pow[best_b].max(1e-30).ln();
        let r = self.spec_pow[best_b + 1].max(1e-30).ln();
        let den = l - 2.0 * c + r;
        let delta = if den < -1e-12 { (0.5 * (l - r) / den).clamp(-0.5, 0.5) } else { 0.0 };
        Some((best_b as f64 + delta) * bin_hz)
    }

    /// Nearest CMND minimum within ±6% of `center_tau`.
    fn local_min_near(&self, center_tau: f64) -> Option<usize> {
        let lo = ((center_tau * 0.94).floor() as usize).max(self.tau_min);
        let hi = ((center_tau * 1.06).ceil() as usize).min(self.tau_max.saturating_sub(1));
        if lo > hi {
            return None;
        }
        let mut best = lo;
        for t in (lo + 1)..=hi {
            if self.cmnd[t] < self.cmnd[best] {
                best = t;
            }
        }
        // Walk down if the edge is still descending slightly outside the window.
        while best > self.tau_min && self.cmnd[best - 1] < self.cmnd[best] {
            best -= 1;
        }
        while best + 1 < self.tau_max && self.cmnd[best + 1] < self.cmnd[best] {
            best += 1;
        }
        Some(best)
    }

    /// Hybrid YIN + spectral harmonic arbitration: returns `(sub_sample_tau, clarity)`.
    fn yin_hybrid(&mut self) -> Option<(f64, f64)> {
        let n = self.ring.len();
        let w = n - self.tau_max; // integration window
        let x = &self.frame[..n];
        // 1. r(τ) = Σ_{j<w} x_j · x_{j+τ} by FFT cross-correlation (no wrap: j+τ < n ≤ fft_len/2).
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

        // Global minimum check (fast-reject noise/unpitched signals).
        let tau_global = (self.tau_min..tau_max).min_by(|a, b| self.cmnd[*a].total_cmp(&self.cmnd[*b]))?;
        let cmnd_global = self.cmnd[tau_global];
        if cmnd_global > MAX_CANDIDATE_CMND {
            return Some((self.refine_tau(tau_global), (1.0 - cmnd_global).clamp(0.0, 1.0)));
        }

        // 2. Hann-windowed power spectrum for harmonic structure verification.
        for i in 0..n {
            self.spec_a[i] = Complex::new(self.frame[i] * self.hann[i], 0.0);
        }
        for c in &mut self.spec_a[n..self.fft_len] {
            *c = Complex::default();
        }
        self.fft.process_with_scratch(&mut self.spec_a, &mut self.fft_scratch);
        let bin_hz = self.rate as f64 / self.fft_len as f64;
        let nyquist_cap = (0.45 * self.rate as f64).min(3500.0);
        let lo_bin = ((self.min_hz * 0.75) / bin_hz).floor().max(1.0) as usize;
        let hi_bin = ((nyquist_cap / bin_hz).ceil() as usize).min(self.spec_pow.len() - 1);
        let mut total_spec_pow = 0.0;
        let mut dom_bin = lo_bin;
        let mut dom_pow = 0.0;
        let max_dom_bin = ((self.max_hz * 1.03) / bin_hz).ceil().min(hi_bin as f64) as usize;
        for b in 0..self.spec_pow.len() {
            let p = self.spec_a[b].norm_sqr();
            self.spec_pow[b] = p;
            if b >= lo_bin && b <= hi_bin {
                total_spec_pow += p;
                if b <= max_dom_bin && p > dom_pow {
                    dom_pow = p;
                    dom_bin = b;
                }
            }
        }
        if total_spec_pow <= 1e-18 {
            return Some((self.refine_tau(tau_global), (1.0 - cmnd_global).clamp(0.0, 1.0)));
        }

        // 3. Collect true interior CMND valleys below MAX_CANDIDATE_CMND (never a descending boundary edge).
        self.valleys.clear();
        let mut t = self.tau_min + 1;
        while t + 1 < tau_max {
            let v = self.cmnd[t];
            if v <= MAX_CANDIDATE_CMND && v <= self.cmnd[t - 1] && v < self.cmnd[t + 1] {
                self.valleys.push(t);
            }
            t += 1;
        }
        if self.valleys.is_empty() || (tau_global > self.tau_min && tau_global + 1 < tau_max && !self.valleys.contains(&tau_global)) {
            self.valleys.push(tau_global);
        }
        // Also seed from the dominant spectral peak and its sub-multiples (helps weak-f1 E2 & noisy E4).
        let dom_hz = dom_bin as f64 * bin_hz;
        if dom_hz >= self.min_hz * 0.95 {
            for mult in 1..=4 {
                let target_tau = self.rate as f64 * mult as f64 / dom_hz;
                if target_tau >= self.tau_min as f64 && target_tau <= tau_max as f64 {
                    if let Some(cand) = self.local_min_near(target_tau) {
                        if self.cmnd[cand] <= MAX_CANDIDATE_CMND && !self.valleys.contains(&cand) {
                            self.valleys.push(cand);
                        }
                    }
                }
            }
        }

        // 4. Score candidates by combining YIN periodicity, spectral harmonic coverage,
        // and low-harmonic concentration (k=1..=3). Real musical fundamentals always put
        // substantial energy into their lowest 3 harmonics, whereas subharmonics (e.g. 2T, 4T, 7T)
        // leave k=1..=3 sparse or empty.
        let mut best_tau = tau_global;
        let mut best_score = f64::NEG_INFINITY;
        for &cand in &self.valleys {
            let f0 = self.rate as f64 / self.refine_tau(cand);
            let max_h = ((nyquist_cap / f0).floor() as usize).clamp(1, 8);
            let mut harm_e = 0.0;
            let mut low3_e = 0.0;
            for k in 1..=max_h {
                let p = self.harmonic_power(f0, k, nyquist_cap);
                harm_e += p;
                if k <= 3 {
                    low3_e += p;
                }
            }
            let harm_ratio = (harm_e / total_spec_pow).clamp(0.0, 1.0);
            let low3_ratio = (low3_e / total_spec_pow).clamp(0.0, 1.0);
            let periodicity = (1.0 - self.cmnd[cand]).clamp(0.0, 1.0);
            let score = 0.48 * periodicity + 0.27 * harm_ratio + 0.25 * low3_ratio;
            if score > best_score + 1e-4 || ((score - best_score).abs() <= 1e-4 && cand < best_tau) {
                best_score = score;
                best_tau = cand;
            }
        }

        // 5. Demote harmonic-UP errors (e.g. detecting E3/E4 when E2 was played with weak f1):
        // check if d * best_tau (d = 4, 3, 2) has a deep CMND valley AND genuine non-multiple harmonics.
        for d in [4usize, 3, 2] {
            let target = best_tau as f64 * d as f64;
            if target > tau_max as f64 {
                continue;
            }
            let Some(tau_down) = self.local_min_near(target) else { continue };
            if self.cmnd[tau_down] > 0.25 || self.cmnd[tau_down] > self.cmnd[best_tau] + 0.06 {
                continue;
            }
            let f_down = self.rate as f64 / self.refine_tau(tau_down);
            let max_h = ((nyquist_cap / f_down).floor() as usize).clamp(d, 12);
            let mut e_mult = 0.0;
            let mut e_non_mult = 0.0;
            let mut max_mult = 0.0f64;
            let mut max_non_mult = 0.0f64;
            for k in 1..=max_h {
                let p = self.harmonic_power(f_down, k, nyquist_cap);
                if k % d == 0 {
                    e_mult += p;
                    max_mult = max_mult.max(p);
                } else {
                    e_non_mult += p;
                    max_non_mult = max_non_mult.max(p);
                }
            }
            let sum = e_mult + e_non_mult;
            if sum > 0.0 && e_non_mult / sum >= 0.22 && max_non_mult >= 0.08 * max_mult {
                best_tau = tau_down;
                break;
            }
        }

        // 6. Promote subharmonic-DOWN errors (e.g. detecting E2/E3 when E4 was played with
        // sympathetic E2 resonance or 50 Hz hum, or pure tones landing on 2T/3T/4T).
        let mut promoted_from_deep = false;
        for _ in 0..4 {
            let f_curr = self.rate as f64 / self.refine_tau(best_tau);
            let mut promoted = false;
            for m in [4usize, 3, 2, 5, 6, 7, 8] {
                let target = best_tau as f64 / m as f64;
                if target < self.tau_min as f64 {
                    continue;
                }
                let Some(tau_up) = self.local_min_near(target) else { continue };
                let cmnd_up = self.cmnd[tau_up];
                if cmnd_up > MAX_CANDIDATE_CMND {
                    continue;
                }
                let max_h = ((nyquist_cap / f_curr).floor() as usize).clamp(m, 16);
                let mut e_up = 0.0;
                let mut e_non_up = 0.0;
                let mut h_m = 0.0;
                let mut max_mid = 0.0f64;
                for k in 1..=max_h {
                    let p = self.harmonic_power(f_curr, k, nyquist_cap);
                    if k % m == 0 {
                        e_up += p;
                        if k == m {
                            h_m = p;
                        }
                    } else {
                        e_non_up += p;
                        // Intermediate harmonics (e.g., 2*E2=E3 and 3*E2=B3 when testing E2 -> E4).
                        if k > 1 && k < m {
                            max_mid = max_mid.max(p);
                        }
                    }
                }
                let sum = e_up + e_non_up;
                if sum <= 0.0 || e_up <= 0.0 || h_m <= 0.0 {
                    continue;
                }
                let non_up_ratio = e_non_up / sum;
                let should_promote = if m == 2 {
                    // Strict for 1-octave promotion: only when odd harmonics are truly absent
                    // (or tiny and CMND at 2f is essentially as good as at f).
                    (non_up_ratio < 0.08 && cmnd_up < 0.36)
                        || (non_up_ratio < 0.12 && cmnd_up <= self.cmnd[best_tau] + 0.03)
                } else {
                    // Multi-harmonic promotion (e.g. E2 -> E4 with sympathetic E2, or E4 + 50 Hz
                    // hum landing on a coincidence subharmonic like 329.6 / 7 ≈ 47.1 Hz):
                    // either non-multiples are small overall, OR every intermediate harmonic
                    // (2f..(m-1)f) is virtually absent while the upper fundamental `h_m` dominates.
                    (non_up_ratio < 0.20 && max_mid < 0.25 * h_m && cmnd_up < 0.38)
                        || (non_up_ratio < 0.35 && max_mid < 0.10 * h_m && e_up > 1.8 * e_non_up && cmnd_up < 0.38)
                        || (m >= 4 && max_mid < 0.05 * h_m && e_up > 1.15 * e_non_up && cmnd_up < 0.38)
                };
                if should_promote {
                    if self.cmnd[best_tau] < 0.18 && e_up / total_spec_pow > 0.50 {
                        promoted_from_deep = true;
                    }
                    best_tau = tau_up;
                    promoted = true;
                    break;
                }
            }
            if !promoted {
                break;
            }
        }

        let mut refined = self.refine_tau(best_tau);
        let cmnd_best = self.cmnd[best_tau];
        let mut clarity = (1.0 - cmnd_best).clamp(0.0, 1.0);
        // When low-frequency interference (sympathetic lower string or 50/60 Hz hum) raises
        // CMND at a higher fundamental (e.g. high E4), its time-domain slope can bias `diff`
        // by a fraction of a sample; refine via the Hann-windowed spectral peak (immune to
        // distant low frequencies) whenever the fundamental peak is strong and well-resolved.
        let approx_hz = self.rate as f64 / refined;
        if (promoted_from_deep || cmnd_best > 0.08) && approx_hz >= 120.0 {
            let f1_pow = self.harmonic_power(approx_hz, 1, nyquist_cap);
            if f1_pow >= 0.25 * total_spec_pow {
                if let Some(spec_hz) = self.refine_hz_spectral(approx_hz) {
                    if (spec_hz / approx_hz - 1.0).abs() <= 0.03 {
                        refined = self.rate as f64 / spec_hz;
                    }
                }
            }
        }
        // When a clearly periodic signal was promoted past low-frequency sympathetic resonance
        // or mains hum, reflect its strong harmonic coherence in clarity so high E4 doesn't drop out.
        if promoted_from_deep && cmnd_best < 0.38 {
            clarity = clarity.max((0.88 * (1.0 - cmnd_global)).clamp(0.0, 1.0));
        } else if clarity < MIN_CLARITY && cmnd_best < 0.36 {
            // Also check if a pure-harmonic note (like quiet E4 + 50 Hz hum) has overwhelming
            // harmonic concentration in the spectrum despite incommensurate low-freq hum.
            let f0 = self.rate as f64 / refined;
            let max_h = ((nyquist_cap / f0).floor() as usize).clamp(1, 6);
            let harm_e: f64 = (1..=max_h).map(|k| self.harmonic_power(f0, k, nyquist_cap)).sum();
            let harm_ratio = (harm_e / total_spec_pow).clamp(0.0, 1.0);
            if harm_ratio >= 0.55 && cmnd_best <= 0.32 {
                clarity = clarity.max(MIN_CLARITY + 0.04);
            }
        }
        Some((refined, clarity))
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
    #[cfg(test)]
    pub fn new(format: Format, a4_hz: f64) -> Self {
        Self::with_range(format, a4_hz, MIN_HZ, MAX_HZ)
    }

    pub fn with_range(format: Format, a4_hz: f64, min_hz: f64, max_hz: f64) -> Self {
        TunerMeter {
            detector: PitchDetector::with_range(format.rate, a4_hz, min_hz, max_hz),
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

/// Run one tuner session over the full `[MIN_HZ..MAX_HZ]` range.
#[cfg(test)]
pub fn run_session(
    backend: Box<dyn Backend>,
    blocks: Receiver<Vec<f32>>,
    format: Format,
    a4_hz: f64,
    ctl: &Receiver<()>,
    sink: &dyn TunerSink,
) {
    run_session_with_range(backend, blocks, format, a4_hz, MIN_HZ, MAX_HZ, ctl, sink);
}

/// Run one tuner session until a stop message (or the sender is dropped),
/// or until the source ends (blocking; call on its own thread). `blocks` is
/// the receiving end the already started `backend` writes to.
pub fn run_session_with_range(
    mut backend: Box<dyn Backend>,
    blocks: Receiver<Vec<f32>>,
    format: Format,
    a4_hz: f64,
    min_hz: f64,
    max_hz: f64,
    ctl: &Receiver<()>,
    sink: &dyn TunerSink,
) {
    let mut meter = TunerMeter::with_range(format, a4_hz, min_hz, max_hz);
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

    /// Synthesize a realistic guitar note with configurable harmonic amplitudes,
    /// string stiffness inharmonicity `b` (`f_k = k * f0 * sqrt(1 + b * k^2)`),
    /// exponential decay, and optional additive interference.
    fn guitar_harmonics(
        f0: f64,
        harmonics: &[f64],
        inharmonicity_b: f64,
        decay_rate: f64,
        secs: f64,
        rate: u32,
    ) -> Vec<f32> {
        let len = (secs * rate as f64) as usize;
        (0..len)
            .map(|i| {
                let t = i as f64 / rate as f64;
                let mut v = 0.0;
                for (idx, &amp) in harmonics.iter().enumerate() {
                    let k = (idx + 1) as f64;
                    let fk = k * f0 * (1.0 + inharmonicity_b * k * k).sqrt();
                    let env = (-decay_rate * (1.0 + 0.12 * idx as f64) * t).exp();
                    // Slight fixed phase spread per harmonic (as on a real plucked string).
                    let phase = 0.37 * k;
                    v += amp * env * (2.0 * PI * fk * t + phase).sin();
                }
                v as f32
            })
            .collect()
    }

    #[test]
    fn realistic_guitar_e2_e4_g3_disambiguation() {
        // 1. Acoustic/laptop-mic E2 (82.41 Hz): bass rolloff attenuates f1 relative to f2/f3/f4.
        let e2_weak_f1 = guitar_harmonics(82.41, &[0.16, 1.0, 0.75, 0.65, 0.35, 0.20], 0.00008, 0.5, 1.0, RATE);
        let r = detect_at(&e2_weak_f1, RATE, 0.4, 440.0);
        let hz = r.hz.unwrap_or_else(|| panic!("E2 weak f1: no pitch {r:?}"));
        assert!(cents_off(hz, 82.41).abs() <= 3.0, "E2 weak f1 detected as {hz} Hz ({r:?})");

        // 2. E2 (82.41 Hz) with strong even harmonics (2f, 4f) + weak f1 (prone to E3/E4 confusion).
        let e2_even = guitar_harmonics(82.41, &[0.18, 0.90, 0.40, 0.85, 0.25, 0.20], 0.00008, 0.5, 1.0, RATE);
        let r = detect_at(&e2_even, RATE, 0.4, 440.0);
        let hz = r.hz.unwrap_or_else(|| panic!("E2 even-heavy: no pitch {r:?}"));
        assert!(cents_off(hz, 82.41).abs() <= 3.0, "E2 even-heavy detected as {hz} Hz ({r:?})");

        // 3. High E4 (329.63 Hz) with sympathetic open low-E2 (82.41 Hz) resonance.
        let mut e4_symp = guitar_harmonics(329.63, &[0.45, 0.22, 0.12, 0.06], 0.00025, 1.6, 1.0, RATE);
        let symp_e2 = guitar_harmonics(82.41, &[0.18, 0.04], 0.00008, 0.4, 1.0, RATE);
        for (a, b) in e4_symp.iter_mut().zip(&symp_e2) {
            *a += *b;
        }
        let r = detect_at(&e4_symp, RATE, 0.4, 440.0);
        let hz = r.hz.unwrap_or_else(|| panic!("E4 + symp E2: no pitch {r:?}"));
        assert!(cents_off(hz, 329.63).abs() <= 3.0, "E4 + symp E2 detected as {hz} Hz ({r:?})");

        // 4. High E4 (329.63 Hz) with 50 Hz mains hum (common in EU rooms on quiet high E).
        let mut e4_hum = guitar_harmonics(329.63, &[0.20, 0.10, 0.06], 0.00025, 1.4, 1.0, RATE);
        let hum50 = sine(50.0, 1.0, RATE, 0.10);
        for (a, b) in e4_hum.iter_mut().zip(&hum50) {
            *a += *b;
        }
        let r = detect_at(&e4_hum, RATE, 0.4, 440.0);
        let hz = r.hz.unwrap_or_else(|| panic!("E4 + 50Hz hum: no pitch {r:?}"));
        assert!(cents_off(hz, 329.63).abs() <= 3.0, "E4 + 50Hz hum detected as {hz} Hz ({r:?})");

        // 5. Guitar G3 (196.0 Hz) with strong 2nd harmonic (392 Hz), stiffness inharmonicity, and 50 Hz hum.
        let mut g3 = guitar_harmonics(196.0, &[0.32, 0.65, 0.30, 0.18, 0.10], 0.00035, 1.0, 1.0, RATE);
        let hum = sine(50.0, 1.0, RATE, 0.08);
        for (a, b) in g3.iter_mut().zip(&hum) {
            *a += *b;
        }
        let r = detect_at(&g3, RATE, 0.4, 440.0);
        let hz = r.hz.unwrap_or_else(|| panic!("G3 realistic: no pitch {r:?}"));
        assert_eq!(r.midi, Some(55), "G3 realistic wrong MIDI: {r:?}");
        assert!(cents_off(hz, 196.0).abs() <= 4.0, "G3 realistic detected as {hz} Hz ({r:?})");

        // 6. Missing-fundamental E2 (82.41 Hz): 0% f1, harmonics 2..6 only (extreme laptop mic).
        let e2_missing_f1 = guitar_harmonics(82.41, &[0.0, 1.0, 0.70, 0.50, 0.30, 0.15], 0.00005, 0.5, 1.0, RATE);
        let r = detect_at(&e2_missing_f1, RATE, 0.4, 440.0);
        let hz = r.hz.unwrap_or_else(|| panic!("E2 missing f1: no pitch {r:?}"));
        assert_eq!(r.midi, Some(40), "E2 missing f1 wrong MIDI: {r:?}");
        assert!(cents_off(hz, 82.41).abs() <= 3.0, "E2 missing f1 detected as {hz} Hz ({r:?})");

        // 7. Guitar range mode (61.7..440 Hz): all 6 open strings with 50 Hz mains hum and realistic harmonics.
        let guitar_strings: [(&str, f64, i32, &[f64]); 6] = [
            ("E2", 82.41, 40, &[0.20, 1.0, 0.75, 0.55, 0.30]),
            ("A2", 110.00, 45, &[0.35, 0.95, 0.65, 0.40, 0.25]),
            ("D3", 146.83, 50, &[0.55, 0.85, 0.50, 0.30, 0.15]),
            ("G3", 196.00, 55, &[0.45, 0.80, 0.35, 0.20, 0.10]),
            ("B3", 246.94, 59, &[0.75, 0.45, 0.25, 0.12, 0.06]),
            ("E4", 329.63, 64, &[0.80, 0.35, 0.18, 0.08, 0.04]),
        ];
        let hum_room = sine(50.0, 1.0, RATE, 0.08);
        for (name, target_hz, want_midi, harms) in guitar_strings {
            let mut sig = guitar_harmonics(target_hz, harms, 0.00012, 0.9, 1.0, RATE);
            for (a, b) in sig.iter_mut().zip(&hum_room) {
                *a += *b;
            }
            let mut d = PitchDetector::with_range(RATE, 440.0, 61.7, 440.0);
            let end = (0.4 * RATE as f64) as usize;
            d.push(&sig[end - d.window()..end]);
            let r = d.analyze();
            let hz = r.hz.unwrap_or_else(|| panic!("guitar range {name}: no pitch {r:?}"));
            assert_eq!(r.midi, Some(want_midi), "guitar range {name} wrong MIDI: {r:?}");
            assert!(cents_off(hz, target_hz).abs() <= 3.0, "guitar range {name}: {hz} Hz vs {target_hz} ({r:?})");
        }

        // 8. Pure 50 Hz mains hum in guitar range (61.7..440 Hz) is rejected as unpitched.
        let mut d = PitchDetector::with_range(RATE, 440.0, 61.7, 440.0);
        d.push(&hum_room[..d.window()]);
        assert_eq!(d.analyze().hz, None, "50 Hz hum must be rejected in guitar mode");
    }
}
