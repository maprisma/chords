//! Band & instrument analysis: lightweight dual-stream STFT + HPSS
//! (Harmonic-Percussive Source Separation) in pure Rust (zero external tools).
//!
//! - Stream A (1024/512 at 22050 Hz, 128 compressed bands, Wiener HPSS with
//!   separation margin): extracts kick, snare, and hi-hat hits with acoustic
//!   and track-level false-positive guards so solo acoustic guitar never gets
//!   tagged as drums.
//! - Stream B (8x zero-phase decimation to 2756.25 Hz, 1024/128 = 2.69 Hz/bin,
//!   kick-suppressing HPSS): extracts a playable bass line (MIDI 28..=55,
//!   E1..G3) with phantom sub-octave rejection, 29-state Viterbi tracking,
//!   re-attack splitting, and a solo-guitar guard.

use crate::analysis::chords::{FLAT_NAMES, SHARP_NAMES};
use crate::analysis::melody::Melody;
use crate::analysis::spectrum::{hann, pick_peaks};
use crate::analysis::ChordOut;
use crate::protocol::{EResult, ErrorCode, err};
use rustfft::{Fft, FftPlanner, num_complex::Complex};
use serde::Serialize;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

const BASS_MIDI_LO: i32 = 28; // E1 (41.2 Hz)
const BASS_MIDI_HI: i32 = 55; // G3 (196.0 Hz)
const N_BASS_NOTES: usize = (BASS_MIDI_HI - BASS_MIDI_LO + 1) as usize; // 28
const REST_STATE: usize = N_BASS_NOTES;
const N_STATES: usize = N_BASS_NOTES + 1; // 29

const N_A: usize = 1024;
const HOP_A: usize = 512;
const BANDS_A: usize = 128;
const LT_A: usize = 15;
const LF_A: usize = 11;

const N_B: usize = 1024;
const HOP_B: usize = 128;
const BIN_B_LO: usize = 10;
const BIN_B_HI: usize = 300;
const N_BINS_B: usize = BIN_B_HI - BIN_B_LO + 1; // 291
const LT_B: usize = 5;
const LF_B: usize = 15;

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct BassNote {
    pub start: f64,
    pub end: f64,
    pub midi: i32,
    pub velocity: f64,
    pub confidence: f64,
}

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct DrumHit {
    pub time: f64,
    pub kind: &'static str,
    pub velocity: f64,
}

#[derive(Clone, Debug, Serialize, PartialEq, Default)]
pub struct BandAnalysis {
    pub is_band: bool,
    pub instruments: Vec<String>,
    pub bass: Vec<BassNote>,
    pub drums: Vec<DrumHit>,
}

/// Per-beat drum onsets (`kick`, `snare`, `hat`), low-band energy (`bass`)
/// and frame level (`rms`), one value per beat (see [`BandRaw::beat_levels`]).
#[derive(Clone, Debug, Default)]
pub struct BeatLevels {
    pub kick: Vec<f32>,
    pub snare: Vec<f32>,
    pub hat: Vec<f32>,
    pub bass: Vec<f32>,
    pub rms: Vec<f32>,
}

/// Intermediate spectral/HPSS extraction computed in parallel with chords & melody.
pub struct BandRaw {
    rate: u32,
    // Stream A summaries per frame
    hop_a_s: f64,
    frame_rms: Vec<f32>,
    perc_ratio_frame: Vec<f32>,
    mid_harm_rms: Vec<f32>,
    mid_harm_share: Vec<f32>,
    e_kick: Vec<f32>,
    e_sub_kick: Vec<f32>,
    e_mid_kick: Vec<f32>,
    e_snare: Vec<f32>,
    e_wire: Vec<f32>,
    e_hat: Vec<f32>,
    o_kick: Vec<f32>,
    o_snare: Vec<f32>,
    o_hat: Vec<f32>,
    kick_perc_dom: Vec<f32>,
    snare_perc_dom: Vec<f32>,
    snare_flat: Vec<f32>,
    hat_perc_dom: Vec<f32>,
    hat_flat: Vec<f32>,
    // Stream B (8x decimated low-freq harmonic frames)
    dec_rate: f32,
    hop_b_s: f64,
    h_b: Vec<[f32; N_BINS_B]>,
    low_b_rms: Vec<f32>,
    sub_guitar_rms: Vec<f32>,
    guitar_body_rms: Vec<f32>,
    low_41_165_rms: Vec<f32>,
    mid_165_1200_rms: Vec<f32>,
    low_41_130_rms: Vec<f32>,
    mid_130_1200_rms: Vec<f32>,
}

fn r3(x: f64) -> f64 {
    // NaN/Inf would be `null` in the JSON reply.
    if x.is_finite() { (x * 1000.0).round() / 1000.0 } else { 0.0 }
}

fn percentile(vals: &[f32], q: f32) -> f32 {
    if vals.is_empty() {
        return 0.0;
    }
    let mut v: Vec<f32> = vals.iter().copied().filter(|x| x.is_finite()).collect();
    if v.is_empty() {
        return 0.0;
    }
    v.sort_by(|a, b| a.total_cmp(b));
    let idx = ((v.len() - 1) as f32 * q.clamp(0.0, 1.0)).round() as usize;
    v[idx]
}

fn median_in_place(buf: &mut [f32]) -> f32 {
    let n = buf.len();
    if n == 0 {
        return 0.0;
    }
    let mid = n / 2;
    let (_, m, _) = buf.select_nth_unstable_by(mid, |a, b| a.total_cmp(b));
    *m
}

/// Fast sliding median along a 1D slice with fixed odd window `K`.
fn sliding_median_1d<const K: usize>(src: &[f32], dst: &mut [f32]) {
    let n = src.len();
    let half = K / 2;
    let mut win = [0.0f32; K];
    for (i, out) in dst.iter_mut().enumerate().take(n) {
        for (j, w) in win.iter_mut().enumerate() {
            let idx = (i + j).saturating_sub(half).min(n - 1);
            *w = src[idx];
        }
        *out = median_in_place(&mut win);
    }
}

/// 128-band bin boundaries covering `k = 1..513` of a 1024-pt FFT.
fn band_range_a(b: usize) -> (usize, usize) {
    if b < 32 {
        (1 + b, 2 + b)
    } else if b < 64 {
        let i = b - 32;
        (33 + i * 2, 35 + i * 2)
    } else if b < 96 {
        let i = b - 64;
        (97 + i * 4, 101 + i * 4)
    } else {
        let i = b - 96;
        (225 + i * 9, 234 + i * 9)
    }
}

/// Zero-phase 2x decimation with a symmetric 11-tap half-band FIR.
fn decimate_2x(x: &[f32]) -> Vec<f32> {
    if x.is_empty() {
        return Vec::new();
    }
    const C0: f32 = 0.5;
    const C1: f32 = 0.29821;
    const C3: f32 = -0.05720;
    const C5: f32 = 0.00900;
    let n = x.len();
    let out_len = n.div_ceil(2);
    let get = |idx: isize| -> f32 {
        let i = idx.clamp(0, n as isize - 1) as usize;
        let v = x[i];
        if v.is_finite() { v } else { 0.0 }
    };
    let mut out = Vec::with_capacity(out_len);
    for i in 0..out_len {
        let c = (i * 2) as isize;
        let y = C0 * get(c)
            + C1 * (get(c - 1) + get(c + 1))
            + C3 * (get(c - 3) + get(c + 3))
            + C5 * (get(c - 5) + get(c + 5));
        out.push(y);
    }
    out
}

fn decimate_8x(x: &[f32]) -> Vec<f32> {
    let d2 = decimate_2x(x);
    let d4 = decimate_2x(&d2);
    decimate_2x(&d4)
}

fn band_rms(v: &[f32], lo: usize, hi_incl: usize) -> f32 {
    let hi = hi_incl.min(v.len().saturating_sub(1));
    if lo > hi {
        return 0.0;
    }
    let mut sum = 0.0f32;
    for &x in &v[lo..=hi] {
        sum += x * x;
    }
    (sum / (hi - lo + 1) as f32).sqrt()
}

fn band_flatness(v: &[f32], lo: usize, hi_incl: usize) -> f32 {
    let hi = hi_incl.min(v.len().saturating_sub(1));
    if lo > hi {
        return 0.0;
    }
    let n = (hi - lo + 1) as f32;
    let mut log_sum = 0.0f32;
    let mut arith = 0.0f32;
    for &x in &v[lo..=hi] {
        let a = x.max(0.0);
        log_sum += (a + 1e-9).ln();
        arith += a;
    }
    let mean = arith / n;
    if mean <= 1e-7 {
        return 0.0;
    }
    ((log_sum / n).exp() / mean).clamp(0.0, 1.0)
}

/// Extract Stream A (percussion & band features) and Stream B (bass HPSS),
/// reporting the progress (0…1) in `meter`.
pub fn extract_metered(x: &[f32], rate: u32, cancel: &AtomicBool, meter: &super::Meter) -> EResult<BandRaw> {
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    let n_threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(2).clamp(1, 4);

    // ---- Stream A: 1024/512 STFT -> 128-band compressed spectrogram ----
    let frames_a = if x.len() <= N_A { 1 } else { 1 + (x.len() - N_A).div_ceil(HOP_A) };
    let win_a = hann(N_A);
    let fft_a: Arc<dyn Fft<f32>> = FftPlanner::<f32>::new().plan_fft_forward(N_A);
    let mut s_a = vec![[0.0f32; BANDS_A]; frames_a];

    let chunk_a = frames_a.div_ceil(n_threads).max(1);
    let done_a = std::sync::atomic::AtomicUsize::new(0);
    std::thread::scope(|sc| -> EResult<()> {
        let mut handles = Vec::new();
        for (ci, slice) in s_a.chunks_mut(chunk_a).enumerate() {
            let start_frame = ci * chunk_a;
            let fft = fft_a.clone();
            let win = &win_a;
            let done_a = &done_a;
            handles.push(sc.spawn(move || -> EResult<()> {
                let mut buf = vec![Complex::new(0.0f32, 0.0); N_A];
                let mut scratch = vec![Complex::new(0.0f32, 0.0); fft.get_inplace_scratch_len()];
                let mut mag = vec![0.0f32; N_A / 2 + 1];
                for (local_t, row) in slice.iter_mut().enumerate() {
                    if local_t % 128 == 0 {
                        if cancel.load(Ordering::Relaxed) {
                            return err(ErrorCode::Cancelled, "cancelled");
                        }
                        if local_t > 0 {
                            let d = done_a.fetch_add(128, Ordering::Relaxed) + 128;
                            meter.set(0.2 * (d as f64 / frames_a as f64).min(1.0));
                        }
                    }
                    let base = (start_frame + local_t) * HOP_A;
                    for i in 0..N_A {
                        let s = x.get(base + i).copied().unwrap_or(0.0);
                        let clean = if s.is_finite() { s } else { 0.0 };
                        buf[i] = Complex::new(clean * win[i], 0.0);
                    }
                    fft.process_with_scratch(&mut buf, &mut scratch);
                    for (k, m) in mag.iter_mut().enumerate() {
                        *m = buf[k].norm();
                    }
                    for (b, slot) in row.iter_mut().enumerate() {
                        let (lo, hi) = band_range_a(b);
                        let mut sum = 0.0f32;
                        for &v in &mag[lo..hi] {
                            sum += v * v;
                        }
                        *slot = (sum / (hi - lo) as f32).sqrt();
                    }
                }
                Ok(())
            }));
        }
        for h in handles {
            h.join().unwrap_or_else(|_| err(ErrorCode::Internal, "band stream A panic"))?;
        }
        Ok(())
    })?;

    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }

    meter.set(0.2);
    // Stream A time median (harmonic ridge, LT_A = 15) across bands.
    let mut h_med_a = vec![[0.0f32; BANDS_A]; frames_a];
    {
        let mut col_in = vec![0.0f32; frames_a];
        let mut col_out = vec![0.0f32; frames_a];
        for b in 0..BANDS_A {
            if b % 16 == 0 {
                meter.set(0.2 + 0.1 * b as f64 / BANDS_A as f64);
            }
            if b % 16 == 0 && cancel.load(Ordering::Relaxed) {
                return err(ErrorCode::Cancelled, "cancelled");
            }
            for t in 0..frames_a {
                col_in[t] = s_a[t][b];
            }
            sliding_median_1d::<LT_A>(&col_in, &mut col_out);
            for t in 0..frames_a {
                h_med_a[t][b] = col_out[t];
            }
        }
    }

    // Track-level normalization gain for log-compressed percussive flux.
    let frame_rms: Vec<f32> = s_a.iter().map(|r| band_rms(r, 0, BANDS_A - 1)).collect();
    let s_p95 = percentile(&frame_rms, 0.95).max(1e-6);
    let flux_gain = 1000.0 / s_p95;

    let mut perc_ratio_frame = vec![0.0f32; frames_a];
    let mut mid_harm_rms = vec![0.0f32; frames_a];
    let mut mid_harm_share = vec![0.0f32; frames_a];
    let mut e_kick = vec![0.0f32; frames_a];
    let mut e_sub_kick = vec![0.0f32; frames_a];
    let mut e_mid_kick = vec![0.0f32; frames_a];
    let mut e_snare = vec![0.0f32; frames_a];
    let mut e_wire = vec![0.0f32; frames_a];
    let mut e_hat = vec![0.0f32; frames_a];
    let mut kick_perc_dom = vec![0.0f32; frames_a];
    let mut snare_perc_dom = vec![0.0f32; frames_a];
    let mut snare_flat = vec![0.0f32; frames_a];
    let mut hat_perc_dom = vec![0.0f32; frames_a];
    let mut hat_flat = vec![0.0f32; frames_a];
    let mut f_kick = vec![0.0f32; frames_a];
    let mut f_snare = vec![0.0f32; frames_a];
    let mut f_hat = vec![0.0f32; frames_a];

    let mut p_med = [0.0f32; BANDS_A];
    let mut h_row = [0.0f32; BANDS_A];
    let mut p_soft = [0.0f32; BANDS_A];
    let mut p_strict = [0.0f32; BANDS_A];
    let mut prev_log_p = [0.0f32; BANDS_A];

    for t in 0..frames_a {
        if t % 256 == 0 {
            meter.set(0.3 + 0.25 * t as f64 / frames_a as f64);
        }
        if t % 256 == 0 && cancel.load(Ordering::Relaxed) {
            return err(ErrorCode::Cancelled, "cancelled");
        }
        sliding_median_1d::<LF_A>(&s_a[t], &mut p_med);
        let mut sum_s2 = 0.0f32;
        let mut sum_ps2 = 0.0f32;
        let mut sum_mid_h2 = 0.0f32;
        let mut sum_h2 = 0.0f32;
        let mut k_p2 = 0.0f32;
        let mut k_h2 = 0.0f32;
        let mut sn_p2 = 0.0f32;
        let mut sn_h2 = 0.0f32;
        let mut ht_p2 = 0.0f32;
        let mut ht_h2 = 0.0f32;

        for b in 0..BANDS_A {
            let s = s_a[t][b];
            let h = h_med_a[t][b];
            let p = p_med[b];
            let denom = h * h + p * p + 1e-12;
            let mh = (h * h) / denom;
            let mp = (p * p) / denom;
            let hb = s * mh;
            let ps = s * mp;
            let pb = if p > 1.15 * h { ps } else { 0.0 };
            h_row[b] = hb;
            p_soft[b] = ps;
            p_strict[b] = pb;
            sum_s2 += s * s;
            sum_ps2 += ps * ps;
            sum_h2 += hb * hb;
            if (6..=70).contains(&b) {
                sum_mid_h2 += hb * hb;
            }
            if (1..=6).contains(&b) {
                k_p2 += ps * ps;
                k_h2 += hb * hb;
            }
            if (7..=70).contains(&b) {
                sn_p2 += ps * ps;
                sn_h2 += hb * hb;
            }
            if (96..=127).contains(&b) {
                ht_p2 += ps * ps;
                ht_h2 += hb * hb;
            }
        }

        perc_ratio_frame[t] = if sum_s2 > 1e-12 { sum_ps2 / sum_s2 } else { 0.0 };
        mid_harm_rms[t] = band_rms(&h_row, 6, 70);
        mid_harm_share[t] = if sum_h2 > 1e-12 { sum_mid_h2 / sum_h2 } else { 0.0 };
        e_kick[t] = band_rms(&p_soft, 1, 6);
        e_sub_kick[t] = band_rms(&p_soft, 1, 3);
        e_mid_kick[t] = band_rms(&p_soft, 4, 6);
        e_snare[t] = band_rms(&p_soft, 7, 70);
        e_wire[t] = band_rms(&p_soft, 71, 110);
        e_hat[t] = band_rms(&p_soft, 96, 127);

        kick_perc_dom[t] = k_p2 / (k_p2 + k_h2 + 1e-12);
        snare_perc_dom[t] = sn_p2 / (sn_p2 + sn_h2 + 1e-12);
        hat_perc_dom[t] = ht_p2 / (ht_p2 + ht_h2 + 1e-12);
        snare_flat[t] = band_flatness(&p_soft, 7, 70);
        hat_flat[t] = band_flatness(&p_soft, 96, 127);

        let mut fk = 0.0f32;
        let mut fsn = 0.0f32;
        let mut fht = 0.0f32;
        for b in 0..BANDS_A {
            let lp = (1.0 + flux_gain * p_strict[b]).ln();
            let d = (lp - prev_log_p[b]).max(0.0);
            prev_log_p[b] = lp;
            if (1..=6).contains(&b) {
                fk += d;
            } else if (7..=70).contains(&b) {
                fsn += d;
            }
            if (96..=127).contains(&b) {
                fht += d;
            }
        }
        if t > 0 {
            f_kick[t] = fk / 6.0;
            f_snare[t] = fsn / 64.0;
            f_hat[t] = fht / 32.0;
        }
    }

    let o_kick = local_mean_rectify(&f_kick, 10);
    let o_snare = local_mean_rectify(&f_snare, 10);
    let o_hat = local_mean_rectify(&f_hat, 10);
    drop(s_a);
    drop(h_med_a);

    meter.set(0.55);
    // ---- Stream B: 8x decimated high-res low-frequency bass HPSS ----
    let dec = decimate_8x(x);
    meter.set(0.6);
    let dec_rate = rate as f32 / 8.0;
    let frames_b = if dec.len() <= N_B { 1 } else { 1 + (dec.len() - N_B).div_ceil(HOP_B) };
    let win_b = hann(N_B);
    let fft_b: Arc<dyn Fft<f32>> = FftPlanner::<f32>::new().plan_fft_forward(N_B);
    let mut s_b = vec![[0.0f32; N_BINS_B]; frames_b];
    // Additional broadband energy summaries from the 1024-pt decimated FFT (0..1378 Hz).
    let mut sub_guitar_rms = vec![0.0f32; frames_b];
    let mut guitar_body_rms = vec![0.0f32; frames_b];
    let mut low_41_165_rms = vec![0.0f32; frames_b];
    let mut mid_165_1200_rms = vec![0.0f32; frames_b];
    let mut low_41_130_rms = vec![0.0f32; frames_b];
    let mut mid_130_1200_rms = vec![0.0f32; frames_b];

    let bin_hz_b = dec_rate / N_B as f32;
    let b_hz = |hz: f32| -> usize { (hz / bin_hz_b).round().clamp(1.0, (N_B / 2) as f32) as usize };
    let k_40 = b_hz(40.0);
    let k_78 = b_hz(78.0);
    let k_100 = b_hz(100.0);
    let k_130 = b_hz(130.0);
    let k_165 = b_hz(165.0);
    let k_600 = b_hz(600.0);
    let k_1200 = b_hz(1200.0);

    {
        let mut buf = vec![Complex::new(0.0f32, 0.0); N_B];
        let mut scratch = vec![Complex::new(0.0f32, 0.0); fft_b.get_inplace_scratch_len()];
        let mut mag = vec![0.0f32; N_B / 2 + 1];
        for t in 0..frames_b {
            if t % 128 == 0 {
                meter.set(0.6 + 0.15 * t as f64 / frames_b as f64);
            }
            if t % 128 == 0 && cancel.load(Ordering::Relaxed) {
                return err(ErrorCode::Cancelled, "cancelled");
            }
            let base = t * HOP_B;
            for i in 0..N_B {
                let s = dec.get(base + i).copied().unwrap_or(0.0);
                buf[i] = Complex::new(s * win_b[i], 0.0);
            }
            fft_b.process_with_scratch(&mut buf, &mut scratch);
            for (k, m) in mag.iter_mut().enumerate() {
                *m = buf[k].norm();
            }
            s_b[t].copy_from_slice(&mag[BIN_B_LO..=BIN_B_HI]);
            sub_guitar_rms[t] = band_rms(&mag, k_40, k_78);
            guitar_body_rms[t] = band_rms(&mag, k_100, k_600);
            low_41_165_rms[t] = band_rms(&mag, k_40, k_165);
            mid_165_1200_rms[t] = band_rms(&mag, k_165, k_1200);
            low_41_130_rms[t] = band_rms(&mag, k_40, k_130);
            mid_130_1200_rms[t] = band_rms(&mag, k_130, k_1200);
        }
    }

    meter.set(0.75);
    // Kick-suppressing HPSS on s_b (LT_B = 5, LF_B = 15, kick-biased mask 1.5*p).
    let mut h_med_b = vec![[0.0f32; N_BINS_B]; frames_b];
    {
        let mut col_in = vec![0.0f32; frames_b];
        let mut col_out = vec![0.0f32; frames_b];
        for b in 0..N_BINS_B {
            if b % 32 == 0 {
                meter.set(0.75 + 0.1 * b as f64 / N_BINS_B as f64);
            }
            if b % 32 == 0 && cancel.load(Ordering::Relaxed) {
                return err(ErrorCode::Cancelled, "cancelled");
            }
            for t in 0..frames_b {
                col_in[t] = s_b[t][b];
            }
            sliding_median_1d::<LT_B>(&col_in, &mut col_out);
            for t in 0..frames_b {
                h_med_b[t][b] = col_out[t];
            }
        }
    }

    let mut h_b = s_b;
    let mut low_b_rms = vec![0.0f32; frames_b];
    let mut p_med_b = [0.0f32; N_BINS_B];
    let rel_32 = b_hz(32.0).saturating_sub(BIN_B_LO);
    let rel_205 = b_hz(205.0).saturating_sub(BIN_B_LO).min(N_BINS_B - 1);

    for t in 0..frames_b {
        if t % 256 == 0 {
            meter.set(0.85 + 0.15 * t as f64 / frames_b as f64);
        }
        if t % 256 == 0 && cancel.load(Ordering::Relaxed) {
            return err(ErrorCode::Cancelled, "cancelled");
        }
        sliding_median_1d::<LF_B>(&h_b[t], &mut p_med_b);
        for b in 0..N_BINS_B {
            let h = h_med_b[t][b];
            let p = p_med_b[b];
            let mask = (h * h) / (h * h + (1.5 * p) * (1.5 * p) + 1e-12);
            h_b[t][b] *= mask;
        }
        low_b_rms[t] = band_rms(&h_b[t], rel_32, rel_205);
    }
    drop(h_med_b);

    meter.set(1.0);
    Ok(BandRaw {
        rate,
        hop_a_s: HOP_A as f64 / rate as f64,
        frame_rms,
        perc_ratio_frame,
        mid_harm_rms,
        mid_harm_share,
        e_kick,
        e_sub_kick,
        e_mid_kick,
        e_snare,
        e_wire,
        e_hat,
        o_kick,
        o_snare,
        o_hat,
        kick_perc_dom,
        snare_perc_dom,
        snare_flat,
        hat_perc_dom,
        hat_flat,
        dec_rate,
        hop_b_s: HOP_B as f64 / dec_rate as f64,
        h_b,
        low_b_rms,
        sub_guitar_rms,
        guitar_body_rms,
        low_41_165_rms,
        mid_165_1200_rms,
        low_41_130_rms,
        mid_130_1200_rms,
    })
}

fn local_mean_rectify(x: &[f32], half: usize) -> Vec<f32> {
    let n = x.len();
    if n == 0 {
        return Vec::new();
    }
    let mut pref = vec![0.0f64; n + 1];
    for (i, &v) in x.iter().enumerate() {
        pref[i + 1] = pref[i] + v as f64;
    }
    let mut out = vec![0.0f32; n];
    for i in 0..n {
        let lo = i.saturating_sub(half);
        let hi = (i + half + 1).min(n);
        let mean = ((pref[hi] - pref[lo]) / (hi - lo) as f64) as f32;
        out[i] = (x[i] - mean).max(0.0);
    }
    out
}

fn active_mean(v: &[f32], active: &[bool]) -> f32 {
    let mut sum = 0.0f64;
    let mut cnt = 0usize;
    for (&val, &act) in v.iter().zip(active.iter()) {
        if act && val.is_finite() {
            sum += val as f64;
            cnt += 1;
        }
    }
    if cnt == 0 { 1e-4 } else { ((sum / cnt as f64) as f32).max(1e-4) }
}

fn chord_root_pc(label: &str) -> Option<i32> {
    if label == "N" || label.is_empty() {
        return None;
    }
    let bytes = label.as_bytes();
    let take = if bytes.len() >= 2 && (bytes[1] == b'#' || bytes[1] == b'b') { 2 } else { 1 };
    let root = &label[..take];
    SHARP_NAMES
        .iter()
        .position(|&n| n == root)
        .or_else(|| FLAT_NAMES.iter().position(|&n| n == root))
        .map(|i| i as i32)
}

impl BandRaw {
    /// Read-only beat-level view of the drum onsets and energies already
    /// computed here (no extra FFT): each feature's maximum within
    /// ±[`super::beats::BEAT_WINDOW_S`] of every beat.
    pub fn beat_levels(&self, beats: &[f64]) -> BeatLevels {
        use super::beats::{BEAT_WINDOW_S, sample_at};
        let off_a = N_A as f64 * 0.5 / self.rate.max(1) as f64;
        let off_b = (N_B / 2) as f64 / self.dec_rate.max(1.0) as f64;
        let a = |s: &[f32]| sample_at(s, self.hop_a_s, off_a, beats, BEAT_WINDOW_S);
        BeatLevels {
            kick: a(&self.o_kick),
            snare: a(&self.o_snare),
            hat: a(&self.o_hat),
            rms: a(&self.frame_rms),
            bass: sample_at(&self.low_b_rms, self.hop_b_s, off_b, beats, BEAT_WINDOW_S),
        }
    }

    #[cfg(test)]
    #[allow(dead_code)]
    pub fn finalize(
        self,
        beats: &[f64],
        chords: &[ChordOut],
        melody: &Melody,
        tuning: f32,
        duration: f64,
    ) -> BandAnalysis {
        self.finalize_with_tag(beats, chords, melody, tuning, duration, None)
    }

    /// Finalize band analysis, optionally gated by the neural [`super::tagger::TagTrack`] so
    /// solo/duo acoustic guitar pieces never trigger false Bass or Drums lanes.
    pub fn finalize_with_tag(
        self,
        beats: &[f64],
        chords: &[ChordOut],
        melody: &Melody,
        tuning: f32,
        duration: f64,
        tag: Option<&super::tagger::TagTrack>,
    ) -> BandAnalysis {
        if duration < 0.5 || self.frame_rms.len() < 4 {
            return BandAnalysis::default();
        }
        let rms_p95 = percentile(&self.frame_rms, 0.95);
        if rms_p95 < 1e-4 {
            return BandAnalysis::default();
        }
        let active_a: Vec<bool> = self.frame_rms.iter().map(|&r| r > 0.05 * rms_p95).collect();
        let active_frames = active_a.iter().filter(|&&a| a).count();
        let active_secs = active_frames as f64 * self.hop_a_s;

        // Speech share from melody sections.
        let speech_secs: f64 = melody
            .sections
            .iter()
            .filter(|s| s.kind == "speech")
            .map(|s| (s.end - s.start).max(0.0))
            .sum();
        let speech_share = if duration > 0.0 { speech_secs / duration } else { 0.0 };

        // ---- 1. Drum hits & has_drums gate ----
        let neural_drums = tag.is_some_and(|t| t.allows_drums());
        let (dsp_drums, drums) = self.detect_drums(&active_a, active_secs, speech_share, beats, duration, neural_drums);
        let has_drums = dsp_drums && tag.is_none_or(|t| t.allows_drums());

        // ---- 2. Bass line & has_bass gate ----
        // Only grant the drum-ensemble bass boost (`proof_b`) when a real drum kit is present,
        // so hand-percussion-only ensembles (e.g. guitar + violin + tabla) don't turn low tabla
        // strokes into fake bass notes.
        let has_drum_kit = has_drums && tag.is_none_or(|t| t.allows_drum_kit());
        let (dsp_bass, bass, sub_guitar_energy) =
            self.detect_bass(chords, tuning, duration, active_secs, speech_share, has_drum_kit);
        let dsp_bass_standalone = dsp_bass && !has_drum_kit;
        let has_bass = dsp_bass && tag.is_none_or(|t| t.allows_bass_with_dsp(dsp_bass_standalone));

        // ---- 3. Chords & Solo instrument flags ----
        let non_speech = (duration - speech_secs).max(0.1);
        let chord_time: f64 = chords
            .iter()
            .filter(|c| c.label != "N")
            .map(|c| (c.end - c.start).max(0.0))
            .sum();
        let chord_conf_sum: f64 = chords
            .iter()
            .filter(|c| c.label != "N")
            .map(|c| c.confidence * (c.end - c.start).max(0.0))
            .sum();
        let mean_chord_conf = if chord_time > 0.0 { chord_conf_sum / chord_time } else { 0.0 };
        let mid_shares: Vec<f32> = self
            .mid_harm_share
            .iter()
            .zip(active_a.iter())
            .filter(|&(_, &act)| act)
            .map(|(&v, _)| v)
            .collect();
        let med_mid_share = percentile(&mid_shares, 0.5);
        let has_chords = chord_time / non_speech >= 0.25 && mean_chord_conf >= 0.35 && med_mid_share >= 0.05;
        let has_solo = melody.sections.iter().any(|s| s.kind == "solo");

        let mut instruments = Vec::new();
        if has_chords {
            instruments.push("chords".to_string());
        }
        if has_solo {
            instruments.push("solo".to_string());
        }
        if has_bass {
            instruments.push("bass".to_string());
        }
        if has_drums {
            instruments.push("drums".to_string());
        }

        let is_band = (has_drums && (has_bass || has_chords))
            || (has_bass && has_chords && (has_solo || sub_guitar_energy >= 0.20));

        BandAnalysis {
            is_band,
            instruments,
            bass: if has_bass { bass } else { Vec::new() },
            drums: if has_drums { drums } else { Vec::new() },
        }
    }

    fn detect_drums(
        &self,
        active_a: &[bool],
        active_secs: f64,
        speech_share: f64,
        beats: &[f64],
        duration: f64,
        neural_drums: bool,
    ) -> (bool, Vec<DrumHit>) {
        let n = self.o_kick.len();
        let e_kick_p95 = percentile(&self.e_kick, 0.95).max(1e-6);
        let e_snare_p95 = percentile(&self.e_snare, 0.95).max(1e-6);
        let e_hat_p95 = percentile(&self.e_hat, 0.95).max(1e-6);

        let sig_k = active_mean(&self.o_kick, active_a);
        let sig_s = active_mean(&self.o_snare, active_a);
        let sig_h = active_mean(&self.o_hat, active_a);

        let is_local_max = |v: &[f32], t: usize| -> bool {
            let x = v[t];
            if x <= 0.0 {
                return false;
            }
            let lo = t.saturating_sub(2);
            let hi = (t + 2).min(v.len() - 1);
            for (j, &vj) in v.iter().enumerate().take(hi + 1).skip(lo) {
                if j != t && vj > x {
                    return false;
                }
            }
            true
        };

        let refine_time = |v: &[f32], t: usize| -> f64 {
            let delta = if t > 0 && t + 1 < v.len() {
                let (a, b, c) = (v[t - 1], v[t], v[t + 1]);
                let den = a - 2.0 * b + c;
                if den.abs() > 1e-9 { (0.5 * (a - c) / den).clamp(-0.5, 0.5) } else { 0.0 }
            } else {
                0.0
            };
            let t_s = (t as f64 + delta as f64) * self.hop_a_s + (N_A as f64 * 0.5 / self.rate as f64);
            t_s.clamp(0.0, duration)
        };

        // Pass 1: Kick hits (with K1, K2, K3 guards).
        let mut kick_frames = Vec::new();
        let mut last_k = 0usize;
        for t in 1..n.saturating_sub(4) {
            if !active_a[t] || (!kick_frames.is_empty() && t < last_k + 4) {
                continue;
            }
            if !is_local_max(&self.o_kick, t) {
                continue;
            }
            if self.o_kick[t] <= 2.2 * sig_k || self.e_kick[t] <= 0.08 * e_kick_p95 {
                continue;
            }
            let dom = self.kick_perc_dom[t].max(self.kick_perc_dom[t + 1]);
            if dom < 0.25 {
                continue;
            }
            if self.e_sub_kick[t] < 0.25 * self.e_kick[t] {
                continue;
            }
            if self.e_kick[t + 4] >= 0.65 * self.e_kick[t] {
                continue;
            }
            kick_frames.push(t);
            last_k = t;
        }

        // Pass 2: Snare hits (with S1, S2, S3 guards).
        let mut snare_frames = Vec::new();
        let mut last_s = 0usize;
        for t in 1..n.saturating_sub(2) {
            if !active_a[t] || (!snare_frames.is_empty() && t < last_s + 4) {
                continue;
            }
            if !is_local_max(&self.o_snare, t) {
                continue;
            }
            if self.o_snare[t] <= 2.4 * sig_s || self.e_snare[t] <= 0.06 * e_snare_p95 {
                continue;
            }
            if self.snare_flat[t] < 0.30 {
                continue;
            }
            let dom = self.snare_perc_dom[t].max(self.snare_perc_dom[t + 1]);
            if dom < 0.25 || self.e_wire[t] < 0.15 * self.e_snare[t] {
                continue;
            }
            let near_kick = kick_frames.iter().any(|&kf| kf.abs_diff(t) <= 1);
            if near_kick && self.e_snare[t] < 0.45 * self.e_kick[t] {
                continue;
            }
            snare_frames.push(t);
            last_s = t;
        }

        // Pass 3: Hi-hat hits (with H1, H2, H3 guards).
        let mut hat_frames = Vec::new();
        let mut last_h = 0usize;
        for t in 1..n.saturating_sub(1) {
            if !active_a[t] || (!hat_frames.is_empty() && t < last_h + 3) {
                continue;
            }
            if !is_local_max(&self.o_hat, t) {
                continue;
            }
            if self.o_hat[t] <= 2.0 * sig_h || self.e_hat[t] <= 0.025 * e_hat_p95 {
                continue;
            }
            if self.hat_perc_dom[t] < 0.40 || self.hat_flat[t] < 0.40 {
                continue;
            }
            let near_snare = snare_frames.iter().any(|&sf| sf.abs_diff(t) <= 1);
            if near_snare && self.e_hat[t] < 0.35 * self.e_snare[t] {
                continue;
            }
            hat_frames.push(t);
            last_h = t;
        }

        // Track-level gate (blocks solo acoustic guitar).
        let total_hits = kick_frames.len() + snare_frames.len() + hat_frames.len();
        if active_secs < 1.5 || total_hits < 4 || speech_share >= 0.70 {
            return (false, Vec::new());
        }
        let hit_density = total_hits as f64 / active_secs;
        if hit_density < 0.6 {
            return (false, Vec::new());
        }

        let active_perc: Vec<f32> = self
            .perc_ratio_frame
            .iter()
            .zip(active_a.iter())
            .filter(|&(_, &act)| act)
            .map(|(&v, _)| v)
            .collect();
        // Drums are transient (on the beats), so measure the 90th percentile of percussive ratio!
        let perc_ratio_p90 = percentile(&active_perc, 0.90);

        let active_hat: Vec<f32> = self
            .e_hat
            .iter()
            .zip(active_a.iter())
            .filter(|&(_, &act)| act)
            .map(|(&v, _)| v)
            .collect();
        let active_mid_h: Vec<f32> = self
            .mid_harm_rms
            .iter()
            .zip(active_a.iter())
            .filter(|&(_, &act)| act)
            .map(|(&v, _)| v)
            .collect();
        let hf_perc_share = percentile(&active_hat, 0.9) / percentile(&active_mid_h, 0.9).max(1e-6);

        if perc_ratio_p90 < 0.14 && !(perc_ratio_p90 >= 0.10 && (hf_perc_share >= 0.08 || neural_drums)) {
            return (false, Vec::new());
        }

        let min_kind = if active_secs < 10.0 { 2 } else { ((active_secs / 8.0).floor() as usize).max(4) };
        let kit_diversity = [kick_frames.len(), snare_frames.len(), hat_frames.len()]
            .into_iter()
            .filter(|&c| c >= min_kind)
            .count();

        // Guitar-body veto: if only kick hits exist, verify genuine sub-80 Hz thump.
        if kit_diversity <= 1 && snare_frames.len() < min_kind && hat_frames.len() < min_kind && !kick_frames.is_empty() {
            let ratios: Vec<f32> = kick_frames
                .iter()
                .map(|&t| self.e_sub_kick[t] / self.e_mid_kick[t].max(1e-6))
                .collect();
            if percentile(&ratios, 0.5) < 0.35 {
                return (false, Vec::new());
            }
        }

        // Beat grid lock on kick + snare hits.
        let ks_times: Vec<f64> = kick_frames
            .iter()
            .map(|&t| refine_time(&self.o_kick, t))
            .chain(snare_frames.iter().map(|&t| refine_time(&self.o_snare, t)))
            .collect();
        let (beat_lock, r2) = if beats.len() >= 2 && !ks_times.is_empty() {
            let mut locked = 0usize;
            let (mut cs, mut sn) = (0.0f64, 0.0f64);
            for &ht in &ks_times {
                // Find surrounding beat interval
                let pos = beats.partition_point(|&b| b <= ht);
                let (b0, b1) = if pos == 0 {
                    (beats[0] - (beats[1] - beats[0]), beats[0])
                } else if pos >= beats.len() {
                    let step = beats[beats.len() - 1] - beats[beats.len() - 2];
                    (beats[beats.len() - 1], beats[beats.len() - 1] + step)
                } else {
                    (beats[pos - 1], beats[pos])
                };
                let span = (b1 - b0).max(0.1);
                let d_beat = (ht - b0).abs().min((b1 - ht).abs());
                let d_half = (ht - (b0 + b1) * 0.5).abs();
                if d_beat.min(d_half) <= 0.065 {
                    locked += 1;
                }
                let phi = (ht - b0) / span;
                let ang = 4.0 * std::f64::consts::PI * phi;
                cs += ang.cos();
                sn += ang.sin();
            }
            let n_ks = ks_times.len() as f64;
            (locked as f64 / n_ks, (cs * cs + sn * sn).sqrt() / n_ks)
        } else {
            // Without beats (e.g., short clip or syncopated drum break), rely on kit diversity + perc ratio.
            (if kit_diversity >= 2 { 0.65 } else { 0.0 }, 0.0)
        };

        // When the neural tagger strongly confirms a drum kit (e.g. 5/4 swing jazz or drum solos
        // where hits don't lock to a 4/4 beat grid), relax the strict beat-lock requirement.
        let passed = (kit_diversity >= 2 && beat_lock >= 0.55)
            || (kit_diversity == 1 && beat_lock >= 0.78 && r2 >= 0.55 && perc_ratio_p90 >= 0.22)
            || (neural_drums && (kit_diversity >= 2 || total_hits >= 16));
        if !passed {
            return (false, Vec::new());
        }

        let norm_vel = |frames: &[usize], energy: &[f32]| -> Vec<f64> {
            let es: Vec<f32> = frames.iter().map(|&t| energy[t]).collect();
            let p95 = percentile(&es, 0.95).max(1e-6);
            es.into_iter().map(|e| r3((e / p95).clamp(0.15, 1.0) as f64)).collect()
        };

        let mut hits = Vec::with_capacity(total_hits);
        for (&t, vel) in kick_frames.iter().zip(norm_vel(&kick_frames, &self.e_kick)) {
            hits.push(DrumHit { time: r3(refine_time(&self.o_kick, t)), kind: "kick", velocity: vel });
        }
        for (&t, vel) in snare_frames.iter().zip(norm_vel(&snare_frames, &self.e_snare)) {
            hits.push(DrumHit { time: r3(refine_time(&self.o_snare, t)), kind: "snare", velocity: vel });
        }
        for (&t, vel) in hat_frames.iter().zip(norm_vel(&hat_frames, &self.e_hat)) {
            hits.push(DrumHit { time: r3(refine_time(&self.o_hat, t)), kind: "hat", velocity: vel });
        }
        // Keep drum hit count well below the Dart core cap (40,000), thinning quietest hats first.
        const MAX_DRUM_HITS: usize = 36_000;
        if hits.len() > MAX_DRUM_HITS {
            hits.sort_by(|a, b| {
                let a_hat = a.kind == "hat";
                let b_hat = b.kind == "hat";
                a_hat.cmp(&b_hat).then_with(|| b.velocity.total_cmp(&a.velocity))
            });
            hits.truncate(MAX_DRUM_HITS);
        }
        hits.sort_by(|a, b| a.time.total_cmp(&b.time));
        (true, hits)
    }

    fn detect_bass(
        &self,
        chords: &[ChordOut],
        tuning: f32,
        duration: f64,
        active_secs: f64,
        speech_share: f64,
        has_drums: bool,
    ) -> (bool, Vec<BassNote>, f32) {
        let frames_b = self.h_b.len();
        if frames_b < 4 || active_secs < 1.0 || speech_share >= 0.70 {
            return (false, Vec::new(), 0.0);
        }

        let lb_p95 = percentile(&self.low_b_rms, 0.95);
        if lb_p95 < 1e-5 {
            return (false, Vec::new(), 0.0);
        }

        // Compute bass harmonic salience for each frame and MIDI 28..=55.
        let mut sal = vec![[0.0f32; N_BASS_NOTES]; frames_b];
        let mut frame_max_sal = vec![0.0f32; frames_b];
        let mut full_mag = vec![0.0f32; N_B / 2 + 1];
        const H_W: [f32; 4] = [1.0, 0.75, 0.55, 0.35];

        for t in 0..frames_b {
            if self.low_b_rms[t] < 0.08 * lb_p95 {
                continue;
            }
            full_mag.fill(0.0);
            full_mag[BIN_B_LO..=BIN_B_HI].copy_from_slice(&self.h_b[t]);
            let mut peaks = pick_peaks(&full_mag, self.dec_rate, N_B, 38.0, 800.0);
            if peaks.len() > 20 {
                peaks.sort_by(|a, b| b.amp.total_cmp(&a.amp));
                peaks.truncate(20);
            }
            if peaks.is_empty() {
                continue;
            }
            let mut fmax = 0.0f32;
            for (idx, m) in (BASS_MIDI_LO..=BASS_MIDI_HI).enumerate() {
                let f0 = 440.0 * 2.0f32.powf((m as f32 + tuning - 69.0) / 12.0);
                let mut ha = [0.0f32; 4];
                let mut score = 0.0f32;
                for h in 0..4 {
                    let target = f0 * (h + 1) as f32;
                    if target > 800.0 {
                        break;
                    }
                    let mut best = 0.0f32;
                    let mut best_raw = 0.0f32;
                    for p in &peaks {
                        let cents = 1200.0 * (p.freq / target).log2();
                        if cents.abs() <= 40.0 {
                            let w = (std::f32::consts::FRAC_PI_2 * cents / 40.0).cos();
                            let contrib = p.amp.sqrt() * (w * w);
                            if contrib > best {
                                best = contrib;
                                best_raw = p.amp;
                            }
                        }
                    }
                    ha[h] = best_raw;
                    score += H_W[h] * best;
                }
                // Phantom sub-octave guard: reject f0 if both h1 and h3 are missing under strong h2.
                if ha[1] > 0.0 && ha[0] < 0.08 * ha[1] && ha[2] < 0.20 * ha[1] {
                    score = 0.0;
                }
                sal[t][idx] = score;
                if score > fmax {
                    fmax = score;
                }
            }
            frame_max_sal[t] = fmax;
        }

        let ref_sal = percentile(&frame_max_sal, 0.95);
        if ref_sal <= 1e-5 {
            return (false, Vec::new(), 0.0);
        }

        // Stream B window center offset (~186 ms at 2756.25 Hz, N=1024) so bass notes align with playback.
        let b_center_s = (N_B / 2) as f64 / self.dec_rate as f64;

        // Active chord root per Stream B frame for a gentle harmonic tie-breaker.
        let mut chord_pcs = vec![None; frames_b];
        let mut ci = 0usize;
        for (t, slot) in chord_pcs.iter_mut().enumerate() {
            let sec = t as f64 * self.hop_b_s + b_center_s;
            while ci + 1 < chords.len() && chords[ci].end <= sec {
                ci += 1;
            }
            if ci < chords.len() && chords[ci].start <= sec && sec < chords[ci].end {
                *slot = chord_root_pc(&chords[ci].label);
            }
        }

        // 29-state Viterbi (28 bass pitches + REST).
        let mut dp = [f32::NEG_INFINITY; N_STATES];
        let mut prev = vec![[REST_STATE as u8; N_STATES]; frames_b];
        dp[REST_STATE] = 0.0;

        for t in 0..frames_b {
            let mut next_dp = [f32::NEG_INFINITY; N_STATES];
            let silent = self.low_b_rms[t] < 0.10 * lb_p95;
            let croot = chord_pcs[t];
            for s in 0..N_STATES {
                let emit = if s == REST_STATE {
                    if silent { 0.0 } else { 0.14f32.ln() }
                } else if silent {
                    -20.0
                } else {
                    let s_tilde = (sal[t][s] / ref_sal).max(1e-4);
                    let mut e = s_tilde.ln();
                    if let Some(root) = croot {
                        let pc = (BASS_MIDI_LO + s as i32).rem_euclid(12);
                        let iv = (pc - root).rem_euclid(12);
                        if iv == 0 {
                            e += 0.12;
                        } else if iv == 7 || iv == 3 || iv == 4 {
                            e += 0.04;
                        }
                    }
                    e
                };

                let mut best_v = f32::NEG_INFINITY;
                let mut best_p = REST_STATE;
                for (p, &dp_p) in dp.iter().enumerate().take(N_STATES) {
                    let trans = if p == s {
                        0.0
                    } else if p == REST_STATE || s == REST_STATE {
                        -0.65
                    } else {
                        let dm = (p as i32 - s as i32).abs();
                        let disc = if dm == 12 || dm == 7 || dm == 5 { 0.25 } else { 0.0 };
                        -(0.85 + 0.08 * dm.min(12) as f32 - disc)
                    };
                    let v = dp_p + trans + emit;
                    if v > best_v {
                        best_v = v;
                        best_p = p;
                    }
                }
                next_dp[s] = best_v;
                prev[t][s] = best_p as u8;
            }
            dp = next_dp;
        }

        let mut path = vec![REST_STATE; frames_b];
        let mut cur = (0..N_STATES)
            .max_by(|&a, &b| dp[a].total_cmp(&dp[b]))
            .unwrap_or(REST_STATE);
        for t in (0..frames_b).rev() {
            path[t] = cur;
            cur = prev[t][cur] as usize;
        }

        // Bass harmonic flux (35..400 Hz) for repeated-note re-attack splitting.
        let mut b_flux = vec![0.0f32; frames_b];
        let b_gain = 500.0 / lb_p95;
        let k_hi_flux = ((400.0 / (self.dec_rate / N_B as f32)).round() as usize)
            .saturating_sub(BIN_B_LO)
            .min(N_BINS_B - 1);
        for t in 1..frames_b {
            let mut sum = 0.0f32;
            for b in 0..=k_hi_flux {
                let d = ((1.0 + b_gain * self.h_b[t][b]).ln() - (1.0 + b_gain * self.h_b[t - 1][b]).ln()).max(0.0);
                sum += d;
            }
            b_flux[t] = sum / (k_hi_flux + 1) as f32;
        }
        let b_onset = local_mean_rectify(&b_flux, 6);
        let active_b: Vec<bool> = self.low_b_rms.iter().map(|&r| r > 0.10 * lb_p95).collect();
        let b_sig = active_mean(&b_onset, &active_b);

        // Segment constant-pitch runs and split on clear re-attacks.
        let mut notes = Vec::new();
        let mut i = 0usize;
        while i < frames_b {
            let st = path[i];
            if st == REST_STATE {
                i += 1;
                continue;
            }
            let mut j = i + 1;
            while j < frames_b && path[j] == st {
                j += 1;
            }
            // Collect internal re-attack split points (at least 3 frames from both ends).
            let mut cuts = vec![i];
            let mut t = i + 3;
            while t + 3 <= j {
                let is_peak = b_onset[t] >= b_onset[t - 1] && b_onset[t] >= b_onset[t + 1];
                let prev_min = sal[t - 1][st].min(sal[t - 2][st]);
                if is_peak && b_onset[t] > 2.5 * b_sig && sal[t][st] > 1.20 * prev_min {
                    cuts.push(t);
                    t += 3;
                } else {
                    t += 1;
                }
            }
            cuts.push(j);

            for w in cuts.windows(2) {
                let (s0, s1) = (w[0], w[1]);
                let len = s1 - s0;
                if len < 2 {
                    continue;
                }
                let mut max_lb = 0.0f32;
                let mut conf_sum = 0.0f32;
                for f in s0..s1 {
                    max_lb = max_lb.max(self.low_b_rms[f]);
                    let sm = sal[f][st];
                    let mut rival = 0.0f32;
                    for (other, &s_other) in sal[f].iter().enumerate().take(N_BASS_NOTES) {
                        let dm = (other as i32 - st as i32).abs();
                        if dm != 0 && dm != 12 && dm != 24 {
                            rival = rival.max(s_other);
                        }
                    }
                    let ratio = if sm + rival > 1e-9 { sm / (sm + rival) } else { 0.0 };
                    let strength = (sm / (ref_sal * 0.35)).min(1.0);
                    conf_sum += ratio * strength;
                }
                let conf = (conf_sum / len as f32).clamp(0.0, 1.0);
                let vel = (max_lb / lb_p95).clamp(0.0, 1.0);
                if len == 2 && !(conf >= 0.65 && vel >= 0.35) {
                    continue;
                }
                if conf < 0.25 {
                    continue;
                }
                let start = (s0 as f64 * self.hop_b_s + b_center_s).clamp(0.0, duration);
                let end = (s1 as f64 * self.hop_b_s + b_center_s).clamp(start, duration);
                if end - start < 0.08 {
                    continue;
                }
                notes.push(BassNote {
                    start: r3(start),
                    end: r3(end),
                    midi: BASS_MIDI_LO + st as i32,
                    velocity: r3(vel as f64),
                    confidence: r3(conf as f64),
                });
            }
            i = j;
        }
        const MAX_BASS_NOTES: usize = 18_000;
        if notes.len() > MAX_BASS_NOTES {
            notes.truncate(MAX_BASS_NOTES);
        }

        // ---- Track-level has_bass gate (blocks solo acoustic guitar) ----
        let sub_guitar_energy =
            percentile(&self.sub_guitar_rms, 0.75) / percentile(&self.guitar_body_rms, 0.75).max(1e-6);
        let low_foundation =
            percentile(&self.low_41_165_rms, 0.75) / percentile(&self.mid_165_1200_rms, 0.75).max(1e-6);
        let deep_foundation =
            percentile(&self.low_41_130_rms, 0.75) / percentile(&self.mid_130_1200_rms, 0.75).max(1e-6);

        let total_dur: f64 = notes.iter().map(|n| (n.end - n.start).max(0.0)).sum();
        let bass_coverage = total_dur / active_secs.max(0.1);
        let confs: Vec<f32> = notes.iter().map(|n| n.confidence as f32).collect();
        let median_conf = percentile(&confs, 0.5);
        let sub_dur: f64 = notes.iter().filter(|n| n.midi <= 39).map(|n| n.end - n.start).sum();
        let deep_dur: f64 = notes.iter().filter(|n| n.midi <= 37).map(|n| n.end - n.start).sum();
        let sub_share = if total_dur > 0.0 { sub_dur / total_dur } else { 0.0 };
        let deep_share = if total_dur > 0.0 { deep_dur / total_dur } else { 0.0 };

        let midis: Vec<f32> = notes.iter().map(|n| n.midi as f32).collect();
        let median_midi = percentile(&midis, 0.5);

        let substance = notes.len() >= 4 && bass_coverage >= 0.20 && median_conf >= 0.35;
        let proof_a = sub_guitar_energy >= 0.16 && (sub_share >= 0.20 || deep_share >= 0.10);
        let proof_b = has_drums
            && low_foundation >= 0.24
            && bass_coverage >= 0.30
            && median_conf >= 0.42
            && (sub_guitar_energy >= 0.08 || median_midi <= 47.0);
        let proof_c = low_foundation >= 0.45
            && bass_coverage >= 0.45
            && median_conf >= 0.50
            && deep_foundation >= 0.35
            && sub_guitar_energy >= 0.12
            && median_midi <= 45.0;

        let has_bass = substance && (proof_a || proof_b || proof_c);
        (has_bass, notes, sub_guitar_energy)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::synth::{strummed, voicing};
    use std::f32::consts::TAU;

    const RATE: u32 = 22050;

    fn add_kick(x: &mut [f32], t_s: f64, amp: f32) {
        let s0 = (t_s * RATE as f64) as usize;
        let len = (0.14 * RATE as f64) as usize;
        let mut phase = 0.0f32;
        for i in 0..len {
            if s0 + i >= x.len() {
                break;
            }
            let t = i as f32 / RATE as f32;
            let f = 52.0 + 95.0 * (-t * 42.0).exp();
            phase += TAU * f / RATE as f32;
            let env = (-t * 28.0).exp() * (t * 250.0).min(1.0);
            x[s0 + i] += amp * env * phase.sin();
        }
    }

    fn add_snare(x: &mut [f32], t_s: f64, amp: f32, seed: &mut u32) {
        let s0 = (t_s * RATE as f64) as usize;
        let len = (0.12 * RATE as f64) as usize;
        for i in 0..len {
            if s0 + i >= x.len() {
                break;
            }
            *seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            let noise = ((*seed >> 8) as f32 / ((1u32 << 24) as f32)) * 2.0 - 1.0;
            let t = i as f32 / RATE as f32;
            let env = (-t * 32.0).exp();
            let body = (TAU * 195.0 * t).sin() * (-t * 45.0).exp() * 0.35;
            x[s0 + i] += amp * (env * noise * 0.85 + body);
        }
    }

    fn add_hat(x: &mut [f32], t_s: f64, amp: f32, seed: &mut u32) {
        let s0 = (t_s * RATE as f64) as usize;
        let len = (0.05 * RATE as f64) as usize;
        let mut prev = 0.0f32;
        for i in 0..len {
            if s0 + i >= x.len() {
                break;
            }
            *seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            let n = ((*seed >> 8) as f32 / ((1u32 << 24) as f32)) * 2.0 - 1.0;
            let hp = n - prev; // simple high-pass emphasis
            prev = n;
            let t = i as f32 / RATE as f32;
            x[s0 + i] += amp * (-t * 75.0).exp() * hp * 0.6;
        }
    }

    fn add_bass_note(x: &mut [f32], t_s: f64, dur: f64, midi: i32, amp: f32) {
        let s0 = (t_s * RATE as f64) as usize;
        let len = (dur * RATE as f64) as usize;
        let f0 = 440.0 * 2.0f32.powf((midi as f32 - 69.0) / 12.0);
        for i in 0..len {
            if s0 + i >= x.len() {
                break;
            }
            let t = i as f32 / RATE as f32;
            let env = (t * 80.0).min(1.0) * (-t * 1.4).exp();
            let y = (TAU * f0 * t).sin()
                + 0.55 * (TAU * 2.0 * f0 * t).sin()
                + 0.25 * (TAU * 3.0 * f0 * t).sin();
            x[s0 + i] += amp * env * y * 0.5;
        }
    }

    #[test]
    fn full_band_detects_drums_bass_and_chords() {
        // 8 seconds @ 120 BPM (16 beats): Em - C - G - D guitar + electric bass (E1/C2/G1/D2) + rock drum beat.
        let seq = vec![
            (voicing(4, &[0, 3, 7]), 4),
            (voicing(0, &[0, 4, 7]), 4),
            (voicing(7, &[0, 4, 7]), 4),
            (voicing(2, &[0, 4, 7]), 4),
        ];
        let mut x = strummed(&seq, 120.0, RATE);
        for v in &mut x {
            *v *= 0.45;
        }
        let mut seed = 12345u32;
        for b in 0..16 {
            let t = b as f64 * 0.5;
            if b % 2 == 0 {
                add_kick(&mut x, t, 0.75);
            } else {
                add_snare(&mut x, t, 0.55, &mut seed);
            }
            add_hat(&mut x, t, 0.32, &mut seed);
            add_hat(&mut x, t + 0.25, 0.26, &mut seed);
        }
        // Electric bass in E1..D2 (MIDI 28, 36, 31, 38), two notes per bar.
        let bass_seq = [28, 28, 36, 36, 31, 31, 38, 38];
        for (i, &m) in bass_seq.iter().enumerate() {
            add_bass_note(&mut x, i as f64 * 1.0, 0.92, m, 0.70);
        }

        let a = crate::analysis::analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!(a.band.is_band, "expected full band: {:?}", a.band);
        assert!(a.band.instruments.contains(&"drums".to_string()), "{:?}", a.band.instruments);
        assert!(a.band.instruments.contains(&"bass".to_string()), "{:?}", a.band.instruments);
        assert!(a.band.drums.len() >= 12, "drums: {}", a.band.drums.len());
        assert!(a.band.bass.len() >= 4, "bass: {:?}", a.band.bass);
        assert!(
            a.band.bass.iter().any(|n| (n.midi - 28).abs() <= 1 || (n.midi - 31).abs() <= 1),
            "expected low bass notes E1/G1, got {:?}",
            a.band.bass
        );
        // Timing check: bass switches to C2 (MIDI 36) at t = 2.0 s — window-centered timing must be within ±80 ms.
        let c2 = a.band.bass.iter().find(|n| n.midi == 36).expect("expected C2 bass note around 2.0s");
        assert!(
            (c2.start - 2.0).abs() <= 0.08,
            "expected C2 bass start near 2.0 s, got {:.3} s",
            c2.start
        );
        // Kick hits occur every 1.0 s starting at 0.0 s — check kick around 2.0 s lands within ±35 ms.
        let kick2 = a
            .band
            .drums
            .iter()
            .filter(|h| h.kind == "kick")
            .min_by(|a, b| (a.time - 2.0).abs().total_cmp(&(b.time - 2.0).abs()))
            .expect("expected kick near 2.0s");
        assert!(
            (kick2.time - 2.0).abs() <= 0.035,
            "expected kick near 2.0 s, got {:.3} s",
            kick2.time
        );
    }

    #[test]
    fn solo_guitar_strums_do_not_trigger_fake_drums_or_bass() {
        let seq = vec![
            (voicing(7, &[0, 4, 7]), 4),
            (voicing(4, &[0, 3, 7]), 4),
            (voicing(0, &[0, 4, 7]), 4),
            (voicing(2, &[0, 4, 7]), 4),
        ];
        let x = strummed(&seq, 110.0, RATE);
        let a = crate::analysis::analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!(!a.band.is_band, "solo guitar must not be flagged as band: {:?}", a.band);
        assert!(a.band.drums.is_empty(), "solo guitar must have no drums: {:?}", a.band.drums);
        assert!(a.band.bass.is_empty(), "solo guitar must have no bass: {:?}", a.band.bass);
    }

    #[test]
    fn silence_gives_empty_band() {
        let x = vec![0.0f32; RATE as usize * 3];
        let a = crate::analysis::analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!(!a.band.is_band);
        assert!(a.band.drums.is_empty());
        assert!(a.band.bass.is_empty());
    }
}
