//! Time signature (meter) detection from beat-synchronous features.
//!
//! Every candidate bar length `M` (2…7 beats) is scored by how strongly the
//! beat-level features repeat with period `M`, using a *comb contrast*: the
//! mean of a lag curve at the multiples of `M` (M, 2M, … up to
//! [`MAX_LAG`]) minus its mean at the other lags. A sub-multiple of the true
//! period (2 for a 4-beat bar) hits the true peaks only every other tooth, a
//! super-multiple (8) misses half of them, so the true period stands out.
//! Three feature families vote:
//!
//! - **harmonic**: positive prominence of the treble+bass chroma
//!   self-similarity `sim(beat i, beat i + L)`; a dwell (one chord for many
//!   beats) gives a smooth ramp with no prominence, while a repeating
//!   progression (Take Five's Ebm 3 beats + Bbm 2 beats) peaks at its period;
//! - **chord changes**: zero-mean normalised autocorrelation of the pass-1
//!   chord changes plus inter-beat chroma novelty (asymmetric 3+2 or 2+2+3
//!   bars still repeat exactly every bar);
//! - **accents**: the same autocorrelation of kick, snare, hat, onset
//!   strength, low-band energy and level around each beat, each weighted by
//!   how uneven it is (a flat series carries no metre).
//!
//! A calibrated prior keeps 4/4 (and slightly 3/4) unless another metre is
//! clearly better; 2 must clearly beat 4, and 6 must clearly beat 3.

use super::band::BeatLevels;
use super::chords::{ChordSpan, N_STATE, Segment, first_near, sorted_by};

/// Bar lengths (beats per bar) that are considered.
pub const CANDIDATES: [usize; 6] = [2, 3, 4, 5, 6, 7];
/// Longest lag of the lag curves (beats).
pub const MAX_LAG: usize = 16;
/// A lag needs this many beat pairs to count.
const MIN_PAIRS: usize = 8;
/// Fewer beats than this: no evidence, 4/4.
const MIN_BEATS: usize = 16;

/// Feature weights in the total score.
const W_HARMONIC: f64 = 1.5;
const W_CHANGE: f64 = 0.6;
const W_ACCENT: f64 = 0.6;
/// Prior bonus per bar length (index = beats per bar).
const PRIOR: [f64; 8] = [0.0, 0.0, 0.0, 0.08, 0.25, 0.0, 0.0, 0.0];
/// A non-4 metre must beat 4/4 (prior included) by this much.
const MARGIN: f64 = 0.12;
/// 2 must beat 4, and 6 must beat 3, by these margins.
const TWO_OVER_FOUR: f64 = 0.35;
const SIX_OVER_THREE: f64 = 0.25;

/// `"5/4"` etc.
pub fn label(beats_per_bar: usize, beat_unit: usize) -> String {
    format!("{beats_per_bar}/{beat_unit}")
}

/// Note value of the beat: 6 and fast 7 count eighths (6/8, 7/8), the rest quarters.
pub fn beat_unit(beats_per_bar: usize, tempo_bpm: f64) -> usize {
    match beats_per_bar {
        6 => 8,
        7 if tempo_bpm >= 140.0 => 8,
        _ => 4,
    }
}

/// `(beats_per_bar, beat_unit)` of a track: `beats` (seconds), the beat
/// segments, the pass-1 chord spans, per-beat onset strength (`onset`, may be
/// empty) and drum/bass levels (`levels`, may be empty).
pub fn detect_meter(
    beats: &[f64],
    segs: &[Segment],
    spans: &[ChordSpan],
    onset: &[f32],
    levels: &BeatLevels,
    tempo_bpm: f64,
) -> (usize, usize) {
    let m = choose(&meter_scores(beats, segs, spans, onset, levels));
    (m, beat_unit(m, tempo_bpm))
}

/// Pick the bar length from the total scores (prior included).
pub fn choose(total: &[Option<f64>; 8]) -> usize {
    let Some(s4) = total[4] else { return 4 };
    let mut best = 4;
    for &m in &CANDIDATES {
        if let Some(v) = total[m]
            && v > total[best].unwrap_or(f64::NEG_INFINITY)
        {
            best = m;
        }
    }
    if best == 2 && total[2].is_some_and(|s2| s4 >= s2 - TWO_OVER_FOUR) {
        best = 4;
    }
    if best == 6
        && let (Some(s6), Some(s3)) = (total[6], total[3])
        && s3 >= s6 - SIX_OVER_THREE
    {
        best = 3;
    }
    if best != 4 && total[best].is_some_and(|v| v < s4 + MARGIN) {
        best = 4;
    }
    best
}

/// Total score per bar length (index = beats per bar, prior included;
/// `None` = not enough beats for that bar length). See the module docs.
pub fn meter_scores(
    beats: &[f64],
    segs: &[Segment],
    spans: &[ChordSpan],
    onset: &[f32],
    levels: &BeatLevels,
) -> [Option<f64>; 8] {
    let mut out = [None; 8];
    let n = beats.len();
    if n < MIN_BEATS {
        return out;
    }
    let chroma = beat_chroma(beats, segs);

    // Harmonic: positive prominence of the self-similarity lag curve.
    let mut sim = [f64::NAN; MAX_LAG + 2];
    sim[0] = 1.0;
    for (l, s) in sim.iter_mut().enumerate().skip(1) {
        let (mut sum, mut cnt) = (0.0f64, 0usize);
        for i in 0..n.saturating_sub(l) {
            if let (Some(a), Some(b)) = (&chroma[i], &chroma[i + l]) {
                sum += dot(a, b);
                cnt += 1;
            }
        }
        if cnt >= MIN_PAIRS {
            *s = sum / cnt as f64;
        }
    }
    let prom = prominence(&sim);

    // Chord changes + chroma novelty.
    let later = spans.get(1..).unwrap_or(&[]);
    let later_sorted = sorted_by(later, |s| s.start);
    let mut changes = 0usize;
    let change: Vec<f64> = (0..n)
        .map(|i| {
            let c = first_near(later, |s| s.start, later_sorted, beats[i], 0.08).is_some();
            changes += c as usize;
            let nov = match (i.checked_sub(1).and_then(|j| chroma[j].as_ref()), &chroma[i]) {
                (Some(a), Some(b)) => (1.0 - dot_treble(a, b)).max(0.0),
                _ => 0.0,
            };
            c as u8 as f64 + 0.5 * nov
        })
        .collect();
    let change_ac = autocorr(&change);
    let w_change = (changes as f64 / 6.0).min(1.0);

    // Accents.
    let series: [&[f32]; 6] = [&levels.kick, &levels.snare, onset, &levels.bass, &levels.hat, &levels.rms];
    let accents: Vec<(f64, Vec<f64>)> = series
        .iter()
        .filter(|s| s.len() == n)
        .map(|s| {
            let x: Vec<f64> = s.iter().map(|v| if v.is_finite() { (*v as f64).max(0.0) } else { 0.0 }).collect();
            (unevenness(&x), autocorr(&x))
        })
        .filter(|(w, _)| *w > 0.0)
        .collect();

    for &m in &CANDIDATES {
        let h = comb(&prom, m);
        let c = comb(&change_ac, m);
        // A series without a comb for `m` (near-silent, too flat for the
        // autocorrelation) is skipped, not allowed to veto the candidate.
        let (mut acc, mut ws) = (0.0, 0.0);
        for (w, ac) in &accents {
            if let Some(v) = comb(ac, m) {
                acc += w * v;
                ws += w;
            }
        }
        let a = if ws > 0.0 { acc / ws.max(1.0) } else { 0.0 };
        // Each family is optional: a flat / missing curve adds 0.
        out[m] = Some(W_HARMONIC * h.unwrap_or(0.0) + W_CHANGE * w_change * c.unwrap_or(0.0) + W_ACCENT * a + PRIOR[m]);
        // The metre needs at least two bars worth of lag teeth in range.
        if m * 2 > MAX_LAG.min(n.saturating_sub(MIN_PAIRS)) {
            out[m] = None;
        }
    }
    out
}

/// Positive prominence of the lag curve `sim` (lags 0…[`MAX_LAG`] + 1) at
/// lags 1…[`MAX_LAG`] over the mean of its neighbours. A lag where the curve
/// or a neighbour is missing (NaN) stays NaN: `NaN.max(0.0)` would be 0.0
/// and count as a tooth in [`comb`].
fn prominence(sim: &[f64; MAX_LAG + 2]) -> Vec<f64> {
    let mut prom = vec![f64::NAN; MAX_LAG + 1];
    for l in 1..=MAX_LAG {
        let d = sim[l] - 0.5 * (sim[l - 1] + sim[l + 1]);
        if d.is_finite() {
            prom[l] = d.max(0.0);
        }
    }
    prom
}

/// Unit 24-dim chroma (treble and half-weighted bass, each normalised) per
/// beat; `None` for silent beats or beats without a segment.
fn beat_chroma(beats: &[f64], segs: &[Segment]) -> Vec<Option<[f32; 24]>> {
    let mut energies: Vec<f32> = segs.iter().map(|s| s.energy).filter(|e| e.is_finite()).collect();
    energies.sort_by(f32::total_cmp);
    let med = energies.get(energies.len() / 2).copied().unwrap_or(0.0);
    let sorted = sorted_by(segs, |s| s.start);
    beats
        .iter()
        .map(|&b| {
            let s = &segs[first_near(segs, |s| s.start, sorted, b, 1e-6)?];
            let tn = s.treble.iter().map(|v| v * v).sum::<f32>().sqrt();
            if !tn.is_finite() || tn <= 1e-6 || !s.energy.is_finite() || s.energy < 0.03 * med {
                return None;
            }
            let bn = s.bass.iter().map(|v| v * v).sum::<f32>().sqrt();
            let bass_ok = bn.is_finite() && bn > 1e-6;
            let mut v = [0.0f32; 24];
            for k in 0..12 {
                v[k] = s.treble[k] / tn;
                if bass_ok {
                    v[12 + k] = 0.5 * s.bass[k] / bn;
                }
            }
            let norm = v.iter().map(|x| x * x).sum::<f32>().sqrt();
            (norm.is_finite() && norm > 0.0).then(|| v.map(|x| x / norm))
        })
        .collect()
}

fn dot(a: &[f32; 24], b: &[f32; 24]) -> f64 {
    a.iter().zip(b).map(|(x, y)| (*x as f64) * (*y as f64)).sum()
}

/// Cosine of the treble halves only (novelty).
fn dot_treble(a: &[f32; 24], b: &[f32; 24]) -> f64 {
    let (mut d, mut na, mut nb) = (0.0f64, 0.0f64, 0.0f64);
    for k in 0..12 {
        d += a[k] as f64 * b[k] as f64;
        na += (a[k] as f64).powi(2);
        nb += (b[k] as f64).powi(2);
    }
    if na <= 1e-12 || nb <= 1e-12 { 1.0 } else { d / (na.sqrt() * nb.sqrt()) }
}

/// Zero-mean, variance-normalised autocorrelation at lags 0…[`MAX_LAG`]
/// (NaN where fewer than [`MIN_PAIRS`] pairs or a flat series).
pub fn autocorr(x: &[f64]) -> Vec<f64> {
    let mut r = vec![f64::NAN; MAX_LAG + 1];
    let n = x.len();
    if n == 0 {
        return r;
    }
    let mean = x.iter().sum::<f64>() / n as f64;
    let var = x.iter().map(|v| (v - mean).powi(2)).sum::<f64>() / n as f64;
    if var.is_nan() || var <= 1e-12 {
        return r;
    }
    for (l, rl) in r.iter_mut().enumerate() {
        if n < l + MIN_PAIRS {
            break;
        }
        let s: f64 = (0..n - l).map(|i| (x[i] - mean) * (x[i + l] - mean)).sum();
        *rl = s / (n - l) as f64 / var;
    }
    r
}

/// Mean of `curve` at the multiples of `m` minus its mean at the other lags
/// (1…[`MAX_LAG`]); NaN lags are skipped. `None` with fewer than two valid
/// lags on either side.
pub fn comb(curve: &[f64], m: usize) -> Option<f64> {
    let (mut on, mut n_on, mut off, mut n_off) = (0.0, 0usize, 0.0, 0usize);
    for (l, v) in curve.iter().enumerate().take(MAX_LAG + 1).skip(1) {
        if !v.is_finite() {
            continue;
        }
        if l % m == 0 {
            on += v;
            n_on += 1;
        } else {
            off += v;
            n_off += 1;
        }
    }
    (n_on >= 2 && n_off >= 2).then(|| on / n_on as f64 - off / n_off as f64)
}

/// Weight (0…1) of an accent series by its coefficient of variation: a
/// series that is the same on every beat carries no metre.
fn unevenness(x: &[f64]) -> f64 {
    let n = x.len().max(1) as f64;
    let mean = x.iter().sum::<f64>() / n;
    if mean.is_nan() || mean <= 1e-9 {
        return 0.0;
    }
    let sd = (x.iter().map(|v| (v - mean).powi(2)).sum::<f64>() / n).sqrt();
    ((sd / mean - 0.2) / 0.6).clamp(0.0, 1.0)
}

/// Per-beat downbeat accent for [`super::chords::downbeat_phase_with_accents`]:
/// kick plus half the low band, each normalised and weighted by its
/// unevenness; `None` when neither varies (no drums, a steady bass).
pub fn downbeat_accents(levels: &BeatLevels, n: usize) -> Option<Vec<f32>> {
    let mut acc = vec![0.0f64; n];
    let mut any = false;
    for (s, w) in [(&levels.kick, 1.0), (&levels.bass, 0.5)] {
        if s.len() != n {
            continue;
        }
        let x: Vec<f64> = s.iter().map(|v| if v.is_finite() { (*v as f64).max(0.0) } else { 0.0 }).collect();
        let u = unevenness(&x);
        let peak = x.iter().cloned().fold(0.0, f64::max);
        if u > 0.0 && peak > 1e-9 {
            any = true;
            for (a, v) in acc.iter_mut().zip(&x) {
                *a += w * u * v / peak;
            }
        }
    }
    any.then(|| acc.into_iter().map(|v| v as f32).collect())
}

/// State with the longest total duration (the tonic chord of a vamp), if any.
pub fn tonic_state(spans: &[ChordSpan]) -> Option<usize> {
    let mut dur = [0.0f64; N_STATE];
    for s in spans {
        if s.state < N_STATE {
            dur[s.state] += (s.end - s.start).max(0.0);
        }
    }
    let (st, d) = dur.iter().enumerate().fold((0, 0.0), |a, (i, d)| if *d > a.1 { (i, *d) } else { a });
    (d > 0.0).then_some(st)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Pulse train: 1 at positions `on` within a period of `p`.
    fn pattern(n: usize, p: usize, on: &[usize]) -> Vec<f64> {
        (0..n).map(|i| if on.contains(&(i % p)) { 1.0 } else { 0.0 }).collect()
    }

    fn best_comb(x: &[f64]) -> usize {
        let ac = autocorr(x);
        *CANDIDATES.iter().max_by(|a, b| comb(&ac, **a).unwrap().total_cmp(&comb(&ac, **b).unwrap())).unwrap()
    }

    #[test]
    fn comb_contrast_finds_the_period_of_asymmetric_bars() {
        // 3+2 (Take Five), 2+2+3, waltz, 6/8 (strong 1, medium 4), 4/4.
        assert_eq!(best_comb(&pattern(80, 5, &[0, 3])), 5);
        assert_eq!(best_comb(&pattern(84, 7, &[0, 2, 4])), 7);
        assert_eq!(best_comb(&pattern(60, 3, &[0])), 3);
        // 6/8: the kick on 1 and the snare on 4 each repeat every 6 beats
        // (summed into one series they would look like 3: hence per-instrument series).
        assert_eq!(best_comb(&pattern(72, 6, &[0])), 6);
        assert_eq!(best_comb(&pattern(72, 6, &[3])), 6);
        let summed: Vec<f64> = (0..72).map(|i| [1.0, 0.0, 0.0, 0.8, 0.0, 0.0][i % 6]).collect();
        assert_eq!(best_comb(&summed), 3);
        assert_eq!(best_comb(&pattern(64, 4, &[0])), 4);
        // Flat and short series have no autocorrelation.
        assert!(autocorr(&[1.0; 40]).iter().all(|v| v.is_nan()));
        assert!(autocorr(&[1.0, 0.0, 1.0]).iter().skip(1).all(|v| v.is_nan()));
        assert_eq!(comb(&[f64::NAN; MAX_LAG + 1], 4), None);
    }

    #[test]
    fn choice_rules_prefer_four_over_two_and_three_over_six() {
        let mut t = [None; 8];
        for m in CANDIDATES {
            t[m] = Some(0.0);
        }
        assert_eq!(choose(&t), 4);
        // 2 slightly ahead of 4: still 4.
        t[2] = Some(0.3);
        t[4] = Some(0.1);
        assert_eq!(choose(&t), 4);
        t[2] = Some(0.6);
        assert_eq!(choose(&t), 2);
        // 6 slightly ahead of 3: 3.
        let mut t = [Some(0.0); 8];
        t[6] = Some(0.5);
        t[3] = Some(0.4);
        assert_eq!(choose(&t), 3);
        t[6] = Some(0.8);
        assert_eq!(choose(&t), 6);
        // Just above 4/4 is not enough; clearly above is.
        let mut t = [Some(0.0); 8];
        t[4] = Some(0.3);
        t[5] = Some(0.35);
        assert_eq!(choose(&t), 4);
        t[5] = Some(0.6);
        assert_eq!(choose(&t), 5);
        // No score for 4: no evidence at all.
        assert_eq!(choose(&[None; 8]), 4);
    }

    #[test]
    fn missing_lags_stay_missing_in_the_prominence() {
        let mut sim = [f64::NAN; MAX_LAG + 2];
        sim[0] = 1.0;
        // Only lags 1…6 are known; 3 and 6 peak.
        for (l, v) in [(1, 0.2), (2, 0.2), (3, 0.9), (4, 0.2), (5, 0.2), (6, 0.9)] {
            sim[l] = v;
        }
        let p = prominence(&sim);
        assert!((p[3] - 0.7).abs() < 1e-12);
        assert_eq!(p[4], 0.0);
        // Lag 6 has a missing neighbour (7), lags 7… are missing: NaN, not 0.
        assert!(p[6..].iter().all(|v| v.is_nan()), "{p:?}");
        // So the comb only sees the known lags: 4 has a single tooth → no score
        // (with zeros at 8, 12, 16 it would have had one).
        assert_eq!(comb(&p, 4), None);
    }

    /// One segment per beat with one pitch class per chord, cycling through
    /// `chords`; plus the beat times.
    fn solo_track(n: usize, chords: &[usize]) -> (Vec<f64>, Vec<Segment>) {
        let beats: Vec<f64> = (0..n).map(|i| i as f64 * 0.5).collect();
        let segs = beats
            .iter()
            .enumerate()
            .map(|(i, &b)| {
                let mut treble = [0.0f32; 12];
                treble[chords[i % chords.len()]] = 1.0;
                Segment { start: b, end: b + 0.5, treble, bass: [0.0; 12], energy: 1.0 }
            })
            .collect();
        (beats, segs)
    }

    #[test]
    fn near_silent_drum_channels_do_not_veto_the_metre() {
        // An acoustic solo in 3/4 (one chord per beat, repeating every bar)
        // and in 5/4: the drum channels are near-silent (1e-7, uneven but far
        // too quiet for an autocorrelation).
        for (chords, want) in [(vec![0, 4, 8], 3), (vec![0, 2, 4, 7, 9], 5)] {
            let n = 60;
            let (beats, segs) = solo_track(n, &chords);
            let tiny: Vec<f32> = (0..n).map(|i| if i % 2 == 0 { 1e-7 } else { 3e-7 }).collect();
            let levels = BeatLevels {
                kick: tiny.clone(),
                snare: tiny.clone(),
                hat: tiny.clone(),
                bass: vec![],
                rms: vec![0.5; n],
            };
            let scores = meter_scores(&beats, &segs, &[], &[], &levels);
            assert!(scores[4].is_some(), "{scores:?}");
            assert_eq!(choose(&scores), want, "{scores:?}");
            // NaN / negative levels are harmless too.
            let mut bad = levels.clone();
            bad.kick[3] = f32::NAN;
            bad.snare[5] = -1.0;
            bad.hat[7] = f32::INFINITY;
            assert_eq!(detect_meter(&beats, &segs, &[], &[], &bad, 120.0).0, want);
        }
    }

    #[test]
    fn units_and_labels() {
        assert_eq!(beat_unit(6, 90.0), 8);
        assert_eq!(beat_unit(7, 160.0), 8);
        assert_eq!(beat_unit(7, 120.0), 4);
        assert_eq!(beat_unit(5, 170.0), 4);
        assert_eq!(label(5, 4), "5/4");
        assert_eq!(
            detect_meter(&[0.0, 0.5], &[], &[], &[], &BeatLevels::default(), 120.0),
            (4, 4),
            "too few beats"
        );
    }
}
