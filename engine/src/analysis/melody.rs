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
use serde::Serialize;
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

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct Note {
    pub start: f64,
    pub end: f64,
    pub midi: i32,
    pub cents: f64,
    pub velocity: f64,
    pub confidence: f64,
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
}

#[derive(Clone, Debug, Serialize, PartialEq, Default)]
pub struct Melody {
    pub notes: Vec<Note>,
    pub sections: Vec<Section>,
}

fn r3(x: f64) -> f64 {
    (x * 1000.0).round() / 1000.0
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
    out.iter_mut().for_each(|v| *v = 0.0);
    for p in peaks {
        let w = p.amp.sqrt();
        let m1 = 69.0 + 12.0 * (p.freq / 440.0).log2() - tuning;
        for h in 1..=HARMONICS {
            // Harmonic weights 1, 0.8, 0.64, … (h2 lighter than h1, or the
            // octave below — which collects h2, h4, … — would win).
            let wh = 0.8f32.powi(h as i32 - 1);
            let m = m1 - 12.0 * (h as f32).log2();
            if (MIDI_LO - 0.5..=MIDI_HI + 0.5).contains(&m) {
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
pub fn melody_in_key(x: &[f32], rate: u32, beats: &[f64], key: Option<ScaleKey>, cancel: &AtomicBool) -> EResult<Melody> {
    let t = transcribe(x, rate, cancel)?;
    Ok(t.with_sections(beats, key))
}

/// Notes and talking parts, before the sections (which need the beats).
pub struct Transcription {
    notes: Vec<Note>,
    speech: Vec<(f64, f64)>,
    duration: f64,
}

impl Transcription {
    pub fn with_sections(self, beats: &[f64], key: Option<ScaleKey>) -> Melody {
        let key = key.or_else(|| key_from_notes(&self.notes));
        let sections = sections(&self.notes, &self.speech, beats, self.duration, key);
        Melody { notes: self.notes, sections }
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
pub fn transcribe(x: &[f32], rate: u32, cancel: &AtomicBool) -> EResult<Transcription> {
    let duration = x.len() as f64 / rate as f64;
    let r = rate as f32;
    let kmax = ((5000.0 * N as f32 / r) as usize).min(N / 2);
    // Pass 1: peaks, loudness and flux per frame.
    let mut all_peaks: Vec<Vec<Peak>> = Vec::new();
    let mut louds: Vec<f32> = Vec::new();
    let mut fluxes: Vec<f32> = Vec::new();
    let mut prev: Vec<f32> = Vec::new();
    stft_for_each(x, N, HOP, cancel, |_, mag| {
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
    let parts: Vec<Vec<Frame>> = std::thread::scope(|sc| {
        let hs: Vec<_> = all_peaks
            .chunks(chunk)
            .enumerate()
            .map(|(ci, ps)| {
                let (table, louds, fluxes) = (&table, &louds, &fluxes);
                sc.spawn(move || {
                    let mut sal = vec![0.0f32; N_BINS];
                    let mut out = Vec::with_capacity(ps.len());
                    for (j, peaks) in ps.iter().enumerate() {
                        let i = ci * chunk + j;
                        if j % 256 == 0 && cancel.load(Ordering::Relaxed) {
                            break;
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
        on = if on { p >= PROM_OFF } else { p >= PROM_ON };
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
            let moved = (t..(t + SPLIT_FRAMES).min(b)).all(|k| (pitch[k] - refp).abs() >= SPLIT_SEMITONES)
                && t + SPLIT_FRAMES <= b;
            let z = (frames[t].flux - fm) / fsd;
            let onset = z > ONSET_Z
                && frames[t].flux >= frames[t - 1].flux
                && frames[t].flux >= frames.get(t + 1).map(|f| f.flux).unwrap_or(0.0)
                && len >= MIN_NOTE_FRAMES;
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
        let faded = !rw.attacked && rw.a == prev_end && peak < FADE_RATIO * prev_loud;
        if !faded {
            prev_loud = peak;
        }
        prev_end = rw.b;
        if faded || rw.b - rw.a < MIN_NOTE_FRAMES {
            continue;
        }
        let mut ps: Vec<f32> = pitch[rw.a..rw.b].to_vec();
        // The pitch of a note is its median; but when its first half sits
        // elsewhere (the tail already blends with an accompaniment note an
        // octave away), the start counts — the attack is the loudest part.
        let half = (ps.len() / 2).max(MIN_NOTE_FRAMES.min(ps.len()));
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
        if conf < MIN_CONFIDENCE {
            continue;
        }
        let vel = (rw.a..rw.b).map(|t| frames[t].loud).fold(0.0f32, f32::max) / loud_ref;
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
                grid: note_grid(&pitch[rw.a..rw.b]),
                swell: {
                    // Starts quiet and peaks later (a held note with a plain
                    // attack starts near its peak).
                    let len = rw.b - rw.a;
                    let pk = (rw.a..rw.b)
                        .max_by(|x, y| psal[*x].partial_cmp(&psal[*y]).unwrap_or(std::cmp::Ordering::Equal))
                        .unwrap_or(rw.a);
                    (pk - rw.a) as f32 > 0.3 * len as f32 && psal[rw.a] < 0.5 * psal[pk]
                },
            },
            a: rw.a,
            b: rw.b,
            note: Note {
                start: r3(time(rw.a)),
                end: r3(time(rw.b)),
                midi: midi as i32,
                cents: ((med - midi) * 100.0).round() as f64,
                velocity: r3(vel.clamp(0.0, 1.0) as f64),
                confidence: r3(conf as f64),
                speech: false,
                base: pitch[rw.a].round() as i32,
                bent: {
                    // The pitch ramps inside the note (bend, scoop, glide):
                    // it moves ≥ 0.3 semitone and ends far from where it
                    // started (≥ 60 % of its range). A vibrato oscillates
                    // around its centre and counts as held.
                    let q = &pitch[rw.a..rw.b];
                    let range = phi - plo;
                    let ramp = (q[q.len() - 1] - q[0]).abs() >= 0.6 * range;
                    range >= 0.3 && ramp
                },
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
    let mut speech: Vec<(f64, f64)> = Vec::new();
    for (p, is_talk) in phrases.iter().zip(ctx) {
        if is_talk {
            // Speech only labels: its notes stay (a false label must never
            // remove music), just marked.
            speech.push((p.start, p.end));
            notes.extend(cands[p.a..p.b].iter().map(|c| Note { speech: true, ..c.note.clone() }));
            continue;
        }
        // Octave drops (after the speech test, which needs the real
        // register): a note whose frames mostly show the octave above as
        // the stronger peak is moved up.
        let ph: Vec<Note> = cands[p.a..p.b]
            .iter()
            .map(|c| {
                let mut n = c.note.clone();
                let up = (c.a..c.b).filter(|&t| upper_octave_frame(pitch[t], &all_peaks[t], tuning)).count();
                // Only notes long enough to outlast a bright attack (where
                // the 2nd partial may briefly lead); short ones are left to
                // the neighbour rule.
                if c.b - c.a >= frames_for(150) && up as f32 >= 0.6 * (c.b - c.a) as f32 && n.midi + 12 <= MIDI_HI as i32 {
                    n.midi += 12;
                    n.base += 12;
                }
                n
            })
            .collect();
        notes.extend(ph);
    }
    octave_continuity(&mut notes);

    Ok(Transcription { notes, speech, duration })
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
fn sections(notes: &[Note], speech: &[(f64, f64)], beats: &[f64], duration: f64, key: Option<ScaleKey>) -> Vec<Section> {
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
    let bar = 4.0 * beat;
    let gap = beat.max(0.5);
    let mut spans: Vec<(f64, f64, &'static str)> = Vec::new();
    // Is there talking between two times?
    let talk_between = |a: f64, b: f64| speech.iter().any(|&(s, e)| s < b && e > a);
    let mut i = 0;
    while i < notes.len() {
        let mut j = i + 1;
        while j < notes.len()
            && notes[j].start - notes[j - 1].end < gap
            && !talk_between(notes[j - 1].end, notes[j].start)
        {
            j += 1;
        }
        let (s, e) = (notes[i].start, notes[j - 1].end);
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
            out.push(Section { start: r3(t), end: r3(s), kind: "rhythm" });
        }
        out.push(Section { start: r3(s), end: r3(e), kind: k });
        t = e;
    }
    if duration > t + 0.05 || out.is_empty() {
        out.push(Section { start: r3(t), end: r3(duration.max(t)), kind: "rhythm" });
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
        Note { start, end, midi: 64, cents: 0.0, velocity: 0.5, confidence: 0.8, speech: false, bent: false, base: 64 }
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
        let secs = sections(&notes, &speech, &[], 7.0, Some(E_MINOR));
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
        let secs = sections(&notes, &speech, &beats, 26.0, Some(E_MINOR));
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
        let secs = sections(&low, &[], &[], 8.0, Some(E_MINOR));
        assert!(secs.iter().all(|s| s.kind != "solo"), "{secs:?}");
        let high: Vec<Note> = (0..20).map(|i| Note { midi: 64 + (i % 3) * 3, ..note(i as f64 * 0.3, i as f64 * 0.3 + 0.25) }).collect();
        assert!(sections(&high, &[], &[], 8.0, Some(E_MINOR)).iter().any(|s| s.kind == "solo"));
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
}
