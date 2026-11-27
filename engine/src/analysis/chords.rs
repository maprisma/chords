//! Beat-synchronous chroma, chord templates, Viterbi decoding and the
//! Krumhansl–Schmuckler key finder.

use super::spectrum::ChromaFrame;

pub const SHARP_NAMES: [&str; 12] = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"];
pub const FLAT_NAMES: [&str; 12] = ["C", "Db", "D", "Eb", "E", "F", "Gb", "G", "Ab", "A", "Bb", "B"];

/// Chord qualities: label suffix, intervals, score prior (penalty).
/// The richer chords must beat the triad by this margin to be chosen.
pub const QUALITIES: [(&str, &[usize], f32); 7] = [
    ("", &[0, 4, 7], 0.0),
    ("m", &[0, 3, 7], 0.0),
    ("7", &[0, 4, 7, 10], 0.04),
    ("m7", &[0, 3, 7, 10], 0.04),
    ("maj7", &[0, 4, 7, 11], 0.07),
    ("sus2", &[0, 2, 7], 0.06),
    ("sus4", &[0, 5, 7], 0.06),
];
const Q_MAJ: usize = 0;
const Q_MIN: usize = 1;
const Q_7: usize = 2;
const Q_M7: usize = 3;
const Q_MAJ7: usize = 4;
const Q_SUS2: usize = 5;
const Q_SUS4: usize = 6;

/// Template weight of an interval: the third decides major/minor, so it
/// weighs most; the fifth (shared by both, and a strong harmonic) least.
fn interval_weight(iv: usize) -> f32 {
    match iv {
        0 => 1.0,
        3 | 4 => 1.2,
        7 => 0.8,
        10 | 11 => 0.9,
        _ => 1.0,
    }
}

/// A 7th / maj7 / sus chord needs its defining tone (the 7th, the 2nd, the
/// 4th) to be at least this strong relative to the third/fifth, else it pays
/// `GATE_PENALTY`: spurious 7ths come from harmonics and neighbour chords,
/// which are weaker than a played chord tone.
const GATE_RATIO: f32 = 0.6;
const GATE_PENALTY: f32 = 0.15;

fn defining_interval(q: usize) -> Option<usize> {
    match q {
        Q_7 | Q_M7 => Some(10),
        Q_MAJ7 => Some(11),
        Q_SUS2 => Some(2),
        Q_SUS4 => Some(5),
        _ => None,
    }
}

/// Gate penalty for a state on one beat's treble chroma.
pub fn gate_penalty(treble: &[f32; 12], st: usize) -> f32 {
    if st == N_STATE {
        return 0.0;
    }
    let q = state_quality(st);
    let Some(iv) = defining_interval(q) else { return 0.0 };
    let r = state_root(st);
    // Compare with a tone that is rarely doubled: the third (7th chords) or
    // the fifth (sus chords). The root is often doubled by the bass.
    let reference = match q {
        Q_7 | Q_MAJ7 => 4,
        Q_M7 => 3,
        _ => 7,
    };
    let base = treble[(r + reference) % 12];
    if base <= 1e-9 || treble[(r + iv) % 12] >= GATE_RATIO * base { 0.0 } else { GATE_PENALTY }
}

/// Bonus for chords that belong to the key (diatonic), scaled by the key
/// confidence: triads 0.06, sevenths and sus chords 0.03.
const KEY_TRIAD_BONUS: f32 = 0.05;
const KEY_EXT_BONUS: f32 = 0.03;
/// Chords outside the key pay a little (scaled by the key confidence).
const KEY_OUTSIDE_PENALTY: f32 = 0.06;

/// (degree, quality) pairs that belong to a major / minor key.
const MAJOR_DIATONIC: &[(usize, usize)] = &[
    (0, Q_MAJ), (2, Q_MIN), (4, Q_MIN), (5, Q_MAJ), (7, Q_MAJ), (9, Q_MIN),
    (7, Q_7), (0, Q_MAJ7), (5, Q_MAJ7), (2, Q_M7), (4, Q_M7), (9, Q_M7),
    (0, Q_SUS2), (0, Q_SUS4), (5, Q_SUS2), (7, Q_SUS4), (7, Q_SUS2), (2, Q_SUS4), (2, Q_SUS2),
];
const MINOR_DIATONIC: &[(usize, usize)] = &[
    // natural minor plus the major V and IV (harmonic / dorian minor, common in songs)
    (0, Q_MIN), (3, Q_MAJ), (5, Q_MIN), (5, Q_MAJ), (7, Q_MIN), (7, Q_MAJ), (8, Q_MAJ), (10, Q_MAJ),
    (7, Q_7), (7, Q_M7), (10, Q_7), (0, Q_M7), (5, Q_M7), (3, Q_MAJ7), (8, Q_MAJ7),
    (0, Q_SUS2), (0, Q_SUS4), (7, Q_SUS4), (10, Q_SUS2), (5, Q_SUS4), (5, Q_SUS2),
];

/// Key bonus for a chord state.
pub fn key_bonus(key: &Key, st: usize) -> f32 {
    if st == N_STATE || key.confidence < 0.5 {
        return 0.0;
    }
    let degree = (state_root(st) + 12 - key.root) % 12;
    let q = state_quality(st);
    let set = if key.minor { MINOR_DIATONIC } else { MAJOR_DIATONIC };
    if set.contains(&(degree, q)) {
        let b = if q == Q_MAJ || q == Q_MIN { KEY_TRIAD_BONUS } else { KEY_EXT_BONUS };
        b * key.confidence
    } else {
        -KEY_OUTSIDE_PENALTY * key.confidence
    }
}

/// Index of the "no chord" state.
pub const N_STATE: usize = 12 * QUALITIES.len();
pub const N_STATES: usize = N_STATE + 1;

/// Emission sharpness, switch penalty and bass weight.
const KAPPA: f32 = 15.0;
const SWITCH_PENALTY: f32 = 2.5;
/// With known downbeats: switching on a bar line is cheap, inside a bar dear.
const SWITCH_ON_DOWNBEAT: f32 = 1.5;
const SWITCH_IN_BAR: f32 = 5.0;
const BASS_WEIGHT: f32 = 0.2;
/// Score of the "N" state on non-silent beats.
const N_SCORE: f32 = 0.55;

pub fn state_root(s: usize) -> usize {
    s % 12
}
pub fn state_quality(s: usize) -> usize {
    s / 12
}

/// Chord label for a state, spelled with sharps or flats.
pub fn label(s: usize, flats: bool) -> String {
    if s == N_STATE {
        return "N".into();
    }
    let names = if flats { &FLAT_NAMES } else { &SHARP_NAMES };
    format!("{}{}", names[state_root(s)], QUALITIES[state_quality(s)].0)
}

fn templates() -> Vec<[f32; 12]> {
    let mut t = Vec::with_capacity(N_STATE);
    for (_, ivs, _) in QUALITIES.iter() {
        for root in 0..12 {
            let mut v = [0.0f32; 12];
            for iv in ivs.iter() {
                v[(root + iv) % 12] = interval_weight(*iv);
            }
            let norm = l2(&v);
            for x in v.iter_mut() {
                *x /= norm;
            }
            t.push(v);
        }
    }
    t
}

fn l2(v: &[f32; 12]) -> f32 {
    v.iter().map(|x| x * x).sum::<f32>().sqrt()
}

fn median(v: &mut [f32]) -> f32 {
    if v.is_empty() {
        return 0.0;
    }
    v.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let m = v.len() / 2;
    if v.len() % 2 == 1 { v[m] } else { 0.5 * (v[m - 1] + v[m]) }
}

/// One beat (segment) of beat-synchronous chroma.
#[derive(Clone, Debug)]
pub struct Segment {
    pub start: f64,
    pub end: f64,
    pub treble: [f32; 12],
    pub bass: [f32; 12],
    pub energy: f32,
}

/// Median chroma per segment between consecutive boundaries.
pub fn beat_sync(
    frames: &[ChromaFrame],
    hop_s: f64,
    offset_s: f64,
    boundaries: &[f64],
) -> Vec<Segment> {
    let mut segs = Vec::new();
    for w in boundaries.windows(2) {
        let (a, b) = (w[0], w[1]);
        if b - a < 1e-3 {
            continue;
        }
        let mut idx: Vec<usize> = (0..frames.len())
            .filter(|&i| {
                let t = offset_s + i as f64 * hop_s;
                t >= a && t < b
            })
            .collect();
        if idx.is_empty() {
            let mid = (a + b) / 2.0;
            let i = ((mid - offset_s) / hop_s).round().clamp(0.0, (frames.len().max(1) - 1) as f64);
            if frames.is_empty() {
                continue;
            }
            idx.push(i as usize);
        }
        let mut treble = [0.0f32; 12];
        let mut bass = [0.0f32; 12];
        for pc in 0..12 {
            let mut v: Vec<f32> = idx.iter().map(|&i| frames[i].treble[pc]).collect();
            treble[pc] = median(&mut v);
            let mut v: Vec<f32> = idx.iter().map(|&i| frames[i].bass[pc]).collect();
            bass[pc] = median(&mut v);
        }
        let mut e: Vec<f32> = idx.iter().map(|&i| frames[i].energy).collect();
        segs.push(Segment { start: a, end: b, treble, bass, energy: median(&mut e) });
    }
    segs
}

/// Score matrix `[segment][state]` (cosine similarity + bass bonus − prior).
pub fn scores(segs: &[Segment], key: Option<&Key>) -> Vec<[f32; N_STATES]> {
    let tpl = templates();
    let mut energies: Vec<f32> = segs.iter().map(|s| s.energy).collect();
    let med_energy = median(&mut energies);
    segs.iter()
        .map(|s| {
            let mut out = [0.0f32; N_STATES];
            let tn = l2(&s.treble);
            let silent = tn < 1e-6 || s.energy < 0.03 * med_energy;
            let bmax = s.bass.iter().cloned().fold(0.0f32, f32::max);
            for st in 0..N_STATE {
                if silent {
                    out[st] = 0.0;
                    continue;
                }
                let t = &tpl[st];
                let cos: f32 = (0..12).map(|i| s.treble[i] * t[i]).sum::<f32>() / tn;
                let bass = if bmax > 1e-6 { s.bass[state_root(st)] / bmax } else { 0.0 };
                out[st] = cos + BASS_WEIGHT * bass - QUALITIES[state_quality(st)].2 - gate_penalty(&s.treble, st)
                    + key.map(|k| key_bonus(k, st)).unwrap_or(0.0);
            }
            out[N_STATE] = if silent { 1.5 } else { N_SCORE };
            out
        })
        .collect()
}

/// Viterbi path through the chord states. Emissions `KAPPA * score`
/// (weighted by segment length relative to the median), switching costs
/// `SWITCH_PENALTY`.
pub fn viterbi(sc: &[[f32; N_STATES]], weights: &[f32], penalties: &[f32]) -> Vec<usize> {
    let n = sc.len();
    if n == 0 {
        return Vec::new();
    }
    let mut delta: Vec<f32> = (0..N_STATES).map(|s| KAPPA * weights[0] * sc[0][s]).collect();
    let mut back = vec![[0u8; N_STATES]; n];
    for i in 1..n {
        let (best_prev, best_v) =
            delta.iter().enumerate().fold((0usize, f32::NEG_INFINITY), |acc, (s, v)| {
                if *v > acc.1 { (s, *v) } else { acc }
            });
        let mut next = [0.0f32; N_STATES];
        for s in 0..N_STATES {
            let stay = delta[s];
            let switch = best_v - penalties[i];
            let (v, from) = if stay >= switch { (stay, s) } else { (switch, best_prev) };
            next[s] = v + KAPPA * weights[i] * sc[i][s];
            back[i][s] = from as u8;
        }
        delta = next.to_vec();
    }
    let mut s = delta
        .iter()
        .enumerate()
        .fold((0usize, f32::NEG_INFINITY), |acc, (s, v)| if *v > acc.1 { (s, *v) } else { acc })
        .0;
    let mut path = vec![0usize; n];
    for i in (0..n).rev() {
        path[i] = s;
        s = back[i][s] as usize;
    }
    path
}

/// Softmax probability of `state` among all states for one segment.
pub fn posterior(sc: &[f32; N_STATES], state: usize) -> f32 {
    let m = sc.iter().cloned().fold(f32::NEG_INFINITY, f32::max);
    let z: f32 = sc.iter().map(|v| (KAPPA * (v - m)).exp()).sum();
    (KAPPA * (sc[state] - m)).exp() / z
}

/// A decoded chord span.
#[derive(Clone, Debug, PartialEq)]
pub struct ChordSpan {
    pub start: f64,
    pub end: f64,
    pub state: usize,
    pub confidence: f32,
}

/// Decode segments into merged chord spans. `key` adds the diatonic bonus;
/// `downbeat[i]` (segment i starts a bar) makes bar-line changes cheaper.
pub fn decode(segs: &[Segment], key: Option<&Key>, downbeat: Option<&[bool]>) -> (Vec<ChordSpan>, Vec<usize>) {
    let sc = scores(segs, key);
    let penalties: Vec<f32> = (0..segs.len())
        .map(|i| match downbeat {
            Some(d) if d.get(i).copied().unwrap_or(false) => SWITCH_ON_DOWNBEAT,
            Some(_) => SWITCH_IN_BAR,
            None => SWITCH_PENALTY,
        })
        .collect();
    let mut lens: Vec<f32> = segs.iter().map(|s| (s.end - s.start) as f32).collect();
    let med = median(&mut lens).max(1e-3);
    let weights: Vec<f32> = segs.iter().map(|s| ((s.end - s.start) as f32 / med).min(1.5)).collect();
    let path = viterbi(&sc, &weights, &penalties);
    let mut spans: Vec<ChordSpan> = Vec::new();
    let mut acc: Vec<f32> = Vec::new();
    for (i, &st) in path.iter().enumerate() {
        let p = posterior(&sc[i], st);
        match spans.last_mut() {
            Some(last) if last.state == st => {
                last.end = segs[i].end;
                acc.push(p);
                last.confidence = acc.iter().sum::<f32>() / acc.len() as f32;
            }
            _ => {
                acc.clear();
                acc.push(p);
                spans.push(ChordSpan { start: segs[i].start, end: segs[i].end, state: st, confidence: p });
            }
        }
    }
    (spans, path)
}

/// Krumhansl–Kessler key profiles.
const MAJOR_PROFILE: [f32; 12] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88];
const MINOR_PROFILE: [f32; 12] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17];

fn pearson(a: &[f32; 12], b: &[f32; 12]) -> f32 {
    let ma = a.iter().sum::<f32>() / 12.0;
    let mb = b.iter().sum::<f32>() / 12.0;
    let (mut num, mut da, mut db) = (0.0f32, 0.0f32, 0.0f32);
    for i in 0..12 {
        num += (a[i] - ma) * (b[i] - mb);
        da += (a[i] - ma).powi(2);
        db += (b[i] - mb).powi(2);
    }
    if da <= 1e-12 || db <= 1e-12 { 0.0 } else { num / (da.sqrt() * db.sqrt()) }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Key {
    pub root: usize,
    pub minor: bool,
    pub confidence: f32,
}

impl Key {
    /// Conventional spelling of the tonic.
    pub fn uses_flats(&self) -> bool {
        if self.minor {
            // D G C F Bb Eb minor use flats.
            matches!(self.root, 2 | 7 | 0 | 5 | 10 | 3)
        } else {
            // F Bb Eb Ab Db major use flats.
            matches!(self.root, 5 | 10 | 3 | 8 | 1)
        }
    }

    pub fn root_name(&self) -> &'static str {
        let names = if self.uses_flats() { &FLAT_NAMES } else { &SHARP_NAMES };
        names[self.root]
    }
}

/// Key of a summed chroma vector.
pub fn find_key(chroma: &[f32; 12]) -> Option<Key> {
    if chroma.iter().all(|v| *v <= 0.0) {
        return None;
    }
    let mut results: Vec<(f32, usize, bool)> = Vec::with_capacity(24);
    for root in 0..12 {
        for (minor, prof) in [(false, &MAJOR_PROFILE), (true, &MINOR_PROFILE)] {
            let mut rot = [0.0f32; 12];
            for i in 0..12 {
                rot[(root + i) % 12] = prof[i];
            }
            results.push((pearson(chroma, &rot), root, minor));
        }
    }
    results.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));
    let (r, root, minor) = results[0];
    Some(Key { root, minor, confidence: r.clamp(0.0, 1.0) })
}

/// Downbeat phase (0..4, 4/4 assumed): the beat position where chord changes
/// happen most often; ties broken by chroma novelty.
pub fn downbeat_phase(beats: &[f64], spans: &[ChordSpan], segs: &[Segment]) -> usize {
    if beats.len() < 4 {
        return 0;
    }
    let mut votes = [0.0f64; 4];
    let tol = 0.08;
    for (i, b) in beats.iter().enumerate() {
        if spans.iter().skip(1).any(|s| (s.start - b).abs() < tol) {
            votes[i % 4] += 1.0;
        }
        // Novelty: chroma distance between the segments around this beat.
        let after = segs.iter().position(|s| (s.start - b).abs() < tol);
        if let Some(j) = after
            && j > 0
        {
            let (x, y) = (&segs[j - 1].treble, &segs[j].treble);
            let (nx, ny) = (l2(x).max(1e-9), l2(y).max(1e-9));
            let cos: f32 = (0..12).map(|k| x[k] * y[k]).sum::<f32>() / (nx * ny);
            votes[i % 4] += 0.1 * (1.0 - cos as f64);
        }
    }
    (0..4).max_by(|a, b| votes[*a].partial_cmp(&votes[*b]).unwrap()).unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seg(pcs: &[usize], bass: usize) -> Segment {
        let mut treble = [0.0f32; 12];
        for p in pcs {
            treble[*p] = 1.0;
        }
        let mut b = [0.0f32; 12];
        b[bass] = 1.0;
        Segment { start: 0.0, end: 1.0, treble, bass: b, energy: 1.0 }
    }

    fn best(s: &Segment) -> String {
        let sc = scores(std::slice::from_ref(s), None);
        let st = (0..N_STATES).max_by(|a, b| sc[0][*a].partial_cmp(&sc[0][*b]).unwrap()).unwrap();
        label(st, false)
    }

    #[test]
    fn templates_pick_qualities() {
        assert_eq!(best(&seg(&[0, 4, 7], 0)), "C");
        assert_eq!(best(&seg(&[9, 0, 4], 9)), "Am");
        assert_eq!(best(&seg(&[2, 6, 9, 0], 2)), "D7");
        assert_eq!(best(&seg(&[9, 0, 4, 7], 9)), "Am7");
        assert_eq!(best(&seg(&[5, 9, 0, 4], 5)), "Fmaj7");
        assert_eq!(best(&seg(&[2, 7, 9], 2)), "Dsus4");
        assert_eq!(best(&seg(&[2, 4, 9], 2)), "Dsus2");
    }

    #[test]
    fn viterbi_suppresses_single_flicker() {
        let c = seg(&[0, 4, 7], 0);
        // A weak, noisy beat in the middle (mostly C with an extra note).
        let mut noisy = c.clone();
        noisy.treble[2] = 0.9;
        noisy.treble[0] = 0.6;
        let segs: Vec<Segment> = (0..9)
            .map(|i| {
                let mut s = if i == 4 { noisy.clone() } else { c.clone() };
                s.start = i as f64;
                s.end = i as f64 + 1.0;
                s
            })
            .collect();
        let (spans, _) = decode(&segs, None, None);
        assert_eq!(spans.len(), 1, "{spans:?}");
        assert_eq!(label(spans[0].state, false), "C");
    }

    #[test]
    fn key_of_scales() {
        // G major scale weighted towards the tonic triad.
        let mut c = [0.0f32; 12];
        for (pc, w) in [(7, 3.0), (9, 1.0), (11, 2.0), (0, 1.0), (2, 2.5), (4, 1.0), (6, 1.0)] {
            c[pc] = w;
        }
        let k = find_key(&c).unwrap();
        assert_eq!((k.root, k.minor), (7, false));
        assert_eq!(k.root_name(), "G");
        // A harmonic minor.
        let mut c = [0.0f32; 12];
        for (pc, w) in [(9, 3.0), (11, 1.0), (0, 2.5), (2, 1.0), (4, 2.5), (5, 1.0), (8, 1.0)] {
            c[pc] = w;
        }
        let k = find_key(&c).unwrap();
        assert_eq!((k.root, k.minor), (9, true));
    }

    #[test]
    fn key_spelling() {
        assert_eq!(Key { root: 10, minor: false, confidence: 1.0 }.root_name(), "Bb");
        assert_eq!(Key { root: 6, minor: false, confidence: 1.0 }.root_name(), "F#");
        assert_eq!(Key { root: 1, minor: true, confidence: 1.0 }.root_name(), "C#");
        assert_eq!(label(10, true), "Bb");
        assert_eq!(label(N_STATE, true), "N");
    }
}
