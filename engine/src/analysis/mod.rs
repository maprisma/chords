//! Chord, beat and key analysis of a mono 22050 Hz signal.

pub mod band;
pub mod beats;
pub mod chords;
pub mod melody;
pub mod spectrum;
pub mod tagger;
mod tagger_mel;
#[cfg(test)]
pub mod synth;

use crate::protocol::{EResult, ErrorCode, err};
use serde::Serialize;
use std::sync::atomic::{AtomicBool, Ordering};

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
    (x * 1000.0).round() / 1000.0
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
    analyse_melody_with_capture(x, rate, beats, key, tag, stereo_pcm, melody::CaptureLevel::Max, cancel, progress)
}

#[allow(clippy::too_many_arguments)]
pub fn analyse_melody_with_capture(
    x: &[f32],
    rate: u32,
    beats: Option<Vec<f64>>,
    key: Option<melody::ScaleKey>,
    tag: Option<&tagger::TagTrack>,
    stereo_pcm: Option<(&[f32], usize, u32)>,
    capture: melody::CaptureLevel,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<melody::Melody> {
    progress(0.0);
    let beats = match beats {
        Some(b) => b,
        None => beats::beats(x, rate, cancel)?.beats,
    };
    progress(0.3);
    let m = melody::melody_in_key_with_capture(x, rate, &beats, key, tag, stereo_pcm, capture, cancel)?;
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
    let duration = x.len() as f64 / rate as f64;
    progress(0.0);
    let raw = band::extract(x, rate, cancel)?;
    progress(0.7);
    let beats = match beats {
        Some(b) => b,
        None => beats::beats(x, rate, cancel)?.beats,
    };
    let chords = chords.unwrap_or_default();
    let mel = melody.unwrap_or_default();
    let tuning = match tuning_cents {
        Some(tc) => (tc / 100.0) as f32,
        None => spectrum::chroma(x, rate, cancel)?.tuning,
    };
    let out = raw.finalize_with_tag(&beats, &chords, &mel, tuning, duration, tag);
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
    let duration = x.len() as f64 / rate as f64;
    progress(0.0);
    // Melody and band extraction run on their own threads, next to chroma and beats.
    let (chroma, br, trans, band_raw) = std::thread::scope(|sc| {
        let mel = sc.spawn(|| melody::transcribe_with_capture(x, rate, tag, stereo_pcm, capture, cancel));
        let bnd = sc.spawn(|| band::extract(x, rate, cancel));
        let chords = (|| -> EResult<_> {
            let c = spectrum::chroma(x, rate, cancel)?;
            progress(0.3);
            let b = beats::beats(x, rate, cancel)?;
            progress(0.5);
            Ok((c, b))
        })();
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
    let mel = trans.with_sections(&br.beats, key.as_ref().map(|k| melody::ScaleKey { root: k.root, minor: k.minor }));
    // Pass 1 finds the bar lines, pass 2 prefers chord changes on them.
    let (spans1, _) = chords::decode(&segs, key.as_ref(), None);
    let phase1 = chords::downbeat_phase(&br.beats, &spans1, &segs);
    let on_bar: Vec<bool> = segs
        .iter()
        .map(|s| {
            br.beats
                .iter()
                .position(|b| (b - s.start).abs() < 1e-6)
                .is_some_and(|j| j % 4 == phase1)
        })
        .collect();
    let (mut spans, _) = if br.beats.len() >= 8 {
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

    let phase = chords::downbeat_phase(&br.beats, &spans, &segs);
    let downbeats: Vec<f64> =
        br.beats.iter().enumerate().filter(|(i, _)| i % 4 == phase).map(|(_, b)| r3(*b)).collect();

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

    #[test]
    fn infinite_input_keeps_numeric_tuning() {
        let mut x = synth::chord_tone(&[48, 60, 64, 67], 2.0, RATE, 0.0);
        x[5000] = f32::INFINITY;
        let a = analyse(&x, RATE, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!(a.tuning_cents.is_finite());
    }
}
