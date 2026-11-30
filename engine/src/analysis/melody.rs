//! Melody / solo-note transcription of the lead line (single notes over
//! the chords), our own code:
//!
//! 1. STFT 2048 / hop 441 (~20 ms) at 22050 Hz → spectral peaks →
//!    harmonic-sum salience over E2–E6 in 10-cent bins (each peak votes for
//!    the f0s it can be a harmonic of: weights 1, 0.8, 0.64 … for
//!    harmonics 1, 2, 3 …, cos² spread ±50 c).
//! 2. Per frame the 5 best salience peaks are candidates. Voicing: the best
//!    candidate must be loud enough (vs. the song) and *prominent* — clearly
//!    above the best candidate that is not harmonically related to it (not an
//!    octave, fifth or twelfth away), with hysteresis. A strummed chord has
//!    several equally strong pitches and stays unvoiced.
//! 3. Viterbi over the candidates of each voiced run (cost: salience loss +
//!    distance in semitones) → smooth f0 track.
//! 4. Notes: split at pitch moves ≥ 70 cents that last ≥ 80 ms (against the last 400 ms) and at strong
//!    onsets (spectral flux); vibrato and bends stay one note; notes shorter
//!    than 60 ms are dropped.
//! 5. Speech rejection per phrase: talking has gliding pitch and notes that
//!    do not sit on the tuning grid; such phrases become `speech` sections.
//! 6. Sections: lead runs of ≥ 2 bars and ≥ 6 notes are `solo`, talking is
//!    `speech`, the rest `rhythm`.

use super::spectrum::{Peak, estimate_tuning, pick_peaks, stft_for_each};
use crate::protocol::{EResult, ErrorCode, err};
use serde::{Deserialize, Serialize};
use std::sync::atomic::{AtomicBool, Ordering};

const N: usize = 2048;
/// ~20 ms at 22050 Hz (frame counts below are derived from times).
const HOP: usize = 441;
const FRAME_S: f32 = HOP as f32 / 22050.0;
const fn frames_for(ms: u32) -> usize {
    let f = (ms as f32 / 1000.0 / FRAME_S + 0.5) as usize;
    if f < 1 { 1 } else { f }
}
const MIDI_LO: f32 = 40.0; // E2
const MIDI_HI: f32 = 88.0; // E6
const BIN: f32 = 0.1; // semitones (10 cents)
/// The salience grid reaches one semitone beyond E2 and E6, so a peak at the
/// edge is still a local maximum (exact integer arithmetic: 48 semitones ×
/// 10 bins + 1, plus padding on both sides).
const PAD_BINS: usize = 10;
const GRID_LO: f32 = MIDI_LO - PAD_BINS as f32 * BIN;
const N_BINS: usize = 48 * 10 + 1 + 2 * PAD_BINS;
const HARMONICS: usize = 8;
/// Viterbi cost per semitone of pitch jump between frames.
const JUMP_COST: f32 = 0.05;
const MAX_PEAKS: usize = 30;
const CANDIDATES: usize = 5;
/// Voicing: loudness relative to the song's 95th percentile salience, and
/// prominence over unrelated pitches (enter / stay).
const LOUD_MIN: f32 = 0.12;
const PROM_ON: f32 = 1.6;
const PROM_OFF: f32 = 1.25;
const MIN_RUN_FRAMES: usize = frames_for(40);
/// Note splitting.
const SPLIT_SEMITONES: f32 = 0.7;
const SPLIT_FRAMES: usize = frames_for(80);
const ONSET_Z: f32 = 3.0;
const MIN_NOTE_FRAMES: usize = frames_for(60);
const MIN_CONFIDENCE: f32 = 0.2;
/// A legato note keeps most of the strength of the note before it.
const FADE_RATIO: f32 = 0.75;
/// Octave-drop guard: upper peak vs the lower candidate's own fundamental.
const UPPER_OCTAVE_RATIO: f32 = 1.3;
/// … and only when the lower note's odd harmonics stay below this share of
/// the upper peak (Lotus Feet: 0.25; a bright string: 0.5 and more).
const ODD_MAX: f32 = 0.4;
/// Speech rejection.
const PHRASE_GAP_S: f64 = 0.25;
const SPEECH_CENTS: f32 = 8.0;
const GLIDE_SEMITONES: f32 = 0.8;
/// A note whose pitch line rises or falls faster than this (semitones / s)
/// is gliding.
const SLOPE_MIN: f32 = 4.0;
/// Scatter (mean cents around the phrase's own mean) that is talking alone.
const SCATTER_SPEECH: f32 = 18.0;
/// A solo's median note is at least E3.
const SOLO_MIN_MIDI: i32 = 52;
/// Solo gates: share of note time on the key's solo tones, and the largest
/// intonation scatter (cents) of the unbent notes.
const SOLO_KEY_SHARE: f64 = 0.8;
const SOLO_MAX_SCATTER: f32 = 12.0;

/// Detected lead/solo instrument class (pure acoustic timbre classification).
#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "lowercase")]
pub enum SoloInstrument {
    Guitar,
    Guitar1,
    Guitar2,
    Guitar3,
    Violin,
    Saxophone,
    Trumpet,
    Flute,
    Keys,
    Lead,
}

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct Note {
    pub start: f64,
    pub end: f64,
    pub midi: i32,
    pub cents: f64,
    pub velocity: f64,
    pub confidence: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instrument: Option<SoloInstrument>,
    /// Part of a phrase labelled speech (not sent; sections show it).
    #[serde(skip)]
    pub speech: bool,
    /// Pitch ramps inside the note (bend, scoop, glide): left out of the
    /// solo intonation check (not sent). A vibrato is not bent.
    #[serde(skip)]
    pub bent: bool,
    /// Where the note starts (the fretted note of a bend), for the solo key
    /// check (not sent).
    #[serde(skip)]
    pub base: i32,
}

/// The song's key for the solo gate: tonic pitch class and mode.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ScaleKey {
    pub root: usize,
    pub minor: bool,
}

impl ScaleKey {
    /// Pitch classes a solo in this key uses: the major / natural minor
    /// scale (the relative key has the same tones) plus the minor
    /// pentatonic with the blues b5 of the minor tonic (the key's own for a
    /// minor key, the relative minor's for a major key).
    pub fn tones(&self) -> [bool; 12] {
        let scale: &[usize] = if self.minor { &[0, 2, 3, 5, 7, 8, 10] } else { &[0, 2, 4, 5, 7, 9, 11] };
        let minor_tonic = if self.minor { self.root } else { (self.root + 9) % 12 };
        let mut t = [false; 12];
        for iv in scale {
            t[(self.root + iv) % 12] = true;
        }
        for iv in [0usize, 3, 5, 6, 7, 10] {
            t[(minor_tonic + iv) % 12] = true;
        }
        t
    }
}

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct Section {
    pub start: f64,
    pub end: f64,
    pub kind: &'static str,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instrument: Option<SoloInstrument>,
}

fn is_zero_u8(v: &u8) -> bool {
    *v == 0
}

pub const MELODY_CLASSIFIER_VERSION: u8 = 11;

/// User-selectable note capture density / sensitivity level.
#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
pub enum CaptureLevel {
    /// Conservative lead capture (cleaner, fewer dense runs).
    Standard,
    /// Balanced capture for multi-instrument mixes.
    High,
    /// Maximum note capture: catches fast runs and quieter notes in dense mixes.
    #[default]
    Max,
}

impl CaptureLevel {
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "standard" => Some(Self::Standard),
            "high" => Some(Self::High),
            "max" => Some(Self::Max),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, Serialize, PartialEq, Default)]
pub struct Melody {
    pub notes: Vec<Note>,
    pub sections: Vec<Section>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub instruments: Vec<SoloInstrument>,
    #[serde(default, skip_serializing_if = "is_zero_u8")]
    pub version: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture: Option<CaptureLevel>,
}

fn r3(x: f64) -> f64 {
    // NaN/Inf would be `null` in the JSON reply.
    if x.is_finite() { (x * 1000.0).round() / 1000.0 } else { 0.0 }
}

/// Per-frame data kept after the STFT.
struct Frame {
    /// (midi, salience) of the best candidates, best first.
    cands: Vec<(f32, f32)>,
    /// Best salience of a pitch not harmonically related to the best one.
    rival: f32,
    loud: f32,
    flux: f32,
}

/// Is `other` explained by `best` (same pitch, fifth, octaves, or — only
/// above `best` — the intervals of its harmonics 5…8: 27.9, 31, 33.7, 36,
/// and anything more than ~3 octaves up)?
/// A rich low note's upper harmonics are then no rivals.
fn related(other: f32, best: f32) -> bool {
    let d = (other - best).abs();
    if [0.0f32, 7.0, 12.0, 19.02, 24.0].iter().any(|k| (d - k).abs() < 0.7) {
        return true;
    }
    // Harmonics 9 and up lie less than a semitone apart: everything more
    // than ~3 octaves above is explained by the best pitch.
    other > best && (d > 37.5 || [27.86f32, 31.02, 33.69, 36.0].iter().any(|k| (d - k).abs() < 0.7))
}

/// cos²(π/2 · x) for x in 0…1, tabulated (the salience spread).
fn spread_table() -> [f32; 65] {
    let mut t = [0.0f32; 65];
    for (i, v) in t.iter_mut().enumerate() {
        *v = (std::f32::consts::FRAC_PI_2 * i as f32 / 64.0).cos().powi(2);
    }
    t
}

/// Harmonic-sum salience of one frame's peaks.
fn salience(peaks: &[Peak], tuning: f32, table: &[f32; 65], out: &mut [f32]) {
    salience_band(peaks, 0.0, MIDI_LO, tuning, table, out);
}

/// Harmonic-sum salience restricted to peaks `>= min_hz` and candidate pitches `>= min_midi`.
fn salience_band(peaks: &[Peak], min_hz: f32, min_midi: f32, tuning: f32, table: &[f32; 65], out: &mut [f32]) {
    out.iter_mut().for_each(|v| *v = 0.0);
    for p in peaks {
        if p.freq < min_hz {
            continue;
        }
        let w = p.amp.sqrt();
        let m1 = 69.0 + 12.0 * (p.freq / 440.0).log2() - tuning;
        for h in 1..=HARMONICS {
            // Harmonic weights 1, 0.8, 0.64, … (h2 lighter than h1, or the
            // octave below — which collects h2, h4, … — would win).
            let wh = 0.8f32.powi(h as i32 - 1);
            let m = m1 - 12.0 * (h as f32).log2();
            if (min_midi - 0.5..=MIDI_HI + 0.5).contains(&m) {
                let c = (m - GRID_LO) / BIN;
                let ci = c.round() as i32;
                for d in -5..=5 {
                    let b = ci + d;
                    if b < 0 || b as usize >= N_BINS {
                        continue;
                    }
                    let dist = ((b as f32 - c) * BIN).abs(); // semitones
                    if dist < 0.5 {
                        let g = table[(dist / 0.5 * 64.0) as usize];
                        out[b as usize] += w * wh * g;
                    }
                }
            }
        }
    }
}

/// Amplitude of the strongest spectral peak within ±40 cents of `midi`.
fn peak_amp(peaks: &[Peak], midi: f32, tuning: f32) -> f32 {
    peaks
        .iter()
        .filter(|p| (69.0 + 12.0 * (p.freq / 440.0).log2() - tuning - midi).abs() < 0.4)
        .map(|p| p.amp)
        .fold(0.0, f32::max)
}

/// Octave-drop guard for one frame: the lead sits an octave above `m`
/// when the upper peak is clearly stronger (≥ 1.3×) than `m`'s own
/// fundamental and `m` has hardly any odd harmonics — a low candidate collects the note above as its 2nd
/// harmonic (a bass doubling or a subharmonic). Below A2 a guitar's 2nd
/// harmonic is often its strongest partial, so the guard starts at A2.
fn upper_octave_frame(m: f32, peaks: &[Peak], tuning: f32) -> bool {
    if m < 45.0 {
        return false;
    }
    let up = peak_amp(peaks, m + 12.0, tuning);
    // A real note at m has odd harmonics (3rd, 5th) that a note an octave
    // higher cannot produce: a bright string (strong 2nd harmonic) keeps
    // its octave when they are there.
    let odd = peak_amp(peaks, m + 19.02, tuning).max(peak_amp(peaks, m + 27.86, tuning));
    up >= UPPER_OCTAVE_RATIO * peak_amp(peaks, m, tuning).max(1e-9) && odd < ODD_MAX * up
}

fn candidates(s: &[f32]) -> Vec<(f32, f32)> {
    let mut c: Vec<(f32, f32)> = (1..s.len() - 1)
        .filter(|&i| s[i] > 0.0 && s[i] >= s[i - 1] && s[i] > s[i + 1])
        .map(|i| {
            // Parabolic refinement of the bin.
            let (a, b, cc) = (s[i - 1], s[i], s[i + 1]);
            let den = a - 2.0 * b + cc;
            let d = if den.abs() > 1e-12 { (0.5 * (a - cc) / den).clamp(-0.5, 0.5) } else { 0.0 };
            (GRID_LO + (i as f32 + d) * BIN, b)
        })
        // Only pitches that round into E2…E6.
        .filter(|c| (MIDI_LO - 0.5..MIDI_HI + 0.5).contains(&c.0))
        .collect();
    c.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
    c
}

fn percentile(v: &mut [f32], q: f32) -> f32 {
    if v.is_empty() {
        return 0.0;
    }
    v.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    v[((v.len() - 1) as f32 * q) as usize]
}

fn median(v: &mut [f32]) -> f32 {
    percentile(v, 0.5)
}

/// Transcribe the lead line. `beats` (seconds) give the bar length for the
/// sections; without beats a bar is 2 s.
#[cfg(test)]
pub fn melody(x: &[f32], rate: u32, beats: &[f64], cancel: &AtomicBool) -> EResult<Melody> {
    melody_in_key(x, rate, beats, None, cancel)
}

/// [`melody`] with the song's key for the solo gate (else found from the
/// notes themselves).
#[cfg(test)]
pub fn melody_in_key(x: &[f32], rate: u32, beats: &[f64], key: Option<ScaleKey>, cancel: &AtomicBool) -> EResult<Melody> {
    melody_in_key_with_context(x, rate, beats, key, None, None, cancel)
}

/// [`melody_in_key`] with optional neural instrument tagger and original stereo PCM context.
#[cfg(test)]
pub fn melody_in_key_with_context(
    x: &[f32],
    rate: u32,
    beats: &[f64],
    key: Option<ScaleKey>,
    tag: Option<&super::tagger::TagTrack>,
    stereo_pcm: Option<(&[f32], usize, u32)>,
    cancel: &AtomicBool,
) -> EResult<Melody> {
    melody_in_key_with_capture(x, rate, beats, key, tag, stereo_pcm, CaptureLevel::Max, cancel)
}

/// [`melody_in_key_with_context`] with an explicit [`CaptureLevel`].
#[allow(clippy::too_many_arguments)]
#[cfg_attr(not(test), allow(dead_code))] // the engine uses the metered variants
pub fn melody_in_key_with_capture(
    x: &[f32],
    rate: u32,
    beats: &[f64],
    key: Option<ScaleKey>,
    tag: Option<&super::tagger::TagTrack>,
    stereo_pcm: Option<(&[f32], usize, u32)>,
    capture: CaptureLevel,
    cancel: &AtomicBool,
) -> EResult<Melody> {
    let t = transcribe_with_capture(x, rate, tag, stereo_pcm, capture, cancel)?;
    Ok(t.with_sections(beats, key))
}

/// Notes and talking parts, before the sections (which need the beats).
pub struct Transcription {
    notes: Vec<Note>,
    speech: Vec<(f64, f64)>,
    duration: f64,
    capture: CaptureLevel,
}

impl Transcription {
    pub fn with_sections(self, beats: &[f64], key: Option<ScaleKey>) -> Melody {
        self.with_sections_in_meter(beats, key, 4)
    }

    /// [`Transcription::with_sections`] with `beats_per_bar` beats per bar.
    pub fn with_sections_in_meter(self, beats: &[f64], key: Option<ScaleKey>, beats_per_bar: usize) -> Melody {
        let key = key.or_else(|| key_from_notes(&self.notes));
        let mut sections = sections(&self.notes, &self.speech, beats, self.duration, key, beats_per_bar);
        // Assign dominant instrument to each solo section and summarize present instruments.
        for s in &mut sections {
            if s.kind == "solo" {
                s.instrument = dominant_instrument(&self.notes, s.start, s.end);
            }
        }
        let instruments = present_instruments(&self.notes);
        Melody {
            notes: self.notes,
            sections,
            instruments,
            version: MELODY_CLASSIFIER_VERSION,
            capture: Some(self.capture),
        }
    }
}

/// Key from the (non-speech) notes' duration-weighted pitch classes.
fn key_from_notes(notes: &[Note]) -> Option<ScaleKey> {
    let mut h = [0.0f32; 12];
    for n in notes.iter().filter(|n| !n.speech) {
        h[n.midi.rem_euclid(12) as usize] += (n.end - n.start) as f32;
    }
    super::chords::find_key(&h).map(|k| ScaleKey { root: k.root, minor: k.minor })
}

/// The heavy part of [`melody`]; independent of the beats, so it can run
/// in parallel with the chord analysis.
#[cfg(test)]
pub fn transcribe(x: &[f32], rate: u32, cancel: &AtomicBool) -> EResult<Transcription> {
    transcribe_with_context(x, rate, None, None, cancel)
}

/// [`transcribe`] guided by an optional neural [`super::tagger::TagTrack`] and original stereo PCM
/// (used for L/R pan azimuth in dual-guitar separation).
#[cfg(test)]
pub fn transcribe_with_context(
    x: &[f32],
    rate: u32,
    tag: Option<&super::tagger::TagTrack>,
    stereo_pcm: Option<(&[f32], usize, u32)>,
    cancel: &AtomicBool,
) -> EResult<Transcription> {
    transcribe_with_capture(x, rate, tag, stereo_pcm, CaptureLevel::Max, cancel)
}

/// [`transcribe_with_context`] with an explicit [`CaptureLevel`].
#[cfg_attr(not(test), allow(dead_code))] // the engine uses the metered variants
pub fn transcribe_with_capture(
    x: &[f32],
    rate: u32,
    tag: Option<&super::tagger::TagTrack>,
    stereo_pcm: Option<(&[f32], usize, u32)>,
    capture: CaptureLevel,
    cancel: &AtomicBool,
) -> EResult<Transcription> {
    transcribe_metered(x, rate, tag, stereo_pcm, capture, cancel, &super::Meter::default())
}

/// [`transcribe_with_capture`] that reports its progress (0…1) in `meter`,
/// for the progress events of the thread that waits for it. A `cancel` at
/// any point, also during the recovery passes, ends in `Cancelled`.
pub fn transcribe_metered(
    x: &[f32],
    rate: u32,
    tag: Option<&super::tagger::TagTrack>,
    stereo_pcm: Option<(&[f32], usize, u32)>,
    capture: CaptureLevel,
    cancel: &AtomicBool,
    meter: &super::Meter,
) -> EResult<Transcription> {
    let duration = x.len() as f64 / rate as f64;
    let r = rate as f32;
    let kmax = ((5000.0 * N as f32 / r) as usize).min(N / 2);
    // Pass 1: peaks, loudness and flux per frame.
    let mut all_peaks: Vec<Vec<Peak>> = Vec::new();
    let mut louds: Vec<f32> = Vec::new();
    let mut fluxes: Vec<f32> = Vec::new();
    let mut prev: Vec<f32> = Vec::new();
    let frames_1 = super::spectrum::stft_frames(x.len(), N, HOP);
    stft_for_each(x, N, HOP, cancel, |t, mag| {
        if t % 64 == 0 {
            meter.set(super::P_MEL_PEAKS * t as f64 / frames_1 as f64);
        }
        let mut peaks = pick_peaks(mag, r, N, 70.0, 5000.0);
        peaks.sort_by(|a, b| b.amp.partial_cmp(&a.amp).unwrap_or(std::cmp::Ordering::Equal));
        peaks.truncate(MAX_PEAKS);
        louds.push(peaks.iter().map(|p| p.amp * p.amp).sum::<f32>().sqrt());
        all_peaks.push(peaks);
        let cur: Vec<f32> = mag[..kmax].iter().map(|m| (1.0 + 100.0 * m).ln()).collect();
        let f: f32 = if prev.is_empty() { 0.0 } else { cur.iter().zip(&prev).map(|(c, p)| (c - p).max(0.0)).sum() };
        // A non-finite frame must not poison the onset statistics.
        let f = if f.is_finite() { f } else { 0.0 };
        fluxes.push(f);
        prev = cur;
    })?;
    let tuning = estimate_tuning(&all_peaks);

    // Pass 2: salience candidates, frames in parallel chunks.
    let table = spread_table();
    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).clamp(1, 8);
    let chunk = all_peaks.len().div_ceil(threads).max(1);
    let salience_done = std::sync::atomic::AtomicUsize::new(0);
    let n_all = all_peaks.len().max(1);
    let parts: Vec<Vec<Frame>> = std::thread::scope(|sc| {
        let hs: Vec<_> = all_peaks
            .chunks(chunk)
            .enumerate()
            .map(|(ci, ps)| {
                let (table, louds, fluxes, salience_done) = (&table, &louds, &fluxes, &salience_done);
                sc.spawn(move || {
                    let mut sal = vec![0.0f32; N_BINS];
                    let mut out = Vec::with_capacity(ps.len());
                    for (j, peaks) in ps.iter().enumerate() {
                        let i = ci * chunk + j;
                        if j % 256 == 0 {
                            if cancel.load(Ordering::Relaxed) {
                                break;
                            }
                            if j > 0 {
                                let done = salience_done.fetch_add(256, Ordering::Relaxed) + 256;
                                let f = (done as f64 / n_all as f64).min(1.0);
                                meter.set(super::P_MEL_PEAKS + (super::P_MEL_SALIENCE - super::P_MEL_PEAKS) * f);
                            }
                        }
                        salience(peaks, tuning, table, &mut sal);
                        let mut c = candidates(&sal);
                        let rival = c
                            .first()
                            .map(|best| c.iter().skip(1).filter(|o| !related(o.0, best.0)).map(|o| o.1).fold(0.0, f32::max))
                            .unwrap_or(0.0);
                        c.truncate(CANDIDATES);
                        out.push(Frame { cands: c, rival, loud: louds[i], flux: fluxes[i] });
                    }
                    out
                })
            })
            .collect();
        hs.into_iter().map(|h| h.join().unwrap_or_default()).collect()
    });
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    meter.set(super::P_MEL_SALIENCE);
    let frames: Vec<Frame> = parts.into_iter().flatten().collect();
    if frames.len() != all_peaks.len() {
        return err(ErrorCode::Internal, "melody frames lost");
    }
    let n = frames.len();
    let time = |t: usize| (t * HOP + N / 2) as f64 / rate as f64;

    let mut best: Vec<f32> = frames.iter().filter_map(|f| f.cands.first().map(|c| c.1)).collect();
    let s_ref = percentile(&mut best, 0.95).max(1e-9);
    let mut ls: Vec<f32> = frames.iter().map(|f| f.loud).collect();
    let loud_ref = percentile(&mut ls, 0.95).max(1e-9);
    // Flux z-scores for onsets.
    let fm = frames.iter().map(|f| f.flux).sum::<f32>() / n.max(1) as f32;
    let fsd = (frames.iter().map(|f| (f.flux - fm).powi(2)).sum::<f32>() / n.max(1) as f32).sqrt().max(1e-9);

    // Ensemble/band mixes (drums/percussion/bass playing under the lead) constantly produce
    // competing harmonic salience peaks and raise global onset-flux variance; scale voicing
    // prominence, fast-run split window, and onset/fade gates by the chosen `CaptureLevel`
    // (`Standard` = conservative, `High` = balanced, `Max` = full density) while keeping
    // solo-guitar chord-rejection and vibrato stability untouched when no rhythm section is present.
    let band_mix = tag.is_some_and(|t| t.allows_drums() || t.allows_bass());
    let (prom_on, prom_off, split_frames, min_note_frames, onset_z, fade_ratio, min_conf) = match (capture, band_mix) {
        (CaptureLevel::Standard, true) => (
            PROM_ON,
            PROM_OFF,
            SPLIT_FRAMES,
            MIN_NOTE_FRAMES,
            ONSET_Z,
            FADE_RATIO,
            MIN_CONFIDENCE,
        ),
        (CaptureLevel::Standard, false) => (
            1.75,
            1.35,
            SPLIT_FRAMES,
            MIN_NOTE_FRAMES,
            ONSET_Z,
            FADE_RATIO,
            0.28,
        ),
        (CaptureLevel::High, true) => (
            1.32,
            1.12,
            frames_for(60),
            frames_for(50),
            2.2,
            0.55,
            0.12,
        ),
        (CaptureLevel::Max, true) => (
            1.16,
            1.04,
            frames_for(40),
            frames_for(40),
            1.8,
            0.40,
            0.06,
        ),
        (CaptureLevel::High | CaptureLevel::Max, false) => (
            PROM_ON,
            PROM_OFF,
            SPLIT_FRAMES,
            MIN_NOTE_FRAMES,
            ONSET_Z,
            FADE_RATIO,
            MIN_CONFIDENCE,
        ),
    };

    // Voicing with hysteresis.
    let prom = |f: &Frame| -> f32 {
        let Some(b) = f.cands.first() else { return 0.0 };
        if b.1 < LOUD_MIN * s_ref {
            return 0.0;
        }
        b.1 / f.rival.max(0.05 * s_ref)
    };
    let mut voiced = vec![false; n];
    let mut on = false;
    for (t, f) in frames.iter().enumerate() {
        let p = prom(f);
        on = if on { p >= prom_off } else { p >= prom_on };
        voiced[t] = on;
    }
    // Runs of voiced frames.
    let mut runs: Vec<(usize, usize)> = Vec::new();
    let mut t = 0;
    while t < n {
        if voiced[t] {
            let s = t;
            while t < n && voiced[t] {
                t += 1;
            }
            if t - s >= MIN_RUN_FRAMES {
                runs.push((s, t));
            }
        } else {
            t += 1;
        }
    }

    // Viterbi per run over the candidates → pitch track.
    let mut pitch = vec![f32::NAN; n];
    let mut psal = vec![0.0f32; n];
    for &(a, b) in &runs {
        let mut cost: Vec<f32> = frames[a].cands.iter().map(|c| -(c.1 / frames[a].cands[0].1).ln()).collect();
        let mut back: Vec<Vec<usize>> = vec![Vec::new(); b - a];
        for t in a + 1..b {
            let cur = &frames[t].cands;
            let prevc = &frames[t - 1].cands;
            let top = cur[0].1;
            let mut next = vec![0.0f32; cur.len()];
            back[t - a] = vec![0; cur.len()];
            for (j, c) in cur.iter().enumerate() {
                let em = -(c.1 / top).ln();
                let (k, v) = prevc
                    .iter()
                    .enumerate()
                    .map(|(k, p)| (k, cost[k] + JUMP_COST * (c.0 - p.0).abs().min(24.0)))
                    .fold((0, f32::INFINITY), |acc, x| if x.1 < acc.1 { x } else { acc });
                next[j] = v + em;
                back[t - a][j] = k;
            }
            cost = next;
        }
        let mut j = cost.iter().enumerate().fold((0, f32::INFINITY), |acc, (i, v)| if *v < acc.1 { (i, *v) } else { acc }).0;
        for t in (a..b).rev() {
            pitch[t] = frames[t].cands[j].0;
            psal[t] = frames[t].cands[j].1;
            if t > a {
                j = back[t - a][j];
            }
        }
    }

    // Notes.
    struct Raw {
        a: usize,
        b: usize,
        /// Started by an onset (or the run start), not only by a pitch move.
        attacked: bool,
    }
    let mut raws: Vec<Raw> = Vec::new();
    for &(a, b) in &runs {
        let mut s = a;
        let mut attacked = true;
        let mut t = a + 1;
        while t < b {
            let len = t - s;
            // Reference: the note's median over the last 400 ms (more than two
            // vibrato cycles, so a vibrato does not look like a pitch move).
            let lo = s.max(t.saturating_sub(frames_for(400)));
            let mut win: Vec<f32> = pitch[lo..t].to_vec();
            let refp = median(&mut win);
            let moved = (t..(t + split_frames).min(b)).all(|k| (pitch[k] - refp).abs() >= SPLIT_SEMITONES)
                && t + split_frames <= b;
            let z = (frames[t].flux - fm) / fsd;
            let onset = z > onset_z
                && frames[t].flux >= frames[t - 1].flux
                && frames[t].flux >= frames.get(t + 1).map(|f| f.flux).unwrap_or(0.0)
                && len >= min_note_frames;
            if moved || onset {
                raws.push(Raw { a: s, b: t, attacked });
                s = t;
                attacked = onset;
            }
            t += 1;
        }
        raws.push(Raw { a: s, b, attacked });
    }
    struct Cand {
        note: Note,
        feat: NoteFeat,
        timbre: NoteTimbre,
        a: usize,
        b: usize,
    }
    let mut cands: Vec<Cand> = Vec::new();
    let mut prev_loud = 0.0f32;
    let mut prev_end = 0usize;
    for rw in raws {
        // Strength of the note's own pitch (salience), not of the whole mix.
        let peak = (rw.a..rw.b).map(|t| psal[t]).fold(0.0f32, f32::max);
        // A pitch change without a new attack, clearly weaker than the note
        // before it: the note faded and the accompaniment shows through.
        let faded = !rw.attacked && rw.a == prev_end && peak < fade_ratio * prev_loud;
        if !faded {
            prev_loud = peak;
        }
        prev_end = rw.b;
        if faded || rw.b - rw.a < min_note_frames {
            continue;
        }
        let mut ps: Vec<f32> = pitch[rw.a..rw.b].to_vec();
        // The pitch of a note is its median; but when its first half sits
        // elsewhere (the tail already blends with an accompaniment note an
        // octave away), the start counts — the attack is the loudest part.
        let half = (ps.len() / 2).max(min_note_frames.min(ps.len()));
        let med_head = median(&mut ps[..half].to_vec());
        let med_all = median(&mut ps.clone());
        let mut med = if (med_all - med_head).abs() > 6.0 { med_head } else { med_all };
        // A moving note with a small range (vibrato, half-step bend): the
        // centre of its range is its pitch — a median over part of a
        // vibrato cycle can land a semitone off.
        let (plo, phi) = pitch[rw.a..rw.b].iter().fold((f32::INFINITY, f32::NEG_INFINITY), |a, v| (a.0.min(*v), a.1.max(*v)));
        if (0.3..=1.2).contains(&(phi - plo)) && (med - (plo + phi) / 2.0).abs() < 1.0 {
            med = (plo + phi) / 2.0;
        }
        let q = ((rw.b - rw.a) / 5).max(1);
        let head = median(&mut ps[..q].to_vec());
        let tail = median(&mut ps[ps.len() - q..].to_vec());
        ps.clear();
        let midi = med.round();
        let conf = (rw.a..rw.b).map(|t| ((prom(&frames[t]) - 1.0) / 1.5).clamp(0.0, 1.0)).sum::<f32>()
            / (rw.b - rw.a) as f32;
        if conf < min_conf {
            continue;
        }
        let vel = (rw.a..rw.b).map(|t| frames[t].loud).fold(0.0f32, f32::max) / loud_ref;
        let swell = {
            let len = rw.b - rw.a;
            let pk = (rw.a..rw.b)
                .max_by(|x, y| psal[*x].partial_cmp(&psal[*y]).unwrap_or(std::cmp::Ordering::Equal))
                .unwrap_or(rw.a);
            (pk - rw.a) as f32 > 0.3 * len as f32 && psal[rw.a] < 0.5 * psal[pk]
        };
        let bent = {
            let q = &pitch[rw.a..rw.b];
            let range = phi - plo;
            let ramp = (q[q.len() - 1] - q[0]).abs() >= 0.6 * range;
            range >= 0.3 && ramp
        };
        let grid = note_grid(&pitch[rw.a..rw.b]);
        let timbre = extract_timbre(
            rw.a,
            rw.b,
            med,
            tuning,
            rw.attacked,
            swell,
            bent,
            grid,
            &pitch,
            &psal,
            &all_peaks,
        );
        cands.push(Cand {
            feat: NoteFeat {
                cents: (med - midi) * 100.0,
                // Only over ≥ 2 vibrato cycles (≥ 360 ms): within one cycle the
                // start and end of a vibrato differ like a glide.
                glide: rw.b - rw.a >= frames_for(360) && (tail - head).abs() >= GLIDE_SEMITONES,
                frames: rw.b - rw.a,
                midi: med,
                drift: note_drift(&pitch[rw.a..rw.b]),
                slope: note_slope(&pitch[rw.a..rw.b]),
                grid,
                swell,
            },
            timbre,
            a: rw.a,
            b: rw.b,
            note: Note {
                start: r3(time(rw.a)),
                end: r3(time(rw.b)),
                midi: midi as i32,
                cents: ((med - midi) * 100.0).round() as f64,
                velocity: r3(vel.clamp(0.0, 1.0) as f64),
                confidence: r3(conf as f64),
                instrument: None,
                speech: false,
                base: pitch[rw.a].round() as i32,
                bent,
            },
        });
    }

    // Speech rejection per phrase.
    struct Phrase {
        a: usize,
        b: usize,
        start: f64,
        end: f64,
        speech: bool,
    }
    let mut phrases: Vec<Phrase> = Vec::new();
    let mut i = 0;
    while i < cands.len() {
        let mut j = i + 1;
        while j < cands.len() && cands[j].note.start - cands[j - 1].note.end < PHRASE_GAP_S {
            j += 1;
        }
        let ph = &cands[i..j];
        let speech = is_speech(&ph.iter().map(|c| c.feat).collect::<Vec<_>>());
        phrases.push(Phrase { a: i, b: j, start: ph[0].note.start, end: ph[ph.len() - 1].note.end, speech });
        i = j;
    }
    // A phrase is labelled talking only on its own cues. The label never
    // removes notes; a solo needs positive proof of music (see sections).
    let ctx: Vec<bool> = phrases.iter().map(|p| p.speech).collect();
    let mut notes: Vec<Note> = Vec::new();
    let mut timbres: Vec<NoteTimbre> = Vec::new();
    let mut speech: Vec<(f64, f64)> = Vec::new();
    for (p, is_talk) in phrases.iter().zip(ctx) {
        if is_talk {
            // Speech only labels: its notes stay (a false label must never
            // remove music), just marked.
            speech.push((p.start, p.end));
            for c in &cands[p.a..p.b] {
                notes.push(Note { speech: true, ..c.note.clone() });
                timbres.push(c.timbre);
            }
            continue;
        }
        // Octave drops (after the speech test, which needs the real
        // register): a note whose frames mostly show the octave above as
        // the stronger peak is moved up.
        for c in &cands[p.a..p.b] {
            let mut n = c.note.clone();
            let mut tb = c.timbre;
            let up = (c.a..c.b).filter(|&t| upper_octave_frame(pitch[t], &all_peaks[t], tuning)).count();
            // Only notes long enough to outlast a bright attack (where
            // the 2nd partial may briefly lead); short ones are left to
            // the neighbour rule.
            if c.b - c.a >= frames_for(150) && up as f32 >= 0.6 * (c.b - c.a) as f32 && n.midi + 12 <= MIDI_HI as i32 {
                n.midi += 12;
                n.base += 12;
                tb.midi += 12.0;
            }
            notes.push(n);
            timbres.push(tb);
        }
    }
    octave_continuity(&mut notes);
    // Keep timbre pitch aligned after octave_continuity.
    for (n, tb) in notes.iter().zip(timbres.iter_mut()) {
        tb.midi = n.midi as f32;
    }
    let stereo_pans = compute_note_stereo_pans(&notes, stereo_pcm);
    classify_solo_instruments_with_context(&mut notes, &timbres, tag, &stereo_pans);
    // The four recovery passes return early on a cancel; it is turned into
    // `Cancelled` below (agy M6), never into a partial result.
    let pass = |k: f64| meter.set(super::P_MEL_NOTES + (1.0 - super::P_MEL_NOTES) * k / 4.0);
    pass(0.0);
    recover_treble_voice(
        &mut notes,
        &all_peaks,
        &louds,
        &fluxes,
        tuning,
        &table,
        rate,
        loud_ref,
        fm,
        fsd,
        tag,
        cancel,
    );
    pass(1.0);
    recover_keys_accompaniment(
        &mut notes,
        &all_peaks,
        &louds,
        &fluxes,
        tuning,
        &table,
        rate,
        loud_ref,
        fm,
        fsd,
        cancel,
    );
    pass(2.0);
    recover_second_guitar(
        &mut notes,
        &all_peaks,
        &louds,
        &fluxes,
        tuning,
        &table,
        rate,
        loud_ref,
        fm,
        fsd,
        capture,
        cancel,
    );
    pass(3.0);
    recover_third_guitar(
        &mut notes,
        &all_peaks,
        &louds,
        &fluxes,
        tuning,
        &table,
        rate,
        loud_ref,
        fm,
        fsd,
        capture,
        cancel,
    );
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    meter.set(1.0);

    Ok(Transcription { notes, speech, duration, capture })
}

/// Pitch smoothed over one vibrato period (~180 ms), inside one note only
/// (smoothing across note changes would turn a fast legato run into a
/// gliding, off-grid line).
fn smooth_note(p: &[f32]) -> Vec<f32> {
    let half = frames_for(90);
    (0..p.len())
        .map(|t| {
            let lo = t.saturating_sub(half);
            let hi = (t + half + 1).min(p.len());
            p[lo..hi].iter().sum::<f32>() / (hi - lo) as f32
        })
        .collect()
}

/// Median change of the note's smoothed pitch over ±60 ms (0 for notes too
/// short to measure): speech keeps gliding, a held note — also with
/// vibrato — stays put.
fn note_drift(p: &[f32]) -> f32 {
    // Only over ≥ 2 vibrato cycles (≥ 360 ms), like the glide test.
    if p.len() < frames_for(360) {
        return 0.0;
    }
    let k = frames_for(60);
    let s = smooth_note(p);
    let mut d: Vec<f32> = (k..s.len().saturating_sub(k)).map(|t| (s[t + k] - s[t - k]).abs()).collect();
    if d.is_empty() { 0.0 } else { median(&mut d) }
}

/// |Slope| (semitones / s) of a least-squares line through a note's raw
/// pitch, for notes ≥ 300 ms that really follow a line (R² ≥ 0.6): a
/// speaking voice glides, a played note is flat, a vibrato is no line.
fn note_slope(p: &[f32]) -> f32 {
    if p.len() < frames_for(300) {
        return 0.0;
    }
    let n = p.len() as f32;
    let mx = (n - 1.0) / 2.0;
    let my = p.iter().sum::<f32>() / n;
    let (mut sxy, mut sxx) = (0.0f32, 0.0f32);
    for (i, v) in p.iter().enumerate() {
        let dx = i as f32 - mx;
        sxy += dx * (v - my);
        sxx += dx * dx;
    }
    // Only a straight glide counts (R² ≥ 0.6): a vibrato is no line.
    let syy: f32 = p.iter().map(|v| (v - my) * (v - my)).sum();
    if syy <= 1e-9 || sxy * sxy / (sxx * syy) < 0.6 {
        return 0.0;
    }
    (sxy / sxx / FRAME_S).abs()
}

/// Share of the note's smoothed pitch within ±30 cents of a semitone: a
/// played or sung note sits on the grid, a speaking voice slides through it.
fn note_grid(p: &[f32]) -> f32 {
    let half = frames_for(90);
    let s = smooth_note(p);
    // Only where the full smoothing window fits (edges average less).
    let inner: &[f32] = if s.len() > 2 * half { &s[half..s.len() - half] } else { &s };
    inner.iter().filter(|v| (*v - v.round()).abs() < 0.3).count() as f32 / inner.len().max(1) as f32
}

/// A single note one or two octaves away from both neighbours (each ≤ 0.6 s
/// away; ≥ 10 semitones from each, within 4 of each after ±12 / ±24)
/// belongs to their register — a classic octave error inside one line.
/// Not when its register comes back two notes away (an octave riff).
pub fn octave_continuity(ph: &mut [Note]) {
    // Decide on the original pitches (no left-to-right cascade).
    let orig: Vec<i32> = ph.iter().map(|n| n.midi).collect();
    for i in 1..ph.len().saturating_sub(1) {
        // Neighbours must be close in time (one line, up to 0.6 s apart).
        if ph[i].start - ph[i - 1].end > 0.6 || ph[i + 1].start - ph[i].end > 0.6 {
            continue;
        }
        let (a, b) = (orig[i - 1], orig[i + 1]);
        let m = orig[i];
        // Its register again two notes away (within 4 semitones): an octave
        // riff, also a moving one, not an error.
        let near = |o: Option<&i32>| o.is_some_and(|x| (x - m).abs() <= 4);
        if (i >= 2 && near(orig.get(i - 2))) || near(orig.get(i + 2)) {
            continue;
        }
        if (m - a).abs() < 10 || (m - b).abs() < 10 {
            continue;
        }
        for shift in [12, -12, 24, -24] {
            let n = m + shift;
            if (n - a).abs() <= 4 && (n - b).abs() <= 4 && (MIDI_LO as i32..=MIDI_HI as i32).contains(&n) {
                ph[i].midi = n;
                ph[i].base += shift;
                break;
            }
        }
    }
}

/// What the speech test looks at, per note.
#[derive(Clone, Copy, Debug)]
pub struct NoteFeat {
    /// Offset of the note's median pitch from the tuning grid.
    pub cents: f32,
    /// Pitch at the end differs from the start by ≥ 0.8 semitone (notes
    /// ≥ 360 ms only).
    pub glide: bool,
    pub frames: usize,
    /// Median pitch (MIDI, fractional).
    pub midi: f32,
    /// Median change of the note's smoothed (≈180 ms) pitch over ±60 ms
    /// (semitones).
    pub drift: f32,
    /// Starts below half its peak and peaks after the first 30 % (a
    /// syllable swells; a pluck or a held note starts near its peak).
    pub swell: bool,
    /// Share of the note's smoothed pitch on the semitone grid (±30 cents).
    pub grid: f32,
    /// |Slope| of a straight line through the note's raw pitch (semitones
    /// per second; 0 for notes under 300 ms or not following a line).
    pub slope: f32,
}

/// A phrase is talking only when it clearly is (a missed solo is worse
/// than a few stray notes while someone talks):
/// - 3+ notes scattered all over the grid (> 18 cents around their own
///   mean offset); or
/// - ≥ 3 of 7 cues including a moving pitch: notes scattered > 8 cents
///   (1–2 notes: |cents| > 25), short notes (median < 200 ms), low register
///   (median below G3), moving pitch (drift of the smoothed pitch, or ≥ 2
///   long notes on a sloping line — only over ≥ 2 vibrato cycles), glides
///   (≥ 30 %, notes ≥ 360 ms), swelling notes (≥ 50 %), smoothed pitch
///   < 75 % on the grid. Two cues must be about the pitch; 1–2-note
///   phrases need 2 cues.
pub fn is_speech(v: &[NoteFeat]) -> bool {
    if v.is_empty() {
        return false;
    }
    let n = v.len() as f32;
    // Off the grid: in a phrase of 3+ notes, the notes scatter around their
    // own mean offset (a tuning error or a bias moves them all together);
    // one or two notes must be far off the grid.
    let mut scatter = 0.0f32;
    let off = if v.len() >= 3 {
        let (s, c) = v.iter().fold((0.0f32, 0.0f32), |acc, x| {
            let a = x.cents / 100.0 * std::f32::consts::TAU;
            (acc.0 + a.sin(), acc.1 + a.cos())
        });
        let mean = s.atan2(c) / std::f32::consts::TAU * 100.0;
        let spread = v
            .iter()
            .map(|x| {
                let d = (x.cents - mean).rem_euclid(100.0);
                d.min(100.0 - d)
            })
            .sum::<f32>()
            / n;
        scatter = spread;
        spread > SPEECH_CENTS
    } else {
        v.iter().map(|x| x.cents.abs()).sum::<f32>() / n > 25.0
    };
    let mut lens: Vec<f32> = v.iter().map(|x| x.frames as f32).collect();
    let short = median(&mut lens) < frames_for(200) as f32;
    let mut ms: Vec<f32> = v.iter().map(|x| x.midi).collect();
    let low = median(&mut ms) < 55.0;
    let mut dr: Vec<f32> = v.iter().map(|x| x.drift).collect();
    let unsteady = median(&mut dr) > 0.6;
    let glides = v.iter().filter(|x| x.glide).count() as f32 / n >= 0.3;
    let swells = v.iter().filter(|x| x.swell).count() as f32 / n >= 0.5;
    let wobbly = v.iter().map(|x| x.grid).sum::<f32>() / n < 0.75;
    // One or two isolated "notes" carry little evidence: two cues suffice.
    let need = if v.len() <= 2 { 2 } else { 3 };
    // Register, length, envelope and even a loose intonation also fit a
    // (soul) singer: at least two cues must come from the pitch behaviour.
    // Sloping notes (long, on a line) must be at least two and ≥ 30 % of
    // the phrase (a merged step now and then looks like a ramp).
    let sloping = v.iter().filter(|x| x.slope > SLOPE_MIN).count();
    let sloped = sloping >= 2 && sloping as f32 / n >= 0.3;
    let pitch_cues = [off, unsteady || sloped, glides, wobbly].iter().filter(|b| **b).count();
    // Tiny phrases: one pitch cue is enough.
    let need_pitch = if v.len() <= 2 { 1 } else { 2 };
    // … and one of them must be a moving pitch (drift or glides): loose
    // intonation alone (off-grid, wobbly) also fits a soul singer.
    let moving = unsteady || glides || sloped;
    let count = [off, short, low, unsteady || sloped, glides, swells, wobbly].iter().filter(|b| **b).count();
    // Clearly talking on its own: 3+ notes whose pitches scatter all over
    // the semitone grid (random syllable pitches average ~25 cents off
    // their mean; played or sung notes stay within ~10).
    // (paired with a non-guitar cue — swelling notes, or short, low notes
    // whose smoothed pitch is off the grid — so bends and expressive vibrato
    // on a guitar do not count; higher talking is kept out of solos by the
    // key/intonation gate anyway)
    (v.len() >= 3 && scatter > SCATTER_SPEECH && (swells || (wobbly && short && low))) || (moving && pitch_cues >= need_pitch && count >= need)
}

/// Positive proof of music for a solo: ≥ 80 % of the note time on the
/// key's solo tones, at least half of the notes held (talking glides; a
/// line with wide vibrato on every note does not qualify) and steady
/// intonation of those held notes.
fn solo_gate(run: &[Note], tones: Option<&[bool; 12]>) -> bool {
    let held = run.iter().filter(|n| !n.bent).count();
    key_share(run, tones) >= SOLO_KEY_SHARE && held as f32 >= 0.5 * run.len() as f32 && steady(run)
}

/// Share of the run's note time on the key's solo tones (talking scatters
/// over all 12 pitch classes). Without a key: 0 (no solo).
fn key_share(run: &[Note], tones: Option<&[bool; 12]>) -> f64 {
    let Some(t) = tones else { return 0.0 };
    let total: f64 = run.iter().map(|n| n.end - n.start).sum();
    // A bent note counts by where it starts (the fretted note); blues bends
    // often end between scale tones.
    let pc = |n: &Note| if n.bent { n.base } else { n.midi }.rem_euclid(12) as usize;
    let on: f64 = run.iter().filter(|n| t[pc(n)]).map(|n| n.end - n.start).sum();
    if total > 0.0 { on / total } else { 0.0 }
}

/// Steady intonation — the unbent notes sit close to the
/// run's own tuning offset (mean circular deviation ≤ 12 cents; talking
/// scatters ~20–25). Bent notes (bends, scoops, vibrato) are left out;
/// fewer than three unbent notes fail.
fn steady(run: &[Note]) -> bool {
    let c: Vec<f32> = run.iter().filter(|n| !n.bent).map(|n| n.cents as f32).collect();
    if c.len() < 3 {
        return false;
    }
    let (s, co) = c.iter().fold((0.0f32, 0.0f32), |acc, x| {
        let a = x / 100.0 * std::f32::consts::TAU;
        (acc.0 + a.sin(), acc.1 + a.cos())
    });
    let mean = s.atan2(co) / std::f32::consts::TAU * 100.0;
    let dev = c.iter().map(|x| {
        let d = (x - mean).rem_euclid(100.0);
        d.min(100.0 - d)
    }).sum::<f32>() / c.len() as f32;
    dev <= SOLO_MAX_SCATTER
}

/// Contiguous sections over 0…duration.
fn sections(
    notes: &[Note],
    speech: &[(f64, f64)],
    beats: &[f64],
    duration: f64,
    key: Option<ScaleKey>,
    beats_per_bar: usize,
) -> Vec<Section> {
    // Solo candidates are the notes outside speech phrases; the speech
    // notes stay in the output but never form or bridge a solo.
    let music: Vec<Note> = notes.iter().filter(|n| !n.speech).cloned().collect();
    let notes = &music[..];
    let tones = key.map(|k| k.tones());
    let beat = if beats.len() >= 2 {
        let mut d: Vec<f32> = beats.windows(2).map(|w| (w[1] - w[0]) as f32).collect();
        median(&mut d) as f64
    } else {
        0.5
    };
    let bar = beats_per_bar.max(1) as f64 * beat;
    let gap = beat.max(0.5);
    let mut spans: Vec<(f64, f64, &'static str)> = Vec::new();
    // Is there talking between two times?
    let talk_between = |a: f64, b: f64| speech.iter().any(|&(s, e)| s < b && e > a);
    let mut i = 0;
    while i < notes.len() {
        let mut j = i + 1;
        let mut run_end = notes[i].end;
        while j < notes.len()
            && notes[j].start - run_end < gap
            && !talk_between(run_end, notes[j].start)
        {
            run_end = run_end.max(notes[j].end);
            j += 1;
        }
        let (s, e) = (notes[i].start, run_end);
        // A lead line lives above the bass: runs whose median note is below
        // E3 are bass lines / ringing chord roots (an open chord's tones are
        // mostly harmonics of its root), not a solo.
        let mut ms: Vec<i32> = notes[i..j].iter().map(|n| n.midi).collect();
        ms.sort_unstable();
        let lead = ms[ms.len() / 2] >= SOLO_MIN_MIDI;
        let run = &notes[i..j];
        if e - s >= 2.0 * bar && j - i >= 6 && lead && solo_gate(run, tones.as_ref()) {
            spans.push((s, e, "solo"));
        }
        i = j;
    }
    // Talking: merge close speech phrases, but never across a note that is
    // not speech.
    let note_between = |a: f64, b: f64| notes.iter().any(|n| n.start < b && n.end > a);
    let mut sp: Vec<(f64, f64)> = Vec::new();
    for &(s, e) in speech {
        match sp.last_mut() {
            Some(last) if s - last.1 < 1.0 && !note_between(last.1, s) => last.1 = e,
            _ => sp.push((s, e)),
        }
    }
    spans.extend(sp.into_iter().filter(|(s, e)| e - s >= 1.0).map(|(s, e)| (s, e, "speech")));
    spans.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap());
    let mut out: Vec<Section> = Vec::new();
    let mut t = 0.0;
    for (s, e, k) in spans {
        // Gaps under 50 ms are not worth a section of their own.
        let s = if s - t < 0.05 { t } else { s };
        if e <= s {
            continue;
        }
        if s > t {
            out.push(Section { start: r3(t), end: r3(s), kind: "rhythm", instrument: None });
        }
        out.push(Section { start: r3(s), end: r3(e), kind: k, instrument: None });
        t = e;
    }
    if duration > t + 0.05 || out.is_empty() {
        out.push(Section { start: r3(t), end: r3(duration.max(t)), kind: "rhythm", instrument: None });
    } else if let Some(last) = out.last_mut() {
        last.end = r3(duration);
    }
    // Merge equal neighbours.
    let mut merged: Vec<Section> = Vec::new();
    for s in out {
        match merged.last_mut() {
            Some(l) if l.kind == s.kind => l.end = s.end,
            _ => merged.push(s),
        }
    }
    merged
}

/// Per-note acoustic timbre features extracted from the already-computed STFT peaks and f0 track
/// (zero extra FFTs).
#[derive(Clone, Copy, Debug)]
struct NoteTimbre {
    midi: f32,
    dur_s: f32,
    weight: f32,
    attack_ms: f32,
    sustain_db_s: f32,
    tilt_drop_db: f32,
    upper_ratio: f32,
    h1_share: f32,
    h2_h3_share: f32,
    vib_score: f32,
    grid: f32,
    attacked: bool,
    swell: bool,
    bent: bool,
}

/// Harmonic offsets in semitones for partials 1..=6.
const HARM_ST: [f32; 6] = [0.0, 12.0, 19.02, 24.0, 27.86, 31.02];

/// Returns `(upper_ratio, h1_share, h2_h3_share)` from partials 1..=6.
fn harmonic_profile(peaks: &[Peak], midi: f32, tuning: f32) -> (f32, f32, f32) {
    let mut h = [0.0f32; 6];
    for (k, &st) in HARM_ST.iter().enumerate() {
        h[k] = peak_amp(peaks, midi + st, tuning);
    }
    let low = h[0] + h[1];
    let hi = h[2] + h[3] + h[4] + h[5];
    let total = (low + hi).max(1e-6);
    let upper = (hi / low.max(1e-6)).min(8.0);
    let h1_share = h[0] / total;
    let h2_h3_share = (h[1] + h[2]) / total;
    (upper, h1_share, h2_h3_share)
}

/// Normalized autocorrelation peak in 4.5–8.3 Hz (lags 6..=11 at 50 fps) scaled by RMS depth.
fn vibrato_score(p: &[f32]) -> f32 {
    if p.len() < 12 {
        return 0.0;
    }
    // Linear detrend so pitch glides/bends don't look like vibrato.
    let n = p.len() as f32;
    let mx = (n - 1.0) * 0.5;
    let my: f32 = p.iter().sum::<f32>() / n;
    let mut num = 0.0f32;
    let mut den = 0.0f32;
    for (i, &v) in p.iter().enumerate() {
        let dx = i as f32 - mx;
        num += dx * (v - my);
        den += dx * dx;
    }
    let slope = if den > 1e-6 { num / den } else { 0.0 };
    let res: Vec<f32> = p
        .iter()
        .enumerate()
        .map(|(i, &v)| (v - (my + slope * (i as f32 - mx))) * 100.0) // cents
        .collect();
    let energy: f32 = res.iter().map(|v| v * v).sum();
    let rms = (energy / n).sqrt();
    if rms < 10.0 || rms > 85.0 {
        return 0.0;
    }
    let mut best_ac = 0.0f32;
    for lag in 6..=11 {
        if lag + 2 >= res.len() {
            break;
        }
        let mut dot = 0.0f32;
        let mut e1 = 0.0f32;
        let mut e2 = 0.0f32;
        for i in 0..(res.len() - lag) {
            dot += res[i] * res[i + lag];
            e1 += res[i] * res[i];
            e2 += res[i + lag] * res[i + lag];
        }
        let denom = (e1 * e2).sqrt();
        if denom > 1e-6 {
            best_ac = best_ac.max(dot / denom);
        }
    }
    let depth_factor = ((rms - 8.0) / 22.0).clamp(0.0, 1.0);
    (best_ac.max(0.0) * depth_factor).clamp(0.0, 1.0)
}

#[allow(clippy::too_many_arguments)]
fn extract_timbre(
    a: usize,
    b: usize,
    midi: f32,
    tuning: f32,
    attacked: bool,
    swell: bool,
    bent: bool,
    grid: f32,
    pitch: &[f32],
    psal: &[f32],
    all_peaks: &[Vec<Peak>],
) -> NoteTimbre {
    let len = (b - a).max(1);
    let frame_ms = (HOP as f32 / 22050.0) * 1000.0;
    let dur_s = len as f32 * frame_ms / 1000.0;
    let mut pk_idx = a;
    let mut pk_val = 0.0f32;
    #[allow(clippy::needless_range_loop)] // `t` is also the peak index
    for t in a..b {
        if psal[t] > pk_val {
            pk_val = psal[t];
            pk_idx = t;
        }
    }
    // Attack time: first frame reaching 85% of peak salience.
    let thr = pk_val * 0.85;
    let rise_idx = (a..b).find(|&t| psal[t] >= thr).unwrap_or(pk_idx);
    let attack_ms = (rise_idx - a) as f32 * frame_ms;

    // Sustain slope (dB/s) measured strictly inside the steady body of notes >= 240 ms,
    // excluding the final 2 release frames so note-off silence never fakes plucked decay.
    let body_end = (pk_idx + frames_for(450)).min(b.saturating_sub(2));
    let sustain_db_s = if len >= 12 && body_end >= pk_idx + 6 {
        let body_len = body_end - pk_idx;
        let mid = pk_idx + body_len / 2;
        let mut h1: Vec<f32> = psal[pk_idx..mid].to_vec();
        let mut h2: Vec<f32> = psal[mid..body_end].to_vec();
        let p0 = median(&mut h1).max(1e-6);
        let p1 = median(&mut h2).max(1e-6);
        let dt = (body_len as f32 * 0.5) * frame_ms / 1000.0;
        (20.0 * (p1 / p0).log10() / dt.max(0.06)).clamp(-30.0, 15.0)
    } else {
        0.0
    };

    // Upper-harmonic ratio & partial profile at head vs tail (plucked guitar decays upper partials;
    // bowed violin stays bright; trumpet flares brighter; sax is warm h2+h3 reed; flute is pure h1).
    let mut sum_u = 0.0f32;
    let mut sum_h1 = 0.0f32;
    let mut sum_h23 = 0.0f32;
    let mut head_u = 0.0f32;
    let mut head_n = 0usize;
    let mut tail_u = 0.0f32;
    let mut tail_n = 0usize;
    let head_cut = a + (len / 3).max(1);
    let tail_cut = a + ((len * 2) / 3).min(len - 1);
    #[allow(clippy::needless_range_loop)] // `t` is compared with the head/tail cuts
    for t in a..b {
        let (u, h1, h23) = harmonic_profile(&all_peaks[t], midi, tuning);
        sum_u += u;
        sum_h1 += h1;
        sum_h23 += h23;
        if t < head_cut {
            head_u += u;
            head_n += 1;
        }
        if t >= tail_cut {
            tail_u += u;
            tail_n += 1;
        }
    }
    let upper_ratio = sum_u / len as f32;
    let h1_share = sum_h1 / len as f32;
    let h2_h3_share = sum_h23 / len as f32;
    let h_avg = (head_u / head_n.max(1) as f32).max(0.02);
    let t_avg = (tail_u / tail_n.max(1) as f32).max(0.02);
    let tilt_drop_db = 20.0 * (h_avg / t_avg).log10();

    let vib_score = if !bent && len >= 12 { vibrato_score(&pitch[a..b]) } else { 0.0 };

    NoteTimbre {
        midi,
        dur_s,
        // Duration-scaled weight (seconds) so phrase Viterbi switch costs stay calibrated
        // regardless of raw salience scale.
        weight: dur_s.clamp(0.08, 1.5),
        attack_ms,
        sustain_db_s,
        tilt_drop_db,
        upper_ratio,
        h1_share,
        h2_h3_share,
        vib_score,
        grid,
        attacked,
        swell,
        bent,
    }
}

/// Number of acoustic solo instrument classes in phrase Viterbi:
/// 0 = Guitar, 1 = Violin, 2 = Saxophone, 3 = Trumpet, 4 = Flute, 5 = Keys.
const N_INST: usize = 6;

/// Soft clamped range log-likelihood penalty (never poisons an entire phrase like a -18 veto).
fn range_ll(m: f32, lo: f32, hi: f32) -> f32 {
    let d = if m < lo {
        lo - m
    } else if m > hi {
        m - hi
    } else {
        0.0
    };
    (-0.35 * d).max(-3.0)
}

/// Instrument-neutral per-note log-likelihood scores `[guitar, violin, saxophone, trumpet, flute, keys]`.
fn note_instrument_scores(tb: &NoteTimbre) -> [f32; N_INST] {
    let mut g = 0.0f32;
    let mut v = 0.0f32;
    let mut sax = -0.35f32;
    let mut trp = -0.45f32;
    let mut flt = -0.45f32;
    let mut k = -0.35f32;

    // 1. Soft physical pitch ranges + register likelihoods.
    g += range_ll(tb.midi, 40.0, 84.0);
    v += range_ll(tb.midi, 55.0, 96.0);
    sax += range_ll(tb.midi, 46.0, 78.0);
    trp += range_ll(tb.midi, 52.0, 86.0);
    flt += range_ll(tb.midi, 60.0, 96.0);
    k += range_ll(tb.midi, 36.0, 96.0);

    if tb.midi < 55.0 {
        g += 1.4;
    } else {
        if tb.midi >= 64.0 {
            v += 0.45;
        }
        if tb.midi >= 70.0 {
            v += 0.75;
        }
        if tb.midi >= 74.0 {
            v += 1.15;
            g -= 0.35;
        }
        if tb.midi >= 78.0 {
            v += 1.65;
            g -= 0.75;
        }
        if tb.midi >= 82.0 {
            v += 2.3;
            g -= 1.4;
        }
        if tb.midi < 60.0 {
            v -= 0.9;
            g += 0.5;
        }
    }
    if (50.0..=72.0).contains(&tb.midi) {
        sax += 0.45;
    } else if tb.midi >= 76.0 {
        sax -= 0.9;
    }
    if (58.0..=81.0).contains(&tb.midi) {
        trp += 0.45;
    }
    if tb.midi >= 64.0 {
        flt += 0.45;
    }

    // 2. Attack envelope: bowed/blown vs plucked/struck.
    if tb.swell || tb.attack_ms >= 50.0 {
        v += 1.65;
        sax += 1.0;
        flt += 1.1;
        g -= 0.6;
        k -= 1.0;
    } else if tb.dur_s >= 0.24 && tb.attack_ms <= 22.0 && tb.attacked && tb.sustain_db_s <= -5.0 {
        g += 1.15;
        k += 0.45;
        v -= 0.7;
        sax -= 0.9;
        trp -= 0.75;
        flt -= 1.0;
    } else if tb.attack_ms >= 22.0 && tb.attack_ms <= 55.0 && tb.sustain_db_s >= -3.8 {
        v += 0.55;
        sax += 0.55;
        trp += 0.65;
        flt += 0.45;
    }

    // 3. Sustain & harmonic profile (most informative on held notes >= 200 ms).
    if tb.dur_s >= 0.20 {
        if tb.dur_s >= 0.24 {
            if tb.sustain_db_s >= -3.2 {
                v += 1.35;
                sax += 1.1;
                trp += 1.1;
                flt += 1.1;
                g -= 0.35;
            } else if tb.sustain_db_s <= -8.0 {
                g += 1.35;
                v -= 1.05;
                sax -= 1.4;
                trp -= 1.4;
                flt -= 1.4;
            }
        }
        if tb.tilt_drop_db <= 2.2 && tb.upper_ratio >= 0.22 {
            v += 1.15;
        } else if tb.tilt_drop_db >= 4.5 {
            g += 1.25;
            v -= 1.0;
            sax -= 1.2;
            trp -= 1.4;
            k += 0.35;
        }

        // Flute: dominant fundamental (pure airy tone, minimal upper harmonics).
        if tb.h1_share >= 0.62 && tb.upper_ratio <= 0.20 && tb.sustain_db_s >= -4.0 {
            flt += 2.8;
            v -= 2.2;
            trp -= 2.2;
            sax -= 1.6;
        } else if tb.upper_ratio >= 0.45 {
            flt -= 1.8;
        }

        // Trumpet: intense upper harmonics + brass flare (upper partials hold or rise).
        if tb.upper_ratio >= 0.72 && tb.h1_share <= 0.36 && tb.tilt_drop_db <= 0.6 && tb.sustain_db_s >= -3.8 {
            trp += 2.4;
            if tb.tilt_drop_db <= -0.8 {
                trp += 1.0;
            }
            sax -= 0.7;
            flt -= 1.2;
        } else if tb.upper_ratio < 0.35 {
            trp -= 1.4;
        }

        // Saxophone: warm conical reed (strong h2+h3, moderate upper ratio, non-decaying sustain).
        if tb.h2_h3_share >= 0.44
            && tb.upper_ratio >= 0.22
            && tb.upper_ratio <= 0.72
            && tb.h1_share >= 0.20
            && tb.h1_share <= 0.56
            && tb.tilt_drop_db <= 2.5
            && tb.sustain_db_s >= -3.8
        {
            sax += 2.1;
            if tb.midi < 72.0 {
                sax += 0.6;
            }
        }
    }

    // 4. Vibrato vs expressive pitch slides vs fixed-pitch grid.
    if tb.vib_score >= 0.28 {
        v += 1.8;
        sax += 0.9;
        flt += 0.5;
        k -= 1.5;
    }
    if tb.bent {
        // Both guitars (bends) and violins/winds (slides/glissandi) bend pitch; keys cannot.
        g += 0.35;
        v += 0.25;
        sax += 0.3;
        k -= 2.0;
    } else if tb.dur_s >= 0.18 && tb.grid >= 0.92 && tb.vib_score < 0.10 && tb.attack_ms <= 24.0 {
        k += 1.3;
    } else {
        k -= 0.4;
    }

    [g, v, sax, trp, flt, k]
}

fn phrase_median_midi(ph: &[usize], notes: &[Note]) -> f32 {
    let mut ms: Vec<i32> = ph.iter().map(|&i| notes[i].midi).collect();
    ms.sort_unstable();
    ms[ms.len() / 2] as f32
}

/// Three-level pitch-and-time segmented solo instrument classification:
/// 1. Splits phrases on BOTH time gap (>= 0.45 s) AND pitch jump (> 12 st from running median)
///    so a stray low accompaniment note never poisons a high violin/wind phrase.
/// 2. Duration-weighted trimmed-mean phrase scoring (drops worst 15% of duration per class)
///    followed by phrase Viterbi smoothing.
/// 3. Song-level gates & single-source plucked-guitar guard so solo guitar tracks stay 100% Guitar
///    while multi-instrument tracks cleanly separate Guitar (or Guitar 1/2), Violin, Saxophone,
///    Trumpet, Flute, and Keys.
///
/// Energy-weighted stereo pan azimuth `[-1.0 (L) .. +1.0 (R)]` per note when stereo PCM is available.
fn compute_note_stereo_pans(notes: &[Note], stereo_pcm: Option<(&[f32], usize, u32)>) -> Vec<f32> {
    let mut pans = vec![0.0f32; notes.len()];
    let Some((pcm, ch, sr)) = stereo_pcm else {
        return pans;
    };
    if ch != 2 || sr == 0 || pcm.len() < 4 {
        return pans;
    }
    let total_frames = pcm.len() / 2;
    let sr_f = sr as f64;
    for (i, n) in notes.iter().enumerate() {
        let a = ((n.start * sr_f) as usize).min(total_frames);
        let b = ((n.end * sr_f) as usize).min(total_frames);
        if b <= a {
            continue;
        }
        // Stride by 4 samples for fast O(N/4) stereo RMS integration.
        let mut el = 0.0f64;
        let mut er = 0.0f64;
        let mut f = a;
        while f < b {
            let l = pcm[f * 2] as f64;
            let r = pcm[f * 2 + 1] as f64;
            el += l * l;
            er += r * r;
            f += 4;
        }
        let sum = el + er;
        // Direct callers may pass unsanitised PCM: a non-finite sum is no pan.
        if sum > 1e-12 && sum.is_finite() {
            pans[i] = ((er - el) / sum) as f32;
        }
    }
    pans
}

#[cfg(test)]
fn classify_solo_instruments(notes: &mut [Note], timbres: &[NoteTimbre]) {
    let pans = vec![0.0f32; notes.len()];
    classify_solo_instruments_with_context(notes, timbres, None, &pans);
}

fn classify_solo_instruments_with_context(
    notes: &mut [Note],
    timbres: &[NoteTimbre],
    tag: Option<&super::tagger::TagTrack>,
    stereo_pans: &[f32],
) {
    let music_idx: Vec<usize> = notes.iter().enumerate().filter(|(_, n)| !n.speech).map(|(i, _)| i).collect();
    if music_idx.is_empty() {
        return;
    }

    // 1. Group non-speech notes into pitch-coherent phrases (gap < 0.45 s AND |midi - median| <= 12).
    let mut phrases: Vec<Vec<usize>> = Vec::new();
    let mut cur = vec![music_idx[0]];
    for &idx in &music_idx[1..] {
        let prev = *cur.last().unwrap();
        let gap = notes[idx].start - notes[prev].end;
        let med = phrase_median_midi(&cur, notes);
        let jump = (notes[idx].midi as f32 - med).abs();
        if gap < 0.45 && jump <= 12.0 {
            cur.push(idx);
        } else {
            phrases.push(cur);
            cur = vec![idx];
        }
    }
    phrases.push(cur);

    // Song-level neural presence mask & per-class p95 normalizers (when EfficientAT tagger ran).
    let tag_allowed: [bool; N_INST] = match tag {
        Some(t) => [
            t.allows_solo(0),
            t.allows_solo(1),
            t.allows_solo(2),
            t.allows_solo(3),
            t.allows_solo(4),
            t.allows_solo(5),
        ],
        None => [true; N_INST],
    };
    let tag_p95: [f32; N_INST] = match tag {
        Some(t) => [
            t.guitar.p95.max(0.05),
            t.violin.p95.max(0.05),
            t.saxophone.p95.max(0.05),
            t.trumpet.p95.max(0.05),
            t.flute.p95.max(0.05),
            t.keys.p95.max(0.05),
        ],
        None => [1.0; N_INST],
    };

    // Per-note scores (acoustic timbre + time-resolved neural prior) + 15%-trimmed-mean phrase scores.
    let mut ph_scores: Vec<[f32; N_INST]> = Vec::with_capacity(phrases.len());
    for ph in &phrases {
        let mut s = [0.0f32; N_INST];
        let note_s: Vec<([f32; N_INST], f32)> = ph
            .iter()
            .map(|&idx| {
                let mut ns = note_instrument_scores(&timbres[idx]);
                if let Some(t) = tag {
                    let t_mid = 0.5 * (notes[idx].start + notes[idx].end);
                    let probs = t.probs_at(t_mid).solo_array();
                    for c in 0..N_INST {
                        if !tag_allowed[c] {
                            ns[c] -= 14.0;
                        } else {
                            let rel = (probs[c] / tag_p95[c]).clamp(0.0, 1.5);
                            // Calibrated relative neural log-likelihood so Guitar, Violin, Flute,
                            // Piano/Keys, Sax, and Trumpet compete on the same normalized scale.
                            ns[c] += 4.2 * (rel - 0.22);
                            if probs[c] >= 0.12 {
                                ns[c] += 0.6;
                            }
                        }
                    }
                }
                (ns, timbres[idx].weight)
            })
            .collect();
        let total_w: f32 = note_s.iter().map(|(_, w)| *w).sum();
        for c in 0..N_INST {
            if note_s.len() >= 4 {
                let mut pairs: Vec<(f32, f32)> = note_s.iter().map(|(ns, w)| (ns[c], *w)).collect();
                pairs.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
                let mut drop_w = total_w * 0.15;
                let mut kept_sum = 0.0f32;
                let mut kept_w = 0.0f32;
                for (val, w) in pairs {
                    if drop_w >= w {
                        drop_w -= w;
                        continue;
                    }
                    let use_w = w - drop_w;
                    drop_w = 0.0;
                    kept_sum += val * use_w;
                    kept_w += use_w;
                }
                s[c] = if kept_w > 0.0 { (kept_sum / kept_w) * total_w } else { 0.0 };
            } else {
                for &(ns, w) in &note_s {
                    s[c] += ns[c] * w;
                }
            }
        }
        ph_scores.push(s);
    }

    // 2. Phrase-level Viterbi: smooth within the same register, but allow near-free
    // instrument switches across octave+ register leaps (duets where low guitar chords
    // and high violin/wind melody phrases alternate in the single-f0 stream).
    const BASE_SWITCH_COST: f32 = 2.6;
    let m = phrases.len();
    let mut dp = vec![[f32::NEG_INFINITY; N_INST]; m];
    let mut back = vec![[0usize; N_INST]; m];
    dp[0] = ph_scores[0];
    for i in 1..m {
        let med_prev = phrase_median_midi(&phrases[i - 1], notes);
        let med_cur = phrase_median_midi(&phrases[i], notes);
        let gap = (notes[phrases[i][0]].start - notes[*phrases[i - 1].last().unwrap()].end).max(0.0) as f32;
        let leap = (med_cur - med_prev).abs();
        let switch_cost = if leap >= 12.0 {
            0.65
        } else if leap >= 8.0 || gap >= 1.5 {
            BASE_SWITCH_COST * 0.45
        } else {
            BASE_SWITCH_COST
        };
        for c in 0..N_INST {
            for p in 0..N_INST {
                let pen = if p == c { 0.0 } else { switch_cost };
                let cand = dp[i - 1][p] + ph_scores[i][c] - pen;
                if cand > dp[i][c] {
                    dp[i][c] = cand;
                    back[i][c] = p;
                }
            }
        }
    }
    let mut best = 0usize;
    for c in 1..N_INST {
        if dp[m - 1][c] > dp[m - 1][best] {
            best = c;
        }
    }
    let mut states = vec![0usize; m];
    states[m - 1] = best;
    for i in (1..m).rev() {
        states[i - 1] = back[i][states[i]];
    }

    // 3. Song-level gates to eliminate false detections on solo-guitar tracks.
    let mut n_cnt = [0usize; N_INST];
    let mut dur_sum = [0.0f32; N_INST];
    let mut held_cnt = [0usize; N_INST];
    let mut sig_cnt = [0usize; N_INST];
    let mut violin_high = 0usize;
    let mut total_held = 0usize;
    let mut total_plucked = 0usize;

    for (ph, &st) in phrases.iter().zip(&states) {
        for &idx in ph {
            let tb = &timbres[idx];
            n_cnt[st] += 1;
            dur_sum[st] += tb.dur_s;
            if st == 1 && tb.midi >= 74.0 {
                violin_high += 1;
            }
            if tb.dur_s >= 0.24 {
                total_held += 1;
                if tb.sustain_db_s <= -5.5 && tb.tilt_drop_db >= 3.5 && !tb.swell {
                    total_plucked += 1;
                }
                held_cnt[st] += 1;
                let matches = match st {
                    1 => tb.swell || tb.vib_score >= 0.25 || (tb.sustain_db_s >= -3.2 && tb.tilt_drop_db <= 2.2),
                    2 => tb.sustain_db_s >= -3.5 && tb.h2_h3_share >= 0.42 && tb.upper_ratio >= 0.20 && tb.upper_ratio <= 0.75 && tb.tilt_drop_db <= 2.5,
                    3 => tb.sustain_db_s >= -3.5 && tb.upper_ratio >= 0.68 && tb.tilt_drop_db <= 0.8 && tb.h1_share <= 0.38,
                    4 => tb.sustain_db_s >= -3.8 && tb.h1_share >= 0.60 && tb.upper_ratio <= 0.22,
                    5 => tb.grid >= 0.90 && !tb.bent && tb.vib_score < 0.12,
                    _ => true,
                };
                if matches {
                    sig_cnt[st] += 1;
                }
            }
        }
    }

    // Pure solo-guitar guard + song-level share gate:
    // Each non-guitar instrument needs >= 18 notes, >= 4.0 s duration, AND >= 10% of the
    // song's melodic notes (or >= 15 s & >= 8%) plus its acoustic timbre signature, so an overdriven
    // solo electric guitar lesson never leaks stray Violin/Wind notes while real multi-instrument
    // solos (e.g. Jean-Luc Ponty violin in Lotus Feet) come through cleanly across the whole track.
    let total_music = music_idx.len().max(1);
    let has_presence = |c: usize| {
        n_cnt[c] >= 18
            && dur_sum[c] >= 4.0
            && (n_cnt[c] * 100 >= total_music * 10 || (dur_sum[c] >= 15.0 && n_cnt[c] * 100 >= total_music * 8))
    };
    let single_plucked_guitar = total_held >= 20 && total_plucked * 100 >= total_held * 75 && violin_high < 12;

    // When the neural tagger ran, trust its positive song-level confirmation (with a clean
    // minimum note/duration floor + defense-in-depth plucked-guitar guard) instead of brittle
    // hand-tuned timbre vetoes that fail in dense live jazz mixes.
    let (allow_violin, allow_sax, allow_trumpet, allow_flute, allow_keys) = if tag.is_some() {
        let block_guitar_only = tag_allowed[0] && single_plucked_guitar;
        let neural_ok = |c: usize| !block_guitar_only && tag_allowed[c] && n_cnt[c] >= 12 && dur_sum[c] >= 3.0;
        (neural_ok(1), neural_ok(2), neural_ok(3), neural_ok(4), neural_ok(5))
    } else {
        (
            !single_plucked_guitar
                && has_presence(1)
                && ((violin_high >= 14 && violin_high * 100 >= n_cnt[1] * 15)
                    || (held_cnt[1] >= 10 && sig_cnt[1] * 100 >= held_cnt[1] * 55 && violin_high >= 6)),
            !single_plucked_guitar && has_presence(2) && held_cnt[2] >= 8 && sig_cnt[2] * 100 >= held_cnt[2] * 55,
            !single_plucked_guitar && has_presence(3) && held_cnt[3] >= 8 && sig_cnt[3] * 100 >= held_cnt[3] * 55,
            !single_plucked_guitar && has_presence(4) && held_cnt[4] >= 8 && sig_cnt[4] * 100 >= held_cnt[4] * 65,
            !single_plucked_guitar && has_presence(5) && held_cnt[5] >= 8 && sig_cnt[5] * 100 >= held_cnt[5] * 80,
        )
    };

    // Fallback instrument when a note falls below a treble instrument's pitch floor or a minor
    // phrase was rejected: never invent Guitar on a piece where the neural tagger confirmed no guitar.
    let fallback_inst = if tag_allowed[0] {
        SoloInstrument::Guitar
    } else if allow_keys {
        SoloInstrument::Keys
    } else if allow_sax {
        SoloInstrument::Saxophone
    } else if allow_violin {
        SoloInstrument::Violin
    } else if allow_trumpet {
        SoloInstrument::Trumpet
    } else if allow_flute {
        SoloInstrument::Flute
    } else {
        SoloInstrument::Guitar
    };

    let mut phrase_inst = Vec::with_capacity(phrases.len());
    for (ph, &st) in phrases.iter().zip(&states) {
        let inst = match st {
            1 if allow_violin => SoloInstrument::Violin,
            2 if allow_sax => SoloInstrument::Saxophone,
            3 if allow_trumpet => SoloInstrument::Trumpet,
            4 if allow_flute => SoloInstrument::Flute,
            5 if allow_keys => SoloInstrument::Keys,
            _ => fallback_inst,
        };
        phrase_inst.push(inst);
        for &idx in ph {
            // Respect hard lower pitch bounds even inside a smoothed phrase.
            let final_inst = match inst {
                SoloInstrument::Violin if notes[idx].midi < 55 => fallback_inst,
                SoloInstrument::Trumpet if notes[idx].midi < 51 => fallback_inst,
                SoloInstrument::Flute if notes[idx].midi < 59 => fallback_inst,
                SoloInstrument::Saxophone if notes[idx].midi < 44 => fallback_inst,
                _ => inst,
            };
            notes[idx].instrument = Some(final_inst);
        }
    }

    // 4. Multi-guitar split (Guitar 1 vs Guitar 2) when two genuinely contrasting guitar timbres
    // or stereo-panned guitarists coexist (e.g. Paco de Lucía nylon + John McLaughlin steel).
    if tag_allowed[0] && !(allow_violin || allow_sax || allow_trumpet || allow_flute || allow_keys) {
        split_multiple_guitars(notes, timbres, stereo_pans, &phrases, &phrase_inst);
    }
}

/// Second-voice treble-band recovery pass for polyphonic duets (e.g. bowed Violin over
/// simultaneous Guitar chords). Runs ONLY when the primary pass already confirmed a treble solo
/// instrument (`Violin`, `Saxophone`, `Trumpet`, or `Flute`), guaranteeing zero regression on
/// solo-guitar tracks. Strips low accompaniment fundamentals (`< peak_min_hz`) from the already-
/// computed STFT peaks so simultaneous bass/guitar notes can no longer suppress treble voicing
/// prominence or hijack the single-F0 pitch track.
#[allow(clippy::too_many_arguments)]
fn recover_treble_voice(
    notes: &mut Vec<Note>,
    all_peaks: &[Vec<Peak>],
    louds: &[f32],
    fluxes: &[f32],
    tuning: f32,
    table: &[f32; 65],
    rate: u32,
    loud_ref: f32,
    fm: f32,
    fsd: f32,
    tag: Option<&super::tagger::TagTrack>,
    cancel: &AtomicBool,
) {
    if all_peaks.is_empty() || cancel.load(Ordering::Relaxed) {
        return;
    }
    let mut counts = [0usize; 4];
    for n in notes.iter().filter(|n| !n.speech) {
        match n.instrument {
            Some(SoloInstrument::Violin) => counts[0] += 1,
            Some(SoloInstrument::Saxophone) => counts[1] += 1,
            Some(SoloInstrument::Trumpet) => counts[2] += 1,
            Some(SoloInstrument::Flute) => counts[3] += 1,
            _ => {}
        }
    }
    let (best_idx, &best_cnt) = counts.iter().enumerate().max_by_key(|&(_, &c)| c).unwrap();
    if best_cnt == 0 {
        return;
    }
    let (target_inst, inst_idx, peak_min_hz, min_midi) = match best_idx {
        0 => (SoloInstrument::Violin, 1usize, 190.0f32, 55.0f32),
        1 => (SoloInstrument::Saxophone, 2usize, 160.0f32, 52.0f32),
        2 => (SoloInstrument::Trumpet, 3usize, 160.0f32, 52.0f32),
        _ => (SoloInstrument::Flute, 4usize, 235.0f32, 59.0f32),
    };

    // Recompute salience in the treble band (stripping low guitar/bass fundamentals).
    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).clamp(1, 8);
    let chunk = all_peaks.len().div_ceil(threads).max(1);
    let parts: Vec<Vec<Frame>> = std::thread::scope(|sc| {
        let hs: Vec<_> = all_peaks
            .chunks(chunk)
            .enumerate()
            .map(|(ci, ps)| {
                sc.spawn(move || {
                    let mut sal = vec![0.0f32; N_BINS];
                    let mut out = Vec::with_capacity(ps.len());
                    for (j, peaks) in ps.iter().enumerate() {
                        let i = ci * chunk + j;
                        if j % 256 == 0 && cancel.load(Ordering::Relaxed) {
                            break;
                        }
                        salience_band(peaks, peak_min_hz, min_midi, tuning, table, &mut sal);
                        let mut c = candidates(&sal);
                        let rival = c
                            .first()
                            .map(|best| c.iter().skip(1).filter(|o| !related(o.0, best.0)).map(|o| o.1).fold(0.0, f32::max))
                            .unwrap_or(0.0);
                        c.truncate(CANDIDATES);
                        out.push(Frame { cands: c, rival, loud: louds[i], flux: fluxes[i] });
                    }
                    out
                })
            })
            .collect();
        hs.into_iter().map(|h| h.join().unwrap_or_default()).collect()
    });
    if cancel.load(Ordering::Relaxed) {
        return;
    }
    let t_frames: Vec<Frame> = parts.into_iter().flatten().collect();
    if t_frames.len() != all_peaks.len() {
        return;
    }
    let n = t_frames.len();
    let time = |t: usize| (t * HOP + N / 2) as f64 / rate as f64;

    let mut best_sals: Vec<f32> = t_frames.iter().filter_map(|f| f.cands.first().map(|c| c.1)).collect();
    let t_s_ref = percentile(&mut best_sals, 0.95).max(1e-9);

    const TREBLE_LOUD_MIN: f32 = 0.22;
    const TREBLE_PROM_ON: f32 = 1.24;
    const TREBLE_PROM_OFF: f32 = 1.08;
    const TREBLE_MIN_CONF: f32 = 0.12;

    let t_prom = |f: &Frame| -> f32 {
        let Some(b) = f.cands.first() else { return 0.0 };
        if b.1 < TREBLE_LOUD_MIN * t_s_ref || f.loud < LOUD_MIN * loud_ref {
            return 0.0;
        }
        b.1 / f.rival.max(0.05 * t_s_ref)
    };
    let mut voiced = vec![false; n];
    let mut on = false;
    for (t, f) in t_frames.iter().enumerate() {
        let p = t_prom(f);
        on = if on { p >= TREBLE_PROM_OFF } else { p >= TREBLE_PROM_ON };
        voiced[t] = on;
    }
    let mut runs: Vec<(usize, usize)> = Vec::new();
    let mut t = 0;
    while t < n {
        if voiced[t] {
            let s = t;
            while t < n && voiced[t] {
                t += 1;
            }
            if t - s >= MIN_RUN_FRAMES {
                runs.push((s, t));
            }
        } else {
            t += 1;
        }
    }
    if runs.is_empty() {
        return;
    }

    // Viterbi pitch contour over treble runs.
    let mut pitch = vec![f32::NAN; n];
    let mut psal = vec![0.0f32; n];
    for &(a, b) in &runs {
        let mut cost: Vec<f32> = t_frames[a].cands.iter().map(|c| -(c.1 / t_frames[a].cands[0].1).ln()).collect();
        let mut back: Vec<Vec<usize>> = vec![Vec::new(); b - a];
        for t in a + 1..b {
            let cur = &t_frames[t].cands;
            let prevc = &t_frames[t - 1].cands;
            let top = cur[0].1;
            let mut next = vec![0.0f32; cur.len()];
            back[t - a] = vec![0; cur.len()];
            for (j, c) in cur.iter().enumerate() {
                let em = -(c.1 / top).ln();
                let (k, v) = prevc
                    .iter()
                    .enumerate()
                    .map(|(k, p)| (k, cost[k] + JUMP_COST * (c.0 - p.0).abs().min(24.0)))
                    .fold((0, f32::INFINITY), |acc, x| if x.1 < acc.1 { x } else { acc });
                next[j] = v + em;
                back[t - a][j] = k;
            }
            cost = next;
        }
        let mut j = cost.iter().enumerate().fold((0, f32::INFINITY), |acc, (i, v)| if *v < acc.1 { (i, *v) } else { acc }).0;
        for t in (a..b).rev() {
            pitch[t] = t_frames[t].cands[j].0;
            psal[t] = t_frames[t].cands[j].1;
            if t > a {
                j = back[t - a][j];
            }
        }
    }

    // Note segmentation on treble pitch track.
    struct TRaw {
        a: usize,
        b: usize,
        attacked: bool,
    }
    let mut raws: Vec<TRaw> = Vec::new();
    for &(a, b) in &runs {
        let mut s = a;
        let mut attacked = true;
        let mut t = a + 1;
        while t < b {
            let len = t - s;
            let lo = s.max(t.saturating_sub(frames_for(400)));
            let mut win: Vec<f32> = pitch[lo..t].to_vec();
            let refp = median(&mut win);
            let moved = (t..(t + SPLIT_FRAMES).min(b)).all(|k| (pitch[k] - refp).abs() >= SPLIT_SEMITONES)
                && t + SPLIT_FRAMES <= b;
            let z = (t_frames[t].flux - fm) / fsd;
            let onset = z > ONSET_Z
                && t_frames[t].flux >= t_frames[t - 1].flux
                && t_frames[t].flux >= t_frames.get(t + 1).map(|f| f.flux).unwrap_or(0.0)
                && len >= MIN_NOTE_FRAMES;
            if moved || onset {
                raws.push(TRaw { a: s, b: t, attacked });
                s = t;
                attacked = onset;
            }
            t += 1;
        }
        raws.push(TRaw { a: s, b, attacked });
    }

    struct TCand {
        note: Note,
        feat: NoteFeat,
        timbre: NoteTimbre,
        a: usize,
        b: usize,
    }
    let mut cands: Vec<TCand> = Vec::new();
    let mut prev_loud = 0.0f32;
    let mut prev_end = 0usize;
    for rw in raws {
        let peak = (rw.a..rw.b).map(|t| psal[t]).fold(0.0f32, f32::max);
        let faded = !rw.attacked && rw.a == prev_end && peak < FADE_RATIO * prev_loud;
        if !faded {
            prev_loud = peak;
        }
        prev_end = rw.b;
        if faded || rw.b - rw.a < MIN_NOTE_FRAMES {
            continue;
        }
        let mut ps: Vec<f32> = pitch[rw.a..rw.b].to_vec();
        let half = (ps.len() / 2).max(MIN_NOTE_FRAMES.min(ps.len()));
        let med_head = median(&mut ps[..half].to_vec());
        let med_all = median(&mut ps.clone());
        let mut med = if (med_all - med_head).abs() > 6.0 { med_head } else { med_all };
        let (plo, phi) = pitch[rw.a..rw.b].iter().fold((f32::INFINITY, f32::NEG_INFINITY), |a, v| (a.0.min(*v), a.1.max(*v)));
        if (0.3..=1.2).contains(&(phi - plo)) && (med - (plo + phi) / 2.0).abs() < 1.0 {
            med = (plo + phi) / 2.0;
        }
        let q = ((rw.b - rw.a) / 5).max(1);
        let head = median(&mut ps[..q].to_vec());
        let tail = median(&mut ps[ps.len() - q..].to_vec());
        ps.clear();
        let midi = med.round();
        if midi < min_midi {
            continue;
        }
        let conf = (rw.a..rw.b).map(|t| ((t_prom(&t_frames[t]) - 1.0) / 1.2).clamp(0.0, 1.0)).sum::<f32>()
            / (rw.b - rw.a) as f32;
        if conf < TREBLE_MIN_CONF {
            continue;
        }
        let vel = (rw.a..rw.b).map(|t| t_frames[t].loud).fold(0.0f32, f32::max) / loud_ref;
        let swell = {
            let len = rw.b - rw.a;
            let pk = (rw.a..rw.b)
                .max_by(|x, y| psal[*x].partial_cmp(&psal[*y]).unwrap_or(std::cmp::Ordering::Equal))
                .unwrap_or(rw.a);
            (pk - rw.a) as f32 > 0.3 * len as f32 && psal[rw.a] < 0.5 * psal[pk]
        };
        let bent = {
            let q = &pitch[rw.a..rw.b];
            let range = phi - plo;
            let ramp = (q[q.len() - 1] - q[0]).abs() >= 0.6 * range;
            range >= 0.3 && ramp
        };
        let grid = note_grid(&pitch[rw.a..rw.b]);
        let timbre = extract_timbre(rw.a, rw.b, med, tuning, rw.attacked, swell, bent, grid, &pitch, &psal, all_peaks);
        cands.push(TCand {
            feat: NoteFeat {
                cents: (med - midi) * 100.0,
                glide: rw.b - rw.a >= frames_for(360) && (tail - head).abs() >= GLIDE_SEMITONES,
                frames: rw.b - rw.a,
                midi: med,
                drift: note_drift(&pitch[rw.a..rw.b]),
                slope: note_slope(&pitch[rw.a..rw.b]),
                grid,
                swell,
            },
            timbre,
            a: rw.a,
            b: rw.b,
            note: Note {
                start: r3(time(rw.a)),
                end: r3(time(rw.b)),
                midi: midi as i32,
                cents: ((med - midi) * 100.0).round() as f64,
                velocity: r3(vel.clamp(0.0, 1.0) as f64),
                confidence: r3(conf as f64),
                instrument: Some(target_inst),
                speech: false,
                base: pitch[rw.a].round() as i32,
                bent,
            },
        });
    }
    if cands.is_empty() {
        return;
    }

    // Speech rejection + upper-octave fix on treble candidates.
    let mut t_notes: Vec<Note> = Vec::new();
    let mut t_timbres: Vec<NoteTimbre> = Vec::new();
    let mut i = 0;
    while i < cands.len() {
        let mut j = i + 1;
        while j < cands.len() && cands[j].note.start - cands[j - 1].note.end < PHRASE_GAP_S {
            j += 1;
        }
        let ph = &cands[i..j];
        if !is_speech(&ph.iter().map(|c| c.feat).collect::<Vec<_>>()) {
            for c in ph {
                let mut n = c.note.clone();
                let mut tb = c.timbre;
                let up = (c.a..c.b).filter(|&t| upper_octave_frame(pitch[t], &all_peaks[t], tuning)).count();
                if c.b - c.a >= frames_for(150) && up as f32 >= 0.6 * (c.b - c.a) as f32 && n.midi + 12 <= MIDI_HI as i32 {
                    n.midi += 12;
                    n.base += 12;
                    tb.midi += 12.0;
                }
                t_notes.push(n);
                t_timbres.push(tb);
            }
        }
        i = j;
    }
    if t_notes.is_empty() {
        return;
    }
    octave_continuity(&mut t_notes);
    // Keep timbre pitch aligned and re-enforce the instrument's physical lower pitch floor after octave_continuity.
    let mut filtered_notes = Vec::with_capacity(t_notes.len());
    let mut filtered_timbres = Vec::with_capacity(t_timbres.len());
    for (n, mut tb) in t_notes.into_iter().zip(t_timbres) {
        if (n.midi as f32) >= min_midi {
            tb.midi = n.midi as f32;
            filtered_notes.push(n);
            filtered_timbres.push(tb);
        }
    }
    let (t_notes, t_timbres) = (filtered_notes, filtered_timbres);
    if t_notes.is_empty() {
        return;
    }

    // Filter out notes already captured by the primary pass or pure guitar-harmonic ghosts.
    let primary_target_spans: Vec<(f64, f64)> = notes
        .iter()
        .filter(|n| !n.speech && n.instrument == Some(target_inst))
        .map(|n| (n.start, n.end))
        .collect();
    let overlap_s = |a0: f64, a1: f64, b0: f64, b1: f64| (a1.min(b1) - a0.max(b0)).max(0.0);

    struct RecItem {
        note: Note,
        timbre: NoteTimbre,
        harm_ghost: bool,
        has_own_tone: bool,
    }
    let mut kept: Vec<RecItem> = Vec::new();
    for (rn, tb) in t_notes.into_iter().zip(t_timbres) {
        let dur = (rn.end - rn.start).max(1e-6);
        let mut dup = false;
        let mut harm_ghost = false;
        for p in notes.iter().filter(|p| p.end > rn.start && p.start < rn.end) {
            let ov = overlap_s(rn.start, rn.end, p.start, p.end);
            if ov <= 0.0 {
                continue;
            }
            if p.speech {
                if ov >= 0.40 * dur {
                    dup = true;
                    break;
                }
                continue;
            }
            let is_guitar = matches!(
                p.instrument,
                None | Some(SoloInstrument::Guitar | SoloInstrument::Guitar1 | SoloInstrument::Guitar2 | SoloInstrument::Guitar3)
            );
            if !is_guitar {
                // Already emitted as a treble solo instrument in the primary pass.
                if ov >= 0.40 * dur || (ov >= 0.04 && (rn.midi - p.midi).abs() <= 1) {
                    dup = true;
                    break;
                }
            } else {
                // Same pitch already classified as Guitar -> do not duplicate as Violin/Wind.
                if ov >= 0.35 * dur && (rn.midi - p.midi).abs() <= 1 {
                    dup = true;
                    break;
                }
                // Possible 2nd/3rd/4th overtone of a simultaneous lower Guitar note.
                if ov >= 0.40 * dur && rn.midi > p.midi {
                    let diff = rn.midi - p.midi;
                    if [12, 19, 24].iter().any(|&h| (diff - h).abs() <= 1) {
                        harm_ghost = true;
                    }
                }
            }
        }
        if dup {
            continue;
        }
        let has_own_tone = tb.upper_ratio >= 0.25 && (tb.sustain_db_s >= -5.0 || tb.vib_score >= 0.20 || tb.swell);
        kept.push(RecItem { note: rn, timbre: tb, harm_ghost, has_own_tone });
    }
    if kept.is_empty() {
        return;
    }

    // Phrase-level verification: inside active treble-instrument regions we recover freely
    // (rejecting only unmistakably plucked low guitar phrases); far from primary treble notes
    // (e.g. a dedicated Guitar solo section) we require strong positive acoustic proof.
    let mut added: Vec<Note> = Vec::new();
    let mut idx = 0;
    while idx < kept.len() {
        let mut end_idx = idx + 1;
        while end_idx < kept.len() && kept[end_idx].note.start - kept[end_idx - 1].note.end < 0.55 {
            end_idx += 1;
        }
        let ph = &kept[idx..end_idx];
        // Drop harmonic-overtone ghosts unless they show genuine independent upper-partial tone.
        let ph_items: Vec<&RecItem> = ph.iter().filter(|x| !x.harm_ghost || x.has_own_tone).collect();
        if !ph_items.is_empty() {
            let ph_start = ph_items.first().unwrap().note.start;
            let ph_end = ph_items.last().unwrap().note.end;
            let nearest_dist = primary_target_spans
                .iter()
                .map(|&(s, e)| {
                    if ph_end < s {
                        s - ph_end
                    } else if ph_start > e {
                        ph_start - e
                    } else {
                        0.0
                    }
                })
                .fold(f64::INFINITY, f64::min);

            let mut sc_t = 0.0f32;
            let mut sc_g = 0.0f32;
            let mut total_w = 0.0f32;
            let mut ph_dur = 0.0f32;
            let mut held_cnt = 0usize;
            let mut plucked_cnt = 0usize;
            let mut sig_cnt = 0usize;
            let mut high_cnt = 0usize;
            for item in &ph_items {
                let tb = &item.timbre;
                let ns = note_instrument_scores(tb);
                sc_t += ns[inst_idx] * tb.weight;
                sc_g += ns[0] * tb.weight;
                total_w += tb.weight;
                ph_dur += tb.dur_s;
                if tb.midi >= 67.0 {
                    high_cnt += 1;
                }
                if tb.dur_s >= 0.24 {
                    held_cnt += 1;
                    if tb.sustain_db_s <= -5.5 && tb.tilt_drop_db >= 3.5 && !tb.swell {
                        plucked_cnt += 1;
                    }
                    let is_sig = match target_inst {
                        SoloInstrument::Violin => tb.swell || tb.vib_score >= 0.22 || (tb.sustain_db_s >= -3.5 && tb.tilt_drop_db <= 2.4),
                        SoloInstrument::Saxophone => tb.sustain_db_s >= -3.5 && tb.h2_h3_share >= 0.40 && tb.tilt_drop_db <= 2.5,
                        SoloInstrument::Trumpet => tb.sustain_db_s >= -3.5 && tb.upper_ratio >= 0.62 && tb.tilt_drop_db <= 1.0,
                        SoloInstrument::Flute => tb.sustain_db_s >= -3.8 && tb.h1_share >= 0.58 && tb.upper_ratio <= 0.24,
                        _ => false,
                    };
                    if is_sig {
                        sig_cnt += 1;
                    }
                }
            }

            let neural_decision = tag.map(|t| {
                let ph_mid = 0.5 * (ph_start + ph_end);
                let probs = t.probs_at(ph_mid).solo_array();
                let p95 = [
                    t.guitar.p95.max(0.15),
                    t.violin.p95.max(0.15),
                    t.saxophone.p95.max(0.15),
                    t.trumpet.p95.max(0.15),
                    t.flute.p95.max(0.15),
                    t.keys.p95.max(0.15),
                ];
                let rel_t = probs[inst_idx] / p95[inst_idx];
                let rel_other = (0..N_INST)
                    .filter(|&c| c != inst_idx && t.allows_solo(c))
                    .map(|c| probs[c] / p95[c])
                    .fold(0.0f32, f32::max);
                (rel_t, rel_other)
            });

            let accept = if let Some((rel_t, rel_other)) = neural_decision {
                if rel_t >= 0.25 && rel_t >= rel_other * 0.65 {
                    true
                } else if rel_t < 0.08 && rel_other >= 0.30 {
                    false
                } else if nearest_dist <= 6.0 {
                    sig_cnt > 0 || sc_t > sc_g - 0.5 * total_w
                } else {
                    false
                }
            } else if nearest_dist <= 6.0 {
                // Active treble section: recover unless unmistakably plucked guitar.
                !(sc_g > sc_t + 1.5 * total_w && high_cnt == 0 && sig_cnt == 0)
            } else {
                // Isolated section far from primary treble notes (guard Guitar intro / solo).
                ph_items.len() >= 3
                    && ph_dur >= 0.8
                    && sc_t > sc_g + 0.6 * total_w
                    && (held_cnt == 0 || plucked_cnt * 2 < held_cnt)
                    && (sig_cnt >= 1 || high_cnt * 2 >= ph_items.len())
            };

            if accept {
                for item in ph_items {
                    added.push(item.note.clone());
                }
            }
        }
        idx = end_idx;
    }

    if !added.is_empty() {
        notes.extend(added);
        notes.sort_by(|a, b| a.start.total_cmp(&b.start).then(a.midi.cmp(&b.midi)));
    }
}

/// Companion mid-register accompaniment recovery pass for confirmed Keys (Piano) tracks when a
/// louder lead solo instrument (e.g. Saxophone on *Take Five*, Flute/Guitar on *Stella by Starlight*)
/// monopolizes the single-F0 primary pitch track. Subtracts the active lead note's fundamental and
/// harmonics (`k = 1..=7`) from the pre-computed STFT peaks and tracks the residual piano comping
/// voice in C3..E5 (`MIDI 48..=76`). Runs ONLY when `Keys` is already confirmed alongside another
/// solo instrument, guaranteeing zero regression on guitar-only or violin/guitar tracks.
#[allow(clippy::too_many_arguments)]
fn recover_keys_accompaniment(
    notes: &mut Vec<Note>,
    all_peaks: &[Vec<Peak>],
    louds: &[f32],
    fluxes: &[f32],
    tuning: f32,
    table: &[f32; 65],
    rate: u32,
    loud_ref: f32,
    fm: f32,
    fsd: f32,
    cancel: &AtomicBool,
) {
    if all_peaks.is_empty() || cancel.load(Ordering::Relaxed) {
        return;
    }
    let keys_cnt = notes.iter().filter(|n| !n.speech && n.instrument == Some(SoloInstrument::Keys)).count();
    let other_cnt = notes
        .iter()
        .filter(|n| !n.speech && !matches!(n.instrument, None | Some(SoloInstrument::Keys)))
        .count();
    if keys_cnt == 0 || other_cnt == 0 {
        return;
    }

    let n_frames = all_peaks.len();
    let frame_of = |t_s: f64| -> usize {
        (((t_s * rate as f64) - (N as f64 * 0.5)) / HOP as f64)
            .round()
            .clamp(0.0, n_frames as f64) as usize
    };
    let time = |t: usize| (t * HOP + N / 2) as f64 / rate as f64;

    let mut has_keys = vec![false; n_frames];
    let mut is_speech_frame = vec![false; n_frames];
    let mut lead_f0 = vec![0.0f32; n_frames];
    for note in notes.iter() {
        let a = frame_of(note.start).min(n_frames);
        let b = frame_of(note.end).min(n_frames);
        if note.speech {
            for f in &mut is_speech_frame[a..b] {
                *f = true;
            }
            continue;
        }
        if note.instrument == Some(SoloInstrument::Keys) {
            for f in &mut has_keys[a..b] {
                *f = true;
            }
        } else {
            let f0 = 440.0 * 2.0f32.powf((note.midi as f32 + (note.cents as f32) / 100.0 + tuning - 69.0) / 12.0);
            for slot in &mut lead_f0[a..b] {
                if *slot == 0.0 {
                    *slot = f0;
                }
            }
        }
    }

    const KEYS_MIN_HZ: f32 = 130.0; // C3 (above double bass fundamentals)
    const KEYS_MAX_HZ: f32 = 2400.0;
    const KEYS_MIN_MIDI: f32 = 48.0; // C3
    const KEYS_MAX_MIDI: f32 = 76.0; // E5

    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).clamp(1, 8);
    let chunk = n_frames.div_ceil(threads).max(1);
    let parts: Vec<Vec<Frame>> = std::thread::scope(|sc| {
        let hs: Vec<_> = all_peaks
            .chunks(chunk)
            .enumerate()
            .map(|(ci, ps)| {
                let has_keys = &has_keys;
                let is_speech_frame = &is_speech_frame;
                let lead_f0 = &lead_f0;
                sc.spawn(move || {
                    let mut sal = vec![0.0f32; N_BINS];
                    let mut residual = Vec::with_capacity(24);
                    let mut out = Vec::with_capacity(ps.len());
                    for (j, peaks) in ps.iter().enumerate() {
                        let i = ci * chunk + j;
                        if j % 256 == 0 && cancel.load(Ordering::Relaxed) {
                            break;
                        }
                        if has_keys[i] || is_speech_frame[i] || lead_f0[i] <= 0.0 {
                            out.push(Frame { cands: Vec::new(), rival: 0.0, loud: louds[i], flux: fluxes[i] });
                            continue;
                        }
                        let lf = lead_f0[i];
                        residual.clear();
                        for &pk in peaks {
                            if pk.freq < KEYS_MIN_HZ || pk.freq > KEYS_MAX_HZ {
                                continue;
                            }
                            let mut is_lead_partial = false;
                            for k in 1..=7 {
                                let target = lf * k as f32;
                                if target > KEYS_MAX_HZ * 1.1 {
                                    break;
                                }
                                if (pk.freq / target - 1.0).abs() <= 0.042 {
                                    is_lead_partial = true;
                                    break;
                                }
                            }
                            if !is_lead_partial {
                                residual.push(pk);
                            }
                        }
                        if residual.is_empty() {
                            out.push(Frame { cands: Vec::new(), rival: 0.0, loud: louds[i], flux: fluxes[i] });
                            continue;
                        }
                        salience_band(&residual, KEYS_MIN_HZ, KEYS_MIN_MIDI, tuning, table, &mut sal);
                        let mut c: Vec<(f32, f32)> = candidates(&sal)
                            .into_iter()
                            .filter(|&(m, _)| (KEYS_MIN_MIDI..=KEYS_MAX_MIDI).contains(&m))
                            .collect();
                        let rival = c
                            .first()
                            .map(|best| c.iter().skip(1).filter(|o| !related(o.0, best.0)).map(|o| o.1).fold(0.0, f32::max))
                            .unwrap_or(0.0);
                        c.truncate(CANDIDATES);
                        out.push(Frame { cands: c, rival, loud: louds[i], flux: fluxes[i] });
                    }
                    out
                })
            })
            .collect();
        hs.into_iter().map(|h| h.join().unwrap_or_default()).collect()
    });
    if cancel.load(Ordering::Relaxed) {
        return;
    }
    let k_frames: Vec<Frame> = parts.into_iter().flatten().collect();
    if k_frames.len() != n_frames {
        return;
    }

    let mut best_sals: Vec<f32> = k_frames.iter().filter_map(|f| f.cands.first().map(|c| c.1)).collect();
    if best_sals.len() < MIN_RUN_FRAMES {
        return;
    }
    let k_s_ref = percentile(&mut best_sals, 0.95).max(1e-9);

    const KEYS_LOUD_MIN: f32 = 0.24;
    const KEYS_PROM_ON: f32 = 1.22;
    const KEYS_PROM_OFF: f32 = 1.08;
    const KEYS_MIN_CONF: f32 = 0.14;

    let k_prom = |f: &Frame| -> f32 {
        let Some(b) = f.cands.first() else { return 0.0 };
        if b.1 < KEYS_LOUD_MIN * k_s_ref || f.loud < LOUD_MIN * loud_ref {
            return 0.0;
        }
        b.1 / f.rival.max(0.06 * k_s_ref)
    };
    let mut voiced = vec![false; n_frames];
    let mut on = false;
    for (t, f) in k_frames.iter().enumerate() {
        let p = k_prom(f);
        on = if on { p >= KEYS_PROM_OFF } else { p >= KEYS_PROM_ON };
        voiced[t] = on;
    }
    let mut runs: Vec<(usize, usize)> = Vec::new();
    let mut t = 0;
    while t < n_frames {
        if voiced[t] {
            let s = t;
            while t < n_frames && voiced[t] {
                t += 1;
            }
            if t - s >= MIN_RUN_FRAMES {
                runs.push((s, t));
            }
        } else {
            t += 1;
        }
    }
    if runs.is_empty() {
        return;
    }

    let mut pitch = vec![f32::NAN; n_frames];
    let mut psal = vec![0.0f32; n_frames];
    for &(a, b) in &runs {
        let mut cost: Vec<f32> = k_frames[a].cands.iter().map(|c| -(c.1 / k_frames[a].cands[0].1).ln()).collect();
        let mut back: Vec<Vec<usize>> = vec![Vec::new(); b - a];
        for t in a + 1..b {
            let cur = &k_frames[t].cands;
            let prevc = &k_frames[t - 1].cands;
            let top = cur[0].1;
            let mut next = vec![0.0f32; cur.len()];
            back[t - a] = vec![0; cur.len()];
            for (j, c) in cur.iter().enumerate() {
                let em = -(c.1 / top).ln();
                let (k, v) = prevc
                    .iter()
                    .enumerate()
                    .map(|(k, p)| (k, cost[k] + JUMP_COST * (c.0 - p.0).abs().min(18.0)))
                    .fold((0, f32::INFINITY), |acc, x| if x.1 < acc.1 { x } else { acc });
                next[j] = v + em;
                back[t - a][j] = k;
            }
            cost = next;
        }
        let mut j = cost.iter().enumerate().fold((0, f32::INFINITY), |acc, (i, v)| if *v < acc.1 { (i, *v) } else { acc }).0;
        for t in (a..b).rev() {
            pitch[t] = k_frames[t].cands[j].0;
            psal[t] = k_frames[t].cands[j].1;
            if t > a {
                j = back[t - a][j];
            }
        }
    }

    struct KRaw {
        a: usize,
        b: usize,
        attacked: bool,
    }
    let mut raws: Vec<KRaw> = Vec::new();
    for &(a, b) in &runs {
        let mut s = a;
        let mut attacked = true;
        let mut t = a + 1;
        while t < b {
            let len = t - s;
            let lo = s.max(t.saturating_sub(frames_for(360)));
            let mut win: Vec<f32> = pitch[lo..t].to_vec();
            let refp = median(&mut win);
            let moved = (t..(t + SPLIT_FRAMES).min(b)).all(|k| (pitch[k] - refp).abs() >= SPLIT_SEMITONES)
                && t + SPLIT_FRAMES <= b;
            let z = (k_frames[t].flux - fm) / fsd;
            let onset = z > ONSET_Z
                && k_frames[t].flux >= k_frames[t - 1].flux
                && k_frames[t].flux >= k_frames.get(t + 1).map(|f| f.flux).unwrap_or(0.0)
                && len >= MIN_NOTE_FRAMES;
            if moved || onset {
                raws.push(KRaw { a: s, b: t, attacked });
                s = t;
                attacked = onset;
            }
            t += 1;
        }
        raws.push(KRaw { a: s, b, attacked });
    }

    let overlap_s = |a0: f64, a1: f64, b0: f64, b1: f64| (a1.min(b1) - a0.max(b0)).max(0.0);
    let mut added: Vec<Note> = Vec::new();
    let mut prev_loud = 0.0f32;
    let mut prev_end = 0usize;
    for rw in raws {
        let peak = (rw.a..rw.b).map(|t| psal[t]).fold(0.0f32, f32::max);
        let faded = !rw.attacked && rw.a == prev_end && peak < FADE_RATIO * prev_loud;
        if !faded {
            prev_loud = peak;
        }
        prev_end = rw.b;
        if faded || rw.b - rw.a < MIN_NOTE_FRAMES {
            continue;
        }
        let mut ps: Vec<f32> = pitch[rw.a..rw.b].to_vec();
        let med = median(&mut ps);
        let midi = med.round() as i32;
        if midi < KEYS_MIN_MIDI as i32 || midi > KEYS_MAX_MIDI as i32 {
            continue;
        }
        let conf = (rw.a..rw.b).map(|t| ((k_prom(&k_frames[t]) - 1.0) / 1.2).clamp(0.0, 1.0)).sum::<f32>()
            / (rw.b - rw.a) as f32;
        if conf < KEYS_MIN_CONF {
            continue;
        }
        let start = r3(time(rw.a));
        let end = r3(time(rw.b));
        let dur = (end - start).max(1e-6);
        // Reject notes that duplicate an existing Keys note or are pure unison/octave ghosts of the lead voice.
        let skip = notes.iter().filter(|p| p.end > start && p.start < end).any(|p| {
            let ov = overlap_s(start, end, p.start, p.end);
            if ov <= 0.0 {
                return false;
            }
            if p.speech || p.instrument == Some(SoloInstrument::Keys) {
                return ov >= 0.35 * dur;
            }
            ov >= 0.50 * dur && (midi - p.midi).abs() % 12 == 0
        });
        if skip {
            continue;
        }
        let vel = (rw.a..rw.b).map(|t| k_frames[t].loud).fold(0.0f32, f32::max) / loud_ref;
        added.push(Note {
            start,
            end,
            midi,
            cents: ((med - midi as f32) * 100.0).round() as f64,
            velocity: r3((vel * 0.85).clamp(0.15, 1.0) as f64),
            confidence: r3(conf as f64),
            instrument: Some(SoloInstrument::Keys),
            speech: false,
            base: pitch[rw.a].round() as i32,
            bent: false,
        });
    }

    if !added.is_empty() {
        notes.extend(added);
        notes.sort_by(|a, b| a.start.total_cmp(&b.start).then(a.midi.cmp(&b.midi)));
    }
}

/// When a dual-guitar recording (`Guitar1` + `Guitar2`, e.g. Paco de Lucía's *Entre dos aguas* or
/// *Lotus Feet* duet) has both guitars playing simultaneously, the monophonic pass only tracks the
/// louder lead voice (`Guitar1`). Subtract `Guitar1`'s active fundamental and harmonics (`k = 1..=6`)
/// from the STFT peaks during `Guitar1` notes and recover the simultaneous `Guitar2` voice.
#[allow(clippy::too_many_arguments)]
fn recover_second_guitar(
    notes: &mut Vec<Note>,
    all_peaks: &[Vec<Peak>],
    louds: &[f32],
    fluxes: &[f32],
    tuning: f32,
    table: &[f32; 65],
    rate: u32,
    loud_ref: f32,
    fm: f32,
    fsd: f32,
    capture: CaptureLevel,
    cancel: &AtomicBool,
) {
    if all_peaks.is_empty() || cancel.load(Ordering::Relaxed) {
        return;
    }
    let g1_cnt = notes.iter().filter(|n| !n.speech && n.instrument == Some(SoloInstrument::Guitar1)).count();
    let g2_cnt = notes.iter().filter(|n| !n.speech && n.instrument == Some(SoloInstrument::Guitar2)).count();
    if g1_cnt == 0 || g2_cnt == 0 {
        return;
    }

    let n_frames = all_peaks.len();
    let frame_of = |t_s: f64| -> usize {
        (((t_s * rate as f64) - (N as f64 * 0.5)) / HOP as f64)
            .round()
            .clamp(0.0, n_frames as f64) as usize
    };
    let time = |t: usize| (t * HOP + N / 2) as f64 / rate as f64;

    let mut has_g2 = vec![false; n_frames];
    let mut is_speech_frame = vec![false; n_frames];
    let mut lead_f0 = vec![0.0f32; n_frames];
    for note in notes.iter() {
        let a = frame_of(note.start).min(n_frames);
        let b = frame_of(note.end).min(n_frames);
        if note.speech {
            for f in &mut is_speech_frame[a..b] {
                *f = true;
            }
            continue;
        }
        if note.instrument == Some(SoloInstrument::Guitar2) {
            for f in &mut has_g2[a..b] {
                *f = true;
            }
        } else if note.instrument == Some(SoloInstrument::Guitar1) {
            let f0 = 440.0 * 2.0f32.powf((note.midi as f32 + (note.cents as f32) / 100.0 + tuning - 69.0) / 12.0);
            for slot in &mut lead_f0[a..b] {
                if *slot == 0.0 {
                    *slot = f0;
                }
            }
        }
    }

    const G2_MIN_HZ: f32 = 110.0; // A2 (above electric bass fundamentals while catching guitar body/mid notes)
    const G2_MAX_HZ: f32 = 3000.0;
    const G2_MIN_MIDI: f32 = 45.0; // A2
    const G2_MAX_MIDI: f32 = 79.0; // G5

    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).clamp(1, 8);
    let chunk = n_frames.div_ceil(threads).max(1);
    let parts: Vec<Vec<Frame>> = std::thread::scope(|sc| {
        let hs: Vec<_> = all_peaks
            .chunks(chunk)
            .enumerate()
            .map(|(ci, ps)| {
                let has_g2 = &has_g2;
                let is_speech_frame = &is_speech_frame;
                let lead_f0 = &lead_f0;
                sc.spawn(move || {
                    let mut sal = vec![0.0f32; N_BINS];
                    let mut residual = Vec::with_capacity(24);
                    let mut out = Vec::with_capacity(ps.len());
                    for (j, peaks) in ps.iter().enumerate() {
                        let i = ci * chunk + j;
                        if j % 256 == 0 && cancel.load(Ordering::Relaxed) {
                            break;
                        }
                        if has_g2[i] || is_speech_frame[i] || lead_f0[i] <= 0.0 {
                            out.push(Frame { cands: Vec::new(), rival: 0.0, loud: louds[i], flux: fluxes[i] });
                            continue;
                        }
                        let lf = lead_f0[i];
                        residual.clear();
                        for &pk in peaks {
                            if pk.freq < G2_MIN_HZ || pk.freq > G2_MAX_HZ {
                                continue;
                            }
                            let mut is_lead_partial = false;
                            for k in 1..=6 {
                                let target = lf * k as f32;
                                if target > G2_MAX_HZ * 1.1 {
                                    break;
                                }
                                if (pk.freq / target - 1.0).abs() <= 0.042 {
                                    is_lead_partial = true;
                                    break;
                                }
                            }
                            if !is_lead_partial {
                                residual.push(pk);
                            }
                        }
                        if residual.is_empty() {
                            out.push(Frame { cands: Vec::new(), rival: 0.0, loud: louds[i], flux: fluxes[i] });
                            continue;
                        }
                        salience_band(&residual, G2_MIN_HZ, G2_MIN_MIDI, tuning, table, &mut sal);
                        let mut c: Vec<(f32, f32)> = candidates(&sal)
                            .into_iter()
                            .filter(|&(m, _)| (G2_MIN_MIDI..=G2_MAX_MIDI).contains(&m))
                            .collect();
                        let rival = c
                            .first()
                            .map(|best| c.iter().skip(1).filter(|o| !related(o.0, best.0)).map(|o| o.1).fold(0.0, f32::max))
                            .unwrap_or(0.0);
                        c.truncate(CANDIDATES);
                        out.push(Frame { cands: c, rival, loud: louds[i], flux: fluxes[i] });
                    }
                    out
                })
            })
            .collect();
        hs.into_iter().map(|h| h.join().unwrap_or_default()).collect()
    });
    if cancel.load(Ordering::Relaxed) {
        return;
    }
    let g_frames: Vec<Frame> = parts.into_iter().flatten().collect();
    if g_frames.len() != n_frames {
        return;
    }

    let mut best_sals: Vec<f32> = g_frames.iter().filter_map(|f| f.cands.first().map(|c| c.1)).collect();
    if best_sals.len() < MIN_RUN_FRAMES {
        return;
    }
    let g_s_ref = percentile(&mut best_sals, 0.95).max(1e-9);

    let (g2_loud_min, g2_prom_on, g2_prom_off, g2_min_conf, split_f, min_g2_f, g2_onset_z) = match capture {
        CaptureLevel::Standard => (0.24f32, 1.45f32, 1.18f32, 0.15f32, frames_for(70), frames_for(60), 2.6f32),
        CaptureLevel::High => (0.20f32, 1.25f32, 1.08f32, 0.10f32, frames_for(60), frames_for(50), 2.1f32),
        CaptureLevel::Max => (0.16f32, 1.15f32, 1.04f32, 0.06f32, frames_for(40), frames_for(40), 1.9f32),
    };

    let g_prom = |f: &Frame| -> f32 {
        let Some(b) = f.cands.first() else { return 0.0 };
        if b.1 < g2_loud_min * g_s_ref || f.loud < LOUD_MIN * loud_ref {
            return 0.0;
        }
        b.1 / f.rival.max(0.06 * g_s_ref)
    };
    let mut voiced = vec![false; n_frames];
    let mut on = false;
    for (t, f) in g_frames.iter().enumerate() {
        let p = g_prom(f);
        on = if on { p >= g2_prom_off } else { p >= g2_prom_on };
        voiced[t] = on;
    }
    let mut runs: Vec<(usize, usize)> = Vec::new();
    let mut t = 0;
    while t < n_frames {
        if voiced[t] {
            let s = t;
            while t < n_frames && voiced[t] {
                t += 1;
            }
            if t - s >= MIN_RUN_FRAMES {
                runs.push((s, t));
            }
        } else {
            t += 1;
        }
    }
    if runs.is_empty() {
        return;
    }

    let mut pitch = vec![f32::NAN; n_frames];
    let mut psal = vec![0.0f32; n_frames];
    for &(a, b) in &runs {
        let mut cost: Vec<f32> = g_frames[a].cands.iter().map(|c| -(c.1 / g_frames[a].cands[0].1).ln()).collect();
        let mut back: Vec<Vec<usize>> = vec![Vec::new(); b - a];
        for t in a + 1..b {
            let cur = &g_frames[t].cands;
            let prevc = &g_frames[t - 1].cands;
            let top = cur[0].1;
            let mut next = vec![0.0f32; cur.len()];
            back[t - a] = vec![0; cur.len()];
            for (j, c) in cur.iter().enumerate() {
                let em = -(c.1 / top).ln();
                let (k, v) = prevc
                    .iter()
                    .enumerate()
                    .map(|(k, p)| (k, cost[k] + JUMP_COST * (c.0 - p.0).abs().min(24.0)))
                    .fold((0, f32::INFINITY), |acc, x| if x.1 < acc.1 { x } else { acc });
                next[j] = v + em;
                back[t - a][j] = k;
            }
            cost = next;
        }
        let mut j = cost.iter().enumerate().fold((0, f32::INFINITY), |acc, (i, v)| if *v < acc.1 { (i, *v) } else { acc }).0;
        for t in (a..b).rev() {
            pitch[t] = g_frames[t].cands[j].0;
            psal[t] = g_frames[t].cands[j].1;
            if t > a {
                j = back[t - a][j];
            }
        }
    }

    struct GRaw {
        a: usize,
        b: usize,
        attacked: bool,
    }
    let mut raws: Vec<GRaw> = Vec::new();
    for &(a, b) in &runs {
        let mut s = a;
        let mut attacked = true;
        let mut t = a + 1;
        while t < b {
            let len = t - s;
            let lo = s.max(t.saturating_sub(frames_for(360)));
            let mut win: Vec<f32> = pitch[lo..t].to_vec();
            let refp = median(&mut win);
            let moved = (t..(t + split_f).min(b)).all(|k| (pitch[k] - refp).abs() >= SPLIT_SEMITONES)
                && t + split_f <= b;
            let z = (g_frames[t].flux - fm) / fsd;
            let onset = z > g2_onset_z
                && g_frames[t].flux >= g_frames[t - 1].flux
                && g_frames[t].flux >= g_frames.get(t + 1).map(|f| f.flux).unwrap_or(0.0)
                && len >= min_g2_f;
            if moved || onset {
                raws.push(GRaw { a: s, b: t, attacked });
                s = t;
                attacked = onset;
            }
            t += 1;
        }
        raws.push(GRaw { a: s, b, attacked });
    }

    let overlap_s = |a0: f64, a1: f64, b0: f64, b1: f64| (a1.min(b1) - a0.max(b0)).max(0.0);
    let mut added: Vec<Note> = Vec::new();
    let mut prev_loud = 0.0f32;
    let mut prev_end = 0usize;
    for rw in raws {
        let peak = (rw.a..rw.b).map(|t| psal[t]).fold(0.0f32, f32::max);
        let faded = !rw.attacked && rw.a == prev_end && peak < 0.45 * prev_loud;
        if !faded {
            prev_loud = peak;
        }
        prev_end = rw.b;
        if faded || rw.b - rw.a < min_g2_f {
            continue;
        }
        let mut ps: Vec<f32> = pitch[rw.a..rw.b].to_vec();
        let med = median(&mut ps);
        let midi = med.round() as i32;
        if midi < G2_MIN_MIDI as i32 || midi > G2_MAX_MIDI as i32 {
            continue;
        }
        let conf = (rw.a..rw.b).map(|t| ((g_prom(&g_frames[t]) - 1.0) / 1.2).clamp(0.0, 1.0)).sum::<f32>()
            / (rw.b - rw.a) as f32;
        if conf < g2_min_conf {
            continue;
        }
        let start = r3(time(rw.a));
        let end = r3(time(rw.b));
        let dur = (end - start).max(1e-6);
        let skip = notes.iter().filter(|p| p.end > start && p.start < end).any(|p| {
            let ov = overlap_s(start, end, p.start, p.end);
            if ov <= 0.0 {
                return false;
            }
            if p.speech || p.instrument == Some(SoloInstrument::Guitar2) {
                return ov >= 0.35 * dur;
            }
            ov >= 0.50 * dur && (midi - p.midi).abs() % 12 == 0
        });
        if skip {
            continue;
        }
        let vel = (rw.a..rw.b).map(|t| g_frames[t].loud).fold(0.0f32, f32::max) / loud_ref;
        added.push(Note {
            start,
            end,
            midi,
            cents: ((med - midi as f32) * 100.0).round() as f64,
            velocity: r3((vel * 0.85).clamp(0.15, 1.0) as f64),
            confidence: r3(conf as f64),
            instrument: Some(SoloInstrument::Guitar2),
            speech: false,
            base: pitch[rw.a].round() as i32,
            bent: false,
        });
    }

    if !added.is_empty() {
        notes.extend(added);
        notes.sort_by(|a, b| a.start.total_cmp(&b.start).then(a.midi.cmp(&b.midi)));
    }
}

/// When a triple-guitar recording (`Guitar1` + `Guitar2` + `Guitar3`, e.g. a 3-guitar live trio)
/// has all three guitars playing simultaneously, subtract active `Guitar1` and `Guitar2` partials
/// (`k = 1..=5`) and recover simultaneous `Guitar3` notes.
#[allow(clippy::too_many_arguments)]
fn recover_third_guitar(
    notes: &mut Vec<Note>,
    all_peaks: &[Vec<Peak>],
    louds: &[f32],
    fluxes: &[f32],
    tuning: f32,
    table: &[f32; 65],
    rate: u32,
    loud_ref: f32,
    fm: f32,
    fsd: f32,
    capture: CaptureLevel,
    cancel: &AtomicBool,
) {
    if all_peaks.is_empty() || cancel.load(Ordering::Relaxed) {
        return;
    }
    let g3_cnt = notes.iter().filter(|n| !n.speech && n.instrument == Some(SoloInstrument::Guitar3)).count();
    let other_cnt = notes
        .iter()
        .filter(|n| !n.speech && matches!(n.instrument, Some(SoloInstrument::Guitar1 | SoloInstrument::Guitar2)))
        .count();
    if g3_cnt == 0 || other_cnt == 0 {
        return;
    }

    let n_frames = all_peaks.len();
    let frame_of = |t_s: f64| -> usize {
        (((t_s * rate as f64) - (N as f64 * 0.5)) / HOP as f64)
            .round()
            .clamp(0.0, n_frames as f64) as usize
    };
    let time = |t: usize| (t * HOP + N / 2) as f64 / rate as f64;

    let mut has_g3 = vec![false; n_frames];
    let mut is_speech_frame = vec![false; n_frames];
    let mut active_f0s: Vec<[f32; 2]> = vec![[0.0; 2]; n_frames];
    for note in notes.iter() {
        let a = frame_of(note.start).min(n_frames);
        let b = frame_of(note.end).min(n_frames);
        if note.speech {
            for f in &mut is_speech_frame[a..b] {
                *f = true;
            }
            continue;
        }
        if note.instrument == Some(SoloInstrument::Guitar3) {
            for f in &mut has_g3[a..b] {
                *f = true;
            }
        } else if matches!(note.instrument, Some(SoloInstrument::Guitar1 | SoloInstrument::Guitar2)) {
            let f0 = 440.0 * 2.0f32.powf((note.midi as f32 + (note.cents as f32) / 100.0 + tuning - 69.0) / 12.0);
            for slot in &mut active_f0s[a..b] {
                if slot[0] == 0.0 {
                    slot[0] = f0;
                } else if slot[1] == 0.0 && (slot[0] - f0).abs() > 1.0 {
                    slot[1] = f0;
                }
            }
        }
    }

    const G3_MIN_HZ: f32 = 110.0;
    const G3_MAX_HZ: f32 = 3000.0;
    const G3_MIN_MIDI: f32 = 45.0;
    const G3_MAX_MIDI: f32 = 79.0;

    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).clamp(1, 8);
    let chunk = n_frames.div_ceil(threads).max(1);
    let parts: Vec<Vec<Frame>> = std::thread::scope(|sc| {
        let hs: Vec<_> = all_peaks
            .chunks(chunk)
            .enumerate()
            .map(|(ci, ps)| {
                let has_g3 = &has_g3;
                let is_speech_frame = &is_speech_frame;
                let active_f0s = &active_f0s;
                sc.spawn(move || {
                    let mut sal = vec![0.0f32; N_BINS];
                    let mut residual = Vec::with_capacity(24);
                    let mut out = Vec::with_capacity(ps.len());
                    for (j, peaks) in ps.iter().enumerate() {
                        let i = ci * chunk + j;
                        if j % 256 == 0 && cancel.load(Ordering::Relaxed) {
                            break;
                        }
                        if has_g3[i] || is_speech_frame[i] || active_f0s[i][0] <= 0.0 {
                            out.push(Frame { cands: Vec::new(), rival: 0.0, loud: louds[i], flux: fluxes[i] });
                            continue;
                        }
                        let f0s = active_f0s[i];
                        residual.clear();
                        for &pk in peaks {
                            if pk.freq < G3_MIN_HZ || pk.freq > G3_MAX_HZ {
                                continue;
                            }
                            let mut is_other = false;
                            for &lf in &f0s {
                                if lf <= 0.0 {
                                    continue;
                                }
                                for k in 1..=5 {
                                    let target = lf * k as f32;
                                    if target > G3_MAX_HZ * 1.1 {
                                        break;
                                    }
                                    if (pk.freq / target - 1.0).abs() <= 0.042 {
                                        is_other = true;
                                        break;
                                    }
                                }
                                if is_other {
                                    break;
                                }
                            }
                            if !is_other {
                                residual.push(pk);
                            }
                        }
                        if residual.is_empty() {
                            out.push(Frame { cands: Vec::new(), rival: 0.0, loud: louds[i], flux: fluxes[i] });
                            continue;
                        }
                        salience_band(&residual, G3_MIN_HZ, G3_MIN_MIDI, tuning, table, &mut sal);
                        let mut c: Vec<(f32, f32)> = candidates(&sal)
                            .into_iter()
                            .filter(|&(m, _)| (G3_MIN_MIDI..=G3_MAX_MIDI).contains(&m))
                            .collect();
                        let rival = c
                            .first()
                            .map(|best| c.iter().skip(1).filter(|o| !related(o.0, best.0)).map(|o| o.1).fold(0.0, f32::max))
                            .unwrap_or(0.0);
                        c.truncate(CANDIDATES);
                        out.push(Frame { cands: c, rival, loud: louds[i], flux: fluxes[i] });
                    }
                    out
                })
            })
            .collect();
        hs.into_iter().map(|h| h.join().unwrap_or_default()).collect()
    });
    if cancel.load(Ordering::Relaxed) {
        return;
    }
    let g_frames: Vec<Frame> = parts.into_iter().flatten().collect();
    if g_frames.len() != n_frames {
        return;
    }

    let mut best_sals: Vec<f32> = g_frames.iter().filter_map(|f| f.cands.first().map(|c| c.1)).collect();
    if best_sals.len() < MIN_RUN_FRAMES {
        return;
    }
    let g_s_ref = percentile(&mut best_sals, 0.95).max(1e-9);

    let (g3_loud_min, g3_prom_on, g3_prom_off, g3_min_conf, split_f, min_g3_f, g3_onset_z) = match capture {
        CaptureLevel::Standard => (0.25f32, 1.45f32, 1.18f32, 0.15f32, frames_for(70), frames_for(60), 2.6f32),
        CaptureLevel::High => (0.22f32, 1.28f32, 1.09f32, 0.10f32, frames_for(60), frames_for(50), 2.1f32),
        CaptureLevel::Max => (0.18f32, 1.16f32, 1.04f32, 0.06f32, frames_for(40), frames_for(40), 1.9f32),
    };

    let g_prom = |f: &Frame| -> f32 {
        let Some(b) = f.cands.first() else { return 0.0 };
        if b.1 < g3_loud_min * g_s_ref || f.loud < LOUD_MIN * loud_ref {
            return 0.0;
        }
        b.1 / f.rival.max(0.06 * g_s_ref)
    };
    let mut voiced = vec![false; n_frames];
    let mut on = false;
    for (t, f) in g_frames.iter().enumerate() {
        let p = g_prom(f);
        on = if on { p >= g3_prom_off } else { p >= g3_prom_on };
        voiced[t] = on;
    }
    let mut runs: Vec<(usize, usize)> = Vec::new();
    let mut t = 0;
    while t < n_frames {
        if voiced[t] {
            let s = t;
            while t < n_frames && voiced[t] {
                t += 1;
            }
            if t - s >= MIN_RUN_FRAMES {
                runs.push((s, t));
            }
        } else {
            t += 1;
        }
    }
    if runs.is_empty() {
        return;
    }

    let mut pitch = vec![f32::NAN; n_frames];
    let mut psal = vec![0.0f32; n_frames];
    for &(a, b) in &runs {
        let mut cost: Vec<f32> = g_frames[a].cands.iter().map(|c| -(c.1 / g_frames[a].cands[0].1).ln()).collect();
        let mut back: Vec<Vec<usize>> = vec![Vec::new(); b - a];
        for t in a + 1..b {
            let cur = &g_frames[t].cands;
            let prevc = &g_frames[t - 1].cands;
            let top = cur[0].1;
            let mut next = vec![0.0f32; cur.len()];
            back[t - a] = vec![0; cur.len()];
            for (j, c) in cur.iter().enumerate() {
                let em = -(c.1 / top).ln();
                let (k, v) = prevc
                    .iter()
                    .enumerate()
                    .map(|(k, p)| (k, cost[k] + JUMP_COST * (c.0 - p.0).abs().min(24.0)))
                    .fold((0, f32::INFINITY), |acc, x| if x.1 < acc.1 { x } else { acc });
                next[j] = v + em;
                back[t - a][j] = k;
            }
            cost = next;
        }
        let mut j = cost.iter().enumerate().fold((0, f32::INFINITY), |acc, (i, v)| if *v < acc.1 { (i, *v) } else { acc }).0;
        for t in (a..b).rev() {
            pitch[t] = g_frames[t].cands[j].0;
            psal[t] = g_frames[t].cands[j].1;
            if t > a {
                j = back[t - a][j];
            }
        }
    }

    struct G3Raw {
        a: usize,
        b: usize,
        attacked: bool,
    }
    let mut raws: Vec<G3Raw> = Vec::new();
    for &(a, b) in &runs {
        let mut s = a;
        let mut attacked = true;
        let mut t = a + 1;
        while t < b {
            let len = t - s;
            let lo = s.max(t.saturating_sub(frames_for(360)));
            let mut win: Vec<f32> = pitch[lo..t].to_vec();
            let refp = median(&mut win);
            let moved = (t..(t + split_f).min(b)).all(|k| (pitch[k] - refp).abs() >= SPLIT_SEMITONES)
                && t + split_f <= b;
            let z = (g_frames[t].flux - fm) / fsd;
            let onset = z > g3_onset_z
                && g_frames[t].flux >= g_frames[t - 1].flux
                && g_frames[t].flux >= g_frames.get(t + 1).map(|f| f.flux).unwrap_or(0.0)
                && len >= min_g3_f;
            if moved || onset {
                raws.push(G3Raw { a: s, b: t, attacked });
                s = t;
                attacked = onset;
            }
            t += 1;
        }
        raws.push(G3Raw { a: s, b, attacked });
    }

    let overlap_s = |a0: f64, a1: f64, b0: f64, b1: f64| (a1.min(b1) - a0.max(b0)).max(0.0);
    let mut added: Vec<Note> = Vec::new();
    let mut prev_loud = 0.0f32;
    let mut prev_end = 0usize;
    for rw in raws {
        let peak = (rw.a..rw.b).map(|t| psal[t]).fold(0.0f32, f32::max);
        let faded = !rw.attacked && rw.a == prev_end && peak < 0.45 * prev_loud;
        if !faded {
            prev_loud = peak;
        }
        prev_end = rw.b;
        if faded || rw.b - rw.a < min_g3_f {
            continue;
        }
        let mut ps: Vec<f32> = pitch[rw.a..rw.b].to_vec();
        let med = median(&mut ps);
        let midi = med.round() as i32;
        if midi < G3_MIN_MIDI as i32 || midi > G3_MAX_MIDI as i32 {
            continue;
        }
        let conf = (rw.a..rw.b).map(|t| ((g_prom(&g_frames[t]) - 1.0) / 1.2).clamp(0.0, 1.0)).sum::<f32>()
            / (rw.b - rw.a) as f32;
        if conf < g3_min_conf {
            continue;
        }
        let start = r3(time(rw.a));
        let end = r3(time(rw.b));
        let dur = (end - start).max(1e-6);
        let skip = notes.iter().filter(|p| p.end > start && p.start < end).any(|p| {
            let ov = overlap_s(start, end, p.start, p.end);
            if ov <= 0.0 {
                return false;
            }
            if p.speech || p.instrument == Some(SoloInstrument::Guitar3) {
                return ov >= 0.35 * dur;
            }
            ov >= 0.50 * dur && (midi - p.midi).abs() % 12 == 0
        });
        if skip {
            continue;
        }
        let vel = (rw.a..rw.b).map(|t| g_frames[t].loud).fold(0.0f32, f32::max) / loud_ref;
        added.push(Note {
            start,
            end,
            midi,
            cents: ((med - midi as f32) * 100.0).round() as f64,
            velocity: r3((vel * 0.85).clamp(0.15, 1.0) as f64),
            confidence: r3(conf as f64),
            instrument: Some(SoloInstrument::Guitar3),
            speech: false,
            base: pitch[rw.a].round() as i32,
            bent: false,
        });
    }

    if !added.is_empty() {
        notes.extend(added);
        notes.sort_by(|a, b| a.start.total_cmp(&b.start).then(a.midi.cmp(&b.midi)));
    }
}

/// Splits Guitar phrases into `Guitar1`, `Guitar2`, and (for 3-guitar trios) `Guitar3` only when
/// cleanly separated guitar timbre or stereo-pan clusters exist (strict separation & size gates
/// prevent over-splitting a single or dual guitarist).
fn split_multiple_guitars(
    notes: &mut [Note],
    timbres: &[NoteTimbre],
    stereo_pans: &[f32],
    phrases: &[Vec<usize>],
    phrase_inst: &[SoloInstrument],
) {
    struct GPhrase {
        indices: Vec<usize>,
        count: usize,
        dur: f32,
        upper: f32,
        sustain: f32,
        pan: f32,
        feat: [f32; 4],
    }

    let mut gph: Vec<GPhrase> = Vec::new();
    let mut total_notes = 0usize;
    for (ph, &inst) in phrases.iter().zip(phrase_inst) {
        if inst != SoloInstrument::Guitar || ph.len() < 3 {
            continue;
        }
        // Slice very long continuous guitar runs (>18 notes) into ~12-note sub-phrases so
        // fast trading / alternating dual/triple guitars without silence gaps still cluster cleanly.
        let sub_chunks: Vec<&[usize]> = if ph.len() > 18 {
            ph.chunks(12).filter(|c| c.len() >= 3).collect()
        } else {
            vec![ph.as_slice()]
        };
        for chunk in sub_chunks {
            let mut wsum = 0.0f32;
            let mut su = 0.0f32;
            let mut sm = 0.0f32;
            let mut ss = 0.0f32;
            let mut sp = 0.0f32;
            let mut dur = 0.0f32;
            for &idx in chunk {
                let tb = &timbres[idx];
                let w = tb.dur_s.max(0.05);
                wsum += w;
                dur += tb.dur_s;
                su += tb.upper_ratio.min(3.0) * w;
                sm += tb.midi * w;
                ss += tb.sustain_db_s.clamp(-18.0, 2.0) * w;
                sp += stereo_pans.get(idx).copied().unwrap_or(0.0) * w;
            }
            if wsum <= 0.0 {
                continue;
            }
            let upper = su / wsum;
            let midi = sm / wsum;
            let sustain = ss / wsum;
            let pan = sp / wsum;
            total_notes += chunk.len();
            gph.push(GPhrase {
                indices: chunk.to_vec(),
                count: chunk.len(),
                dur,
                upper,
                sustain,
                pan,
                feat: [upper / 0.25, midi / 12.0, sustain / 5.0, pan * 3.0],
            });
        }
    }
    if gph.len() < 4 || total_notes < 40 {
        return;
    }

    // Seed 2-means at the lowest and highest composite (brightness + register + stereo pan) phrases.
    let pan_spread = gph.iter().map(|p| p.pan).fold(f32::NEG_INFINITY, f32::max)
        - gph.iter().map(|p| p.pan).fold(f32::INFINITY, f32::min);
    let score = |p: &GPhrase| {
        if pan_spread >= 0.35 {
            p.feat[3] * 1.4 + 0.5 * p.feat[0]
        } else {
            p.feat[0] + 0.7 * p.feat[1] + 0.4 * p.feat[2]
        }
    };
    let mut lo_i = 0usize;
    let mut hi_i = 0usize;
    for (i, p) in gph.iter().enumerate() {
        if score(p) < score(&gph[lo_i]) {
            lo_i = i;
        }
        if score(p) > score(&gph[hi_i]) {
            hi_i = i;
        }
    }
    if lo_i == hi_i {
        return;
    }

    let dist2 = |a: [f32; 4], b: [f32; 4]| {
        (a[0] - b[0]).powi(2) + (a[1] - b[1]).powi(2) + (a[2] - b[2]).powi(2) + (a[3] - b[3]).powi(2)
    };

    // First try a strict 3-cluster split (Guitar 1 / Guitar 2 / Guitar 3, e.g. 3-guitar L/C/R live trio).
    if gph.len() >= 6 && total_notes >= 60 {
        let mut order: Vec<usize> = (0..gph.len()).collect();
        order.sort_by(|&a, &b| score(&gph[a]).total_cmp(&score(&gph[b])));
        let mut cen = [
            gph[order[0]].feat,
            gph[order[order.len() / 2]].feat,
            gph[order[order.len() - 1]].feat,
        ];
        let mut assign3 = vec![0usize; gph.len()];
        let mut ok3 = true;
        for _ in 0..12 {
            let mut changed = false;
            for (i, p) in gph.iter().enumerate() {
                let mut best_c = 0usize;
                let mut best_d = dist2(p.feat, cen[0]);
                for (c, &centroid) in cen.iter().enumerate().take(3).skip(1) {
                    let d = dist2(p.feat, centroid);
                    if d < best_d {
                        best_d = d;
                        best_c = c;
                    }
                }
                if assign3[i] != best_c {
                    assign3[i] = best_c;
                    changed = true;
                }
            }
            let mut s = [[0.0f32; 4]; 3];
            let mut w = [0.0f32; 3];
            for (i, p) in gph.iter().enumerate() {
                let cl = assign3[i];
                let pw = p.dur.max(0.1);
                w[cl] += pw;
                for d in 0..4 {
                    s[cl][d] += p.feat[d] * pw;
                }
            }
            if w.iter().any(|&x| x <= 0.0) {
                ok3 = false;
                break;
            }
            for c in 0..3 {
                for d in 0..4 {
                    cen[c][d] = s[c][d] / w[c];
                }
            }
            if !changed {
                break;
            }
        }
        if ok3 {
            let mut cnt3 = [0usize; 3];
            let mut ph3 = [0usize; 3];
            let mut dur3 = [0.0f32; 3];
            let mut u3 = [0.0f32; 3];
            let mut s3 = [0.0f32; 3];
            let mut p3 = [0.0f32; 3];
            let mut intra3 = 0.0f32;
            let mut tot_w3 = 0.0f32;
            for (i, p) in gph.iter().enumerate() {
                let cl = assign3[i];
                cnt3[cl] += p.count;
                ph3[cl] += 1;
                dur3[cl] += p.dur;
                u3[cl] += p.upper * p.dur;
                s3[cl] += p.sustain * p.dur;
                p3[cl] += p.pan * p.dur;
                intra3 += dist2(p.feat, cen[cl]).sqrt() * p.dur;
                tot_w3 += p.dur;
            }
            let size_ok = (0..3).all(|c| cnt3[c] >= 18 && dur3[c] >= 3.5 && ph3[c] >= 2);
            if size_ok {
                let mu = [u3[0] / dur3[0], u3[1] / dur3[1], u3[2] / dur3[2]];
                let ms = [s3[0] / dur3[0], s3[1] / dur3[1], s3[2] / dur3[2]];
                let mp = [p3[0] / dur3[0], p3[1] / dur3[1], p3[2] / dur3[2]];
                let pairs = [(0usize, 1usize), (1, 2), (0, 2)];
                let min_inter = pairs.iter().map(|&(a, b)| dist2(cen[a], cen[b]).sqrt()).fold(f32::INFINITY, f32::min);
                let all_pairs_distinct = pairs.iter().all(|&(a, b)| {
                    (mp[a] - mp[b]).abs() >= 0.24 || (mu[a] - mu[b]).abs() >= 0.25 || (ms[a] - ms[b]).abs() >= 4.5
                });
                let mean_intra3 = intra3 / tot_w3.max(1e-6);
                if all_pairs_distinct && min_inter >= 2.2 && mean_intra3 <= min_inter * 0.45 {
                    let all_panned = pairs.iter().all(|&(a, b)| (mp[a] - mp[b]).abs() >= 0.24);
                    let mut cl_order = [0usize, 1, 2];
                    if all_panned {
                        cl_order.sort_by(|&a, &b| mp[a].total_cmp(&mp[b]));
                    } else {
                        cl_order.sort_by(|&a, &b| cnt3[b].cmp(&cnt3[a]));
                    }
                    let tag_for = |cl: usize| {
                        if cl == cl_order[0] {
                            SoloInstrument::Guitar1
                        } else if cl == cl_order[1] {
                            SoloInstrument::Guitar2
                        } else {
                            SoloInstrument::Guitar3
                        }
                    };
                    for (i, p) in gph.iter().enumerate() {
                        let tag = tag_for(assign3[i]);
                        for &idx in &p.indices {
                            if notes[idx].instrument == Some(SoloInstrument::Guitar) {
                                notes[idx].instrument = Some(tag);
                            }
                        }
                    }
                    for (ph, &inst) in phrases.iter().zip(phrase_inst) {
                        if inst != SoloInstrument::Guitar {
                            continue;
                        }
                        let leftover: Vec<usize> = ph.iter().copied().filter(|&idx| notes[idx].instrument == Some(SoloInstrument::Guitar)).collect();
                        if leftover.is_empty() {
                            continue;
                        }
                        let (mut su, mut sm, mut ss, mut sp) = (0.0f32, 0.0f32, 0.0f32, 0.0f32);
                        for &idx in &leftover {
                            su += timbres[idx].upper_ratio.min(3.0);
                            sm += timbres[idx].midi;
                            ss += timbres[idx].sustain_db_s.clamp(-18.0, 2.0);
                            sp += stereo_pans.get(idx).copied().unwrap_or(0.0);
                        }
                        let n = leftover.len() as f32;
                        let f = [(su / n) / 0.25, (sm / n) / 12.0, (ss / n) / 5.0, (sp / n) * 3.0];
                        let best_c = (0..3)
                            .min_by(|&a, &b| dist2(f, cen[a]).total_cmp(&dist2(f, cen[b])))
                            .unwrap_or(0);
                        let tag = tag_for(best_c);
                        for &idx in &leftover {
                            notes[idx].instrument = Some(tag);
                        }
                    }
                    return;
                }
            }
        }
    }

    let mut c0 = gph[lo_i].feat;
    let mut c1 = gph[hi_i].feat;
    let mut assign = vec![0usize; gph.len()];

    for _ in 0..10 {
        let mut changed = false;
        for (i, p) in gph.iter().enumerate() {
            let cl = if dist2(p.feat, c1) < dist2(p.feat, c0) { 1 } else { 0 };
            if assign[i] != cl {
                assign[i] = cl;
                changed = true;
            }
        }
        let mut s = [[0.0f32; 4]; 2];
        let mut w = [0.0f32; 2];
        for (i, p) in gph.iter().enumerate() {
            let cl = assign[i];
            let pw = p.dur.max(0.1);
            w[cl] += pw;
            for d in 0..4 {
                s[cl][d] += p.feat[d] * pw;
            }
        }
        if w[0] <= 0.0 || w[1] <= 0.0 {
            return;
        }
        for d in 0..4 {
            c0[d] = s[0][d] / w[0];
            c1[d] = s[1][d] / w[1];
        }
        if !changed {
            break;
        }
    }

    let mut cnt = [0usize; 2];
    let mut ph_cnt = [0usize; 2];
    let mut dur_c = [0.0f32; 2];
    let mut upper_c = [0.0f32; 2];
    let mut sustain_c = [0.0f32; 2];
    let mut pan_c = [0.0f32; 2];
    let mut intra = 0.0f32;
    let mut total_w = 0.0f32;
    for (i, p) in gph.iter().enumerate() {
        let cl = assign[i];
        cnt[cl] += p.count;
        ph_cnt[cl] += 1;
        dur_c[cl] += p.dur;
        upper_c[cl] += p.upper * p.dur;
        sustain_c[cl] += p.sustain * p.dur;
        pan_c[cl] += p.pan * p.dur;
        let cen = if cl == 0 { c0 } else { c1 };
        intra += dist2(p.feat, cen).sqrt() * p.dur;
        total_w += p.dur;
    }

    // Strict bimodal separation gate so a single guitarist playing across neck/dynamics never splits.
    if cnt[0] < 20 || cnt[1] < 20 || dur_c[0] < 4.0 || dur_c[1] < 4.0 || ph_cnt[0] < 2 || ph_cnt[1] < 2 {
        return;
    }
    let mean_u0 = upper_c[0] / dur_c[0];
    let mean_u1 = upper_c[1] / dur_c[1];
    let mean_s0 = sustain_c[0] / dur_c[0];
    let mean_s1 = sustain_c[1] / dur_c[1];
    let mean_p0 = pan_c[0] / dur_c[0];
    let mean_p1 = pan_c[1] / dur_c[1];
    let pan_gap = (mean_p1 - mean_p0).abs() >= 0.30;
    let timbre_gap = (mean_u1 - mean_u0).abs() >= 0.30 || (mean_s1 - mean_s0).abs() >= 5.5 || pan_gap;
    let inter = dist2(c0, c1).sqrt();
    let mean_intra = intra / total_w.max(1e-6);
    if !timbre_gap || inter < 2.4 || mean_intra > inter * 0.42 {
        return;
    }

    // Assign Guitar1 to the cluster with more notes (or left-panned cluster when stereo-separated).
    let g1_cluster = if pan_gap {
        if mean_p0 <= mean_p1 { 0 } else { 1 }
    } else if cnt[1] > cnt[0] {
        1
    } else {
        0
    };
    for (i, p) in gph.iter().enumerate() {
        let tag = if assign[i] == g1_cluster { SoloInstrument::Guitar1 } else { SoloInstrument::Guitar2 };
        for &idx in &p.indices {
            if notes[idx].instrument == Some(SoloInstrument::Guitar) {
                notes[idx].instrument = Some(tag);
            }
        }
    }
    // Fold any leftover Guitar notes (short phrases or tail sub-chunks) into the nearest of Guitar1 / Guitar2.
    for (ph, &inst) in phrases.iter().zip(phrase_inst) {
        if inst != SoloInstrument::Guitar {
            continue;
        }
        let leftover: Vec<usize> = ph.iter().copied().filter(|&idx| notes[idx].instrument == Some(SoloInstrument::Guitar)).collect();
        if leftover.is_empty() {
            continue;
        }
        let mut su = 0.0f32;
        let mut sm = 0.0f32;
        let mut ss = 0.0f32;
        let mut sp = 0.0f32;
        for &idx in &leftover {
            su += timbres[idx].upper_ratio.min(3.0);
            sm += timbres[idx].midi;
            ss += timbres[idx].sustain_db_s.clamp(-18.0, 2.0);
            sp += stereo_pans.get(idx).copied().unwrap_or(0.0);
        }
        let n = leftover.len() as f32;
        let f = [(su / n) / 0.25, (sm / n) / 12.0, (ss / n) / 5.0, (sp / n) * 3.0];
        let cl = if dist2(f, c1) < dist2(f, c0) { 1 } else { 0 };
        let tag = if cl == g1_cluster { SoloInstrument::Guitar1 } else { SoloInstrument::Guitar2 };
        for &idx in &leftover {
            notes[idx].instrument = Some(tag);
        }
    }
}

const ALL_SOLO_INSTRUMENTS: [SoloInstrument; 10] = [
    SoloInstrument::Guitar,
    SoloInstrument::Guitar1,
    SoloInstrument::Guitar2,
    SoloInstrument::Guitar3,
    SoloInstrument::Violin,
    SoloInstrument::Saxophone,
    SoloInstrument::Trumpet,
    SoloInstrument::Flute,
    SoloInstrument::Keys,
    SoloInstrument::Lead,
];

fn dominant_instrument(notes: &[Note], start: f64, end: f64) -> Option<SoloInstrument> {
    let mut totals: [(SoloInstrument, f64); 10] = ALL_SOLO_INSTRUMENTS.map(|i| (i, 0.0));
    for n in notes {
        if n.speech || n.start < start || n.start >= end {
            continue;
        }
        if let Some(inst) = n.instrument {
            let dur = (n.end - n.start).max(0.05);
            for slot in &mut totals {
                if slot.0 == inst {
                    slot.1 += dur;
                }
            }
        }
    }
    totals
        .into_iter()
        .filter(|(_, d)| *d > 0.0)
        .max_by(|a, b| a.1.partial_cmp(&b.1).unwrap_or(std::cmp::Ordering::Equal))
        .map(|(inst, _)| inst)
}

fn present_instruments(notes: &[Note]) -> Vec<SoloInstrument> {
    let mut counts: [(SoloInstrument, usize); 10] = ALL_SOLO_INSTRUMENTS.map(|i| (i, 0));
    for n in notes {
        if n.speech {
            continue;
        }
        if let Some(inst) = n.instrument {
            for slot in &mut counts {
                if slot.0 == inst {
                    slot.1 += 1;
                }
            }
        }
    }
    let mut out: Vec<(SoloInstrument, usize)> = counts.into_iter().filter(|(_, c)| *c > 0).collect();
    // Sort by note count descending, keeping Guitar / Guitar1 / Guitar2 / Guitar3 first on ties.
    let rank = |i: SoloInstrument| match i {
        SoloInstrument::Guitar => 0,
        SoloInstrument::Guitar1 => 1,
        SoloInstrument::Guitar2 => 2,
        SoloInstrument::Guitar3 => 3,
        _ => 4,
    };
    out.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| rank(a.0).cmp(&rank(b.0))));
    out.into_iter().map(|(i, _)| i).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::synth;

    const RATE: u32 = 22050;
    const E_MINOR: ScaleKey = ScaleKey { root: 4, minor: true };

    fn run(x: &[f32]) -> Melody {
        melody(x, RATE, &[], &AtomicBool::new(false)).unwrap()
    }

    /// (midi, start s, length s)
    fn ks_melody(notes: &[(i32, f32, f32)], amp: f32) -> Vec<f32> {
        let mut x = Vec::new();
        for (k, &(m, s, l)) in notes.iter().enumerate() {
            let p = synth::ks_pluck(synth::midi_hz(m as f32), l, RATE, amp, 99 + k as u32);
            synth::mix_at(&mut x, &p, (s * RATE as f32) as usize);
        }
        x
    }

    fn check(found: &[Note], truth: &[(i32, f32, f32)]) {
        assert_eq!(found.len(), truth.len(), "{found:?}");
        for (f, t) in found.iter().zip(truth) {
            assert!((f.midi - t.0).abs() <= 1, "pitch {f:?} vs {t:?}");
            assert!((f.start - t.1 as f64).abs() <= 0.04, "onset {f:?} vs {t:?}");
        }
    }

    fn e_minor_line() -> Vec<(i32, f32, f32)> {
        // E4 G4 A4 B4 D5 B4 A4 G4 E4 … at 0.3 s spacing.
        [64, 67, 69, 71, 74, 71, 69, 67, 64, 66, 67, 71]
            .iter()
            .enumerate()
            .map(|(i, &m)| (m, 0.3 + i as f32 * 0.3, 0.28))
            .collect()
    }

    #[test]
    fn plucked_melody_alone() {
        let truth = e_minor_line();
        let m = run(&ks_melody(&truth, 0.6));
        check(&m.notes, &truth);
    }

    #[test]
    fn plucked_melody_over_chords() {
        let truth = e_minor_line();
        let mut x = ks_melody(&truth, 0.6);
        // Em – C – D – Em pads, each chord tone at a quarter of the lead.
        let chords: [&[i32]; 4] = [&[52, 55, 59], &[48, 52, 55], &[50, 54, 57], &[52, 55, 59]];
        let mut pad = Vec::new();
        for c in chords {
            pad.extend(synth::chord_tone(c, 1.0, RATE, 0.0));
        }
        for v in pad.iter_mut() {
            *v *= 0.25;
        }
        synth::mix_at(&mut x, &pad, 0);
        let m = run(&x);
        check(&m.notes, &truth);
    }

    #[test]
    fn vibrato_is_one_note() {
        let x = synth::harmonic_tone(|t| 69.0 + 0.4 * (2.0 * std::f32::consts::PI * 5.5 * t).sin(), 1.5, RATE, 0.5);
        let m = run(&x);
        assert_eq!(m.notes.len(), 1, "{:?}", m.notes);
        assert_eq!(m.notes[0].midi, 69);
    }

    #[test]
    fn silence_and_noise_have_no_notes() {
        assert!(run(&vec![0.0; RATE as usize * 3]).notes.is_empty());
        let mut s: u32 = 5;
        let noise: Vec<f32> = (0..RATE * 3)
            .map(|_| {
                s = s.wrapping_mul(1664525).wrapping_add(1013904223);
                ((s >> 9) as f32 / (1u32 << 23) as f32 * 2.0 - 1.0) * 0.3
            })
            .collect();
        assert!(run(&noise).notes.is_empty(), "{:?}", run(&noise).notes);
    }

    #[test]
    fn speech_like_signal_is_no_solo() {
        // Talking never becomes a solo (its notes may stay: a speech label
        // only shades the lane) and is mostly labelled speech.
        let mut with_speech = 0;
        for seed in [777, 1234, 4242, 99, 31337] {
            let x = synth::speech_like(6.0, RATE, seed);
            let m = melody_in_key(&x, RATE, &[], Some(E_MINOR), &AtomicBool::new(false)).unwrap();
            assert!(m.sections.iter().all(|s| s.kind != "solo"), "seed {seed}: {:?}", m.sections);
            if m.sections.iter().any(|s| s.kind == "speech") {
                with_speech += 1;
            }
        }
        assert!(with_speech >= 3, "speech labelled in {with_speech} of 5");
    }

    /// Regression (review 7, finding 1): tenor, female and clause-paused
    /// talking never becomes a solo — the key/intonation gate stops it, in
    /// any key and without the speech label.
    #[test]
    fn higher_and_paused_speech_is_no_solo() {
        let keys = [E_MINOR, ScaleKey { root: 0, minor: false }, ScaleKey { root: 9, minor: true }];
        let kinds: [(&str, f32, f32, f32, f32); 4] = [
            ("tenor", 145.0, 80.0, 0.05, 0.1),
            ("female", 180.0, 90.0, 0.05, 0.1),
            ("paused mid", 165.0, 130.0, 0.28, 0.14),
            ("paused female", 233.0, 182.0, 0.28, 0.14),
        ];
        for (name, lo, span, glo, gspan) in kinds {
            for seed in [777u32, 1234, 31337, 404, 606, 909, 2222, 5, 17, 42] {
                let x = synth::speech_like_with(6.0, RATE, seed, lo, span, glo, gspan);
                for key in keys {
                    let m = melody_in_key(&x, RATE, &[], Some(key), &AtomicBool::new(false)).unwrap();
                    assert!(m.sections.iter().all(|s| s.kind != "solo"), "{name} seed {seed} {key:?}: {:?}", m.sections);
                }
            }
        }
    }

    /// Bent or vibrato note (MIDI path) with a plucked decay.
    fn shaped(path: impl Fn(f32) -> f32, secs: f32) -> Vec<f32> {
        let x = synth::harmonic_tone(path, secs, RATE, 0.5);
        x.iter().enumerate().map(|(i, v)| v * (-(i as f32 / RATE as f32) * 1.5).exp()).collect()
    }

    /// Regression (review 7, finding 2): blues solos with half-step bends
    /// and solos with expressive vibrato keep all notes and stay solos.
    #[test]
    fn bend_and_vibrato_solos_stay_solos() {
        let a_minor = ScaleKey { root: 9, minor: true };
        // A minor pentatonic licks, every second note bent up a half step.
        for (line, len) in [([69, 72, 74, 76, 74, 72, 69, 67], 0.25f32), ([69, 72, 74, 76, 74, 72, 69, 67], 0.45), ([52, 55, 57, 60, 57, 55, 52, 50], 0.45)] {
            let mut x = Vec::new();
            for (k, m) in line.iter().cycle().take(24).enumerate() {
                let m = *m as f32;
                let bend = k % 2 == 1;
                x.extend(shaped(move |t| if bend { m + 0.5 * (t / 0.08).min(1.0) } else { m }, len));
            }
            let mel = melody_in_key(&x, RATE, &[], Some(a_minor), &AtomicBool::new(false)).unwrap();
            assert!(mel.notes.len() >= 21, "{len}s {}: {} notes", line[0], mel.notes.len());
            if line[0] >= 60 {
                assert!(mel.sections.iter().any(|s| s.kind == "solo"), "{len}s: {:?}", mel.sections);
            }
        }
        // Mixed note lengths with vibrato at 4.5–5.5 Hz, any phase: ±0.55 st
        // on every note keeps all notes and is never speech; with ±0.35 st
        // it is also labelled a solo (with wide vibrato on every note the
        // intonation proof is not possible — notes stay, no solo label).
        let lens = [0.125f32, 0.25, 0.5, 0.125, 0.125, 0.25, 0.5, 0.25];
        let line = [64, 67, 69, 71, 74, 71, 69, 67];
        for depth in [0.55f32, 0.35] {
            for (seed, rate) in [(1u32, 4.5f32), (2, 5.5), (3, 5.0)] {
                let mut x = Vec::new();
                for k in 0..24 {
                    let m = line[k % 8] as f32;
                    let ph = (seed as f32 * 1.7 + k as f32 * 0.9) % std::f32::consts::TAU;
                    x.extend(shaped(move |t| m + depth * (std::f32::consts::TAU * rate * t + ph).sin(), lens[k % 8]));
                }
                let mel = melody_in_key(&x, RATE, &[], Some(E_MINOR), &AtomicBool::new(false)).unwrap();
                assert!(mel.notes.len() >= 20, "±{depth} seed {seed}: {} notes", mel.notes.len());
                assert!(mel.sections.iter().all(|s| s.kind != "speech"), "±{depth} seed {seed}: {:?}", mel.sections);
                if depth < 0.4 {
                    assert!(mel.sections.iter().any(|s| s.kind == "solo"), "±{depth} seed {seed}: {:?}", mel.sections);
                }
            }
        }
    }

    /// Regression (review 7, finding 3): a gentle vibrato run is not
    /// labelled speech because of two merged steps.
    #[test]
    fn gentle_vibrato_run_is_not_speech() {
        let line = [45, 47, 48, 50, 52, 50, 48, 47];
        let mut x = Vec::new();
        for k in 0..16 {
            let m = line[k % 8] as f32;
            x.extend(synth::harmonic_tone(move |t| m + 0.35 * (std::f32::consts::TAU * 5.0 * t).sin(), 0.2, RATE, 0.5));
        }
        let mel = run(&x);
        assert!(mel.sections.iter().all(|s| s.kind != "speech"), "{:?}", mel.sections);
        assert!(mel.notes.len() >= 13, "{} notes", mel.notes.len());
    }



    #[test]
    fn solo_section_found_and_sections_cover_the_track() {
        let truth: Vec<(i32, f32, f32)> = (0..20).map(|i| ([64, 67, 69, 71][i % 4], 2.0 + i as f32 * 0.25, 0.24)).collect();
        let mut x = ks_melody(&truth, 0.6);
        x.resize(RATE as usize * 10, 0.0);
        let beats: Vec<f64> = (0..20).map(|i| i as f64 * 0.5).collect();
        let m = melody(&x, RATE, &beats, &AtomicBool::new(false)).unwrap();
        let solo: Vec<&Section> = m.sections.iter().filter(|s| s.kind == "solo").collect();
        assert_eq!(solo.len(), 1, "{:?}", m.sections);
        assert!((solo[0].start - 2.0).abs() < 0.1 && (solo[0].end - 7.0).abs() < 0.2, "{solo:?}");
        assert_eq!(m.sections[0].start, 0.0);
        assert_eq!(m.sections.last().unwrap().end, 10.0);
        for w in m.sections.windows(2) {
            assert_eq!(w[0].end, w[1].start, "contiguous");
            assert_ne!(w[0].kind, w[1].kind, "merged");
        }
        assert!(m.sections.iter().all(|s| s.end - s.start >= 0.05), "{:?}", m.sections);
    }

    #[test]
    fn speech_rule() {
        let f = |cents, glide, frames, midi, drift| NoteFeat { cents, glide, frames, midi, drift, swell: false, grid: 0.9, slope: 0.0 };
        // Off-grid, gliding, short, low syllables → speech.
        assert!(is_speech(&[f(30.0, true, 7, 50.0, 1.5), f(-25.0, false, 6, 48.0, 1.5), f(40.0, true, 9, 51.0, 1.5)]));
        // In-tune stable notes → music, even with vibrato and low.
        assert!(!is_speech(&[f(5.0, false, 15, 52.0, 0.4), f(-8.0, false, 12, 50.0, 0.4), f(3.0, true, 20, 53.0, 0.3)]));
    }

    /// Regression: the lowest (E2) and highest (E6) notes are found at their
    /// own octave (they sat on / beyond the grid edge).
    #[test]
    fn grid_edges_e2_and_e6() {
        for m in [40.0f32, 88.0] {
            let x = synth::harmonic_tone(|_| m, 1.0, RATE, 0.5);
            let notes = run(&x).notes;
            assert_eq!(notes.len(), 1, "midi {m}: {notes:?}");
            assert_eq!(notes[0].midi, m as i32, "midi {m}: {notes:?}");
        }
        // A plucked open low E is found at its own octave, soon after the
        // bright (nearly white) attack has settled.
        let x = synth::ks_pluck(synth::midi_hz(40.0), 1.0, RATE, 0.6, 7);
        let notes = run(&x).notes;
        assert!(notes.len() == 1 && notes[0].midi == 40 && notes[0].start < 0.25, "{notes:?}");
    }

    /// Regression: in-tune notes with vibrato are music, not speech — short
    /// or long, high or low, alone or in a phrase.
    #[test]
    fn vibrato_notes_are_not_speech() {
        let vib = |m: f32, depth: f32| move |t: f32| m + depth * (2.0 * std::f32::consts::PI * 5.5 * t).sin();
        let cases: Vec<(f32, f32)> = [0.3f32, 0.5, 0.8, 1.0, 1.2]
            .iter()
            .map(|d| (69.0, *d))
            .chain([45.0f32, 52.0].iter().flat_map(|m| [0.3f32, 0.7, 1.2, 2.0].map(|d| (*m, d))))
            .collect();
        for (m, d) in cases {
            let x = synth::harmonic_tone(vib(m, 0.4), d, RATE, 0.5);
            let mel = run(&x);
            assert_eq!(mel.notes.len(), 1, "midi {m} {d}s: {:?}", mel.notes);
            assert!(mel.sections.iter().all(|s| s.kind != "speech"), "midi {m} {d}s: {:?}", mel.sections);
        }
        for m in [45.0f32, 52.0, 64.0] {
            let mut x = Vec::new();
            for (k, step) in [0.0f32, 2.0, 4.0, 5.0].iter().enumerate() {
                let tone = synth::harmonic_tone(vib(m + step, 0.45), 0.5, RATE, 0.5);
                synth::mix_at(&mut x, &tone, (k as f32 * 0.5 * RATE as f32) as usize);
            }
            let mel = run(&x);
            assert_eq!(mel.notes.len(), 4, "phrase at {m}: {:?}", mel.notes);
            assert!(mel.sections.iter().all(|s| s.kind != "speech"), "phrase at {m}: {:?}", mel.sections);
        }
    }

    fn note(start: f64, end: f64) -> Note {
        Note { start, end, midi: 64, cents: 0.0, velocity: 0.5, confidence: 0.8, instrument: None, speech: false, bent: false, base: 64 }
    }

    fn inside(n: &Note, s: &Section) -> bool {
        n.start >= s.start && n.start < s.end
    }

    /// Regression: speech sections never bridge kept notes, and a solo run
    /// is broken by talking in between (no notes inside `speech`).
    #[test]
    fn sections_keep_notes_out_of_speech() {
        // Speech – one kept note – speech, less than 1 s apart.
        let notes = vec![note(2.546, 2.826)];
        let speech = vec![(0.086, 2.27), (3.12, 5.15)];
        let secs = sections(&notes, &speech, &[], 7.0, Some(E_MINOR), 4);
        for s in secs.iter().filter(|s| s.kind == "speech") {
            assert!(!notes.iter().any(|n| inside(n, s)), "{secs:?}");
        }
        assert_eq!(secs.iter().filter(|s| s.kind == "speech").count(), 2, "{secs:?}");
        // A long lead line with talking in the middle and slow beats (gap 1.5 s).
        let mut notes = Vec::new();
        let mut t = 0.0;
        while t < 26.0 {
            if !(5.9..7.3).contains(&t) {
                notes.push(note(t, t + 0.25));
            }
            t += 0.3;
        }
        let beats: Vec<f64> = (0..20).map(|i| i as f64 * 1.5).collect();
        let speech = vec![(6.0, 7.2)];
        let secs = sections(&notes, &speech, &beats, 26.0, Some(E_MINOR), 4);
        let sp: Vec<&Section> = secs.iter().filter(|s| s.kind == "speech").collect();
        assert_eq!(sp.len(), 1, "{secs:?}");
        assert!((sp[0].start - 6.0).abs() < 0.01 && (sp[0].end - 7.2).abs() < 0.01, "{secs:?}");
        for s in &sp {
            assert!(!notes.iter().any(|n| inside(n, s)), "{secs:?}");
        }
        assert!(secs.iter().any(|s| s.kind == "solo" && s.start >= 7.2), "{secs:?}");
    }

    /// Regression: one non-finite sample must not disable the onset
    /// splitting for the whole track (repeated notes on one pitch are only
    /// split by onsets).
    #[test]
    fn non_finite_sample_keeps_onsets() {
        // Re-attacked held notes on one pitch: only the onsets split them.
        let mut x = Vec::new();
        for _ in 0..4 {
            x.extend(synth::harmonic_tone(|_| 64.0, 0.5, RATE, 0.5));
        }
        let clean = run(&x).notes.len();
        assert_eq!(clean, 4, "{:?}", run(&x).notes);
        // In different STFT frames (a NaN in the same frame masks the Inf).
        x[RATE as usize / 10] = f32::INFINITY;
        x[RATE as usize] = f32::NAN;
        assert_eq!(run(&x).notes.len(), 4);
    }


    /// Plucked-like tone with decaying partials (1, 0.5, 0.35, 0.25, 0.18).
    fn lead_tone(m: f32, secs: f32) -> Vec<f32> {
        let n = (secs * RATE as f32) as usize;
        let f = synth::midi_hz(m);
        let amps = [1.0f32, 0.5, 0.35, 0.25, 0.18];
        (0..n)
            .map(|i| {
                let t = i as f32 / RATE as f32;
                let env = (-t * 2.5).exp() * (t / 0.005).min(1.0);
                amps.iter().enumerate().map(|(h, a)| a * (2.0 * std::f32::consts::PI * f * (h + 1) as f32 * t).sin()).sum::<f32>() * 0.25 * env
            })
            .collect()
    }

    /// Regression (octave drops): a lead line over a rich low accompaniment
    /// that doubles it an octave below is found at its own octave.
    #[test]
    fn no_octave_drop_over_low_accompaniment() {
        let line = [60, 62, 64, 65, 67, 65, 64, 62, 60];
        let mut x = Vec::new();
        for (k, m) in line.iter().enumerate() {
            synth::mix_at(&mut x, &lead_tone(*m as f32, 0.4), (k as f32 * 0.4 * RATE as f32) as usize);
        }
        // A rich bass doubling each note an octave below, with the peak
        // ratios measured in the Lotus Feet lesson (C3 44 under C4 65, a
        // weak own 3rd harmonic): the low note's harmonic sum (its own
        // fundamental + the melody as its 2nd harmonic) beat the melody.
        for (k, m) in line.iter().enumerate() {
            let f = synth::midi_hz((m - 12) as f32);
            let low: Vec<f32> = (0..(0.4 * RATE as f32) as usize)
                .map(|i| {
                    let t = i as f32 / RATE as f32;
                    let w = 2.0 * std::f32::consts::PI * f * t;
                    let env = (-t * 2.5).exp() * (t / 0.005).min(1.0);
                    env * (0.17 * w.sin() + 0.06 * (3.0 * w).sin())
                })
                .collect();
            synth::mix_at(&mut x, &low, (k as f32 * 0.4 * RATE as f32) as usize);
        }
        let notes = run(&x).notes;
        assert_eq!(notes.len(), line.len(), "{notes:?}");
        for (n, m) in notes.iter().zip(line) {
            assert_eq!(n.midi, m, "{notes:?}");
        }
    }

    #[test]
    fn octave_continuity_inside_a_phrase() {
        let mk = |ms: &[i32]| ms.iter().enumerate().map(|(i, m)| Note { midi: *m, ..note(i as f64 * 0.3, i as f64 * 0.3 + 0.25) }).collect::<Vec<_>>();
        // C3 between B4 and C5 (the Lotus Feet solo 3 case) → C5.
        let mut ph = mk(&[71, 48, 72, 71]);
        octave_continuity(&mut ph);
        assert_eq!(ph.iter().map(|n| n.midi).collect::<Vec<_>>(), vec![71, 72, 72, 71]);
        // A real leap that is not an octave error stays.
        let mut ph = mk(&[64, 55, 64]);
        octave_continuity(&mut ph);
        assert_eq!(ph[1].midi, 55);
    }

    /// Regression (Lotus Feet ~108.6 s): the low note sits 0.28 s from its
    /// neighbours (another phrase), still corrected; far neighbours are not.
    #[test]
    fn octave_continuity_across_short_gaps() {
        let mut ns = vec![
            Note { midi: 71, ..note(108.01, 108.29) },
            Note { midi: 48, ..note(108.57, 108.85) },
            Note { midi: 72, ..note(109.13, 109.27) },
        ];
        octave_continuity(&mut ns);
        assert_eq!(ns[1].midi, 72);
        let mut far = vec![note(0.0, 0.2), Note { midi: 40, ..note(1.5, 1.7) }, note(3.0, 3.2)];
        octave_continuity(&mut far);
        assert_eq!(far[1].midi, 40);
    }

    /// A run of low notes (bass line / chord roots) is not a solo.
    #[test]
    fn low_runs_are_not_solos() {
        let low: Vec<Note> = (0..20).map(|i| Note { midi: 40 + (i % 3) * 3, ..note(i as f64 * 0.3, i as f64 * 0.3 + 0.25) }).collect();
        let secs = sections(&low, &[], &[], 8.0, Some(E_MINOR), 4);
        assert!(secs.iter().all(|s| s.kind != "solo"), "{secs:?}");
        let high: Vec<Note> = (0..20).map(|i| Note { midi: 64 + (i % 3) * 3, ..note(i as f64 * 0.3, i as f64 * 0.3 + 0.25) }).collect();
        assert!(sections(&high, &[], &[], 8.0, Some(E_MINOR), 4).iter().any(|s| s.kind == "solo"));
    }

    /// Tone with given partial amplitudes (h1, h2, …) and a plucked decay.
    fn partials(m: f32, secs: f32, amps: &[f32], decay: f32) -> Vec<f32> {
        let n = (secs * RATE as f32) as usize;
        let f = synth::midi_hz(m);
        (0..n)
            .map(|i| {
                let t = i as f32 / RATE as f32;
                let env = (-t * decay).exp() * (t / 0.005).min(1.0) * ((secs - t) / 0.005).clamp(0.0, 1.0);
                amps.iter().enumerate().map(|(h, a)| a * (2.0 * std::f32::consts::PI * f * (h + 1) as f32 * t).sin()).sum::<f32>() * 0.2 * env
            })
            .collect()
    }

    fn sequence(ms: &[i32], len: f32, amps: &[f32], decay: f32) -> Vec<f32> {
        let mut x = Vec::new();
        for m in ms {
            x.extend(partials(*m as f32, len, amps, decay));
        }
        x
    }

    /// Regression (review 5, finding 1): a fast legato run (16ths at
    /// 120 BPM, 125 ms per note, no gaps) stays notes and a solo, high and
    /// low; also 8ths in the low register.
    #[test]
    fn fast_legato_runs_are_music() {
        let warm = [1.0f32, 0.5, 0.3, 0.2];
        let high: Vec<i32> = [64, 67, 69, 71, 74, 71, 69, 67].repeat(3);
        let low: Vec<i32> = [45, 47, 48, 50, 52, 50, 48, 47].repeat(3);
        for (ms, len) in [(&high, 0.125f32), (&low, 0.125), (&low, 0.25)] {
            let x = sequence(ms, len, &warm, 1.0);
            let mel = run(&x);
            assert!(mel.sections.iter().all(|s| s.kind != "speech"), "{len}s {:?}: {:?}", ms[0], mel.sections);
            assert!(mel.notes.len() as f32 >= 0.8 * ms.len() as f32, "{len}s {}: {} notes", ms[0], mel.notes.len());
            let ok = mel.notes.iter().filter(|n| ms.contains(&n.midi)).count();
            assert!(ok as f32 >= 0.8 * mel.notes.len() as f32, "{len}s: {:?}", mel.notes);
        }
    }

    /// Regression (review 5, finding 2): bright notes (2nd harmonic 1.5× the
    /// fundamental, strong odd harmonics) keep their octave — single notes,
    /// and a walking bass line, which then is no solo either.
    #[test]
    fn bright_notes_keep_their_octave() {
        let bright = [0.65f32, 1.0, 0.55, 0.4, 0.3, 0.2];
        for m in [45, 48, 52, 60, 64, 69] {
            let x = partials(m as f32, 1.0, &bright, 2.5);
            let notes = run(&x).notes;
            assert!(!notes.is_empty() && notes.iter().all(|n| n.midi == m), "midi {m}: {notes:?}");
        }
        let line: Vec<i32> = [40, 43, 45, 47, 48, 47, 45, 43].repeat(3);
        let x = sequence(&line, 0.35, &bright, 2.5);
        let mel = run(&x);
        let ok = mel.notes.iter().filter(|n| line.contains(&n.midi)).count();
        assert!(ok as f32 >= 0.9 * mel.notes.len() as f32, "{:?}", mel.notes);
        assert!(mel.sections.iter().all(|s| s.kind != "solo"), "{:?}", mel.sections);
    }

    /// Regression (review 5, finding 3): an octave-alternating riff survives.
    #[test]
    fn alternating_octave_riff_survives() {
        let riff: Vec<Note> = [52, 64, 52, 64, 52, 64, 52, 64]
            .iter()
            .enumerate()
            .map(|(i, m)| Note { midi: *m, ..note(i as f64 * 0.3, i as f64 * 0.3 + 0.15) })
            .collect();
        let mut r = riff.clone();
        octave_continuity(&mut r);
        assert_eq!(r.iter().map(|n| n.midi).collect::<Vec<_>>(), riff.iter().map(|n| n.midi).collect::<Vec<_>>());
    }

    /// Regression (review 6, finding 1): a riff or solo played right after /
    /// between talking (0.5 s gaps) survives as notes, and a solo stays a solo.
    #[test]
    fn riff_and_solo_next_to_talking_survive() {
        let warm = [1.0f32, 0.5, 0.3, 0.2];
        let riff: Vec<i32> = [45, 47, 48, 50, 52, 50, 48, 47].repeat(8);
        let solo: Vec<i32> = [64, 67, 69, 71, 74, 71, 69, 67].repeat(6);
        for (ms, want_solo) in [(&riff, false), (&solo, true)] {
            let gap = vec![0.0f32; RATE as usize / 2];
            let mut x = synth::speech_like(3.0, RATE, 777);
            x.extend(&gap);
            let start = x.len() as f64 / RATE as f64;
            x.extend(sequence(ms, 0.15, &warm, 1.0));
            let end = x.len() as f64 / RATE as f64;
            x.extend(&gap);
            x.extend(synth::speech_like(3.0, RATE, 1234));
            let mel = run(&x);
            let inside = mel.notes.iter().filter(|n| n.start >= start - 0.05 && n.start < end).count();
            assert!(inside as f32 >= 0.9 * ms.len() as f32, "{} of {} notes", inside, ms.len());
            if want_solo {
                assert!(mel.sections.iter().any(|s| s.kind == "solo" && s.start < start + 1.0 && s.end > end - 1.0), "{:?}", mel.sections);
            }
            assert!(mel.sections.iter().all(|s| s.kind != "speech" || s.end <= start + 0.05 || s.start >= end - 0.05), "{:?}", mel.sections);
        }
    }

    /// Regression (review 6, finding 2): runs with ~1 cycle of vibrato per
    /// note (140–200 ms at 5–6 Hz) stay music.
    #[test]
    fn one_cycle_vibrato_runs_stay_music() {
        for (base, len) in [(45.0f32, 0.18f32), (52.0, 0.18), (64.0, 0.16), (45.0, 0.15)] {
            let steps = [0.0f32, 2.0, 3.0, 5.0, 7.0, 5.0, 3.0, 2.0];
            let mut x = Vec::new();
            for k in 0..16 {
                let m = base + steps[k % 8];
                x.extend(synth::harmonic_tone(move |t| m + 0.45 * (2.0 * std::f32::consts::PI * 5.5 * t).sin(), len, RATE, 0.5));
            }
            let mel = run(&x);
            assert!(mel.sections.iter().all(|s| s.kind != "speech"), "{base} {len}: {:?}", mel.sections);
            assert!(mel.notes.len() >= 13, "{base} {len}: {} notes", mel.notes.len());
        }
    }

    /// Regression (review 6, finding 4): moving octave riffs survive.
    #[test]
    fn moving_octave_riffs_survive() {
        for ms in [[52, 64, 54, 66, 55, 67, 57, 69], [45, 57, 45, 57, 48, 60, 50, 62]] {
            let notes: Vec<Note> = ms.iter().enumerate().map(|(i, m)| Note { midi: *m, ..note(i as f64 * 0.3, i as f64 * 0.3 + 0.15) }).collect();
            let mut r = notes.clone();
            octave_continuity(&mut r);
            assert_eq!(r.iter().map(|n| n.midi).collect::<Vec<_>>(), ms.to_vec());
        }
        // An isolated octave error is still fixed.
        let mut r: Vec<Note> = [64, 67, 57, 71, 74].iter().enumerate().map(|(i, m)| Note { midi: *m, ..note(i as f64 * 0.3, i as f64 * 0.3 + 0.15) }).collect();
        octave_continuity(&mut r);
        assert_eq!(r[2].midi, 69);
    }

    #[test]
    fn solo_instruments_classify_timbres_and_dual_guitars() {
        let mk_tb = |midi: f32, dur: f32, atk: f32, sus: f32, tilt: f32, upper: f32, h1: f32, h23: f32, vib: f32, swell: bool| NoteTimbre {
            midi,
            dur_s: dur,
            weight: dur.sqrt(),
            attack_ms: atk,
            sustain_db_s: sus,
            tilt_drop_db: tilt,
            upper_ratio: upper,
            h1_share: h1,
            h2_h3_share: h23,
            vib_score: vib,
            grid: 0.9,
            attacked: atk <= 25.0,
            swell,
            bent: false,
        };

        // 1. Violin + Guitar song
        let mut notes = Vec::new();
        let mut timbres = Vec::new();
        for i in 0..24 {
            let t = i as f64 * 0.30;
            notes.push(Note { midi: 52 + (i % 5), ..note(t, t + 0.25) });
            timbres.push(mk_tb((52 + (i % 5)) as f32, 0.25, 10.0, -10.0, 6.5, 0.35, 0.40, 0.38, 0.05, false));
        }
        for i in 0..24 {
            let t = 10.0 + i as f64 * 0.30;
            notes.push(Note { midi: 76 + (i % 5), ..note(t, t + 0.25) });
            timbres.push(mk_tb((76 + (i % 5)) as f32, 0.25, 70.0, -1.2, 0.8, 0.45, 0.35, 0.35, 0.48, true));
        }
        classify_solo_instruments(&mut notes, &timbres);
        assert_eq!(notes[0].instrument, Some(SoloInstrument::Guitar));
        assert_eq!(notes[30].instrument, Some(SoloInstrument::Violin));
        assert_eq!(present_instruments(&notes), vec![SoloInstrument::Guitar, SoloInstrument::Violin]);

        // 2. Saxophone, Trumpet & Flute song
        let mut winds = Vec::new();
        let mut wtb = Vec::new();
        for i in 0..22 {
            let t = i as f64 * 0.30;
            winds.push(Note { midi: 60 + (i % 5), ..note(t, t + 0.25) });
            wtb.push(mk_tb((60 + (i % 5)) as f32, 0.25, 42.0, -1.5, 0.5, 0.42, 0.34, 0.54, 0.35, false));
        }
        for i in 0..22 {
            let t = 10.0 + i as f64 * 0.30;
            winds.push(Note { midi: 69 + (i % 5), ..note(t, t + 0.25) });
            wtb.push(mk_tb((69 + (i % 5)) as f32, 0.25, 28.0, -1.0, -1.5, 1.15, 0.24, 0.34, 0.15, false));
        }
        for i in 0..22 {
            let t = 20.0 + i as f64 * 0.30;
            winds.push(Note { midi: 74 + (i % 5), ..note(t, t + 0.25) });
            wtb.push(mk_tb((74 + (i % 5)) as f32, 0.25, 45.0, -1.5, 0.5, 0.12, 0.74, 0.20, 0.25, true));
        }
        classify_solo_instruments(&mut winds, &wtb);
        assert_eq!(winds[5].instrument, Some(SoloInstrument::Saxophone));
        assert_eq!(winds[28].instrument, Some(SoloInstrument::Trumpet));
        assert_eq!(winds[50].instrument, Some(SoloInstrument::Flute));

        // 3. Two contrasting guitars (warm low acoustic vs bright high lead) split into Guitar1 + Guitar2.
        let mut dual = Vec::new();
        let mut dtb = Vec::new();
        for ph in 0..3 {
            for i in 0..10 {
                let t = ph as f64 * 5.0 + i as f64 * 0.28;
                dual.push(Note { midi: 45 + (i % 5), ..note(t, t + 0.24) });
                dtb.push(mk_tb((45 + (i % 5)) as f32, 0.24, 10.0, -12.0, 7.0, 0.18, 0.48, 0.36, 0.04, false));
            }
        }
        for ph in 0..3 {
            for i in 0..10 {
                let t = 20.0 + ph as f64 * 5.0 + i as f64 * 0.28;
                dual.push(Note { midi: 66 + (i % 5), ..note(t, t + 0.24) });
                dtb.push(mk_tb((66 + (i % 5)) as f32, 0.24, 12.0, -6.5, 6.2, 0.85, 0.28, 0.34, 0.06, false));
            }
        }
        classify_solo_instruments(&mut dual, &dtb);
        let insts = present_instruments(&dual);
        assert!(insts.contains(&SoloInstrument::Guitar1) && insts.contains(&SoloInstrument::Guitar2), "{insts:?}");
        assert!(!insts.contains(&SoloInstrument::Guitar3), "dual guitar must not split into 3: {insts:?}");

        // 4. Three L/C/R stereo-panned guitars (trio) split cleanly into Guitar1 + Guitar2 + Guitar3.
        let mut trio = Vec::new();
        let mut ttb = Vec::new();
        let mut tpans = Vec::new();
        let configs = [
            (-0.75f32, 46i32, 0.22f32), // Left guitar
            (0.00f32, 57i32, 0.52f32),  // Center guitar
            (0.75f32, 68i32, 0.85f32),  // Right guitar
        ];
        for (gi, &(pan, base_m, upper)) in configs.iter().enumerate() {
            for ph in 0..3 {
                for i in 0..10 {
                    let t = (gi * 3 + ph) as f64 * 5.0 + i as f64 * 0.25;
                    trio.push(Note { midi: base_m + (i % 5), ..note(t, t + 0.22) });
                    ttb.push(mk_tb((base_m + (i % 5)) as f32, 0.22, 11.0, -10.0, 6.5, upper, 0.40, 0.35, 0.05, false));
                    tpans.push(pan);
                }
            }
        }
        classify_solo_instruments_with_context(&mut trio, &ttb, None, &tpans);
        let tinsts = present_instruments(&trio);
        assert!(
            tinsts.contains(&SoloInstrument::Guitar1)
                && tinsts.contains(&SoloInstrument::Guitar2)
                && tinsts.contains(&SoloInstrument::Guitar3),
            "expected triple guitar split, got {tinsts:?}"
        );
    }

    #[test]
    fn duet_recovers_violin_over_simultaneous_guitar_chords() {
        let rate = 22050u32;
        let r = rate as f32;
        let total_s = 14.0f32;
        let mut x = vec![0.0f32; (total_s * r) as usize];

        let add_bowed = |buf: &mut [f32], t0: f32, dur: f32, midi: f32, amp: f32| {
            let f0 = 440.0 * 2.0f32.powf((midi - 69.0) / 12.0);
            let a = (t0 * r) as usize;
            let b = ((t0 + dur) * r).min(buf.len() as f32) as usize;
            let mut phase = 0.0f32;
            for (i, sample) in buf[a..b].iter_mut().enumerate() {
                let t = i as f32 / r;
                let atk = (t / 0.08).min(1.0);
                let rel = ((dur - t) / 0.04).clamp(0.0, 1.0);
                let env = atk * rel;
                let vib = 1.0 + 0.008 * (std::f32::consts::TAU * 5.8 * t).sin();
                phase += std::f32::consts::TAU * f0 * vib / r;
                let mut s = 0.0f32;
                for h in 1..=5 {
                    let hf = h as f32;
                    s += (phase * hf).sin() / hf.powf(0.9);
                }
                *sample += amp * env * s * 0.45;
            }
        };

        let add_plucked = |buf: &mut [f32], t0: f32, dur: f32, midi: f32, amp: f32| {
            let f0 = 440.0 * 2.0f32.powf((midi - 69.0) / 12.0);
            let a = (t0 * r) as usize;
            let b = ((t0 + dur) * r).min(buf.len() as f32) as usize;
            for (i, sample) in buf[a..b].iter_mut().enumerate() {
                let t = i as f32 / r;
                let atk = (t / 0.005).min(1.0);
                let mut s = 0.0f32;
                for h in 1..=4 {
                    let hf = h as f32;
                    let decay = (-(2.5 + 1.8 * hf) * t).exp();
                    s += (std::f32::consts::TAU * f0 * hf * t).sin() * decay / hf;
                }
                *sample += amp * atk * s * 0.5;
            }
        };

        // 0.2..8.6s: clear solo bowed violin phrase (21 notes in high register so primary pass confirms Violin).
        let solo_pitches = [76.0, 79.0, 81.0, 79.0, 76.0, 74.0, 76.0];
        for i in 0..21 {
            let t0 = 0.2 + i as f32 * 0.40;
            add_bowed(&mut x, t0, 0.34, solo_pitches[i % solo_pitches.len()], 0.45);
        }

        // 9.0..13.0s: simultaneous low Guitar chord (E2=40, B2=47, E3=52) + bowed Violin melody (G4=67, E4=64, B4=71, D4=62).
        let duet_violin = [(9.0, 67.0), (10.0, 64.0), (11.0, 71.0), (12.0, 62.0)];
        for &(t0, vm) in &duet_violin {
            add_plucked(&mut x, t0, 0.95, 40.0, 0.50);
            add_plucked(&mut x, t0, 0.95, 47.0, 0.42);
            add_plucked(&mut x, t0, 0.95, 52.0, 0.45);
            add_bowed(&mut x, t0 + 0.04, 0.86, vm, 0.42);
        }

        let tr = transcribe(&x, rate, &AtomicBool::new(false)).expect("transcribe");
        let duet_v: Vec<i32> = tr
            .notes
            .iter()
            .filter(|n| n.start >= 8.8 && n.end <= 13.5 && n.instrument == Some(SoloInstrument::Violin))
            .map(|n| n.midi)
            .collect();
        assert!(
            duet_v.len() >= 3,
            "expected violin notes recovered over simultaneous guitar chords, got {duet_v:?} (all notes in duet: {:?})",
            tr.notes.iter().filter(|n| n.start >= 8.8).collect::<Vec<_>>()
        );
    }

    #[test]
    fn keys_accompaniment_is_recovered_under_simultaneous_lead_solo() {
        // Verify that recover_keys_accompaniment strips a louder lead voice's partials and
        // extracts simultaneous mid-register piano notes without duplicating existing Keys notes.
        let rate = 22_050u32;
        let n_frames = 350usize; // ~4.0 s
        let table = spread_table();
        let midi_hz = |m: f32| 440.0 * 2.0f32.powf((m - 69.0) / 12.0);
        let mut all_peaks: Vec<Vec<Peak>> = Vec::with_capacity(n_frames);
        let louds = vec![0.8f32; n_frames];
        let fluxes = vec![0.1f32; n_frames];
        for i in 0..n_frames {
            let t = (i * HOP + N / 2) as f64 / rate as f64;
            let mut pks = Vec::new();
            if (1.0..=3.4).contains(&t) {
                // Loud Saxophone lead at F5 (MIDI 77)
                let f_sax = midi_hz(77.0);
                for k in 1..=5 {
                    pks.push(Peak { freq: f_sax * k as f32, amp: 1.0 / k as f32 });
                }
                // Simultaneous Piano comping underneath: Bb3 (58) then Eb4 (63) then Bb3 (58)
                let piano_m = if t < 1.8 { 58.0 } else if t < 2.6 { 63.0 } else { 58.0 };
                let f_key = midi_hz(piano_m);
                for k in 1..=5 {
                    pks.push(Peak { freq: f_key * k as f32, amp: 0.55 / k as f32 });
                }
            }
            all_peaks.push(pks);
        }
        // Seed primary notes: one Keys note at 0.2..0.9s + Saxophone lead over 1.0..3.4s.
        let mut notes = vec![
            Note { start: 0.2, end: 0.9, midi: 58, cents: 0.0, velocity: 0.8, confidence: 0.8, instrument: Some(SoloInstrument::Keys), speech: false, base: 58, bent: false },
            Note { start: 1.0, end: 3.4, midi: 77, cents: 0.0, velocity: 0.9, confidence: 0.9, instrument: Some(SoloInstrument::Saxophone), speech: false, base: 77, bent: false },
        ];
        recover_keys_accompaniment(&mut notes, &all_peaks, &louds, &fluxes, 0.0, &table, rate, 0.8, 0.1, 1.0, &AtomicBool::new(false));
        let rec_keys: Vec<i32> = notes
            .iter()
            .filter(|n| n.start >= 0.95 && n.instrument == Some(SoloInstrument::Keys))
            .map(|n| n.midi)
            .collect();
        assert!(rec_keys.contains(&58) && rec_keys.contains(&63), "expected Bb3 (58) and Eb4 (63) Keys notes recovered under Saxophone solo, got {rec_keys:?}");
    }
}
