//! Onset-strength envelope, tempo by autocorrelation and the dynamic
//! programming beat tracker of Ellis (2007).

use super::spectrum::stft_for_each;
use crate::protocol::EResult;
use std::sync::atomic::AtomicBool;

const ONSET_N: usize = 1024;
const ONSET_HOP: usize = 256;

pub struct Onsets {
    pub env: Vec<f32>,
    /// Frames per second of `env`.
    pub fps: f64,
    /// Time of frame 0.
    pub offset_s: f64,
}

impl Onsets {
    pub fn time(&self, frame: f64) -> f64 {
        self.offset_s + frame / self.fps
    }
}

/// Log-magnitude spectral flux, high-passed (local mean removed), half-wave
/// rectified and normalised to unit standard deviation.
pub fn onset_envelope(x: &[f32], rate: u32, cancel: &AtomicBool) -> EResult<Onsets> {
    // Finite samples only: one ±Inf made the gain 0 and the whole envelope
    // silent (no tempo, no beats).
    let peak = x.iter().filter(|v| v.is_finite()).fold(0.0f32, |m, v| m.max(v.abs())).max(1e-9);
    let gain = 1000.0 / peak;
    let mut prev: Vec<f32> = Vec::new();
    let mut flux: Vec<f32> = Vec::new();
    // Ignore bins above ~8 kHz (little musical onset information, noisy).
    let kmax = (8000.0 * ONSET_N as f32 / rate as f32) as usize;
    stft_for_each(x, ONSET_N, ONSET_HOP, cancel, |_, mag| {
        let kmax = kmax.min(mag.len());
        // A frame with ±Inf input has non-finite bins: count them as 0, or
        // one +Inf flux poisoned the running sum (Inf − Inf = NaN) and
        // silenced the rest of the envelope. Identical for finite bins.
        let cur: Vec<f32> = mag[..kmax]
            .iter()
            .map(|m| {
                let v = (1.0 + gain * m).ln();
                if v.is_finite() { v } else { 0.0 }
            })
            .collect();
        let f = if prev.is_empty() {
            0.0
        } else {
            cur.iter().zip(&prev).map(|(c, p)| (c - p).max(0.0)).sum()
        };
        flux.push(f);
        prev = cur;
    })?;
    let fps = rate as f64 / ONSET_HOP as f64;
    // Subtract a moving average over ~0.5 s.
    let half = (0.25 * fps) as usize;
    let mut prefix = vec![0.0f64; flux.len() + 1];
    for (i, f) in flux.iter().enumerate() {
        prefix[i + 1] = prefix[i] + *f as f64;
    }
    let mut env: Vec<f32> = (0..flux.len())
        .map(|i| {
            let lo = i.saturating_sub(half);
            let hi = (i + half + 1).min(flux.len());
            let mean = (prefix[hi] - prefix[lo]) / (hi - lo) as f64;
            (flux[i] as f64 - mean).max(0.0) as f32
        })
        .collect();
    let n = env.len().max(1) as f64;
    let mean = env.iter().map(|v| *v as f64).sum::<f64>() / n;
    let var = env.iter().map(|v| (*v as f64 - mean).powi(2)).sum::<f64>() / n;
    let sd = var.sqrt();
    if sd > 1e-9 {
        for v in env.iter_mut() {
            *v = (*v as f64 / sd) as f32;
        }
    }
    Ok(Onsets { env, fps, offset_s: (ONSET_N / 2) as f64 / rate as f64 })
}

/// Beat period in onset frames, from the autocorrelation of the onset
/// envelope weighted by a log-Gaussian tempo prior centred at 120 BPM.
/// Returns `None` when there is no periodicity at all.
pub fn tempo_period(o: &Onsets) -> Option<f64> {
    let env = &o.env;
    let lag_min = (60.0 * o.fps / 240.0).floor().max(1.0) as usize;
    let lag_max = (60.0 * o.fps / 40.0).ceil() as usize;
    if env.len() < lag_max * 2 {
        return None;
    }
    let ac = |l: usize| -> f64 {
        let n = env.len() - l;
        let mut s = 0.0f64;
        for t in 0..n {
            s += env[t] as f64 * env[t + l] as f64;
        }
        s / n as f64
    };
    let lag0 = 60.0 * o.fps / 120.0;
    // Raw autocorrelation up to twice the longest lag (for the enhancement).
    let top = (2 * lag_max + 2).min(env.len() - 1);
    let mut raw = vec![0.0f64; top + 1];
    // Down to lag_min/2 so the half-period support exists for every candidate.
    for (l, r) in raw.iter_mut().enumerate().skip((lag_min / 2).max(1)) {
        *r = ac(l);
    }
    let weight = |l: f64| (-0.5 * ((l / lag0).log2() / 0.7).powi(2)).exp();
    let mut best = 0usize;
    let mut best_v = 0.0f64;
    for l in lag_min..=lag_max {
        // Metrical support: a true beat period is backed by its double
        // (half bars) and its half (eighth notes); the prior decides between
        // the octave candidates.
        // Peaks at 2l and l/2 fall between integer lags: take the best
        // neighbour so the support does not depend on rounding.
        let peak = |c: usize| -> f64 {
            (c.saturating_sub(1).max(1)..=c + 1).filter_map(|k| raw.get(k).copied()).fold(0.0, f64::max)
        };
        let double = peak(2 * l);
        let half = peak((l / 2).max(1));
        let v = (raw[l] + 0.5 * double + 0.5 * half) * weight(l as f64);
        if v > best_v {
            best_v = v;
            best = l;
        }
    }
    if best == 0 || best_v <= 1e-9 {
        return None;
    }
    // Parabolic refinement on the raw autocorrelation.
    let (a, b, c) = (raw[best - 1], raw[best], raw[best + 1]);
    let den = a - 2.0 * b + c;
    let d = if den.abs() > 1e-12 { (0.5 * (a - c) / den).clamp(-0.5, 0.5) } else { 0.0 };
    Some(best as f64 + d)
}

/// Dynamic-programming beat tracker. `period` in onset frames; returns beat
/// frame indices in increasing order.
pub fn track_beats(env: &[f32], period: f64, tightness: f64) -> Vec<usize> {
    let n = env.len();
    if n == 0 || period < 2.0 {
        return Vec::new();
    }
    let mut score = vec![0.0f64; n];
    let mut back: Vec<i64> = vec![-1; n];
    let pmin = (period / 2.0).round() as usize;
    let pmax = (period * 2.0).round() as usize;
    for t in 0..n {
        let mut best = f64::NEG_INFINITY;
        let mut arg = -1i64;
        if t >= pmin {
            let lo = t.saturating_sub(pmax);
            for (tau, prev) in score.iter().enumerate().take(t - pmin + 1).skip(lo) {
                let d = (t - tau) as f64 / period;
                let v = prev - tightness * d.ln().powi(2);
                if v > best {
                    best = v;
                    arg = tau as i64;
                }
            }
        }
        if arg >= 0 && best > 0.0 {
            score[t] = env[t] as f64 + best;
            back[t] = arg;
        } else {
            score[t] = env[t] as f64;
        }
    }
    // Best end point within the last period.
    let tail = n.saturating_sub(period.ceil() as usize);
    let mut end = tail;
    for t in tail..n {
        if score[t] > score[end] {
            end = t;
        }
    }
    let mut beats = vec![end];
    let mut t = end as i64;
    while back[t as usize] >= 0 {
        t = back[t as usize];
        beats.push(t as usize);
    }
    beats.reverse();
    beats
}

/// Tempo in BPM from beat times (least-squares slope), falls back to the
/// autocorrelation period.
pub fn tempo_from_beats(times: &[f64]) -> Option<f64> {
    if times.len() < 4 {
        return None;
    }
    let n = times.len() as f64;
    let mx = (n - 1.0) / 2.0;
    let my = times.iter().sum::<f64>() / n;
    let (mut sxy, mut sxx) = (0.0, 0.0);
    for (i, t) in times.iter().enumerate() {
        let dx = i as f64 - mx;
        sxy += dx * (t - my);
        sxx += dx * dx;
    }
    let slope = sxy / sxx;
    if slope > 0.0 { Some(60.0 / slope) } else { None }
}

pub struct BeatResult {
    pub tempo_bpm: f64,
    pub beats: Vec<f64>,
    /// Onset strength at each beat (the envelope's maximum within
    /// ±[`BEAT_WINDOW_S`]), kept for the meter detection (no extra STFT).
    pub onset: Vec<f32>,
}

/// Half width of the window a per-frame feature is sampled in around a beat.
pub const BEAT_WINDOW_S: f64 = 0.05;

/// Maximum of `series` (frame `k` at `offset_s + k * hop_s`) within ±`win`
/// seconds of each time in `times`; 0 where no frame is in range. One value
/// per time; read-only, no allocation besides the result.
pub fn sample_at(series: &[f32], hop_s: f64, offset_s: f64, times: &[f64], win: f64) -> Vec<f32> {
    if series.is_empty() || hop_s <= 0.0 || !hop_s.is_finite() {
        return vec![0.0; times.len()];
    }
    let last = (series.len() - 1) as f64;
    times
        .iter()
        .map(|&t| {
            if !t.is_finite() {
                return 0.0;
            }
            let lo = ((t - win - offset_s) / hop_s).ceil().max(0.0);
            let hi = ((t + win - offset_s) / hop_s).floor().min(last);
            if hi < lo {
                // The window falls between two frames: take the nearest one.
                let k = ((t - offset_s) / hop_s).round();
                return match (0.0..=last).contains(&k).then(|| series[k as usize]) {
                    Some(v) if v.is_finite() => v,
                    _ => 0.0,
                };
            }
            series[lo as usize..=hi as usize].iter().fold(0.0f32, |m, v| if v.is_finite() { m.max(*v) } else { m })
        })
        .collect()
}

/// Beats between the first and the last one with onset energy nearby;
/// empty when none has any.
pub fn trim_to_strong<'a>(frames: &'a [usize], env: &[f32]) -> &'a [usize] {
    let strong = |f: usize| {
        let lo = f.saturating_sub(3).min(env.len());
        let hi = (f + 4).min(env.len());
        env[lo..hi].iter().cloned().fold(0.0f32, f32::max) > 0.3
    };
    match (frames.iter().position(|&f| strong(f)), frames.iter().rposition(|&f| strong(f))) {
        (Some(a), Some(b)) => &frames[a..=b],
        _ => &[],
    }
}

/// Whole beat stage: onsets → tempo → beats (seconds).
pub fn beats(x: &[f32], rate: u32, cancel: &AtomicBool) -> EResult<BeatResult> {
    let o = onset_envelope(x, rate, cancel)?;
    let Some(period) = tempo_period(&o) else {
        return Ok(BeatResult { tempo_bpm: 0.0, beats: Vec::new(), onset: Vec::new() });
    };
    let frames = track_beats(&o.env, period, 400.0);
    // Drop leading/trailing beats in silence (no onset energy nearby).
    let frames = trim_to_strong(&frames, &o.env);
    let times: Vec<f64> = frames.iter().map(|&f| o.time(f as f64)).collect();
    let tempo = tempo_from_beats(&times).unwrap_or(60.0 * o.fps / period);
    let onset = sample_at(&o.env, 1.0 / o.fps, o.offset_s, &times, BEAT_WINDOW_S);
    Ok(BeatResult { tempo_bpm: tempo, beats: times, onset })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::synth;

    fn tempo_of(bpm: f32) -> BeatResult {
        let x = synth::click_track(bpm, 20.0, 22050);
        beats(&x, 22050, &AtomicBool::new(false)).unwrap()
    }

    #[test]
    fn click_track_100_bpm() {
        let r = tempo_of(100.0);
        assert!((r.tempo_bpm - 100.0).abs() <= 2.0, "tempo {}", r.tempo_bpm);
    }

    #[test]
    fn click_track_128_bpm() {
        let r = tempo_of(128.0);
        assert!((r.tempo_bpm - 128.0).abs() <= 2.0, "tempo {}", r.tempo_bpm);
    }

    #[test]
    fn click_track_90_bpm_beats_on_clicks() {
        let r = tempo_of(90.0);
        assert!((r.tempo_bpm - 90.0).abs() <= 2.0, "tempo {}", r.tempo_bpm);
        let period = 60.0 / 90.0;
        // Every beat lies within 40 ms of a click.
        for b in &r.beats {
            let k = (b / period).round();
            assert!((b - k * period).abs() < 0.04, "beat {b} off the grid");
        }
        assert!(r.beats.len() >= 25, "only {} beats", r.beats.len());
    }

    /// agy r1 #6: one ±Inf sample (direct caller, no `clean_input`) made the
    /// flux prefix sum +Inf, so Inf − Inf = NaN zeroed the envelope from
    /// there on: tempo 0 and no beats at sample 1024, ~87 % of the beats lost
    /// in the middle. Now the beats equal those of the signal with a 0 there.
    #[test]
    fn one_inf_sample_keeps_every_beat() {
        let clean = synth::click_track(120.0, 20.0, 22050);
        let reference = beats(&clean, 22050, &AtomicBool::new(false)).unwrap();
        assert!(reference.beats.len() >= 35, "only {} beats", reference.beats.len());
        for (idx, v) in [(1024, f32::INFINITY), (100_000, f32::INFINITY), (200_000, f32::NEG_INFINITY)] {
            let mut x = clean.clone();
            x[idx] = v;
            let r = beats(&x, 22050, &AtomicBool::new(false)).unwrap();
            assert!((r.tempo_bpm - 120.0).abs() <= 2.0, "{v} at {idx}: tempo {}", r.tempo_bpm);
            let n = reference.beats.len();
            assert!(r.beats.len() + 2 >= n, "{v} at {idx}: {} of {n} beats", r.beats.len());
            let o = onset_envelope(&x, 22050, &AtomicBool::new(false)).unwrap();
            assert!(o.env.iter().all(|e| e.is_finite()));
        }
    }

    #[test]
    fn silence_has_no_beats() {
        let x = vec![0.0f32; 22050 * 5];
        let r = beats(&x, 22050, &AtomicBool::new(false)).unwrap();
        assert!(r.beats.is_empty());
    }
}

#[cfg(test)]
mod sweep {
    use super::*;

    /// Click tracks from 60 to 140 BPM are found exactly (±2); faster ones
    /// may come out at half tempo (the prior prefers 85–170 BPM beats).
    #[test]
    fn tempo_sweep_60_to_140() {
        for bpm in [60.0, 75.0, 110.0, 140.0] {
            let x = crate::analysis::synth::click_track(bpm, 20.0, 22050);
            let r = beats(&x, 22050, &AtomicBool::new(false)).unwrap();
            assert!((r.tempo_bpm - bpm as f64).abs() <= 2.0, "click {bpm} -> {}", r.tempo_bpm);
        }
        let x = crate::analysis::synth::click_track(180.0, 20.0, 22050);
        let r = beats(&x, 22050, &AtomicBool::new(false)).unwrap();
        let t = r.tempo_bpm;
        assert!((t - 180.0).abs() <= 2.0 || (t - 90.0).abs() <= 1.0, "click 180 -> {t}");
    }

    /// Regression: half-lag support must exist for fast tempos too.
    #[test]
    fn eighth_note_tracks_above_130_bpm() {
        for bpm in [134.0f32, 138.0, 146.0, 150.0] {
            let x = crate::analysis::synth::click_track_eighths(bpm, 20.0, 22050);
            let r = beats(&x, 22050, &AtomicBool::new(false)).unwrap();
            assert!((r.tempo_bpm - bpm as f64).abs() <= 2.0, "eighths {bpm} -> {}", r.tempo_bpm);
        }
    }

    #[test]
    fn sampling_at_beats_takes_the_window_maximum() {
        let s = [0.0, 1.0, 5.0, 2.0, 0.0, 0.0, 3.0];
        // Frames at 0.1 s steps starting at 0.05 s.
        let got = sample_at(&s, 0.1, 0.05, &[0.25, 0.65, -1.0, 9.0, f64::NAN], 0.06);
        assert_eq!(got, vec![5.0, 3.0, 0.0, 0.0, 0.0]);
        // A window narrower than a hop takes the nearest frame.
        assert_eq!(sample_at(&s, 0.1, 0.05, &[0.27, 0.33], 0.01), vec![5.0, 2.0]);
        // A non-finite nearest frame gives 0, like in the window branch.
        let bad = [0.0, f32::NAN, f32::INFINITY, 1.0];
        assert_eq!(sample_at(&bad, 0.1, 0.05, &[0.19, 0.21, 0.31], 0.01), vec![0.0, 0.0, 1.0]);
        assert_eq!(sample_at(&[],0.1, 0.0, &[1.0], 0.05), vec![0.0]);
        let x = crate::analysis::synth::click_track(120.0, 10.0, 22050);
        let r = beats(&x, 22050, &AtomicBool::new(false)).unwrap();
        assert_eq!(r.onset.len(), r.beats.len());
        assert!(r.onset.iter().all(|v| *v > 0.5), "{:?}", r.onset);
    }

    #[test]
    fn trimming_handles_empty_and_silent_beats() {
        assert!(trim_to_strong(&[], &[0.0; 10]).is_empty());
        assert!(trim_to_strong(&[2, 5, 8], &[0.0; 10]).is_empty());
        let mut env = vec![0.0; 20];
        env[9] = 1.0;
        assert_eq!(trim_to_strong(&[1, 9, 18], &env), &[9]);
        // Beat frames beyond the envelope do not panic.
        assert!(trim_to_strong(&[50], &env).is_empty());
    }
}

