//! STFT, peak-picked log-frequency (semitone) spectrum, tuning estimate,
//! treble and bass chroma.

use crate::protocol::{EResult, ErrorCode, err};
use rustfft::{FftPlanner, num_complex::Complex};
use std::sync::atomic::{AtomicBool, Ordering};

/// Lowest semitone bin (A1, MIDI 33) and highest (C7, MIDI 96).
pub const MIDI_LO: i32 = 33;
pub const MIDI_HI: i32 = 96;
pub const N_SEMI: usize = (MIDI_HI - MIDI_LO + 1) as usize;

/// Treble chroma uses MIDI 45 (A2) and up, bass chroma MIDI 33..=57 (A1–A3).
const TREBLE_LO: i32 = 45;
const BASS_HI: i32 = 57;

pub fn hann(n: usize) -> Vec<f32> {
    (0..n)
        .map(|i| 0.5 - 0.5 * (2.0 * std::f32::consts::PI * i as f32 / n as f32).cos())
        .collect()
}

/// Number of frames [`stft_for_each`] calls back for `len` samples.
pub fn stft_frames(len: usize, n: usize, hop: usize) -> usize {
    if len <= n { 1 } else { 1 + (len - n).div_ceil(hop) }
}

/// Magnitude STFT with a Hann window. Frame `t` covers samples
/// `t*hop .. t*hop+n` (zero padded at the end). Calls `per_frame` with every
/// magnitude spectrum (`n/2+1` values) so callers need not store them.
pub fn stft_for_each(
    x: &[f32],
    n: usize,
    hop: usize,
    cancel: &AtomicBool,
    mut per_frame: impl FnMut(usize, &[f32]),
) -> EResult<usize> {
    let win = hann(n);
    let fft = FftPlanner::<f32>::new().plan_fft_forward(n);
    let mut buf = vec![Complex::new(0.0f32, 0.0); n];
    let mut scratch = vec![Complex::new(0.0f32, 0.0); fft.get_inplace_scratch_len()];
    let mut mag = vec![0.0f32; n / 2 + 1];
    let frames = stft_frames(x.len(), n, hop);
    for t in 0..frames {
        if t % 64 == 0 && cancel.load(Ordering::Relaxed) {
            return err(ErrorCode::Cancelled, "cancelled");
        }
        let start = t * hop;
        for i in 0..n {
            let s = x.get(start + i).copied().unwrap_or(0.0);
            buf[i] = Complex::new(s * win[i], 0.0);
        }
        fft.process_with_scratch(&mut buf, &mut scratch);
        for (k, m) in mag.iter_mut().enumerate() {
            *m = buf[k].norm();
        }
        per_frame(t, &mag);
    }
    Ok(frames)
}

/// A spectral peak: refined frequency (Hz) and amplitude.
#[derive(Clone, Copy, Debug)]
pub struct Peak {
    pub freq: f32,
    pub amp: f32,
}

/// Local maxima above -60 dB of the frame maximum, frequency refined by
/// parabolic interpolation of the log magnitude.
pub fn pick_peaks(mag: &[f32], rate: f32, n: usize, fmin: f32, fmax: f32) -> Vec<Peak> {
    let mut peaks = Vec::new();
    // A peak needs a neighbour on each side (`mag.len() - 2` underflowed
    // below 2 bins). The level floor comes from finite bins only: one +Inf
    // bin made it +Inf and dropped every finite peak.
    if mag.len() < 3 {
        return peaks;
    }
    let maxv = mag.iter().cloned().filter(|v| v.is_finite()).fold(0.0f32, f32::max);
    if maxv <= 1e-9 {
        return peaks;
    }
    let floor = maxv * 1e-3;
    let bin_hz = rate / n as f32;
    let k_lo = ((fmin / bin_hz).floor() as usize).max(1);
    let k_hi = ((fmax / bin_hz).ceil() as usize).min(mag.len() - 2);
    for k in k_lo..=k_hi {
        let b = mag[k];
        // Non-finite neighbours (a frame with NaN/Inf input) would give a
        // NaN frequency or amplitude.
        let (a, c) = (mag[k - 1], mag[k + 1]);
        if !b.is_finite() || !a.is_finite() || !c.is_finite() || b < floor || b <= a || b < c {
            continue;
        }
        let (la, lb, lc) = ((mag[k - 1] + 1e-12).ln(), (b + 1e-12).ln(), (mag[k + 1] + 1e-12).ln());
        let den = la - 2.0 * lb + lc;
        let d = if den.abs() > 1e-12 { (0.5 * (la - lc) / den).clamp(-0.5, 0.5) } else { 0.0 };
        let amp = (lb - 0.25 * (la - lc) * d).exp();
        peaks.push(Peak { freq: (k as f32 + d) * bin_hz, amp });
    }
    peaks
}

/// Estimate the tuning offset in semitones (−0.5..0.5) relative to A4 = 440 Hz
/// from all spectral peaks (weighted circular mean of the deviations).
pub fn estimate_tuning(frames_peaks: &[Vec<Peak>]) -> f32 {
    estimate_tuning_with_agreement(frames_peaks).0
}

/// Tuning (semitones) and how well the peaks agree on it: the resultant
/// length 0…1 of the weighted circular mean (≈ 0 for gliding or vibrato
/// pitches that cover all deviations, high for in-tune music).
fn estimate_tuning_with_agreement(frames_peaks: &[Vec<Peak>]) -> (f32, f32) {
    let (mut s, mut c, mut wsum) = (0.0f64, 0.0f64, 0.0f64);
    for peaks in frames_peaks {
        for p in peaks {
            if p.freq < 100.0 || p.freq > 2000.0 || !p.amp.is_finite() {
                continue;
            }
            let semis = 12.0 * (p.freq as f64 / 440.0).log2();
            let dev = semis - semis.round();
            let w = p.amp as f64;
            let a = 2.0 * std::f64::consts::PI * dev;
            s += w * a.sin();
            c += w * a.cos();
            wsum += w;
        }
    }
    if (s == 0.0 && c == 0.0) || wsum <= 0.0 {
        return (0.0, 0.0);
    }
    let t = (s.atan2(c) / (2.0 * std::f64::consts::PI)) as f32;
    let r = ((s * s + c * c).sqrt() / wsum) as f32;
    if t.is_finite() && r.is_finite() { (t, r) } else { (0.0, 0.0) }
}

/// Map the peaks of a frame to semitone bins MIDI 33..=96 (power sum).
pub fn semitone_frame(peaks: &[Peak], tuning: f32) -> [f32; N_SEMI] {
    let mut v = [0.0f32; N_SEMI];
    for p in peaks {
        let midi = 69.0 + 12.0 * (p.freq / 440.0).log2() - tuning;
        let m = midi.round() as i32;
        if (MIDI_LO..=MIDI_HI).contains(&m) {
            v[(m - MIDI_LO) as usize] += p.amp * p.amp;
        }
    }
    for x in v.iter_mut() {
        *x = x.sqrt();
    }
    v
}

/// Harmonic weighting: remove the part of a bin that is explained by the
/// 3rd, 5th and 7th harmonic of a lower note (+19, +28, +34 semitones). These
/// harmonics land on other pitch classes (fifth, major third, minor seventh)
/// and would turn e.g. a strong F# bass into an F# major chord.
pub fn suppress_harmonics(v: &[f32; N_SEMI]) -> [f32; N_SEMI] {
    const HARMONICS: [(usize, f32); 3] = [(19, 0.3), (28, 0.35), (34, 0.25)];
    let mut out = *v;
    for (m, amp) in v.iter().enumerate() {
        for (off, a) in HARMONICS {
            if m + off < N_SEMI {
                out[m + off] = (out[m + off] - a * amp).max(0.0);
            }
        }
    }
    out
}

/// Chroma features of one analysis frame.
#[derive(Clone, Debug)]
pub struct ChromaFrame {
    pub treble: [f32; 12],
    pub bass: [f32; 12],
    /// Linear energy (sum of semitone amplitudes), for silence detection.
    pub energy: f32,
}

/// Result of the chroma stage.
pub struct ChromaResult {
    pub frames: Vec<ChromaFrame>,
    /// Seconds per frame hop and time of frame 0's centre.
    pub hop_s: f64,
    pub offset_s: f64,
    pub tuning: f32,
}

/// Full chroma pipeline: STFT 4096/2048 → peaks → tuning → semitone
/// spectrum → log compression → whitening → treble + bass chroma.
pub fn chroma(x: &[f32], rate: u32, cancel: &AtomicBool) -> EResult<ChromaResult> {
    const N: usize = 4096;
    const HOP: usize = 2048;
    let r = rate as f32;
    let mut all_peaks: Vec<Vec<Peak>> = Vec::new();
    stft_for_each(x, N, HOP, cancel, |_, mag| {
        all_peaks.push(pick_peaks(mag, r, N, 50.0, 2200.0));
    })?;
    let tuning = estimate_tuning(&all_peaks);
    let semis: Vec<[f32; N_SEMI]> =
        all_peaks.iter().map(|p| suppress_harmonics(&semitone_frame(p, tuning))).collect();
    let gmax = semis.iter().flat_map(|f| f.iter()).cloned().fold(0.0f32, f32::max).max(1e-9);
    let mut frames = Vec::with_capacity(semis.len());
    for f in &semis {
        if cancel.load(Ordering::Relaxed) {
            return err(ErrorCode::Cancelled, "cancelled");
        }
        let energy: f32 = f.iter().sum();
        // Log compression relative to the loudest bin of the song.
        let mut l = [0.0f32; N_SEMI];
        for (i, v) in f.iter().enumerate() {
            l[i] = (1.0 + 100.0 * v / gmax).ln();
        }
        // Spectral whitening: remove the local mean over one octave.
        let mut w = [0.0f32; N_SEMI];
        for i in 0..N_SEMI {
            let lo = i.saturating_sub(6);
            let hi = (i + 6).min(N_SEMI - 1);
            let mean = l[lo..=hi].iter().sum::<f32>() / (hi - lo + 1) as f32;
            w[i] = (l[i] - mean).max(0.0);
        }
        let mut treble = [0.0f32; 12];
        let mut bass = [0.0f32; 12];
        for (i, v) in w.iter().enumerate() {
            let midi = MIDI_LO + i as i32;
            let pc = (midi % 12) as usize;
            if midi >= TREBLE_LO {
                treble[pc] += v;
            }
            if midi <= BASS_HI {
                // Lower notes weigh more in the bass chroma.
                let wgt = 1.0 - 0.5 * (midi - MIDI_LO) as f32 / (BASS_HI - MIDI_LO) as f32;
                bass[pc] += v * wgt;
            }
        }
        frames.push(ChromaFrame { treble, bass, energy });
    }
    Ok(ChromaResult {
        frames,
        hop_s: HOP as f64 / rate as f64,
        offset_s: (N / 2) as f64 / rate as f64,
        tuning,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::synth;

    #[test]
    fn tuning_estimate_finds_detune() {
        let rate = 22050;
        // A major chord 30 cents sharp.
        let x = synth::chord_tone(&[57, 61, 64, 69], 3.0, rate, 0.30);
        let c = chroma(&x, rate, &AtomicBool::new(false)).unwrap();
        assert!((c.tuning - 0.30).abs() < 0.08, "tuning {}", c.tuning);
    }

    /// agy r1 #17: a +Inf bin no longer hides the finite peaks, and fewer
    /// than 3 bins give no peaks instead of an index underflow.
    #[test]
    fn pick_peaks_ignores_inf_bins_and_short_spectra() {
        let (rate, n) = (22050.0, 2048);
        let mut mag = vec![0.001f32; n / 2 + 1];
        for k in [40usize, 80, 120] {
            mag[k] = 1.0;
            mag[k - 1] = 0.5;
            mag[k + 1] = 0.5;
        }
        let clean = pick_peaks(&mag, rate, n, 50.0, 2200.0);
        assert_eq!(clean.len(), 3);
        let mut bad = mag.clone();
        bad[150] = f32::INFINITY;
        let got = pick_peaks(&bad, rate, n, 50.0, 2200.0);
        assert_eq!(got.len(), 3, "finite peaks dropped next to an Inf bin");
        for (g, c) in got.iter().zip(&clean) {
            assert_eq!((g.freq, g.amp), (c.freq, c.amp));
        }
        for len in 0..3 {
            assert!(pick_peaks(&vec![1.0; len], rate, n, 0.0, 22050.0).is_empty(), "len {len}");
        }
    }

    #[test]
    fn chroma_of_c_major_triad() {
        let rate = 22050;
        let x = synth::chord_tone(&[48, 60, 64, 67], 2.0, rate, 0.0);
        let c = chroma(&x, rate, &AtomicBool::new(false)).unwrap();
        let mid = &c.frames[c.frames.len() / 2];
        let mut order: Vec<usize> = (0..12).collect();
        order.sort_by(|a, b| mid.treble[*b].partial_cmp(&mid.treble[*a]).unwrap());
        let mut top: Vec<usize> = order[..3].to_vec();
        top.sort();
        assert_eq!(top, vec![0, 4, 7]);
        let bass_max = (0..12).max_by(|a, b| mid.bass[*a].partial_cmp(&mid.bass[*b]).unwrap());
        assert_eq!(bass_max, Some(0));
    }
}
