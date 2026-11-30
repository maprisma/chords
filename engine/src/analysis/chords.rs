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

/// First frame index `i` (0…n) with `offset_s + i * hop_s >= t`, computed
/// with exactly that expression: a guess from the division, then corrected
/// step by step (frame times grow with `i`, so the frames in `[a, b)` are
/// the range `first_frame_at(a)..first_frame_at(b)`).
fn first_frame_at(n: usize, hop_s: f64, offset_s: f64, t: f64) -> usize {
    let time = |i: usize| offset_s + i as f64 * hop_s;
    let guess = if hop_s > 0.0 { ((t - offset_s) / hop_s).ceil() } else { 0.0 };
    // `as usize` saturates (NaN → 0); the loops below make it exact.
    let mut i = (guess.max(0.0) as usize).min(n);
    while i > 0 && time(i - 1) >= t {
        i -= 1;
    }
    while i < n && time(i) < t {
        i += 1;
    }
    i
}

/// Whether `key` never decreases along `items` (NaN counts as unsorted).
pub fn sorted_by<T>(items: &[T], key: impl Fn(&T) -> f64) -> bool {
    items.windows(2).all(|w| key(&w[0]) <= key(&w[1]))
}

/// Index of the first item whose `key` is within `tol` of `x`
/// (`|key - x| < tol`). Binary search when the keys are `sorted` (see
/// [`sorted_by`]; the beats, segments and chord spans of one analysis are),
/// else a scan.
pub fn first_near<T>(items: &[T], key: impl Fn(&T) -> f64, sorted: bool, x: f64, tol: f64) -> Option<usize> {
    if !sorted {
        return items.iter().position(|it| (key(it) - x).abs() < tol);
    }
    // `key - x <= -tol` holds for a prefix; the first item after it is the
    // only candidate (every later one is at least as far above `x`).
    let p = items.partition_point(|it| key(it) - x <= -tol);
    items.get(p).filter(|it| (key(it) - x).abs() < tol).map(|_| p)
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
        // The frames with a <= t < b: one index range, found in O(1) (a scan
        // of all frames per beat was O(beats x frames) on long tracks).
        // (`t >= NaN` never holds: a NaN bound selects no frame.)
        let (lo, hi) = if a.is_nan() || b.is_nan() {
            (0, 0)
        } else {
            (first_frame_at(frames.len(), hop_s, offset_s, a), first_frame_at(frames.len(), hop_s, offset_s, b))
        };
        let mut idx: Vec<usize> = (lo..hi.max(lo)).collect();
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
    // Non-finite bins count as empty; a huge profile is scaled down first
    // (Pearson is scale-free; normal profiles are used unchanged), so the
    // correlation cannot overflow to NaN.
    let mut c = *chroma;
    for v in c.iter_mut() {
        if !v.is_finite() {
            *v = 0.0;
        }
    }
    let peak = c.iter().fold(0.0f32, |m, v| m.max(v.abs()));
    if peak > 1e15 {
        for v in c.iter_mut() {
            *v /= peak;
        }
    }
    let chroma = &c;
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

/// Extra vote of a chord change by the length of the chord it starts
/// (relative to a bar, at most one bar) and for the tonic (the chord with
/// the longest total time): in a 3+2 bar the 3-beat tonic starts the bar.
const DWELL_VOTE: f64 = 0.5;
const TONIC_VOTE: f64 = 0.3;
/// Weight of a full-strength downbeat accent (kick / low band) per beat.
const ACCENT_VOTE: f64 = 0.35;

/// Votes per bar position (0..beats_per_bar): 1 per chord change, plus 0.1 ×
/// chroma novelty; `weighted` adds the dwell and tonic votes.
fn phase_votes(beats: &[f64], spans: &[ChordSpan], segs: &[Segment], beats_per_bar: usize, weighted: bool) -> Vec<f64> {
    let bpb = beats_per_bar.max(1);
    let mut votes = vec![0.0f64; bpb];
    let tol = 0.08;
    let later_spans = spans.get(1..).unwrap_or(&[]);
    let spans_sorted = sorted_by(later_spans, |s| s.start);
    let segs_sorted = sorted_by(segs, |s| s.start);
    let (tonic, beat_len) = if weighted {
        let mut d: Vec<f32> = beats.windows(2).map(|w| (w[1] - w[0]) as f32).filter(|d| *d > 0.0).collect();
        (super::meter::tonic_state(spans), (median(&mut d) as f64).max(1e-3))
    } else {
        (None, 1.0)
    };
    for (i, b) in beats.iter().enumerate() {
        if let Some(k) = first_near(later_spans, |s| s.start, spans_sorted, *b, tol) {
            votes[i % bpb] += 1.0;
            if weighted {
                let s = &later_spans[k];
                let dwell = (s.end - s.start) / beat_len / bpb as f64;
                votes[i % bpb] += DWELL_VOTE * dwell.clamp(0.0, 1.0);
                if tonic == Some(s.state) {
                    votes[i % bpb] += TONIC_VOTE;
                }
            }
        }
        // Novelty: chroma distance between the segments around this beat.
        let after = first_near(segs, |s| s.start, segs_sorted, *b, tol);
        if let Some(j) = after
            && j > 0
        {
            let (x, y) = (&segs[j - 1].treble, &segs[j].treble);
            let (nx, ny) = (l2(x).max(1e-9), l2(y).max(1e-9));
            let cos: f32 = (0..12).map(|k| x[k] * y[k]).sum::<f32>() / (nx * ny);
            votes[i % bpb] += 0.1 * (1.0 - cos as f64);
        }
    }
    votes
}

/// Position of the largest vote (the last one on ties).
fn arg_max(votes: &[f64]) -> usize {
    (0..votes.len()).max_by(|a, b| votes[*a].total_cmp(&votes[*b])).unwrap_or(0)
}

/// Downbeat phase (0..beats_per_bar, any bar length ≥ 2): the beat position
/// where chord changes happen most often, weighted by the length of the
/// chord they start and the tonic; ties broken by chroma novelty.
pub fn downbeat_phase(beats: &[f64], spans: &[ChordSpan], segs: &[Segment], beats_per_bar: usize) -> usize {
    downbeat_phase_with_accents(beats, spans, segs, beats_per_bar, None)
}

/// [`downbeat_phase`] plus per-beat downbeat accents (`accents[i]` for
/// `beats[i]`, any scale; e.g. kick and low-band strength): the strongest
/// accent counts [`ACCENT_VOTE`] per beat.
pub fn downbeat_phase_with_accents(
    beats: &[f64],
    spans: &[ChordSpan],
    segs: &[Segment],
    beats_per_bar: usize,
    accents: Option<&[f32]>,
) -> usize {
    let bpb = beats_per_bar.max(2);
    if beats.len() < bpb {
        return 0;
    }
    let mut votes = phase_votes(beats, spans, segs, bpb, true);
    if let Some(acc) = accents.filter(|a| a.len() == beats.len()) {
        let peak = acc.iter().filter(|v| v.is_finite()).fold(0.0f32, |m, v| m.max(*v));
        if peak > 1e-9 {
            for (i, a) in acc.iter().enumerate() {
                if a.is_finite() {
                    votes[i % bpb] += ACCENT_VOTE * (a / peak).max(0.0) as f64;
                }
            }
        }
    }
    arg_max(&votes)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Tiny deterministic generator for the equivalence tests.
    struct Lcg(u64);
    impl Lcg {
        fn next(&mut self) -> f64 {
            self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (self.0 >> 11) as f64 / (1u64 << 53) as f64
        }
    }

    /// The frame selection of `beat_sync` before the O(1) range (agy M7).
    fn old_frames_in(n: usize, hop_s: f64, offset_s: f64, a: f64, b: f64) -> Vec<usize> {
        (0..n)
            .filter(|&i| {
                let t = offset_s + i as f64 * hop_s;
                t >= a && t < b
            })
            .collect()
    }

    /// agy M7: the O(1) frame range of `beat_sync` picks exactly the frames
    /// the old scan of all frames picked, also for bounds right on frame
    /// times and outside the track; `first_near` equals the old linear
    /// `position` on sorted and unsorted lists; the downbeat vote core is unchanged.
    #[test]
    fn linear_time_lookups_equal_the_old_scans() {
        let mut rng = Lcg(7);
        let (hop_s, offset_s) = (2048.0 / 22050.0, 2048.0 / 22050.0);
        let n = 3000;
        let mut bounds: Vec<f64> = vec![-1.0, 0.0];
        let mut t = 0.0;
        while t < n as f64 * hop_s + 2.0 {
            t += 0.05 + rng.next();
            bounds.push(t);
        }
        // Bounds exactly on frame times, and the 0.5 s grid.
        bounds.extend((0..200).map(|i| offset_s + (i * 7) as f64 * hop_s));
        bounds.extend((1..400).map(|i| i as f64 * 0.5));
        bounds.sort_by(f64::total_cmp);
        for w in bounds.windows(2) {
            let (lo, hi) = (first_frame_at(n, hop_s, offset_s, w[0]), first_frame_at(n, hop_s, offset_s, w[1]));
            assert_eq!((lo..hi.max(lo)).collect::<Vec<_>>(), old_frames_in(n, hop_s, offset_s, w[0], w[1]), "{w:?}");
        }
        assert_eq!(first_frame_at(0, hop_s, offset_s, 5.0), 0);
        // Whole segments via beat_sync, NaN and infinite bounds included.
        let frames: Vec<ChromaFrame> = (0..n)
            .map(|i| ChromaFrame { treble: [i as f32; 12], bass: [(n - i) as f32; 12], energy: i as f32 })
            .collect();
        let mut odd = bounds.clone();
        odd.insert(5, f64::NAN);
        odd.push(f64::INFINITY);
        odd.insert(0, f64::NEG_INFINITY);
        let segs = beat_sync(&frames, hop_s, offset_s, &odd);
        let mut k = 0;
        for w in odd.windows(2) {
            if w[1] - w[0] < 1e-3 {
                continue;
            }
            let idx = old_frames_in(n, hop_s, offset_s, w[0], w[1]);
            let s = &segs[k];
            k += 1;
            if !idx.is_empty() {
                let mut e: Vec<f32> = idx.iter().map(|&i| frames[i].energy).collect();
                assert_eq!(s.energy, median(&mut e), "{w:?}");
            }
        }
        assert_eq!(k, segs.len());

        // first_near against the linear position.
        let sorted: Vec<f64> = (0..2000).map(|i| i as f64 * 0.5 + 0.03 * rng.next()).collect();
        let mut unsorted = sorted.clone();
        unsorted.swap(10, 1500);
        for list in [&sorted, &unsorted] {
            let is_sorted = sorted_by(list, |v| *v);
            assert_eq!(is_sorted, std::ptr::eq(list, &sorted));
            for k in 0..3000 {
                let x = k as f64 * 0.3337 + if k % 5 == 0 { 0.0 } else { 0.05 * rng.next() };
                for tol in [1e-6, 0.08] {
                    let old = list.iter().position(|b| (b - x).abs() < tol);
                    assert_eq!(first_near(list, |b| *b, is_sorted, x, tol), old, "x={x} tol={tol}");
                }
                // Exactly on an item (the segment starts are beat times).
                let v = list[k % list.len()];
                assert_eq!(first_near(list, |b| *b, is_sorted, v, 1e-6), list.iter().position(|b| (b - v).abs() < 1e-6));
            }
        }

        // downbeat_phase against its old definition.
        let old_phase = |beats: &[f64], spans: &[ChordSpan], segs: &[Segment]| -> usize {
            if beats.len() < 4 {
                return 0;
            }
            let mut votes = [0.0f64; 4];
            for (i, b) in beats.iter().enumerate() {
                if spans.iter().skip(1).any(|s| (s.start - b).abs() < 0.08) {
                    votes[i % 4] += 1.0;
                }
                if let Some(j) = segs.iter().position(|s| (s.start - b).abs() < 0.08)
                    && j > 0
                {
                    let (x, y) = (&segs[j - 1].treble, &segs[j].treble);
                    let (nx, ny) = (l2(x).max(1e-9), l2(y).max(1e-9));
                    let cos: f32 = (0..12).map(|k| x[k] * y[k]).sum::<f32>() / (nx * ny);
                    votes[i % 4] += 0.1 * (1.0 - cos as f64);
                }
            }
            (0..4).max_by(|a, b| votes[*a].partial_cmp(&votes[*b]).unwrap()).unwrap_or(0)
        };
        for trial in 0..20 {
            let beats: Vec<f64> = (0..400).map(|i| i as f64 * 0.5 + 0.01 * rng.next()).collect();
            let segs: Vec<Segment> = beats
                .iter()
                .map(|&b| {
                    let mut s = seg(&[(rng.next() * 12.0) as usize % 12, 4, 7], 0);
                    s.start = b + if rng.next() < 0.2 { 0.1 } else { 0.0 };
                    s.end = b + 0.5;
                    s
                })
                .collect();
            let mut spans = Vec::new();
            let mut at = 0.0;
            while at < 200.0 {
                spans.push(ChordSpan { start: at, end: at + 2.0, state: 0, confidence: 1.0 });
                at += 0.5 * (1 + (rng.next() * 8.0) as usize) as f64 + if trial % 2 == 0 { 0.0 } else { 0.07 };
            }
            // The unweighted vote core in 4/4 is the old definition.
            assert_eq!(arg_max(&phase_votes(&beats, &spans, &segs, 4, false)), old_phase(&beats, &spans, &segs), "trial {trial}");
        }
    }

    /// Beats every 0.5 s and one segment per beat for the chords `per_beat`.
    fn vamp(per_beat: &[usize], bars: usize) -> (Vec<f64>, Vec<ChordSpan>, Vec<Segment>) {
        let n = per_beat.len() * bars;
        let beats: Vec<f64> = (0..n).map(|i| i as f64 * 0.5).collect();
        let segs: Vec<Segment> = (0..n)
            .map(|i| {
                let r = per_beat[i % per_beat.len()];
                let mut s = seg(&[r, (r + 3) % 12, (r + 7) % 12], r);
                s.start = beats[i];
                s.end = beats[i] + 0.5;
                s
            })
            .collect();
        let (spans, _) = decode(&segs, None, None);
        (beats, spans, segs)
    }

    /// Take Five: Ebm 3 beats + Bbm 2 beats. Both chords start once per bar,
    /// the longer tonic Ebm wins beat 1, in every rotation.
    #[test]
    fn five_four_downbeat_is_the_long_tonic_chord() {
        for rot in 0..5 {
            let bar = [3usize, 3, 3, 10, 10];
            let per_beat: Vec<usize> = (0..5).map(|k| bar[(k + rot) % 5]).collect();
            let (beats, spans, segs) = vamp(&per_beat, 8);
            let p = downbeat_phase(&beats, &spans, &segs, 5);
            assert_eq!(per_beat[p], 3, "rotation {rot}: phase {p}");
            // The beat before it is the Bbm.
            assert_eq!(per_beat[(p + 4) % 5], 10);
        }
        // Accents alone decide a bar without chord changes.
        let (beats, spans, segs) = vamp(&[0], 21);
        let acc: Vec<f32> = (0..21).map(|i| if i % 7 == 2 { 1.0 } else { 0.1 }).collect();
        assert_eq!(downbeat_phase_with_accents(&beats, &spans, &segs, 7, Some(&acc)), 2);
        // Too few beats for a bar, mismatched accents ignored.
        assert_eq!(downbeat_phase(&beats[..3], &spans, &segs, 4), 0);
        assert_eq!(downbeat_phase_with_accents(&beats, &spans, &segs, 7, Some(&[1.0])), downbeat_phase(&beats, &spans, &segs, 7));
    }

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

    /// agy M8/L4: NaN/Inf bins count as empty and a huge profile does not
    /// overflow the correlation (NaN confidence was `null` in the JSON).
    #[test]
    fn find_key_ignores_non_finite_and_scales_huge_profiles() {
        let c_major = [1.0f32, 0.0, 0.5, 0.0, 0.8, 0.4, 0.0, 0.9, 0.0, 0.4, 0.0, 0.3];
        let k = find_key(&c_major).unwrap();
        let mut bad = c_major;
        bad[1] = f32::NAN;
        bad[6] = f32::INFINITY;
        let kb = find_key(&bad).unwrap();
        assert_eq!((kb.root, kb.minor), (k.root, k.minor));
        assert!(kb.confidence.is_finite());
        let huge: [f32; 12] = c_major.map(|v| v * 1e30);
        let kh = find_key(&huge).unwrap();
        assert_eq!((kh.root, kh.minor), (k.root, k.minor));
        assert!((kh.confidence - k.confidence).abs() < 1e-4, "{} vs {}", kh.confidence, k.confidence);
        assert!(find_key(&[f32::NAN; 12]).is_none());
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
