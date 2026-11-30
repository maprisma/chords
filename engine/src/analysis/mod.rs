//! Chord, beat and key analysis of a mono 22050 Hz signal.

pub mod band;
pub mod beats;
pub mod chords;
pub mod melody;
pub mod meter;
pub mod spectrum;
pub mod tagger;
mod tagger_mel;
#[cfg(test)]
pub mod synth;

use crate::protocol::{EResult, ErrorCode, err};
use serde::Serialize;
use std::borrow::Cow;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::time::Duration;

/// Progress (0…1) of a stage that runs on another thread. It only grows;
/// the waiting thread turns it into `progress` calls.
#[derive(Default)]
pub struct Meter {
    value: AtomicU32,
    /// Tests: raise this flag (the stage's `cancel`) once the meter reaches
    /// the given value, i.e. exactly at that point of the stage.
    #[cfg(test)]
    trip: Option<(f64, std::sync::Arc<AtomicBool>)>,
}

impl Meter {
    pub fn set(&self, f: f64) {
        let v = (f.clamp(0.0, 1.0) * 1e6) as u32;
        self.value.fetch_max(v, Ordering::Relaxed);
        #[cfg(test)]
        if let Some((at, flag)) = &self.trip
            && f >= *at
        {
            flag.store(true, Ordering::SeqCst);
        }
    }

    pub fn get(&self) -> f64 {
        self.value.load(Ordering::Relaxed) as f64 / 1e6
    }
}

/// Melody meter after pass 1 (peaks), pass 2 (salience) and the note
/// building; the four recovery passes share the rest.
pub const P_MEL_PEAKS: f64 = 0.2;
pub const P_MEL_SALIENCE: f64 = 0.4;
pub const P_MEL_NOTES: f64 = 0.45;

/// Shares of the parallel stages in the whole-analysis progress (rough
/// stage times on band songs; the melody grows with the number of notes).
const W_CHORDS: f64 = 0.2;
const W_MELODY: f64 = 0.4;
const W_BAND: f64 = 0.4;

/// How often a thread that waits for a stage reports progress. The engine
/// sends at most one event per 1 % step, and one at least every 250 ms
/// (README), so long stages never look stalled.
const TICK: Duration = Duration::from_millis(20);

/// Run `work` on its own thread; meanwhile call `progress(lo + (hi - lo) ·
/// meter)` every [`TICK`]. A panic becomes an `internal` error.
fn metered<T: Send>(
    lo: f64,
    hi: f64,
    progress: &mut dyn FnMut(f64),
    work: impl FnOnce(&Meter) -> EResult<T> + Send,
) -> EResult<T> {
    let meter = Meter::default();
    std::thread::scope(|sc| {
        let h = sc.spawn(|| work(&meter));
        while !h.is_finished() {
            progress(lo + (hi - lo) * meter.get());
            std::thread::sleep(TICK);
        }
        h.join().unwrap_or_else(|_| err(ErrorCode::Internal, "internal error (panic) in the analysis"))
    })
}

/// The analysis input: the engine's signal (finite, about −1…1 after
/// decode/capture sanitising and resampling) is used as it is; anything
/// else (NaN/±Inf, huge values from a direct caller) is sanitised into a
/// copy first (NaN/Inf → 0, clamped to −1…1). One ±Inf used to silence the
/// onset envelope (no tempo, no beats) and 1e30 lost beats and chords.
fn clean_input(x: &[f32], rate: u32) -> EResult<Cow<'_, [f32]>> {
    if rate == 0 {
        return err(ErrorCode::Internal, "analysis needs a sample rate above 0");
    }
    // 4.0 leaves room for resampler overshoot of a clamped signal.
    if x.iter().all(|v| v.is_finite() && v.abs() <= 4.0) {
        return Ok(Cow::Borrowed(x));
    }
    let mut v = x.to_vec();
    crate::decode::sanitize(&mut v);
    Ok(Cow::Owned(v))
}

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct KeyOut {
    pub root: String,
    pub mode: String,
    pub confidence: f64,
}

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct ChordOut {
    pub start: f64,
    pub end: f64,
    pub label: String,
    pub confidence: f64,
}

#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct Analysis {
    pub key: Option<KeyOut>,
    pub tempo_bpm: f64,
    /// Half and double tempo (40…240 BPM) for a "half time / double time"
    /// choice: slow strummed songs are often tracked at double tempo.
    pub tempo_alternatives: Vec<f64>,
    /// Detected time signature: `"4/4"`, `"3/4"`, `"5/4"`, `"6/8"`, `"7/8"`,
    /// `"7/4"` or `"2/4"`; the `downbeats` are every `beats_per_bar`-th beat.
    pub time_signature: String,
    pub beats: Vec<f64>,
    pub downbeats: Vec<f64>,
    pub chords: Vec<ChordOut>,
    /// Estimated tuning offset in cents relative to A4 = 440 Hz.
    pub tuning_cents: f64,
    /// Lead line (single notes) and solo / rhythm / speech sections.
    pub melody: melody::Melody,
    /// Band & per-instrument analysis (drums, bass, active instruments).
    pub band: band::BandAnalysis,
}

fn r3(x: f64) -> f64 {
    // NaN/Inf would be `null` in the JSON reply.
    if x.is_finite() { (x * 1000.0).round() / 1000.0 } else { 0.0 }
}

/// Only the melody step (beats for the bar length are given or found).
#[cfg(test)]
pub fn analyse_melody(
    x: &[f32],
    rate: u32,
    beats: Option<Vec<f64>>,
    key: Option<melody::ScaleKey>,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<melody::Melody> {
    analyse_melody_with_context(x, rate, beats, key, None, None, cancel, progress)
}

#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub fn analyse_melody_with_context(
    x: &[f32],
    rate: u32,
    beats: Option<Vec<f64>>,
    key: Option<melody::ScaleKey>,
    tag: Option<&tagger::TagTrack>,
    stereo_pcm: Option<(&[f32], usize, u32)>,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<melody::Melody> {
    analyse_melody_with_capture(x, rate, beats, 4, key, tag, stereo_pcm, melody::CaptureLevel::Max, cancel, progress)
}

/// Only the melody step: the sections are laid out in bars of
/// `beats_per_bar` beats (the detected metre of the track, 4 when unknown).
#[allow(clippy::too_many_arguments)]
pub fn analyse_melody_with_capture(
    x: &[f32],
    rate: u32,
    beats: Option<Vec<f64>>,
    beats_per_bar: usize,
    key: Option<melody::ScaleKey>,
    tag: Option<&tagger::TagTrack>,
    stereo_pcm: Option<(&[f32], usize, u32)>,
    capture: melody::CaptureLevel,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<melody::Melody> {
    let x = clean_input(x, rate)?;
    let x: &[f32] = &x;
    progress(0.0);
    let beats = match beats {
        Some(b) => b,
        None => metered(0.0, 0.3, progress, |_| beats::beats(x, rate, cancel))?.beats,
    };
    progress(0.3);
    let t = metered(0.3, 0.99, progress, |m| {
        melody::transcribe_metered(x, rate, tag, stereo_pcm, capture, cancel, m)
    })?;
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    let m = t.with_sections_in_meter(&beats, key, beats_per_bar.max(1));
    progress(1.0);
    Ok(m)
}

/// Only the band/instrument separation step (uses given or cached beats/chords/melody).
#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub fn analyse_band(
    x: &[f32],
    rate: u32,
    beats: Option<Vec<f64>>,
    chords: Option<Vec<ChordOut>>,
    melody: Option<melody::Melody>,
    tuning_cents: Option<f64>,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<band::BandAnalysis> {
    analyse_band_with_tag(x, rate, beats, chords, melody, tuning_cents, None, cancel, progress)
}

#[allow(clippy::too_many_arguments)]
pub fn analyse_band_with_tag(
    x: &[f32],
    rate: u32,
    beats: Option<Vec<f64>>,
    chords: Option<Vec<ChordOut>>,
    melody: Option<melody::Melody>,
    tuning_cents: Option<f64>,
    tag: Option<&tagger::TagTrack>,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<band::BandAnalysis> {
    let x = clean_input(x, rate)?;
    let x: &[f32] = &x;
    let duration = x.len() as f64 / rate as f64;
    progress(0.0);
    let raw = metered(0.0, 0.7, progress, |m| band::extract_metered(x, rate, cancel, m))?;
    progress(0.7);
    let beats = match beats {
        Some(b) => b,
        None => metered(0.7, 0.85, progress, |_| beats::beats(x, rate, cancel))?.beats,
    };
    let chords = chords.unwrap_or_default();
    let mel = melody.unwrap_or_default();
    let tuning = match tuning_cents {
        Some(tc) => (tc / 100.0) as f32,
        None => metered(0.85, 0.95, progress, |_| spectrum::chroma(x, rate, cancel))?.tuning,
    };
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    let out = raw.finalize_with_tag(&beats, &chords, &mel, tuning, duration, tag);
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    progress(1.0);
    Ok(out)
}

/// Run the whole analysis. `progress(fraction)` reports 0..1.
#[cfg(test)]
pub fn analyse(
    x: &[f32],
    rate: u32,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<Analysis> {
    analyse_with_context(x, rate, None, None, cancel, progress)
}

#[cfg(test)]
pub fn analyse_with_context(
    x: &[f32],
    rate: u32,
    tag: Option<&tagger::TagTrack>,
    stereo_pcm: Option<(&[f32], usize, u32)>,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<Analysis> {
    analyse_with_capture(x, rate, tag, stereo_pcm, melody::CaptureLevel::Max, cancel, progress)
}

pub fn analyse_with_capture(
    x: &[f32],
    rate: u32,
    tag: Option<&tagger::TagTrack>,
    stereo_pcm: Option<(&[f32], usize, u32)>,
    capture: melody::CaptureLevel,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<Analysis> {
    let x = clean_input(x, rate)?;
    let x: &[f32] = &x;
    let duration = x.len() as f64 / rate as f64;
    progress(0.0);
    // Chroma + beats, melody and band extraction run on their own threads;
    // this one reports their combined progress until all three are done.
    let (cm, mm, bm) = (Meter::default(), Meter::default(), Meter::default());
    let (chroma, br, trans, band_raw) = std::thread::scope(|sc| {
        let mel = sc.spawn(|| melody::transcribe_metered(x, rate, tag, stereo_pcm, capture, cancel, &mm));
        let bnd = sc.spawn(|| band::extract_metered(x, rate, cancel, &bm));
        let chd = sc.spawn(|| -> EResult<_> {
            let c = spectrum::chroma(x, rate, cancel)?;
            cm.set(0.3);
            let b = beats::beats(x, rate, cancel)?;
            cm.set(1.0);
            Ok((c, b))
        });
        while !(mel.is_finished() && bnd.is_finished() && chd.is_finished()) {
            progress(0.9 * (W_CHORDS * cm.get() + W_MELODY * mm.get() + W_BAND * bm.get()));
            std::thread::sleep(TICK);
        }
        let chords =
            chd.join().unwrap_or_else(|_| err(ErrorCode::Internal, "internal error (panic) in the chord analysis"));
        let t = mel.join().unwrap_or_else(|_| err(ErrorCode::Internal, "internal error (panic) in the melody"));
        let br_band = bnd.join().unwrap_or_else(|_| err(ErrorCode::Internal, "internal error (panic) in the band analysis"));
        chords.and_then(|(c, b)| t.and_then(|t| br_band.map(|bn| (c, b, t, bn))))
    })?;
    progress(0.9);
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }

    // Segment boundaries: start, beats, end; a 0.5 s grid when no beats.
    let mut bounds = vec![0.0f64];
    if br.beats.len() >= 2 {
        for b in &br.beats {
            if *b > 0.1 && *b < duration - 0.1 {
                bounds.push(*b);
            }
        }
    } else {
        let mut t = 0.5;
        while t < duration - 0.1 {
            bounds.push(t);
            t += 0.5;
        }
    }
    bounds.push(duration);
    let segs = chords::beat_sync(&chroma.frames, chroma.hop_s, chroma.offset_s, &bounds);
    // Key from the duration-weighted, normalised beat chroma.
    let mut sum = [0.0f32; 12];
    for s in &segs {
        let tn = s.treble.iter().map(|v| v * v).sum::<f32>().sqrt();
        let bn = s.bass.iter().cloned().fold(0.0f32, f32::max);
        let d = (s.end - s.start) as f32;
        for pc in 0..12 {
            if tn > 1e-6 {
                sum[pc] += d * s.treble[pc] / tn;
            }
            if bn > 1e-6 {
                sum[pc] += 0.5 * d * s.bass[pc] / bn;
            }
        }
    }
    let key = chords::find_key(&sum);
    // Pass 1 finds the metre and the bar lines, pass 2 prefers chord changes on them.
    let (spans1, _) = chords::decode(&segs, key.as_ref(), None);
    // Beat-level drum/bass levels from the band extraction (no extra FFT).
    let levels = band_raw.beat_levels(&br.beats);
    let (beats_per_bar, beat_unit) =
        meter::detect_meter(&br.beats, &segs, &spans1, &br.onset, &levels, br.tempo_bpm);
    // Bar phase from the chord changes, plus the kick / low band when they vary.
    let accents = meter::downbeat_accents(&levels, br.beats.len());
    let phase_of = |spans: &[chords::ChordSpan]| match accents.as_deref() {
        Some(a) => chords::downbeat_phase_with_accents(&br.beats, spans, &segs, beats_per_bar, Some(a)),
        None => chords::downbeat_phase(&br.beats, spans, &segs, beats_per_bar),
    };
    let phase1 = phase_of(&spans1);
    let mel = trans.with_sections_in_meter(
        &br.beats,
        key.as_ref().map(|k| melody::ScaleKey { root: k.root, minor: k.minor }),
        beats_per_bar,
    );
    // The beat a segment starts on (binary search; a scan per segment was
    // O(beats²) on long tracks).
    let beats_sorted = chords::sorted_by(&br.beats, |b| *b);
    let on_bar: Vec<bool> = segs
        .iter()
        .map(|s| {
            chords::first_near(&br.beats, |b| *b, beats_sorted, s.start, 1e-6)
                .is_some_and(|j| j % beats_per_bar == phase1)
        })
        .collect();
    let (mut spans, _) = if br.beats.len() >= 2 * beats_per_bar {
        chords::decode(&segs, key.as_ref(), Some(&on_bar))
    } else {
        (spans1, Vec::new())
    };

    // Minimum length: one beat (with jitter); shorter spans join a neighbour.
    let mut lens: Vec<f64> = segs.iter().map(|s| s.end - s.start).collect();
    lens.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let beat_len = lens.get(lens.len() / 2).copied().unwrap_or(0.5);
    let mut i = 0;
    while spans.len() > 1 && i < spans.len() {
        if spans[i].end - spans[i].start < 0.75 * beat_len {
            if i + 1 < spans.len() {
                spans[i + 1].start = spans[i].start;
            } else {
                spans[i - 1].end = spans[i].end;
            }
            spans.remove(i);
            // Re-merge equal neighbours.
            if i > 0 && i < spans.len() && spans[i - 1].state == spans[i].state {
                spans[i - 1].end = spans[i].end;
                spans.remove(i);
            }
        } else {
            i += 1;
        }
    }

    // The chords always cover 0 … duration (also for tiny or empty tracks).
    if spans.is_empty() {
        spans.push(chords::ChordSpan { start: 0.0, end: duration, state: chords::N_STATE, confidence: 1.0 });
    }
    spans[0].start = 0.0;
    if let Some(last) = spans.last_mut() {
        last.end = duration;
    }

    let flats = key.as_ref().map(|k| k.uses_flats()).unwrap_or(false);

    let phase = phase_of(&spans);
    let downbeats: Vec<f64> =
        br.beats.iter().enumerate().filter(|(i, _)| i % beats_per_bar == phase).map(|(_, b)| r3(*b)).collect();

    let chords_out: Vec<ChordOut> = spans
        .iter()
        .map(|s| ChordOut {
            start: r3(s.start),
            end: r3(s.end),
            label: chords::label(s.state, flats),
            confidence: r3(s.confidence as f64),
        })
        .collect();
    let band_out = band_raw.finalize_with_tag(&br.beats, &chords_out, &mel, chroma.tuning, duration, tag);
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    progress(1.0);
    Ok(Analysis {
        key: key.map(|k| KeyOut {
            root: k.root_name().to_string(),
            mode: if k.minor { "minor".into() } else { "major".into() },
            confidence: r3(k.confidence as f64),
        }),
        tempo_bpm: (br.tempo_bpm * 10.0).round() / 10.0,
        tempo_alternatives: [br.tempo_bpm / 2.0, br.tempo_bpm * 2.0]
            .into_iter()
            .filter(|t| br.tempo_bpm > 0.0 && (40.0..=240.0).contains(t))
            .map(|t| (t * 10.0).round() / 10.0)
            .collect(),
        time_signature: meter::label(beats_per_bar, beat_unit),
        beats: br.beats.iter().map(|b| r3(*b)).collect(),
        downbeats,
        chords: chords_out,
        tuning_cents: (chroma.tuning as f64 * 100.0).round(),
        melody: mel,
        band: band_out,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use synth::{strummed, voicing};

    const RATE: u32 = 22050;

    fn run(chords: &[(Vec<i32>, usize)], bpm: f32) -> Analysis {
        let x = strummed(chords, bpm, RATE);
        analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap()
    }

    /// Labels of chords at least one beat long, in order.
    fn labels(a: &Analysis) -> Vec<String> {
        a.chords.iter().filter(|c| c.label != "N").map(|c| c.label.clone()).collect()
    }

    /// Label sounding at time t.
    fn at(a: &Analysis, t: f64) -> String {
        a.chords.iter().find(|c| c.start <= t && t < c.end).map(|c| c.label.clone()).unwrap_or_default()
    }

    #[test]
    fn detects_c_g_am_em_d7() {
        let seq = vec![
            (voicing(0, &[0, 4, 7]), 4),      // C
            (voicing(7, &[0, 4, 7]), 4),      // G
            (voicing(9, &[0, 3, 7]), 4),      // Am
            (voicing(4, &[0, 3, 7]), 4),      // Em
            (voicing(2, &[0, 4, 7, 10]), 4),  // D7
        ];
        let a = run(&seq, 120.0);
        assert_eq!(labels(&a), vec!["C", "G", "Am", "Em", "D7"], "{:?}", a.chords);
        // Each chord is found in the middle of its two seconds.
        for (i, l) in ["C", "G", "Am", "Em", "D7"].iter().enumerate() {
            assert_eq!(&at(&a, i as f64 * 2.0 + 1.0), l);
        }
        // Boundaries within a beat (0.5 s) of the truth.
        for (i, c) in a.chords.iter().enumerate().skip(1) {
            assert!((c.start - i as f64 * 2.0).abs() <= 0.5, "chord {i} starts at {}", c.start);
        }
        assert!((a.tempo_bpm - 120.0).abs() <= 2.0, "tempo {}", a.tempo_bpm);
    }

    #[test]
    fn detects_sevenths_and_sus() {
        let seq = vec![
            (voicing(9, &[0, 3, 7, 10]), 4), // Am7
            (voicing(5, &[0, 4, 7, 11]), 4), // Fmaj7
            (voicing(2, &[0, 5, 7]), 4),     // Dsus4
            (voicing(2, &[0, 4, 7]), 4),     // D
            (voicing(4, &[0, 4, 7, 10]), 4), // E7
        ];
        let a = run(&seq, 100.0);
        assert_eq!(labels(&a), vec!["Am7", "Fmaj7", "Dsus4", "D", "E7"], "{:?} {:?}", a.key, a.chords);
    }

    #[test]
    fn key_of_g_major_progression() {
        let seq = vec![
            (voicing(7, &[0, 4, 7]), 4),
            (voicing(0, &[0, 4, 7]), 4),
            (voicing(2, &[0, 4, 7]), 4),
            (voicing(7, &[0, 4, 7]), 4),
            (voicing(4, &[0, 3, 7]), 4),
            (voicing(2, &[0, 4, 7]), 4),
            (voicing(7, &[0, 4, 7]), 4),
        ];
        let a = run(&seq, 110.0);
        let k = a.key.unwrap();
        assert_eq!((k.root.as_str(), k.mode.as_str()), ("G", "major"));
    }

    #[test]
    fn key_of_a_minor_progression() {
        let seq = vec![
            (voicing(9, &[0, 3, 7]), 4),
            (voicing(2, &[0, 3, 7]), 4),
            (voicing(4, &[0, 4, 7]), 4),
            (voicing(9, &[0, 3, 7]), 4),
        ];
        let a = run(&seq, 100.0);
        let k = a.key.unwrap();
        assert_eq!((k.root.as_str(), k.mode.as_str()), ("A", "minor"), "{:?}", a.chords);
    }

    #[test]
    fn flat_key_spells_flats() {
        // F – Bb – C – F in F major.
        let seq = vec![
            (voicing(5, &[0, 4, 7]), 4),
            (voicing(10, &[0, 4, 7]), 4),
            (voicing(0, &[0, 4, 7]), 4),
            (voicing(5, &[0, 4, 7]), 4),
        ];
        let a = run(&seq, 120.0);
        assert_eq!(a.key.as_ref().unwrap().root, "F");
        assert_eq!(labels(&a), vec!["F", "Bb", "C", "F"]);
    }

    #[test]
    fn detuned_song_still_detected() {
        // Whole signal 35 cents flat: synthesise with detuned voicings.
        let seq = [(vec![48, 60, 64, 67], 2.0f32), (vec![43, 55, 59, 62], 2.0), (vec![45, 57, 60, 64], 2.0)];
        let mut x = Vec::new();
        for (notes, secs) in &seq {
            x.extend(synth::chord_tone(notes, *secs, RATE, -0.35));
        }
        let a = analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!((a.tuning_cents + 35.0).abs() <= 8.0, "tuning {}", a.tuning_cents);
        assert_eq!(labels(&a), vec!["C", "G", "Am"], "{:?}", a.chords);
    }

    #[test]
    fn downbeats_follow_chord_changes() {
        // Chords change every 4 beats starting at beat 0.
        let seq: Vec<(Vec<i32>, usize)> = [0, 7, 9, 5, 0, 7]
            .iter()
            .map(|&r| (voicing(r, if r == 9 { &[0, 3, 7] } else { &[0, 4, 7] }), 4))
            .collect();
        let a = run(&seq, 120.0);
        for d in &a.downbeats {
            let bar = d / 2.0;
            assert!((bar - bar.round()).abs() * 2.0 < 0.1, "downbeat {d} not on a bar line");
        }
        assert!(a.downbeats.len() >= 4);
    }

    #[test]
    fn silence_is_no_chord() {
        let x = vec![0.0f32; RATE as usize * 4];
        let a = analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!(a.chords.iter().all(|c| c.label == "N"), "{:?}", a.chords);
        assert!(a.key.is_none());
    }

    #[test]
    fn cancel_is_honoured() {
        let x = vec![0.1f32; RATE as usize * 4];
        let e = analyse(&x, RATE, &AtomicBool::new(true), &mut |_| {}).unwrap_err();
        assert_eq!(e.code, ErrorCode::Cancelled);
    }

    #[test]
    fn tiny_track_still_has_one_chord_span() {
        for n in [0usize, 1, 10, 3000] {
            let x = vec![0.1f32; n];
            let a = analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
            assert!(!a.chords.is_empty(), "n={n}");
            assert_eq!(a.chords[0].start, 0.0);
            assert_eq!(a.chords.last().unwrap().end, r3(n as f64 / RATE as f64));
        }
    }

    /// Four bars of C–G–Am–F per repeat at 120 BPM.
    fn song(repeats: usize) -> Vec<f32> {
        let seq: Vec<(Vec<i32>, usize)> = (0..4 * repeats)
            .map(|i| {
                let r = [0, 7, 9, 5][i % 4];
                (voicing(r, if r == 9 { &[0, 3, 7] } else { &[0, 4, 7] }), 4)
            })
            .collect();
        strummed(&seq, 120.0, RATE)
    }

    /// agy H6/H7/M8/L4: NaN, ±Inf and huge samples from a direct caller are
    /// sanitised at the entry: the result equals that of the cleaned signal.
    /// One Inf used to give tempo 0 and no beats, 1e30 also lost the chords.
    #[test]
    fn non_finite_and_huge_samples_are_sanitised_at_the_entry() {
        let clean = song(2);
        let reference = analyse(&clean, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!((reference.tempo_bpm - 120.0).abs() <= 2.0);
        for (idx, v, cleaned) in [
            (0, f32::NAN, 0.0),
            (50_000, f32::NAN, 0.0),
            (50_000, f32::INFINITY, 0.0),
            (50_000, f32::NEG_INFINITY, 0.0),
            (50_000, 1e30, 1.0),
            (50_000, -1e30, -1.0),
        ] {
            let mut x = clean.clone();
            x[idx] = v;
            let mut expect_x = clean.clone();
            expect_x[idx] = cleaned;
            let got = analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
            let expect = analyse(&expect_x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
            assert_eq!(got, expect, "sample {v} at {idx}");
            assert!((got.tempo_bpm - 120.0).abs() <= 2.0, "{v}: tempo {}", got.tempo_bpm);
            assert_eq!(got.beats.len(), reference.beats.len(), "{v}");
            assert!(serde_json::to_string(&got).unwrap().matches("null").count() == 0, "{v}");
            let mel = analyse_melody(&x, RATE, None, None, &AtomicBool::new(false), &mut |_| {}).unwrap();
            let mel_ref = analyse_melody(&expect_x, RATE, None, None, &AtomicBool::new(false), &mut |_| {}).unwrap();
            assert_eq!(mel.notes.len(), mel_ref.notes.len(), "{v}");
            let band = analyse_band(&x, RATE, None, None, None, None, &AtomicBool::new(false), &mut |_| {}).unwrap();
            let band_ref =
                analyse_band(&expect_x, RATE, None, None, None, None, &AtomicBool::new(false), &mut |_| {}).unwrap();
            assert_eq!(serde_json::to_value(&band).unwrap(), serde_json::to_value(&band_ref).unwrap(), "{v}");
        }
        // The engine's own signal is never copied or changed.
        assert!(matches!(clean_input(&clean, RATE).unwrap(), Cow::Borrowed(_)));
        assert_eq!(clean_input(&clean, 0).unwrap_err().code, ErrorCode::Internal);
        // The beat stage alone (unsanitised) keeps its beats around one Inf.
        let mut x = clean.clone();
        x[50_000] = f32::INFINITY;
        let b = beats::beats(&x, RATE, &AtomicBool::new(false)).unwrap();
        assert!((b.tempo_bpm - 120.0).abs() <= 2.0, "tempo {}", b.tempo_bpm);
        // agy r1 #6: and the beats after it (the envelope was NaN-zeroed).
        let b_ref = beats::beats(&clean, RATE, &AtomicBool::new(false)).unwrap();
        assert!(b.beats.len() + 2 >= b_ref.beats.len(), "{} of {} beats", b.beats.len(), b_ref.beats.len());
    }

    /// agy M6: a cancel that comes after the last cancellable step (here
    /// with the last progress report of the band step, beats and tuning
    /// given) still ends in `Cancelled`, never in a result.
    #[test]
    fn late_cancel_is_cancelled_not_a_result() {
        let x = song(1);
        let beats: Vec<f64> = (0..16).map(|i| 0.25 + i as f64 * 0.5).collect();
        let cancel = AtomicBool::new(false);
        let r = analyse_band(&x, RATE, Some(beats), None, None, Some(0.0), &cancel, &mut |f| {
            if f >= 0.7 {
                cancel.store(true, Ordering::Relaxed);
            }
        });
        assert_eq!(r.unwrap_err().code, ErrorCode::Cancelled);
        // A cancel during the melody's recovery passes (they return early
        // and used to leave a partial result) is a cancel too: raised right
        // before each pass, through the meter.
        let x = song(2);
        for k in 0..4 {
            let at = P_MEL_NOTES + (1.0 - P_MEL_NOTES) * k as f64 / 4.0;
            let cancel = std::sync::Arc::new(AtomicBool::new(false));
            let meter = Meter { trip: Some((at, cancel.clone())), ..Default::default() };
            let r = melody::transcribe_metered(&x, RATE, None, None, melody::CaptureLevel::Max, &cancel, &meter);
            assert!(cancel.load(Ordering::SeqCst), "the trip at {at} was not reached");
            assert_eq!(r.err().map(|e| e.code), Some(ErrorCode::Cancelled), "cancel before recovery pass {k}");
        }
    }

    /// agy L7: progress comes often (every tick while the parallel stages
    /// run, at most 250 ms apart) and grows monotonically; it came at 0,
    /// 0.3, 0.5, 0.9 and 1.0 only, so a long track looked stalled.
    #[test]
    fn progress_is_fine_grained_and_monotonic() {
        // Reports come every TICK while a stage runs, so their number follows the run's
        // length, not the song's: an optimised build analyses 6 s of audio in about 0.1 s.
        // It gets a longer song, so the run is long enough for the count checks there too.
        let x = song(if cfg!(debug_assertions) { 6 } else { 45 });
        let t0 = std::time::Instant::now();
        let mut ev: Vec<(f64, f64)> = Vec::new();
        analyse(&x, RATE, &AtomicBool::new(false), &mut |f| ev.push((t0.elapsed().as_secs_f64(), f))).unwrap();
        let run = t0.elapsed().as_secs_f64();
        assert_eq!(ev.first().unwrap().1, 0.0);
        assert_eq!(ev.last().unwrap().1, 1.0);
        for w in ev.windows(2) {
            assert!(w[1].1 >= w[0].1, "{ev:?}");
            assert!(w[1].0 - w[0].0 <= 0.25, "gap of {:.3} s", w[1].0 - w[0].0);
        }
        // A run of at least half a second (25 ticks) reports more than 10 times; a shorter
        // one (a much faster machine) is held to the gap check above, which holds at any speed.
        if run >= 0.5 {
            assert!(ev.len() > 10, "{} reports in {run:.2} s", ev.len());
        }
        // The single-stage entries tick too.
        let t1 = std::time::Instant::now();
        let mut n = 0;
        analyse_melody(&x, RATE, None, None, &AtomicBool::new(false), &mut |_| n += 1).unwrap();
        let melody = t1.elapsed().as_secs_f64();
        if melody >= 0.25 {
            assert!(n > 5, "{n} melody reports in {melody:.2} s");
        } else {
            assert!(n >= 1, "no melody report");
        }
    }

    /// `bars` bars of the drum pattern `bar` (one entry per beat), one chord
    /// per bar from the progression `roots` (root, minor).
    fn bars(roots: &[(i32, bool)], bar: &[(usize, synth::Hits)], bars: usize) -> Vec<(Vec<i32>, synth::Hits)> {
        let mut out = Vec::new();
        for b in 0..bars {
            let (root, minor) = roots[b % roots.len()];
            for &(_, hits) in bar {
                out.push((voicing(root, if minor { &[0, 3, 7] } else { &[0, 4, 7] }), hits));
            }
        }
        out
    }

    fn hits(kick: f32, snare: f32, hat: f32) -> synth::Hits {
        synth::Hits { kick, snare, hat }
    }

    fn analyse_groove(beats: &[(Vec<i32>, synth::Hits)], bpm: f32, sub: usize) -> Analysis {
        let x = synth::groove(beats, bpm, RATE, sub);
        analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap()
    }

    /// Bar lines every `bpb` beats of the true grid (beat period `p`).
    fn downbeats_on_grid(a: &Analysis, p: f64, bpb: usize, first: usize) {
        assert!(a.downbeats.len() >= 4, "{:?}", a.downbeats);
        for d in &a.downbeats {
            let k = (d / p).round() as i64;
            assert!((d - k as f64 * p).abs() < 0.08, "downbeat {d} off the beat grid");
            assert_eq!((k as usize + bpb - first) % bpb, 0, "downbeat {d} is beat {} of the bar", k as usize % bpb);
        }
    }

    /// Take Five: Ebm 3 beats + Bbm 2 beats, kick on 1, snare on 4, ride on
    /// every beat (swung pairs) → 5/4 with beat 1 on Ebm.
    #[test]
    fn take_five_vamp_is_five_four_with_beat_one_on_ebm() {
        let ebm = voicing(3, &[0, 3, 7]);
        let bbm = voicing(10, &[0, 3, 7]);
        let bar = [
            (ebm.clone(), hits(1.0, 0.0, 0.6)),
            (ebm.clone(), hits(0.0, 0.0, 0.4)),
            (ebm.clone(), hits(0.0, 0.0, 0.4)),
            (bbm.clone(), hits(0.5, 0.8, 0.5)),
            (bbm.clone(), hits(0.0, 0.0, 0.4)),
        ];
        let seq: Vec<_> = (0..16).flat_map(|_| bar.iter().cloned()).collect();
        let a = analyse_groove(&seq, 150.0, 2);
        assert_eq!(a.time_signature, "5/4", "tempo {} downbeats {:?}", a.tempo_bpm, a.downbeats);
        downbeats_on_grid(&a, 0.4, 5, 0);
        // (The last downbeat may fall on the silent tail.)
        for d in a.downbeats.iter().filter(|d| **d < 16.0 * 5.0 * 0.4 - 0.5) {
            let l = at(&a, d + 0.1);
            assert!(l == "Ebm" || l == "D#m", "beat 1 at {d} is {l}: {:?}", a.chords);
        }
    }

    #[test]
    fn waltz_is_three_four() {
        let bar = [(0, hits(1.0, 0.0, 0.4)), (1, hits(0.0, 0.5, 0.4)), (2, hits(0.0, 0.5, 0.4))];
        let roots = [(0, false), (7, false), (7, false), (0, false), (5, false), (0, false), (7, false), (0, false)];
        let a = analyse_groove(&bars(&roots, &bar, 16), 132.0, 1);
        assert_eq!(a.time_signature, "3/4", "tempo {}", a.tempo_bpm);
        downbeats_on_grid(&a, 60.0 / 132.0, 3, 0);
    }

    #[test]
    fn compound_ballad_is_six_eight() {
        let bar = [
            (0, hits(1.0, 0.0, 0.4)),
            (1, hits(0.0, 0.0, 0.3)),
            (2, hits(0.0, 0.0, 0.3)),
            (3, hits(0.3, 0.8, 0.4)),
            (4, hits(0.0, 0.0, 0.3)),
            (5, hits(0.0, 0.0, 0.3)),
        ];
        // Eighths at 132 BPM (dotted quarter 44): the beat tracker counts eighths.
        let roots = [(9, true), (5, false), (0, false), (7, false)];
        let a = analyse_groove(&bars(&roots, &bar, 12), 132.0, 1);
        assert_eq!(a.time_signature, "6/8", "tempo {}", a.tempo_bpm);
        downbeats_on_grid(&a, 60.0 / 132.0, 6, 0);
    }

    #[test]
    fn two_two_three_groove_is_seven_eight() {
        let bar = [
            (0, hits(1.0, 0.0, 0.5)),
            (1, hits(0.0, 0.0, 0.3)),
            (2, hits(0.0, 0.7, 0.5)),
            (3, hits(0.0, 0.0, 0.3)),
            (4, hits(0.6, 0.0, 0.5)),
            (5, hits(0.0, 0.6, 0.3)),
            (6, hits(0.0, 0.0, 0.3)),
        ];
        let roots = [(2, true), (0, false), (10, false), (9, false)];
        // Eighths at 144 BPM with sixteenth hats: the tracker counts eighths (≥ 140 → 7/8).
        let a = analyse_groove(&bars(&roots, &bar, 12), 144.0, 2);
        assert_eq!(a.time_signature, "7/8", "tempo {}", a.tempo_bpm);
        downbeats_on_grid(&a, 60.0 / 144.0, 7, 0);
    }

    #[test]
    fn rock_groove_is_four_four() {
        let bar = [
            (0, hits(1.0, 0.0, 0.5)),
            (1, hits(0.0, 0.9, 0.5)),
            (2, hits(0.8, 0.0, 0.5)),
            (3, hits(0.0, 0.9, 0.5)),
        ];
        let roots = [(0, false), (7, false), (9, true), (5, false)];
        let a = analyse_groove(&bars(&roots, &bar, 16), 120.0, 2);
        assert_eq!(a.time_signature, "4/4", "tempo {}", a.tempo_bpm);
        downbeats_on_grid(&a, 0.5, 4, 0);
        // The plain strummed songs (no drums) are 4/4 too.
        assert_eq!(analyse(&song(4), RATE, &AtomicBool::new(false), &mut |_| {}).unwrap().time_signature, "4/4");
    }

    #[test]
    fn infinite_input_keeps_numeric_tuning() {
        let mut x = synth::chord_tone(&[48, 60, 64, 67], 2.0, RATE, 0.0);
        x[5000] = f32::INFINITY;
        let a = analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!(a.tuning_cents.is_finite());
    }
}
