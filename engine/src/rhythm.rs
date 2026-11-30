//! Rhythm trainer: a sample-accurate step sequencer (drums, click and a
//! strummed guitar) played on the default output device, independent of the
//! loaded track. Same architecture as [`crate::tone`]:
//!
//! - [`Bank`]: the pure-Rust one-shot sounds in one of ten [`DrumKit`]s,
//!   rendered when the output opens (the strums again when `chord_freqs`
//!   change, the drums when the `kit` changes) on the rhythm thread, never
//!   under the audio lock;
//! - [`RhythmState`]: the sequencer clock and a fixed pool of
//!   [`MAX_VOICES`] voices, advanced by the audio callback
//!   ([`RhythmState::render`]) without any heap allocation;
//! - [`spawn`]: the rhythm thread that owns the output ([`RhythmDevice`]: cpal
//!   for real, scripted ones in tests), answers the commands, sends
//!   `rhythm_tick` events and closes the device after a second of silence.

use crate::protocol::{EResult, EngineError, ErrorCode, Out, err, event};
use crate::tone::karplus_strong;
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, SampleFormat, SizedSample};
use serde_json::{Map, Value, json};
use std::f64::consts::PI;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub const MIN_BPM: f64 = 30.0;
pub const MAX_BPM: f64 = 240.0;
pub const MIN_BEATS_PER_BAR: usize = 2;
pub const MAX_BEATS_PER_BAR: usize = 12;
pub const MAX_SUBDIVISION: usize = 4;
pub const MAX_SWING: f64 = 0.5;
pub const MAX_COUNT_IN_BARS: usize = 2;
pub const MAX_STEPS: usize = 192;
pub const MAX_CHORD_FREQS: usize = 6;
/// Polyphony of the voice pool.
pub const MAX_VOICES: usize = 24;
/// Open E major, low to high: the strum chord when none is given.
pub const DEFAULT_CHORD: [f64; 6] = [82.41, 123.47, 164.81, 207.65, 246.94, 329.63];
/// Fade of a stopped sequencer and of choked voices.
const FADE_S: f64 = 0.010;
/// Largest block the callback renders at once (longer buffers are split).
const BLOCK: usize = 4096;
/// The output closes after this long without sound.
const IDLE_CLOSE: Duration = Duration::from_secs(1);
/// `rhythm_tick` at least this often while playing (and on every step).
const TICK_EVERY: Duration = Duration::from_millis(25);
/// How often the rhythm thread looks at the clock while playing.
const POLL: Duration = Duration::from_millis(4);
/// Limiter knee: samples below pass unchanged, above are bent towards ±1.
const LIMIT_KNEE: f32 = 0.8;

// ---------------------------------------------------------------- sounds

/// The one-shot sounds of the bank.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Sound {
    Kick,
    Snare,
    Hat,
    HatOpen,
    ClickAccent,
    Click,
    ClickSub,
    StrumD,
    StrumU,
    StrumX,
}

pub const SOUNDS: [Sound; 10] = [
    Sound::Kick,
    Sound::Snare,
    Sound::Hat,
    Sound::HatOpen,
    Sound::ClickAccent,
    Sound::Click,
    Sound::ClickSub,
    Sound::StrumD,
    Sound::StrumU,
    Sound::StrumX,
];

impl Sound {
    pub fn parse(s: &str) -> Option<Self> {
        SOUNDS.into_iter().find(|k| k.as_str() == s)
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Sound::Kick => "kick",
            Sound::Snare => "snare",
            Sound::Hat => "hat",
            Sound::HatOpen => "hat_open",
            Sound::ClickAccent => "click_accent",
            Sound::Click => "click",
            Sound::ClickSub => "click_sub",
            Sound::StrumD => "strum_d",
            Sound::StrumU => "strum_u",
            Sound::StrumX => "strum_x",
        }
    }

    fn index(self) -> usize {
        self as usize
    }

    fn is_strum(self) -> bool {
        matches!(self, Sound::StrumD | Sound::StrumU | Sound::StrumX)
    }

    /// The mixer channel whose mute / volume applies.
    fn channel(self) -> Channel {
        match self {
            Sound::Kick => Channel::Kick,
            Sound::Snare => Channel::Snare,
            Sound::Hat | Sound::HatOpen => Channel::Hat,
            Sound::ClickAccent | Sound::Click | Sound::ClickSub => Channel::Click,
            Sound::StrumD | Sound::StrumU | Sound::StrumX => Channel::Strum,
        }
    }
}

/// Deterministic noise in −1…1.
fn lcg(seed: &mut u32) -> f64 {
    *seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
    (*seed >> 8) as f64 / (1u32 << 24) as f64 * 2.0 - 1.0
}

fn samples(secs: f64, rate: u32) -> usize {
    (secs * rate as f64).round().max(1.0) as usize
}

fn normalize(x: &mut [f32], peak: f32) {
    let m = x.iter().fold(0.0f32, |a, v| a.max(v.abs()));
    if m > 1e-9 {
        let k = peak / m;
        x.iter_mut().for_each(|v| *v *= k);
    }
}

/// Linear fade-out over the last `n` samples (no click at the end).
fn tail_fade(x: &mut [f32], n: usize) {
    let len = x.len();
    let n = n.min(len);
    for i in 0..n {
        x[len - 1 - i] *= i as f32 / n as f32;
    }
}

/// RBJ biquad: band-pass (constant 0 dB peak gain), high- and low-pass.
struct Biquad {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    x1: f64,
    x2: f64,
    y1: f64,
    y2: f64,
}

impl Biquad {
    /// `(w, alpha)` of a corner at `hz` (kept below 0.45 × rate).
    fn corner(hz: f64, q: f64, rate: u32) -> (f64, f64) {
        let w = 2.0 * PI * hz.min(0.45 * rate as f64) / rate as f64;
        (w, w.sin() / (2.0 * q))
    }

    fn from(b0: f64, b1: f64, b2: f64, w: f64, alpha: f64) -> Self {
        let a0 = 1.0 + alpha;
        Biquad {
            b0: b0 / a0,
            b1: b1 / a0,
            b2: b2 / a0,
            a1: -2.0 * w.cos() / a0,
            a2: (1.0 - alpha) / a0,
            x1: 0.0,
            x2: 0.0,
            y1: 0.0,
            y2: 0.0,
        }
    }

    fn band_pass(hz: f64, q: f64, rate: u32) -> Self {
        let (w, alpha) = Self::corner(hz, q, rate);
        Self::from(alpha, 0.0, -alpha, w, alpha)
    }

    fn high_pass(hz: f64, q: f64, rate: u32) -> Self {
        let (w, alpha) = Self::corner(hz, q, rate);
        let c = w.cos();
        Self::from((1.0 + c) / 2.0, -(1.0 + c), (1.0 + c) / 2.0, w, alpha)
    }

    fn low_pass(hz: f64, q: f64, rate: u32) -> Self {
        let (w, alpha) = Self::corner(hz, q, rate);
        let c = w.cos();
        Self::from((1.0 - c) / 2.0, 1.0 - c, (1.0 - c) / 2.0, w, alpha)
    }

    fn run(&mut self, x: f64) -> f64 {
        let y = self.b0 * x + self.b1 * self.x1 + self.b2 * self.x2 - self.a1 * self.y1 - self.a2 * self.y2;
        self.x2 = self.x1;
        self.x1 = x;
        self.y2 = self.y1;
        self.y1 = y;
        y
    }
}

/// Kick: sine with a 150 → 48 Hz pitch drop, a 4 ms click transient, soft-clipped.
fn kick(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut seed = 0x6b1c_u32;
    let mut phase = 0.0f64;
    let mut out: Vec<f32> = (0..samples(0.35, rate))
        .map(|i| {
            let t = i as f64 / rf;
            let f = 48.0 + (150.0 - 48.0) * (-t / 0.035).exp();
            phase += 2.0 * PI * f / rf;
            let body = phase.sin() * (-t / 0.16).exp();
            let click = if t < 0.004 { 0.5 * lcg(&mut seed) * (1.0 - t / 0.004) } else { 0.0 };
            ((1.6 * (body + click)).tanh() / 1.6f64.tanh()) as f32
        })
        .collect();
    tail_fade(&mut out, samples(0.02, rate));
    normalize(&mut out, 0.9);
    out
}

/// Snare: a resonant ~190 Hz shell plus band-passed noise (the wires).
fn snare(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut seed = 0x5a4e_u32;
    let mut bp = Biquad::band_pass(3200.0, 0.7, rate);
    let mut out: Vec<f32> = (0..samples(0.25, rate))
        .map(|i| {
            let t = i as f64 / rf;
            let shell = 0.6 * (2.0 * PI * 190.0 * t).sin() * (-t / 0.055).exp()
                + 0.25 * (2.0 * PI * 330.0 * t).sin() * (-t / 0.035).exp();
            let wires = 1.6 * bp.run(lcg(&mut seed)) * (-t / 0.075).exp();
            (shell + wires) as f32
        })
        .collect();
    tail_fade(&mut out, samples(0.02, rate));
    normalize(&mut out, 0.7);
    out
}

/// Acoustic brass hat: six detuned square partials plus noise, high-passed.
fn hat(rate: u32, secs: f64, decay: f64) -> Vec<f32> {
    metal_hat(rate, secs, decay, 1.7, 0.5, 7000.0, 0.35)
}

/// Six detuned square oscillators (the 808 ratios × `scale`) plus `noise`,
/// high-passed twice at `cutoff`.
fn metal_hat(rate: u32, secs: f64, decay: f64, scale: f64, noise: f64, cutoff: f64, peak: f32) -> Vec<f32> {
    const PARTIALS: [f64; 6] = [205.3, 304.4, 369.6, 522.7, 540.0, 800.0];
    let rf = rate as f64;
    let mut seed = 0x4a7_u32;
    let cutoff = cutoff.min(0.35 * rf);
    // One-pole high-pass (applied twice for a steeper slope).
    let k = (-2.0 * PI * cutoff / rf).exp();
    let (mut x1, mut y1, mut x2, mut y2) = (0.0f64, 0.0f64, 0.0f64, 0.0f64);
    let mut out: Vec<f32> = (0..samples(secs, rate))
        .map(|i| {
            let t = i as f64 / rf;
            let metal: f64 = PARTIALS
                .iter()
                .map(|f| if ((f * scale * t).fract()) < 0.5 { 1.0 } else { -1.0 })
                .sum::<f64>()
                / 6.0;
            let x = 0.6 * metal + noise * lcg(&mut seed);
            let h1 = k * (y1 + x - x1);
            x1 = x;
            y1 = h1;
            let h2 = k * (y2 + h1 - x2);
            x2 = h1;
            y2 = h2;
            (h2 * (-t / decay).exp()) as f32
        })
        .collect();
    tail_fade(&mut out, samples(0.008, rate));
    normalize(&mut out, peak);
    out
}

/// Woodblock click: a ~22 ms burst of the given partials (1 ms attack).
fn click(rate: u32, partials: &[(f64, f64)], peak: f32) -> Vec<f32> {
    ping(rate, 0.022, partials, 0.001, 0.0055, peak)
}

/// A burst of `partials` (Hz, amplitude) with a linear `attack` and an
/// exponential `decay` (s), `secs` long.
fn ping(rate: u32, secs: f64, partials: &[(f64, f64)], attack: f64, decay: f64, peak: f32) -> Vec<f32> {
    let rf = rate as f64;
    shape(rate, secs, 0.003, peak, |t| {
        let s: f64 = partials.iter().map(|(f, a)| a * sine(*f, t, rf)).sum();
        s * (t / attack).min(1.0) * (-t / decay).exp()
    })
}

/// Render `secs` of `f(t)`, fade the last `fade` seconds out and normalize to `peak`.
fn shape(rate: u32, secs: f64, fade: f64, peak: f32, mut f: impl FnMut(f64) -> f64) -> Vec<f32> {
    let rf = rate as f64;
    let mut out: Vec<f32> = (0..samples(secs, rate))
        .map(|i| {
            let v = f(i as f64 / rf);
            if v.is_finite() { v as f32 } else { 0.0 }
        })
        .collect();
    tail_fade(&mut out, samples(fade, rate));
    normalize(&mut out, peak);
    out
}

/// A sine partial; silent at or above 0.45 × rate (no aliasing at low rates).
fn sine(hz: f64, t: f64, rf: f64) -> f64 {
    if hz < 0.45 * rf { (2.0 * PI * hz * t).sin() } else { 0.0 }
}

/// Smooth 0 → 1 rise over `secs` (raised cosine).
fn rise(t: f64, secs: f64) -> f64 {
    if t >= secs { 1.0 } else { 0.5 - 0.5 * (PI * t / secs).cos() }
}

/// `tanh` saturation, unity at ±1.
fn soft_clip(x: f64, drive: f64) -> f64 {
    (drive * x).tanh() / drive.tanh()
}

/// A sine oscillator gliding exponentially from `from` to `to` Hz (time constant `tau`).
fn glide(rate: u32, from: f64, to: f64, tau: f64) -> impl FnMut(f64) -> f64 {
    let rf = rate as f64;
    let mut phase = 0.0f64;
    move |t| {
        let s = phase.sin();
        phase += 2.0 * PI * (to + (from - to) * (-t / tau).exp()) / rf;
        s
    }
}

// ------------------------------------------------------------- drum kits

/// The selectable percussion kit (the kick, snare, hats and clicks of the bank).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum DrumKit {
    /// Punchy acoustic kit: kick, wire snare, brass hi-hats, woodblock click.
    #[default]
    Acoustic,
    /// Cajón (bass / tapa slap), sand shaker, claves.
    Cajon,
    /// Conga tumba, bongo / timbale slap, cabasa, clave.
    Latin,
    /// Feathered bass drum, wire brushes, ride cymbal, cross-stick.
    Jazz,
    /// 808 boom, clap, square-oscillator hats, digital blips.
    Electronic,
    /// Log drum, woodblock, rim taps, mechanical metronome.
    Woodblock,
    /// Tabla (baya / daya), manjira hand cymbals, ghungroo / dholak rim taps.
    Tabla,
    /// Djembe bass / slap, shekere rattle, agogô bell.
    Djembe,
    /// Darbuka doum / tek, riq jingles, finger cymbals (zills).
    Darbuka,
    /// Ōdaiko, shime-daiko rim, kane / chappa bronze, hyōshigi clappers.
    Taiko,
}

pub const DRUM_KITS: [DrumKit; 10] = [
    DrumKit::Acoustic,
    DrumKit::Cajon,
    DrumKit::Latin,
    DrumKit::Jazz,
    DrumKit::Electronic,
    DrumKit::Woodblock,
    DrumKit::Tabla,
    DrumKit::Djembe,
    DrumKit::Darbuka,
    DrumKit::Taiko,
];

impl DrumKit {
    /// A kit by name (case-insensitive; empty = the default, acoustic).
    pub fn parse(s: &str) -> Result<DrumKit, String> {
        let name = s.trim().to_ascii_lowercase();
        if name.is_empty() {
            return Ok(DrumKit::default());
        }
        DRUM_KITS.into_iter().find(|k| k.as_str() == name).ok_or_else(|| {
            let names: Vec<&str> = DRUM_KITS.iter().map(|k| k.as_str()).collect();
            format!("unknown kit `{s}`: expected one of {}", names.join(", "))
        })
    }

    pub fn as_str(self) -> &'static str {
        match self {
            DrumKit::Acoustic => "acoustic",
            DrumKit::Cajon => "cajon",
            DrumKit::Latin => "latin",
            DrumKit::Jazz => "jazz",
            DrumKit::Electronic => "electronic",
            DrumKit::Woodblock => "woodblock",
            DrumKit::Tabla => "tabla",
            DrumKit::Djembe => "djembe",
            DrumKit::Darbuka => "darbuka",
            DrumKit::Taiko => "taiko",
        }
    }
}

/// The drum sounds of the bank, in [`SOUNDS`] order.
const DRUMS: usize = 7;

/// Render the seven drum sounds of `kit` (kick, snare, hat, hat_open,
/// click_accent, click, click_sub) at `rate`.
fn kit_drums(rate: u32, kit: DrumKit) -> [Vec<f32>; DRUMS] {
    match kit {
        DrumKit::Acoustic => [
            kick(rate),
            snare(rate),
            hat(rate, 0.040, 0.011),
            hat(rate, 0.260, 0.085),
            click(rate, &[(1500.0, 1.0), (2800.0, 0.6)], 0.65),
            click(rate, &[(1000.0, 1.0), (2000.0, 0.15)], 0.5),
            click(rate, &[(720.0, 1.0), (1440.0, 0.1)], 0.32),
        ],
        DrumKit::Cajon => {
            let claves = |hz: f64, peak| ping(rate, 0.035, &[(hz, 1.0), (hz * 3.93, 0.08)], 0.0004, 0.009, peak);
            [
                cajon_bass(rate),
                cajon_slap(rate),
                shaker(rate, 0.070, 0.008, 0.022, 6500.0, 0x5a4d),
                shaker(rate, 0.260, 0.025, 0.080, 6000.0, 0x5a4e),
                claves(2200.0, 0.65),
                claves(1750.0, 0.5),
                claves(1350.0, 0.32),
            ]
        }
        DrumKit::Latin => {
            let clave = |hz: f64, peak| ping(rate, 0.030, &[(hz, 1.0), (hz * 2.76, 0.18)], 0.0003, 0.006, peak);
            [
                conga(rate),
                bongo_slap(rate),
                cabasa(rate, 0.070, 0.020, 0xcaba),
                cabasa(rate, 0.240, 0.075, 0xcabb),
                clave(2550.0, 0.65),
                clave(2050.0, 0.5),
                clave(1550.0, 0.32),
            ]
        }
        DrumKit::Jazz => [
            jazz_kick(rate),
            brush(rate),
            ride(rate, 0.30, 0.09, 0x71de),
            ride(rate, 1.10, 0.40, 0x71df),
            cross_stick(rate, 1400.0, 0.65),
            cross_stick(rate, 1080.0, 0.5),
            cross_stick(rate, 820.0, 0.32),
        ],
        DrumKit::Electronic => {
            let blip = |hz: f64, peak| ping(rate, 0.030, &[(hz, 1.0), (hz * 3.0, 0.2), (hz * 5.0, 0.08)], 0.0002, 0.010, peak);
            [
                boom(rate),
                clap(rate),
                metal_hat(rate, 0.050, 0.013, 4.0, 0.08, 7500.0, 0.32),
                metal_hat(rate, 0.350, 0.110, 4.0, 0.08, 7500.0, 0.32),
                blip(2400.0, 0.65),
                blip(1800.0, 0.5),
                blip(1200.0, 0.32),
            ]
        }
        DrumKit::Woodblock => [
            log_drum(rate),
            ping(rate, 0.120, &[(820.0, 1.0), (820.0 * 2.57, 0.35), (820.0 * 4.1, 0.12)], 0.0003, 0.028, 0.7),
            rim_tap(rate, false),
            rim_tap(rate, true),
            metronome_tick(rate, 1900.0, 0.65),
            metronome_tick(rate, 1450.0, 0.5),
            metronome_tick(rate, 1050.0, 0.32),
        ],
        DrumKit::Tabla => [
            baya(rate),
            daya(rate),
            manjira(rate, 0.060, 0.014, 0x3a41),
            manjira(rate, 0.900, 0.320, 0x3a42),
            ghungroo_tap(rate, 2600.0, 0.65),
            ghungroo_tap(rate, 2100.0, 0.5),
            ghungroo_tap(rate, 1600.0, 0.32),
        ],
        DrumKit::Djembe => [
            djembe_bass(rate),
            djembe_slap(rate),
            shekere(rate, 0.080, 0.022, 2500.0, 0x5e4e),
            shekere(rate, 0.300, 0.090, 6000.0, 0x5e4f),
            agogo(rate, 1050.0, 0.65),
            agogo(rate, 780.0, 0.5),
            agogo(rate, 1320.0, 0.32),
        ],
        DrumKit::Darbuka => [
            doum(rate),
            tek(rate),
            riq(rate, 0.070, 0.018, 0x41c0),
            riq(rate, 0.550, 0.200, 0x41c1),
            zills(rate, 3400.0, 0.65),
            zills(rate, 2700.0, 0.5),
            zills(rate, 2150.0, 0.32),
        ],
        DrumKit::Taiko => [
            odaiko(rate),
            shime(rate),
            kane(rate, 0.070, 0.018, 0x4a4e),
            kane(rate, 0.800, 0.280, 0x4a4f),
            hyoshigi(rate, 2350.0, 0.65),
            hyoshigi(rate, 1880.0, 0.5),
            hyoshigi(rate, 1480.0, 0.32),
        ],
    }
}

/// A sine oscillator following the frequency curve `hz(t)` (phase-continuous).
fn sweep(rate: u32, mut hz: impl FnMut(f64) -> f64) -> impl FnMut(f64) -> f64 {
    let rf = rate as f64;
    let mut phase = 0.0f64;
    move |t| {
        let s = phase.sin();
        phase += 2.0 * PI * hz(t) / rf;
        s
    }
}

/// Inharmonic metal partials `(Hz, amplitude, decay factor)`, each a slightly
/// detuned pair (the beating shimmer of hand-hammered bronze / brass).
fn metal_partials(partials: &[(f64, f64, f64)], t: f64, rf: f64, decay: f64) -> f64 {
    partials
        .iter()
        .map(|(f, a, k)| a * (sine(*f, t, rf) + 0.6 * sine(f * 1.0035, t, rf)) * (-t / (decay * k)).exp())
        .sum()
}

/// Tabla baya (duggi): the wrist-heel bend 110 → 155 → 92 Hz plus the warm
/// membrane overtone an octave up.
fn baya(rate: u32) -> Vec<f32> {
    // 92 Hz rest pitch, the 18 Hz strike excess fading fast, and the heel
    // press: a smooth bump peaking (≈ +58 Hz) 60 ms in.
    let bend = |t: f64| 92.0 + 18.0 * (-t / 0.05).exp() + 57.6 * (t / 0.06) * (1.0 - t / 0.06).exp();
    let mut osc = sweep(rate, bend);
    let mut over = sweep(rate, move |t| 2.0 * bend(t));
    let mut seed = 0xba7a_u32;
    let mut lp = Biquad::low_pass(400.0, 0.7, rate);
    shape(rate, 0.60, 0.04, 0.88, move |t| {
        let body = osc(t) * rise(t, 0.002) * (-t / 0.26).exp();
        let warm = 0.22 * over(t) * (-t / 0.09).exp();
        let palm = 0.35 * lp.run(lcg(&mut seed)) * (-t / 0.005).exp();
        soft_clip(body + warm + palm, 1.2)
    })
}

/// Tabla daya (na / tin): the tuned 330 Hz head with its syahi-weighted
/// harmonics (660, 990 Hz) and a crisp finger-edge transient.
fn daya(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut seed = 0xda7a_u32;
    let mut hp = Biquad::high_pass(3500.0, 0.7, rate);
    shape(rate, 0.40, 0.03, 0.72, move |t| {
        let head = sine(330.0, t, rf) * (-t / 0.14).exp()
            + 0.55 * sine(660.0, t, rf) * (-t / 0.09).exp()
            + 0.35 * sine(990.0, t, rf) * (-t / 0.06).exp();
        let edge = 0.8 * hp.run(lcg(&mut seed)) * (-t / 0.0018).exp();
        head * rise(t, 0.0006) + edge
    })
}

/// Manjira brass hand cymbals: bright bell partials (3100, 4720, 6540,
/// 8210 Hz) and a little high air; short = the damped `chik`.
fn manjira(rate: u32, secs: f64, decay: f64, mut seed: u32) -> Vec<f32> {
    const PARTIALS: [(f64, f64, f64); 4] =
        [(3100.0, 1.0, 1.0), (4720.0, 0.8, 0.85), (6540.0, 0.55, 0.7), (8210.0, 0.4, 0.55)];
    let rf = rate as f64;
    let mut hp = Biquad::high_pass(6000.0, 0.7, rate);
    shape(rate, secs, 0.01, 0.36, move |t| {
        let bell = metal_partials(&PARTIALS, t, rf, decay);
        let air = 0.3 * hp.run(lcg(&mut seed)) * (-t / (decay * 0.5)).exp();
        (bell + air) * rise(t, 0.0004)
    })
}

/// Ghungroo / dholak rim tap: a sharp tuned tap plus a tiny bell-jingle rattle.
fn ghungroo_tap(rate: u32, hz: f64, peak: f32) -> Vec<f32> {
    let rf = rate as f64;
    let mut seed = 0x6407_u32 ^ hz as u32;
    let mut bp = Biquad::band_pass(6500.0, 1.5, rate);
    shape(rate, 0.050, 0.005, peak, move |t| {
        let tap = (sine(hz, t, rf) + 0.35 * sine(hz * 1.51, t, rf)) * (t / 0.0003).min(1.0) * (-t / 0.007).exp();
        let jingle = 0.45 * bp.run(lcg(&mut seed)) * rise(t, 0.001) * (-t / 0.012).exp();
        tap + jingle
    })
}

/// Djembe bass: a deep 140 → 78 Hz palm thump with the 230 Hz woody shell.
fn djembe_bass(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut osc = glide(rate, 140.0, 78.0, 0.028);
    let mut seed = 0xd7e1_u32;
    let mut lp = Biquad::low_pass(350.0, 0.7, rate);
    shape(rate, 0.40, 0.03, 0.9, move |t| {
        let body = osc(t) * (-t / 0.17).exp();
        let shell = 0.3 * sine(230.0, t, rf) * (-t / 0.05).exp();
        let palm = 0.55 * lp.run(lcg(&mut seed)) * (-t / 0.007).exp();
        soft_clip(body + shell + palm, 1.3)
    })
}

/// Djembe slap: a sharp 540 → 390 Hz cupped-finger crack with a bright skin burst.
fn djembe_slap(rate: u32) -> Vec<f32> {
    let mut osc = glide(rate, 540.0, 390.0, 0.009);
    let mut seed = 0xd7e2_u32;
    let mut hp = Biquad::high_pass(2500.0, 0.7, rate);
    let mut bp = Biquad::band_pass(4200.0, 0.9, rate);
    shape(rate, 0.18, 0.015, 0.74, move |t| {
        let skin = 0.7 * osc(t) * (-t / 0.045).exp();
        let crack = 1.3 * bp.run(hp.run(lcg(&mut seed))) * (-t / 0.012).exp();
        skin + crack
    })
}

/// Shekere: a beaded gourd, high-passed noise gated by random bead grains
/// (`density` grains per second; open = a fuller, longer shake).
fn shekere(rate: u32, secs: f64, decay: f64, density: f64, mut seed: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut hp = Biquad::high_pass(3500.0, 0.7, rate);
    let mut bp = Biquad::band_pass(5200.0, 0.9, rate);
    let fall = (-1.0 / (0.0015 * rf)).exp();
    let chance = (density / rf).min(1.0);
    let (mut env, mut gseed) = (1.0f64, seed ^ 0x5bd1);
    shape(rate, secs, 0.01, 0.38, move |t| {
        env *= fall;
        if lcg(&mut gseed) * 0.5 + 0.5 < chance {
            env = env.max(0.4 + 0.3 * (lcg(&mut gseed) + 1.0));
        }
        bp.run(hp.run(lcg(&mut seed))) * (0.25 + env) * rise(t, 0.002) * (-t / decay).exp()
    })
}

/// Agogô bell: a bright metal tone with its inharmonic bell overtones.
fn agogo(rate: u32, hz: f64, peak: f32) -> Vec<f32> {
    let rf = rate as f64;
    shape(rate, 0.14, 0.01, peak, move |t| {
        let bell = sine(hz, t, rf) * (-t / 0.05).exp()
            + 0.4 * sine(hz * 2.42, t, rf) * (-t / 0.03).exp()
            + 0.18 * sine(hz * 3.96, t, rf) * (-t / 0.018).exp();
        bell * (t / 0.0003).min(1.0)
    })
}

/// Darbuka doum: a clean, warm 135 → 96 Hz goblet ring.
fn doum(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut osc = glide(rate, 135.0, 96.0, 0.02);
    let mut seed = 0xd0b1_u32;
    let mut lp = Biquad::low_pass(600.0, 0.7, rate);
    shape(rate, 0.55, 0.04, 0.88, move |t| {
        let ring = osc(t) * rise(t, 0.0015) * (-t / 0.24).exp() + 0.15 * sine(192.0, t, rf) * (-t / 0.08).exp();
        ring + 0.25 * lp.run(lcg(&mut seed)) * (-t / 0.004).exp()
    })
}

/// Darbuka tek / ka: a tight 680 → 510 Hz finger-rim snap and an edge crack.
fn tek(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut osc = glide(rate, 680.0, 510.0, 0.007);
    let mut seed = 0x7e6b_u32;
    let mut hp = Biquad::high_pass(5000.0, 0.7, rate);
    shape(rate, 0.14, 0.012, 0.72, move |t| {
        let snap = osc(t) * (-t / 0.03).exp() + 0.3 * sine(510.0 * 1.58, t, rf) * (-t / 0.018).exp();
        snap * rise(t, 0.0004) + hp.run(lcg(&mut seed)) * (-t / 0.0015).exp()
    })
}

/// Riq jingles: bright brass zills (4200, 5850, 7900 Hz) rattling over
/// high-passed noise; open = the sustained shimmer.
fn riq(rate: u32, secs: f64, decay: f64, mut seed: u32) -> Vec<f32> {
    const PARTIALS: [(f64, f64, f64); 3] = [(4200.0, 1.0, 1.0), (5850.0, 0.75, 0.8), (7900.0, 0.5, 0.6)];
    let rf = rate as f64;
    let mut hp = Biquad::high_pass(5500.0, 0.8, rate);
    let mut hp2 = Biquad::high_pass(5500.0, 0.8, rate);
    shape(rate, secs, 0.01, 0.36, move |t| {
        let zills = metal_partials(&PARTIALS, t, rf, decay) * (1.0 + 0.3 * (2.0 * PI * 90.0 * t).sin());
        let hiss = 0.8 * hp2.run(hp.run(lcg(&mut seed))) * (-t / (decay * 0.7)).exp();
        (0.7 * zills + hiss) * rise(t, 0.0005)
    })
}

/// Finger cymbals (zills): a ringing bronze ping with its inharmonic partner.
fn zills(rate: u32, hz: f64, peak: f32) -> Vec<f32> {
    let rf = rate as f64;
    shape(rate, 0.11, 0.01, peak, move |t| {
        let ring = (sine(hz, t, rf) + 0.5 * sine(hz * 1.0045, t, rf)) * (-t / 0.035).exp()
            + 0.3 * sine(hz * 2.17, t, rf) * (-t / 0.015).exp();
        ring * (t / 0.0002).min(1.0)
    })
}

/// Ōdaiko: a massive 95 → 48 Hz resonant body with a woody bachi impact.
fn odaiko(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut osc = glide(rate, 95.0, 48.0, 0.07);
    let mut seed = 0x0da1_u32;
    let mut bp = Biquad::band_pass(1200.0, 1.2, rate);
    let mut lp = Biquad::low_pass(300.0, 0.7, rate);
    shape(rate, 1.00, 0.06, 0.92, move |t| {
        let body = osc(t) * rise(t, 0.003) * (-t / 0.42).exp() + 0.25 * sine(48.0 * 1.59, t, rf) * (-t / 0.18).exp();
        let n = lcg(&mut seed);
        let bachi = 0.5 * bp.run(n) * (-t / 0.003).exp() + 0.4 * lp.run(n) * (-t / 0.01).exp();
        soft_clip(body + bachi, 1.4)
    })
}

/// Shime-daiko / fuchi: a tight 360 → 260 Hz skin with a sharp hardwood `ka` rim strike.
fn shime(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut osc = glide(rate, 360.0, 260.0, 0.01);
    let mut seed = 0x5141_u32;
    let mut bp = Biquad::band_pass(3000.0, 1.0, rate);
    shape(rate, 0.20, 0.015, 0.72, move |t| {
        let skin = 0.7 * osc(t) * (-t / 0.06).exp();
        let ka = (sine(1900.0, t, rf) + 0.6 * sine(3150.0, t, rf)) * (-t / 0.006).exp()
            + 0.7 * bp.run(lcg(&mut seed)) * (-t / 0.002).exp();
        (skin + 0.6 * ka) * rise(t, 0.0003)
    })
}

/// Kane / chappa: a bronze gong-bell and small cymbals (1850, 2920, 4410 Hz).
fn kane(rate: u32, secs: f64, decay: f64, mut seed: u32) -> Vec<f32> {
    const PARTIALS: [(f64, f64, f64); 3] = [(1850.0, 1.0, 1.0), (2920.0, 0.7, 0.75), (4410.0, 0.45, 0.55)];
    let rf = rate as f64;
    let mut hp = Biquad::high_pass(7000.0, 0.7, rate);
    shape(rate, secs, 0.012, 0.38, move |t| {
        let bronze = metal_partials(&PARTIALS, t, rf, decay);
        (bronze + 0.25 * hp.run(lcg(&mut seed)) * (-t / 0.004).exp()) * rise(t, 0.0005)
    })
}

/// Hyōshigi: two hardwood clappers, a sharp dual-wood crack (the second
/// block answering 1.2 ms later, a little lower).
fn hyoshigi(rate: u32, hz: f64, peak: f32) -> Vec<f32> {
    let rf = rate as f64;
    let mut seed = 0x4105_u32 ^ hz as u32;
    let mut hp = Biquad::high_pass(4000.0, 0.7, rate);
    let wood = move |t: f64, f: f64| {
        if t < 0.0 {
            return 0.0;
        }
        let tone = sine(f, t, rf) + 0.4 * sine(f * 2.62, t, rf) + 0.2 * sine(f * 4.1, t, rf);
        tone * (t / 0.0002).min(1.0) * (-t / 0.006).exp()
    };
    shape(rate, 0.045, 0.004, peak, move |t| {
        wood(t, hz) + 0.8 * wood(t - 0.0012, hz * 0.94) + 0.6 * hp.run(lcg(&mut seed)) * (-t / 0.0008).exp()
    })
}

/// Cajón bass: 115 → 62 Hz box thump plus the 220 Hz box resonance.
fn cajon_bass(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut osc = glide(rate, 115.0, 62.0, 0.03);
    let mut seed = 0xca10_u32;
    let mut thump = Biquad::low_pass(500.0, 0.7, rate);
    shape(rate, 0.32, 0.02, 0.9, move |t| {
        let body = osc(t) * (-t / 0.13).exp();
        let boxy = 0.35 * sine(220.0, t, rf) * (-t / 0.045).exp();
        let hit = 0.6 * thump.run(lcg(&mut seed)) * (-t / 0.006).exp();
        soft_clip(body + boxy + hit, 1.4)
    })
}

/// Cajón tapa slap: high-passed wire buzz plus the 340 Hz front plate.
fn cajon_slap(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut seed = 0xca11_u32;
    let mut hp = Biquad::high_pass(2800.0, 0.7, rate);
    let mut bp = Biquad::band_pass(5000.0, 0.8, rate);
    shape(rate, 0.16, 0.015, 0.7, move |t| {
        let wires = 1.4 * bp.run(hp.run(lcg(&mut seed))) * (-t / 0.04).exp();
        let plate = 0.7 * sine(340.0, t, rf) * (-t / 0.028).exp() + 0.25 * sine(590.0, t, rf) * (-t / 0.016).exp();
        wires + plate
    })
}

/// Sand shaker: band-passed noise with a smooth shake `attack`.
fn shaker(rate: u32, secs: f64, attack: f64, decay: f64, hz: f64, mut seed: u32) -> Vec<f32> {
    let mut hp = Biquad::high_pass(3000.0, 0.7, rate);
    let mut bp = Biquad::band_pass(hz, 1.1, rate);
    shape(rate, secs, 0.01, 0.35, move |t| bp.run(hp.run(lcg(&mut seed))) * rise(t, attack) * (-t / decay).exp())
}

/// Conga tumba: an open 185 → 130 Hz membrane with its overtones and a slap.
fn conga(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut osc = glide(rate, 185.0, 130.0, 0.018);
    let mut seed = 0xc04a_u32;
    let mut bp = Biquad::band_pass(1800.0, 1.0, rate);
    shape(rate, 0.45, 0.03, 0.85, move |t| {
        let body = osc(t) * (-t / 0.2).exp();
        let modes = 0.3 * sine(130.0 * 1.59, t, rf) * (-t / 0.07).exp() + 0.12 * sine(130.0 * 2.14, t, rf) * (-t / 0.04).exp();
        let slap = 0.5 * bp.run(lcg(&mut seed)) * (-t / 0.004).exp();
        soft_clip(body + modes + slap, 1.2)
    })
}

/// Bongo / timbale slap: 480 → 340 Hz head plus a metallic rim transient.
fn bongo_slap(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut osc = glide(rate, 480.0, 340.0, 0.012);
    let mut seed = 0xb046_u32;
    let mut hp = Biquad::high_pass(3000.0, 0.7, rate);
    shape(rate, 0.22, 0.02, 0.72, move |t| {
        let body = 0.8 * osc(t) * (-t / 0.065).exp() + 0.25 * sine(340.0 * 1.59, t, rf) * (-t / 0.035).exp();
        let rim = 0.9 * hp.run(lcg(&mut seed)) * (-t / 0.0025).exp()
            + 0.35 * (sine(3900.0, t, rf) + 0.7 * sine(5300.0, t, rf)) * (-t / 0.009).exp();
        body + rim
    })
}

/// Cabasa / maraca rasp: high-passed noise in ~1.2 ms grains of random level.
fn cabasa(rate: u32, secs: f64, decay: f64, mut seed: u32) -> Vec<f32> {
    let mut hp = Biquad::high_pass(5000.0, 0.8, rate);
    let mut hp2 = Biquad::high_pass(5000.0, 0.8, rate);
    let grain = samples(0.0012, rate);
    let (mut n, mut level, mut gseed) = (0usize, 1.0f64, seed ^ 0x9e37);
    shape(rate, secs, 0.008, 0.38, move |t| {
        if n.is_multiple_of(grain) {
            level = 0.35 + 0.65 * lcg(&mut gseed).abs();
        }
        n += 1;
        hp2.run(hp.run(lcg(&mut seed))) * level * rise(t, 0.003) * (-t / decay).exp()
    })
}

/// Feathered jazz bass drum: 125 → 58 Hz with a soft, rounded attack.
fn jazz_kick(rate: u32) -> Vec<f32> {
    let mut osc = glide(rate, 125.0, 58.0, 0.05);
    let mut seed = 0x1a22_u32;
    let mut lp = Biquad::low_pass(250.0, 0.7, rate);
    shape(rate, 0.42, 0.03, 0.85, move |t| {
        let body = osc(t) * rise(t, 0.003) * (-t / 0.19).exp();
        let felt = 0.4 * lp.run(lcg(&mut seed)) * rise(t, 0.002) * (-t / 0.012).exp();
        soft_clip(body + felt, 1.1)
    })
}

/// Wire-brush swish: a swelling band of soft noise over a gentle 195 Hz shell.
fn brush(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut seed = 0xb2a5_u32;
    let mut hi = Biquad::band_pass(2400.0, 0.5, rate);
    let mut lo = Biquad::band_pass(900.0, 0.6, rate);
    shape(rate, 0.32, 0.03, 0.62, move |t| {
        let n = lcg(&mut seed);
        let air = (hi.run(n) + 0.6 * lo.run(n)) * rise(t, 0.014) * (-t / 0.085).exp();
        1.5 * air + 0.3 * sine(195.0, t, rf) * rise(t, 0.002) * (-t / 0.05).exp()
    })
}

/// Ride cymbal: inharmonic partials (620 / 1480 / 2940 / 4820 Hz) with a
/// slow shimmer, airy sizzle and a stick tick.
fn ride(rate: u32, secs: f64, decay: f64, mut seed: u32) -> Vec<f32> {
    const PARTIALS: [(f64, f64, f64); 4] = [(620.0, 1.0, 1.0), (1480.0, 0.7, 0.8), (2940.0, 0.5, 0.6), (4820.0, 0.35, 0.45)];
    let rf = rate as f64;
    let mut sizzle = Biquad::high_pass(7000.0, 0.7, rate);
    let mut tick = Biquad::high_pass(4000.0, 0.7, rate);
    shape(rate, secs, 0.02, 0.4, move |t| {
        let shimmer = 1.0 + 0.15 * (2.0 * PI * 5.5 * t).sin();
        let ping: f64 = PARTIALS.iter().map(|(f, a, k)| a * sine(*f, t, rf) * (-t / (decay * k)).exp()).sum();
        let n = lcg(&mut seed);
        ping * shimmer + 0.35 * sizzle.run(n) * (-t / (decay * 0.8)).exp() + 0.6 * tick.run(n) * (-t / 0.002).exp()
    })
}

/// Cross-stick rim click: a woody shell partial set plus a short noise snap.
fn cross_stick(rate: u32, hz: f64, peak: f32) -> Vec<f32> {
    let rf = rate as f64;
    let mut seed = 0xc7_u32 ^ hz as u32;
    let mut bp = Biquad::band_pass(hz * 2.2, 1.2, rate);
    shape(rate, 0.040, 0.004, peak, move |t| {
        let tone = sine(hz, t, rf) + 0.5 * sine(hz * 1.63, t, rf) + 0.25 * sine(hz * 2.71, t, rf);
        tone * rise(t, 0.0005) * (-t / 0.009).exp() + 0.5 * bp.run(lcg(&mut seed)) * (-t / 0.003).exp()
    })
}

/// 808 boom: a long 160 → 44 Hz sub tail with a subtle click.
fn boom(rate: u32) -> Vec<f32> {
    let mut osc = glide(rate, 160.0, 44.0, 0.045);
    let mut seed = 0x808_u32;
    let mut hp = Biquad::high_pass(4000.0, 0.7, rate);
    shape(rate, 0.70, 0.04, 0.92, move |t| {
        soft_clip(osc(t) * (-t / 0.42).exp() + 0.25 * hp.run(lcg(&mut seed)) * (-t / 0.0015).exp(), 1.15)
    })
}

/// 808 clap: three micro-bursts and a tail of band-passed noise over a
/// punchy 210 Hz body.
fn clap(rate: u32) -> Vec<f32> {
    const TAPS: [f64; 3] = [0.0, 0.009, 0.018];
    const TAIL: f64 = 0.027;
    let rf = rate as f64;
    let mut seed = 0xc1a9_u32;
    let mut bp = Biquad::band_pass(1100.0, 0.9, rate);
    shape(rate, 0.30, 0.02, 0.72, move |t| {
        let bursts: f64 = TAPS.iter().filter(|d| t >= **d).map(|d| (-(t - d) / 0.0035).exp()).sum();
        let tail = if t >= TAIL { (-(t - TAIL) / 0.075).exp() } else { 0.0 };
        1.3 * bp.run(lcg(&mut seed)) * (bursts + tail) + 0.45 * sine(210.0, t, rf) * rise(t, 0.001) * (-t / 0.045).exp()
    })
}

/// Log drum / low marimba: a 210 Hz woody bar (with its 4th partial) and a mallet.
fn log_drum(rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let mut osc = glide(rate, 225.0, 210.0, 0.01);
    let mut seed = 0x109_u32;
    let mut lp = Biquad::low_pass(800.0, 0.7, rate);
    shape(rate, 0.45, 0.03, 0.85, move |t| {
        let bar = osc(t) * (-t / 0.16).exp() + 0.3 * sine(840.0, t, rf) * (-t / 0.03).exp()
            + 0.15 * sine(210.0 * 2.76, t, rf) * (-t / 0.05).exp();
        bar * rise(t, 0.0015) + 0.3 * lp.run(lcg(&mut seed)) * (-t / 0.004).exp()
    })
}

/// Rim tap at 1650 Hz; `double`: a softer double tick (the open hat).
fn rim_tap(rate: u32, double: bool) -> Vec<f32> {
    let rf = rate as f64;
    let tap = |t: f64| {
        if t < 0.0 {
            return 0.0;
        }
        (sine(1650.0, t, rf) + 0.3 * sine(1650.0 * 2.3, t, rf)) * (t / 0.0003).min(1.0) * (-t / 0.006).exp()
    };
    if double {
        shape(rate, 0.14, 0.01, 0.28, |t| 0.8 * tap(t) + 0.6 * tap(t - 0.05))
    } else {
        shape(rate, 0.04, 0.004, 0.3, tap)
    }
}

/// Mechanical metronome tick: a very short bright partial pair plus an escapement click.
fn metronome_tick(rate: u32, hz: f64, peak: f32) -> Vec<f32> {
    let rf = rate as f64;
    let mut seed = 0x71c_u32 ^ hz as u32;
    let mut hp = Biquad::high_pass(5000.0, 0.7, rate);
    shape(rate, 0.030, 0.003, peak, move |t| {
        (sine(hz, t, rf) + 0.3 * sine(hz * 2.4, t, rf)) * (t / 0.0002).min(1.0) * (-t / 0.0035).exp()
            + 0.6 * hp.run(lcg(&mut seed)) * (-t / 0.0008).exp()
    })
}

/// Strum direction / kind.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Strum {
    None,
    Down,
    Up,
    Mute,
}

impl Strum {
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "-" => Some(Strum::None),
            "D" => Some(Strum::Down),
            "U" => Some(Strum::Up),
            "X" => Some(Strum::Mute),
            _ => None,
        }
    }

    fn sound(self) -> Option<Sound> {
        match self {
            Strum::None => None,
            Strum::Down => Some(Sound::StrumD),
            Strum::Up => Some(Sound::StrumU),
            Strum::Mute => Some(Sound::StrumX),
        }
    }
}

/// A strum over `freqs` (low to high). Down: low → high strings 9 ms apart,
/// warm; up: high → low 7 ms apart, brighter and lighter on the bass
/// strings; mute: a damped chuck with a pick transient.
pub fn strum(kind: Strum, freqs: &[f64], rate: u32) -> Vec<f32> {
    let rf = rate as f64;
    let freqs: &[f64] = if freqs.is_empty() { &DEFAULT_CHORD } else { freqs };
    let n_str = freqs.len();
    let (secs, gap, bright, t60) = match kind {
        Strum::Up => (1.4, 0.007, 0.85, 1.6),
        Strum::Mute => (0.12, 0.003, 0.5, 0.06),
        _ => (1.6, 0.009, 0.55, 2.0),
    };
    let len = samples(secs, rate);
    let mut out = vec![0.0f32; len];
    for (k, &hz) in freqs.iter().enumerate() {
        // Order of the strings in time.
        let order = if kind == Strum::Up { n_str - 1 - k } else { k };
        let at = (order as f64 * gap * rf).round() as usize;
        if at >= len {
            continue;
        }
        let amp = match kind {
            // Up strums hit the high strings hardest.
            Strum::Up => 0.55 + 0.45 * k as f64 / (n_str.max(2) - 1) as f64,
            _ => 1.0,
        };
        let s = karplus_strong(hz, (len - at) as f64 / rf, rate, bright, t60, false, 0x51 + 7919 * k as u32);
        // 1.5 ms pick attack per string: no click at the onset.
        let attack = 0.0015 * rf;
        for (i, (o, v)) in out[at..].iter_mut().zip(&s).enumerate() {
            *o += (*v as f64 * amp * (i as f64 / attack).min(1.0)) as f32;
        }
    }
    if kind == Strum::Mute {
        // Pick transient on top of the damped strings.
        let mut seed = 0x9c_u32;
        let mut prev = 0.0;
        for (i, o) in out.iter_mut().enumerate().take(samples(0.006, rate)) {
            let x = lcg(&mut seed);
            let t = i as f64 / rf;
            *o += (0.8 * (x - prev) * (-t / 0.0015).exp()) as f32;
            prev = x;
        }
    }
    tail_fade(&mut out, samples(if kind == Strum::Mute { 0.02 } else { 0.08 }, rate));
    normalize(&mut out, 0.55);
    out
}

/// All one-shots at one output rate, each shared with the voices playing it.
pub struct Bank {
    pub rate: u32,
    pub chord: Vec<f64>,
    pub kit: DrumKit,
    pcm: [Arc<Vec<f32>>; 10],
}

impl Bank {
    /// Render every sound at `rate` with the acoustic kit (strums over `chord`, low to high).
    #[cfg(test)]
    pub fn new(rate: u32, chord: &[f64]) -> Self {
        Self::build_with_kit(rate, DrumKit::Acoustic, chord)
    }

    /// Render every sound at `rate`: the drums of `kit`, the strums over
    /// `chord_freqs` (low to high).
    pub fn build_with_kit(rate: u32, kit: DrumKit, chord_freqs: &[f64]) -> Self {
        let [k, s, h, ho, ca, c, cs] = kit_drums(rate, kit).map(Arc::new);
        let a = |v: Vec<f32>| Arc::new(v);
        Bank {
            rate,
            chord: chord_freqs.to_vec(),
            kit,
            pcm: [
                k,
                s,
                h,
                ho,
                ca,
                c,
                cs,
                a(strum(Strum::Down, chord_freqs, rate)),
                a(strum(Strum::Up, chord_freqs, rate)),
                a(strum(Strum::Mute, chord_freqs, rate)),
            ],
        }
    }

    /// This bank with the strums re-rendered over `chord` (drums shared).
    pub fn with_chord(&self, chord: &[f64]) -> Self {
        let mut pcm = self.pcm.clone();
        pcm[Sound::StrumD.index()] = Arc::new(strum(Strum::Down, chord, self.rate));
        pcm[Sound::StrumU.index()] = Arc::new(strum(Strum::Up, chord, self.rate));
        pcm[Sound::StrumX.index()] = Arc::new(strum(Strum::Mute, chord, self.rate));
        Bank { rate: self.rate, chord: chord.to_vec(), kit: self.kit, pcm }
    }

    /// This bank with the drums re-rendered in `kit` (strums shared).
    pub fn with_kit(&self, kit: DrumKit) -> Self {
        let mut pcm = self.pcm.clone();
        for (slot, x) in pcm.iter_mut().zip(kit_drums(self.rate, kit)) {
            *slot = Arc::new(x);
        }
        Bank { rate: self.rate, chord: self.chord.clone(), kit, pcm }
    }

    pub fn get(&self, s: Sound) -> &Arc<Vec<f32>> {
        &self.pcm[s.index()]
    }
}

// ---------------------------------------------------------------- pattern

/// Mixer channels (mute / volume).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Channel {
    Strum,
    Kick,
    Snare,
    Hat,
    Click,
}

pub const CHANNELS: [Channel; 5] = [Channel::Strum, Channel::Kick, Channel::Snare, Channel::Hat, Channel::Click];

impl Channel {
    pub fn as_str(self) -> &'static str {
        match self {
            Channel::Strum => "strum",
            Channel::Kick => "kick",
            Channel::Snare => "snare",
            Channel::Hat => "hat",
            Channel::Click => "click",
        }
    }

    fn parse(s: &str) -> Option<Self> {
        CHANNELS.into_iter().find(|c| c.as_str() == s)
    }
}

/// One sequencer step: a strum and drum / click velocities (0…1).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Step {
    pub strum: Strum,
    pub kick: f32,
    pub snare: f32,
    pub hat: f32,
    pub hat_open: f32,
    pub click: f32,
    /// Accented step: velocities × 1.25 (at most 1) and the accent click.
    pub accent: bool,
}

impl Default for Step {
    fn default() -> Self {
        Step { strum: Strum::None, kick: 0.0, snare: 0.0, hat: 0.0, hat_open: 0.0, click: 0.0, accent: false }
    }
}

/// BPM trainer: every `every_bars` bars the tempo moves `step_bpm` towards `target_bpm`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Ramp {
    pub target_bpm: f64,
    pub step_bpm: f64,
    pub every_bars: u32,
}

/// Mutes and volumes per channel, plus the master volume.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Mix {
    pub mutes: [bool; 5],
    pub volumes: [f32; 5],
    pub master: f32,
}

impl Default for Mix {
    fn default() -> Self {
        Mix { mutes: [false; 5], volumes: [1.0; 5], master: 0.9 }
    }
}

impl Mix {
    fn gain(&self, c: Channel) -> f32 {
        let i = CHANNELS.iter().position(|x| *x == c).unwrap_or(0);
        if self.mutes[i] { 0.0 } else { self.volumes[i] * self.master }
    }
}

/// A validated `rhythm_start`.
#[derive(Clone, Debug, PartialEq)]
pub struct RhythmConfig {
    pub bpm: f64,
    pub beats_per_bar: usize,
    pub beat_unit: usize,
    pub subdivision: usize,
    pub swing: f64,
    pub count_in_bars: usize,
    pub steps: Vec<Step>,
    pub mix: Mix,
    pub chord_freqs: Option<Vec<f64>>,
    /// The drum kit; `None` keeps the current one (acoustic at first).
    pub kit: Option<DrumKit>,
    pub ramp: Option<Ramp>,
}

/// A validated `rhythm_update`: every field optional; `ramp: Some(None)` clears the ramp.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct RhythmUpdate {
    pub bpm: Option<f64>,
    pub beats_per_bar: Option<usize>,
    pub beat_unit: Option<usize>,
    pub subdivision: Option<usize>,
    pub swing: Option<f64>,
    pub count_in_bars: Option<usize>,
    pub steps: Option<Vec<Step>>,
    pub mutes: Option<[Option<bool>; 5]>,
    pub volumes: Option<([Option<f32>; 5], Option<f32>)>,
    pub chord_freqs: Option<Vec<f64>>,
    pub kit: Option<DrumKit>,
    pub ramp: Option<Option<Ramp>>,
}

/// A validated `rhythm_preview_hit`.
#[derive(Clone, Debug, PartialEq)]
pub struct PreviewHit {
    pub sound: Sound,
    pub velocity: f32,
    pub chord_freqs: Option<Vec<f64>>,
    pub kit: Option<DrumKit>,
}

fn bad<T>(msg: impl Into<String>) -> EResult<T> {
    err(ErrorCode::BadRequest, msg)
}

fn num(p: &Map<String, Value>, name: &str) -> EResult<Option<f64>> {
    match p.get(name) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => match v.as_f64() {
            Some(x) if x.is_finite() => Ok(Some(x)),
            _ => bad(format!("`{name}` must be a number")),
        },
    }
}

fn ranged(p: &Map<String, Value>, name: &str, lo: f64, hi: f64) -> EResult<Option<f64>> {
    match num(p, name)? {
        Some(x) if !(lo..=hi).contains(&x) => bad(format!("`{name}` must be in {lo}..{hi}")),
        x => Ok(x),
    }
}

fn int(p: &Map<String, Value>, name: &str, lo: usize, hi: usize) -> EResult<Option<usize>> {
    match num(p, name)? {
        None => Ok(None),
        Some(x) if x.fract() == 0.0 && x >= lo as f64 && x <= hi as f64 => Ok(Some(x as usize)),
        Some(_) => bad(format!("`{name}` must be a whole number in {lo}..{hi}")),
    }
}

/// A velocity: a number in 0…1, or a boolean (true = 1).
fn velocity(v: Option<&Value>, name: &str) -> EResult<f32> {
    match v {
        None | Some(Value::Null) => Ok(0.0),
        Some(Value::Bool(b)) => Ok(if *b { 1.0 } else { 0.0 }),
        Some(v) => match v.as_f64() {
            Some(x) if (0.0..=1.0).contains(&x) => Ok(x as f32),
            _ => bad(format!("`{name}` must be a velocity in 0.0..1.0 (or a boolean)")),
        },
    }
}

fn parse_steps(v: &Value) -> EResult<Vec<Step>> {
    let Value::Array(items) = v else { return bad("`steps` must be an array") };
    if items.is_empty() || items.len() > MAX_STEPS {
        return bad(format!("`steps` must have 1..{MAX_STEPS} entries"));
    }
    items
        .iter()
        .enumerate()
        .map(|(i, it)| {
            let Value::Object(o) = it else { return bad(format!("`steps[{i}]` must be an object")) };
            let strum = match o.get("strum") {
                None | Some(Value::Null) => Strum::None,
                Some(Value::String(s)) => Strum::parse(s)
                    .ok_or_else(|| EngineError::new(ErrorCode::BadRequest, format!("`steps[{i}].strum` must be \"-\", \"D\", \"U\" or \"X\"")))?,
                Some(_) => return bad(format!("`steps[{i}].strum` must be a string")),
            };
            let f = |k: &str| velocity(o.get(k), &format!("steps[{i}].{k}"));
            Ok(Step {
                strum,
                kick: f("kick")?,
                snare: f("snare")?,
                hat: f("hat")?,
                hat_open: f("hat_open")?,
                click: f("click")?,
                accent: f("accent")? > 0.0,
            })
        })
        .collect()
}

fn parse_mutes(v: &Value) -> EResult<[Option<bool>; 5]> {
    let Value::Object(o) = v else { return bad("`mutes` must be an object") };
    let mut out = [None; 5];
    for (k, v) in o {
        let c = Channel::parse(k).ok_or_else(|| EngineError::new(ErrorCode::BadRequest, format!("unknown channel `{k}` in `mutes`")))?;
        let Value::Bool(b) = v else { return bad(format!("`mutes.{k}` must be true or false")) };
        out[c as usize] = Some(*b);
    }
    Ok(out)
}

fn parse_volumes(v: &Value) -> EResult<([Option<f32>; 5], Option<f32>)> {
    let Value::Object(o) = v else { return bad("`volumes` must be an object") };
    let mut out = [None; 5];
    let mut master = None;
    for (k, v) in o {
        let x = match v.as_f64() {
            Some(x) if (0.0..=1.0).contains(&x) => x as f32,
            _ => return bad(format!("`volumes.{k}` must be in 0.0..1.0")),
        };
        if k == "master" {
            master = Some(x);
        } else {
            let c = Channel::parse(k)
                .ok_or_else(|| EngineError::new(ErrorCode::BadRequest, format!("unknown channel `{k}` in `volumes`")))?;
            out[c as usize] = Some(x);
        }
    }
    Ok((out, master))
}

fn parse_chord(v: &Value) -> EResult<Vec<f64>> {
    let Value::Array(items) = v else { return bad("`chord_freqs` must be an array of frequencies") };
    if items.is_empty() || items.len() > MAX_CHORD_FREQS {
        return bad(format!("`chord_freqs` must have 1..{MAX_CHORD_FREQS} frequencies"));
    }
    items
        .iter()
        .map(|f| match f.as_f64() {
            Some(x) if (crate::tone::MIN_HZ..=crate::tone::MAX_HZ).contains(&x) => Ok(x),
            _ => bad("`chord_freqs` entries must be in 25..2000 Hz"),
        })
        .collect()
}

fn parse_kit(v: &Value) -> EResult<DrumKit> {
    let Value::String(s) = v else {
        let names: Vec<&str> = DRUM_KITS.iter().map(|k| k.as_str()).collect();
        return bad(format!("`kit` must be a string, one of {}", names.join(", ")));
    };
    DrumKit::parse(s).map_err(|m| EngineError::new(ErrorCode::BadRequest, m))
}

fn parse_ramp(v: &Value) -> EResult<Option<Ramp>> {
    match v {
        Value::Null => Ok(None),
        Value::Object(o) => {
            let target_bpm = ranged(o, "target_bpm", MIN_BPM, MAX_BPM)?
                .ok_or_else(|| EngineError::new(ErrorCode::BadRequest, "`ramp` needs `target_bpm`"))?;
            let step_bpm = match num(o, "step_bpm")? {
                Some(x) if x > 0.0 && x <= 60.0 => x,
                Some(_) => return bad("`ramp.step_bpm` must be in (0, 60]"),
                None => return bad("`ramp` needs `step_bpm`"),
            };
            let every_bars = int(o, "every_bars", 1, 64)?
                .ok_or_else(|| EngineError::new(ErrorCode::BadRequest, "`ramp` needs `every_bars`"))?;
            Ok(Some(Ramp { target_bpm, step_bpm, every_bars: every_bars as u32 }))
        }
        _ => bad("`ramp` must be an object or null"),
    }
}

impl RhythmUpdate {
    /// Parse the fields present in a `rhythm_update` (all optional).
    pub fn from_params(p: &Map<String, Value>) -> EResult<Self> {
        let unit = int(p, "beat_unit", 4, 8)?;
        if unit.is_some_and(|u| u != 4 && u != 8) {
            return bad("`beat_unit` must be 4 or 8");
        }
        let present = |k: &str| p.get(k).filter(|v| !v.is_null());
        Ok(RhythmUpdate {
            bpm: ranged(p, "bpm", MIN_BPM, MAX_BPM)?,
            beats_per_bar: int(p, "beats_per_bar", MIN_BEATS_PER_BAR, MAX_BEATS_PER_BAR)?,
            beat_unit: unit,
            subdivision: int(p, "subdivision", 1, MAX_SUBDIVISION)?,
            swing: ranged(p, "swing", 0.0, MAX_SWING)?,
            count_in_bars: int(p, "count_in_bars", 0, MAX_COUNT_IN_BARS)?,
            steps: present("steps").map(parse_steps).transpose()?,
            mutes: present("mutes").map(parse_mutes).transpose()?,
            volumes: present("volumes").map(parse_volumes).transpose()?,
            chord_freqs: present("chord_freqs").map(parse_chord).transpose()?,
            kit: present("kit").map(parse_kit).transpose()?,
            // `"ramp": null` clears, a missing ramp keeps it.
            ramp: p.get("ramp").map(parse_ramp).transpose()?,
        })
    }
}

impl RhythmConfig {
    /// Parse and validate a `rhythm_start`.
    pub fn from_params(p: &Map<String, Value>) -> EResult<Self> {
        let u = RhythmUpdate::from_params(p)?;
        let need = |what: &str| EngineError::new(ErrorCode::BadRequest, format!("rhythm_start needs `{what}`"));
        let mut mix = Mix::default();
        mix.apply(&u);
        Ok(RhythmConfig {
            bpm: u.bpm.ok_or_else(|| need("bpm"))?,
            beats_per_bar: u.beats_per_bar.ok_or_else(|| need("beats_per_bar"))?,
            beat_unit: u.beat_unit.unwrap_or(4),
            subdivision: u.subdivision.ok_or_else(|| need("subdivision"))?,
            swing: u.swing.unwrap_or(0.0),
            count_in_bars: u.count_in_bars.unwrap_or(0),
            steps: u.steps.ok_or_else(|| need("steps"))?,
            mix,
            chord_freqs: u.chord_freqs,
            kit: u.kit,
            ramp: u.ramp.flatten(),
        })
    }

    pub fn steps_per_bar(&self) -> usize {
        self.beats_per_bar * self.subdivision
    }
}

impl Mix {
    fn apply(&mut self, u: &RhythmUpdate) {
        if let Some(m) = &u.mutes {
            for (i, v) in m.iter().enumerate() {
                if let Some(b) = v {
                    self.mutes[i] = *b;
                }
            }
        }
        if let Some((v, master)) = &u.volumes {
            for (i, x) in v.iter().enumerate() {
                if let Some(x) = x {
                    self.volumes[i] = *x;
                }
            }
            if let Some(m) = master {
                self.master = *m;
            }
        }
    }
}

impl PreviewHit {
    pub fn from_params(p: &Map<String, Value>) -> EResult<Self> {
        let sound = match p.get("kind") {
            Some(Value::String(s)) => Sound::parse(s),
            _ => None,
        }
        .ok_or_else(|| {
            let names: Vec<&str> = SOUNDS.iter().map(|s| s.as_str()).collect();
            EngineError::new(ErrorCode::BadRequest, format!("`kind` must be one of {}", names.join(", ")))
        })?;
        let velocity = match p.get("velocity") {
            None | Some(Value::Null) => 1.0,
            v => velocity(v, "velocity")?,
        };
        let chord_freqs = p.get("chord_freqs").filter(|v| !v.is_null()).map(parse_chord).transpose()?;
        let kit = p.get("kit").filter(|v| !v.is_null()).map(parse_kit).transpose()?;
        Ok(PreviewHit { sound, velocity, chord_freqs, kit })
    }
}

// ---------------------------------------------------------------- sequencer

/// The running pattern: configuration plus the clock. Handed back by
/// [`RhythmState::start`] / [`RhythmState::stop`] when replaced, so the
/// rhythm thread frees it outside the audio lock.
pub struct Seq {
    cfg: RhythmConfig,
    /// Step position relative to bar 1, step 0; negative while counting in.
    pos: i64,
    /// Steps of the count-in (`pos` starts at `-count_in`).
    count_in: i64,
    /// Frames into the current step (fractional: no drift).
    clock: f64,
    /// Length of the current step in frames.
    cur_len: f64,
    /// The current step has not sounded yet.
    pending: bool,
    /// Completed bars since the last ramp move.
    ramp_bars: u32,
    /// Increments on every step (for `rhythm_tick` on step boundaries).
    serial: u64,
}

impl Seq {
    fn new(cfg: RhythmConfig, rate: u32) -> Self {
        let count_in = (cfg.count_in_bars * cfg.steps_per_bar()) as i64;
        let mut s = Seq { cfg, pos: -count_in, count_in, clock: 0.0, cur_len: 1.0, pending: true, ramp_bars: 0, serial: 0 };
        s.cur_len = s.step_len(rate);
        s
    }

    fn spb(&self) -> i64 {
        self.cfg.steps_per_bar().max(1) as i64
    }

    /// Frames of the current step: swing lengthens even and shortens odd
    /// steps of each pair within the bar (an unpaired last step stays plain,
    /// so the bar length never changes).
    fn step_len(&self, rate: u32) -> f64 {
        let base = rate as f64 * 60.0 / self.cfg.bpm / self.cfg.subdivision.max(1) as f64;
        let idx = self.pos.rem_euclid(self.spb());
        let s = self.cfg.swing;
        let k = if idx % 2 == 1 {
            1.0 - s
        } else if idx + 1 < self.spb() {
            1.0 + s
        } else {
            1.0
        };
        (base * k).max(1.0)
    }

    /// (bar, beat, step-in-bar) of the current position, 1-based bar/beat;
    /// during the count-in counted within the count-in.
    fn where_(&self) -> (i64, i64, i64) {
        let c = if self.pos < 0 { self.pos + self.count_in } else { self.pos };
        let spb = self.spb();
        let idx = c.rem_euclid(spb);
        (c.div_euclid(spb) + 1, idx / self.cfg.subdivision.max(1) as i64 + 1, idx)
    }

    fn advance(&mut self, rate: u32) {
        self.pos += 1;
        self.serial += 1;
        if self.pos > 0 && self.pos % self.spb() == 0 {
            // A bar is complete: the BPM trainer may move the tempo.
            if let Some(r) = self.cfg.ramp {
                self.ramp_bars += 1;
                if self.ramp_bars >= r.every_bars {
                    self.ramp_bars = 0;
                    let d = r.target_bpm - self.cfg.bpm;
                    self.cfg.bpm = if d.abs() <= r.step_bpm { r.target_bpm } else { self.cfg.bpm + r.step_bpm * d.signum() };
                    self.cfg.bpm = self.cfg.bpm.clamp(MIN_BPM, MAX_BPM);
                }
            }
        }
        self.cur_len = self.step_len(rate);
    }

    /// The hits of the current step (at most 6), with the mix applied.
    fn hits(&self) -> ([(Sound, f32); 6], usize) {
        let mut out = [(Sound::Click, 0.0f32); 6];
        let (_, _, idx) = self.where_();
        let sub = self.cfg.subdivision.max(1) as i64;
        let on_beat = idx % sub == 0;
        let beat = idx / sub;
        let bpb = self.cfg.beats_per_bar;
        if self.pos < 0 {
            // Count-in: a click on every beat, the accent on beat 1. Played
            // even when the click channel is muted (only the master applies).
            let g = self.cfg.mix.master;
            if on_beat && g > 0.0 {
                out[0] = (if idx == 0 { Sound::ClickAccent } else { Sound::Click }, g.min(1.0));
                return (out, 1);
            }
            return (out, 0);
        }
        if self.cfg.steps.is_empty() {
            return (out, 0);
        }
        let mut n = 0;
        let mut push = |s: Sound, v: f32| {
            let g = v * self.cfg.mix.gain(s.channel());
            if g > 0.0 && n < 6 {
                out[n] = (s, g.min(1.0));
                n += 1;
            }
        };
        let st = self.cfg.steps[(self.pos as usize) % self.cfg.steps.len()];
        let acc = |v: f32| if st.accent { (v * 1.25).min(1.0) } else { v };
        if let Some(s) = st.strum.sound() {
            push(s, acc(if st.accent { 1.0 } else { 0.8 }));
        }
        if st.kick > 0.0 {
            push(Sound::Kick, acc(st.kick));
        }
        if st.snare > 0.0 {
            push(Sound::Snare, acc(st.snare));
        }
        if st.hat_open > 0.0 {
            push(Sound::HatOpen, acc(st.hat_open));
        } else if st.hat > 0.0 {
            push(Sound::Hat, acc(st.hat));
        }
        if st.click > 0.0 {
            // Bar line (or accent) → accent; beats → click (compound x/8:
            // the dotted-quarter pulse, other eighths sub); off-beats → sub.
            let compound = self.cfg.beat_unit == 8 && bpb.is_multiple_of(3) && bpb > 3;
            let s = if idx == 0 || st.accent {
                Sound::ClickAccent
            } else if on_beat && (!compound || beat % 3 == 0) {
                Sound::Click
            } else {
                Sound::ClickSub
            };
            push(s, acc(st.click));
        }
        (out, n)
    }
}

// ---------------------------------------------------------------- mixing

#[derive(Default)]
struct Voice {
    pcm: Option<Arc<Vec<f32>>>,
    sound: Option<Sound>,
    pos: usize,
    gain: f32,
    /// Fading out: (frames left, fade length).
    fade: Option<(usize, usize)>,
}

impl Voice {
    fn active(&self) -> bool {
        match &self.pcm {
            Some(p) => self.pos < p.len() && self.fade.is_none_or(|(left, _)| left > 0),
            None => false,
        }
    }
}

/// Position report of the sequencer (read by the rhythm thread).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Snapshot {
    pub playing: bool,
    pub counting_in: bool,
    pub bar: i64,
    pub beat: i64,
    pub step: i64,
    pub step_progress: f64,
    pub bpm: f64,
    pub serial: u64,
}

impl Default for Snapshot {
    fn default() -> Self {
        Snapshot { playing: false, counting_in: false, bar: 1, beat: 1, step: 0, step_progress: 0.0, bpm: 0.0, serial: 0 }
    }
}

impl Snapshot {
    pub fn to_json(self) -> Value {
        json!({
            "playing": self.playing,
            "counting_in": self.counting_in,
            "bar": self.bar,
            "beat": self.beat,
            "step": self.step,
            "step_progress": (self.step_progress.clamp(0.0, 1.0) * 1000.0).round() / 1000.0,
            "bpm": (self.bpm * 10.0).round() / 10.0,
        })
    }
}

/// Number of trigger records kept for the tests.
#[cfg(test)]
const TRACE: usize = 256;

/// What the audio callback renders: the sequencer and the voice pool.
pub struct RhythmState {
    /// Output rate (set when the device opens).
    pub rate: u32,
    bank: Option<Arc<Bank>>,
    voices: [Voice; MAX_VOICES],
    seq: Option<Seq>,
    pub stream_error: Option<String>,
    scratch: Vec<f32>,
    pub snapshot: Snapshot,
    /// Frames rendered since the device opened.
    frames: u64,
    /// Triggers (frame, sound) for the tests (a fixed ring, no allocation).
    #[cfg(test)]
    trace: Vec<(u64, Sound, f32)>,
}

impl Default for RhythmState {
    fn default() -> Self {
        RhythmState {
            rate: 0,
            bank: None,
            voices: Default::default(),
            seq: None,
            stream_error: None,
            scratch: vec![0.0; BLOCK],
            snapshot: Snapshot::default(),
            frames: 0,
            #[cfg(test)]
            trace: Vec::with_capacity(TRACE),
        }
    }
}

impl RhythmState {
    fn fade_frames(&self) -> usize {
        ((self.rate.max(1) as f64 * FADE_S) as usize).max(1)
    }

    /// Install a sound bank (rendered by the caller, outside the lock);
    /// returns the replaced one so the caller can keep it alive.
    pub fn set_bank(&mut self, bank: Arc<Bank>) -> Option<Arc<Bank>> {
        self.bank.replace(bank)
    }

    pub fn bank(&self) -> Option<&Arc<Bank>> {
        self.bank.as_ref()
    }

    /// Start (or restart) the sequencer at bar 1 (after the count-in). The
    /// voices of a running pattern fade out over 10 ms; the replaced
    /// sequencer is returned so the caller frees it outside the audio lock.
    #[must_use = "drop the replaced sequencer outside the audio lock"]
    pub fn start(&mut self, cfg: RhythmConfig) -> Option<Seq> {
        self.fade_voices();
        let old = self.seq.replace(Seq::new(cfg, self.rate.max(1)));
        self.update_snapshot();
        old
    }

    /// Whether the sequencer runs.
    pub fn is_playing(&self) -> bool {
        self.seq.is_some()
    }

    /// Anything audible: the sequencer or a ringing (or fading) voice.
    pub fn is_active(&self) -> bool {
        self.seq.is_some() || self.voices.iter().any(Voice::active)
    }

    /// Fade every sounding voice out over 10 ms (voices already fading keep
    /// their shorter fade).
    fn fade_voices(&mut self) {
        let n = self.fade_frames();
        for v in self.voices.iter_mut().filter(|v| v.active()) {
            if v.fade.is_none() {
                v.fade = Some((n, n));
            }
        }
    }

    /// Stop at once: no further steps, the ringing voices fade out over
    /// 10 ms. Returns the sequencer (`Some` if it ran) for the caller to free
    /// outside the audio lock.
    #[must_use = "drop the stopped sequencer outside the audio lock"]
    pub fn stop(&mut self) -> Option<Seq> {
        let old = self.seq.take()?;
        self.fade_voices();
        self.update_snapshot();
        Some(old)
    }

    /// Drop the sequencer and silence all voices at once (dead stream,
    /// shutdown); the sequencer is returned to be freed outside the lock.
    #[must_use = "drop the sequencer outside the audio lock"]
    pub fn clear(&mut self) -> Option<Seq> {
        let old = self.seq.take();
        for v in &mut self.voices {
            v.fade = None;
            v.pos = v.pcm.as_ref().map_or(0, |p| p.len());
        }
        self.update_snapshot();
        old
    }

    /// Live update without losing the position: the current step keeps its
    /// progress (fraction) and the bar keeps its place. `false` when stopped.
    /// Takes the update by value and hands it back holding the replaced
    /// steps / chord (or its own, unused), so no heap buffer is freed under
    /// the audio lock: the caller drops it after unlocking.
    pub fn update(&mut self, mut u: RhythmUpdate) -> (bool, RhythmUpdate) {
        let rate = self.rate.max(1);
        let Some(seq) = self.seq.as_mut() else { return (false, u) };
        let frac = (seq.clock / seq.cur_len).clamp(0.0, 1.0);
        let old_spb = seq.spb();
        let c = &mut seq.cfg;
        if let Some(v) = u.bpm {
            c.bpm = v;
        }
        if let Some(v) = u.beat_unit {
            c.beat_unit = v;
        }
        if let Some(v) = u.swing {
            c.swing = v;
        }
        if let Some(v) = u.steps.take().filter(|v| !v.is_empty()) {
            u.steps = Some(std::mem::replace(&mut c.steps, v));
        }
        if let Some(r) = u.ramp {
            c.ramp = r;
            seq.ramp_bars = 0;
        }
        c.mix.apply(&u);
        if let Some(v) = u.chord_freqs.take() {
            u.chord_freqs = c.chord_freqs.replace(v);
        }
        if u.kit.is_some() {
            c.kit = u.kit;
        }
        if u.beats_per_bar.is_some() || u.subdivision.is_some() {
            c.beats_per_bar = u.beats_per_bar.unwrap_or(c.beats_per_bar);
            c.subdivision = u.subdivision.unwrap_or(c.subdivision);
            // Same bar, same place in it (scaled to the new grid).
            let new_spb = seq.spb();
            let map = |p: i64| -> i64 {
                let (bar, idx) = (p.div_euclid(old_spb), p.rem_euclid(old_spb));
                bar * new_spb + (idx * new_spb / old_spb).min(new_spb - 1)
            };
            if seq.pos < 0 {
                let c_in = seq.pos + seq.count_in;
                let new_count_in = (seq.cfg.count_in_bars * seq.cfg.steps_per_bar()) as i64;
                seq.pos = map(c_in) - new_count_in;
                seq.count_in = new_count_in;
            } else {
                seq.pos = map(seq.pos);
            }
        }
        if let Some(v) = u.count_in_bars {
            seq.cfg.count_in_bars = v;
        }
        seq.cur_len = seq.step_len(rate);
        seq.clock = frac * seq.cur_len;
        self.update_snapshot();
        (true, u)
    }

    /// Whether a voice still plays a buffer that only `bank` owns (a buffer
    /// the installed bank shares stays alive with it). A retired bank is
    /// dropped only once this is `false` (after [`Self::release_idle_voices`]),
    /// so the audio callback never holds the last reference.
    pub fn uses_bank(&self, bank: &Bank) -> bool {
        let shared = |p: &Arc<Vec<f32>>| self.bank.as_ref().is_some_and(|b| b.pcm.iter().any(|q| Arc::ptr_eq(p, q)));
        self.voices.iter().filter_map(|v| v.pcm.as_ref()).any(|p| {
            !shared(p) && bank.pcm.iter().any(|q| Arc::ptr_eq(p, q))
        })
    }

    /// Drop the sample references of finished voices (rhythm thread, before
    /// a retired bank goes away), so the callback never frees a buffer when
    /// it reuses the slot.
    pub fn release_idle_voices(&mut self) {
        for v in self.voices.iter_mut().filter(|v| !v.active()) {
            v.pcm = None;
            v.sound = None;
        }
    }

    /// Start a one-shot voice (a preview hit) at `velocity`.
    /// Never touches the sequencer: a preview while a stop fades out only
    /// adds its voice.
    pub fn preview(&mut self, s: Sound, velocity: f32) {
        let g = self.seq.as_ref().map_or(1.0, |q| q.cfg.mix.master);
        self.trigger(s, velocity * g);
    }

    /// Start a voice: a strum chokes the ringing strums, a closed hat the
    /// open hat (10 ms fades); a full pool steals the voice furthest along.
    fn trigger(&mut self, s: Sound, gain: f32) {
        let Some(bank) = self.bank.as_ref() else { return };
        let pcm = bank.get(s);
        let fade = self.fade_frames();
        for v in self.voices.iter_mut().filter(|v| v.active() && v.fade.is_none()) {
            let choke = match s {
                _ if s.is_strum() => v.sound.is_some_and(Sound::is_strum),
                Sound::Hat | Sound::HatOpen => v.sound == Some(Sound::HatOpen),
                _ => false,
            };
            if choke {
                v.fade = Some((fade, fade));
            }
        }
        let slot = match self.voices.iter().position(|v| !v.active()) {
            Some(i) => i,
            None => {
                let mut best = 0;
                for (i, v) in self.voices.iter().enumerate() {
                    let frac = |v: &Voice| v.pos as f64 / v.pcm.as_ref().map_or(1, |p| p.len().max(1)) as f64;
                    if frac(v) > frac(&self.voices[best]) {
                        best = i;
                    }
                }
                best
            }
        };
        let v = &mut self.voices[slot];
        // Assigning the Arc clone drops the slot's old reference; the bank
        // (or the retired banks the rhythm thread keeps) still owns it.
        v.pcm = Some(pcm.clone());
        v.sound = Some(s);
        v.pos = 0;
        v.gain = gain;
        v.fade = None;
        #[cfg(test)]
        if self.trace.len() < TRACE {
            self.trace.push((self.frames, s, gain));
        }
    }

    /// Mix the voices into `out` (added).
    fn mix_voices(voices: &mut [Voice; MAX_VOICES], out: &mut [f32]) {
        for v in voices.iter_mut() {
            let Some(pcm) = v.pcm.as_ref() else { continue };
            for o in out.iter_mut() {
                if v.pos >= pcm.len() {
                    break;
                }
                let g = match &mut v.fade {
                    Some((0, _)) => {
                        v.pos = pcm.len();
                        break;
                    }
                    Some((left, total)) => {
                        let g = *left as f32 / *total as f32;
                        *left -= 1;
                        g
                    }
                    None => 1.0,
                };
                *o += pcm[v.pos] * v.gain * g;
                v.pos += 1;
            }
        }
    }

    /// Render `frames` (at most [`BLOCK`]) mono frames into `scratch`:
    /// sequencer steps fire on their exact frame. No allocation.
    pub fn render(&mut self, frames: usize) {
        let frames = frames.min(BLOCK);
        let rate = self.rate.max(1);
        let mut scratch = std::mem::take(&mut self.scratch);
        let out = &mut scratch[..frames];
        out.fill(0.0);
        let mut i = 0;
        while i < frames {
            let mut chunk = frames - i;
            if self.seq.is_some() {
                if self.seq.as_ref().is_some_and(|s| s.pending) {
                    let (hits, n) = self.seq.as_ref().map(Seq::hits).unwrap_or(([(Sound::Click, 0.0); 6], 0));
                    for &(s, g) in &hits[..n] {
                        self.trigger(s, g);
                    }
                    if let Some(s) = self.seq.as_mut() {
                        s.pending = false;
                    }
                }
                if let Some(s) = self.seq.as_ref() {
                    let left = (s.cur_len - s.clock).ceil().max(1.0) as usize;
                    chunk = chunk.min(left);
                }
            }
            Self::mix_voices(&mut self.voices, &mut out[i..i + chunk]);
            if let Some(s) = self.seq.as_mut() {
                s.clock += chunk as f64;
                if s.clock >= s.cur_len - 1e-9 {
                    s.clock -= s.cur_len;
                    s.advance(rate);
                    s.pending = true;
                }
            }
            self.frames += chunk as u64;
            i += chunk;
        }
        for o in out.iter_mut() {
            *o = soft_limit(*o);
        }
        self.scratch = scratch;
        self.update_snapshot();
    }

    fn update_snapshot(&mut self) {
        let serial = self.snapshot.serial;
        self.snapshot = match self.seq.as_ref() {
            Some(s) => {
                let (bar, beat, idx) = s.where_();
                // The step of the whole pattern (0…total_steps - 1, across
                // its bars); bar 0 with the step in the bar while counting in.
                let counting_in = s.pos < 0;
                let (bar, step) = if counting_in {
                    (0, idx)
                } else {
                    (bar, s.pos.rem_euclid(s.cfg.steps.len().max(1) as i64))
                };
                Snapshot {
                    playing: true,
                    counting_in,
                    bar,
                    beat,
                    step,
                    step_progress: (s.clock / s.cur_len).clamp(0.0, 1.0),
                    bpm: s.cfg.bpm,
                    serial: s.serial,
                }
            }
            None => Snapshot { serial, ..Snapshot::default() },
        };
    }

    /// The last rendered block.
    pub fn output(&self, frames: usize) -> &[f32] {
        &self.scratch[..frames.min(BLOCK)]
    }
}

/// Transparent below the knee, then bends smoothly towards ±1.
fn soft_limit(x: f32) -> f32 {
    if !x.is_finite() {
        return 0.0;
    }
    let a = x.abs();
    if a <= LIMIT_KNEE {
        return x;
    }
    let r = 1.0 - LIMIT_KNEE;
    let y = LIMIT_KNEE + r * ((a - LIMIT_KNEE) / r).tanh();
    y.copysign(x)
}

// ---------------------------------------------------------------- output

/// Where the rhythm plays. Created and used on the rhythm thread only.
pub trait RhythmDevice {
    /// Open the output pulling audio from `state`; returns its sample rate.
    fn open(&mut self, state: Arc<Mutex<RhythmState>>) -> EResult<u32>;
    fn is_open(&self) -> bool;
    fn close(&mut self);
}

pub type RhythmDeviceFactory = Arc<dyn Fn() -> Box<dyn RhythmDevice> + Send + Sync>;

pub fn cpal_device_factory() -> RhythmDeviceFactory {
    Arc::new(|| Box::new(CpalRhythmDevice { stream: None }) as Box<dyn RhythmDevice>)
}

/// The default output device through cpal (like the song player).
pub struct CpalRhythmDevice {
    stream: Option<cpal::Stream>,
}

fn fill<T: SizedSample + FromSample<f32>>(state: &Mutex<RhythmState>, data: &mut [T], dev_ch: usize) {
    let dev_ch = dev_ch.max(1);
    let mut st = state.lock().unwrap_or_else(|p| p.into_inner());
    let silence = T::from_sample(0.0f32);
    for block in data.chunks_mut(BLOCK * dev_ch) {
        let frames = block.len() / dev_ch;
        st.render(frames);
        let buf = st.output(frames);
        for (f, out) in block.chunks_exact_mut(dev_ch).enumerate() {
            let v = T::from_sample(buf[f]);
            // Front left/right only (like the song player).
            let (front, rest) = out.split_at_mut(dev_ch.min(2));
            front.iter_mut().for_each(|o| *o = v);
            rest.iter_mut().for_each(|o| *o = silence);
        }
    }
}

fn build_stream<T: SizedSample + FromSample<f32>>(
    device: &cpal::Device,
    config: cpal::StreamConfig,
    state: Arc<Mutex<RhythmState>>,
) -> Result<cpal::Stream, cpal::Error> {
    let dev_ch = config.channels as usize;
    let st_err = state.clone();
    device.build_output_stream(
        config,
        move |data: &mut [T], _| fill(&state, data, dev_ch),
        move |e| {
            if let Ok(mut st) = st_err.lock() {
                st.stream_error = Some(e.to_string());
            }
        },
        None,
    )
}

impl RhythmDevice for CpalRhythmDevice {
    fn open(&mut self, state: Arc<Mutex<RhythmState>>) -> EResult<u32> {
        let device = cpal::default_host()
            .default_output_device()
            .ok_or_else(|| EngineError::new(ErrorCode::NoAudioDevice, "no audio output device"))?;
        let (config, fmt) = crate::player::choose_config(&device, 48000)?;
        let rate = config.sample_rate;
        let no_dev = |e: cpal::Error| EngineError::new(ErrorCode::NoAudioDevice, format!("audio stream: {e}"));
        let stream = match fmt {
            SampleFormat::F32 => build_stream::<f32>(&device, config, state),
            SampleFormat::I16 => build_stream::<i16>(&device, config, state),
            _ => build_stream::<i32>(&device, config, state),
        }
        .map_err(no_dev)?;
        stream
            .play()
            .map_err(|e| EngineError::new(ErrorCode::NoAudioDevice, format!("cannot start the rhythm: {e}")))?;
        self.stream = Some(stream);
        Ok(rate)
    }

    fn is_open(&self) -> bool {
        self.stream.is_some()
    }

    fn close(&mut self) {
        self.stream = None;
    }
}

// ---------------------------------------------------------------- thread

pub enum RhythmMsg {
    Start(Value, RhythmConfig),
    Update(Value, RhythmUpdate),
    /// Stop; answers `{"stopped": bool}` when an id is given.
    Stop(Option<Value>),
    Preview(Value, PreviewHit),
    Shutdown,
}

pub struct RhythmHandle {
    tx: Sender<RhythmMsg>,
    thread: Mutex<Option<std::thread::JoinHandle<()>>>,
}

impl RhythmHandle {
    pub fn send(&self, msg: RhythmMsg) {
        let _ = self.tx.send(msg);
    }

    /// Stop the rhythm thread and close the device (idempotent).
    pub fn shutdown(&self) {
        let _ = self.tx.send(RhythmMsg::Shutdown);
        if let Some(t) = self.thread.lock().unwrap_or_else(|p| p.into_inner()).take() {
            let _ = t.join();
        }
    }

    /// The thread has been joined.
    #[cfg(test)]
    pub fn is_shut_down(&self) -> bool {
        self.thread.lock().unwrap_or_else(|p| p.into_inner()).is_none()
    }
}

pub fn spawn(out: Out, factory: RhythmDeviceFactory) -> RhythmHandle {
    let (tx, rx) = mpsc::channel();
    let thread = std::thread::Builder::new()
        .name("rhythm".into())
        .spawn(move || Worker::new(out, factory).run(rx))
        .expect("spawn rhythm thread");
    RhythmHandle { tx, thread: Mutex::new(Some(thread)) }
}

/// The rhythm thread: device, shared state, retired banks, tick timing.
struct Worker {
    out: Out,
    device: Box<dyn RhythmDevice>,
    state: Arc<Mutex<RhythmState>>,
    /// Replaced banks, kept until no voice plays their buffers.
    retired: Vec<Arc<Bank>>,
    last_tick: Option<(Instant, u64)>,
    idle_since: Option<Instant>,
}

impl Worker {
    fn new(out: Out, factory: RhythmDeviceFactory) -> Self {
        Worker {
            out,
            device: factory(),
            state: Arc::new(Mutex::new(RhythmState::default())),
            retired: Vec::new(),
            last_tick: None,
            idle_since: None,
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, RhythmState> {
        self.state.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// A pending stream error: drop everything and close the dead output.
    /// Returns whether the sequencer was playing.
    fn take_stream_error(&mut self) -> Option<bool> {
        let (was, old) = {
            let mut s = self.lock();
            s.stream_error.take()?;
            let was = s.is_playing();
            (was, s.clear())
        };
        drop(old);
        self.device.close();
        Some(was)
    }

    /// [`Self::take_stream_error`] that also tells the app: `rhythm_stopped`
    /// (`audio_error`) when the sequencer was playing. `true` on an error.
    fn handle_stream_error(&mut self) -> bool {
        let Some(was_playing) = self.take_stream_error() else { return false };
        self.last_tick = None;
        self.idle_since = None;
        if was_playing {
            self.out.send(event("rhythm_stopped", json!({"reason": "audio_error"})));
        }
        true
    }

    /// Open the output if needed (only with `open`) and make sure the bank
    /// matches its rate, `chord` and `kit` (`None`: keep the current one).
    /// `Ok(false)`: closed and not reopened.
    fn ensure_ready(&mut self, chord: Option<&[f64]>, kit: Option<DrumKit>, open: bool) -> EResult<bool> {
        // An error reported before this request belongs to the old stream
        // (the sequencer, if any, was reported stopped).
        self.handle_stream_error();
        if !self.device.is_open() && !open {
            return Ok(false);
        }
        if !self.device.is_open() {
            self.lock().stream_error = None;
            let rate = self.device.open(self.state.clone())?;
            if !(8000..=384_000).contains(&rate) {
                self.device.close();
                return err(ErrorCode::NoAudioDevice, format!("output rate {rate} Hz is not supported"));
            }
            self.lock().rate = rate;
        }
        let (rate, current) = {
            let s = self.lock();
            (s.rate, s.bank().cloned())
        };
        // Rendered here, outside the lock: the audio callback keeps running.
        // Only what changed is re-rendered; the rest is shared with the old bank.
        let new_bank = match current.as_deref() {
            Some(b) if b.rate == rate => {
                let chord = chord.filter(|c| *c != b.chord.as_slice());
                match (chord, kit.filter(|k| *k != b.kit)) {
                    (None, None) => None,
                    (Some(c), None) => Some(b.with_chord(c)),
                    (None, Some(k)) => Some(b.with_kit(k)),
                    (Some(c), Some(k)) => Some(Bank::build_with_kit(rate, k, c)),
                }
            }
            b => {
                let chord = chord.or(b.map(|b| b.chord.as_slice())).unwrap_or(&DEFAULT_CHORD);
                let kit = kit.or(b.map(|b| b.kit)).unwrap_or_default();
                Some(Bank::build_with_kit(rate, kit, chord))
            }
        };
        if let Some(b) = new_bank {
            let old = self.lock().set_bank(Arc::new(b));
            if let Some(old) = old {
                self.retired.push(old);
            }
        }
        Ok(true)
    }

    fn start(&mut self, cfg: RhythmConfig) -> EResult<Value> {
        self.ensure_ready(cfg.chord_freqs.as_deref(), cfg.kit, true)?;
        let reply = json!({"bpm": cfg.bpm, "total_steps": cfg.steps.len()});
        let old = self.lock().start(cfg);
        // Freed here, outside the audio lock.
        drop(old);
        self.last_tick = None;
        Ok(reply)
    }

    fn update(&mut self, u: RhythmUpdate) -> EResult<Value> {
        // A dead stream first: the app hears `rhythm_stopped`, and the
        // device is not reopened for an update.
        if self.handle_stream_error() || !self.lock().is_playing() {
            return Ok(json!({"updated": false}));
        }
        // New strums / drums only for a running output (never reopened
        // here); the replaced bank is retired, never dropped under the lock.
        if (u.chord_freqs.is_some() || u.kit.is_some()) && !self.ensure_ready(u.chord_freqs.as_deref(), u.kit, false)? {
            return Ok(json!({"updated": false}));
        }
        let (updated, spent) = self.lock().update(u);
        // The replaced steps / chord are freed here, outside the audio lock.
        drop(spent);
        Ok(json!({"updated": updated}))
    }

    fn preview(&mut self, p: PreviewHit) -> EResult<Value> {
        self.ensure_ready(p.chord_freqs.as_deref(), p.kit, true)?;
        self.lock().preview(p.sound, p.velocity);
        Ok(json!({"played": true}))
    }

    fn guarded(&mut self, what: &str, f: impl FnOnce(&mut Self) -> EResult<Value>) -> EResult<Value> {
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| f(self)))
            .unwrap_or_else(|_| err(ErrorCode::Internal, format!("internal error (panic) in the rhythm {what}")))
    }

    /// `rhythm_tick` on every new step and at least every [`TICK_EVERY`];
    /// one final tick (`playing: false`) when the sequencer stops.
    fn tick(&mut self, snap: Snapshot) {
        let now = Instant::now();
        let due = match self.last_tick {
            None => snap.playing,
            Some((t, serial)) => {
                if !snap.playing {
                    true
                } else {
                    serial != snap.serial || now.duration_since(t) >= TICK_EVERY
                }
            }
        };
        if due {
            self.out.send(event("rhythm_tick", snap.to_json()));
            self.last_tick = if snap.playing { Some((now, snap.serial)) } else { None };
        }
    }

    /// One look at the shared state per poll, under a single lock: drops the
    /// sample references of finished voices, moves the retired banks no
    /// voice plays any more to the front (in place, no allocation) and reads
    /// the status. Those banks are freed after unlocking.
    fn poll(&mut self) -> Status {
        let (status, unused) = {
            let mut s = self.state.lock().unwrap_or_else(|p| p.into_inner());
            let mut unused = 0;
            if !self.retired.is_empty() {
                s.release_idle_voices();
                for i in 0..self.retired.len() {
                    if !s.uses_bank(&self.retired[i]) {
                        self.retired.swap(i, unused);
                        unused += 1;
                    }
                }
            }
            let status = Status {
                playing: s.is_playing(),
                active: s.is_active(),
                stream_error: s.stream_error.is_some(),
                snapshot: s.snapshot,
            };
            (status, unused)
        };
        // Freed here, never in the audio callback.
        self.retired.drain(..unused);
        status
    }

    fn run(mut self, rx: Receiver<RhythmMsg>) {
        let mut busy = false;
        loop {
            let wait = if busy { POLL } else { Duration::from_millis(100) };
            match rx.recv_timeout(wait) {
                Ok(RhythmMsg::Shutdown) | Err(RecvTimeoutError::Disconnected) => break,
                Ok(RhythmMsg::Start(id, cfg)) => {
                    let r = self.guarded("player", |w| w.start(cfg));
                    self.out.reply(&id, r);
                }
                Ok(RhythmMsg::Update(id, u)) => {
                    let r = self.guarded("player", |w| w.update(u));
                    self.out.reply(&id, r);
                }
                Ok(RhythmMsg::Preview(id, p)) => {
                    let r = self.guarded("preview", |w| w.preview(p));
                    self.out.reply(&id, r);
                }
                Ok(RhythmMsg::Stop(id)) => {
                    let old = self.lock().stop();
                    let stopped = old.is_some();
                    // Freed here, outside the audio lock.
                    drop(old);
                    if let Some(id) = id {
                        self.out.reply(&id, Ok(json!({"stopped": stopped})));
                    }
                }
                Err(RecvTimeoutError::Timeout) => {}
            }
            let st = self.poll();
            busy = st.playing || self.last_tick.is_some();
            if !self.device.is_open() {
                continue;
            }
            if st.stream_error && self.handle_stream_error() {
                busy = false;
                continue;
            }
            self.tick(st.snapshot);
            if st.active {
                self.idle_since = None;
            } else if self.idle_since.get_or_insert_with(Instant::now).elapsed() >= IDLE_CLOSE {
                self.device.close();
                self.idle_since = None;
            }
        }
        // Silence before the stream goes away.
        let old = self.lock().clear();
        drop(old);
        self.device.close();
    }
}

/// What [`Worker::poll`] read from the shared state.
struct Status {
    playing: bool,
    active: bool,
    stream_error: bool,
    snapshot: Snapshot,
}

#[cfg(test)]
pub mod tests {
    use super::*;

    const RATE: u32 = 48000;

    fn step(strum: &str, kick: f32, snare: f32, hat: f32, click: f32) -> Step {
        Step { strum: Strum::parse(strum).unwrap(), kick, snare, hat, click, ..Default::default() }
    }

    fn config(bpm: f64, bpb: usize, sub: usize, steps: Vec<Step>) -> RhythmConfig {
        RhythmConfig {
            bpm,
            beats_per_bar: bpb,
            beat_unit: 4,
            subdivision: sub,
            swing: 0.0,
            count_in_bars: 0,
            steps,
            mix: Mix::default(),
            chord_freqs: None,
            kit: None,
            ramp: None,
        }
    }

    fn state() -> RhythmState {
        let mut s = RhythmState { rate: RATE, ..Default::default() };
        s.set_bank(Arc::new(Bank::new(RATE, &DEFAULT_CHORD)));
        s
    }

    /// Render `frames` in callback-sized blocks; returns the audio.
    fn run(s: &mut RhythmState, frames: usize, block: usize) -> Vec<f32> {
        let mut out = Vec::with_capacity(frames);
        let mut left = frames;
        while left > 0 {
            let n = left.min(block);
            s.render(n);
            out.extend_from_slice(s.output(n));
            left -= n;
        }
        out
    }

    fn frames_of(s: &RhythmState, kind: Sound) -> Vec<u64> {
        s.trace.iter().filter(|t| t.1 == kind).map(|t| t.0).collect()
    }

    #[test]
    fn sounds_are_finite_bounded_and_shaped() {
        for rate in [8000, 44100, 48000] {
            let b = Bank::new(rate, &DEFAULT_CHORD);
            for s in SOUNDS {
                let x = b.get(s);
                assert!(!x.is_empty(), "{s:?}");
                assert!(x.iter().all(|v| v.is_finite() && v.abs() <= 1.0), "{s:?} @ {rate}");
                let peak = x.iter().fold(0.0f32, |a, v| a.max(v.abs()));
                assert!(peak > 0.2, "{s:?} @ {rate}: peak {peak}");
                assert!(x.last().unwrap().abs() < 0.02, "{s:?} ends with a click");
            }
            let secs = |s: Sound| b.get(s).len() as f64 / rate as f64;
            assert!((secs(Sound::Hat) - 0.040).abs() < 0.002);
            assert!((secs(Sound::HatOpen) - 0.260).abs() < 0.002);
            for c in [Sound::ClickAccent, Sound::Click, Sound::ClickSub] {
                assert!((secs(c) - 0.022).abs() < 0.002, "{c:?}");
            }
        }
        let b = Bank::new(RATE, &DEFAULT_CHORD);
        // Kick: the pitch drops (zero crossings early vs late).
        let k = b.get(Sound::Kick);
        let zc = |x: &[f32]| x.windows(2).filter(|w| w[0].signum() != w[1].signum()).count();
        assert!(zc(&k[480..2880]) > zc(&k[7200..9600]), "kick pitch does not drop");
        // Down strum: the low string first; up strum: the high string first,
        // and brighter (more high-frequency energy relative to the level).
        let hf = |x: &[f32]| {
            let d: f64 = x.windows(2).map(|w| ((w[1] - w[0]) as f64).powi(2)).sum();
            let e: f64 = x.iter().map(|v| (*v as f64).powi(2)).sum();
            d / e.max(1e-12)
        };
        let (d, u) = (b.get(Sound::StrumD), b.get(Sound::StrumU));
        assert!(hf(&u[..9600]) > hf(&d[..9600]), "up strum not brighter");
        // In the first 5 ms only one string sounds: low for D, high for U.
        assert!(zc(&d[..240]) < zc(&u[..240]), "string order");
        // A muted strum is short.
        assert!(b.get(Sound::StrumX).len() < RATE as usize / 5);
        // A new chord only re-renders the strums.
        let b2 = b.with_chord(&[110.0, 164.81, 220.0]);
        assert!(Arc::ptr_eq(b.get(Sound::Kick), b2.get(Sound::Kick)));
        assert!(!Arc::ptr_eq(b.get(Sound::StrumD), b2.get(Sound::StrumD)));
    }

    #[test]
    fn steps_fire_on_their_exact_frames() {
        let mut s = state();
        // 120 BPM, 4/4, eighths: a click on every step = 12 000 frames.
        let _ = s.start(config(120.0, 4, 2, vec![step("-", 0.0, 0.0, 0.0, 1.0); 8]));
        // Odd callback sizes must not matter.
        run(&mut s, 12_000 * 16 + 5, 441);
        let clicks: Vec<u64> = s.trace.iter().map(|t| t.0).collect();
        assert_eq!(clicks, (0..=16).map(|k| k * 12_000).collect::<Vec<_>>());
        // Bar 1 step 0 → accent, beats → click, off-beats → sub.
        let kinds: Vec<Sound> = s.trace.iter().map(|t| t.1).collect();
        assert_eq!(&kinds[..4], &[Sound::ClickAccent, Sound::ClickSub, Sound::Click, Sound::ClickSub]);
        assert_eq!(kinds[8], Sound::ClickAccent);
        // A fractional step length does not drift: 7 steps of 6857.14 frames.
        let mut s = state();
        let _ = s.start(config(140.0, 7, 3, vec![step("-", 0.0, 0.0, 0.0, 1.0); 21]));
        run(&mut s, 48_000 * 3, 512);
        let step = 48_000.0 * 60.0 / 140.0 / 3.0;
        for (k, (f, _, _)) in s.trace.iter().enumerate() {
            assert!((*f as f64 - k as f64 * step).abs() <= 1.0, "step {k} at {f}");
        }
    }

    #[test]
    fn swing_delays_the_odd_steps_of_each_pair() {
        let mut s = state();
        let mut cfg = config(120.0, 4, 2, vec![step("-", 0.0, 0.0, 1.0, 0.0); 8]);
        cfg.swing = 0.25;
        let _ = s.start(cfg);
        run(&mut s, 48_001, 256);
        let hats = frames_of(&s, Sound::Hat);
        assert_eq!(&hats[..5], &[0, 15_000, 24_000, 39_000, 48_000]);
        // An odd number of steps per bar keeps the bar length: the unpaired
        // last step is plain.
        let mut s = state();
        let mut cfg = config(120.0, 3, 1, vec![step("-", 0.0, 0.0, 1.0, 0.0); 3]);
        cfg.swing = 0.5;
        let _ = s.start(cfg);
        run(&mut s, 24_000 * 6 + 1, 300);
        assert_eq!(frames_of(&s, Sound::Hat), vec![0, 36_000, 48_000, 72_000, 108_000, 120_000, 144_000]);
    }

    #[test]
    fn count_in_clicks_before_bar_one() {
        let mut s = state();
        let mut cfg = config(120.0, 4, 2, vec![step("D", 1.0, 0.0, 0.0, 0.0); 8]);
        cfg.count_in_bars = 1;
        // The click channel is muted: the count-in still sounds.
        cfg.mix.mutes[Channel::Click as usize] = true;
        let _ = s.start(cfg);
        assert!(s.snapshot.counting_in);
        run(&mut s, 24_000 * 3 + 10, 333);
        assert!(s.snapshot.counting_in && s.snapshot.beat == 4, "{:?}", s.snapshot);
        run(&mut s, 24_000, 333);
        assert!(!s.snapshot.counting_in, "{:?}", s.snapshot);
        assert_eq!((s.snapshot.bar, s.snapshot.beat), (1, 1));
        let t: Vec<(u64, Sound)> = s.trace.iter().map(|t| (t.0, t.1)).collect();
        assert_eq!(&t[..4], &[(0, Sound::ClickAccent), (24_000, Sound::Click), (48_000, Sound::Click), (72_000, Sound::Click)]);
        // Bar 1 step 0 lands right after the four count-in beats.
        assert_eq!(frames_of(&s, Sound::Kick)[0], 96_000);
        assert_eq!(frames_of(&s, Sound::StrumD)[0], 96_000);
    }

    #[test]
    fn ramp_moves_the_tempo_every_n_bars_up_to_the_target() {
        let mut s = state();
        let mut cfg = config(100.0, 2, 1, vec![step("-", 1.0, 0.0, 0.0, 0.0)]);
        cfg.ramp = Some(Ramp { target_bpm: 112.0, step_bpm: 5.0, every_bars: 1 });
        let _ = s.start(cfg);
        let beat = |bpm: f64| 48_000.0 * 60.0 / bpm;
        // Bar 1 at 100, bar 2 at 105, bar 3 at 110, then 112 (clamped).
        let frames = (2.0 * (beat(100.0) + beat(105.0) + beat(110.0) + beat(112.0) + beat(112.0))) as usize;
        run(&mut s, frames, 480);
        let k = frames_of(&s, Sound::Kick);
        let d: Vec<f64> = k.windows(2).map(|w| (w[1] - w[0]) as f64).collect();
        for (i, want) in [100.0, 100.0, 105.0, 105.0, 110.0, 110.0, 112.0, 112.0, 112.0].iter().enumerate() {
            assert!((d[i] - beat(*want)).abs() <= 1.0, "beat {i}: {} vs {}", d[i], beat(*want));
        }
        assert_eq!(s.snapshot.bpm, 112.0);
        // Downwards too, and a cleared ramp stays put.
        let mut s = state();
        let mut cfg = config(90.0, 4, 1, vec![step("-", 1.0, 0.0, 0.0, 0.0)]);
        cfg.ramp = Some(Ramp { target_bpm: 80.0, step_bpm: 4.0, every_bars: 2 });
        let _ = s.start(cfg);
        run(&mut s, (8.0 * beat(90.0)) as usize + 10, 512);
        assert_eq!(s.snapshot.bpm, 86.0);
        assert!(s.update(RhythmUpdate { ramp: Some(None), ..Default::default() }).0);
        run(&mut s, (12.0 * beat(86.0)) as usize, 512);
        assert_eq!(s.snapshot.bpm, 86.0);
    }

    #[test]
    fn five_four_counts_five_beats_with_the_accent_on_one() {
        let mut s = state();
        // Take Five comping: 3 + 2.
        let steps = vec![
            step("D", 1.0, 0.0, 0.5, 1.0),
            step("-", 0.0, 0.0, 0.5, 1.0),
            step("U", 0.0, 0.0, 0.5, 1.0),
            step("D", 0.0, 1.0, 0.5, 1.0),
            step("-", 0.0, 0.0, 0.5, 1.0),
        ];
        let _ = s.start(config(170.0, 5, 1, steps));
        let beat = 48_000.0 * 60.0 / 170.0;
        let mut beats = Vec::new();
        for k in 0..11 {
            beats.push((s.snapshot.bar, s.snapshot.beat));
            // Just past the next beat.
            let until = ((k + 1) as f64 * beat) as u64 + 10;
            let n = (until - s.frames) as usize;
            run(&mut s, n, 4096);
        }
        assert_eq!(beats[..6], [(1, 1), (1, 2), (1, 3), (1, 4), (1, 5), (2, 1)]);
        let accents = frames_of(&s, Sound::ClickAccent);
        assert_eq!(accents.len(), 3);
        assert!((accents[1] as f64 - 5.0 * beat).abs() <= 1.0);
        assert_eq!(frames_of(&s, Sound::Snare).len(), 2);
    }

    #[test]
    fn live_update_keeps_the_phase() {
        let mut s = state();
        let _ = s.start(config(120.0, 4, 1, vec![step("-", 0.0, 0.0, 1.0, 0.0); 4]));
        run(&mut s, 24_000 * 5 + 6_000, 1000);
        assert_eq!((s.snapshot.bar, s.snapshot.beat), (2, 2));
        assert!((s.snapshot.step_progress - 0.25).abs() < 1e-3);
        // Double the tempo: same beat, same progress, half the remaining frames.
        assert!(s.update(RhythmUpdate { bpm: Some(240.0), ..Default::default() }).0);
        assert_eq!((s.snapshot.bar, s.snapshot.beat), (2, 2));
        assert!((s.snapshot.step_progress - 0.25).abs() < 1e-3);
        let before = s.trace.len();
        run(&mut s, 9_000 + 1, 100);
        assert_eq!(s.trace.len(), before + 1);
        assert_eq!(s.trace.last().unwrap().0, 24_000 * 5 + 6_000 + 9_000);
        // New steps, subdivision and meter: the bar keeps its place.
        let u = RhythmUpdate {
            steps: Some(vec![step("U", 0.0, 0.0, 0.0, 0.0); 6]),
            subdivision: Some(2),
            beats_per_bar: Some(3),
            ..Default::default()
        };
        // The replaced steps come back to be freed outside the audio lock.
        let (ok, spent) = s.update(u);
        assert!(ok);
        assert_eq!(spent.steps.as_ref().map(Vec::len), Some(4));
        assert_eq!(s.snapshot.bar, 2);
        run(&mut s, 48_000, 700);
        assert!(!frames_of(&s, Sound::StrumU).is_empty());
        // Mutes and volumes apply to the next hits.
        let mut mutes = [None; 5];
        mutes[Channel::Strum as usize] = Some(true);
        assert!(s.update(RhythmUpdate { mutes: Some(mutes), ..Default::default() }).0);
        let n = frames_of(&s, Sound::StrumU).len();
        run(&mut s, 48_000, 700);
        assert_eq!(frames_of(&s, Sound::StrumU).len(), n);
        // Stopped: nothing to update.
        assert!(s.stop().is_some());
        run(&mut s, 1000, 1000);
        assert!(!s.update(RhythmUpdate { bpm: Some(100.0), ..Default::default() }).0);
    }

    #[test]
    fn stop_fades_out_in_ten_ms_and_strums_choke() {
        let mut s = state();
        let _ = s.start(config(60.0, 4, 1, vec![step("D", 0.0, 0.0, 0.0, 0.0), step("U", 0.0, 0.0, 0.0, 0.0)]));
        let x = run(&mut s, 48_000 + 2_000, 512);
        // The down strum is choked by the up strum over 10 ms: one strum voice left after it.
        let ringing = s.voices.iter().filter(|v| v.active() && v.sound.is_some_and(Sound::is_strum)).count();
        assert_eq!(ringing, 1);
        // No step at the choke (smooth crossfade).
        let jump = x[47_990..48_500].windows(2).map(|w| (w[1] - w[0]).abs()).fold(0.0f32, f32::max);
        assert!(jump < 0.2, "jump {jump}");
        assert!(s.stop().is_some());
        assert!(s.stop().is_none());
        assert!(!s.is_playing() && s.is_active());
        let y = run(&mut s, 960, 960);
        // Under a linear 10 ms (480 frame) envelope, then silence.
        for (i, v) in y[..480].iter().enumerate() {
            assert!(v.abs() <= (480 - i) as f32 / 480.0 + 1e-6, "frame {i}: {v}");
        }
        assert!(y[470..480].iter().all(|v| v.abs() < 0.03));
        assert!(y[480..].iter().all(|v| *v == 0.0));
        assert!(!s.is_active());
        assert!(!s.snapshot.playing);
        // Finished voices give their buffers back (only the bank owns them then).
        let bank = s.bank().unwrap().clone();
        s.release_idle_voices();
        assert!(s.voices.iter().all(|v| v.pcm.is_none()));
        assert_eq!(Arc::strong_count(bank.get(Sound::StrumD)), 1);
        // Closed hat chokes the open hat.
        s.preview(Sound::HatOpen, 1.0);
        s.render(100);
        s.preview(Sound::Hat, 1.0);
        assert!(s.voices.iter().any(|v| v.sound == Some(Sound::HatOpen) && v.fade.is_some()));
    }

    #[test]
    fn stop_and_restart_fade_the_voices_and_a_preview_never_restarts() {
        let mut s = state();
        let strums = vec![step("D", 0.0, 0.0, 0.0, 0.0), step("U", 0.0, 0.0, 0.0, 0.0)];
        assert!(s.start(config(60.0, 4, 1, strums.clone())).is_none());
        run(&mut s, 2_000, 512);
        // Stop hands the sequencer back (freed by the caller, not in render).
        assert!(s.stop().is_some());
        assert!(!s.is_playing() && !s.snapshot.playing && s.is_active());
        assert!(s.voices.iter().filter(|v| v.active()).all(|v| v.fade == Some((480, 480))));
        // A preview during the stop fade only adds its voice: the sequencer
        // stays stopped and the fading voices keep fading.
        let hits = s.trace.len();
        s.preview(Sound::Kick, 1.0);
        let y = run(&mut s, 48_000, 512);
        assert!(!s.is_playing() && !s.snapshot.playing);
        assert_eq!(s.trace.len(), hits + 1, "the sequencer fired again");
        assert!(y.iter().all(|v| v.is_finite()));
        assert!(!s.voices.iter().any(|v| v.active() && v.sound.is_some_and(Sound::is_strum)));
        // Restart while playing: the old pattern's voices fade over 10 ms
        // (no hard cut) and the old sequencer comes back to the caller.
        assert!(s.start(config(60.0, 4, 1, strums)).is_none());
        run(&mut s, 2_000, 512);
        let old = s.start(config(120.0, 4, 1, vec![step("-", 1.0, 0.0, 0.0, 0.0)]));
        assert!(old.is_some_and(|q| q.cfg.bpm == 60.0));
        let ringing: Vec<&Voice> = s.voices.iter().filter(|v| v.active()).collect();
        assert!(!ringing.is_empty() && ringing.iter().all(|v| v.fade.is_some()));
        run(&mut s, 481, 481);
        assert!(!s.voices.iter().any(|v| v.active() && v.sound.is_some_and(Sound::is_strum)));
        assert!(s.voices.iter().any(|v| v.active() && v.sound == Some(Sound::Kick)));
        assert!(s.is_playing());
        // A dead stream silences at once and also hands the sequencer back.
        assert!(s.clear().is_some());
        assert!(!s.is_active());
    }

    #[test]
    fn tick_steps_count_through_the_whole_pattern() {
        let mut s = state();
        // 4/4 quarters, a two-bar (8-step) pattern, one count-in bar.
        let mut cfg = config(120.0, 4, 1, vec![step("-", 1.0, 0.0, 0.0, 0.0); 8]);
        cfg.count_in_bars = 1;
        let _ = s.start(cfg);
        let mut seen = Vec::new();
        for _ in 0..(4 + 8 + 2) {
            let p = s.snapshot;
            seen.push((p.counting_in, p.bar, p.beat, p.step));
            run(&mut s, 24_000, 1000);
        }
        // Count-in: bar 0, the step within the bar.
        assert_eq!(seen[..4], [(true, 0, 1, 0), (true, 0, 2, 1), (true, 0, 3, 2), (true, 0, 4, 3)]);
        // Then the step runs 0…7 across both bars and wraps.
        let steps: Vec<i64> = seen[4..].iter().map(|t| t.3).collect();
        assert_eq!(steps, [0, 1, 2, 3, 4, 5, 6, 7, 0, 1]);
        assert_eq!(seen[8], (false, 2, 1, 4));
        assert_eq!(seen[12], (false, 3, 1, 0));
    }

    #[test]
    fn a_retired_bank_lives_while_a_voice_plays_it() {
        let (out, _) = lines_out();
        let (factory, _) = pump_factory(false, None);
        let mut w = Worker::new(out, factory);
        *w.lock() = state();
        let old = w.lock().bank().unwrap().clone();
        let old_strum = old.get(Sound::StrumD).clone();
        {
            let mut s = w.state.lock().unwrap();
            s.preview(Sound::StrumD, 1.0);
            s.preview(Sound::Kick, 1.0);
            s.render(100);
            let new = Arc::new(old.with_chord(&[110.0, 164.81, 220.0]));
            w.retired.extend(s.set_bank(new));
            // The kick is shared with the new bank: only the strum pins the old one.
            assert!(s.uses_bank(&old));
            let _ = s.stop();
        }
        drop(old);
        w.poll();
        assert_eq!(w.retired.len(), 1, "dropped while a voice plays it");
        // The strum is done: the voice lets go and the bank is freed on the
        // rhythm thread, the voice no longer holding the last reference.
        let _ = w.lock().clear();
        w.poll();
        assert!(w.retired.is_empty());
        assert_eq!(Arc::strong_count(&old_strum), 1);
        assert!(w.lock().voices.iter().all(|v| v.pcm.is_none()));
    }

    #[test]
    fn every_kit_synthesizes_distinct_finite_audible_drums() {
        let drums = &SOUNDS[..DRUMS];
        for rate in [8000, 44100, 48000] {
            for kit in DRUM_KITS {
                let b = Bank::build_with_kit(rate, kit, &DEFAULT_CHORD);
                assert_eq!(b.kit, kit);
                for &s in drums {
                    let x = b.get(s);
                    assert!(!x.is_empty() && x.len() <= rate as usize * 2, "{kit:?} {s:?} @ {rate}");
                    assert!(x.iter().all(|v| v.is_finite() && v.abs() <= 1.0), "{kit:?} {s:?} @ {rate}");
                    let peak = x.iter().fold(0.0f32, |a, v| a.max(v.abs()));
                    assert!(peak > 0.2 && peak <= 1.0, "{kit:?} {s:?} @ {rate}: peak {peak}");
                    assert!(x.last().unwrap().abs() < 0.02, "{kit:?} {s:?} ends with a click");
                }
            }
        }
        // Every kit sounds different from every other, pad by pad.
        let banks: Vec<Bank> = DRUM_KITS.iter().map(|k| Bank::build_with_kit(RATE, *k, &DEFAULT_CHORD)).collect();
        let differs = |a: &[f32], b: &[f32]| {
            a.len() != b.len() || a.iter().zip(b).map(|(x, y)| (x - y).abs()).fold(0.0f32, f32::max) > 0.05
        };
        for (i, a) in banks.iter().enumerate() {
            for b in &banks[i + 1..] {
                for &s in drums {
                    assert!(differs(a.get(s), b.get(s)), "{:?} and {:?} share {s:?}", a.kit, b.kit);
                }
            }
            // An open hat rings longer than a closed one in every kit.
            assert!(a.get(Sound::HatOpen).len() > a.get(Sound::Hat).len(), "{:?}", a.kit);
        }
        // The acoustic kit is the classic bank.
        let (acoustic, classic) = (&banks[0], Bank::new(RATE, &DEFAULT_CHORD));
        for s in SOUNDS {
            assert_eq!(acoustic.get(s).as_slice(), classic.get(s).as_slice(), "{s:?}");
        }
        // A kit change re-renders only the drums, a chord change only the strums.
        let jazz = acoustic.with_kit(DrumKit::Jazz);
        assert_eq!((jazz.kit, jazz.chord.as_slice()), (DrumKit::Jazz, &DEFAULT_CHORD[..]));
        for s in SOUNDS {
            assert_eq!(Arc::ptr_eq(acoustic.get(s), jazz.get(s)), s.is_strum(), "{s:?}");
            assert_eq!(jazz.get(s).as_slice(), banks[3].get(s).as_slice(), "{s:?}");
        }
        let moved = jazz.with_chord(&[110.0, 164.81, 220.0]);
        assert_eq!(moved.kit, DrumKit::Jazz);
        for s in SOUNDS {
            assert_eq!(Arc::ptr_eq(jazz.get(s), moved.get(s)), !s.is_strum(), "{s:?}");
        }
        // In every kit the open hat (jazz ride, manjira ring, riq shimmer,
        // kane...) is choked cleanly by the closed one: a 10 ms fade, no jump.
        for bank in banks {
            let kit = bank.kit;
            let mut st = RhythmState { rate: RATE, ..Default::default() };
            st.set_bank(Arc::new(bank));
            st.preview(Sound::HatOpen, 1.0);
            let before = run(&mut st, 100, 100);
            st.preview(Sound::Hat, 1.0);
            assert!(st.voices.iter().any(|v| v.sound == Some(Sound::HatOpen) && v.fade.is_some()), "{kit:?}");
            let y = run(&mut st, 4800, 512);
            assert!(y.iter().all(|v| v.is_finite() && v.abs() <= 1.0), "{kit:?}");
            assert!((y[0] - before[before.len() - 1]).abs() < 0.5, "{kit:?}: the choke jumps");
            assert!(!st.voices.iter().any(|v| v.active() && v.sound == Some(Sound::HatOpen)), "{kit:?}");
        }
    }

    #[test]
    fn a_kit_swap_keeps_the_retired_bank_alive_while_its_drums_ring() {
        let (out, _) = lines_out();
        let (factory, _) = pump_factory(false, None);
        let mut w = Worker::new(out, factory);
        *w.lock() = state();
        let old = w.lock().bank().unwrap().clone();
        let old_hat = old.get(Sound::HatOpen).clone();
        {
            let mut s = w.state.lock().unwrap();
            s.preview(Sound::HatOpen, 1.0);
            s.preview(Sound::StrumD, 1.0);
            s.render(100);
            let new = Arc::new(old.with_kit(DrumKit::Electronic));
            w.retired.extend(s.set_bank(new));
            // The strum is shared with the new bank: only the open hat pins the old one.
            assert!(s.uses_bank(&old));
            // New hits play the new kit while the old hat rings on.
            s.preview(Sound::Kick, 1.0);
            let kick = s.voices.iter().find(|v| v.sound == Some(Sound::Kick)).unwrap();
            assert!(!Arc::ptr_eq(kick.pcm.as_ref().unwrap(), old.get(Sound::Kick)));
        }
        drop(old);
        w.poll();
        assert_eq!(w.retired.len(), 1, "dropped while a voice plays it");
        // Let the hat ring out (260 ms): only then is the old bank freed, on
        // the rhythm thread, with no voice holding the last reference.
        let _ = run(&mut w.lock(), RATE as usize / 2, 512);
        w.poll();
        assert!(w.retired.is_empty());
        assert_eq!(Arc::strong_count(&old_hat), 1);
    }

    #[test]
    fn rhythm_update_switches_the_kit_live_and_preview_uses_it() {
        let (out, _) = lines_out();
        let (factory, opens) = pump_factory(false, None);
        let mut w = Worker::new(out, factory);
        let mut cfg = config(240.0, 4, 2, vec![step("D", 1.0, 1.0, 1.0, 1.0); 8]);
        cfg.kit = Some(DrumKit::Cajon);
        w.start(cfg).unwrap();
        let first = w.lock().bank().unwrap().clone();
        assert_eq!(first.kit, DrumKit::Cajon);
        std::thread::sleep(Duration::from_millis(40));
        let before = w.lock().snapshot;
        // Switch kits while playing: same position, new drums, strums shared.
        let u = RhythmUpdate { kit: Some(DrumKit::Jazz), ..Default::default() };
        assert_eq!(w.update(u).unwrap(), json!({"updated": true}));
        let (bank, after, playing) = {
            let s = w.lock();
            (s.bank().unwrap().clone(), s.snapshot, s.is_playing())
        };
        assert!(playing && after.serial >= before.serial);
        assert_eq!((bank.kit, bank.chord.as_slice()), (DrumKit::Jazz, &DEFAULT_CHORD[..]));
        assert!(Arc::ptr_eq(first.get(Sound::StrumD), bank.get(Sound::StrumD)));
        assert!(!Arc::ptr_eq(first.get(Sound::Kick), bank.get(Sound::Kick)));
        // The old bank is retired (freed later by the poll), never dropped
        // under the audio lock; the sequencer remembers the kit.
        assert!(w.retired.iter().any(|b| Arc::ptr_eq(b, &first)));
        assert_eq!(w.lock().seq.as_ref().unwrap().cfg.kit, Some(DrumKit::Jazz));
        // The same kit again: nothing re-rendered.
        let u = RhythmUpdate { kit: Some(DrumKit::Jazz), ..Default::default() };
        assert_eq!(w.update(u).unwrap(), json!({"updated": true}));
        assert!(Arc::ptr_eq(w.lock().bank().unwrap(), &bank));
        // Kit and chord together: one fresh bank.
        let u = RhythmUpdate { kit: Some(DrumKit::Latin), chord_freqs: Some(vec![110.0, 220.0]), ..Default::default() };
        assert_eq!(w.update(u).unwrap(), json!({"updated": true}));
        let b = w.lock().bank().unwrap().clone();
        assert_eq!((b.kit, b.chord.as_slice()), (DrumKit::Latin, &[110.0, 220.0][..]));
        drop(first);
        // The poll frees retired banks once the voices let go (a stop fades
        // them out in 10 ms).
        let _ = w.lock().stop();
        std::thread::sleep(Duration::from_millis(100));
        w.poll();
        assert!(w.retired.is_empty(), "{} retired banks left", w.retired.len());
        // A preview switches the kit immediately (even when stopped), keeping the chord.
        let p = PreviewHit { sound: Sound::Snare, velocity: 1.0, chord_freqs: None, kit: Some(DrumKit::Woodblock) };
        assert_eq!(w.preview(p).unwrap(), json!({"played": true}));
        let b = w.lock().bank().unwrap().clone();
        assert_eq!((b.kit, b.chord.as_slice()), (DrumKit::Woodblock, &[110.0, 220.0][..]));
        let snare = w.lock().voices.iter().find(|v| v.sound == Some(Sound::Snare)).and_then(|v| v.pcm.clone());
        assert!(snare.is_some_and(|p| Arc::ptr_eq(&p, b.get(Sound::Snare))));
        // A preview without a kit keeps it.
        let p = PreviewHit { sound: Sound::Kick, velocity: 1.0, chord_freqs: None, kit: None };
        w.preview(p).unwrap();
        assert!(Arc::ptr_eq(w.lock().bank().unwrap(), &b));
        // Stopped: a kit update is not applied (like a chord) and never reopens.
        let u = RhythmUpdate { kit: Some(DrumKit::Electronic), ..Default::default() };
        assert_eq!(w.update(u).unwrap(), json!({"updated": false}));
        assert_eq!(w.lock().bank().unwrap().kit, DrumKit::Woodblock);
        assert_eq!(opens.lock().unwrap().0, 1);
        w.device.close();
    }

    #[test]
    fn an_update_reports_a_dead_stream_and_does_not_reopen() {
        let (out, lines) = lines_out();
        let (factory, opens) = pump_factory(false, None);
        let mut w = Worker::new(out, factory);
        w.start(config(120.0, 4, 1, vec![step("D", 1.0, 0.0, 0.0, 0.0)])).unwrap();
        w.lock().stream_error = Some("device unplugged".into());
        let u = RhythmUpdate { chord_freqs: Some(vec![110.0, 220.0]), ..Default::default() };
        assert_eq!(w.update(u).unwrap(), json!({"updated": false}));
        let ev: Vec<Value> =
            lines.lock().unwrap().iter().filter(|v| v["event"] == json!("rhythm_stopped")).cloned().collect();
        assert_eq!(ev, vec![json!({"event": "rhythm_stopped", "reason": "audio_error"})]);
        assert!(!w.device.is_open());
        assert_eq!(*opens.lock().unwrap(), (1, 1), "reopened for an update");
        assert!(!w.lock().is_playing());
    }

    #[test]
    fn degenerate_input_is_silent() {
        assert_eq!(soft_limit(f32::NAN), 0.0);
        assert_eq!(soft_limit(f32::INFINITY), 0.0);
        let mut q = Seq::new(config(120.0, 4, 1, vec![]), RATE);
        q.pos = 3;
        assert_eq!(q.hits().1, 0);
        let mut s = state();
        let _ = s.start(config(120.0, 4, 1, vec![]));
        assert!(run(&mut s, 48_000, 1000).iter().all(|v| *v == 0.0));
        assert_eq!(s.snapshot.step, 0);
    }

    #[test]
    fn the_pool_is_bounded_and_the_output_limited() {
        let mut s = state();
        for _ in 0..100 {
            s.preview(Sound::Kick, 1.0);
            s.preview(Sound::Snare, 1.0);
            s.render(7);
        }
        assert!(s.voices.iter().filter(|v| v.active()).count() <= MAX_VOICES);
        let x = run(&mut s, 20_000, 4096);
        assert!(x.iter().all(|v| v.is_finite() && v.abs() <= 1.0));
        assert!(x.iter().any(|v| v.abs() > 0.8), "limiter knee never reached");
        // Huge callback buffers are rendered in blocks.
        let st = Mutex::new(state());
        let _ = st.lock().unwrap().start(config(120.0, 4, 1, vec![step("-", 1.0, 0.0, 0.0, 0.0)]));
        let mut data = vec![0.0f32; 3 * BLOCK * 2 + 6];
        fill(&st, &mut data, 2);
        assert!(data.iter().any(|v| *v != 0.0));
        assert_eq!(st.lock().unwrap().frames, (3 * BLOCK + 3) as u64);
        // 5.1: front only.
        let mut data = vec![0.7f32; 600 * 6];
        fill(&st, &mut data, 6);
        assert!(data.chunks(6).all(|f| f[2..].iter().all(|v| *v == 0.0)));
        assert_eq!(soft_limit(0.5), 0.5);
        assert!(soft_limit(10.0) <= 1.0 && soft_limit(-10.0) >= -1.0);
        assert!(soft_limit(0.9) < 0.9 && soft_limit(0.9) > 0.85);
    }

    fn params(v: Value) -> Map<String, Value> {
        let Value::Object(m) = v else { panic!() };
        m
    }

    #[test]
    fn requests_are_validated() {
        let ok = json!({"bpm": 120, "beats_per_bar": 5, "subdivision": 2,
            "steps": [{"strum": "D", "kick": 1, "snare": 0, "hat": true, "click": 0.5, "accent": true}],
            "mutes": {"kick": true}, "volumes": {"hat": 0.5, "master": 0.7},
            "chord_freqs": [110, 220], "ramp": {"target_bpm": 140, "step_bpm": 5, "every_bars": 4}});
        let c = RhythmConfig::from_params(&params(ok.clone())).unwrap();
        assert_eq!((c.beats_per_bar, c.beat_unit, c.subdivision, c.count_in_bars), (5, 4, 2, 0));
        assert_eq!(c.steps[0], Step { strum: Strum::Down, kick: 1.0, snare: 0.0, hat: 1.0, hat_open: 0.0, click: 0.5, accent: true });
        assert!(c.mix.mutes[Channel::Kick as usize]);
        assert_eq!((c.mix.volumes[Channel::Hat as usize], c.mix.master), (0.5, 0.7));
        assert_eq!(c.ramp, Some(Ramp { target_bpm: 140.0, step_bpm: 5.0, every_bars: 4 }));
        let bad_cases = [
            ("bpm", json!(29.9)),
            ("bpm", json!(240.5)),
            ("bpm", json!("fast")),
            ("beats_per_bar", json!(1)),
            ("beats_per_bar", json!(13)),
            ("beats_per_bar", json!(4.5)),
            ("beat_unit", json!(2)),
            ("beat_unit", json!(6)),
            ("subdivision", json!(0)),
            ("subdivision", json!(5)),
            ("swing", json!(0.6)),
            ("count_in_bars", json!(3)),
            ("steps", json!([])),
            ("steps", json!(vec![json!({}); 193])),
            ("steps", json!([{"strum": "Q"}])),
            ("steps", json!([{"kick": 1.5}])),
            ("steps", json!([5])),
            ("mutes", json!({"tuba": true})),
            ("mutes", json!({"kick": 1})),
            ("volumes", json!({"kick": 2})),
            ("volumes", json!({"cowbell": 0.5})),
            ("chord_freqs", json!([])),
            ("chord_freqs", json!([10])),
            ("chord_freqs", json!([100, 100, 100, 100, 100, 100, 100])),
            ("ramp", json!({"target_bpm": 300, "step_bpm": 1, "every_bars": 1})),
            ("ramp", json!({"target_bpm": 100, "step_bpm": 0, "every_bars": 1})),
            ("ramp", json!({"target_bpm": 100, "step_bpm": 1, "every_bars": 0})),
            ("ramp", json!(5)),
        ];
        for (k, v) in bad_cases {
            let mut p = params(ok.clone());
            p.insert(k.into(), v.clone());
            let e = RhythmConfig::from_params(&p).unwrap_err();
            assert_eq!(e.code, ErrorCode::BadRequest, "{k}={v}");
        }
        for k in ["bpm", "beats_per_bar", "subdivision", "steps"] {
            let mut p = params(ok.clone());
            p.remove(k);
            assert!(RhythmConfig::from_params(&p).unwrap_err().message.contains(k), "{k}");
        }
        // Updates: any subset; ramp null clears, a missing ramp keeps.
        let u = RhythmUpdate::from_params(&params(json!({"ramp": null}))).unwrap();
        assert_eq!(u.ramp, Some(None));
        assert_eq!(RhythmUpdate::from_params(&params(json!({}))).unwrap(), RhythmUpdate::default());
        // Preview hits.
        let p = PreviewHit::from_params(&params(json!({"kind": "strum_u", "chord_freqs": [196]}))).unwrap();
        assert_eq!((p.sound, p.velocity, p.chord_freqs, p.kit), (Sound::StrumU, 1.0, Some(vec![196.0]), None));
        let p = PreviewHit::from_params(&params(json!({"kind": "snare", "kit": "Jazz"}))).unwrap();
        assert_eq!(p.kit, Some(DrumKit::Jazz));
        let p = PreviewHit::from_params(&params(json!({"kind": "kick", "kit": "Taiko"}))).unwrap();
        assert_eq!(p.kit, Some(DrumKit::Taiko));
        assert!(PreviewHit::from_params(&params(json!({"kind": "snare", "kit": "theremin"}))).is_err());
        // Kits: every name round-trips, empty is the default, unknown / non-string fail.
        for k in DRUM_KITS {
            assert_eq!(DrumKit::parse(k.as_str()), Ok(k));
        }
        assert_eq!(DrumKit::parse(""), Ok(DrumKit::Acoustic));
        assert_eq!(DrumKit::default(), DrumKit::Acoustic);
        assert_eq!(DRUM_KITS.len(), 10);
        let world = [("tabla", DrumKit::Tabla), ("DJEMBE", DrumKit::Djembe), (" darbuka ", DrumKit::Darbuka), ("Taiko", DrumKit::Taiko)];
        for (name, kit) in world {
            assert_eq!(DrumKit::parse(name), Ok(kit), "{name}");
        }
        let e = DrumKit::parse("theremin").unwrap_err();
        assert!(e.contains("theremin") && e.contains("electronic") && e.contains("taiko"), "{e}");
        for v in [json!("kazoo"), json!(3), json!(["jazz"])] {
            let mut p = params(ok.clone());
            p.insert("kit".into(), v.clone());
            let e = RhythmConfig::from_params(&p).unwrap_err();
            assert_eq!(e.code, ErrorCode::BadRequest, "kit={v}");
            assert!(e.message.contains("kit"), "{}", e.message);
            assert!(RhythmUpdate::from_params(&p).is_err());
        }
        let mut p = params(ok.clone());
        p.insert("kit".into(), json!("latin"));
        assert_eq!(RhythmConfig::from_params(&p).unwrap().kit, Some(DrumKit::Latin));
        assert_eq!(RhythmConfig::from_params(&params(ok.clone())).unwrap().kit, None);
        let u = RhythmUpdate::from_params(&params(json!({"kit": "electronic"}))).unwrap();
        assert_eq!(u.kit, Some(DrumKit::Electronic));
        assert!(PreviewHit::from_params(&params(json!({"kind": "gong"}))).is_err());
        assert!(PreviewHit::from_params(&params(json!({"kind": "kick", "velocity": 2}))).is_err());
        for s in SOUNDS {
            assert_eq!(Sound::parse(s.as_str()), Some(s));
        }
    }

    // ------------------------------------------------------------ devices

    /// Opens at 48 kHz (or fails) and renders in real time on its own thread
    /// in 240-frame blocks (5 ms), like an audio callback; `fail_after`
    /// reports a stream error after that many blocks.
    pub struct PumpDevice {
        fail: bool,
        fail_after: Option<usize>,
        pump: Option<(Arc<std::sync::atomic::AtomicBool>, std::thread::JoinHandle<()>)>,
        pub opens: Arc<Mutex<(usize, usize)>>,
    }

    pub fn pump_factory(fail: bool, fail_after: Option<usize>) -> (RhythmDeviceFactory, Arc<Mutex<(usize, usize)>>) {
        let opens = Arc::new(Mutex::new((0, 0)));
        let o2 = opens.clone();
        let f: RhythmDeviceFactory = Arc::new(move || {
            Box::new(PumpDevice { fail, fail_after, pump: None, opens: o2.clone() }) as Box<dyn RhythmDevice>
        });
        (f, opens)
    }

    impl RhythmDevice for PumpDevice {
        fn open(&mut self, state: Arc<Mutex<RhythmState>>) -> EResult<u32> {
            self.opens.lock().unwrap().0 += 1;
            if self.fail {
                return err(ErrorCode::NoAudioDevice, "no audio output device");
            }
            let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let (stop2, fail_after) = (stop.clone(), self.fail_after);
            let t = std::thread::spawn(move || {
                let mut n = 0usize;
                while !stop2.load(std::sync::atomic::Ordering::SeqCst) {
                    {
                        let mut s = state.lock().unwrap();
                        if s.rate > 0 {
                            s.render(240);
                        }
                        n += 1;
                        if fail_after == Some(n) {
                            s.stream_error = Some("device unplugged".into());
                        }
                    }
                    std::thread::sleep(Duration::from_millis(5));
                }
            });
            self.pump = Some((stop, t));
            Ok(RATE)
        }
        fn is_open(&self) -> bool {
            self.pump.is_some()
        }
        fn close(&mut self) {
            if let Some((stop, t)) = self.pump.take() {
                stop.store(true, std::sync::atomic::Ordering::SeqCst);
                let _ = t.join();
                self.opens.lock().unwrap().1 += 1;
            }
        }
    }

    pub fn lines_out() -> (Out, Arc<Mutex<Vec<Value>>>) {
        let lines = Arc::new(Mutex::new(Vec::<Value>::new()));
        let l2 = lines.clone();
        (Out::new(move |s| l2.lock().unwrap().push(serde_json::from_str(&s).unwrap())), lines)
    }

    fn wait(what: &str, f: impl Fn() -> bool) {
        let t0 = Instant::now();
        while !f() {
            assert!(t0.elapsed() < Duration::from_secs(10), "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    fn reply(lines: &Mutex<Vec<Value>>, id: i64) -> Value {
        wait(&format!("reply {id}"), || lines.lock().unwrap().iter().any(|v| v["id"] == json!(id)));
        lines.lock().unwrap().iter().find(|v| v["id"] == json!(id)).unwrap().clone()
    }

    fn ticks(lines: &Mutex<Vec<Value>>) -> Vec<Value> {
        lines.lock().unwrap().iter().filter(|v| v["event"] == json!("rhythm_tick")).cloned().collect()
    }

    #[test]
    fn thread_starts_ticks_updates_and_stops() {
        let (out, lines) = lines_out();
        let (factory, opens) = pump_factory(false, None);
        let h = spawn(out, factory);
        let mut cfg = config(240.0, 4, 4, vec![step("D", 1.0, 0.0, 1.0, 1.0); 16]);
        cfg.count_in_bars = 1;
        h.send(RhythmMsg::Start(json!(1), cfg));
        assert_eq!(reply(&lines, 1), json!({"id": 1, "ok": true, "bpm": 240.0, "total_steps": 16}));
        // Count-in ticks first, then bar 1 (a bar lasts 1 s at 240 BPM).
        wait("bar 1", || ticks(&lines).iter().any(|t| t["counting_in"] == json!(false) && t["bar"] == json!(1)));
        let t = ticks(&lines);
        assert_eq!(t[0]["counting_in"], json!(true));
        let t0 = &t[0];
        for k in ["playing", "counting_in", "bar", "beat", "step", "step_progress", "bpm"] {
            assert!(!t0[k].is_null(), "{k} missing in {t0}");
        }
        assert_eq!(t0["bpm"], json!(240.0));
        // Every step (62.5 ms) is reported: the steps of bar 1 come in order.
        wait("bar 1 beat 3", || ticks(&lines).iter().any(|t| t["counting_in"] == json!(false) && t["beat"] == json!(3)));
        let steps: Vec<i64> = ticks(&lines)
            .iter()
            .filter(|t| t["counting_in"] == json!(false) && t["bar"] == json!(1))
            .map(|t| t["step"].as_i64().unwrap())
            .collect();
        let mut distinct = steps.clone();
        distinct.dedup();
        assert!(distinct.windows(2).all(|w| w[1] == w[0] + 1), "{steps:?}");
        h.send(RhythmMsg::Update(json!(2), RhythmUpdate { bpm: Some(200.0), ..Default::default() }));
        assert_eq!(reply(&lines, 2)["updated"], json!(true));
        wait("200 BPM tick", || ticks(&lines).last().is_some_and(|t| t["bpm"] == json!(200.0)));
        h.send(RhythmMsg::Stop(Some(json!(3))));
        assert_eq!(reply(&lines, 3)["stopped"], json!(true));
        wait("final tick", || ticks(&lines).last().is_some_and(|t| t["playing"] == json!(false)));
        let n = ticks(&lines).len();
        std::thread::sleep(Duration::from_millis(60));
        assert_eq!(ticks(&lines).len(), n, "ticks after the stop");
        h.send(RhythmMsg::Stop(Some(json!(4))));
        assert_eq!(reply(&lines, 4)["stopped"], json!(false));
        h.send(RhythmMsg::Update(json!(5), RhythmUpdate { bpm: Some(100.0), ..Default::default() }));
        assert_eq!(reply(&lines, 5)["updated"], json!(false));
        // A preview hit works while stopped (and with a new chord).
        let p = PreviewHit { sound: Sound::StrumD, velocity: 0.8, chord_freqs: Some(vec![98.0, 146.8, 196.0]), kit: None };
        h.send(RhythmMsg::Preview(json!(6), p));
        assert_eq!(reply(&lines, 6), json!({"id": 6, "ok": true, "played": true}));
        h.shutdown();
        h.shutdown();
        assert!(h.is_shut_down());
        // Opened once, closed at shutdown.
        assert_eq!(*opens.lock().unwrap(), (1, 1));
        assert!(lines.lock().unwrap().iter().all(|v| v["event"] != json!("rhythm_stopped")));
    }

    #[test]
    fn thread_reports_audio_errors_and_missing_devices() {
        let (out, lines) = lines_out();
        let (factory, _) = pump_factory(false, Some(20));
        let h = spawn(out, factory);
        h.send(RhythmMsg::Start(json!(1), config(120.0, 4, 1, vec![step("-", 1.0, 0.0, 0.0, 0.0)])));
        assert_eq!(reply(&lines, 1)["ok"], json!(true));
        wait("rhythm_stopped", || lines.lock().unwrap().iter().any(|v| v["event"] == json!("rhythm_stopped")));
        let ev: Vec<Value> =
            lines.lock().unwrap().iter().filter(|v| v["event"] == json!("rhythm_stopped")).cloned().collect();
        assert_eq!(ev, vec![json!({"event": "rhythm_stopped", "reason": "audio_error"})]);
        h.send(RhythmMsg::Stop(Some(json!(2))));
        assert_eq!(reply(&lines, 2)["stopped"], json!(false));
        h.shutdown();

        let (out, lines) = lines_out();
        let (factory, _) = pump_factory(true, None);
        let h = spawn(out, factory);
        h.send(RhythmMsg::Start(json!(1), config(120.0, 4, 1, vec![step("-", 1.0, 0.0, 0.0, 0.0)])));
        assert_eq!(reply(&lines, 1)["error"]["code"], json!("no_audio_device"));
        h.send(RhythmMsg::Preview(json!(2), PreviewHit { sound: Sound::Kick, velocity: 1.0, chord_freqs: None, kit: None }));
        assert_eq!(reply(&lines, 2)["error"]["code"], json!("no_audio_device"));
        h.shutdown();
    }
}
