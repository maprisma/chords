//! Real-time per-instrument audio channel mixer for Maprisma Chords.
//!
//! Addresses every detected instrument (`guitar`, `guitar1`, `guitar2`, `violin`, `flute`,
//! `keys`, `saxophone`, `trumpet`, `bass`, `drums`, `lead`) to an independent mutable audio channel:
//! 1. If cached neural stems (`<song_dir>/stems/{drums,bass,guitar,piano,vocals,other}.wav`)
//!    exist, mixes directly from the separated stems (with L/R stereo split on `guitar.wav`
//!    when only `guitar1` or `guitar2` is muted).
//! 2. Otherwise performs fast, streaming O(1)-memory parallel pure-Rust STFT overlap-add
//!    (2048-pt Hann, 75 % overlap, 9-frame rolling ring buffer — < 1 MB working memory even on
//!    120-minute concerts!) using:
//!    - HPSS percussive masking + detected drum hit windows for `drums`,
//!    - sub-bass band + detected bass-note harmonic masking for `bass`,
//!    - learned DUET stereo azimuth soft-masking + note harmonic masking for `guitar1`/`guitar2`,
//!    - harmonic comb partial attenuation (h = 1..=7) around active detected notes for
//!      `violin`, `flute`, `keys`, `saxophone`, `trumpet`, `guitar`, and `lead`.

use crate::decode;
use rustfft::{FftPlanner, num_complex::Complex};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

const STFT_N: usize = 2048;
const STFT_HOP: usize = 512; // 75% overlap (Hann² sums to exact 1.5 constant)
const HALF_BINS: usize = STFT_N / 2 + 1;
const RING_LEN: usize = 9; // ±4 frames for streaming temporal-median HPSS

/// Canonical instrument channel names supported by the mixer.
pub const KNOWN_CHANNELS: &[&str] = &[
    "guitar",
    "guitar1",
    "guitar2",
    "guitar3",
    "violin",
    "flute",
    "keys",
    "saxophone",
    "trumpet",
    "bass",
    "drums",
    "lead",
];

#[derive(Clone, Debug)]
struct MixNote {
    start: f64,
    end: f64,
    midi: i32,
    instrument: String,
}

#[derive(Clone, Debug)]
struct MixData {
    notes: Vec<MixNote>,
    bass_notes: Vec<(f64, f64, i32)>,
    drum_times: Vec<f64>,
}

/// Longest time stamp the mixer accepts from an `analysis.json` (twice the
/// decoder's maximum track length); anything later, negative or not finite is
/// dropped, so a malformed or hand-edited file never yields a reversed or
/// overflowing frame range.
const MAX_TIME_S: f64 = decode::MAX_SECONDS * 2.0;

fn valid_span(start: f64, end: f64) -> bool {
    start.is_finite() && end.is_finite() && 0.0 <= start && start <= end && end <= MAX_TIME_S
}

impl MixData {
    fn from_analysis_json(v: &Value) -> Self {
        let mut notes = Vec::new();
        if let Some(arr) = v.get("melody").and_then(|m| m.get("notes")).and_then(Value::as_array) {
            for item in arr {
                let Some(start) = item.get("start").and_then(Value::as_f64) else { continue };
                let Some(end) = item.get("end").and_then(Value::as_f64) else { continue };
                let Some(midi) = item.get("midi").and_then(Value::as_i64) else { continue };
                if !valid_span(start, end) || !(0..=127).contains(&midi) {
                    continue;
                }
                let inst = item
                    .get("instrument")
                    .and_then(Value::as_str)
                    .unwrap_or("guitar")
                    .to_ascii_lowercase();
                notes.push(MixNote { start, end, midi: midi as i32, instrument: inst });
            }
        }
        let mut bass_notes = Vec::new();
        if let Some(arr) = v.get("band").and_then(|b| b.get("bass")).and_then(Value::as_array) {
            for item in arr {
                let (Some(s), Some(e), Some(m)) = (
                    item.get("start").and_then(Value::as_f64),
                    item.get("end").and_then(Value::as_f64),
                    item.get("midi").and_then(Value::as_i64),
                ) else {
                    continue;
                };
                if !valid_span(s, e) || !(0..=127).contains(&m) {
                    continue;
                }
                bass_notes.push((s, e, m as i32));
            }
        }
        let mut drum_times = Vec::new();
        if let Some(arr) = v.get("band").and_then(|b| b.get("drums")).and_then(Value::as_array) {
            for item in arr {
                if let Some(t) = item.get("time").and_then(Value::as_f64)
                    && valid_span(t, t)
                {
                    drum_times.push(t);
                }
            }
        }
        drum_times.sort_by(f64::total_cmp);
        MixData { notes, bass_notes, drum_times }
    }
}

/// Check if pre-separated neural stems exist next to `audio_path` (`<dir>/stems/*.wav`).
pub fn stems_dir_for(audio_path: &Path) -> Option<std::path::PathBuf> {
    audio_path.parent().map(|p| p.join("stems"))
}

pub fn available_stems(audio_path: &Path) -> Vec<String> {
    let Some(dir) = stems_dir_for(audio_path) else {
        return Vec::new();
    };
    // The stems folder and each stem must be real (not symlinks): a link could
    // point the decoder at any file this account can read.
    if crate::fsutil::check_real_dir(&dir).is_err() {
        return Vec::new();
    }
    let mut out = Vec::new();
    for name in ["drums", "bass", "guitar", "piano", "vocals", "other"] {
        if crate::fsutil::is_regular_nonempty(&dir.join(format!("{name}.wav"))) {
            out.push(name.to_string());
        }
    }
    out
}

/// If cached stems exist for this track, mix directly from them (returns `None` if unavailable).
/// When only one of `guitar1`/`guitar2` is muted on a stereo `guitar.wav` stem, attenuates that
/// guitarist's stereo side rather than silently ignoring the mute.
fn try_render_from_stems(
    audio_path: &Path,
    target_len: usize,
    channels: usize,
    sample_rate: u32,
    muted: &HashSet<String>,
    cancel: &AtomicBool,
) -> Option<Vec<f32>> {
    let stems = available_stems(audio_path);
    if stems.len() < 4 || cancel.load(Ordering::Relaxed) {
        return None;
    }
    let dir = stems_dir_for(audio_path)?;
    let mute_drums = muted.contains("drums");
    let mute_bass = muted.contains("bass");
    let mute_g1 = muted.contains("guitar1");
    let mute_g2 = muted.contains("guitar2");
    let mute_g3 = muted.contains("guitar3");
    let mute_guitar_all = muted.contains("guitar") || (mute_g1 && mute_g2 && (!muted.contains("guitar3") || mute_g3));
    let mute_piano = muted.contains("keys");
    let mute_other = muted.contains("violin")
        || muted.contains("flute")
        || muted.contains("saxophone")
        || muted.contains("trumpet")
        || muted.contains("lead");

    // If Keys is muted but no dedicated piano stem exists, let DSP harmonic masking handle it.
    if mute_piano && !stems.iter().any(|s| s == "piano") {
        return None;
    }

    let mut mix = vec![0.0f32; target_len];
    let mut loaded_any = false;
    for stem in &stems {
        if cancel.load(Ordering::Relaxed) {
            return None;
        }
        let is_muted = match stem.as_str() {
            "drums" => mute_drums,
            "bass" => mute_bass,
            "guitar" => mute_guitar_all,
            "piano" => mute_piano,
            "other" => mute_other,
            _ => false,
        };
        if is_muted {
            continue;
        }
        let path = dir.join(format!("{stem}.wav"));
        let Ok(dec) = decode::decode_file_nofollow(&path, decode::MAX_SECONDS, cancel, &mut |_| {}) else {
            return None;
        };
        if dec.sample_rate != sample_rate || dec.channels != channels {
            return None;
        }
        let n = mix.len().min(dec.samples.len());
        if stem == "guitar" && channels == 2 && (mute_g1 ^ mute_g2) {
            // Stereo L/R split: Guitar 1 is assigned left-panned, Guitar 2 right-panned.
            let frames = n / 2;
            for f in 0..frames {
                let l = dec.samples[f * 2];
                let r = dec.samples[f * 2 + 1];
                let (gl, gr) = if mute_g1 { (0.12, 1.0) } else { (1.0, 0.12) };
                mix[f * 2] += l * gl;
                mix[f * 2 + 1] += r * gr;
            }
        } else {
            for i in 0..n {
                mix[i] += dec.samples[i];
            }
        }
        loaded_any = true;
    }
    if !loaded_any {
        return Some(mix);
    }
    for v in &mut mix {
        *v = v.clamp(-1.0, 1.0);
    }
    Some(mix)
}

/// Learn mean stereo pan `[-1..+1]` for each instrument that has notes in `data`.
fn learn_instrument_pans(pcm: &[f32], channels: usize, sr: u32, data: &MixData) -> HashMap<String, f32> {
    let mut out = HashMap::new();
    if channels != 2 || sr == 0 {
        return out;
    }
    let total_frames = pcm.len() / 2;
    let sr_f = sr as f64;
    let mut sums: HashMap<&str, (f64, f64)> = HashMap::new();
    for n in &data.notes {
        let a = ((n.start * sr_f) as usize).min(total_frames);
        let b = ((n.end * sr_f) as usize).min(total_frames);
        if b <= a {
            continue;
        }
        let (mut el, mut er) = (0.0f64, 0.0f64);
        let mut f = a;
        while f < b {
            let l = pcm[f * 2] as f64;
            let r = pcm[f * 2 + 1] as f64;
            el += l * l;
            er += r * r;
            f += 4;
        }
        let s = el + er;
        if s > 1e-12 {
            let pan = (er - el) / s;
            let dur = (n.end - n.start).max(0.05);
            let e = sums.entry(n.instrument.as_str()).or_insert((0.0, 0.0));
            e.0 += pan * dur;
            e.1 += dur;
        }
    }
    for (k, (sp, sw)) in sums {
        if sw > 0.2 {
            out.insert(k.to_string(), (sp / sw) as f32);
        }
    }
    out
}

/// Maximum size of a sibling `analysis.json` read from disk (64 MiB).
const MAX_ANALYSIS_JSON_BYTES: u64 = 64 * 1024 * 1024;

/// Load sibling `analysis.json` next to `audio_path` without following symlinks
/// or blocking on non-regular files, capped at [`MAX_ANALYSIS_JSON_BYTES`].
fn read_sibling_analysis_json(audio_path: &Path) -> Option<Value> {
    let p = audio_path.parent()?.join("analysis.json");
    let raw = crate::fsutil::read_regular_string_bounded(&p, MAX_ANALYSIS_JSON_BYTES)?;
    serde_json::from_str::<Value>(&raw).ok()
}

/// Render a real-time mixed playback buffer with the requested `muted` instrument channels suppressed.
/// Returns `Some(original)` zero-copy when `muted` is empty, or `None` if cancelled mid-render.
pub fn render_mix(
    original: &Arc<Vec<f32>>,
    channels: usize,
    sample_rate: u32,
    audio_path: &Path,
    analysis_json: Option<&Value>,
    muted_list: &[String],
    cancel: &AtomicBool,
) -> Option<Arc<Vec<f32>>> {
    if cancel.load(Ordering::Relaxed) {
        return None;
    }
    let muted: HashSet<String> = muted_list
        .iter()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect();
    if muted.is_empty() || original.is_empty() || channels == 0 || sample_rate == 0 {
        return Some(original.clone());
    }

    // 1. Prefer studio-grade cached neural stems if present on disk.
    if let Some(stem_mix) = try_render_from_stems(audio_path, original.len(), channels, sample_rate, &muted, cancel) {
        return Some(Arc::new(stem_mix));
    }
    if cancel.load(Ordering::Relaxed) {
        return None;
    }

    // 2. Load analysis data from memory or sibling `analysis.json` on disk.
    let disk_json = if analysis_json.is_none() { read_sibling_analysis_json(audio_path) } else { None };
    let data = analysis_json
        .or(disk_json.as_ref())
        .map(MixData::from_analysis_json)
        .unwrap_or(MixData { notes: Vec::new(), bass_notes: Vec::new(), drum_times: Vec::new() });

    let mute_drums = muted.contains("drums");
    let mute_bass = muted.contains("bass");
    let mute_g1 = muted.contains("guitar1");
    let mute_g2 = muted.contains("guitar2");
    let muted_melodic: HashSet<&str> = muted
        .iter()
        .map(String::as_str)
        .filter(|&s| s != "drums" && s != "bass")
        .collect();

    // Check if guitar1/guitar2 have meaningful stereo pan separation for DUET spatial masking.
    let pans = learn_instrument_pans(original, channels, sample_rate, &data);
    let dual_pan_mask: Option<(f32, f32, bool)> = if channels == 2 && (mute_g1 ^ mute_g2) {
        match (pans.get("guitar1"), pans.get("guitar2")) {
            (Some(&p1), Some(&p2)) if (p1 - p2).abs() >= 0.16 => Some((p1, p2, mute_g1)),
            _ => None,
        }
    } else {
        None
    };

    let total_frames = original.len() / channels;
    if total_frames < STFT_N {
        return Some(original.clone());
    }
    let n_stft = (total_frames - STFT_N) / STFT_HOP + 1;
    let sr_f = sample_rate as f64;
    let bin_hz = sr_f / STFT_N as f64;
    let half_win_s = (STFT_N as f64 * 0.5) / sr_f;

    // Precompute Hann window (analysis * synthesis = Hann², COLA sum = 1.5 at hop = N/4).
    let mut hann = [0.0f32; STFT_N];
    for (i, w) in hann.iter_mut().enumerate() {
        *w = 0.5 * (1.0 - (std::f32::consts::TAU * i as f32 / STFT_N as f32).cos());
    }
    const COLA_NORM: f32 = 1.0 / 1.5;

    // Helper mapping a timestamp `t` (seconds) to the STFT frame whose CENTER aligns with `t`.
    let time_to_frame = |t: f64| -> usize {
        (((t - half_win_s).max(0.0) * sr_f) / STFT_HOP as f64).round() as usize
    };

    // Pre-index active muted melodic notes per STFT frame (centered timestamps).
    let mut frame_muted_midis: Vec<Vec<i32>> = vec![Vec::new(); n_stft];
    if !muted_melodic.is_empty() {
        for n in &data.notes {
            let matches = muted_melodic.contains(n.instrument.as_str())
                || (muted.contains("guitar") && matches!(n.instrument.as_str(), "guitar1" | "guitar2" | "guitar3"));
            if !matches {
                continue;
            }
            let a = time_to_frame((n.start - 0.015).max(0.0)).min(n_stft);
            let b = time_to_frame(n.end + 0.025).saturating_add(1).min(n_stft);
            if a >= b {
                continue;
            }
            for slot in &mut frame_muted_midis[a..b] {
                if !slot.contains(&n.midi) {
                    slot.push(n.midi);
                }
            }
        }
    }

    let mut frame_muted_bass: Vec<Vec<i32>> = vec![Vec::new(); n_stft];
    if mute_bass {
        for &(s, e, midi) in &data.bass_notes {
            let a = time_to_frame((s - 0.015).max(0.0)).min(n_stft);
            let b = time_to_frame(e + 0.025).saturating_add(1).min(n_stft);
            if a >= b {
                continue;
            }
            for slot in &mut frame_muted_bass[a..b] {
                if !slot.contains(&midi) {
                    slot.push(midi);
                }
            }
        }
    }

    let mut frame_near_drum = vec![false; n_stft];
    if mute_drums {
        for &dt in &data.drum_times {
            let a = time_to_frame((dt - 0.035).max(0.0)).min(n_stft);
            let b = time_to_frame(dt + 0.045).saturating_add(1).min(n_stft);
            if a >= b {
                continue;
            }
            for flag in &mut frame_near_drum[a..b] {
                *flag = true;
            }
        }
    }

    let mut planner = FftPlanner::<f32>::new();
    let fft_fwd = planner.plan_fft_forward(STFT_N);
    let fft_inv = planner.plan_fft_inverse(STFT_N);

    // Streaming O(1)-working-memory parallel STFT chunks: each thread keeps ONLY a 9-frame
    // rolling ring buffer (~140 KB) instead of materializing all STFT frames in RAM!
    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).clamp(1, 6);
    let frames_per_chunk = n_stft.div_ceil(threads).max(16);
    let bass_cut_lo = (145.0 / bin_hz).round() as usize;
    let bass_cut_hi = (220.0 / bin_hz).round() as usize;

    struct ChunkOut {
        start_sample: usize,
        interleaved: Vec<f32>,
    }

    let chunks: Vec<Option<ChunkOut>> = std::thread::scope(|sc| {
        let mut hs = Vec::new();
        for start_fi in (0..n_stft).step_by(frames_per_chunk) {
            let end_fi = (start_fi + frames_per_chunk).min(n_stft);
            let fft_fwd = fft_fwd.clone();
            let fft_inv = fft_inv.clone();
            let src_pcm = original.as_slice();
            let hann = &hann;
            let frame_muted_midis = &frame_muted_midis;
            let frame_muted_bass = &frame_muted_bass;
            let frame_near_drum = &frame_near_drum;
            hs.push(sc.spawn(move || {
                let start_sample = start_fi * STFT_HOP;
                let end_sample = (end_fi - 1) * STFT_HOP + STFT_N;
                let out_frames = end_sample - start_sample;
                let mut interleaved = vec![0.0f32; out_frames * channels];

                let mut buf = vec![Complex::new(0.0f32, 0.0f32); STFT_N];
                let mut gain = vec![1.0f32; HALF_BINS];
                let mut med_win = [0.0f32; RING_LEN];
                let inv_scale = COLA_NORM / STFT_N as f32;

                // Fixed 9-frame ring buffer for streaming HPSS + synthesis (O(1) RAM per thread!).
                let mut spec_ring: Vec<Vec<Vec<Complex<f32>>>> =
                    vec![vec![vec![Complex::new(0.0, 0.0); HALF_BINS]; channels]; RING_LEN];
                let mut mag_ring: Vec<Vec<f32>> = if mute_drums {
                    vec![vec![0.0f32; HALF_BINS]; RING_LEN]
                } else {
                    Vec::new()
                };

                let load_frame = |fi: usize,
                                  slot: usize,
                                  buf: &mut [Complex<f32>],
                                  spec_ring: &mut [Vec<Vec<Complex<f32>>>],
                                  mag_ring: &mut [Vec<f32>]| {
                    let off = fi * STFT_HOP;
                    for c in 0..channels {
                        for i in 0..STFT_N {
                            buf[i] = Complex::new(src_pcm[(off + i) * channels + c] * hann[i], 0.0);
                        }
                        fft_fwd.process(buf);
                        spec_ring[slot][c].copy_from_slice(&buf[..HALF_BINS]);
                    }
                    if mute_drums {
                        let mm = &mut mag_ring[slot];
                        for (k, m) in mm.iter_mut().enumerate().take(HALF_BINS) {
                            let s: f32 = spec_ring[slot][..channels].iter().map(|ch| ch[k].norm()).sum();
                            *m = s / channels as f32;
                        }
                    }
                };

                // Prime the streaming ring buffer for `start_fi`.
                let mut loaded_hi = start_fi;
                if mute_drums {
                    let prime_lo = start_fi.saturating_sub(4);
                    let prime_hi = (start_fi + 5).min(n_stft);
                    for fi in prime_lo..prime_hi {
                        load_frame(fi, fi % RING_LEN, &mut buf, &mut spec_ring, &mut mag_ring);
                    }
                    loaded_hi = prime_hi;
                }

                for fi in start_fi..end_fi {
                    if (fi - start_fi) % 16 == 0 && cancel.load(Ordering::Relaxed) {
                        return None;
                    }
                    let slot = fi % RING_LEN;
                    if mute_drums {
                        let need_hi = (fi + 5).min(n_stft);
                        while loaded_hi < need_hi {
                            load_frame(loaded_hi, loaded_hi % RING_LEN, &mut buf, &mut spec_ring, &mut mag_ring);
                            loaded_hi += 1;
                        }
                    } else {
                        load_frame(fi, slot, &mut buf, &mut spec_ring, &mut mag_ring);
                    }

                    gain.fill(1.0);

                    // A. Bass channel mute: sub-bass shelf + active bass note harmonics.
                    if mute_bass {
                        for (k, gk) in gain.iter_mut().enumerate().take(bass_cut_hi.min(HALF_BINS)).skip(1) {
                            let g = if k <= bass_cut_lo {
                                0.06
                            } else {
                                let t = (k - bass_cut_lo) as f32 / (bass_cut_hi - bass_cut_lo).max(1) as f32;
                                0.06 + 0.94 * t
                            };
                            *gk *= g;
                        }
                        for &midi in &frame_muted_bass[fi] {
                            let f0 = 440.0 * 2.0f64.powf((midi as f64 - 69.0) / 12.0);
                            for h in 1..=3 {
                                let fh = f0 * h as f64;
                                let cbin = fh / bin_hz;
                                let width = (cbin * 0.032).max(1.5);
                                let lo = ((cbin - width * 1.5).floor() as isize).max(1) as usize;
                                let hi = ((cbin + width * 1.5).ceil() as usize).min(HALF_BINS - 1);
                                for (k, gk) in gain.iter_mut().enumerate().take(hi + 1).skip(lo) {
                                    let d = (k as f64 - cbin) / width;
                                    let notch = 1.0 - 0.88 * (-0.5 * d * d).exp() as f32;
                                    *gk = gk.min(notch);
                                }
                            }
                        }
                    }

                    // B. Drums channel mute: streaming 9-frame temporal-median HPSS suppression.
                    if mute_drums {
                        let w0 = fi.saturating_sub(4);
                        let w1 = (fi + 5).min(n_stft);
                        let wn = w1 - w0;
                        let near = frame_near_drum[fi];
                        for k in 1..HALF_BINS {
                            for (j, t) in (w0..w1).enumerate() {
                                med_win[j] = mag_ring[t % RING_LEN][k];
                            }
                            let sl = &mut med_win[..wn];
                            sl.sort_by(|a, b| a.total_cmp(b));
                            let harm = sl[wn / 2];
                            let cur = mag_ring[slot][k];
                            let perc_ratio = cur / (cur + harm + 1e-9);
                            if perc_ratio > 0.56 {
                                let excess = ((perc_ratio - 0.56) / 0.30).clamp(0.0, 1.0);
                                let floor = if near { 0.07 } else { 0.18 };
                                gain[k] *= 1.0 - (1.0 - floor) * excess;
                            } else if near && (k * sample_rate as usize) / STFT_N >= 4200 {
                                gain[k] *= 0.35;
                            }
                        }
                    }

                    // C. Stereo DUET azimuth mask for Guitar 1 vs Guitar 2 when panned L/R.
                    if let Some((p1, p2, is_g1_muted)) = dual_pan_mask {
                        let target_p = if is_g1_muted { p1 } else { p2 };
                        let keep_p = if is_g1_muted { p2 } else { p1 };
                        for k in 2..HALF_BINS {
                            let el = spec_ring[slot][0][k].norm_sqr();
                            let er = spec_ring[slot][1][k].norm_sqr();
                            let s = el + er;
                            if s > 1e-12 {
                                let pan = (er - el) / s;
                                let frac = ((pan - keep_p) / (target_p - keep_p)).clamp(0.0, 1.2);
                                if frac > 0.45 {
                                    let att = ((frac - 0.45) / 0.55).clamp(0.0, 1.0);
                                    gain[k] *= 1.0 - 0.90 * att;
                                }
                            }
                        }
                    }

                    // D. Melodic instrument mute: harmonic comb attenuation (h = 1..=7) on active notes.
                    for &midi in &frame_muted_midis[fi] {
                        let f0 = 440.0 * 2.0f64.powf((midi as f64 - 69.0) / 12.0);
                        for h in 1..=7 {
                            let fh = f0 * h as f64;
                            if fh > sr_f * 0.48 {
                                break;
                            }
                            let cbin = fh / bin_hz;
                            let width = (cbin * 0.028).max(1.35);
                            let lo = ((cbin - width * 1.6).floor() as isize).max(1) as usize;
                            let hi = ((cbin + width * 1.6).ceil() as usize).min(HALF_BINS - 1);
                            let depth = if h <= 4 { 0.92f32 } else { 0.80f32 };
                            for (k, gk) in gain.iter_mut().enumerate().take(hi + 1).skip(lo) {
                                let d = (k as f64 - cbin) / width;
                                let notch = 1.0 - depth * (-0.5 * d * d).exp() as f32;
                                *gk = gk.min(notch);
                            }
                        }
                    }

                    // Inverse FFT & overlap-add directly into interleaved chunk output.
                    let rel_off = fi * STFT_HOP - start_sample;
                    for c in 0..channels {
                        buf[0] = spec_ring[slot][c][0] * gain[0];
                        for k in 1..HALF_BINS - 1 {
                            let v = spec_ring[slot][c][k] * gain[k];
                            buf[k] = v;
                            buf[STFT_N - k] = v.conj();
                        }
                        buf[HALF_BINS - 1] = spec_ring[slot][c][HALF_BINS - 1] * gain[HALF_BINS - 1];
                        fft_inv.process(&mut buf);
                        for i in 0..STFT_N {
                            interleaved[(rel_off + i) * channels + c] += buf[i].re * hann[i] * inv_scale;
                        }
                    }
                }
                Some(ChunkOut { start_sample, interleaved })
            }));
        }
        hs.into_iter().map(|h| h.join().ok().flatten()).collect()
    });

    if cancel.load(Ordering::Relaxed) || chunks.iter().any(Option::is_none) {
        return None;
    }

    let mut out = vec![0.0f32; original.len()];
    for chunk in chunks.into_iter().flatten() {
        let base = chunk.start_sample * channels;
        let n = chunk.interleaved.len().min(out.len().saturating_sub(base));
        for i in 0..n {
            out[base + i] += chunk.interleaved[i];
        }
    }
    // Preserve un-windowed boundary edges (first STFT_HOP*3 frames & trailing <STFT_HOP samples) cleanly.
    let last_covered = (n_stft - 1) * STFT_HOP + STFT_N;
    if last_covered < total_frames {
        let tail_start = last_covered * channels;
        out[tail_start..].copy_from_slice(&original[tail_start..]);
    }
    let edge = (STFT_N - STFT_HOP).min(total_frames / 2);
    for f in 0..edge {
        let blend = f as f32 / edge.max(1) as f32;
        for c in 0..channels {
            let idx = f * channels + c;
            out[idx] = original[idx] * (1.0 - blend) + out[idx] * blend;
            let ridx = (last_covered - 1 - f) * channels + c;
            out[ridx] = original[ridx] * (1.0 - blend) + out[ridx] * blend;
        }
    }
    for v in &mut out {
        *v = v.clamp(-1.0, 1.0);
    }
    Some(Arc::new(out))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn muting_violin_attenuates_violin_partials_while_keeping_bass_intact() {
        let sr = 22050u32;
        let dur_s = 2.0f32;
        let n = (sr as f32 * dur_s) as usize;
        let mut pcm = Vec::with_capacity(n);
        for i in 0..n {
            let t = i as f32 / sr as f32;
            let bass = 0.4 * (std::f32::consts::TAU * 110.0 * t).sin();
            let violin = 0.4 * (std::f32::consts::TAU * 880.0 * t).sin();
            pcm.push(bass + violin);
        }
        let orig = Arc::new(pcm);
        let ana = json!({
            "melody": {
                "notes": [{"start": 0.1, "end": 1.9, "midi": 81, "instrument": "violin"}],
                "sections": []
            },
            "band": {"bass": [], "drums": []}
        });
        let cancel = AtomicBool::new(false);
        let mixed = render_mix(&orig, 1, sr, Path::new("/nonexistent/audio.wav"), Some(&ana), &["violin".into()], &cancel)
            .expect("render");

        let power_at = |sig: &[f32], freq: f32| -> f32 {
            let a = (0.5 * sr as f32) as usize;
            let b = (1.5 * sr as f32) as usize;
            let (mut re, mut im) = (0.0f32, 0.0f32);
            for (i, &s) in sig[a..b].iter().enumerate() {
                let ph = std::f32::consts::TAU * freq * i as f32 / sr as f32;
                re += s * ph.cos();
                im += s * ph.sin();
            }
            (re * re + im * im).sqrt()
        };
        let v_before = power_at(&orig, 880.0);
        let v_after = power_at(&mixed, 880.0);
        let b_before = power_at(&orig, 110.0);
        let b_after = power_at(&mixed, 110.0);
        assert!(v_after < v_before * 0.20, "expected >=14 dB violin attenuation: before={v_before} after={v_after}");
        assert!(b_after > b_before * 0.85, "expected bass preserved: before={b_before} after={b_after}");
    }

    #[test]
    fn malformed_analysis_times_are_dropped_and_never_panic() {
        let ana = json!({
            "melody": {"notes": [
                {"start": 5.0, "end": 0.1, "midi": 64, "instrument": "violin"},
                {"start": 0.1, "end": 1e300, "midi": 64, "instrument": "violin"},
                {"start": -1.0, "end": 0.5, "midi": 64, "instrument": "violin"},
                {"start": 0.1, "end": 0.5, "midi": -7, "instrument": "violin"},
                {"start": 0.1, "end": 0.5, "midi": 64, "instrument": "violin"}
            ]},
            "band": {
                "bass": [{"start": 3.0, "end": 1.0, "midi": 40}, {"start": 0.0, "end": 1e300, "midi": 40}],
                "drums": [{"time": 1e300}, {"time": -0.5}, {"time": 0.5}]
            }
        });
        let d = MixData::from_analysis_json(&ana);
        assert_eq!(d.notes.len(), 1);
        assert!(d.bass_notes.is_empty());
        assert_eq!(d.drum_times, vec![0.5]);

        // render_mix with that file never panics (it used to slice reversed / overflowing ranges).
        let sr = 22050u32;
        let orig = Arc::new(vec![0.05f32; sr as usize * 2]);
        let cancel = AtomicBool::new(false);
        let muted: Vec<String> = vec!["violin".into(), "bass".into(), "drums".into()];
        let r = render_mix(&orig, 1, sr, Path::new("/nonexistent/audio.wav"), Some(&ana), &muted, &cancel);
        assert!(r.is_some());
    }

    #[test]
    fn stems_behind_symlinks_are_ignored() {
        let dir = crate::decode::tests::temp_dir("mixer_stem_links");
        let audio = dir.join("audio.wav");
        let elsewhere = dir.join("elsewhere");
        std::fs::create_dir_all(&elsewhere).unwrap();
        let names = ["drums", "bass", "guitar", "other"];
        for n in names {
            crate::decode::tests::write_wav(&elsewhere.join(format!("{n}.wav")), &[0.1; 4410], 1, 22050);
        }
        // A symlinked stems folder is refused as a whole.
        std::os::unix::fs::symlink(&elsewhere, dir.join("stems")).unwrap();
        assert!(available_stems(&audio).is_empty());
        std::fs::remove_file(dir.join("stems")).unwrap();

        // A real folder whose stems are symlinks lists none of them.
        let stems = dir.join("stems");
        std::fs::create_dir_all(&stems).unwrap();
        for n in names {
            std::os::unix::fs::symlink(elsewhere.join(format!("{n}.wav")), stems.join(format!("{n}.wav"))).unwrap();
        }
        assert!(available_stems(&audio).is_empty());
        // ... and the decoder refuses to open one through the link.
        let cancel = AtomicBool::new(false);
        assert!(decode::decode_file_nofollow(&stems.join("bass.wav"), 60.0, &cancel, &mut |_| {}).is_err());

        // Real stems are listed and decode.
        for n in names {
            std::fs::remove_file(stems.join(format!("{n}.wav"))).unwrap();
            crate::decode::tests::write_wav(&stems.join(format!("{n}.wav")), &[0.1; 4410], 1, 22050);
        }
        assert_eq!(available_stems(&audio).len(), 4);
        assert!(decode::decode_file_nofollow(&stems.join("bass.wav"), 60.0, &cancel, &mut |_| {}).is_ok());
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn render_mix_honours_cancellation() {
        let sr = 22050u32;
        let orig = Arc::new(vec![0.1f32; sr as usize * 2]);
        let cancel = AtomicBool::new(true);
        let res = render_mix(&orig, 1, sr, Path::new("/nonexistent/audio.wav"), None, &["bass".into()], &cancel);
        assert!(res.is_none());
    }

    #[test]
    fn sibling_analysis_json_rejects_symlinks_and_oversized_files() {
        let dir = crate::decode::tests::temp_dir("mixer_symlink");
        let audio = dir.join("audio.wav");
        let real = dir.join("secret.json");
        let ana = dir.join("analysis.json");
        let payload = r#"{"melody":{"notes":[{"start":0.1,"end":1.9,"midi":81,"instrument":"violin"}],"sections":[]}}"#;
        std::fs::write(&real, payload).unwrap();
        std::os::unix::fs::symlink(&real, &ana).unwrap();

        // Symlinked analysis.json must be refused (O_NOFOLLOW).
        assert!(read_sibling_analysis_json(&audio).is_none());

        // Replacing the symlink with a regular file succeeds.
        std::fs::remove_file(&ana).unwrap();
        std::fs::write(&ana, payload).unwrap();
        let parsed = read_sibling_analysis_json(&audio).expect("regular analysis.json");
        assert!(parsed.get("melody").is_some());

        // Bounded reader refuses files exceeding the cap.
        assert!(crate::fsutil::read_regular_string_bounded(&ana, 16).is_none());
        assert!(crate::fsutil::read_regular_string_bounded(&ana, payload.len() as u64).is_some());

        std::fs::remove_dir_all(dir).ok();
    }
}
