//! "Listen": record what the desktop plays (the monitor of the default
//! PipeWire sink) through the linked libpipewire, then save it as WAV.
//! The same PipeWire backend opens the microphone for the tuner
//! ([`MICROPHONE_STREAM`], see `tuner.rs`).
//!
//! Split in three parts so the logic is testable without PipeWire:
//! - [`Recorder`]: pure state machine fed with interleaved f32 blocks
//!   (levels, silence detection, auto-stop, trimming);
//! - [`Backend`]: where blocks come from ([`PipeWireBackend`] for real,
//!   a synthetic backend in tests);
//! - [`run_session`]: the session thread that joins both and talks protocol.

use crate::protocol::{EResult, EngineError, ErrorCode, err};
use std::path::Path;
use std::sync::mpsc::{Receiver, RecvTimeoutError, SyncSender};
use std::time::Duration;

pub const DEFAULT_CAPTURE_SECONDS: f64 = 30.0 * 60.0;
pub const MAX_CAPTURE_SECONDS: f64 = 120.0 * 60.0;
/// Level window: 200 ms → ~5 `capture` events per second.
pub const LEVEL_WINDOW_S: f64 = 0.2;
/// RMS below this (−60 dBFS) counts as silence.
pub const SILENCE_RMS: f32 = 0.001;
pub const SILENCE_STOP_S: f64 = 10.0;
/// Kept before the first and after the last sound when trimming.
const LEAD_S: f64 = 0.5;
const TAIL_S: f64 = 1.0;
pub const AUDIO_FILE: &str = "audio.wav";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StopReason {
    MaxSeconds,
    Silence,
    SourceEnded,
}

impl StopReason {
    pub fn as_str(self) -> &'static str {
        match self {
            StopReason::MaxSeconds => "max_seconds",
            StopReason::Silence => "silence",
            StopReason::SourceEnded => "source_ended",
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum RecEvent {
    Level { seconds: f64, rms: f32, silent: bool },
    Stop(StopReason),
}

/// Recording state machine.
pub struct Recorder {
    pub rate: u32,
    pub channels: usize,
    samples: Vec<f32>,
    max_frames: usize,
    stop_on_silence: bool,
    window: usize,
    win_sumsq: f64,
    win_n: usize,
    heard: bool,
    silent_run: usize,
    first_sound: Option<usize>,
    last_sound_end: usize,
    stopped: Option<StopReason>,
}

impl Recorder {
    pub fn new(rate: u32, channels: usize, max_seconds: f64, stop_on_silence: bool) -> Self {
        let max_frames = (max_seconds.clamp(0.0, MAX_CAPTURE_SECONDS) * rate as f64) as usize;
        Recorder {
            rate,
            channels: channels.max(1),
            samples: Vec::new(),
            max_frames,
            stop_on_silence,
            window: ((rate as f64 * LEVEL_WINDOW_S) as usize).max(1),
            win_sumsq: 0.0,
            win_n: 0,
            heard: false,
            silent_run: 0,
            first_sound: None,
            last_sound_end: 0,
            stopped: None,
        }
    }

    pub fn frames(&self) -> usize {
        self.samples.len() / self.channels
    }

    pub fn seconds(&self) -> f64 {
        self.frames() as f64 / self.rate as f64
    }

    pub fn stop(&mut self, reason: StopReason) {
        if self.stopped.is_none() {
            self.stopped = Some(reason);
        }
    }

    /// Feed interleaved samples; returns level and stop events.
    pub fn push(&mut self, block: &[f32]) -> Vec<RecEvent> {
        let mut ev = Vec::new();
        if self.stopped.is_some() {
            return ev;
        }
        let ch = self.channels;
        for frame in block.chunks_exact(ch) {
            if self.frames() >= self.max_frames {
                self.stopped = Some(StopReason::MaxSeconds);
                ev.push(RecEvent::Stop(StopReason::MaxSeconds));
                return ev;
            }
            let start = self.samples.len();
            self.samples.extend_from_slice(frame);
            crate::decode::sanitize(&mut self.samples[start..]);
            for s in &self.samples[start..] {
                self.win_sumsq += (*s as f64) * (*s as f64);
            }
            self.win_n += 1;
            if self.win_n >= self.window {
                let rms = (self.win_sumsq / (self.win_n * ch) as f64).sqrt() as f32;
                let silent = rms < SILENCE_RMS;
                let end = self.frames();
                if silent {
                    self.silent_run += self.win_n;
                } else {
                    self.silent_run = 0;
                    self.heard = true;
                    if self.first_sound.is_none() {
                        self.first_sound = Some(end - self.win_n);
                    }
                    self.last_sound_end = end;
                }
                self.win_sumsq = 0.0;
                self.win_n = 0;
                ev.push(RecEvent::Level { seconds: self.seconds(), rms, silent });
                if self.stop_on_silence
                    && self.heard
                    && self.silent_run as f64 >= SILENCE_STOP_S * self.rate as f64
                {
                    self.stopped = Some(StopReason::Silence);
                    ev.push(RecEvent::Stop(StopReason::Silence));
                    return ev;
                }
            }
        }
        ev
    }

    /// The recording without leading/trailing silence (0.5 s / 1 s kept).
    pub fn finish(self) -> EResult<Vec<f32>> {
        let Some(first) = self.first_sound else {
            return err(ErrorCode::NothingCaptured, "nothing was heard: the desktop played no sound");
        };
        let lead = (LEAD_S * self.rate as f64) as usize;
        let tail = (TAIL_S * self.rate as f64) as usize;
        let start = first.saturating_sub(lead);
        let end = (self.last_sound_end + tail).min(self.frames());
        let ch = self.channels;
        let mut s = self.samples;
        s.truncate(end * ch);
        s.drain(..start * ch);
        Ok(s)
    }
}

/// Format the backend delivers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Format {
    pub rate: u32,
    pub channels: usize,
}

/// Accept only formats the recorder and the player can handle.
pub fn validate_format(f: Format) -> EResult<Format> {
    if f.channels == 0 || f.channels > 8 {
        return err(ErrorCode::NoAudioDevice, format!("capture has {} channels", f.channels));
    }
    if !(crate::decode::MIN_RATE..=crate::decode::MAX_RATE).contains(&f.rate) {
        return err(ErrorCode::NoAudioDevice, format!("capture rate {} Hz is not supported", f.rate));
    }
    Ok(f)
}

/// A source of interleaved f32 blocks.
pub trait Backend: Send {
    /// Start delivering blocks into `tx`; returns the format. Blocks stop
    /// (and `tx` is dropped) after [`Backend::stop`] or when the source ends.
    fn start(&mut self, tx: SyncSender<Vec<f32>>) -> EResult<Format>;
    fn stop(&mut self);
}

// ---------------------------------------------------------------- PipeWire

/// What a PipeWire capture stream listens to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PwStream {
    pub node_name: &'static str,
    /// `stream.capture.sink = true`: the monitor of the default sink (what
    /// the desktop plays) instead of the default source (the microphone).
    pub capture_sink: bool,
    pub channels: u32,
    pub role: &'static str,
}

/// "Listen": the default sink's monitor, stereo.
pub const DESKTOP_STREAM: PwStream =
    PwStream { node_name: "maprisma-chords-listen", capture_sink: true, channels: 2, role: "Music" };
/// Tuner: the default microphone source, mono.
pub const MICROPHONE_STREAM: PwStream =
    PwStream { node_name: "maprisma-chords-tuner", capture_sink: false, channels: 1, role: "Production" };

/// A PipeWire capture stream (by default the default sink's monitor).
#[cfg(target_os = "linux")]
pub struct PipeWireBackend {
    stream: PwStream,
    quit: Option<pipewire::channel::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

#[cfg(target_os = "linux")]
impl PipeWireBackend {
    pub fn new() -> Self {
        Self::with_stream(DESKTOP_STREAM)
    }

    /// The default microphone (tuner), mono 48 kHz.
    pub fn microphone() -> Self {
        Self::with_stream(MICROPHONE_STREAM)
    }

    pub fn with_stream(stream: PwStream) -> Self {
        PipeWireBackend { stream, quit: None, thread: None }
    }
}

#[cfg(target_os = "linux")]
const PW_RATE: u32 = 48000;

#[cfg(target_os = "linux")]
fn pw_thread(
    cfg: PwStream,
    tx: SyncSender<Vec<f32>>,
    ready: std::sync::mpsc::Sender<EResult<Format>>,
    quit_rx: pipewire::channel::Receiver<()>,
) {
    use pipewire as pw;
    use pw::{properties::properties, spa};
    use spa::param::format::{MediaSubtype, MediaType};
    use spa::param::format_utils;
    use spa::pod::Pod;

    let fail = |m: String| EngineError::new(ErrorCode::NoAudioDevice, m);
    pw::init();
    let mainloop = match pw::main_loop::MainLoopRc::new(None) {
        Ok(m) => m,
        Err(e) => return drop(ready.send(Err(fail(format!("PipeWire: {e}"))))),
    };
    let context = match pw::context::ContextRc::new(&mainloop, None) {
        Ok(c) => c,
        Err(e) => return drop(ready.send(Err(fail(format!("PipeWire context: {e}"))))),
    };
    let core = match context.connect_rc(None) {
        Ok(c) => c,
        Err(e) => return drop(ready.send(Err(fail(format!("PipeWire is not running: {e}"))))),
    };
    let mut props = properties! {
        *pw::keys::MEDIA_TYPE => "Audio",
        *pw::keys::MEDIA_CATEGORY => "Capture",
        *pw::keys::MEDIA_ROLE => cfg.role,
        *pw::keys::NODE_NAME => cfg.node_name,
        *pw::keys::APP_NAME => "Maprisma Chords",
    };
    // Without it the stream links to the default source (the microphone).
    if cfg.capture_sink {
        props.insert(*pw::keys::STREAM_CAPTURE_SINK, "true");
    }
    let stream = match pw::stream::StreamBox::new(&core, cfg.node_name, props) {
        Ok(s) => s,
        Err(e) => return drop(ready.send(Err(fail(format!("PipeWire stream: {e}"))))),
    };

    struct Ud {
        tx: Option<SyncSender<Vec<f32>>>,
        ready: Option<std::sync::mpsc::Sender<EResult<Format>>>,
        format: Option<Format>,
        ml: pw::main_loop::MainLoopRc,
    }
    impl Ud {
        /// Stop: fail the start, or end the recording (dropping `tx` makes
        /// the session see `source_ended`).
        fn end(&mut self, why: String) {
            if let Some(r) = self.ready.take() {
                let _ = r.send(Err(EngineError::new(ErrorCode::NoAudioDevice, why)));
            }
            self.tx = None;
            self.ml.quit();
        }
    }
    let ud = Ud { tx: Some(tx), ready: Some(ready.clone()), format: None, ml: mainloop.clone() };
    let ml = mainloop.clone();
    // PipeWire going away (restart, crash) ends the capture.
    let ml_core = mainloop.clone();
    let _core_listener = core
        .add_listener_local()
        .error(move |id, _seq, _res, _msg| {
            if id == pw::core::PW_ID_CORE {
                ml_core.quit();
            }
        })
        .register();
    let listener = stream
        .add_local_listener_with_user_data(ud)
        .state_changed(|_, ud, _old, new| match new {
            pw::stream::StreamState::Error(e) => ud.end(format!("PipeWire stream error: {e}")),
            pw::stream::StreamState::Unconnected => ud.end("PipeWire disconnected the stream".into()),
            _ => {}
        })
        .param_changed(|_, ud, id, param| {
            let Some(param) = param else { return };
            if id != pw::spa::param::ParamType::Format.as_raw() {
                return;
            }
            let Ok((mt, ms)) = format_utils::parse_format(param) else { return };
            if mt != MediaType::Audio || ms != MediaSubtype::Raw {
                return;
            }
            let mut info = spa::param::audio::AudioInfoRaw::new();
            if info.parse(param).is_err() {
                return;
            }
            let f = Format { rate: info.rate(), channels: info.channels() as usize };
            if info.format() != spa::param::audio::AudioFormat::F32LE {
                return ud.end(format!("PipeWire offered {:?}, not F32LE", info.format()));
            }
            if let Err(e) = validate_format(f) {
                return ud.end(e.message);
            }
            match ud.format {
                None => {
                    ud.format = Some(f);
                    if let Some(r) = ud.ready.take() {
                        let _ = r.send(Ok(f));
                    }
                }
                // A format change mid-recording ends it (the recorder keeps one format).
                Some(old) if old != f => ud.end("the capture format changed".into()),
                Some(_) => {}
            }
        })
        .process(|stream, ud| {
            let Some(mut buffer) = stream.dequeue_buffer() else { return };
            if ud.format.is_none() {
                return;
            }
            let Some(tx) = ud.tx.as_ref() else { return };
            let datas = buffer.datas_mut();
            let Some(data) = datas.first_mut() else { return };
            let size = data.chunk().size() as usize;
            let offset = data.chunk().offset() as usize;
            if let Some(bytes) = data.data() {
                let end = (offset + size).min(bytes.len());
                let bytes = &bytes[offset.min(end)..end];
                let block: Vec<f32> =
                    bytes.as_chunks::<4>().0.iter().map(|b| f32::from_le_bytes(*b)).collect();
                // Never block the PipeWire thread; drop a block if the
                // session thread is behind.
                let _ = tx.try_send(block);
            }
        })
        .register();
    let _listener = match listener {
        Ok(l) => l,
        Err(e) => return drop(ready.send(Err(fail(format!("PipeWire listener: {e}"))))),
    };

    let mut info = spa::param::audio::AudioInfoRaw::new();
    info.set_format(spa::param::audio::AudioFormat::F32LE);
    info.set_rate(PW_RATE);
    info.set_channels(cfg.channels);
    let mut pos = [0u32; spa::sys::SPA_AUDIO_MAX_CHANNELS as usize];
    if cfg.channels == 1 {
        pos[0] = spa::sys::SPA_AUDIO_CHANNEL_MONO;
    } else {
        pos[0] = spa::sys::SPA_AUDIO_CHANNEL_FL;
        pos[1] = spa::sys::SPA_AUDIO_CHANNEL_FR;
    }
    info.set_position(pos);
    let obj = pw::spa::pod::Object {
        type_: pw::spa::utils::SpaTypes::ObjectParamFormat.as_raw(),
        id: pw::spa::param::ParamType::EnumFormat.as_raw(),
        properties: info.into(),
    };
    let values: Vec<u8> = match pw::spa::pod::serialize::PodSerializer::serialize(
        std::io::Cursor::new(Vec::new()),
        &pw::spa::pod::Value::Object(obj),
    ) {
        Ok(v) => v.0.into_inner(),
        Err(e) => return drop(ready.send(Err(fail(format!("PipeWire format: {e:?}"))))),
    };
    let Some(pod) = Pod::from_bytes(&values) else {
        return drop(ready.send(Err(fail("PipeWire format pod".into()))));
    };
    let mut params = [pod];
    if let Err(e) = stream.connect(
        spa::utils::Direction::Input,
        None,
        pw::stream::StreamFlags::AUTOCONNECT | pw::stream::StreamFlags::MAP_BUFFERS,
        &mut params,
    ) {
        return drop(ready.send(Err(fail(format!("PipeWire connect: {e}")))));
    }
    let _quit = quit_rx.attach(mainloop.loop_(), move |_| ml.quit());
    mainloop.run();
    let _ = stream.disconnect();
}

#[cfg(target_os = "linux")]
impl Backend for PipeWireBackend {
    fn start(&mut self, tx: SyncSender<Vec<f32>>) -> EResult<Format> {
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        let (quit_tx, quit_rx) = pipewire::channel::channel::<()>();
        let cfg = self.stream;
        let th = std::thread::Builder::new()
            .name("pipewire".into())
            .spawn(move || pw_thread(cfg, tx, ready_tx, quit_rx))
            .map_err(|e| EngineError::new(ErrorCode::Internal, format!("thread: {e}")))?;
        self.quit = Some(quit_tx);
        self.thread = Some(th);
        match ready_rx.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok(f)) => Ok(f),
            Ok(Err(e)) => {
                self.stop();
                Err(e)
            }
            Err(_) => {
                self.stop();
                err(ErrorCode::NoAudioDevice, "PipeWire did not start the capture stream")
            }
        }
    }

    fn stop(&mut self) {
        if let Some(q) = self.quit.take() {
            let _ = q.send(());
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

#[cfg(target_os = "linux")]
impl Drop for PipeWireBackend {
    fn drop(&mut self) {
        self.stop();
    }
}

#[cfg(not(target_os = "linux"))]
pub struct PipeWireBackend;

#[cfg(not(target_os = "linux"))]
impl PipeWireBackend {
    pub fn new() -> Self {
        PipeWireBackend
    }

    pub fn microphone() -> Self {
        PipeWireBackend
    }

    pub fn with_stream(_stream: PwStream) -> Self {
        PipeWireBackend
    }
}

#[cfg(not(target_os = "linux"))]
impl Backend for PipeWireBackend {
    fn start(&mut self, _tx: SyncSender<Vec<f32>>) -> EResult<Format> {
        err(ErrorCode::NoAudioDevice, "Audio capture requires Linux PipeWire")
    }

    fn stop(&mut self) {}
}

// ---------------------------------------------------------------- WAV file

/// Header of a 16-bit PCM WAV file with `samples` interleaved samples.
fn wav_header(samples: usize, channels: usize, rate: u32) -> EResult<[u8; 44]> {
    let data_len = u32::try_from(samples * 2)
        .ok()
        .filter(|n| *n <= u32::MAX - 36)
        .ok_or_else(|| EngineError::new(ErrorCode::TooLong, "the recording is too large for a WAV file"))?;
    let ch = channels as u16;
    let mut b = [0u8; 44];
    let mut at = 0;
    let mut put = |x: &[u8]| {
        b[at..at + x.len()].copy_from_slice(x);
        at += x.len();
    };
    put(b"RIFF");
    put(&(36 + data_len).to_le_bytes());
    put(b"WAVEfmt ");
    put(&16u32.to_le_bytes());
    put(&1u16.to_le_bytes());
    put(&ch.to_le_bytes());
    put(&rate.to_le_bytes());
    put(&(rate * ch as u32 * 2).to_le_bytes());
    put(&(ch * 2).to_le_bytes());
    put(&16u16.to_le_bytes());
    put(b"data");
    put(&data_len.to_le_bytes());
    Ok(b)
}

/// Samples converted and written per step (and between two `cancel` checks).
const WAV_STEP: usize = 1 << 18;

/// Write `dir/audio.wav` as 16-bit PCM into a fresh temporary file
/// (O_EXCL | O_NOFOLLOW, mode 0600) next to it, streamed in pieces (no
/// second copy of the recording in memory) with `cancel` checked between
/// them. The returned [`PendingFile`] becomes `audio.wav` only on
/// [`PendingFile::commit`] (rename, which replaces a symlink at the target
/// and never follows it); dropped, it is removed. `dir` itself must be a
/// real directory, not a symlink.
pub fn write_wav_pending(
    dir: &Path,
    samples: &[f32],
    channels: usize,
    rate: u32,
    cancel: &std::sync::atomic::AtomicBool,
) -> EResult<crate::fsutil::PendingFile> {
    use std::io::Write;
    use std::sync::atomic::Ordering;
    let dir = &crate::fsutil::clean_dir(dir)?;
    crate::fsutil::check_real_dir(dir)?;
    let header = wav_header(samples.len(), channels, rate)?;
    let (file, pending) = crate::fsutil::PendingFile::create(&dir.join(AUDIO_FILE))?;
    let werr = |e: std::io::Error| EngineError::new(ErrorCode::Io, format!("write error: {e}"));
    let mut w = std::io::BufWriter::with_capacity(1 << 20, file);
    w.write_all(&header).map_err(werr)?;
    let mut buf: Vec<u8> = Vec::with_capacity(WAV_STEP * 2);
    for part in samples.chunks(WAV_STEP) {
        if cancel.load(Ordering::Relaxed) {
            return err(ErrorCode::Cancelled, "cancelled");
        }
        buf.clear();
        for s in part {
            let v = (s.clamp(-1.0, 1.0) * 32767.0).round() as i16;
            buf.extend_from_slice(&v.to_le_bytes());
        }
        w.write_all(&buf).map_err(werr)?;
    }
    let file = w.into_inner().map_err(|e| werr(e.into_error()))?;
    file.sync_all().map_err(werr)?;
    Ok(pending)
}

/// Write `dir/audio.wav` atomically (see [`write_wav_pending`]).
#[cfg(test)]
pub fn write_wav(dir: &Path, samples: &[f32], channels: usize, rate: u32) -> EResult<std::path::PathBuf> {
    write_wav_pending(dir, samples, channels, rate, &Default::default())?.commit()
}

// ---------------------------------------------------------------- session

/// Control messages for a running session.
pub enum Ctl {
    /// Stop, save, load as track; the session answers with this id.
    Stop(serde_json::Value),
    Cancel(serde_json::Value),
}

/// What the session reports to the engine.
pub trait SessionSink: Send {
    fn level(&self, seconds: f64, rms: f32, silent: bool);
    fn auto_stopped(&self, reason: StopReason, seconds: f64);
    /// Recording ended with `Stop`: the trimmed PCM (or an error).
    fn finished(&self, id: serde_json::Value, result: EResult<(Vec<f32>, Format)>);
    fn cancelled(&self, id: serde_json::Value);
}

/// Run one capture session until `Stop` or `Cancel` (blocking; call on its
/// own thread). `blocks` is the receiving end the backend writes to.
pub fn run_session(
    mut backend: Box<dyn Backend>,
    blocks: Receiver<Vec<f32>>,
    format: Format,
    max_seconds: f64,
    stop_on_silence: bool,
    ctl: &Receiver<Ctl>,
    sink: &dyn SessionSink,
) {
    let mut rec = Recorder::new(format.rate, format.channels, max_seconds, stop_on_silence);
    let mut backend_running = true;
    loop {
        // Control first, so Stop/Cancel are never starved by data.
        match ctl.try_recv() {
            Ok(Ctl::Stop(id)) => {
                if backend_running {
                    backend.stop();
                }
                // Take what is still queued.
                while let Ok(b) = blocks.try_recv() {
                    rec.push(&b);
                }
                sink.finished(id, rec.finish().map(|pcm| (pcm, format)));
                return;
            }
            Ok(Ctl::Cancel(id)) => {
                if backend_running {
                    backend.stop();
                }
                sink.cancelled(id);
                return;
            }
            Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                backend.stop();
                return;
            }
            Err(std::sync::mpsc::TryRecvError::Empty) => {}
        }
        if !backend_running {
            std::thread::sleep(Duration::from_millis(20));
            continue;
        }
        match blocks.recv_timeout(Duration::from_millis(20)) {
            Ok(b) => {
                for e in rec.push(&b) {
                    match e {
                        RecEvent::Level { seconds, rms, silent } => sink.level(seconds, rms, silent),
                        RecEvent::Stop(reason) => {
                            backend.stop();
                            backend_running = false;
                            sink.auto_stopped(reason, rec.seconds());
                        }
                    }
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                backend_running = false;
                rec.stop(StopReason::SourceEnded);
                sink.auto_stopped(StopReason::SourceEnded, rec.seconds());
            }
        }
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::sync::{Arc, Mutex};

    fn tone(secs: f64, rate: u32, amp: f32) -> Vec<f32> {
        (0..(secs * rate as f64) as usize)
            .flat_map(|i| {
                let v = amp * (2.0 * std::f32::consts::PI * 440.0 * i as f32 / rate as f32).sin();
                [v, v]
            })
            .collect()
    }

    #[test]
    fn levels_come_five_times_a_second() {
        let mut r = Recorder::new(1000, 2, 60.0, true);
        let ev = r.push(&tone(2.0, 1000, 0.5));
        let levels: Vec<_> = ev.iter().filter(|e| matches!(e, RecEvent::Level { .. })).collect();
        assert_eq!(levels.len(), 10);
        if let RecEvent::Level { rms, silent, seconds } = levels[0] {
            assert!((rms - 0.3535).abs() < 0.02, "rms {rms}");
            assert!(!silent);
            assert!((seconds - 0.2).abs() < 1e-9);
        }
    }

    #[test]
    fn stops_after_ten_seconds_of_silence_following_sound() {
        let rate = 1000;
        let mut r = Recorder::new(rate, 2, 900.0, true);
        // Leading silence never stops the recording.
        let ev = r.push(&tone(15.0, rate, 0.0));
        assert!(!ev.iter().any(|e| matches!(e, RecEvent::Stop(_))));
        r.push(&tone(3.0, rate, 0.5));
        let ev = r.push(&tone(12.0, rate, 0.0));
        assert!(ev.contains(&RecEvent::Stop(StopReason::Silence)));
        assert!((r.seconds() - 28.0).abs() < 0.25, "stopped at {}", r.seconds());
        let pcm = r.finish().unwrap();
        // Trimmed to 0.5 s lead + 3 s sound + 1 s tail.
        let secs = pcm.len() as f64 / 2.0 / rate as f64;
        assert!((secs - 4.5).abs() < 0.25, "trimmed {secs}");
    }

    #[test]
    fn silence_stop_can_be_switched_off() {
        let mut r = Recorder::new(1000, 2, 900.0, false);
        r.push(&tone(1.0, 1000, 0.5));
        let ev = r.push(&tone(20.0, 1000, 0.0));
        assert!(!ev.iter().any(|e| matches!(e, RecEvent::Stop(_))));
    }

    #[test]
    fn stops_at_max_seconds() {
        let mut r = Recorder::new(1000, 2, 5.0, true);
        let ev = r.push(&tone(8.0, 1000, 0.5));
        assert!(ev.contains(&RecEvent::Stop(StopReason::MaxSeconds)));
        assert_eq!(r.frames(), 5000);
        // max_seconds is capped at MAX_CAPTURE_SECONDS (7200 s).
        assert_eq!(Recorder::new(10, 1, 9000.0, true).max_frames, 72000);
    }

    #[test]
    fn non_finite_capture_samples_are_sanitized() {
        let mut r = Recorder::new(1000, 2, 60.0, true);
        let mut b = tone(1.0, 1000, 0.5);
        b[10] = f32::NAN;
        b[11] = f32::INFINITY;
        r.push(&b);
        assert!(r.finish().unwrap().iter().all(|v| v.is_finite()));
    }

    #[test]
    fn nothing_heard_is_an_error() {
        let mut r = Recorder::new(1000, 2, 60.0, true);
        r.push(&tone(3.0, 1000, 0.0));
        assert_eq!(r.finish().unwrap_err().code, ErrorCode::NothingCaptured);
    }

    /// agy M5: a cancel while the WAV is written stops it and leaves no file
    /// (not even the temporary one); uncommitted, nothing becomes audio.wav.
    #[test]
    fn cancelled_or_uncommitted_wav_leaves_nothing() {
        let dir = crate::decode::tests::temp_dir("wav-cancel");
        let pcm = tone(2.0, 48000, 0.5);
        let cancel = std::sync::atomic::AtomicBool::new(true);
        let e = write_wav_pending(&dir, &pcm, 2, 48000, &cancel).err().unwrap();
        assert_eq!(e.code, ErrorCode::Cancelled);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
        let pending = write_wav_pending(&dir, &pcm, 2, 48000, &Default::default()).unwrap();
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);
        assert!(!dir.join(AUDIO_FILE).exists());
        drop(pending);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
        // The streamed file equals the old one-buffer format, header included.
        let p = write_wav(&dir, &pcm, 2, 48000).unwrap();
        let bytes = std::fs::read(&p).unwrap();
        assert_eq!(bytes.len(), 44 + pcm.len() * 2);
        assert_eq!(&bytes[..44], &wav_header(pcm.len(), 2, 48000).unwrap());
        assert_eq!(&bytes[40..44], &((pcm.len() * 2) as u32).to_le_bytes());
        let v = (pcm[1234].clamp(-1.0, 1.0) * 32767.0).round() as i16;
        assert_eq!(&bytes[44 + 2 * 1234..44 + 2 * 1235], &v.to_le_bytes());
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn wav_is_written_atomically_and_decodes() {
        let dir = crate::decode::tests::temp_dir("wav");
        let pcm = tone(1.0, 48000, 0.5);
        let p = write_wav(&dir, &pcm, 2, 48000).unwrap();
        assert_eq!(p, dir.join(AUDIO_FILE));
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&p).unwrap().permissions().mode() & 0o777, 0o600);
        let d = crate::decode::decode_file(&p, &Default::default(), &mut |_| {}).unwrap();
        assert_eq!((d.sample_rate, d.channels, d.frames()), (48000, 2, 48000));
        assert!((d.samples[2 * 100] - pcm[2 * 100]).abs() < 1e-3);
        // No temp files left behind.
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1);
        // A symlink at the target is replaced, not followed.
        let victim = dir.join("victim.txt");
        std::fs::write(&victim, b"keep").unwrap();
        std::fs::remove_file(&p).unwrap();
        std::os::unix::fs::symlink(&victim, &p).unwrap();
        write_wav(&dir, &pcm, 2, 48000).unwrap();
        assert_eq!(std::fs::read(&victim).unwrap(), b"keep");
        assert!(!std::fs::symlink_metadata(&p).unwrap().file_type().is_symlink());
        // A symlinked directory is refused.
        let link = dir.join("linkdir");
        std::os::unix::fs::symlink(&dir, &link).unwrap();
        assert_eq!(write_wav(&link, &pcm, 2, 48000).unwrap_err().code, ErrorCode::Io);
        std::fs::remove_dir_all(dir).ok();
    }

    /// Synthetic backend: plays a script of blocks from a thread.
    pub struct FakeBackend {
        pub script: Vec<Vec<f32>>,
        pub format: Format,
        pub pace: Duration,
        stop: Arc<std::sync::atomic::AtomicBool>,
        th: Option<std::thread::JoinHandle<()>>,
    }

    impl FakeBackend {
        pub fn new(script: Vec<Vec<f32>>, format: Format, pace: Duration) -> Self {
            FakeBackend { script, format, pace, stop: Default::default(), th: None }
        }
    }

    impl Backend for FakeBackend {
        fn start(&mut self, tx: SyncSender<Vec<f32>>) -> EResult<Format> {
            let script = std::mem::take(&mut self.script);
            let (stop, pace) = (self.stop.clone(), self.pace);
            self.th = Some(std::thread::spawn(move || {
                for b in script {
                    if stop.load(std::sync::atomic::Ordering::Relaxed) {
                        return;
                    }
                    if tx.send(b).is_err() {
                        return;
                    }
                    std::thread::sleep(pace);
                }
            }));
            Ok(self.format)
        }
        fn stop(&mut self) {
            self.stop.store(true, std::sync::atomic::Ordering::Relaxed);
            if let Some(t) = self.th.take() {
                let _ = t.join();
            }
        }
    }

    #[derive(Default)]
    struct Log(Mutex<Vec<String>>, Mutex<Option<usize>>);
    impl SessionSink for Log {
        fn level(&self, _: f64, _: f32, silent: bool) {
            self.0.lock().unwrap().push(format!("level {silent}"));
        }
        fn auto_stopped(&self, r: StopReason, _: f64) {
            self.0.lock().unwrap().push(format!("auto {}", r.as_str()));
        }
        fn finished(&self, _: serde_json::Value, r: EResult<(Vec<f32>, Format)>) {
            *self.1.lock().unwrap() = r.ok().map(|(p, _)| p.len());
            self.0.lock().unwrap().push("finished".into());
        }
        fn cancelled(&self, _: serde_json::Value) {
            self.0.lock().unwrap().push("cancelled".into());
        }
    }

    #[test]
    fn session_auto_stops_then_saves_on_stop() {
        let f = Format { rate: 1000, channels: 2 };
        let mut script = vec![tone(2.0, 1000, 0.5)];
        script.extend((0..12).map(|_| tone(1.0, 1000, 0.0)));
        let mut be = Box::new(FakeBackend::new(script, f, Duration::from_millis(1)));
        let (tx, rx) = mpsc::sync_channel(64);
        be.start(tx).unwrap();
        let (ctl_tx, ctl_rx) = mpsc::channel();
        let log = Arc::new(Log::default());
        let l2 = log.clone();
        let th = std::thread::spawn(move || run_session(be, rx, f, 900.0, true, &ctl_rx, &*l2));
        let t0 = std::time::Instant::now();
        while !log.0.lock().unwrap().iter().any(|s| s.starts_with("auto")) {
            assert!(t0.elapsed() < Duration::from_secs(10));
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(log.0.lock().unwrap().contains(&"auto silence".to_string()));
        ctl_tx.send(Ctl::Stop(serde_json::json!(1))).unwrap();
        th.join().unwrap();
        // 0.5 s lead is not available (sound starts at 0) → 2 s + 1 s tail.
        assert_eq!(*log.1.lock().unwrap(), Some(3000 * 2));
    }

    #[test]
    fn session_cancel_discards() {
        let f = Format { rate: 1000, channels: 2 };
        let script: Vec<Vec<f32>> = (0..1000).map(|_| tone(0.1, 1000, 0.5)).collect();
        let mut be = Box::new(FakeBackend::new(script, f, Duration::from_millis(2)));
        let (tx, rx) = mpsc::sync_channel(64);
        be.start(tx).unwrap();
        let (ctl_tx, ctl_rx) = mpsc::channel();
        let log = Arc::new(Log::default());
        let l2 = log.clone();
        let th = std::thread::spawn(move || run_session(be, rx, f, 900.0, true, &ctl_rx, &*l2));
        std::thread::sleep(Duration::from_millis(50));
        ctl_tx.send(Ctl::Cancel(serde_json::json!(2))).unwrap();
        th.join().unwrap();
        assert!(log.0.lock().unwrap().contains(&"cancelled".to_string()));
        assert_eq!(*log.1.lock().unwrap(), None);
    }
}
