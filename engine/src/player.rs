//! Playback through cpal (ALSA; PipeWire via its ALSA plugin) on a player
//! thread that owns the stream. The stdin loop only sends messages, the
//! player thread answers them and emits `position` events every ~30 ms.

use crate::protocol::{EResult, EngineError, ErrorCode, Out, err, event};
use crate::wsola::Wsola;
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, SampleFormat, SizedSample};
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

fn round3(x: f64) -> f64 {
    (x * 1000.0).round() / 1000.0
}

pub const POSITION_INTERVAL: Duration = Duration::from_millis(30);
/// The `speed` range: 40 % (slow practice) up to 120 % (pushing past the song's tempo).
pub const MIN_SPEED: f64 = 0.4;
pub const MAX_SPEED: f64 = 1.2;

/// Speeds this close to 1.0 play the source as it is (no WSOLA).
fn is_unit_speed(speed: f64) -> bool {
    (0.999..=1.001).contains(&speed)
}

/// Audio handed to the player: interleaved, 1 or 2 channels.
#[derive(Clone)]
pub struct PlayAudio {
    pub pcm: Arc<Vec<f32>>,
    pub channels: usize,
    pub rate: u32,
}

pub enum PlayerMsg {
    SetTrack {
        track_id: u64,
        audio: PlayAudio,
    },
    /// Swap playback PCM seamlessly (per-instrument channel mute/mix) if `track_id` and `seq`
    /// match the currently loaded track, with a 20 ms click-free crossfade.
    SetMix {
        track_id: u64,
        seq: u64,
        track_pcm: Arc<Vec<f32>>,
        /// Pre-resampled PCM and its sample rate when the output device runs at a different rate.
        play_pcm: Option<(Arc<Vec<f32>>, u32)>,
    },
    Play(Value),
    Pause(Value),
    /// Pause without a reply (used when a capture starts).
    PauseQuiet,
    Seek(Value, f64),
    Speed(Value, f64),
    Loop(Value, Option<(f64, f64)>),
    Shutdown,
}

/// State shared between the player thread and the audio callback.
struct PlayState {
    pcm: Arc<Vec<f32>>,
    channels: usize,
    rate: u32,
    /// Position in frames of `pcm`.
    pos: f64,
    playing: bool,
    speed: f64,
    /// Loop A–B in seconds.
    ab: Option<(f64, f64)>,
    wsola: Wsola,
    wsola_active: bool,
    ended: bool,
    stream_error: Option<String>,
    scratch: Vec<f32>,
    /// Previous PCM and remaining crossfade frames for click-free `SetMix` swaps (~20 ms).
    fade_prev: Option<(Arc<Vec<f32>>, usize)>,
    fade_left: usize,
    fade_total: usize,
}

impl PlayState {
    fn new(audio: &PlayAudio, speed: f64) -> Self {
        PlayState {
            pcm: audio.pcm.clone(),
            channels: audio.channels,
            rate: audio.rate,
            pos: 0.0,
            playing: false,
            speed,
            ab: None,
            wsola: Wsola::new(audio.rate, audio.channels),
            wsola_active: false,
            ended: false,
            stream_error: None,
            scratch: Vec::with_capacity(8192 * audio.channels.max(1)),
            fade_prev: None,
            fade_left: 0,
            fade_total: 0,
        }
    }

    /// Swap PCM in place while preserving position and starting a 20 ms linear crossfade if playing.
    fn swap_pcm_crossfade(&mut self, next_pcm: Arc<Vec<f32>>) {
        let t = self.seconds();
        let old_pos = self.pos as usize;
        if self.playing {
            let fade_frames = ((self.rate as usize) / 50).max(64); // ~20 ms
            self.fade_prev = Some((self.pcm.clone(), old_pos));
            self.fade_total = fade_frames;
            self.fade_left = fade_frames;
        } else {
            self.fade_prev = None;
            self.fade_left = 0;
        }
        self.pcm = next_pcm;
        let max = self.total_frames() as f64;
        self.pos = (t * self.rate as f64).clamp(0.0, max);
        self.wsola_active = false;
    }

    fn total_frames(&self) -> usize {
        self.pcm.len() / self.channels.max(1)
    }

    fn seconds(&self) -> f64 {
        self.pos / self.rate as f64
    }

    fn set_pos_seconds(&mut self, t: f64) {
        let max = self.total_frames() as f64;
        self.pos = (t * self.rate as f64).clamp(0.0, max);
        self.wsola_active = false;
        self.ended = false;
    }

    /// Render `frames` source-channel frames into `scratch`.
    fn render(&mut self, frames: usize) {
        let ch = self.channels;
        self.scratch.clear();
        self.scratch.resize(frames * ch, 0.0);
        if !self.playing {
            return;
        }
        let total = self.total_frames();
        let rate = self.rate as f64;
        let ab = self.ab.map(|(a, b)| ((a * rate) as usize, ((b * rate) as usize).min(total)));
        let mut done = 0usize;
        while done < frames {
            let pos = self.pos as usize;
            if let Some((a, b)) = ab
                && pos >= b
                && b > a
            {
                self.pos = a as f64;
                self.wsola_active = false;
                continue;
            }
            if pos >= total {
                self.playing = false;
                self.ended = true;
                self.pos = total as f64;
                break;
            }
            let limit = ab.map(|(_, b)| b).filter(|b| *b > pos).unwrap_or(total);
            if is_unit_speed(self.speed) {
                let n = (frames - done).min(limit - pos);
                self.scratch[done * ch..(done + n) * ch]
                    .copy_from_slice(&self.pcm[pos * ch..(pos + n) * ch]);
                self.pos = (pos + n) as f64;
                done += n;
            } else {
                if !self.wsola_active {
                    self.wsola.reset(self.pos);
                    self.wsola_active = true;
                }
                // Small chunks so the loop end is checked often.
                let n = (frames - done).min(256);
                let got = self.wsola.process(
                    &self.pcm[..limit * ch],
                    self.speed,
                    &mut self.scratch[done * ch..(done + n) * ch],
                );
                self.pos = self.wsola.source_pos(self.speed).min(limit as f64);
                done += got;
                if got < n {
                    // Reached `limit`: loop back or end on the next turn.
                    self.pos = limit as f64;
                    self.wsola_active = false;
                }
            }
        }
        // Apply 20 ms linear crossfade from previous mix PCM when a SetMix swap just occurred.
        if self.fade_left > 0
            && let Some((ref old_pcm, ref mut old_pos)) = self.fade_prev
        {
            let old_total = old_pcm.len() / ch.max(1);
            let n = frames.min(self.fade_left);
            for f in 0..n {
                let alpha = 1.0 - (self.fade_left - f) as f32 / self.fade_total.max(1) as f32;
                let op = *old_pos + f;
                for c in 0..ch {
                    let old_s = if op < old_total { old_pcm[op * ch + c] } else { 0.0 };
                    let idx = f * ch + c;
                    self.scratch[idx] = old_s * (1.0 - alpha) + self.scratch[idx] * alpha;
                }
            }
            *old_pos += n;
            self.fade_left -= n;
            if self.fade_left == 0 {
                self.fade_prev = None;
            }
        }
    }
}

fn fill<T: SizedSample + FromSample<f32>>(state: &Mutex<PlayState>, data: &mut [T], dev_ch: usize) {
    let frames = data.len() / dev_ch.max(1);
    let mut st = match state.lock() {
        Ok(g) => g,
        Err(p) => p.into_inner(),
    };
    st.render(frames);
    let ch = st.channels;
    for f in 0..frames {
        let src = &st.scratch[f * ch..(f + 1) * ch];
        let (l, r) = if ch == 1 { (src[0], src[0]) } else { (src[0], src[1]) };
        let out = &mut data[f * dev_ch..(f + 1) * dev_ch];
        match dev_ch {
            1 => out[0] = T::from_sample(0.5 * (l + r)),
            _ => {
                out[0] = T::from_sample(l);
                out[1] = T::from_sample(r);
                for o in out.iter_mut().skip(2) {
                    *o = T::from_sample(0.0f32);
                }
            }
        }
    }
}

struct Output {
    stream: cpal::Stream,
}

fn build_stream<T: SizedSample + FromSample<f32>>(
    device: &cpal::Device,
    config: cpal::StreamConfig,
    state: Arc<Mutex<PlayState>>,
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

/// Pick an output config: the track's rate if the device can do it,
/// otherwise the device default (the caller then resamples).
pub(crate) fn choose_config(device: &cpal::Device, rate: u32) -> EResult<(cpal::StreamConfig, SampleFormat)> {
    let no_dev = |e: cpal::Error| EngineError::new(ErrorCode::NoAudioDevice, format!("audio device: {e}"));
    let rank = |f: SampleFormat| match f {
        SampleFormat::F32 => 0,
        SampleFormat::I16 => 1,
        SampleFormat::I32 => 2,
        _ => 9,
    };
    let mut best: Option<(i32, cpal::SupportedStreamConfig)> = None;
    if let Ok(configs) = device.supported_output_configs() {
        for c in configs {
            if rank(c.sample_format()) > 2 || c.channels() == 0 {
                continue;
            }
            let Some(sc) = c.try_with_sample_rate(rate) else { continue };
            let score = rank(sc.sample_format()) * 10 + if sc.channels() == 2 { 0 } else { 5 };
            if best.as_ref().is_none_or(|(s, _)| score < *s) {
                best = Some((score, sc));
            }
        }
    }
    let sc = match best {
        Some((_, sc)) => sc,
        None => device.default_output_config().map_err(no_dev)?,
    };
    let fmt = sc.sample_format();
    if rank(fmt) > 2 {
        return err(ErrorCode::NoAudioDevice, format!("unsupported device sample format {fmt}"));
    }
    Ok((sc.config(), fmt))
}

pub struct PlayerHandle {
    tx: Sender<PlayerMsg>,
    device_rate: Arc<AtomicU32>,
}

impl PlayerHandle {
    pub fn send(&self, msg: PlayerMsg) {
        let _ = self.tx.send(msg);
    }

    pub fn sender(&self) -> Sender<PlayerMsg> {
        self.tx.clone()
    }

    pub fn device_rate_atomic(&self) -> Arc<AtomicU32> {
        self.device_rate.clone()
    }
}

pub fn spawn(out: Out) -> PlayerHandle {
    let (tx, rx) = mpsc::channel();
    let device_rate = Arc::new(AtomicU32::new(0));
    let dr = device_rate.clone();
    std::thread::Builder::new()
        .name("player".into())
        .spawn(move || Player::new(out, dr).run(rx))
        .expect("spawn player thread");
    PlayerHandle { tx, device_rate }
}

struct Player {
    out: Out,
    /// The track as decoded (original rate).
    track: Option<PlayAudio>,
    track_id: u64,
    applied_mix_seq: u64,
    state: Option<Arc<Mutex<PlayState>>>,
    output: Option<Output>,
    device_rate: Arc<AtomicU32>,
    speed: f64,
    last_emit: Instant,
}

impl Player {
    fn new(out: Out, device_rate: Arc<AtomicU32>) -> Self {
        Player {
            out,
            track: None,
            track_id: 0,
            applied_mix_seq: 0,
            state: None,
            output: None,
            device_rate,
            speed: 1.0,
            last_emit: Instant::now(),
        }
    }

    fn run(mut self, rx: Receiver<PlayerMsg>) {
        loop {
            match rx.recv_timeout(POSITION_INTERVAL) {
                Ok(PlayerMsg::Shutdown) | Err(RecvTimeoutError::Disconnected) => break,
                Ok(msg) => self.handle(msg),
                Err(RecvTimeoutError::Timeout) => {}
            }
            self.tick();
        }
    }

    fn position_event(&mut self) {
        if let Some(st) = &self.state {
            let (t, playing) = {
                let s = st.lock().unwrap_or_else(|p| p.into_inner());
                (s.seconds(), s.playing)
            };
            self.out.send(event("position", json!({"t": round3(t), "playing": playing})));
            self.last_emit = Instant::now();
        }
    }

    fn tick(&mut self) {
        let Some(st) = self.state.clone() else { return };
        let (playing, ended, stream_error) = {
            let mut s = st.lock().unwrap_or_else(|p| p.into_inner());
            let ended = std::mem::take(&mut s.ended) && !s.playing;
            let se = s.stream_error.take();
            if se.is_some() {
                s.playing = false;
            }
            (s.playing, ended, se)
        };
        if let Some(e) = stream_error {
            self.output = None;
            self.position_event();
            self.out.send(event(
                "playback_error",
                json!({"error": {"code": "no_audio_device", "message": e}}),
            ));
            return;
        }
        if ended {
            if let Some(o) = &self.output {
                let _ = o.stream.pause();
            }
            self.position_event();
            self.out.send(event("ended", json!({})));
            return;
        }
        if playing && self.last_emit.elapsed() >= POSITION_INTERVAL {
            self.position_event();
        }
    }

    fn handle(&mut self, msg: PlayerMsg) {
        match msg {
            PlayerMsg::SetTrack { track_id, audio } => {
                self.output = None;
                self.device_rate.store(0, Ordering::Release);
                self.track_id = track_id;
                self.applied_mix_seq = 0;
                self.state = Some(Arc::new(Mutex::new(PlayState::new(&audio, self.speed))));
                self.track = Some(audio);
            }
            PlayerMsg::SetMix { track_id, seq, track_pcm, play_pcm } => {
                if self.track_id != track_id || seq < self.applied_mix_seq {
                    return;
                }
                self.applied_mix_seq = seq;
                if let Some(ref mut tr) = self.track {
                    tr.pcm = track_pcm.clone();
                    if let Some(st) = &self.state {
                        let dev_rate = st.lock().unwrap_or_else(|p| p.into_inner()).rate;
                        let chosen = match play_pcm {
                            Some((p, r)) if r == dev_rate => Some(p),
                            _ if dev_rate == tr.rate => Some(track_pcm),
                            _ => crate::decode::resample(&track_pcm, tr.channels, tr.rate, dev_rate).ok().map(Arc::new),
                        };
                        if let Some(next_pcm) = chosen {
                            let mut s = st.lock().unwrap_or_else(|p| p.into_inner());
                            s.swap_pcm_crossfade(next_pcm);
                        }
                    }
                }
            }
            PlayerMsg::Play(id) => {
                let r = self.play();
                let ok = r.is_ok();
                self.out.reply(&id, r);
                if ok {
                    self.position_event();
                }
            }
            PlayerMsg::Pause(id) => {
                let r = self.with_state(|s| {
                    s.playing = false;
                    Ok(json!({"position": round3(s.seconds())}))
                });
                if let Some(o) = &self.output {
                    let _ = o.stream.pause();
                }
                self.out.reply(&id, r);
                self.position_event();
            }
            PlayerMsg::PauseQuiet => {
                let was_playing = self
                    .with_state(|s| {
                        let p = s.playing;
                        s.playing = false;
                        Ok(json!(p))
                    })
                    .map(|v| v == json!(true))
                    .unwrap_or(false);
                if let Some(o) = &self.output {
                    let _ = o.stream.pause();
                }
                if was_playing {
                    self.position_event();
                }
            }
            PlayerMsg::Seek(id, t) => {
                let r = self.with_state(|s| {
                    s.set_pos_seconds(t);
                    Ok(json!({"position": round3(s.seconds())}))
                });
                self.out.reply(&id, r);
                self.position_event();
            }
            PlayerMsg::Speed(id, f) => {
                self.speed = f;
                if let Some(st) = &self.state {
                    let mut s = st.lock().unwrap_or_else(|p| p.into_inner());
                    s.speed = f;
                    s.wsola_active = false;
                }
                self.out.reply(&id, Ok(json!({"factor": f})));
            }
            PlayerMsg::Loop(id, ab) => {
                let r = self.with_state(|s| {
                    let dur = s.total_frames() as f64 / s.rate as f64;
                    match ab {
                        None => {
                            s.ab = None;
                            Ok(json!({"loop": null}))
                        }
                        Some((a, b)) => {
                            let a = a.clamp(0.0, dur);
                            let b = b.clamp(0.0, dur);
                            if b - a < 0.05 {
                                return err(ErrorCode::BadRequest, "loop needs b > a");
                            }
                            s.ab = Some((a, b));
                            let t = s.seconds();
                            if t < a || t >= b {
                                s.set_pos_seconds(a);
                            }
                            Ok(json!({"loop": {"a": a, "b": b}}))
                        }
                    }
                });
                self.out.reply(&id, r);
            }
            PlayerMsg::Shutdown => {}
        }
    }

    fn with_state(&mut self, f: impl FnOnce(&mut PlayState) -> EResult<Value>) -> EResult<Value> {
        let Some(st) = &self.state else { return err(ErrorCode::NoTrack, "no track loaded") };
        let mut s = st.lock().unwrap_or_else(|p| p.into_inner());
        f(&mut s)
    }

    /// Open the device (once per track) and start playing.
    fn ensure_output(&mut self) -> EResult<()> {
        if self.output.is_some() {
            return Ok(());
        }
        let Some(track) = self.track.clone() else { return err(ErrorCode::NoTrack, "no track loaded") };
        let Some(state) = self.state.clone() else { return err(ErrorCode::NoTrack, "no track loaded") };
        let host = cpal::default_host();
        let device = host
            .default_output_device()
            .ok_or_else(|| EngineError::new(ErrorCode::NoAudioDevice, "no audio output device"))?;
        let (config, fmt) = choose_config(&device, track.rate)?;
        self.device_rate.store(config.sample_rate, Ordering::Release);
        // Resample when the device cannot run at the track's rate.
        {
            let mut s = state.lock().unwrap_or_else(|p| p.into_inner());
            if config.sample_rate != s.rate {
                let t = s.seconds();
                let pcm = crate::decode::resample(&track.pcm, track.channels, track.rate, config.sample_rate)?;
                s.pcm = Arc::new(pcm);
                s.rate = config.sample_rate;
                s.wsola = Wsola::new(config.sample_rate, s.channels);
                s.set_pos_seconds(t);
            }
        }
        let no_dev = |e: cpal::Error| EngineError::new(ErrorCode::NoAudioDevice, format!("audio stream: {e}"));
        let stream = match fmt {
            SampleFormat::F32 => build_stream::<f32>(&device, config, state),
            SampleFormat::I16 => build_stream::<i16>(&device, config, state),
            _ => build_stream::<i32>(&device, config, state),
        }
        .map_err(no_dev)?;
        self.output = Some(Output { stream });
        Ok(())
    }

    fn play(&mut self) -> EResult<Value> {
        if self.state.is_none() {
            return err(ErrorCode::NoTrack, "no track loaded");
        }
        self.ensure_output()?;
        let r = self.with_state(|s| {
            if s.pos as usize >= s.total_frames() {
                let start = s.ab.map(|(a, _)| a).unwrap_or(0.0);
                s.set_pos_seconds(start);
            }
            s.playing = true;
            s.ended = false;
            Ok(json!({"position": round3(s.seconds())}))
        })?;
        if let Some(o) = &self.output
            && let Err(e) = o.stream.play()
        {
            self.output = None;
            let _ = self.with_state(|s| {
                s.playing = false;
                Ok(Value::Null)
            });
            return err(ErrorCode::NoAudioDevice, format!("cannot start playback: {e}"));
        }
        Ok(r)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn audio(secs: f64, rate: u32) -> PlayAudio {
        let n = (secs * rate as f64) as usize;
        let pcm: Vec<f32> =
            (0..n).flat_map(|i| [(i as f32 * 0.01).sin(), (i as f32 * 0.02).sin()]).collect();
        PlayAudio { pcm: Arc::new(pcm), channels: 2, rate }
    }

    #[test]
    fn render_advances_and_ends() {
        let a = audio(1.0, 1000);
        let mut s = PlayState::new(&a, 1.0);
        s.playing = true;
        s.render(400);
        assert_eq!(s.pos as usize, 400);
        assert_eq!(s.scratch[2 * 10], a.pcm[2 * 10]);
        s.render(800);
        assert!(!s.playing && s.ended);
        assert_eq!(s.pos as usize, 1000);
        // Silence after the end.
        assert!(s.scratch[2 * 700..].iter().all(|v| *v == 0.0));
    }

    #[test]
    fn render_loops_between_a_and_b() {
        let a = audio(2.0, 1000);
        let mut s = PlayState::new(&a, 1.0);
        s.ab = Some((0.5, 0.7));
        s.set_pos_seconds(0.5);
        s.playing = true;
        for _ in 0..20 {
            s.render(64);
            assert!(s.seconds() >= 0.5 && s.seconds() <= 0.7, "pos {}", s.seconds());
        }
        assert!(s.playing);
    }

    #[test]
    fn render_slow_speed_moves_slower() {
        let a = audio(4.0, 8000);
        let mut s = PlayState::new(&a, 0.5);
        s.playing = true;
        for _ in 0..40 {
            s.render(400);
        }
        // 16000 output frames at half speed ≈ 8000 source frames (1 s).
        assert!((s.seconds() - 1.0).abs() < 0.1, "pos {}", s.seconds());
        // Loop also works with WSOLA.
        s.ab = Some((1.0, 1.5));
        s.set_pos_seconds(1.0);
        for _ in 0..100 {
            s.render(200);
            assert!(s.seconds() >= 1.0 - 1e-9 && s.seconds() <= 1.5 + 1e-9, "pos {}", s.seconds());
        }
    }

    #[test]
    fn render_fast_speed_moves_faster_and_loops() {
        let a = audio(6.0, 8000);
        let mut s = PlayState::new(&a, MAX_SPEED);
        s.playing = true;
        for _ in 0..40 {
            s.render(400);
        }
        // 16000 output frames at 120 % ≈ 19200 source frames (2.4 s).
        assert!((s.seconds() - 2.4).abs() < 0.1, "pos {}", s.seconds());
        // The A–B loop holds at 120 % too, and wraps more than once.
        s.ab = Some((1.0, 1.5));
        s.set_pos_seconds(1.0);
        let mut wraps = 0;
        let mut last = s.seconds();
        for _ in 0..100 {
            s.render(200);
            let t = s.seconds();
            assert!((1.0 - 1e-9..=1.5 + 1e-9).contains(&t), "pos {t}");
            if t < last {
                wraps += 1;
            }
            last = t;
        }
        // 20000 output frames at 1.2 ≈ 3 s of source ≈ 6 loops of 0.5 s.
        assert!(wraps >= 4, "wraps {wraps}");
        assert!(s.playing);
    }

    #[test]
    fn render_slowest_speed_moves_slowest() {
        let a = audio(4.0, 8000);
        let mut s = PlayState::new(&a, MIN_SPEED);
        s.playing = true;
        for _ in 0..40 {
            s.render(400);
        }
        // 16000 output frames at 40 % ≈ 6400 source frames (0.8 s).
        assert!((s.seconds() - 0.8).abs() < 0.1, "pos {}", s.seconds());
    }

    #[test]
    fn unit_speed_is_a_plain_copy_only_near_one() {
        assert!(is_unit_speed(1.0) && is_unit_speed(0.999) && is_unit_speed(1.001));
        assert!(!is_unit_speed(0.95) && !is_unit_speed(1.05) && !is_unit_speed(MAX_SPEED));
        // 105 % goes through WSOLA: it is not a copy of the source.
        let a = audio(1.0, 8000);
        let mut s = PlayState::new(&a, 1.05);
        s.playing = true;
        s.render(2000);
        s.render(2000);
        assert_ne!(&s.scratch[..], &a.pcm[2 * 2000..2 * 4000]);
        assert!(s.seconds() > 4000.0 / 8000.0);
    }

    #[test]
    fn paused_renders_silence() {
        let a = audio(1.0, 1000);
        let mut s = PlayState::new(&a, 1.0);
        s.render(100);
        assert!(s.scratch.iter().all(|v| *v == 0.0));
        assert_eq!(s.pos, 0.0);
    }

    #[test]
    fn fill_maps_mono_to_stereo_device() {
        let pcm = Arc::new(vec![0.5f32; 100]);
        let a = PlayAudio { pcm, channels: 1, rate: 1000 };
        let st = Mutex::new(PlayState::new(&a, 1.0));
        st.lock().unwrap().playing = true;
        let mut data = vec![0.0f32; 20 * 4];
        fill(&st, &mut data, 4);
        assert_eq!(&data[..4], &[0.5, 0.5, 0.0, 0.0]);
    }
}
