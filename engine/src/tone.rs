//! Reference tones for the tuner: a synthesized guitar, violin or bass note
//! played on the default output device, independent of the loaded track.
//!
//! - [`synthesize`]: pure synthesis (Karplus–Strong plucked strings for
//!   guitar and bass, an additive bowed string for violin);
//! - [`ToneState`]: the voices the audio callback mixes (a replaced or
//!   stopped tone fades out in 10 ms: no click, no lasting overlap);
//! - [`spawn`]: the tone thread that owns the output ([`ToneDevice`]: cpal
//!   for real, a silent one in tests), answers `play_tone` / `stop_tone` and
//!   closes the device again when nothing has played for a second.

use crate::protocol::{EResult, EngineError, ErrorCode, Out, err};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, SampleFormat, SizedSample};
use serde_json::{Value, json};
use std::f64::consts::PI;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub const MIN_HZ: f64 = 25.0;
pub const MAX_HZ: f64 = 2000.0;
pub const DEFAULT_DURATION: f64 = 2.2;
pub const MIN_DURATION: f64 = 0.2;
pub const MAX_DURATION: f64 = 5.0;
/// Peak level of a reference tone (−6 dBFS).
pub const TONE_PEAK: f32 = 0.5;
/// Fade-out of a replaced or stopped tone.
const SWAP_FADE_S: f64 = 0.010;
/// End fade of the guitar and bass tones.
const END_FADE_S: f64 = 0.030;
/// The output closes after this long without sound.
const IDLE_CLOSE: Duration = Duration::from_secs(1);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Instrument {
    Guitar,
    Violin,
    Bass,
}

impl Instrument {
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "guitar" => Some(Instrument::Guitar),
            "violin" => Some(Instrument::Violin),
            "bass" => Some(Instrument::Bass),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Instrument::Guitar => "guitar",
            Instrument::Violin => "violin",
            Instrument::Bass => "bass",
        }
    }
}

// ---------------------------------------------------------------- synthesis

/// Deterministic noise in −1…1.
fn lcg(seed: &mut u32) -> f64 {
    *seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
    (*seed >> 8) as f64 / (1u32 << 24) as f64 * 2.0 - 1.0
}

/// Karplus–Strong plucked string, tuned exactly by a first-order allpass
/// fractional delay. `brightness` (0…1) shapes the pluck (1 = raw noise
/// mixed in, 0 = a smooth triangle pluck), `t60` is the decay time in
/// seconds, `mellow` uses a stronger (3-tap) loop low-pass for bass.
/// Not normalized; the peak is near `0.5`.
pub fn karplus_strong(hz: f64, secs: f64, rate: u32, brightness: f64, t60: f64, mellow: bool, seed: u32) -> Vec<f32> {
    let rate_f = rate as f64;
    let len = (secs * rate_f).round().max(0.0) as usize;
    let hz = hz.clamp(1.0, rate_f / 8.0);
    // Loop delay = N (delay line) + loop filter delay + allpass delay Δ.
    let period = rate_f / hz;
    let filter_delay = if mellow { 1.0 } else { 0.5 };
    let n = ((period - filter_delay - 0.1).floor() as usize).max(2);
    let frac = period - filter_delay - n as f64;
    let c = (1.0 - frac) / (1.0 + frac);
    // Per-period gain for a −60 dB decay in t60 seconds.
    let g = 0.001f64.powf(1.0 / (hz * t60.max(0.05)));
    // Excitation: a triangle pluck at 1/5 of the string (a strong
    // fundamental, harmonics falling with 1/k²) plus noise low-passed
    // relative to the note (~12–24 harmonics), so the high partials, which
    // ring long on low strings, stay weak.
    let brightness = brightness.clamp(0.0, 1.0);
    let cutoff = (hz * 12.0 * (1.0 + brightness)).min(0.25 * rate_f);
    let a = 1.0 - (-2.0 * PI * cutoff / rate_f).exp();
    let mut seed = seed | 1;
    let (mut lp1, mut lp2) = (0.0, 0.0);
    let mut line: Vec<f64> = (0..n)
        .map(|i| {
            let x = i as f64 / n as f64;
            let tri = if x < 0.2 { x / 0.2 } else { (1.0 - x) / 0.8 };
            lp1 += a * (lcg(&mut seed) - lp1);
            lp2 += a * (lp1 - lp2);
            tri + brightness * lp2
        })
        .collect();
    let mean = line.iter().sum::<f64>() / n as f64;
    let peak = line.iter().map(|v| (v - mean).abs()).fold(1e-9, f64::max);
    for v in &mut line {
        *v = (*v - mean) / peak * 0.5;
    }
    let (mut y1, mut y2) = (0.0, 0.0);
    let (mut ap_in1, mut ap_out1) = (0.0, 0.0);
    let mut idx = 0;
    let mut out = Vec::with_capacity(len);
    for _ in 0..len {
        let y = line[idx];
        out.push(y as f32);
        let filtered = if mellow { 0.25 * y + 0.5 * y1 + 0.25 * y2 } else { 0.5 * (y + y1) };
        y2 = y1;
        y1 = y;
        let ap = c * filtered + ap_in1 - c * ap_out1;
        ap_in1 = filtered;
        ap_out1 = ap;
        line[idx] = g * ap;
        idx = (idx + 1) % n;
    }
    out
}

/// Raised-cosine ramp 0→1 over `n` samples.
fn ramp(i: usize, n: usize) -> f64 {
    if n == 0 || i >= n { 1.0 } else { 0.5 - 0.5 * (PI * i as f64 / n as f64).cos() }
}

/// Fade in over `attack` and out over `release` samples (raised cosine).
fn envelope(x: &mut [f32], attack: usize, release: usize) {
    let len = x.len();
    let release = release.min(len / 2);
    let attack = attack.min(len / 2);
    for (i, v) in x.iter_mut().enumerate() {
        let g = ramp(i, attack) * ramp(len - 1 - i, release);
        *v = (*v as f64 * g) as f32;
    }
}

fn normalize(x: &mut [f32], peak: f32) {
    let m = x.iter().fold(0.0f32, |a, v| a.max(v.abs()));
    if m > 1e-9 {
        let k = peak / m;
        x.iter_mut().for_each(|v| *v *= k);
    }
}

/// Violin: 8 bowed-string harmonics (sawtooth-like weights with a gentle
/// body shaping), 120 ms bow swell, ±4 cent vibrato at 5.5 Hz fading in
/// after 250 ms, 120 ms release.
fn violin(hz: f64, secs: f64, rate: u32) -> Vec<f32> {
    const WEIGHTS: [f64; 8] = [1.0, 0.55, 0.42, 0.28, 0.22, 0.16, 0.12, 0.09];
    let rate_f = rate as f64;
    let len = (secs * rate_f).round() as usize;
    let nyquist = 0.45 * rate_f;
    let mut phase = 0.0f64;
    let vib_start = 0.25;
    let vib_ramp = 0.3;
    let mut out = Vec::with_capacity(len);
    for i in 0..len {
        let t = i as f64 / rate_f;
        let depth = if t <= vib_start { 0.0 } else { ((t - vib_start) / vib_ramp).min(1.0) * 4.0 };
        let cents = depth * (2.0 * PI * 5.5 * (t - vib_start)).sin();
        let f = hz * 2f64.powf(cents / 1200.0);
        let mut s = 0.0;
        for (k, w) in WEIGHTS.iter().enumerate() {
            let h = (k + 1) as f64;
            if h * hz < nyquist {
                s += w * (2.0 * PI * h * phase).sin();
            }
        }
        out.push(s as f32);
        phase = (phase + f / rate_f).fract();
    }
    envelope(&mut out, (0.120 * rate_f) as usize, (0.120 * rate_f) as usize);
    out
}

/// Bass: a mellow plucked string with its fundamental and 2nd harmonic reinforced.
fn bass(hz: f64, secs: f64, rate: u32) -> Vec<f32> {
    let rate_f = rate as f64;
    let nyquist = 0.45 * rate_f;
    let mut x = karplus_strong(hz, secs, rate, 0.3, 5.0, true, 0x0bad_5eed);
    normalize(&mut x, 1.0);
    // Reinforcing partials only below Nyquist (like `violin`): no aliasing on low-rate devices.
    let w1 = if hz < nyquist { 0.6 } else { 0.0 };
    let w2 = if 2.0 * hz < nyquist { 0.2 } else { 0.0 };
    for (i, v) in x.iter_mut().enumerate() {
        let t = i as f64 / rate_f;
        let env = (-t / 2.2).exp();
        let body = w1 * (2.0 * PI * hz * t).sin() + w2 * (2.0 * PI * 2.0 * hz * t).sin();
        *v += (env * body) as f32;
    }
    envelope(&mut x, (0.008 * rate_f) as usize, (END_FADE_S * rate_f) as usize);
    x
}

fn guitar(hz: f64, secs: f64, rate: u32) -> Vec<f32> {
    let rate_f = rate as f64;
    let mut x = karplus_strong(hz, secs, rate, 0.6, 3.5, false, 0x5eed_1234);
    envelope(&mut x, (0.005 * rate_f) as usize, (END_FADE_S * rate_f) as usize);
    x
}

/// One reference note, mono at `rate`, peak [`TONE_PEAK`], exactly
/// `round(secs · rate)` samples long.
pub fn synthesize(instrument: Instrument, hz: f64, secs: f64, rate: u32) -> Vec<f32> {
    let mut x = match instrument {
        Instrument::Guitar => guitar(hz, secs, rate),
        Instrument::Violin => violin(hz, secs, rate),
        Instrument::Bass => bass(hz, secs, rate),
    };
    normalize(&mut x, TONE_PEAK);
    x
}

// ---------------------------------------------------------------- mixing

struct Voice {
    pcm: Arc<Vec<f32>>,
    pos: usize,
    /// Fading out: (frames left, fade length).
    fade: Option<(usize, usize)>,
}

impl Voice {
    fn done(&self) -> bool {
        self.pos >= self.pcm.len() || self.fade.is_some_and(|(left, _)| left == 0)
    }
}

/// The voices the audio callback mixes.
#[derive(Default)]
pub struct ToneState {
    /// Output rate (set when the device opens).
    pub rate: u32,
    voice: Option<Voice>,
    fading: Vec<Voice>,
    pub stream_error: Option<String>,
    scratch: Vec<f32>,
}

impl ToneState {
    fn fade_frames(&self) -> usize {
        ((self.rate.max(1) as f64 * SWAP_FADE_S) as usize).max(1)
    }

    fn fade_out(&mut self, mut v: Voice) {
        if v.done() {
            return;
        }
        let n = self.fade_frames();
        v.fade = Some((n, n));
        self.fading.push(v);
        // Bounded even under a flood of play_tone calls.
        if self.fading.len() > 4 {
            self.fading.remove(0);
        }
    }

    /// Start a tone; the one playing fades out over 10 ms.
    pub fn start(&mut self, pcm: Arc<Vec<f32>>) {
        if let Some(v) = self.voice.take() {
            self.fade_out(v);
        }
        self.voice = Some(Voice { pcm, pos: 0, fade: None });
    }

    /// Stop the tone (10 ms fade); `true` if one was playing.
    pub fn stop(&mut self) -> bool {
        match self.voice.take() {
            Some(v) if !v.done() => {
                self.fade_out(v);
                true
            }
            _ => false,
        }
    }

    pub fn is_playing(&self) -> bool {
        self.voice.as_ref().is_some_and(|v| !v.done())
    }

    /// Anything still audible (a tone or a fade).
    pub fn is_active(&self) -> bool {
        self.is_playing() || !self.fading.is_empty()
    }

    /// Mix `frames` mono frames into `scratch`.
    fn render(&mut self, frames: usize) {
        self.scratch.clear();
        self.scratch.resize(frames, 0.0);
        let mix = |v: &mut Voice, out: &mut [f32]| {
            for o in out.iter_mut() {
                if v.done() {
                    break;
                }
                let g = match &mut v.fade {
                    Some((left, total)) => {
                        let g = *left as f32 / *total as f32;
                        *left -= 1;
                        g
                    }
                    None => 1.0,
                };
                *o += v.pcm[v.pos] * g;
                v.pos += 1;
            }
        };
        let mut scratch = std::mem::take(&mut self.scratch);
        if let Some(v) = self.voice.as_mut() {
            mix(v, &mut scratch);
            if v.done() {
                self.voice = None;
            }
        }
        for v in &mut self.fading {
            mix(v, &mut scratch);
        }
        self.fading.retain(|v| !v.done());
        for s in &mut scratch {
            *s = s.clamp(-1.0, 1.0);
        }
        self.scratch = scratch;
    }
}

// ---------------------------------------------------------------- output

/// Where tones are played. Created and used on the tone thread only.
pub trait ToneDevice {
    /// Open the output pulling audio from `state`; returns its sample rate.
    fn open(&mut self, state: Arc<Mutex<ToneState>>) -> EResult<u32>;
    fn is_open(&self) -> bool;
    fn close(&mut self);
}

pub type ToneDeviceFactory = Arc<dyn Fn() -> Box<dyn ToneDevice> + Send + Sync>;

pub fn cpal_device_factory() -> ToneDeviceFactory {
    Arc::new(|| Box::new(CpalToneDevice { stream: None }) as Box<dyn ToneDevice>)
}

/// The default output device through cpal (like the song player).
pub struct CpalToneDevice {
    stream: Option<cpal::Stream>,
}

fn fill<T: SizedSample + FromSample<f32>>(state: &Mutex<ToneState>, data: &mut [T], dev_ch: usize) {
    let dev_ch = dev_ch.max(1);
    let frames = data.len() / dev_ch;
    let mut st = state.lock().unwrap_or_else(|p| p.into_inner());
    st.render(frames);
    let silence = T::from_sample(0.0f32);
    for (f, out) in data.chunks_exact_mut(dev_ch).enumerate() {
        let v = T::from_sample(st.scratch[f]);
        // Front left/right only (like the song player): no tone on LFE or rear channels.
        let (front, rest) = out.split_at_mut(dev_ch.min(2));
        front.iter_mut().for_each(|o| *o = v);
        rest.iter_mut().for_each(|o| *o = silence);
    }
}

fn build_stream<T: SizedSample + FromSample<f32>>(
    device: &cpal::Device,
    config: cpal::StreamConfig,
    state: Arc<Mutex<ToneState>>,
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

impl ToneDevice for CpalToneDevice {
    fn open(&mut self, state: Arc<Mutex<ToneState>>) -> EResult<u32> {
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
            .map_err(|e| EngineError::new(ErrorCode::NoAudioDevice, format!("cannot start the tone: {e}")))?;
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

/// A validated `play_tone` request.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ToneRequest {
    pub hz: f64,
    pub instrument: Instrument,
    pub duration: f64,
}

pub enum ToneMsg {
    Play(Value, ToneRequest),
    /// Stop; answers `{"stopped": bool}` when an id is given.
    Stop(Option<Value>),
    Shutdown,
}

pub struct ToneHandle {
    tx: Sender<ToneMsg>,
    thread: Mutex<Option<std::thread::JoinHandle<()>>>,
}

impl ToneHandle {
    pub fn send(&self, msg: ToneMsg) {
        let _ = self.tx.send(msg);
    }

    /// Stop the tone thread and close the device (idempotent).
    pub fn shutdown(&self) {
        let _ = self.tx.send(ToneMsg::Shutdown);
        if let Some(t) = self.thread.lock().unwrap_or_else(|p| p.into_inner()).take() {
            let _ = t.join();
        }
    }
}

pub fn spawn(out: Out, factory: ToneDeviceFactory) -> ToneHandle {
    let (tx, rx) = mpsc::channel();
    let thread = std::thread::Builder::new()
        .name("tone".into())
        .spawn(move || run(out, factory, rx))
        .expect("spawn tone thread");
    ToneHandle { tx, thread: Mutex::new(Some(thread)) }
}

/// Handle a pending stream error: drop the voices and close the dead
/// output. `true` if there was one.
fn take_stream_error(device: &mut dyn ToneDevice, state: &Mutex<ToneState>) -> bool {
    let failed = {
        let mut s = state.lock().unwrap_or_else(|p| p.into_inner());
        let failed = s.stream_error.take().is_some();
        if failed {
            s.voice = None;
            s.fading.clear();
        }
        failed
    };
    if failed {
        device.close();
    }
    failed
}

fn play(device: &mut dyn ToneDevice, state: &Arc<Mutex<ToneState>>, req: ToneRequest) -> EResult<Value> {
    // An error reported before this request belongs to the old stream: reopen
    // instead of letting it kill the new tone after it was acknowledged.
    take_stream_error(device, state);
    if !device.is_open() {
        // Leftovers of an earlier failed open must not hit the new stream.
        state.lock().unwrap_or_else(|p| p.into_inner()).stream_error = None;
        let rate = device.open(state.clone())?;
        if !(8000..=384_000).contains(&rate) {
            device.close();
            return err(ErrorCode::NoAudioDevice, format!("output rate {rate} Hz is not supported"));
        }
        state.lock().unwrap_or_else(|p| p.into_inner()).rate = rate;
    }
    let rate = state.lock().unwrap_or_else(|p| p.into_inner()).rate;
    // Synthesized outside the lock: the audio callback keeps running.
    let pcm = Arc::new(synthesize(req.instrument, req.hz, req.duration, rate));
    state.lock().unwrap_or_else(|p| p.into_inner()).start(pcm);
    Ok(json!({"hz": req.hz, "instrument": req.instrument.as_str(), "duration": req.duration}))
}

fn run(out: Out, factory: ToneDeviceFactory, rx: Receiver<ToneMsg>) {
    let mut device = factory();
    let state = Arc::new(Mutex::new(ToneState::default()));
    let mut idle_since: Option<Instant> = None;
    loop {
        match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(ToneMsg::Shutdown) | Err(RecvTimeoutError::Disconnected) => break,
            Ok(ToneMsg::Play(id, req)) => {
                let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| play(&mut *device, &state, req)))
                    .unwrap_or_else(|_| err(ErrorCode::Internal, "internal error (panic) in the tone player"));
                out.reply(&id, r);
            }
            Ok(ToneMsg::Stop(id)) => {
                let stopped = state.lock().unwrap_or_else(|p| p.into_inner()).stop();
                if let Some(id) = id {
                    out.reply(&id, Ok(json!({"stopped": stopped})));
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
        }
        if !device.is_open() {
            continue;
        }
        if take_stream_error(&mut *device, &state) {
            idle_since = None;
            continue;
        }
        let active = state.lock().unwrap_or_else(|p| p.into_inner()).is_active();
        if active {
            idle_since = None;
        } else if idle_since.get_or_insert_with(Instant::now).elapsed() >= IDLE_CLOSE {
            device.close();
            idle_since = None;
        }
    }
    device.close();
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use rustfft::FftPlanner;
    use rustfft::num_complex::Complex;

    const RATE: u32 = 48000;

    /// Strongest spectral peak (Hz) of `x[from..from + 1 s]` (Hann window,
    /// zero-padded, parabolic interpolation), searched in `lo..hi` Hz.
    fn dominant_hz(x: &[f32], from: usize, lo: f64, hi: f64) -> f64 {
        let n = RATE as usize;
        let len = 1 << 18;
        let mut buf: Vec<Complex<f64>> = (0..len)
            .map(|i| {
                if i < n && from + i < x.len() {
                    let w = 0.5 - 0.5 * (2.0 * PI * i as f64 / n as f64).cos();
                    Complex::new(x[from + i] as f64 * w, 0.0)
                } else {
                    Complex::default()
                }
            })
            .collect();
        FftPlanner::new().plan_fft_forward(len).process(&mut buf);
        let bin_hz = RATE as f64 / len as f64;
        let (a, b) = ((lo / bin_hz) as usize, (hi / bin_hz) as usize);
        let mag: Vec<f64> = buf.iter().map(|c| c.norm()).collect();
        let k = (a..b).max_by(|i, j| mag[*i].total_cmp(&mag[*j])).unwrap();
        let (l, c, r) = (mag[k - 1], mag[k], mag[k + 1]);
        let d = l - 2.0 * c + r;
        let shift = if d.abs() > 1e-12 { 0.5 * (l - r) / d } else { 0.0 };
        (k as f64 + shift) * bin_hz
    }

    const NOTES: [f64; 7] = [30.87, 41.2, 82.41, 196.0, 329.63, 440.0, 659.25];

    #[test]
    fn tones_are_finite_bounded_and_exact_length() {
        for inst in [Instrument::Guitar, Instrument::Violin, Instrument::Bass] {
            for hz in [MIN_HZ, 82.41, 440.0, MAX_HZ] {
                for secs in [MIN_DURATION, DEFAULT_DURATION] {
                    let x = synthesize(inst, hz, secs, RATE);
                    assert_eq!(x.len(), (secs * RATE as f64).round() as usize, "{inst:?} {hz} {secs}");
                    assert!(x.iter().all(|v| v.is_finite() && (-1.0..=1.0).contains(v)), "{inst:?} {hz}");
                    let peak = x.iter().fold(0.0f32, |a, v| a.max(v.abs()));
                    assert!((peak - TONE_PEAK).abs() < 1e-4, "{inst:?} {hz}: peak {peak}");
                    let rms = (x.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / x.len() as f64).sqrt();
                    assert!(rms > 0.02, "{inst:?} {hz} {secs}: rms {rms}");
                    // Smooth edges: starts and ends at (near) zero.
                    assert!(x[0].abs() < 0.02 && x.last().unwrap().abs() < 0.02, "{inst:?} {hz} edges");
                }
            }
        }
        // 44.1 kHz devices too.
        assert_eq!(synthesize(Instrument::Violin, 440.0, 1.0, 44100).len(), 44100);
    }

    #[test]
    fn dominant_frequency_is_the_requested_note() {
        for inst in [Instrument::Guitar, Instrument::Violin, Instrument::Bass] {
            for hz in NOTES {
                let x = synthesize(inst, hz, 2.0, RATE);
                let got = dominant_hz(&x, (0.3 * RATE as f64) as usize, 20.0, 5000.0);
                let cents = 1200.0 * (got / hz).log2();
                assert!(cents.abs() < 15.0, "{inst:?} {hz}: dominant {got:.2} Hz ({cents:.1} cents)");
            }
        }
    }

    #[test]
    fn fundamental_is_exact_for_the_tuner() {
        use crate::tuner::tests::detect_at;
        for inst in [Instrument::Guitar, Instrument::Bass] {
            for hz in NOTES {
                let x = synthesize(inst, hz, 1.5, RATE);
                for at in [0.4, 1.2] {
                    let r = detect_at(&x, RATE, at, 440.0);
                    let cents = 1200.0 * (r.hz.unwrap() / hz).log2();
                    assert!(cents.abs() <= 2.5, "{inst:?} {hz} at {at}: {r:?}");
                }
            }
        }
    }

    #[test]
    fn guitar_decays_and_violin_sustains() {
        let rms = |x: &[f32]| (x.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / x.len() as f64).sqrt();
        let g = synthesize(Instrument::Guitar, 196.0, 2.2, RATE);
        let (early, late) = (rms(&g[4800..14400]), rms(&g[86400..96000]));
        assert!(late < 0.5 * early, "guitar {early} → {late}");
        let v = synthesize(Instrument::Violin, 196.0, 2.2, RATE);
        // Bow swell: quiet start, full after 120 ms, steady in the middle.
        assert!(rms(&v[..960]) < 0.3 * rms(&v[9600..19200]));
        let (a, b) = (rms(&v[19200..38400]), rms(&v[67200..86400]));
        assert!((a / b - 1.0).abs() < 0.15, "violin {a} vs {b}");
    }

    #[test]
    fn instrument_names_round_trip() {
        for i in [Instrument::Guitar, Instrument::Violin, Instrument::Bass] {
            assert_eq!(Instrument::parse(i.as_str()), Some(i));
        }
        assert_eq!(Instrument::parse("ukulele"), None);
    }

    #[test]
    fn replacing_and_stopping_fade_without_clicks() {
        let mut st = ToneState { rate: RATE, ..Default::default() };
        st.start(Arc::new(vec![0.5; 48000]));
        st.render(1000);
        assert!(st.scratch.iter().all(|v| *v == 0.5));
        // Replacing: the old tone fades out over 10 ms (480 frames) under the new one.
        st.start(Arc::new(vec![0.25; 48000]));
        st.render(1000);
        assert!((st.scratch[0] - 0.75).abs() < 1e-3, "{}", st.scratch[0]);
        assert!(st.scratch.windows(2).all(|w| (w[0] - w[1]).abs() < 0.01), "step in the crossfade");
        assert!((st.scratch[999] - 0.25).abs() < 1e-6);
        assert!(st.fading.is_empty());
        // Stop: fades out, reports true once, then false.
        assert!(st.stop());
        assert!(!st.stop());
        assert!(st.is_active() && !st.is_playing());
        st.render(1000);
        assert!(st.scratch.windows(2).all(|w| (w[0] - w[1]).abs() < 0.01));
        assert_eq!(st.scratch[999], 0.0);
        assert!(!st.is_active());
        // A finished tone is not "playing" any more.
        st.start(Arc::new(vec![0.1; 100]));
        st.render(200);
        assert!(!st.is_playing() && !st.stop());
        // Many quick replacements stay bounded.
        for _ in 0..20 {
            st.start(Arc::new(vec![0.9; 48000]));
        }
        assert!(st.fading.len() <= 4);
        st.render(100);
        assert!(st.scratch.iter().all(|v| (-1.0..=1.0).contains(v)));
    }

    #[test]
    fn fill_writes_mono_to_the_front_channels_only() {
        let st = Mutex::new(ToneState { rate: RATE, ..Default::default() });
        st.lock().unwrap().start(Arc::new(vec![0.5; 100]));
        let mut data = vec![0.0f32; 10 * 2];
        fill(&st, &mut data, 2);
        assert!(data.iter().all(|v| *v == 0.5));
        let mut data = vec![0i16; 10 * 2];
        fill(&st, &mut data, 2);
        assert!(data.iter().all(|v| *v > 16000));
        let mut data = vec![0.0f32; 10];
        fill(&st, &mut data, 1);
        assert!(data.iter().all(|v| *v == 0.5));
        // 5.1: FL/FR carry the tone, center/LFE/rear stay silent (even if they held garbage).
        let mut data = vec![0.9f32; 10 * 6];
        fill(&st, &mut data, 6);
        for frame in data.as_chunks::<6>().0 {
            assert_eq!(&frame[..2], &[0.5, 0.5]);
            assert!(frame[2..].iter().all(|v| *v == 0.0), "{frame:?}");
        }
        let mut data = vec![1234i16; 10 * 4];
        fill(&st, &mut data, 4);
        for frame in data.as_chunks::<4>().0 {
            assert!(frame[0] > 16000 && frame[1] > 16000);
            assert_eq!(&frame[2..], &[0, 0]);
        }
    }

    #[test]
    fn low_rate_devices_stay_safe() {
        // 8 kHz is the lowest accepted output rate: no panic, no aliasing blow-up.
        for inst in [Instrument::Guitar, Instrument::Violin, Instrument::Bass] {
            for hz in [MIN_HZ, 440.0, 1500.0, 1900.0, MAX_HZ] {
                let x = synthesize(inst, hz, 0.5, 8000);
                assert_eq!(x.len(), 4000, "{inst:?} {hz}");
                assert!(x.iter().all(|v| v.is_finite() && (-1.0..=1.0).contains(v)), "{inst:?} {hz}");
            }
        }
        // Bass reinforces its 2nd harmonic only below Nyquist: at 1900 Hz on
        // an 8 kHz device it would alias to 4200 → 3800 Hz.
        let x = bass(1900.0, 0.5, 8000);
        let spec = |x: &[f32], f: f64| {
            let (mut re, mut im) = (0.0, 0.0);
            for (i, v) in x.iter().enumerate() {
                let p = 2.0 * PI * f * i as f64 / 8000.0;
                re += *v as f64 * p.cos();
                im += *v as f64 * p.sin();
            }
            (re * re + im * im).sqrt() / x.len() as f64
        };
        assert!(spec(&x, 3800.0) < 0.02, "aliased 2nd harmonic: {}", spec(&x, 3800.0));
    }

    /// Logs (opens, closes). `fail_next`: the next open reports a stream
    /// error (as a half-built cpal stream can) and fails.
    struct ScriptedDevice {
        log: Arc<Mutex<(usize, usize)>>,
        fail_next: Arc<Mutex<bool>>,
        open: bool,
    }

    impl ToneDevice for ScriptedDevice {
        fn open(&mut self, state: Arc<Mutex<ToneState>>) -> EResult<u32> {
            self.log.lock().unwrap().0 += 1;
            if std::mem::take(&mut *self.fail_next.lock().unwrap()) {
                state.lock().unwrap().stream_error = Some("device vanished".into());
                return err(ErrorCode::NoAudioDevice, "no audio output device");
            }
            self.open = true;
            Ok(RATE)
        }
        fn is_open(&self) -> bool {
            self.open
        }
        fn close(&mut self) {
            if self.open {
                self.log.lock().unwrap().1 += 1;
            }
            self.open = false;
        }
    }

    #[test]
    fn play_reopens_after_a_pending_stream_error() {
        let log = Arc::new(Mutex::new((0, 0)));
        let mut dev = ScriptedDevice { log: log.clone(), fail_next: Arc::new(Mutex::new(false)), open: false };
        let state = Arc::new(Mutex::new(ToneState::default()));
        let req = ToneRequest { hz: 196.0, instrument: Instrument::Guitar, duration: 1.0 };
        play(&mut dev, &state, req).unwrap();
        assert_eq!(*log.lock().unwrap(), (1, 0));
        // The stream dies just before the next request arrives.
        state.lock().unwrap().stream_error = Some("stream died".into());
        play(&mut dev, &state, req).unwrap();
        // The dead stream was closed and a fresh one opened; the new tone is playing.
        assert_eq!(*log.lock().unwrap(), (2, 1));
        let st = state.lock().unwrap();
        assert!(st.stream_error.is_none());
        assert!(st.is_playing());
        assert!(st.fading.is_empty(), "the old voice belonged to the dead stream");
    }

    #[test]
    fn stale_error_after_a_failed_open_does_not_kill_the_next_tone() {
        let lines = Arc::new(Mutex::new(Vec::<Value>::new()));
        let l2 = lines.clone();
        let out = Out::new(move |s| l2.lock().unwrap().push(serde_json::from_str(&s).unwrap()));
        let log = Arc::new(Mutex::new((0, 0)));
        let fail_next = Arc::new(Mutex::new(true));
        let (log2, fail2) = (log.clone(), fail_next.clone());
        let factory: ToneDeviceFactory = Arc::new(move || {
            Box::new(ScriptedDevice { log: log2.clone(), fail_next: fail2.clone(), open: false }) as Box<dyn ToneDevice>
        });
        let h = spawn(out, factory);
        let req = ToneRequest { hz: 440.0, instrument: Instrument::Violin, duration: 2.0 };
        h.send(ToneMsg::Play(json!(1), req));
        h.send(ToneMsg::Play(json!(2), req));
        // The run loop has checked for stream errors after play 2: the tone survived.
        h.send(ToneMsg::Stop(Some(json!(3))));
        h.shutdown();
        let got = lines.lock().unwrap().clone();
        assert_eq!(got[0]["error"]["code"], json!("no_audio_device"));
        assert_eq!(got[1]["ok"], json!(true));
        assert_eq!(got[2], json!({"id":3,"ok":true,"stopped":true}));
        // Opened twice, closed once (at shutdown), never by a stale error.
        assert_eq!(*log.lock().unwrap(), (2, 1));
    }

    /// A silent output for tests: opens at 48 kHz (or fails), plays nothing.
    pub struct NullDevice {
        pub fail: bool,
        open: bool,
    }

    pub fn null_factory(fail: bool) -> ToneDeviceFactory {
        Arc::new(move || Box::new(NullDevice { fail, open: false }) as Box<dyn ToneDevice>)
    }

    impl ToneDevice for NullDevice {
        fn open(&mut self, _state: Arc<Mutex<ToneState>>) -> EResult<u32> {
            if self.fail {
                return err(ErrorCode::NoAudioDevice, "no audio output device");
            }
            self.open = true;
            Ok(RATE)
        }
        fn is_open(&self) -> bool {
            self.open
        }
        fn close(&mut self) {
            self.open = false;
        }
    }

    #[test]
    fn tone_thread_plays_stops_and_shuts_down() {
        let lines = Arc::new(Mutex::new(Vec::<Value>::new()));
        let l2 = lines.clone();
        let out = Out::new(move |s| l2.lock().unwrap().push(serde_json::from_str(&s).unwrap()));
        let h = spawn(out, null_factory(false));
        let req = ToneRequest { hz: 82.41, instrument: Instrument::Guitar, duration: 2.2 };
        h.send(ToneMsg::Play(json!(1), req));
        h.send(ToneMsg::Stop(Some(json!(2))));
        h.send(ToneMsg::Stop(Some(json!(3))));
        h.send(ToneMsg::Stop(None));
        h.shutdown();
        h.shutdown();
        let got = lines.lock().unwrap().clone();
        assert_eq!(got, vec![
            json!({"id":1,"ok":true,"hz":82.41,"instrument":"guitar","duration":2.2}),
            json!({"id":2,"ok":true,"stopped":true}),
            json!({"id":3,"ok":true,"stopped":false}),
        ]);
    }

    #[test]
    fn tone_thread_reports_a_missing_device() {
        let lines = Arc::new(Mutex::new(Vec::<Value>::new()));
        let l2 = lines.clone();
        let out = Out::new(move |s| l2.lock().unwrap().push(serde_json::from_str(&s).unwrap()));
        let h = spawn(out, null_factory(true));
        h.send(ToneMsg::Play(json!(1), ToneRequest { hz: 440.0, instrument: Instrument::Violin, duration: 1.0 }));
        h.send(ToneMsg::Stop(Some(json!(2))));
        h.shutdown();
        let got = lines.lock().unwrap().clone();
        assert_eq!(got[0]["error"]["code"], json!("no_audio_device"));
        assert_eq!(got[1]["stopped"], json!(false));
    }
}
