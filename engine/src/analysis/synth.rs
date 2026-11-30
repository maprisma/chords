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

/// Drum hits of one beat (velocities 0…1).
#[derive(Clone, Copy, Debug, Default)]
pub struct Hits {
    pub kick: f32,
    pub snare: f32,
    pub hat: f32,
}

/// Simple kick (pitch drop 120→50 Hz), snare (190 Hz shell + noise) and
/// closed hat (differentiated noise) one-shots.
fn drum(kind: u8, rate: u32, seed: &mut u32) -> Vec<f32> {
    let n = (0.15 * rate as f32) as usize;
    let mut phase = 0.0f32;
    let mut prev = 0.0f32;
    (0..n)
        .map(|i| {
            let t = i as f32 / rate as f32;
            *seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            let r = (*seed >> 9) as f32 / (1u32 << 23) as f32 * 2.0 - 1.0;
            let hp = r - prev;
            prev = r;
            match kind {
                0 => {
                    phase += 2.0 * PI * (50.0 + 70.0 * (-t / 0.03).exp()) / rate as f32;
                    0.9 * phase.sin() * (-t / 0.12).exp()
                }
                1 => 0.35 * (2.0 * PI * 190.0 * t).sin() * (-t / 0.05).exp() + 0.3 * hp * (-t / 0.06).exp(),
                _ => 0.25 * hp * (-t / 0.012).exp(),
            }
        })
        .collect()
}

/// A band groove: per beat a chord (re-attacked like [`strummed`], quieter)
/// and drum hits; `sub` hats per beat (the extra ones at half the beat's hat
/// velocity) for an even subdivision.
pub fn groove(beats: &[(Vec<i32>, Hits)], bpm: f32, rate: u32, sub: usize) -> Vec<f32> {
    let beat = 60.0 / bpm;
    let len = (beat * rate as f32) as usize;
    let mut x = vec![0.0f32; ((beats.len() as f32 * beat + 0.5) * rate as f32) as usize];
    let mut seed: u32 = 777;
    for (b, (notes, hits)) in beats.iter().enumerate() {
        let t0 = (b as f32 * beat * rate as f32) as usize;
        let amp = 0.35 / notes.len().max(1) as f32;
        let tone: Vec<f32> = (0..len)
            .map(|i| {
                let t = i as f32 / rate as f32;
                let env = (-t * 3.0).exp();
                notes.iter().map(|&m| amp * env * (2.0 * PI * midi_hz(m as f32) * t).sin()).sum()
            })
            .collect();
        mix_at(&mut x, &tone, t0);
        for (kind, v) in [(0u8, hits.kick), (1, hits.snare), (2, hits.hat)] {
            if v > 0.0 {
                let d: Vec<f32> = drum(kind, rate, &mut seed).iter().map(|s| s * v).collect();
                mix_at(&mut x, &d, t0);
            }
        }
        for k in 1..sub.max(1) {
            if hits.hat > 0.0 {
                let d: Vec<f32> = drum(2, rate, &mut seed).iter().map(|s| s * 0.5 * hits.hat).collect();
                mix_at(&mut x, &d, t0 + k * len / sub);
            }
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

/// Karplus–Strong plucked string at `freq` Hz for `secs` seconds.
pub fn ks_pluck(freq: f32, secs: f32, rate: u32, amp: f32, seed: u32) -> Vec<f32> {
    let n = (secs * rate as f32) as usize;
    let period = (rate as f32 / freq).round().max(2.0) as usize;
    let mut s = seed.max(1);
    let mut buf: Vec<f32> = (0..period)
        .map(|_| {
            s = s.wrapping_mul(1664525).wrapping_add(1013904223);
            (s >> 9) as f32 / (1u32 << 23) as f32 * 2.0 - 1.0
        })
        .collect();
    let mut out = Vec::with_capacity(n);
    for i in 0..n {
        let a = buf[i % period];
        let b = buf[(i + 1) % period];
        out.push(amp * a);
        buf[i % period] = 0.996 * 0.5 * (a + b);
    }
    out
}

/// Mix `src` into `dst` starting at sample `at`.
pub fn mix_at(dst: &mut Vec<f32>, src: &[f32], at: usize) {
    if dst.len() < at + src.len() {
        dst.resize(at + src.len(), 0.0);
    }
    for (i, v) in src.iter().enumerate() {
        dst[at + i] += v;
    }
}

/// Harmonic tone (8 harmonics, 1/h) whose pitch follows `midi_at(t)`.
pub fn harmonic_tone(midi_at: impl Fn(f32) -> f32, secs: f32, rate: u32, amp: f32) -> Vec<f32> {
    let n = (secs * rate as f32) as usize;
    let mut phase = 0.0f64;
    (0..n)
        .map(|i| {
            let t = i as f32 / rate as f32;
            let f = midi_hz(midi_at(t)) as f64;
            phase += 2.0 * std::f64::consts::PI * f / rate as f64;
            let env = (t / 0.02).min(1.0) * ((secs - t) / 0.02).clamp(0.0, 1.0);
            let s: f64 = (1..=8).map(|h| (phase * h as f64).sin() / h as f64).sum();
            amp * env * s as f32 * 0.5
        })
        .collect()
}

/// Speech-like signal: syllables with gliding pitch (male range) and the
/// irregular pitch of a real voice (jitter ±30 cents at ~8 Hz), vowel
/// formants, breath noise, syllabic amplitude and noisy consonants.
pub fn speech_like(secs: f32, rate: u32, seed: u32) -> Vec<f32> {
    speech_like_with(secs, rate, seed, 95.0, 60.0, 0.05, 0.1)
}

/// [`speech_like`] with the syllable pitch range (`f_lo` … `f_lo + f_span`
/// Hz) and the pause after each syllable (`gap_lo` … `gap_lo + gap_span` s;
/// long pauses = clause-paused speech).
pub fn speech_like_with(secs: f32, rate: u32, seed: u32, f_lo: f32, f_span: f32, gap_lo: f32, gap_span: f32) -> Vec<f32> {
    let n = (secs * rate as f32) as usize;
    let mut out = vec![0.0f32; n];
    let mut seed = seed.max(1);
    let mut rnd = move || {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 9) as f32 / (1u32 << 23) as f32
    };
    let mut t0 = 0.0f32;
    let mut phase = 0.0f64;
    while t0 < secs - 0.4 {
        let syl = 0.15 + 0.2 * rnd();
        let f_start = f_lo + f_span * rnd();
        let f_end = f_lo + f_span * rnd();
        let (f1, f2) = [(700.0, 1200.0), (400.0, 2000.0), (300.0, 900.0), (550.0, 1700.0)][(rnd() * 3.99) as usize];
        let a = (t0 * rate as f32) as usize;
        let len = (syl * rate as f32) as usize;
        let (jp, jf) = (rnd() * std::f32::consts::TAU, 6.0 + 4.0 * rnd());
        for i in 0..len {
            if a + i >= n {
                break;
            }
            let u = i as f32 / len as f32;
            // Intonation: glide plus a hump in the middle.
            let tt = i as f32 / rate as f32;
            let jitter = 2f32.powf(0.3 * (2.0 * std::f32::consts::PI * jf * tt + jp).sin() / 12.0);
            let f = (f_start + (f_end - f_start) * u + 25.0 * (std::f32::consts::PI * u).sin()) * jitter;
            phase += 2.0 * std::f64::consts::PI * f as f64 / rate as f64;
            let env = (std::f32::consts::PI * u).sin().powi(2);
            let mut s = 0.0f32;
            for h in 1..=40 {
                let fh = f * h as f32;
                if fh > 5000.0 {
                    break;
                }
                let g = (-((fh - f1) / 150.0).powi(2)).exp() + 0.6 * (-((fh - f2) / 200.0).powi(2)).exp() + 0.05;
                s += g * (phase * h as f64).sin() as f32;
            }
            out[a + i] += 0.3 * env * s + 0.04 * env * (rnd() * 2.0 - 1.0);
        }
        // A noisy consonant after the syllable.
        let gap = gap_lo + gap_span * rnd();
        let b = a + len;
        for i in 0..(gap * rate as f32) as usize {
            if b + i < n {
                out[b + i] += 0.05 * (rnd() * 2.0 - 1.0);
            }
        }
        t0 += syl + gap;
    }
    out
}
