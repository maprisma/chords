//! Pure-Rust neural instrument tagger powered by EfficientAT `mn10_as` (MIT, Florian Schmid)
//! running via `tract-onnx` on exact 128-bin Kaldi log-mel spectrograms (`32 kHz`, 10 s windows).
//!
//! Produces song-level instrument presence probabilities AND time-resolved per-window activity
//! curves across Guitar, Violin, Flute, Keys/Piano, Saxophone, Trumpet, Bass, Drums, and
//! Percussion — eliminating hand-tuned timbre false positives across real concert recordings.

use super::tagger_mel::{MEL_BANDS, MEL_WEIGHTS};
use crate::decode;
use rustfft::{FftPlanner, num_complex::Complex};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use tract_onnx::prelude::*;

pub const TAGGER_RATE: u32 = 32_000;
const WIN_SAMPLES: usize = 10 * TAGGER_RATE as usize; // 10 s (320,000 samples)
const HOP_SAMPLES: usize = 5 * TAGGER_RATE as usize;  // 5 s hop
const N_FFT: usize = 1024;
const WIN_LEN: usize = 800;
const HOP_LEN: usize = 320;
const N_MELS: usize = 128;
const N_FRAMES: usize = 1000; // (320000 - 1 + 1024 - 1024) / 320 + 1 = 1000

// Exact AudioSet 527-class indices (verified against EfficientAT class_labels_indices.csv).
const IDX_GUITAR: &[usize] = &[140, 141, 143, 144, 139]; // Guitar, Electric, Acoustic, Steel/slide, Plucked
const IDX_VIOLIN: &[usize] = &[191];                     // Violin/fiddle (exclude 189 Bowed string which fires on Double bass)
const IDX_FLUTE: &[usize] = &[196];                      // Flute
const IDX_KEYS: &[usize] = &[153, 154, 152, 155, 157];   // Piano, Electric piano, Keyboard, Organ, Hammond
const IDX_SAXOPHONE: &[usize] = &[197];                  // Saxophone
const IDX_TRUMPET: &[usize] = &[187];                    // Trumpet
const IDX_BASS: &[usize] = &[142, 194];                       // Bass guitar, Double bass
const IDX_DRUMS: &[usize] = &[162, 163, 165, 168, 171, 172];  // Drum kit, Drum machine, Snare, Bass drum, Cymbal, Hi-hat
const IDX_PERCUSSION: &[usize] = &[170, 161, 164];            // Tabla, Percussion, Drum (bongos, congas, cajón, hand drums)
const IDX_SINGING: &[usize] = &[27, 33, 32];             // Singing, Female singing, Male singing

const MODEL_FILENAME: &str = "efficientat-mn10-as-mel.onnx";

type Runnable = Arc<TypedRunnableModel>;

static MODEL: OnceLock<Option<Runnable>> = OnceLock::new();

/// Per-window probability vector across our musical instrument groups.
#[derive(Clone, Copy, Debug, Default)]
pub struct InstProbs {
    pub guitar: f32,
    pub violin: f32,
    pub flute: f32,
    pub keys: f32,
    pub saxophone: f32,
    pub trumpet: f32,
    pub bass: f32,
    pub drums: f32,
    pub percussion: f32,
    pub singing: f32,
}

impl InstProbs {
    /// Solo-class probabilities matching `melody.rs` `[Guitar, Violin, Saxophone, Trumpet, Flute, Keys]`.
    pub fn solo_array(&self) -> [f32; 6] {
        [self.guitar, self.violin, self.saxophone, self.trumpet, self.flute, self.keys]
    }
}

#[derive(Clone, Copy, Debug)]
pub struct TagWindow {
    pub start: f64,
    pub end: f64,
    pub probs: InstProbs,
}

#[derive(Clone, Copy, Debug, Default)]
#[allow(dead_code)]
pub struct InstStat {
    pub max: f32,
    pub p95: f32,
    pub p85: f32,
    pub mean: f32,
}

/// Complete instrument tagging result for a track.
#[derive(Clone, Debug)]
#[allow(dead_code)]
pub struct TagTrack {
    pub windows: Vec<TagWindow>,
    pub guitar: InstStat,
    pub violin: InstStat,
    pub flute: InstStat,
    pub keys: InstStat,
    pub saxophone: InstStat,
    pub trumpet: InstStat,
    pub bass: InstStat,
    pub drums: InstStat,
    pub percussion: InstStat,
}

impl TagTrack {
    /// Smooth probability estimate at timestamp `t` (seconds), averaging all windows covering `t`.
    pub fn probs_at(&self, t: f64) -> InstProbs {
        if self.windows.is_empty() {
            return InstProbs::default();
        }
        let mut sum = InstProbs::default();
        let mut w_sum = 0.0f32;
        for w in &self.windows {
            if t >= w.start && t <= w.end {
                let center = 0.5 * (w.start + w.end);
                let half = (0.5 * (w.end - w.start)).max(0.5);
                let dist = ((t - center).abs() / half).min(1.0) as f32;
                let wt = 1.0 - 0.5 * dist;
                sum.guitar += w.probs.guitar * wt;
                sum.violin += w.probs.violin * wt;
                sum.flute += w.probs.flute * wt;
                sum.keys += w.probs.keys * wt;
                sum.saxophone += w.probs.saxophone * wt;
                sum.trumpet += w.probs.trumpet * wt;
                sum.bass += w.probs.bass * wt;
                sum.drums += w.probs.drums * wt;
                sum.percussion += w.probs.percussion * wt;
                sum.singing += w.probs.singing * wt;
                w_sum += wt;
            }
        }
        if w_sum <= 0.0 {
            // Clamp to nearest window edge.
            let nearest = if t < self.windows[0].start {
                self.windows[0].probs
            } else {
                self.windows.last().unwrap().probs
            };
            return nearest;
        }
        InstProbs {
            guitar: sum.guitar / w_sum,
            violin: sum.violin / w_sum,
            flute: sum.flute / w_sum,
            keys: sum.keys / w_sum,
            saxophone: sum.saxophone / w_sum,
            trumpet: sum.trumpet / w_sum,
            bass: sum.bass / w_sum,
            drums: sum.drums / w_sum,
            percussion: sum.percussion / w_sum,
            singing: sum.singing / w_sum,
        }
    }

    /// Whether a solo instrument class `[Guitar, Violin, Saxophone, Trumpet, Flute, Keys]`
    /// is genuinely present in this recording according to the neural tagger.
    pub fn allows_solo(&self, class_idx: usize) -> bool {
        let guitar_ok = self.guitar.p95 >= 0.14 && self.guitar.max >= 0.22;
        let violin_ok = self.violin.p95 >= 0.16 && self.violin.max >= 0.25;
        let sax_ok = self.saxophone.p95 >= 0.16 && self.saxophone.max >= 0.25;
        let trumpet_ok = self.trumpet.p95 >= 0.16 && self.trumpet.max >= 0.25;
        let flute_ok = self.flute.p95 >= 0.16 && self.flute.max >= 0.25;
        // In classic acoustic/jazz recordings without guitar (e.g. Take Five), warm comping piano
        // under sax/drums can score modestly (~0.05) while guitar is near-zero; allow Keys when
        // Guitar is absent and ensemble context (horns/bass/drums) + piano evidence are present.
        let keys_ok = (self.keys.p95 >= 0.16 && self.keys.max >= 0.24)
            || (!guitar_ok
                && self.keys.max >= 0.04
                && (sax_ok || trumpet_ok || flute_ok || self.allows_bass() || self.allows_drums()));
        let any_ok = guitar_ok || violin_ok || sax_ok || trumpet_ok || flute_ok || keys_ok;
        match class_idx {
            0 => guitar_ok || !any_ok,
            1 => violin_ok,
            2 => sax_ok,
            3 => trumpet_ok,
            4 => flute_ok,
            5 => keys_ok,
            _ => false,
        }
    }

    /// Whether a genuine drum kit or drum machine is present.
    pub fn allows_drum_kit(&self) -> bool {
        self.drums.p95 >= 0.16 || (self.drums.max >= 0.35 && self.drums.p85 >= 0.10)
    }

    /// Whether genuine drums or rhythmic percussion (drum kit, bongos, congas, tabla, cajón) are present.
    pub fn allows_drums(&self) -> bool {
        self.allows_drum_kit() || (self.percussion.p95 >= 0.25 && self.percussion.max >= 0.38)
    }

    /// Whether a genuine bass instrument (bass guitar / double bass) is present.
    /// When `dsp_bass_standalone` is true (strong sub-guitar bass energy without relying on drum-kit
    /// ensemble boost, e.g. acoustic/flamenco/bossa recordings with electric bass), a clear bass peak
    /// (`max >= 0.30, p95 >= 0.05`) suffices; solo/duo acoustic guitars without bass stay blocked.
    pub fn allows_bass(&self) -> bool {
        self.allows_bass_with_dsp(false)
    }

    pub fn allows_bass_with_dsp(&self, dsp_bass_standalone: bool) -> bool {
        self.bass.p95 >= 0.16
            || (self.bass.max >= 0.35 && self.bass.p85 >= 0.07)
            || (self.allows_drum_kit() && self.bass.max >= 0.15 && self.bass.p95 >= 0.05)
            || (dsp_bass_standalone && self.bass.max >= 0.30 && self.bass.p95 >= 0.05)
    }
}

/// Locate the bundled `efficientat-mn10-as-mel.onnx` file across dev, local install, tarball, and AppImage layouts.
pub fn find_model_path() -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(dir) = std::env::var("MAPRISMA_CHORDS_MODEL_DIR") {
        candidates.push(PathBuf::from(dir).join(MODEL_FILENAME));
    }
    if let Ok(exe) = std::env::current_exe()
        && let Some(dir) = exe.parent()
    {
        candidates.push(dir.join("../share/maprisma-chords/models").join(MODEL_FILENAME));
        candidates.push(dir.join("models").join(MODEL_FILENAME));
        candidates.push(dir.join("../models").join(MODEL_FILENAME));
    }
    if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
        candidates.push(PathBuf::from(xdg).join("maprisma-chords/models").join(MODEL_FILENAME));
    }
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        candidates.push(PathBuf::from(local).join("maprisma-chords/models").join(MODEL_FILENAME));
    }
    if let Ok(home) = std::env::var("HOME").or_else(|_| std::env::var("USERPROFILE")) {
        candidates.push(PathBuf::from(home).join(".local/share/maprisma-chords/models").join(MODEL_FILENAME));
    }
    #[cfg(debug_assertions)]
    candidates.push(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("models").join(MODEL_FILENAME));
    candidates.into_iter().find(|p| model_file_ok(p))
}

/// Largest model file we read (the bundled one is ~20 MB).
const MAX_MODEL_BYTES: u64 = 64 * 1024 * 1024;

/// The same checks as [`read_model_file`], without opening: a regular file
/// (the last path component is not followed when it is a symlink) of
/// 1 B … 64 MiB.
fn model_file_ok(p: &Path) -> bool {
    std::fs::symlink_metadata(p)
        .is_ok_and(|m| m.file_type().is_file() && m.len() > 0 && m.len() <= MAX_MODEL_BYTES)
}

/// Read the model file bounded: `O_NOFOLLOW` (no symlink as the last
/// component), `O_NONBLOCK` (a FIFO swapped in never blocks open(2)), a
/// regular file by fstat, at most [`MAX_MODEL_BYTES`]. Read into memory
/// instead of tract's mmap, so a file truncated while loading cannot SIGBUS
/// the engine.
fn read_model_file(p: &Path) -> Option<Vec<u8>> {
    use std::io::Read;
    let mut opts = std::fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC);
    }
    #[cfg(not(unix))]
    {
        if !std::fs::symlink_metadata(p).map(|m| m.file_type().is_file()).unwrap_or(false) {
            return None;
        }
    }
    let f = opts.open(p).ok()?;
    let m = f.metadata().ok()?;
    if !m.is_file() || m.len() == 0 || m.len() > MAX_MODEL_BYTES {
        return None;
    }
    let mut bytes = Vec::with_capacity(m.len() as usize);
    f.take(MAX_MODEL_BYTES + 1).read_to_end(&mut bytes).ok()?;
    (!bytes.is_empty() && bytes.len() as u64 <= MAX_MODEL_BYTES).then_some(bytes)
}

fn load_model_from(path: &Path) -> Option<Runnable> {
    let bytes = read_model_file(path)?;
    let model = tract_onnx::onnx()
        .model_for_read(&mut bytes.as_slice())
        .ok()?
        .with_input_fact(0, f32::fact([1, 1, N_MELS, N_FRAMES]).into())
        .ok()?
        .into_optimized()
        .ok()?
        .into_runnable()
        .ok()?;
    Some(model)
}

fn model() -> Option<Runnable> {
    MODEL
        .get_or_init(|| find_model_path().and_then(|p| load_model_from(&p)))
        .clone()
}

/// Compute the exact 128 × 1000 Kaldi log-mel spectrogram for a 10-second (`320,000`-sample) 32 kHz clip.
fn compute_log_mel(win: &[f32], hann: &[f32; N_FFT], fft: &Arc<dyn rustfft::Fft<f32>>) -> Vec<f32> {
    debug_assert_eq!(win.len(), WIN_SAMPLES);
    // 1. Pre-emphasis: y[t] = x[t+1] - 0.97 * x[t]  (len = 319,999)
    let pre_len = WIN_SAMPLES - 1;
    let pad = N_FFT / 2; // 512 reflect pad on each side
    let mut padded = vec![0.0f32; pre_len + 2 * pad];
    for i in 0..pre_len {
        padded[pad + i] = win[i + 1] - 0.97 * win[i];
    }
    // Reflect padding matching torch.stft(..., center=True)
    for k in 0..pad {
        padded[pad - 1 - k] = padded[pad + 1 + k];
        padded[pad + pre_len + k] = padded[pad + pre_len - 2 - k];
    }

    // 2. STFT power spectrum + Kaldi mel bank projection -> layout [128, 1000]
    let mut mel_out = vec![0.0f32; N_MELS * N_FRAMES];
    let mut buf = vec![Complex::new(0.0f32, 0.0f32); N_FFT];
    let mut power = [0.0f32; N_FFT / 2 + 1];

    for t in 0..N_FRAMES {
        let off = t * HOP_LEN;
        for i in 0..N_FFT {
            buf[i] = Complex::new(padded[off + i] * hann[i], 0.0);
        }
        fft.process(&mut buf);
        for (k, p) in power.iter_mut().enumerate() {
            let c = buf[k];
            *p = c.re * c.re + c.im * c.im;
        }
        for (m, &(start_bin, w0, w1)) in MEL_BANDS.iter().enumerate() {
            let mut acc = 0.0f32;
            for (j, &w) in MEL_WEIGHTS[w0..w1].iter().enumerate() {
                acc += w * power[start_bin + j];
            }
            mel_out[m * N_FRAMES + t] = ((acc + 1e-5).ln() + 4.5) * 0.2;
        }
    }
    mel_out
}

fn hann_centered() -> [f32; N_FFT] {
    let mut w = [0.0f32; N_FFT];
    let off = (N_FFT - WIN_LEN) / 2; // 112
    for i in 0..WIN_LEN {
        w[off + i] = 0.5 * (1.0 - (std::f32::consts::TAU * i as f32 / (WIN_LEN - 1) as f32).cos());
    }
    w
}

fn group_max(probs: &[f32], idxs: &[usize]) -> f32 {
    idxs.iter().filter_map(|&i| probs.get(i).copied()).fold(0.0f32, f32::max)
}

fn stat_of(vals: &[f32]) -> InstStat {
    if vals.is_empty() {
        return InstStat::default();
    }
    let mut s = vals.to_vec();
    s.sort_by(|a, b| a.total_cmp(b));
    let pct = |q: f32| -> f32 {
        let idx = ((s.len() - 1) as f32 * q).round() as usize;
        s[idx.min(s.len() - 1)]
    };
    InstStat {
        max: *s.last().unwrap(),
        p95: pct(0.95),
        p85: pct(0.85),
        mean: vals.iter().sum::<f32>() / vals.len() as f32,
    }
}

/// Tag mono audio at `rate` Hz across sliding 10-second windows (5-second hop).
/// Returns `None` if the ONNX model file is unavailable, audio is too short, or cancelled.
#[cfg(test)]
pub fn tag_audio(mono: &[f32], rate: u32, cancel: &AtomicBool) -> Option<TagTrack> {
    tag_audio_metered(mono, rate, cancel, &super::Meter::default())
}

/// [`tag_audio`] that reports its progress (0…1) in `meter`.
pub fn tag_audio_metered(mono: &[f32], rate: u32, cancel: &AtomicBool, meter: &super::Meter) -> Option<TagTrack> {
    if mono.len() < rate as usize || cancel.load(Ordering::Relaxed) {
        return None;
    }
    let runnable = model()?;
    let wav32 = if rate == TAGGER_RATE {
        mono.to_vec()
    } else {
        decode::resample(mono, 1, rate, TAGGER_RATE).ok()?
    };
    if wav32.is_empty() || cancel.load(Ordering::Relaxed) {
        return None;
    }
    meter.set(0.3);

    let n_win = if wav32.len() <= WIN_SAMPLES {
        1
    } else {
        (wav32.len() - WIN_SAMPLES) / HOP_SAMPLES + 1
    };
    let hann = hann_centered();
    let mut planner = FftPlanner::<f32>::new();
    let fft = planner.plan_fft_forward(N_FFT);

    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).clamp(1, 6);
    let chunk = n_win.div_ceil(threads).max(1);
    let windows_done = std::sync::atomic::AtomicUsize::new(0);
    let parts: Vec<Vec<TagWindow>> = std::thread::scope(|sc| {
        let mut hs = Vec::new();
        for start_w in (0..n_win).step_by(chunk) {
            let end_w = (start_w + chunk).min(n_win);
            let runnable = runnable.clone();
            let fft = fft.clone();
            let wav = &wav32;
            let hann = &hann;
            let windows_done = &windows_done;
            hs.push(sc.spawn(move || {
                let mut out = Vec::with_capacity(end_w - start_w);
                let mut padded_short = Vec::new();
                for wi in start_w..end_w {
                    if cancel.load(Ordering::Relaxed) {
                        break;
                    }
                    let s = wi * HOP_SAMPLES;
                    let slice: &[f32] = if s + WIN_SAMPLES <= wav.len() {
                        &wav[s..s + WIN_SAMPLES]
                    } else {
                        padded_short.clear();
                        padded_short.extend_from_slice(&wav[s..]);
                        padded_short.resize(WIN_SAMPLES, 0.0);
                        &padded_short
                    };
                    let mel = compute_log_mel(slice, hann, &fft);
                    let Ok(input) = Tensor::from_shape(&[1, 1, N_MELS, N_FRAMES], &mel) else {
                        continue;
                    };
                    let Ok(result) = runnable.run(tvec!(input.into())) else {
                        continue;
                    };
                    let Ok(view) = result[0].to_plain_array_view::<f32>() else {
                        continue;
                    };
                    let Some(p) = view.as_slice() else {
                        continue;
                    };
                    let probs = InstProbs {
                        guitar: group_max(p, IDX_GUITAR),
                        violin: group_max(p, IDX_VIOLIN),
                        flute: group_max(p, IDX_FLUTE),
                        keys: group_max(p, IDX_KEYS),
                        saxophone: group_max(p, IDX_SAXOPHONE),
                        trumpet: group_max(p, IDX_TRUMPET),
                        bass: group_max(p, IDX_BASS),
                        drums: group_max(p, IDX_DRUMS),
                        percussion: group_max(p, IDX_PERCUSSION),
                        singing: group_max(p, IDX_SINGING),
                    };
                    let done = windows_done.fetch_add(1, Ordering::Relaxed) + 1;
                    meter.set(0.3 + 0.7 * done as f64 / n_win as f64);
                    let start_s = s as f64 / TAGGER_RATE as f64;
                    let end_s = (s + WIN_SAMPLES).min(wav.len()) as f64 / TAGGER_RATE as f64;
                    out.push(TagWindow { start: start_s, end: end_s, probs });
                }
                out
            }));
        }
        hs.into_iter().map(|h| h.join().unwrap_or_default()).collect()
    });
    if cancel.load(Ordering::Relaxed) {
        return None;
    }
    let windows: Vec<TagWindow> = parts.into_iter().flatten().collect();
    if windows.is_empty() {
        return None;
    }

    let collect = |f: fn(&InstProbs) -> f32| -> InstStat {
        let v: Vec<f32> = windows.iter().map(|w| f(&w.probs)).collect();
        stat_of(&v)
    };
    Some(TagTrack {
        guitar: collect(|p| p.guitar),
        violin: collect(|p| p.violin),
        flute: collect(|p| p.flute),
        keys: collect(|p| p.keys),
        saxophone: collect(|p| p.saxophone),
        trumpet: collect(|p| p.trumpet),
        bass: collect(|p| p.bass),
        drums: collect(|p| p.drums),
        percussion: collect(|p| p.percussion),
        windows,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_loads_and_tags_synthetic_audio() {
        let Some(path) = find_model_path() else {
            return; // skip if model weights not present
        };
        assert!(path.is_file());
        // 10 s silent/sine test verifies end-to-end tract inference runs cleanly without panicking.
        let mut x = vec![0.0f32; 10 * TAGGER_RATE as usize];
        for (i, v) in x.iter_mut().enumerate() {
            *v = 0.2 * (std::f32::consts::TAU * 440.0 * i as f32 / TAGGER_RATE as f32).sin();
        }
        let t = tag_audio(&x, TAGGER_RATE, &AtomicBool::new(false)).expect("tag_audio");
        assert_eq!(t.windows.len(), 1);
        assert!(t.guitar.max.is_finite());
    }

    /// The model file is found and read only when it is a regular file of
    /// 1 B … 64 MiB that is not a symlink; a FIFO never blocks (agy L5).
    #[test]
    fn model_file_checks_refuse_links_fifos_empty_and_huge_files() {
        let dir = crate::decode::tests::temp_dir("model");
        let real = dir.join("real.onnx");
        std::fs::write(&real, b"not really a model").unwrap();
        assert!(model_file_ok(&real));
        assert_eq!(read_model_file(&real).as_deref(), Some(&b"not really a model"[..]));
        let link = dir.join("link.onnx");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let empty = dir.join("empty.onnx");
        std::fs::write(&empty, b"").unwrap();
        let huge = dir.join("huge.onnx");
        std::fs::File::create(&huge).unwrap().set_len(MAX_MODEL_BYTES + 1).unwrap();
        let fifo = dir.join("fifo.onnx");
        let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
        // SAFETY: mkfifo with a valid NUL-terminated path.
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        for p in [&link, &empty, &huge, &fifo, &dir.join("missing.onnx")] {
            assert!(!model_file_ok(p), "{}", p.display());
            assert!(read_model_file(p).is_none(), "{}", p.display());
        }
        // A broken model file is no model (the DSP gates then decide).
        assert!(load_model_from(&real).is_none());
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn presence_gates_and_window_interpolation_behave_accurately() {
        let mk = |max: f32, p95: f32, p85: f32| InstStat { max, p95, p85, mean: p85 * 0.5 };
        let track = TagTrack {
            windows: vec![
                TagWindow {
                    start: 0.0,
                    end: 10.0,
                    probs: InstProbs { guitar: 0.8, flute: 0.05, ..Default::default() },
                },
                TagWindow {
                    start: 5.0,
                    end: 15.0,
                    probs: InstProbs { guitar: 0.1, flute: 0.6, ..Default::default() },
                },
            ],
            guitar: mk(0.85, 0.77, 0.53),
            violin: mk(0.54, 0.10, 0.04), // below p95=0.16 -> disallowed!
            flute: mk(0.62, 0.42, 0.06),
            keys: mk(0.31, 0.21, 0.09),
            saxophone: mk(0.09, 0.04, 0.02),
            trumpet: mk(0.05, 0.02, 0.01),
            bass: mk(0.62, 0.22, 0.09),
            drums: mk(0.79, 0.68, 0.39),
            percussion: mk(0.10, 0.05, 0.02),
        };
        assert!(track.allows_solo(0)); // Guitar
        assert!(!track.allows_solo(1)); // Violin blocked
        assert!(!track.allows_solo(2)); // Sax blocked
        assert!(!track.allows_solo(3)); // Trumpet blocked
        assert!(track.allows_solo(4)); // Flute allowed
        assert!(track.allows_solo(5)); // Keys allowed
        assert!(track.allows_bass());
        assert!(track.allows_drums());

        // Midpoint overlap t=7.5 blends both windows smoothly.
        let p_mid = track.probs_at(7.5);
        assert!(p_mid.guitar > 0.35 && p_mid.guitar < 0.55);
        assert!(p_mid.flute > 0.25 && p_mid.flute < 0.40);
        // At t=12.5 only window 2 covers it.
        let p_late = track.probs_at(12.5);
        assert!((p_late.flute - 0.6).abs() < 1e-4);
    }

    #[test]
    fn non_guitar_jazz_quartet_allows_keys_sax_bass_drums_and_blocks_guitar_violin() {
        let mk = |max: f32, p95: f32, p85: f32| InstStat { max, p95, p85, mean: p85 * 0.5 };
        // Profile matching Dave Brubeck's Take Five (Saxophone, Piano, Double Bass, Drums — no Guitar/Violin).
        let track = TagTrack {
            windows: vec![],
            guitar: mk(0.14, 0.07, 0.03),
            violin: mk(0.03, 0.02, 0.01),
            flute: mk(0.01, 0.00, 0.00),
            keys: mk(0.054, 0.05, 0.03),
            saxophone: mk(0.71, 0.61, 0.52),
            trumpet: mk(0.12, 0.11, 0.07),
            bass: mk(0.50, 0.28, 0.17),
            drums: mk(0.50, 0.44, 0.36),
            percussion: mk(0.50, 0.42, 0.30),
        };
        assert!(!track.allows_solo(0)); // Guitar blocked!
        assert!(!track.allows_solo(1)); // Violin blocked!
        assert!(track.allows_solo(2));  // Saxophone allowed!
        assert!(!track.allows_solo(3)); // Trumpet blocked!
        assert!(!track.allows_solo(4)); // Flute blocked!
        assert!(track.allows_solo(5));  // Keys (Piano) allowed!
        assert!(track.allows_bass());
        assert!(track.allows_drums());

        // Profile matching John Coltrane's My Favorite Things (hard-panned 1961 stereo jazz quartet).
        let coltrane = TagTrack {
            windows: vec![],
            guitar: mk(0.07, 0.04, 0.03),
            violin: mk(0.11, 0.02, 0.01),
            flute: mk(0.02, 0.01, 0.00),
            keys: mk(0.36, 0.26, 0.19),
            saxophone: mk(0.72, 0.63, 0.55),
            trumpet: mk(0.05, 0.03, 0.02),
            bass: mk(0.23, 0.06, 0.05),
            drums: mk(0.37, 0.24, 0.17),
            percussion: mk(0.19, 0.15, 0.10),
        };
        assert!(!coltrane.allows_solo(0)); // Guitar blocked
        assert!(!coltrane.allows_solo(1)); // Violin blocked
        assert!(coltrane.allows_solo(2));  // Saxophone allowed
        assert!(coltrane.allows_solo(5));  // Keys allowed
        assert!(coltrane.allows_bass());   // Double bass allowed alongside drum kit
        assert!(coltrane.allows_drums());  // 3/4 jazz waltz drums allowed

        // Profile matching Paco de Lucía's Entre dos aguas (flamenco guitars + electric bass + bongos/percussion).
        let entre_dos_aguas = TagTrack {
            windows: vec![],
            guitar: mk(0.52, 0.47, 0.40),
            violin: mk(0.02, 0.01, 0.00),
            flute: mk(0.01, 0.00, 0.00),
            keys: mk(0.01, 0.01, 0.00),
            saxophone: mk(0.00, 0.00, 0.00),
            trumpet: mk(0.01, 0.00, 0.00),
            bass: mk(0.36, 0.05, 0.03),
            drums: mk(0.14, 0.09, 0.06),
            percussion: mk(0.60, 0.37, 0.30),
        };
        assert!(entre_dos_aguas.allows_solo(0));               // Guitar allowed
        assert!(entre_dos_aguas.allows_drums());               // Bongos / percussion allowed!
        assert!(!entre_dos_aguas.allows_drum_kit());           // Not a full drum kit
        assert!(entre_dos_aguas.allows_bass_with_dsp(true));   // Electric bass allowed with standalone DSP proof!

        // Profile matching McLaughlin / Ponty / Zakir Hussain Lotus Feet (guitar + violin + tabla, NO bass).
        let lotus_trio = TagTrack {
            windows: vec![],
            guitar: mk(0.24, 0.16, 0.12),
            violin: mk(0.50, 0.29, 0.20),
            flute: mk(0.14, 0.07, 0.04),
            keys: mk(0.22, 0.11, 0.06),
            saxophone: mk(0.17, 0.05, 0.02),
            trumpet: mk(0.03, 0.01, 0.00),
            bass: mk(0.28, 0.11, 0.04),
            drums: mk(0.01, 0.01, 0.00),
            percussion: mk(0.72, 0.65, 0.52),
        };
        assert!(lotus_trio.allows_drums());                    // Zakir Hussain tabla allowed!
        assert!(!lotus_trio.allows_drum_kit());                // No drum kit
        assert!(!lotus_trio.allows_bass_with_dsp(false));      // No fake bass from tabla bayan!
    }
}
