//! Melody / solo-note transcription of the lead line (single notes over
//! the chords), our own code:
//!
//! 1. STFT 2048 / hop 441 (~20 ms) at 22050 Hz → spectral peaks →
//!    harmonic-sum salience over E2–E6 in 10-cent bins (each peak votes for
//!    the f0s it can be a harmonic of: weights 1, 1, 0.8, 0.64 … for
//!    harmonics 1, 2, 3, 4 …, cos² spread ±50 c).
//! 2. Per frame the 5 best salience peaks are candidates. Voicing: the best
//!    candidate must be loud enough (vs. the song) and *prominent* — clearly
//!    above the best candidate that is not harmonically related to it (not an
//!    octave, fifth or twelfth away), with hysteresis. A strummed chord has
//!    several equally strong pitches and stays unvoiced.
//! 3. Viterbi over the candidates of each voiced run (cost: salience loss +
//!    distance in semitones) → smooth f0 track.
//! 4. Notes: split at pitch moves ≥ 70 cents that last ≥ 30 ms and at strong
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
const N_BINS: usize = ((MIDI_HI - MIDI_LO) / BIN) as usize + 1;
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
const SPLIT_FRAMES: usize = frames_for(40);
const ONSET_Z: f32 = 3.0;
const MIN_NOTE_FRAMES: usize = frames_for(60);
const MIN_CONFIDENCE: f32 = 0.2;
/// A legato note keeps most of the strength of the note before it.
const FADE_RATIO: f32 = 0.75;
/// Speech rejection.
const PHRASE_GAP_S: f64 = 0.25;
const SPEECH_CENTS: f32 = 15.0;
const GLIDE_SEMITONES: f32 = 0.8;

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct Note {
    pub start: f64,
    pub end: f64,
    pub midi: i32,
    pub cents: f64,
    pub velocity: f64,
    pub confidence: f64,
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

fn related(a: f32, b: f32) -> bool {
    let d = (a - b).abs();
    [0.0f32, 7.0, 12.0, 19.0, 24.0].iter().any(|k| (d - k).abs() < 0.7)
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
            // Harmonic weights 1, 1, 0.8, 0.64, …
            let wh = 0.8f32.powi(h as i32 - 2).min(1.0);
            let m = m1 - 12.0 * (h as f32).log2();
            if (MIDI_LO - 0.5..=MIDI_HI + 0.5).contains(&m) {
                let c = (m - MIDI_LO) / BIN;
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

fn candidates(s: &[f32]) -> Vec<(f32, f32)> {
    let mut c: Vec<(f32, f32)> = (1..s.len() - 1)
        .filter(|&i| s[i] > 0.0 && s[i] >= s[i - 1] && s[i] > s[i + 1])
        .map(|i| {
            // Parabolic refinement of the bin.
            let (a, b, cc) = (s[i - 1], s[i], s[i + 1]);
            let den = a - 2.0 * b + cc;
            let d = if den.abs() > 1e-12 { (0.5 * (a - cc) / den).clamp(-0.5, 0.5) } else { 0.0 };
            (MIDI_LO + (i as f32 + d) * BIN, b)
        })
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
pub fn melody(x: &[f32], rate: u32, beats: &[f64], cancel: &AtomicBool) -> EResult<Melody> {
    let t = transcribe(x, rate, cancel)?;
    Ok(t.with_sections(beats))
}

/// Notes and talking parts, before the sections (which need the beats).
pub struct Transcription {
    notes: Vec<Note>,
    speech: Vec<(f64, f64)>,
    duration: f64,
}

impl Transcription {
    pub fn with_sections(self, beats: &[f64]) -> Melody {
        let sections = sections(&self.notes, &self.speech, beats, self.duration);
        Melody { notes: self.notes, sections }
    }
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
        let f = if prev.is_empty() { 0.0 } else { cur.iter().zip(&prev).map(|(c, p)| (c - p).max(0.0)).sum() };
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
    drop(all_peaks);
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

    // Drift of each voiced run: median pitch change over ±60 ms. Speech
    // glides keep moving; a held note, also with vibrato, stays put.
    let k = frames_for(60);
    let mut run_drift = vec![0.0f32; n];
    // Share of the run's frames within ±30 cents of a semitone: a played or
    // sung line sits on the grid, a speaking voice slides through it.
    let mut run_grid = vec![1.0f32; n];
    for &(a, b) in &runs {
        let mut d: Vec<f32> = (a + k..b.saturating_sub(k)).map(|t| (pitch[t + k] - pitch[t - k]).abs()).collect();
        let v = if d.is_empty() { 0.0 } else { median(&mut d) };
        run_drift[a..b].iter_mut().for_each(|x| *x = v);
        let g = (a..b).filter(|&t| (pitch[t] - pitch[t].round()).abs() < 0.3).count() as f32 / (b - a) as f32;
        run_grid[a..b].iter_mut().for_each(|x| *x = g);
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
            let lo = s.max(t.saturating_sub(frames_for(150)));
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
        // The pitch of a note is where it starts (the attack is the loudest
        // part; the tail may already blend with the accompaniment).
        let half = (ps.len() / 2).max(MIN_NOTE_FRAMES.min(ps.len()));
        let med = median(&mut ps[..half].to_vec());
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
                glide: (tail - head).abs() >= GLIDE_SEMITONES,
                frames: rw.b - rw.a,
                midi: med,
                drift: run_drift[rw.a],
                grid: run_grid[rw.a],
                swell: {
                    let len = rw.b - rw.a;
                    let pk = (rw.a..rw.b)
                        .max_by(|x, y| psal[*x].partial_cmp(&psal[*y]).unwrap_or(std::cmp::Ordering::Equal))
                        .unwrap_or(rw.a);
                    (pk - rw.a) as f32 > 0.3 * len as f32
                },
            },
            note: Note {
                start: r3(time(rw.a)),
                end: r3(time(rw.b)),
                midi: midi as i32,
                cents: ((med - midi) * 100.0).round() as f64,
                velocity: r3(vel.clamp(0.0, 1.0) as f64),
                confidence: r3(conf as f64),
            },
        });
    }

    // Speech rejection per phrase.
    let mut notes: Vec<Note> = Vec::new();
    let mut speech: Vec<(f64, f64)> = Vec::new();
    let mut i = 0;
    while i < cands.len() {
        let mut j = i + 1;
        while j < cands.len() && cands[j].note.start - cands[j - 1].note.end < PHRASE_GAP_S {
            j += 1;
        }
        let ph = &cands[i..j];
        if is_speech(&ph.iter().map(|c| c.feat).collect::<Vec<_>>()) {
            speech.push((ph[0].note.start, ph[ph.len() - 1].note.end));
        } else {
            notes.extend(ph.iter().map(|c| c.note.clone()));
        }
        i = j;
    }

    Ok(Transcription { notes, speech, duration })
}

/// What the speech test looks at, per note.
#[derive(Clone, Copy, Debug)]
pub struct NoteFeat {
    /// Offset of the note's median pitch from the tuning grid.
    pub cents: f32,
    /// Pitch at the end differs from the start by ≥ 0.8 semitone.
    pub glide: bool,
    pub frames: usize,
    /// Median pitch (MIDI, fractional).
    pub midi: f32,
    /// Median pitch change over ±80 ms in the voiced run (semitones).
    pub drift: f32,
    /// Loudest after the first 30 % (a syllable swells; a pluck decays).
    pub swell: bool,
    /// Share of the run's frames on the semitone grid (±30 cents).
    pub grid: f32,
}

/// A phrase sounds like talking when at least 3 of 7 cues agree (two of
/// them about the pitch behaviour): notes off
/// the tuning grid (mean |cents| > 15), short "notes" (median < 200 ms),
/// low register (median below G3, where a speaking voice sits), unsteady
/// pitch (drift > 0.6 semitone over ±60 ms), many glides (≥ 30 %) and
/// notes that swell instead of starting with an attack (≥ 50 %), and runs
/// that spend < 75 % of the time on the semitone grid.
/// Vibrato alone is only one cue; a sung or played line in tune is none.
/// A phrase of one or two notes needs only 2 cues (1 about the pitch).
pub fn is_speech(v: &[NoteFeat]) -> bool {
    if v.is_empty() {
        return false;
    }
    let n = v.len() as f32;
    let off = v.iter().map(|x| x.cents.abs()).sum::<f32>() / n > SPEECH_CENTS;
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
    let pitch_cues = [off, unsteady, glides, wobbly].iter().filter(|b| **b).count();
    // Tiny phrases: one pitch cue is enough.
    let need_pitch = if v.len() <= 2 { 1 } else { 2 };
    pitch_cues >= need_pitch && [off, short, low, unsteady, glides, swells, wobbly].iter().filter(|b| **b).count() >= need
}

/// Contiguous sections over 0…duration.
fn sections(notes: &[Note], speech: &[(f64, f64)], beats: &[f64], duration: f64) -> Vec<Section> {
    let beat = if beats.len() >= 2 {
        let mut d: Vec<f32> = beats.windows(2).map(|w| (w[1] - w[0]) as f32).collect();
        median(&mut d) as f64
    } else {
        0.5
    };
    let bar = 4.0 * beat;
    let gap = beat.max(0.5);
    let mut spans: Vec<(f64, f64, &'static str)> = Vec::new();
    let mut i = 0;
    while i < notes.len() {
        let mut j = i + 1;
        while j < notes.len() && notes[j].start - notes[j - 1].end < gap {
            j += 1;
        }
        let (s, e) = (notes[i].start, notes[j - 1].end);
        if e - s >= 2.0 * bar && j - i >= 6 {
            spans.push((s, e, "solo"));
        }
        i = j;
    }
    // Talking: merge close speech phrases.
    let mut sp: Vec<(f64, f64)> = Vec::new();
    for &(s, e) in speech {
        match sp.last_mut() {
            Some(last) if s - last.1 < 1.0 => last.1 = e,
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
    fn speech_like_signal_has_no_notes() {
        for seed in [777, 1234, 4242, 99, 31337] {
            let x = synth::speech_like(6.0, RATE, seed);
            let m = run(&x);
            assert!(m.notes.is_empty(), "seed {seed}: {:?}", m.notes);
            assert!(m.sections.iter().any(|s| s.kind == "speech"), "seed {seed}: {:?}", m.sections);
        }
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
        let f = |cents, glide, frames, midi, drift| NoteFeat { cents, glide, frames, midi, drift, swell: false, grid: 0.9 };
        // Off-grid, gliding, short, low syllables → speech.
        assert!(is_speech(&[f(30.0, true, 7, 50.0, 1.5), f(-25.0, false, 6, 48.0, 1.5), f(40.0, true, 9, 51.0, 1.5)]));
        // In-tune stable notes → music, even with vibrato and low.
        assert!(!is_speech(&[f(5.0, false, 15, 52.0, 0.4), f(-8.0, false, 12, 50.0, 0.4), f(3.0, true, 20, 53.0, 0.3)]));
    }
}
