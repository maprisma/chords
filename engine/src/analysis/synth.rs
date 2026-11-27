//! Synthetic test signals (tests only).

use std::f32::consts::PI;

pub fn midi_hz(m: f32) -> f32 {
    440.0 * 2f32.powf((m - 69.0) / 12.0)
}

/// Steady sum of sines for the given MIDI notes, `detune` in semitones.
pub fn chord_tone(notes: &[i32], secs: f32, rate: u32, detune: f32) -> Vec<f32> {
    let n = (secs * rate as f32) as usize;
    let amp = 0.8 / notes.len() as f32;
    (0..n)
        .map(|i| {
            let t = i as f32 / rate as f32;
            notes
                .iter()
                .map(|&m| amp * (2.0 * PI * midi_hz(m as f32 + detune) * t).sin())
                .sum()
        })
        .collect()
}

/// Notes (bass + triad/tetrad in octave 4) of a chord given as root pitch
/// class and intervals.
pub fn voicing(root_pc: i32, intervals: &[i32]) -> Vec<i32> {
    let mut v = vec![48 + root_pc];
    for iv in intervals {
        v.push(60 + root_pc + iv);
    }
    v
}

/// "Strummed" chords: every beat the chord is re-attacked with a decaying
/// envelope, plus a short noise click. `chords` = (notes, beats).
pub fn strummed(chords: &[(Vec<i32>, usize)], bpm: f32, rate: u32) -> Vec<f32> {
    let beat = 60.0 / bpm;
    let total_beats: usize = chords.iter().map(|c| c.1).sum();
    let n = ((total_beats as f32 * beat + 0.5) * rate as f32) as usize;
    let mut x = vec![0.0f32; n];
    let mut seed: u32 = 12345;
    let mut b = 0usize;
    for (notes, beats) in chords {
        for _ in 0..*beats {
            let t0 = (b as f32 * beat * rate as f32) as usize;
            let len = (beat * rate as f32) as usize;
            let amp = 0.6 / notes.len() as f32;
            for i in 0..len {
                if t0 + i >= n {
                    break;
                }
                let t = i as f32 / rate as f32;
                let env = (-t * 3.0).exp();
                let mut s = 0.0;
                for &m in notes {
                    s += amp * env * (2.0 * PI * midi_hz(m as f32) * t).sin();
                }
                if i < (0.01 * rate as f32) as usize {
                    seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                    let r = (seed >> 9) as f32 / (1u32 << 23) as f32 * 2.0 - 1.0;
                    s += 0.15 * r * (1.0 - i as f32 / (0.01 * rate as f32));
                }
                x[t0 + i] += s;
            }
            b += 1;
        }
    }
    x
}

/// Click track: 10 ms decaying 1.5 kHz bursts at `bpm`.
pub fn click_track(bpm: f32, secs: f32, rate: u32) -> Vec<f32> {
    let n = (secs * rate as f32) as usize;
    let mut x = vec![0.0f32; n];
    let period = 60.0 / bpm * rate as f32;
    let click = (0.02 * rate as f32) as usize;
    let mut k = 0usize;
    loop {
        let t0 = (k as f32 * period).round() as usize;
        if t0 >= n {
            break;
        }
        for i in 0..click {
            if t0 + i >= n {
                break;
            }
            let t = i as f32 / rate as f32;
            x[t0 + i] += 0.8 * (-t * 300.0).exp() * (2.0 * PI * 1500.0 * t).sin();
        }
        k += 1;
    }
    x
}

/// Eighth-note click track: loud clicks on the beats, softer ones between.
pub fn click_track_eighths(bpm: f32, secs: f32, rate: u32) -> Vec<f32> {
    let beats = click_track(bpm, secs, rate);
    let half = (60.0 / bpm / 2.0 * rate as f32).round() as usize;
    let mut x = beats.clone();
    for (i, v) in beats.iter().enumerate() {
        if i + half < x.len() {
            x[i + half] += 0.5 * v;
        }
    }
    x
}
