//! Command dispatch. The stdin loop calls [`Engine::handle_line`], which never
//! blocks: load/analyse run on job threads, playback on the player thread.

use crate::analysis;
use crate::capture::{self, Backend, Ctl, Format, SessionSink, StopReason};
use crate::decode::{self, ANALYSIS_RATE, FORMATS};
use crate::mixer;
use crate::player::{self, MAX_SPEED, MIN_SPEED, PlayAudio, PlayerHandle, PlayerMsg};
use crate::protocol::{EResult, EngineError, ErrorCode, Out, Request, err, event, parse_request};
use crate::rhythm::{self, PreviewHit, RhythmConfig, RhythmDeviceFactory, RhythmHandle, RhythmMsg, RhythmUpdate};
use crate::tone::{self, Instrument, ToneDeviceFactory, ToneHandle, ToneMsg, ToneRequest};
use crate::tuner::{self, Reading, TunerSink, TunerStop};
use crate::youtube;
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::time::Instant;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");

static NEXT_TRACK_ID: AtomicU64 = AtomicU64::new(1);
static NEXT_TUNER_GEN: AtomicU64 = AtomicU64::new(1);

/// Makes a capture source (Listen: desktop monitor; tuner: microphone).
pub type BackendFactory = Arc<dyn Fn() -> Box<dyn Backend> + Send + Sync>;

/// The audio devices the engine opens (tests swap in synthetic ones).
pub struct Devices {
    pub capture: BackendFactory,
    pub tuner: BackendFactory,
    pub tone: ToneDeviceFactory,
    pub rhythm: RhythmDeviceFactory,
}

impl Devices {
    /// PipeWire desktop monitor, PipeWire microphone, cpal outputs.
    pub fn real() -> Self {
        Devices {
            capture: Arc::new(|| Box::new(capture::PipeWireBackend::new()) as Box<dyn Backend>),
            tuner: Arc::new(|| Box::new(capture::PipeWireBackend::microphone()) as Box<dyn Backend>),
            tone: tone::cpal_device_factory(),
            rhythm: rhythm::cpal_device_factory(),
        }
    }
}

/// A running tuner: its control channel and thread.
struct TunerSession {
    serial: u64,
    ctl: Sender<()>,
    thread: Option<std::thread::JoinHandle<()>>,
}

/// The loaded track.
pub struct Track {
    pub id: u64,
    pub mono: Vec<f32>,
    /// Original interleaved PCM shared zero-copy with the player (used for 32 kHz tagging,
    /// stereo pan azimuth in dual-guitar separation, and real-time channel muting).
    pub pcm: Arc<Vec<f32>>,
    pub duration: f64,
    pub sample_rate: u32,
    pub channels: usize,
    pub audio_path: PathBuf,
    pub title: Option<String>,
    /// Local files only: the file's genre tag (at most 80 characters), for the Library's style.
    pub genre: Option<String>,
    /// YouTube only: true when `audio.m4a` already existed (no download).
    pub reused: Option<bool>,
    /// `"capture"` for a Listen recording.
    pub source: Option<&'static str>,
    pub analysis: Mutex<Option<Value>>,
    /// Lazily computed EfficientAT neural instrument tagger track (shared across analyse/melody/band).
    pub tag: Mutex<Option<Arc<analysis::tagger::TagTrack>>>,
}

impl Track {
    /// Compute (once per track) or return the cached neural instrument tagger track.
    /// Skipped for tiny synthetic clips (< 12 s) so unit tests stay fast and deterministic.
    pub fn get_or_compute_tag(&self, cancel: &AtomicBool) -> Option<Arc<analysis::tagger::TagTrack>> {
        self.get_or_compute_tag_metered(cancel, &analysis::Meter::default())
    }

    /// [`Track::get_or_compute_tag`] that reports the tagging progress in `meter`.
    pub fn get_or_compute_tag_metered(
        &self,
        cancel: &AtomicBool,
        meter: &analysis::Meter,
    ) -> Option<Arc<analysis::tagger::TagTrack>> {
        if self.duration < 12.0 || cancel.load(Ordering::Relaxed) {
            return None;
        }
        if let Some(cached) = self.tag.lock().unwrap_or_else(|p| p.into_inner()).clone() {
            return Some(cached);
        }
        let mono_full = decode::to_mono(&self.pcm, self.channels);
        meter.set(0.1);
        let computed =
            analysis::tagger::tag_audio_metered(&mono_full, self.sample_rate, cancel, meter).map(Arc::new);
        if let Some(ref t) = computed {
            *self.tag.lock().unwrap_or_else(|p| p.into_inner()) = Some(t.clone());
        }
        computed
    }
}

struct Job {
    cancel: Arc<AtomicBool>,
}

pub enum Control {
    Continue,
    Quit,
}

pub struct Engine {
    out: Out,
    player: PlayerHandle,
    track: Arc<Mutex<Option<Arc<Track>>>>,
    job: Arc<Mutex<Option<Arc<Job>>>>,
    capture: Arc<Mutex<Option<CapState>>>,
    /// Job slot reserved by `capture_stop` for saving (see CaptureSink).
    capture_job: Arc<Mutex<Option<Arc<Job>>>>,
    /// Monotonic sequence + cancellation token for `set_mix` so stale/cross-track mixes never land.
    mix_seq: Arc<AtomicU64>,
    mix_cancel: Arc<Mutex<Option<Arc<AtomicBool>>>>,
    backend: BackendFactory,
    tuner: Arc<Mutex<Option<TunerSession>>>,
    tuner_backend: BackendFactory,
    tone: ToneHandle,
    rhythm: RhythmHandle,
}

/// Share of a stage's progress taken by the first tagging of a track.
const TAG_SHARE: f64 = 0.15;

/// The track's instrument tags for a job, with progress: a first tagging
/// run (≥ 12 s, nothing cached; ~1 s per 3 minutes of audio) reports into
/// the first [`TAG_SHARE`] of the stage, and the returned offset maps the
/// analysis' own 0…1 onto the rest, so `progress` never stalls or goes back.
///
/// A cancel during (or right after) the tagging answers `cancelled` here,
/// before the stage reports its first progress or starts its threads.
fn tag_for_job(
    track: &Track,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<(Option<Arc<analysis::tagger::TagTrack>>, f64)> {
    let (tag, base) = tag_for_job_inner(track, cancel, progress);
    if cancel.load(Ordering::SeqCst) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    Ok((tag, base))
}

fn tag_for_job_inner(
    track: &Track,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> (Option<Arc<analysis::tagger::TagTrack>>, f64) {
    let cached = track.tag.lock().unwrap_or_else(|p| p.into_inner()).is_some();
    if track.duration < 12.0 || cached {
        return (track.get_or_compute_tag(cancel), 0.0);
    }
    let meter = analysis::Meter::default();
    let tag = std::thread::scope(|sc| {
        let h = sc.spawn(|| track.get_or_compute_tag_metered(cancel, &meter));
        while !h.is_finished() {
            progress(TAG_SHARE * meter.get());
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        h.join().unwrap_or_else(|p| std::panic::resume_unwind(p))
    });
    (tag, TAG_SHARE)
}

/// Most entries in a `beats`, `chords` or `sections` list (request or cached
/// analysis). The tracker allows up to 240 BPM, so a 120-minute track has up
/// to 28 800 beats (chord spans and sections are at most one per beat); the
/// old 5 000 refused the backfill of a 60–120 minute track and dropped its
/// cached chords. The 2 MiB request line bounds the bytes anyway.
const MAX_LIST_ENTRIES: usize = 40_000;

/// Beats per bar of an analysis `time_signature` (`"5/4"` → 5); `None` when
/// missing or outside the detected range (2…12).
fn beats_per_bar_of(v: &Value) -> Option<usize> {
    let (n, _) = v.as_str()?.split_once('/')?;
    n.trim().parse::<usize>().ok().filter(|n| (2..=12).contains(n))
}

/// Throttled `progress` events for one stage.
fn progress_sender(out: Out, stage: &'static str) -> impl FnMut(f64) {
    let mut last = -1.0f64;
    let mut last_t = Instant::now();
    move |f: f64| {
        // Never backwards (a YouTube client fallback restarts its download
        // at 0); a NaN keeps the last value.
        let f = f.clamp(0.0, 1.0).max(last).max(0.0);
        if f >= 1.0 && last >= 1.0 {
            return;
        }
        if f - last >= 0.01 || f >= 1.0 || last_t.elapsed().as_millis() >= 250 {
            last = f;
            last_t = Instant::now();
            out.send(event("progress", json!({"stage": stage, "fraction": (f * 1000.0).round() / 1000.0})));
        }
    }
}

impl Engine {
    pub fn new(out: Out) -> Self {
        Self::with_devices(out, Devices::real())
    }

    /// Engine with a custom capture source (tests feed synthetic frames).
    #[cfg(test)]
    pub fn with_backend(out: Out, backend: BackendFactory) -> Self {
        Self::with_devices(out, Devices { capture: backend, ..Devices::real() })
    }

    pub fn with_devices(out: Out, devices: Devices) -> Self {
        let player = player::spawn(out.clone());
        let tone = tone::spawn(out.clone(), devices.tone);
        let rhythm = rhythm::spawn(out.clone(), devices.rhythm);
        Engine {
            out,
            player,
            track: Arc::new(Mutex::new(None)),
            job: Arc::new(Mutex::new(None)),
            capture: Arc::new(Mutex::new(None)),
            capture_job: Arc::new(Mutex::new(None)),
            mix_seq: Arc::new(AtomicU64::new(0)),
            mix_cancel: Arc::new(Mutex::new(None)),
            backend: devices.capture,
            tuner: Arc::new(Mutex::new(None)),
            tuner_backend: devices.tuner,
            tone,
            rhythm,
        }
    }

    fn capturing(&self) -> bool {
        self.capture.lock().unwrap_or_else(|p| p.into_inner()).is_some()
    }

    fn tuning(&self) -> bool {
        self.tuner.lock().unwrap_or_else(|p| p.into_inner()).is_some()
    }

    /// Stop the tuner, the reference tone and the rhythm and join their
    /// threads (`quit`, stdin EOF; idempotent).
    pub fn shutdown(&self) {
        self.stop_tuner();
        self.tone.shutdown();
        self.rhythm.shutdown();
    }

    pub fn handle_line(&self, line: &str) -> Control {
        if line.trim().is_empty() {
            return Control::Continue;
        }
        let req = match parse_request(line) {
            Ok(r) => r,
            Err(reply) => {
                self.out.send(reply);
                return Control::Continue;
            }
        };
        match req.cmd.as_str() {
            "hello" => self.out.reply(
                &req.id,
                Ok(json!({"version": VERSION, "formats": FORMATS, "youtube": true})),
            ),
            "load" => {
                if let Err(e) = self.start_load(&req) {
                    self.out.reply(&req.id, Err(e));
                }
            }
            "melody" => {
                if let Err(e) = self.start_melody(&req) {
                    self.out.reply(&req.id, Err(e));
                }
            }
            "band" => {
                if let Err(e) = self.start_band(&req) {
                    self.out.reply(&req.id, Err(e));
                }
            }
            "analyse" | "analyze" => {
                if let Err(e) = self.start_analyse(&req) {
                    self.out.reply(&req.id, Err(e));
                }
            }
            "play" if self.capturing() => self.out.reply(
                &req.id,
                err(ErrorCode::Busy, "a capture is running; stop it before playing"),
            ),
            "play" => {
                // The song replaces a reference tone and the rhythm trainer.
                self.tone.send(ToneMsg::Stop(None));
                self.rhythm.send(RhythmMsg::Stop(None));
                self.player.send(PlayerMsg::Play(req.id))
            }
            "rhythm_start" => match RhythmConfig::from_params(&req.params) {
                Ok(_) if self.capturing() => self.out.reply(
                    &req.id,
                    err(ErrorCode::Busy, "a capture is running; stop it before starting the rhythm"),
                ),
                Ok(cfg) => {
                    // The rhythm replaces the song, a reference tone and the tuner.
                    self.player.send(PlayerMsg::PauseQuiet);
                    self.tone.send(ToneMsg::Stop(None));
                    self.stop_tuner();
                    self.rhythm.send(RhythmMsg::Start(req.id, cfg));
                }
                Err(e) => self.out.reply(&req.id, Err(e)),
            },
            "rhythm_update" => match RhythmUpdate::from_params(&req.params) {
                Ok(u) => self.rhythm.send(RhythmMsg::Update(req.id, u)),
                Err(e) => self.out.reply(&req.id, Err(e)),
            },
            "rhythm_stop" => self.rhythm.send(RhythmMsg::Stop(Some(req.id))),
            "rhythm_preview_hit" => match PreviewHit::from_params(&req.params) {
                Ok(_) if self.capturing() => self.out.reply(
                    &req.id,
                    err(ErrorCode::Busy, "a capture is running; stop it before previewing a sound"),
                ),
                Ok(p) => self.rhythm.send(RhythmMsg::Preview(req.id, p)),
                Err(e) => self.out.reply(&req.id, Err(e)),
            },
            "tuner_start" => {
                if let Err(e) = self.start_tuner(&req) {
                    self.out.reply(&req.id, Err(e));
                }
            }
            "tuner_stop" => {
                let stopped = self.stop_tuner();
                self.out.reply(&req.id, Ok(json!({"stopped": stopped})));
            }
            "play_tone" => match Self::tone_params(&req) {
                Ok(_) if self.capturing() => self.out.reply(
                    &req.id,
                    err(ErrorCode::Busy, "a capture is running; stop it before playing a tone"),
                ),
                Ok(r) => self.tone.send(ToneMsg::Play(req.id, r)),
                Err(e) => self.out.reply(&req.id, Err(e)),
            },
            "stop_tone" => self.tone.send(ToneMsg::Stop(Some(req.id))),
            "capture_start" => {
                if let Err(e) = self.start_capture(&req) {
                    self.out.reply(&req.id, Err(e));
                }
            }
            "capture_stop" | "capture_cancel" => {
                if let Err(e) = self.capture_ctl(&req) {
                    self.out.reply(&req.id, Err(e));
                }
            }
            "pause" => self.player.send(PlayerMsg::Pause(req.id)),
            "seek" => match req.f64_param("position") {
                Ok(Some(p)) => self.player.send(PlayerMsg::Seek(req.id, p)),
                Ok(None) => self.out.reply(&req.id, err(ErrorCode::BadRequest, "seek needs `position`")),
                Err(e) => self.out.reply(&req.id, Err(e)),
            },
            "speed" => match req.f64_param("factor") {
                Ok(Some(f)) if (MIN_SPEED - 1e-9..=MAX_SPEED + 1e-9).contains(&f) => {
                    self.player.send(PlayerMsg::Speed(req.id, f.clamp(MIN_SPEED, MAX_SPEED)))
                }
                Ok(_) => self.out.reply(
                    &req.id,
                    err(ErrorCode::BadRequest, "speed needs `factor` between 0.4 and 1.2"),
                ),
                Err(e) => self.out.reply(&req.id, Err(e)),
            },
            "loop" => match Self::loop_params(&req) {
                Ok(ab) => self.player.send(PlayerMsg::Loop(req.id, ab)),
                Err(e) => self.out.reply(&req.id, Err(e)),
            },
            "set_mix" => {
                if let Err(e) = self.handle_set_mix(&req) {
                    self.out.reply(&req.id, Err(e));
                }
            }
            "stems_status" => {
                let track = self.track.lock().unwrap_or_else(|p| p.into_inner()).clone();
                let stems = track.as_ref().map(|t| mixer::available_stems(&t.audio_path)).unwrap_or_default();
                self.out.reply(&req.id, Ok(json!({
                    "available": stems.len() >= 4,
                    "stems": stems,
                })));
            }
            "youtube_search" => {
                if let Err(e) = self.handle_youtube_search(&req) {
                    self.out.reply(&req.id, Err(e));
                }
            }
            "cancel" => {
                // Set under the slot lock so a finishing job sees it (finish_job).
                let running = {
                    let slot = self.job.lock().unwrap_or_else(|p| p.into_inner());
                    if let Some(j) = slot.as_ref() {
                        j.cancel.store(true, Ordering::SeqCst);
                    }
                    slot.is_some()
                };
                self.out.reply(&req.id, Ok(json!({"cancelled": running})));
            }
            "quit" => {
                self.shutdown();
                self.out.reply(&req.id, Ok(json!({})));
                self.player.send(PlayerMsg::Shutdown);
                return Control::Quit;
            }
            other => self.out.reply(
                &req.id,
                err(ErrorCode::UnknownCmd, format!("unknown command `{other}`")),
            ),
        }
        Control::Continue
    }

    /// `{a, b}` → loop; both missing / null, or `"loop": null` → clear.
    fn loop_params(req: &Request) -> EResult<Option<(f64, f64)>> {
        let (a, b) = (req.f64_param("a")?, req.f64_param("b")?);
        match (a, b) {
            (Some(a), Some(b)) if b > a => Ok(Some((a, b))),
            (Some(_), Some(_)) => err(ErrorCode::BadRequest, "loop needs b > a"),
            (None, None) => Ok(None),
            _ => err(ErrorCode::BadRequest, "loop needs both `a` and `b`, or neither"),
        }
    }

    /// `play_tone` parameters: `hz` (25…2000), `instrument` (default
    /// guitar), `duration` (0.2…5 s, default 2.2).
    fn tone_params(req: &Request) -> EResult<ToneRequest> {
        let hz = match req.f64_param("hz")? {
            Some(h) if (tone::MIN_HZ..=tone::MAX_HZ).contains(&h) => h,
            Some(_) => return err(ErrorCode::BadRequest, "`hz` must be in 25..2000"),
            None => return err(ErrorCode::BadRequest, "play_tone needs `hz`"),
        };
        let instrument = match req.str_param("instrument")? {
            None => Instrument::Guitar,
            Some(s) => Instrument::parse(s).ok_or_else(|| {
                EngineError::new(ErrorCode::BadRequest, "`instrument` must be \"guitar\", \"violin\" or \"bass\"")
            })?,
        };
        let duration = req.f64_param("duration")?.unwrap_or(tone::DEFAULT_DURATION);
        if !(tone::MIN_DURATION..=tone::MAX_DURATION).contains(&duration) {
            return err(ErrorCode::BadRequest, "`duration` must be in 0.2..5 seconds");
        }
        Ok(ToneRequest { hz, instrument, duration })
    }

    /// `tuner_start`: pause the song, then open the microphone on a tuner
    /// thread that answers the request and sends `tuner` events.
    fn start_tuner(&self, req: &Request) -> EResult<()> {
        let a4_hz = req.f64_param("a4_hz")?.unwrap_or(tuner::DEFAULT_A4_HZ);
        if !(tuner::MIN_A4_HZ..=tuner::MAX_A4_HZ).contains(&a4_hz) {
            return err(ErrorCode::BadRequest, "`a4_hz` must be in 415..466");
        }
        let min_hz = req.f64_param("min_hz")?.unwrap_or(tuner::MIN_HZ);
        let max_hz = req.f64_param("max_hz")?.unwrap_or(tuner::MAX_HZ);
        if !(tuner::MIN_HZ..=tuner::MAX_HZ).contains(&min_hz)
            || !(tuner::MIN_HZ..=tuner::MAX_HZ).contains(&max_hz)
            || min_hz + 1.0 > max_hz
        {
            return err(ErrorCode::BadRequest, "`min_hz` and `max_hz` must be in 28..1400 with min_hz < max_hz");
        }
        if self.capturing() {
            return err(ErrorCode::Busy, "a capture is running; stop it before tuning");
        }
        let serial = NEXT_TUNER_GEN.fetch_add(1, Ordering::Relaxed);
        let (ctl_tx, ctl_rx) = mpsc::channel();
        {
            let mut slot = self.tuner.lock().unwrap_or_else(|p| p.into_inner());
            if slot.is_some() {
                return err(ErrorCode::Busy, "the tuner is already running");
            }
            *slot = Some(TunerSession { serial, ctl: ctl_tx, thread: None });
        }
        // The microphone should hear the instrument, not the song or the rhythm.
        self.player.send(PlayerMsg::PauseQuiet);
        self.rhythm.send(RhythmMsg::Stop(None));
        let sink = TunerEvents { out: self.out.clone(), slot: self.tuner.clone(), serial };
        let (factory, id) = (self.tuner_backend.clone(), req.id.clone());
        let spawned = std::thread::Builder::new().name("tuner".into()).spawn(move || {
            let replied = AtomicBool::new(false);
            let run = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let mut backend = factory();
                // ~1.4 s of 48 kHz blocks of 1024 frames.
                let (tx, rx) = mpsc::sync_channel(64);
                let started = backend.start(tx).and_then(|f| match capture::validate_format(f) {
                    Ok(f) => Ok(f),
                    Err(e) => {
                        backend.stop();
                        Err(e)
                    }
                });
                match started {
                    Ok(f) => {
                        replied.store(true, Ordering::SeqCst);
                        sink.out.reply(&id, Ok(json!({"rate": f.rate, "a4_hz": a4_hz})));
                        tuner::run_session_with_range(backend, rx, f, a4_hz, min_hz, max_hz, &ctl_rx, &sink);
                    }
                    Err(e) => {
                        sink.clear();
                        replied.store(true, Ordering::SeqCst);
                        sink.out.reply(&id, Err(e));
                    }
                }
            }));
            if run.is_err() {
                if replied.load(Ordering::SeqCst) {
                    sink.stopped(TunerStop::Error);
                } else {
                    sink.clear();
                    sink.out.reply(&id, err(ErrorCode::Internal, "internal error (panic) in the tuner"));
                }
            }
        });
        match spawned {
            Ok(handle) => {
                let mut slot = self.tuner.lock().unwrap_or_else(|p| p.into_inner());
                // Unless the thread already ended (start failed) and freed the slot.
                if let Some(s) = slot.as_mut().filter(|s| s.serial == serial) {
                    s.thread = Some(handle);
                }
                Ok(())
            }
            Err(e) => {
                *self.tuner.lock().unwrap_or_else(|p| p.into_inner()) = None;
                err(ErrorCode::Internal, format!("thread: {e}"))
            }
        }
    }

    /// Stop the tuner and wait until the microphone is closed; `true` if it ran.
    fn stop_tuner(&self) -> bool {
        let session = self.tuner.lock().unwrap_or_else(|p| p.into_inner()).take();
        let Some(mut s) = session else { return false };
        let _ = s.ctl.send(());
        if let Some(t) = s.thread.take() {
            let _ = t.join();
        }
        true
    }

    /// Reserve the single job slot.
    fn begin_job(&self) -> EResult<Arc<Job>> {
        let mut slot = self.job.lock().unwrap_or_else(|p| p.into_inner());
        if slot.is_some() {
            return err(ErrorCode::Busy, "another load or analyse is running");
        }
        let job = Arc::new(Job { cancel: Arc::new(AtomicBool::new(false)) });
        *slot = Some(job.clone());
        Ok(job)
    }

    /// Finish a job atomically with `cancel`: under the slot lock, a job that
    /// was cancelled answers `cancelled` (also when it failed meanwhile, as
    /// `cancel` already promised `cancelled`; `commit` is not run, its value
    /// is dropped), otherwise `commit` runs; the slot is freed either way.
    fn finish_job<T>(
        slot: &Mutex<Option<Arc<Job>>>,
        job: &Arc<Job>,
        r: EResult<T>,
        commit: impl FnOnce(T) -> EResult<Value>,
    ) -> EResult<Value> {
        let mut s = slot.lock().unwrap_or_else(|p| p.into_inner());
        let out = match r {
            _ if job.cancel.load(Ordering::SeqCst) => err(ErrorCode::Cancelled, "cancelled"),
            Ok(t) => commit(t),
            Err(e) => Err(e),
        };
        if s.as_ref().is_some_and(|j| Arc::ptr_eq(j, job)) {
            *s = None;
        }
        out
    }

    /// Run `work` on a job thread; a panic becomes an `internal` error and
    /// the job slot is always released. A failed spawn releases it too.
    fn spawn_job<T: 'static>(
        &self,
        name: &str,
        job: Arc<Job>,
        id: Value,
        work: impl FnOnce(&Arc<Job>) -> EResult<T> + Send + 'static,
        commit: impl FnOnce(T) -> Value + Send + 'static,
    ) -> EResult<()> {
        let (out, slot) = (self.out.clone(), self.job.clone());
        let job2 = job.clone();
        let spawned = std::thread::Builder::new().name(name.into()).spawn(move || {
            let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| work(&job)))
                .unwrap_or_else(|_| err(ErrorCode::Internal, "internal error (panic) in the engine"));
            let reply = Engine::finish_job(&slot, &job, r, |t| Ok(commit(t)));
            out.reply(&id, reply);
        });
        if let Err(e) = spawned {
            let mut s = self.job.lock().unwrap_or_else(|p| p.into_inner());
            if s.as_ref().is_some_and(|j| Arc::ptr_eq(j, &job2)) {
                *s = None;
            }
            return err(ErrorCode::Internal, format!("thread: {e}"));
        }
        Ok(())
    }

    fn start_load(&self, req: &Request) -> EResult<()> {
        let path = req.str_param("path")?.map(PathBuf::from);
        let url = req.str_param("url")?.map(str::to_string);
        let dest_dir = req.str_param("dest_dir")?.map(PathBuf::from);
        let source = match (path, url) {
            (Some(p), None) => Source::File(p),
            (None, Some(u)) => {
                youtube::video_id(&u)?;
                let Some(d) = dest_dir else {
                    return err(ErrorCode::BadRequest, "a YouTube load needs `dest_dir`");
                };
                if !d.is_absolute() {
                    return err(ErrorCode::BadRequest, "`dest_dir` must be an absolute path");
                }
                Source::Youtube(u, crate::fsutil::clean_dir(&d)?)
            }
            _ => return err(ErrorCode::BadRequest, "load needs either `path` or `url`"),
        };
        let max_seconds = req.f64_param("max_seconds")?.unwrap_or(decode::DEFAULT_MAX_SECONDS);
        if !(60.0..=decode::MAX_SECONDS).contains(&max_seconds) {
            return err(ErrorCode::BadRequest, "`max_seconds` must be in 60..7200");
        }
        let job = self.begin_job()?;
        let (out, track_slot, player_tx, mix_cancel) = (
            self.out.clone(),
            self.track.clone(),
            self.player.sender(),
            self.mix_cancel.clone(),
        );
        self.spawn_job(
            "load",
            job,
            req.id.clone(),
            move |job| load_job(&source, max_seconds, &job.cancel, &out),
            move |(track, pcm)| {
                let mut v = load_reply(&track);
                install_track(track, pcm, &player_tx, &track_slot, &mix_cancel, &mut v);
                v
            },
        )
    }

    /// `capture_stop` / `capture_cancel`. Every request gets exactly one
    /// reply: from here (errors) or from the capture thread. A stop reserves
    /// the job slot, so saving never races a load or analyse.
    fn capture_ctl(&self, req: &Request) -> EResult<()> {
        let stop = req.cmd == "capture_stop";
        let mut cap = self.capture.lock().unwrap_or_else(|p| p.into_inner());
        let tx = match cap.as_ref() {
            None => return err(ErrorCode::NotCapturing, "no capture is running"),
            Some(CapState::Finishing) => return err(ErrorCode::Busy, "the capture is being stopped"),
            Some(CapState::Running(tx)) => tx.clone(),
        };
        if stop {
            let job = self.begin_job()?;
            *self.capture_job.lock().unwrap_or_else(|p| p.into_inner()) = Some(job);
        }
        let msg = if stop { Ctl::Stop(req.id.clone()) } else { Ctl::Cancel(req.id.clone()) };
        if tx.send(msg).is_err() {
            *cap = None;
            release_capture_job(&self.capture_job, &self.job);
            return err(ErrorCode::NotCapturing, "no capture is running");
        }
        *cap = Some(CapState::Finishing);
        Ok(())
    }

    fn start_capture(&self, req: &Request) -> EResult<()> {
        let Some(dir) = req.str_param("dest_dir")?.map(PathBuf::from) else {
            return err(ErrorCode::BadRequest, "capture_start needs `dest_dir`");
        };
        if !dir.is_absolute() {
            return err(ErrorCode::BadRequest, "`dest_dir` must be an absolute path");
        }
        let max_seconds = req.f64_param("max_seconds")?.unwrap_or(capture::DEFAULT_CAPTURE_SECONDS);
        if !(1.0..=capture::MAX_CAPTURE_SECONDS).contains(&max_seconds) {
            return err(ErrorCode::BadRequest, "`max_seconds` must be in 1..7200");
        }
        let stop_on_silence = match req.params.get("stop_on_silence") {
            None | Some(Value::Null) => true,
            Some(Value::Bool(b)) => *b,
            Some(_) => return err(ErrorCode::BadRequest, "`stop_on_silence` must be true or false"),
        };
        if self.tuning() {
            return err(ErrorCode::Busy, "the tuner is listening; stop it before recording");
        }
        let dir = crate::fsutil::clean_dir(&dir)?;
        crate::fsutil::ensure_real_dir(&dir)?;
        let (ctl_tx, ctl_rx) = mpsc::channel();
        {
            let mut slot = self.capture.lock().unwrap_or_else(|p| p.into_inner());
            if slot.is_some() {
                return err(ErrorCode::Busy, "a capture is already running");
            }
            *slot = Some(CapState::Running(ctl_tx));
        }
        // Our own playback (song, reference tone, rhythm) must not end up in the recording.
        self.player.send(PlayerMsg::PauseQuiet);
        self.tone.send(ToneMsg::Stop(None));
        self.rhythm.send(RhythmMsg::Stop(None));
        let sink = CaptureSink {
            out: self.out.clone(),
            dest_dir: dir,
            player_tx: self.player.sender(),
            track_slot: self.track.clone(),
            mix_cancel: self.mix_cancel.clone(),
            capture_slot: self.capture.clone(),
            save_job: self.capture_job.clone(),
            job_slot: self.job.clone(),
        };
        let (factory, id) = (self.backend.clone(), req.id.clone());
        let spawned = std::thread::Builder::new().name("capture".into()).spawn(move || {
            let replied = AtomicBool::new(false);
            let run = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let mut backend = factory();
                // ~10 s of 48 kHz blocks of 1024 frames.
                let (tx, rx) = mpsc::sync_channel(512);
                let started = backend.start(tx).and_then(|f| match capture::validate_format(f) {
                    Ok(f) => Ok(f),
                    Err(e) => {
                        backend.stop();
                        Err(e)
                    }
                });
                match started {
                    Ok(f) => {
                        replied.store(true, Ordering::SeqCst);
                        sink.out.reply(&id, Ok(json!({"rate": f.rate, "channels": f.channels})));
                        capture::run_session(backend, rx, f, max_seconds, stop_on_silence, &ctl_rx, &sink);
                    }
                    Err(e) => {
                        replied.store(true, Ordering::SeqCst);
                        sink.fail_pending(&ctl_rx, &e.message);
                        sink.out.reply(&id, Err(e));
                    }
                }
            }));
            if run.is_err() {
                let msg = "internal error (panic) in the capture";
                sink.fail_pending(&ctl_rx, msg);
                if !replied.load(Ordering::SeqCst) {
                    sink.out.reply(&id, err(ErrorCode::Internal, msg));
                }
            }
        });
        if let Err(e) = spawned {
            *self.capture.lock().unwrap_or_else(|p| p.into_inner()) = None;
            return err(ErrorCode::Internal, format!("thread: {e}"));
        }
        Ok(())
    }

    /// Parse an optional `beats` array from a `melody` request (finite, non-negative, bounded).
    fn melody_beats_param(req: &Request) -> EResult<Option<Vec<f64>>> {
        const MAX_BEATS: usize = MAX_LIST_ENTRIES;
        match req.params.get("beats") {
            None | Some(Value::Null) => Ok(None),
            Some(Value::Array(arr)) => {
                if arr.len() > MAX_BEATS {
                    return err(ErrorCode::BadRequest, format!("`beats` has too many entries (max {MAX_BEATS})"));
                }
                let mut out = Vec::with_capacity(arr.len());
                for v in arr {
                    match v.as_f64() {
                        Some(x) if x.is_finite() && x >= 0.0 => out.push(x),
                        _ => return err(ErrorCode::BadRequest, "`beats` entries must be non-negative numbers"),
                    }
                }
                out.sort_by(f64::total_cmp);
                out.dedup();
                Ok(Some(out))
            }
            Some(_) => err(ErrorCode::BadRequest, "`beats` must be an array of numbers"),
        }
    }

    /// Parse a key object (`{"root":"E","mode":"minor"}`) into a [`ScaleKey`].
    fn parse_scale_key(v: &Value) -> Option<analysis::melody::ScaleKey> {
        let name = v.get("root")?.as_str()?;
        let mode = v.get("mode")?.as_str()?;
        let minor = match mode {
            "major" => false,
            "minor" => true,
            _ => return None,
        };
        let root = analysis::chords::SHARP_NAMES
            .iter()
            .position(|n| *n == name)
            .or_else(|| analysis::chords::FLAT_NAMES.iter().position(|n| *n == name))?;
        Some(analysis::melody::ScaleKey { root, minor })
    }

    /// Parse an optional `key` object from a `melody` request.
    fn melody_key_param(req: &Request) -> EResult<Option<analysis::melody::ScaleKey>> {
        match req.params.get("key") {
            None | Some(Value::Null) => Ok(None),
            Some(v) => match Self::parse_scale_key(v) {
                Some(k) => Ok(Some(k)),
                None => err(ErrorCode::BadRequest, "`key` must be {\"root\":...,\"mode\":\"major\"|\"minor\"}"),
            },
        }
    }

    /// Parse an optional `capture` level (`"standard" | "high" | "max"`, default `"max"`).
    fn capture_param(req: &Request) -> EResult<analysis::melody::CaptureLevel> {
        match req.params.get("capture") {
            None | Some(Value::Null) => Ok(analysis::melody::CaptureLevel::Max),
            Some(Value::String(s)) => match analysis::melody::CaptureLevel::parse(s) {
                Some(c) => Ok(c),
                None => err(ErrorCode::BadRequest, "`capture` must be \"standard\", \"high\", or \"max\""),
            },
            Some(_) => err(ErrorCode::BadRequest, "`capture` must be \"standard\", \"high\", or \"max\""),
        }
    }

    /// Re-run only the melody step on the current track (as a job).
    fn start_melody(&self, req: &Request) -> EResult<()> {
        let req_beats = Self::melody_beats_param(req)?;
        let req_key = Self::melody_key_param(req)?;
        let capture = Self::capture_param(req)?;
        if self.job.lock().unwrap_or_else(|p| p.into_inner()).is_some() {
            return err(ErrorCode::Busy, "another load or analyse is running");
        }
        let track = self.track.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let Some(track) = track else { return err(ErrorCode::NoTrack, "no track loaded") };
        let (cached_beats, cached_key, beats_per_bar) = {
            let guard = track.analysis.lock().unwrap_or_else(|p| p.into_inner());
            let b = guard.as_ref().and_then(|a| serde_json::from_value(a["beats"].clone()).ok());
            let k = guard.as_ref().and_then(|a| Self::parse_scale_key(&a["key"]));
            // The detected metre lays out the sections (4 without an analysis).
            let bpb = guard.as_ref().and_then(|a| beats_per_bar_of(&a["time_signature"])).unwrap_or(4);
            (b, k, bpb)
        };
        let beats = req_beats.or(cached_beats);
        let key = req_key.or(cached_key);
        let job = self.begin_job()?;
        let out = self.out.clone();
        let t2 = track.clone();
        self.spawn_job(
            "melody",
            job,
            req.id.clone(),
            move |job| {
                let mut send = progress_sender(out, "melody");
                let (tag, base) = tag_for_job(&track, &job.cancel, &mut send)?;
                let mut progress = |f: f64| send(base + (1.0 - base) * f);
                let stereo = Some((track.pcm.as_slice(), track.channels, track.sample_rate));
                analysis::analyse_melody_with_capture(
                    &track.mono,
                    ANALYSIS_RATE,
                    beats,
                    beats_per_bar,
                    key,
                    tag.as_deref(),
                    stereo,
                    capture,
                    &job.cancel,
                    &mut progress,
                )
                .and_then(|m| {
                    serde_json::to_value(m).map_err(|e| EngineError::new(ErrorCode::Internal, e.to_string()))
                })
            },
            move |v: Value| {
                // Keep the cached analysis in step.
                if let Some(a) = t2.analysis.lock().unwrap_or_else(|p| p.into_inner()).as_mut() {
                    a["melody"] = v.clone();
                }
                v
            },
        )
    }

    /// Parse a list of chord spans (`{start, end, label, optional confidence}`) from a JSON value.
    fn parse_chords_value(v: &Value) -> EResult<Vec<analysis::ChordOut>> {
        const MAX_CHORDS: usize = MAX_LIST_ENTRIES;
        let Some(arr) = v.as_array() else {
            return err(ErrorCode::BadRequest, "`chords` must be an array");
        };
        if arr.len() > MAX_CHORDS {
            return err(ErrorCode::BadRequest, format!("`chords` has too many entries (max {MAX_CHORDS})"));
        }
        let mut out = Vec::with_capacity(arr.len());
        for item in arr {
            let start = item.get("start").and_then(Value::as_f64);
            let end = item.get("end").and_then(Value::as_f64);
            let label = item.get("label").and_then(Value::as_str);
            let conf = item.get("confidence").and_then(Value::as_f64).unwrap_or(1.0);
            match (start, end, label) {
                (Some(s), Some(e), Some(l)) if s.is_finite() && s >= 0.0 && e.is_finite() && e >= s && conf.is_finite() => {
                    out.push(analysis::ChordOut { start: s, end: e, label: l.to_string(), confidence: conf.clamp(0.0, 1.0) });
                }
                _ => return err(ErrorCode::BadRequest, "invalid entry in `chords`"),
            }
        }
        out.sort_by(|a, b| a.start.total_cmp(&b.start));
        Ok(out)
    }

    fn band_chords_param(req: &Request) -> EResult<Option<Vec<analysis::ChordOut>>> {
        match req.params.get("chords") {
            None | Some(Value::Null) => Ok(None),
            Some(v) => Self::parse_chords_value(v).map(Some),
        }
    }

    /// Parse a list of melody sections (`{start, end, kind}`) from a JSON value.
    fn parse_sections_value(v: &Value) -> EResult<Vec<analysis::melody::Section>> {
        const MAX_SECTIONS: usize = MAX_LIST_ENTRIES;
        let Some(arr) = v.as_array() else {
            return err(ErrorCode::BadRequest, "`sections` must be an array");
        };
        if arr.len() > MAX_SECTIONS {
            return err(ErrorCode::BadRequest, format!("`sections` has too many entries (max {MAX_SECTIONS})"));
        }
        let mut out = Vec::with_capacity(arr.len());
        for item in arr {
            let start = item.get("start").and_then(Value::as_f64);
            let end = item.get("end").and_then(Value::as_f64);
            let kind = match item.get("kind").and_then(Value::as_str) {
                Some("solo") => Some("solo"),
                Some("speech") => Some("speech"),
                Some("rhythm") => Some("rhythm"),
                _ => None,
            };
            match (start, end, kind) {
                (Some(s), Some(e), Some(k)) if s.is_finite() && s >= 0.0 && e.is_finite() && e >= s => {
                    out.push(analysis::melody::Section { start: s, end: e, kind: k, instrument: None });
                }
                _ => return err(ErrorCode::BadRequest, "invalid entry in `sections`"),
            }
        }
        Ok(out)
    }

    fn band_sections_param(req: &Request) -> EResult<Option<Vec<analysis::melody::Section>>> {
        match req.params.get("sections") {
            None | Some(Value::Null) => Ok(None),
            Some(v) => Self::parse_sections_value(v).map(Some),
        }
    }

    fn band_tuning_param(req: &Request) -> EResult<Option<f64>> {
        match req.params.get("tuning_cents") {
            None | Some(Value::Null) => Ok(None),
            Some(v) => match v.as_f64() {
                Some(tc) if tc.is_finite() && (-50.0..=50.0).contains(&tc) => Ok(Some(tc)),
                _ => err(ErrorCode::BadRequest, "`tuning_cents` must be in -50..50"),
            },
        }
    }

    /// Re-run only the band/instrument separation step on the current track (as a job).
    fn start_band(&self, req: &Request) -> EResult<()> {
        let req_beats = Self::melody_beats_param(req)?;
        let req_chords = Self::band_chords_param(req)?;
        let req_sections = Self::band_sections_param(req)?;
        let req_tuning = Self::band_tuning_param(req)?;
        if self.job.lock().unwrap_or_else(|p| p.into_inner()).is_some() {
            return err(ErrorCode::Busy, "another load or analyse is running");
        }
        let track = self.track.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let Some(track) = track else { return err(ErrorCode::NoTrack, "no track loaded") };
        let (cached_beats, cached_chords, cached_sections, cached_tuning) = {
            let guard = track.analysis.lock().unwrap_or_else(|p| p.into_inner());
            let b = guard.as_ref().and_then(|a| serde_json::from_value(a["beats"].clone()).ok());
            let c = guard.as_ref().and_then(|a| Self::parse_chords_value(&a["chords"]).ok());
            let s = guard.as_ref().and_then(|a| Self::parse_sections_value(&a["melody"]["sections"]).ok());
            let tc = guard.as_ref().and_then(|a| a["tuning_cents"].as_f64());
            (b, c, s, tc)
        };
        let beats = req_beats.or(cached_beats);
        let chords = req_chords.or(cached_chords);
        let sections = req_sections.or(cached_sections);
        let tuning = req_tuning.or(cached_tuning);
        let mel = sections.map(|sections| analysis::melody::Melody {
            notes: Vec::new(),
            sections,
            instruments: Vec::new(),
            version: analysis::melody::MELODY_CLASSIFIER_VERSION,
            capture: None,
        });
        let job = self.begin_job()?;
        let out = self.out.clone();
        let t2 = track.clone();
        self.spawn_job(
            "band",
            job,
            req.id.clone(),
            move |job| {
                let mut send = progress_sender(out, "band");
                let (tag, base) = tag_for_job(&track, &job.cancel, &mut send)?;
                let mut progress = |f: f64| send(base + (1.0 - base) * f);
                analysis::analyse_band_with_tag(
                    &track.mono,
                    ANALYSIS_RATE,
                    beats,
                    chords,
                    mel,
                    tuning,
                    tag.as_deref(),
                    &job.cancel,
                    &mut progress,
                )
                .and_then(|b| {
                    serde_json::to_value(b).map_err(|e| EngineError::new(ErrorCode::Internal, e.to_string()))
                })
            },
            move |v: Value| {
                if let Some(a) = t2.analysis.lock().unwrap_or_else(|p| p.into_inner()).as_mut() {
                    a["band"] = v.clone();
                }
                v
            },
        )
    }

    fn start_analyse(&self, req: &Request) -> EResult<()> {
        let capture = Self::capture_param(req)?;
        // A running load/analyse comes first: the track may be replaced.
        if self.job.lock().unwrap_or_else(|p| p.into_inner()).is_some() {
            return err(ErrorCode::Busy, "another load or analyse is running");
        }
        let track = self.track.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let Some(track) = track else { return err(ErrorCode::NoTrack, "no track loaded") };
        if let Some(v) = track.analysis.lock().unwrap_or_else(|p| p.into_inner()).clone() {
            let cached_cap = v["melody"]["capture"].as_str().and_then(analysis::melody::CaptureLevel::parse);
            if cached_cap.unwrap_or(analysis::melody::CaptureLevel::Max) == capture {
                self.out.reply(&req.id, Ok(v));
                return Ok(());
            }
        }
        let job = self.begin_job()?;
        let out = self.out.clone();
        let t2 = track.clone();
        self.spawn_job(
            "analyse",
            job,
            req.id.clone(),
            move |job| {
                let mut send = progress_sender(out, "analyse");
                let (tag, base) = tag_for_job(&track, &job.cancel, &mut send)?;
                let mut progress = |f: f64| send(base + (1.0 - base) * f);
                let stereo = Some((track.pcm.as_slice(), track.channels, track.sample_rate));
                analysis::analyse_with_capture(
                    &track.mono,
                    ANALYSIS_RATE,
                    tag.as_deref(),
                    stereo,
                    capture,
                    &job.cancel,
                    &mut progress,
                )
                .and_then(|a| {
                    serde_json::to_value(a).map_err(|e| EngineError::new(ErrorCode::Internal, e.to_string()))
                })
            },
            move |v: Value| {
                *t2.analysis.lock().unwrap_or_else(|p| p.into_inner()) = Some(v.clone());
                v
            },
        )
    }

    /// Update per-instrument audio channel mutes and swap the mixed PCM into the player.
    /// Uses monotonic sequencing + cancellation so rapid mute toggles or track switches can
    /// never apply stale or cross-track audio, and resamples off the player thread.
    fn handle_set_mix(&self, req: &Request) -> EResult<()> {
        let track = self.track.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let Some(track) = track else {
            return err(ErrorCode::NoTrack, "no track loaded");
        };
        let muted: Vec<String> = match req.params.get("muted") {
            None | Some(Value::Null) => Vec::new(),
            Some(Value::Array(arr)) => {
                let mut out = Vec::with_capacity(arr.len());
                for item in arr {
                    let Some(s) = item.as_str() else {
                        return err(ErrorCode::BadRequest, "`muted` entries must be instrument strings");
                    };
                    let norm = s.trim().to_ascii_lowercase();
                    // Ignore unknown future/custom channel names gracefully instead of rejecting the mix.
                    if mixer::KNOWN_CHANNELS.contains(&norm.as_str()) && !out.contains(&norm) {
                        out.push(norm);
                    }
                }
                out
            }
            Some(_) => return err(ErrorCode::BadRequest, "`muted` must be an array of strings"),
        };

        // Cancel any in-flight older mix render and reserve the latest sequence number.
        let seq = self.mix_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let cancel = Arc::new(AtomicBool::new(false));
        {
            let mut slot = self.mix_cancel.lock().unwrap_or_else(|p| p.into_inner());
            if let Some(prev) = slot.replace(cancel.clone()) {
                prev.store(true, Ordering::SeqCst);
            }
        }

        let analysis_json = track.analysis.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let player_tx = self.player.sender();
        let dev_rate_atom = self.player.device_rate_atomic();
        let mix_seq = self.mix_seq.clone();
        let out = self.out.clone();
        let id = req.id.clone();

        std::thread::Builder::new()
            .name("mixer".into())
            .spawn(move || {
                // A panic (a malformed analysis.json, a bug) still answers the request
                // instead of leaving `set_mix` waiting for the RPC timeout.
                let r = guarded("the mixer", || {
                    let superseded = || Ok(json!({"muted": muted, "superseded": true}));
                    let Some(mixed) = mixer::render_mix(
                        &track.pcm,
                        track.channels,
                        track.sample_rate,
                        &track.audio_path,
                        analysis_json.as_ref(),
                        &muted,
                        &cancel,
                    ) else {
                        return superseded();
                    };
                    // Drop stale render if a newer set_mix arrived while we were computing.
                    if seq != mix_seq.load(Ordering::SeqCst) || cancel.load(Ordering::SeqCst) {
                        return superseded();
                    }
                    // Offload device-rate resampling onto this mixer thread so the player thread never stalls.
                    let dev_rate = dev_rate_atom.load(Ordering::Acquire);
                    let play_pcm = if dev_rate > 0 && dev_rate != track.sample_rate {
                        match decode::resample(&mixed, track.channels, track.sample_rate, dev_rate) {
                            Ok(res) => Some((Arc::new(res), dev_rate)),
                            Err(_) => None,
                        }
                    } else {
                        None
                    };
                    if seq != mix_seq.load(Ordering::SeqCst) || cancel.load(Ordering::SeqCst) {
                        return superseded();
                    }
                    let _ = player_tx.send(PlayerMsg::SetMix {
                        track_id: track.id,
                        seq,
                        track_pcm: mixed,
                        play_pcm,
                    });
                    let stems = mixer::available_stems(&track.audio_path);
                    Ok(json!({
                        "muted": muted,
                        "mode": if stems.len() >= 4 { "stems" } else { "dsp" },
                    }))
                });
                out.reply(&id, r);
            })
            .map_err(|e| EngineError::new(ErrorCode::Internal, format!("mixer thread: {e}")))?;
        Ok(())
    }

    /// Search YouTube for importable videos/streams matching `query` (runs off the stdin loop
    /// and does not occupy the load/analyse job slot).
    fn handle_youtube_search(&self, req: &Request) -> EResult<()> {
        static ACTIVE_SEARCHES: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        const MAX_CONCURRENT_SEARCHES: usize = 2;

        let Some(query) = req.str_param("query")?.map(str::trim).filter(|s| !s.is_empty()) else {
            return err(ErrorCode::BadRequest, "youtube_search needs a non-empty `query`");
        };
        let prev = ACTIVE_SEARCHES.fetch_add(1, Ordering::AcqRel);
        if prev >= MAX_CONCURRENT_SEARCHES {
            ACTIVE_SEARCHES.fetch_sub(1, Ordering::AcqRel);
            return err(ErrorCode::Busy, "too many concurrent YouTube searches");
        }
        struct SearchGuard;
        impl Drop for SearchGuard {
            fn drop(&mut self) {
                ACTIVE_SEARCHES.fetch_sub(1, Ordering::AcqRel);
            }
        }
        let guard = SearchGuard;
        let query = query.to_string();
        let limit = req.f64_param("limit")?.map(|v| v.clamp(1.0, 12.0) as usize).unwrap_or(6);
        let max_seconds = req.f64_param("max_seconds")?.unwrap_or(decode::DEFAULT_MAX_SECONDS);
        let out = self.out.clone();
        let id = req.id.clone();
        if let Err(e) = std::thread::Builder::new().name("yt-search".into()).spawn(move || {
            let _guard = guard;
            let r = guarded("the YouTube search", || {
                youtube::search(&query, limit, max_seconds).map(|videos| json!({ "videos": videos }))
            });
            out.reply(&id, r);
        }) {
            return Err(EngineError::new(ErrorCode::Internal, format!("search thread: {e}")));
        }
        Ok(())
    }
}

/// Run `work` on a worker thread's behalf: a panic becomes an `internal` error
/// reply ("<what> failed") instead of a thread that dies without answering.
fn guarded(what: &str, work: impl FnOnce() -> EResult<Value>) -> EResult<Value> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(work))
        .unwrap_or_else(|_| err(ErrorCode::Internal, format!("{what} failed")))
}

/// Make `track` the current one and hand its PCM to the player. Adds the
/// optional reply fields (`title`, `genre`, `reused`, `source`) to `v`.
fn install_track(
    track: Track,
    pcm: Arc<Vec<f32>>,
    player_tx: &Sender<PlayerMsg>,
    track_slot: &Mutex<Option<Arc<Track>>>,
    mix_cancel: &Mutex<Option<Arc<AtomicBool>>>,
    v: &mut Value,
) {
    // Cancel any in-flight mix render belonging to the previous track.
    if let Some(prev) = mix_cancel.lock().unwrap_or_else(|p| p.into_inner()).take() {
        prev.store(true, Ordering::SeqCst);
    }
    if let Some(t) = &track.title {
        v["title"] = json!(t);
    }
    if let Some(g) = &track.genre {
        v["genre"] = json!(g);
    }
    if let Some(r) = track.reused {
        v["reused"] = json!(r);
    }
    if let Some(s) = track.source {
        v["source"] = json!(s);
    }
    let track_id = track.id;
    let _ = player_tx.send(PlayerMsg::SetTrack {
        track_id,
        audio: PlayAudio { pcm, channels: track.channels, rate: track.sample_rate },
    });
    *track_slot.lock().unwrap_or_else(|p| p.into_inner()) = Some(Arc::new(track));
}

fn load_reply(track: &Track) -> Value {
    json!({
        "duration": (track.duration * 1000.0).round() / 1000.0,
        "sample_rate": track.sample_rate,
        "channels": track.channels,
        "audio_path": track.audio_path.to_string_lossy(),
    })
}

impl Drop for Engine {
    fn drop(&mut self) {
        self.shutdown();
    }
}

/// Reports of a tuner session → protocol.
struct TunerEvents {
    out: Out,
    slot: Arc<Mutex<Option<TunerSession>>>,
    serial: u64,
}

impl TunerEvents {
    /// Free the tuner slot if it is still this session's; `false` when
    /// `tuner_stop` already took it.
    fn clear(&self) -> bool {
        let mut s = self.slot.lock().unwrap_or_else(|p| p.into_inner());
        if s.as_ref().is_some_and(|t| t.serial == self.serial) {
            *s = None;
            true
        } else {
            false
        }
    }
}

impl TunerSink for TunerEvents {
    fn reading(&self, r: &Reading) {
        self.out.send(event("tuner", r.to_json()));
    }

    fn stopped(&self, reason: TunerStop) {
        // Not after a `tuner_stop`: that stop was asked for.
        if self.clear() {
            self.out.send(event("tuner_stopped", json!({"reason": reason.as_str()})));
        }
    }
}

/// Capture slot: recording, or a stop/cancel already sent.
enum CapState {
    Running(Sender<Ctl>),
    Finishing,
}

/// Free the job slot that `capture_stop` reserved (if any).
fn release_capture_job(save_job: &Mutex<Option<Arc<Job>>>, job_slot: &Mutex<Option<Arc<Job>>>) {
    if let Some(job) = save_job.lock().unwrap_or_else(|p| p.into_inner()).take() {
        let mut s = job_slot.lock().unwrap_or_else(|p| p.into_inner());
        if s.as_ref().is_some_and(|j| Arc::ptr_eq(j, &job)) {
            *s = None;
        }
    }
}

/// Reports of a capture session → protocol.
struct CaptureSink {
    out: Out,
    dest_dir: PathBuf,
    player_tx: Sender<PlayerMsg>,
    track_slot: Arc<Mutex<Option<Arc<Track>>>>,
    mix_cancel: Arc<Mutex<Option<Arc<AtomicBool>>>>,
    capture_slot: Arc<Mutex<Option<CapState>>>,
    save_job: Arc<Mutex<Option<Arc<Job>>>>,
    job_slot: Arc<Mutex<Option<Arc<Job>>>>,
}

impl CaptureSink {
    fn clear(&self) {
        *self.capture_slot.lock().unwrap_or_else(|p| p.into_inner()) = None;
    }

    /// The capture ended without a session (start failed or panicked):
    /// free the slots and answer every queued stop/cancel.
    ///
    /// The job is released while the capture slot is still held (lock order
    /// capture slot → save job → job slot, as in `capture_ctl`): freeing the
    /// slot first let a new capture start and reserve its own `capture_stop`
    /// job, which this release then took away.
    fn fail_pending(&self, ctl: &mpsc::Receiver<Ctl>, why: &str) {
        {
            let mut cap = self.capture_slot.lock().unwrap_or_else(|p| p.into_inner());
            release_capture_job(&self.save_job, &self.job_slot);
            *cap = None;
        }
        while let Ok(m) = ctl.try_recv() {
            let id = match m {
                Ctl::Stop(id) | Ctl::Cancel(id) => id,
            };
            self.out.reply(&id, err(ErrorCode::NotCapturing, format!("the capture did not run: {why}")));
        }
    }

    /// Write the recording to a pending `audio.wav` (committed only by the
    /// caller, under the job slot) and build its track. `cancel` is the job
    /// that `capture_stop` reserved: a `cancel` stops the save and nothing is
    /// left on disk.
    fn prepare(&self, pcm: Vec<f32>, f: Format, cancel: &AtomicBool) -> EResult<Prepared> {
        // At most two channels for playback.
        let (pcm, channels) = if f.channels <= 2 {
            (pcm, f.channels)
        } else {
            let st: Vec<f32> = pcm
                .chunks_exact(f.channels)
                .flat_map(|fr| [fr[0], fr[1]])
                .collect();
            (st, 2)
        };
        let wav = capture::write_wav_pending(&self.dest_dir, &pcm, channels, f.rate, cancel)?;
        if cancel.load(Ordering::Relaxed) {
            return err(ErrorCode::Cancelled, "cancelled");
        }
        let mono = decode::resample(&decode::to_mono(&pcm, channels), 1, f.rate, ANALYSIS_RATE)?;
        let path = wav.target().to_path_buf();
        let frames = pcm.len() / channels.max(1);
        let pcm = Arc::new(pcm);
        let track = Track {
            id: NEXT_TRACK_ID.fetch_add(1, Ordering::Relaxed),
            mono,
            pcm: pcm.clone(),
            duration: frames as f64 / f.rate as f64,
            sample_rate: f.rate,
            channels,
            audio_path: path,
            title: None,
            genre: None,
            reused: None,
            source: Some("capture"),
            analysis: Mutex::new(None),
            tag: Mutex::new(None),
        };
        Ok((track, pcm, wav))
    }
}

/// A saved but not yet committed recording: its track and pending WAV file.
type Prepared = (Track, Arc<Vec<f32>>, crate::fsutil::PendingFile);

impl SessionSink for CaptureSink {
    fn level(&self, seconds: f64, rms: f32, silent: bool) {
        self.out.send(event(
            "capture",
            json!({
                "seconds": (seconds * 100.0).round() / 100.0,
                "level_rms": ((rms as f64) * 10000.0).round() / 10000.0,
                "silent": silent,
            }),
        ));
    }

    fn auto_stopped(&self, reason: StopReason, seconds: f64) {
        self.out.send(event(
            "capture_stopped",
            json!({"reason": reason.as_str(), "seconds": (seconds * 100.0).round() / 100.0}),
        ));
    }

    fn finished(&self, id: Value, result: EResult<(Vec<f32>, Format)>) {
        let job = self.save_job.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let no_cancel = AtomicBool::new(false);
        let cancel = job.as_ref().map(|j| &*j.cancel).unwrap_or(&no_cancel);
        let prepared = result.and_then(|(pcm, f)| {
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| self.prepare(pcm, f, cancel)))
                .unwrap_or_else(|_| err(ErrorCode::Internal, "internal error (panic) while saving"))
        });
        self.save_job.lock().unwrap_or_else(|p| p.into_inner()).take();
        // audio.wav appears only here: renamed into place, then installed.
        let commit = |(track, pcm, wav): Prepared| -> EResult<Value> {
            wav.commit()?;
            let mut v = load_reply(&track);
            install_track(track, pcm, &self.player_tx, &self.track_slot, &self.mix_cancel, &mut v);
            Ok(v)
        };
        // Commit under the job slot (a `cancel` during saving wins and the
        // pending file is dropped, i.e. removed).
        let r = match &job {
            Some(job) => Engine::finish_job(&self.job_slot, job, prepared, commit),
            None => prepared.and_then(commit),
        };
        self.clear();
        self.out.reply(&id, r);
    }

    fn cancelled(&self, id: Value) {
        release_capture_job(&self.save_job, &self.job_slot);
        self.clear();
        self.out.reply(&id, Ok(json!({"cancelled": true})));
    }
}

enum Source {
    File(PathBuf),
    Youtube(String, PathBuf),
}

/// Download (YouTube), decode and prepare the analysis signal.
fn load_job(source: &Source, max_seconds: f64, cancel: &AtomicBool, out: &Out) -> EResult<(Track, Arc<Vec<f32>>)> {
    let (path, yt_title, reused) = match source {
        Source::File(p) => (p.clone(), None, None),
        Source::Youtube(url, dir) => {
            let mut progress = progress_sender(out.clone(), "download");
            let d = youtube::download_with_limit(url, dir, max_seconds, cancel, &mut progress)?;
            (d.path, d.title, Some(d.reused))
        }
    };
    let mut progress = progress_sender(out.clone(), "decode");
    let mut decode_progress = |f: f64| progress(0.9 * f);
    let dec = decode::decode_file_with_limit(&path, max_seconds, cancel, &mut decode_progress)?;
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    let mono = decode::analysis_signal(&dec)?;
    progress(1.0);
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    let audio_path = std::fs::canonicalize(&path).unwrap_or(path);
    let duration = dec.duration();
    let sample_rate = dec.sample_rate;
    let channels = dec.channels;
    let title = yt_title.or(dec.title);
    // YouTube has no reliable genre: only a local file's own tag counts
    let genre = if matches!(source, Source::File(_)) { dec.genre } else { None };
    let pcm = Arc::new(dec.samples);
    let track = Track {
        id: NEXT_TRACK_ID.fetch_add(1, Ordering::Relaxed),
        mono,
        pcm: pcm.clone(),
        duration,
        sample_rate,
        channels,
        audio_path,
        title,
        genre,
        reused,
        source: None,
        analysis: Mutex::new(None),
        tag: Mutex::new(None),
    };
    Ok((track, pcm))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decode::tests::{temp_dir, write_wav};
    use std::time::Duration;

    struct Harness {
        engine: Engine,
        lines: Arc<Mutex<Vec<Value>>>,
    }

    impl Harness {
        fn new() -> Self {
            let lines = Arc::new(Mutex::new(Vec::new()));
            let l2 = lines.clone();
            let out = Out::new(move |s| l2.lock().unwrap().push(serde_json::from_str(&s).unwrap()));
            Harness { engine: Engine::new(out), lines }
        }

        fn send(&self, line: &str) {
            self.engine.handle_line(line);
        }

        /// Wait for the reply with this id.
        fn reply(&self, id: i64) -> Value {
            let start = Instant::now();
            loop {
                if let Some(v) = self.lines.lock().unwrap().iter().find(|v| v["id"] == json!(id)) {
                    return v.clone();
                }
                assert!(start.elapsed() < Duration::from_secs(120), "no reply for id {id}");
                std::thread::sleep(Duration::from_millis(5));
            }
        }

        fn events(&self, name: &str) -> Vec<Value> {
            self.lines.lock().unwrap().iter().filter(|v| v["event"] == json!(name)).cloned().collect()
        }
    }

    fn song_wav(dir: &std::path::Path) -> PathBuf {
        use crate::analysis::synth::{strummed, voicing};
        let seq = vec![
            (voicing(7, &[0, 4, 7]), 4),
            (voicing(4, &[0, 3, 7]), 4),
            (voicing(0, &[0, 4, 7]), 4),
            (voicing(2, &[0, 4, 7]), 4),
        ];
        let x = strummed(&seq, 120.0, 44100);
        let p = dir.join("song.wav");
        write_wav(&p, &x, 1, 44100);
        p
    }

    #[test]
    fn hello_unknown_and_bad_lines() {
        let h = Harness::new();
        h.send(r#"{"id":1,"cmd":"hello"}"#);
        let r = h.reply(1);
        assert_eq!(r["ok"], json!(true));
        assert_eq!(r["youtube"], json!(true));
        assert_eq!(r["version"], json!(VERSION));
        assert!(r["formats"].as_array().unwrap().contains(&json!("m4a")));
        h.send(r#"{"id":2,"cmd":"fly"}"#);
        assert_eq!(h.reply(2)["error"]["code"], json!("unknown_cmd"));
        h.send("garbage");
        assert!(h.lines.lock().unwrap().iter().any(|v| v["id"].is_null() && v["error"]["code"] == json!("bad_request")));
        h.send("   ");
    }

    #[test]
    fn commands_without_track() {
        let h = Harness::new();
        h.send(r#"{"id":1,"cmd":"analyse"}"#);
        assert_eq!(h.reply(1)["error"]["code"], json!("no_track"));
        h.send(r#"{"id":11,"cmd":"melody"}"#);
        assert_eq!(h.reply(11)["error"]["code"], json!("no_track"));
        h.send(r#"{"id":2,"cmd":"play"}"#);
        assert_eq!(h.reply(2)["error"]["code"], json!("no_track"));
        h.send(r#"{"id":3,"cmd":"seek","position":3}"#);
        assert_eq!(h.reply(3)["error"]["code"], json!("no_track"));
        h.send(r#"{"id":4,"cmd":"speed","factor":0.75}"#);
        assert_eq!(h.reply(4)["ok"], json!(true));
        h.send(r#"{"id":5,"cmd":"speed","factor":1.5}"#);
        assert_eq!(h.reply(5)["error"]["code"], json!("bad_request"));
        // the range is 0.4 … 1.2 (40–120 %)
        h.send(r#"{"id":51,"cmd":"speed","factor":0.4}"#);
        assert_eq!(h.reply(51)["factor"], json!(0.4));
        h.send(r#"{"id":52,"cmd":"speed","factor":1.2}"#);
        assert_eq!(h.reply(52)["factor"], json!(1.2));
        h.send(r#"{"id":53,"cmd":"speed","factor":0.39}"#);
        assert_eq!(h.reply(53)["error"]["code"], json!("bad_request"));
        h.send(r#"{"id":54,"cmd":"speed","factor":1.21}"#);
        assert_eq!(h.reply(54)["error"]["code"], json!("bad_request"));
        h.send(r#"{"id":6,"cmd":"cancel"}"#);
        assert_eq!(h.reply(6)["cancelled"], json!(false));
        h.send(r#"{"id":7,"cmd":"seek"}"#);
        assert_eq!(h.reply(7)["error"]["code"], json!("bad_request"));
        h.send(r#"{"id":8,"cmd":"loop","a":2}"#);
        assert_eq!(h.reply(8)["error"]["code"], json!("bad_request"));
    }

    #[test]
    fn load_errors() {
        let h = Harness::new();
        h.send(r#"{"id":1,"cmd":"load","path":"/nonexistent/song.mp3"}"#);
        assert_eq!(h.reply(1)["error"]["code"], json!("io"));
        h.send(r#"{"id":2,"cmd":"load","url":"http://www.youtube.com/watch?v=dQw4w9WgXcQ","dest_dir":"/tmp"}"#);
        assert_eq!(h.reply(2)["error"]["code"], json!("bad_request"));
        h.send(r#"{"id":3,"cmd":"load","url":"https://youtu.be/dQw4w9WgXcQ"}"#);
        assert_eq!(h.reply(3)["error"]["code"], json!("bad_request"));
        h.send(r#"{"id":4,"cmd":"load"}"#);
        assert_eq!(h.reply(4)["error"]["code"], json!("bad_request"));
        let dir = temp_dir("eng-bad");
        let p = dir.join("x.mp3");
        std::fs::write(&p, vec![7u8; 5000]).unwrap();
        h.send(&json!({"id":5,"cmd":"load","path":p}).to_string());
        assert_eq!(h.reply(5)["error"]["code"], json!("unsupported_format"));
        std::fs::remove_dir_all(dir).ok();
    }

    /// agy L7: `analyse` progress covers the first tagging of a ≥ 12 s track
    /// (it took ~1 s per 3 minutes before the first event) and never goes
    /// back; events come at least every 250 ms (plus scheduling slack).
    #[test]
    fn analyse_progress_covers_the_tagging_and_never_goes_back() {
        use crate::analysis::synth::{strummed, voicing};
        let lines: Arc<Mutex<Vec<(Instant, Value)>>> = Arc::new(Mutex::new(Vec::new()));
        let l2 = lines.clone();
        let out = Out::new(move |s| l2.lock().unwrap().push((Instant::now(), serde_json::from_str(&s).unwrap())));
        let engine = Engine::new(out);
        let dir = temp_dir("eng-progress");
        let seq: Vec<(Vec<i32>, usize)> = (0..8).map(|i| (voicing([7, 4, 0, 2][i % 4], &[0, 4, 7]), 4)).collect();
        let p = dir.join("song.wav");
        write_wav(&p, &strummed(&seq, 120.0, 44100), 1, 44100);
        let wait = |id: i64| {
            let t0 = Instant::now();
            loop {
                if let Some((_, v)) = lines.lock().unwrap().iter().find(|(_, v)| v["id"] == json!(id)) {
                    return v.clone();
                }
                assert!(t0.elapsed() < Duration::from_secs(120), "no reply {id}");
                std::thread::sleep(Duration::from_millis(5));
            }
        };
        engine.handle_line(&json!({"id":1,"cmd":"load","path":p}).to_string());
        assert_eq!(wait(1)["ok"], json!(true));
        let start = Instant::now();
        engine.handle_line(r#"{"id":2,"cmd":"analyse"}"#);
        assert_eq!(wait(2)["ok"], json!(true));
        let ev: Vec<(Instant, f64)> = lines
            .lock()
            .unwrap()
            .iter()
            .filter(|(t, v)| *t >= start && v["event"] == json!("progress") && v["stage"] == json!("analyse"))
            .map(|(t, v)| (*t, v["fraction"].as_f64().unwrap()))
            .collect();
        assert!(ev.len() >= 5, "{ev:?}");
        assert_eq!(ev.last().unwrap().1, 1.0);
        let mut last = (start, 0.0);
        for (t, f) in &ev {
            assert!(*f >= last.1, "progress went back: {} → {f}", last.1);
            assert!(t.duration_since(last.0) < Duration::from_millis(600), "gap before {f}");
            last = (*t, *f);
        }
        if crate::analysis::tagger::find_model_path().is_some() {
            assert!(ev.iter().any(|(_, f)| *f > 0.0 && *f <= TAG_SHARE + 1e-9), "no tagging progress: {ev:?}");
        }
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn load_reply_carries_the_files_genre_only_when_tagged() {
        use crate::decode::tests::write_wav_tagged;
        let h = Harness::new();
        let dir = temp_dir("eng-genre");
        let tone: Vec<f32> = (0..44100).map(|i| (i as f32 * 0.05).sin() * 0.3).collect();
        let tagged = dir.join("tagged.wav");
        write_wav_tagged(&tagged, &tone, 22050, &[(*b"TCON", "Bossa Nova")]);
        h.send(&json!({"id":1,"cmd":"load","path":tagged}).to_string());
        let r = h.reply(1);
        assert_eq!(r["ok"], json!(true), "{r}");
        assert_eq!(r["genre"], json!("Bossa Nova"));

        let plain = dir.join("plain.wav");
        write_wav(&plain, &tone, 1, 22050);
        h.send(&json!({"id":2,"cmd":"load","path":plain}).to_string());
        let r = h.reply(2);
        assert_eq!(r["ok"], json!(true), "{r}");
        assert!(r.get("genre").is_none(), "{r}");
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn load_analyse_seek_loop() {
        let h = Harness::new();
        let dir = temp_dir("eng-song");
        let p = song_wav(&dir);
        h.send(&json!({"id":1,"cmd":"load","path":p}).to_string());
        let r = h.reply(1);
        assert_eq!(r["ok"], json!(true), "{r}");
        assert_eq!(r["sample_rate"], json!(44100));
        assert_eq!(r["channels"], json!(1));
        assert!((r["duration"].as_f64().unwrap() - 8.5).abs() < 0.01);
        assert!(r["audio_path"].as_str().unwrap().ends_with("song.wav"));
        assert!(h.events("progress").iter().any(|e| e["stage"] == json!("decode") && e["fraction"] == json!(1.0)));

        h.send(r#"{"id":2,"cmd":"analyse"}"#);
        let a = h.reply(2);
        assert_eq!(a["ok"], json!(true), "{a}");
        let labels: Vec<&str> = a["chords"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| c["label"].as_str().unwrap())
            .filter(|l| *l != "N")
            .collect();
        assert_eq!(labels, vec!["G", "Em", "C", "D"]);
        assert_eq!(a["key"]["root"], json!("G"));
        assert_eq!(a["key"]["mode"], json!("major"));
        assert!((a["tempo_bpm"].as_f64().unwrap() - 120.0).abs() <= 2.0);
        assert_eq!(a["tempo_alternatives"].as_array().unwrap().len(), 2, "half and double of 120");
        assert!(!a["beats"].as_array().unwrap().is_empty());
        let c0 = &a["chords"][0];
        for k in ["start", "end", "label", "confidence"] {
            assert!(!c0[k].is_null(), "chord field {k}");
        }
        assert!(a["melody"]["notes"].is_array() && a["melody"]["sections"].is_array(), "{a}");
        h.send(r#"{"id":30,"cmd":"melody"}"#);
        let m = h.reply(30);
        assert_eq!(m["ok"], json!(true), "{m}");
        assert!(m["sections"].as_array().unwrap().first().unwrap()["start"] == json!(0.0));
        // Second analyse is served from the cache.
        h.send(r#"{"id":3,"cmd":"analyse"}"#);
        assert_eq!(h.reply(3)["chords"], a["chords"]);

        h.send(r#"{"id":4,"cmd":"seek","position":2.5}"#);
        let s = h.reply(4);
        assert_eq!(s["ok"], json!(true));
        assert!((s["position"].as_f64().unwrap() - 2.5).abs() < 1e-3);
        let start = Instant::now();
        while h.events("position").is_empty() {
            assert!(start.elapsed() < Duration::from_secs(5));
            std::thread::sleep(Duration::from_millis(5));
        }
        let ev = h.events("position").last().unwrap().clone();
        assert_eq!(ev["playing"], json!(false));
        assert!((ev["t"].as_f64().unwrap() - 2.5).abs() < 1e-3);

        h.send(r#"{"id":5,"cmd":"loop","a":1.0,"b":3.0}"#);
        assert_eq!(h.reply(5)["loop"], json!({"a":1.0,"b":3.0}));
        h.send(r#"{"id":6,"cmd":"loop","a":null,"b":null}"#);
        assert_eq!(h.reply(6)["loop"], Value::Null);
        h.send(r#"{"id":7,"cmd":"seek","position":99}"#);
        assert!((h.reply(7)["position"].as_f64().unwrap() - 8.5).abs() < 0.01);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn busy_and_cancel() {
        let h = Harness::new();
        let dir = temp_dir("eng-long");
        let p = dir.join("long.wav");
        // Five minutes of a quiet tone: slow enough to cancel in time.
        let rate = 44100u32;
        let x: Vec<f32> = (0..rate as usize * 300).map(|i| 0.1 * (i as f32 * 0.05).sin()).collect();
        write_wav(&p, &x, 1, rate);
        h.send(&json!({"id":1,"cmd":"load","path":p}).to_string());
        h.send(&json!({"id":2,"cmd":"load","path":p}).to_string());
        assert_eq!(h.reply(2)["error"]["code"], json!("busy"));
        h.send(r#"{"id":3,"cmd":"cancel"}"#);
        assert_eq!(h.reply(3)["cancelled"], json!(true));
        assert_eq!(h.reply(1)["error"]["code"], json!("cancelled"));
        // The slot is free again.
        h.send(r#"{"id":4,"cmd":"analyse"}"#);
        assert_eq!(h.reply(4)["error"]["code"], json!("no_track"));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn quit_replies_and_stops() {
        let h = Harness::new();
        assert!(matches!(h.engine.handle_line(r#"{"id":9,"cmd":"quit"}"#), Control::Quit));
        assert_eq!(h.reply(9)["ok"], json!(true));
    }

    fn fake_harness(script: Vec<Vec<f32>>) -> Harness {
        use crate::capture::tests::FakeBackend;
        let lines = Arc::new(Mutex::new(Vec::new()));
        let l2 = lines.clone();
        let out = Out::new(move |s| l2.lock().unwrap().push(serde_json::from_str(&s).unwrap()));
        let script = Arc::new(Mutex::new(Some(script)));
        let factory = Arc::new(move || {
            let s = script.lock().unwrap().take().unwrap_or_default();
            Box::new(FakeBackend::new(s, Format { rate: 8000, channels: 2 }, Duration::from_millis(1)))
                as Box<dyn Backend>
        });
        Harness { engine: Engine::with_backend(out, factory), lines }
    }

    /// Synthetic capture (8 kHz stereo) and microphone (48 kHz mono) sources
    /// and a silent tone output (or one that fails to open).
    fn tuner_harness(capture: Vec<Vec<f32>>, mic: Vec<Vec<f32>>, tone_fails: bool) -> Harness {
        use crate::capture::tests::FakeBackend;
        let lines = Arc::new(Mutex::new(Vec::new()));
        let l2 = lines.clone();
        let out = Out::new(move |s| l2.lock().unwrap().push(serde_json::from_str(&s).unwrap()));
        let fake = |script: Vec<Vec<f32>>, format: Format| -> BackendFactory {
            let script = Arc::new(Mutex::new(Some(script)));
            Arc::new(move || {
                let s = script.lock().unwrap().take().unwrap_or_default();
                Box::new(FakeBackend::new(s, format, Duration::from_millis(1))) as Box<dyn Backend>
            })
        };
        let devices = Devices {
            capture: fake(capture, Format { rate: 8000, channels: 2 }),
            tuner: fake(mic, Format { rate: 48000, channels: 1 }),
            tone: crate::tone::tests::null_factory(tone_fails),
            rhythm: crate::rhythm::tests::pump_factory(tone_fails, None).0,
        };
        Harness { engine: Engine::with_devices(out, devices), lines }
    }

    /// `secs` of a 48 kHz mono sine in 1024-sample blocks.
    fn mic_blocks(hz: f64, secs: f64) -> Vec<Vec<f32>> {
        crate::tuner::tests::sine(hz, secs, 48000, 0.4).chunks(1024).map(<[f32]>::to_vec).collect()
    }

    fn wait_for(what: &str, cond: impl Fn() -> bool) {
        let t0 = Instant::now();
        while !cond() {
            assert!(t0.elapsed() < Duration::from_secs(20), "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    #[test]
    fn tuner_and_tone_params_are_validated() {
        let h = tuner_harness(vec![], vec![], false);
        let bad = [
            r#"{"id":1,"cmd":"tuner_start","a4_hz":414.9}"#,
            r#"{"id":2,"cmd":"tuner_start","a4_hz":466.5}"#,
            r#"{"id":3,"cmd":"tuner_start","a4_hz":"440"}"#,
            r#"{"id":4,"cmd":"play_tone"}"#,
            r#"{"id":5,"cmd":"play_tone","hz":24.9}"#,
            r#"{"id":6,"cmd":"play_tone","hz":2000.5}"#,
            r#"{"id":7,"cmd":"play_tone","hz":"440"}"#,
            r#"{"id":8,"cmd":"play_tone","hz":440,"instrument":"ukulele"}"#,
            r#"{"id":9,"cmd":"play_tone","hz":440,"instrument":3}"#,
            r#"{"id":10,"cmd":"play_tone","hz":440,"duration":0.1}"#,
            r#"{"id":11,"cmd":"play_tone","hz":440,"duration":5.5}"#,
            r#"{"id":12,"cmd":"play_tone","hz":440,"duration":"long"}"#,
            r#"{"id":13,"cmd":"tuner_start","min_hz":20.0}"#,
            r#"{"id":14,"cmd":"tuner_start","max_hz":1500.0}"#,
            r#"{"id":15,"cmd":"tuner_start","min_hz":300.0,"max_hz":200.0}"#,
        ];
        for (i, line) in bad.iter().enumerate() {
            h.send(line);
            let r = h.reply(i as i64 + 1);
            assert_eq!(r["error"]["code"], json!("bad_request"), "{line}: {r}");
        }
        assert!(h.events("tuner").is_empty());
        // Idempotent stops.
        for id in [20, 21] {
            h.send(&json!({"id": id, "cmd": "tuner_stop"}).to_string());
            assert_eq!(h.reply(id), json!({"id": id, "ok": true, "stopped": false}));
        }
        for id in [22, 23] {
            h.send(&json!({"id": id, "cmd": "stop_tone"}).to_string());
            assert_eq!(h.reply(id), json!({"id": id, "ok": true, "stopped": false}));
        }
        // Range edges are accepted.
        h.send(r#"{"id":30,"cmd":"play_tone","hz":25,"instrument":"bass","duration":0.2}"#);
        assert_eq!(h.reply(30)["ok"], json!(true));
        h.send(r#"{"id":31,"cmd":"play_tone","hz":2000,"instrument":"violin","duration":5}"#);
        assert_eq!(h.reply(31)["ok"], json!(true));
    }

    #[test]
    fn tuner_streams_readings_and_excludes_capture() {
        let h = tuner_harness(vec![], mic_blocks(110.0, 30.0), false);
        let dir = temp_dir("tuner-busy");
        h.send(r#"{"id":1,"cmd":"tuner_start","a4_hz":442}"#);
        assert_eq!(h.reply(1), json!({"id":1,"ok":true,"rate":48000,"a4_hz":442.0}));
        h.send(r#"{"id":2,"cmd":"tuner_start"}"#);
        assert_eq!(h.reply(2)["error"]["code"], json!("busy"));
        h.send(&json!({"id":3,"cmd":"capture_start","dest_dir":dir}).to_string());
        assert_eq!(h.reply(3)["error"]["code"], json!("busy"));
        wait_for("a pitched reading", || h.events("tuner").iter().any(|e| e["hz"].is_number()));
        let ev = h.events("tuner").into_iter().find(|e| e["hz"].is_number()).unwrap();
        assert_eq!(ev["midi"], json!(45), "{ev}");
        // 110 Hz against A4 = 442 Hz: about −7.9 cents.
        assert!((ev["cents"].as_f64().unwrap() + 7.85).abs() <= 2.5, "{ev}");
        assert!(ev["clarity"].as_f64().unwrap() > 0.9 && ev["rms"].as_f64().unwrap() > 0.2, "{ev}");
        h.send(r#"{"id":4,"cmd":"tuner_stop"}"#);
        assert_eq!(h.reply(4)["stopped"], json!(true));
        let n = h.events("tuner").len();
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(h.events("tuner").len(), n, "readings after tuner_stop");
        assert!(h.events("tuner_stopped").is_empty());
        h.send(r#"{"id":5,"cmd":"tuner_stop"}"#);
        assert_eq!(h.reply(5)["stopped"], json!(false));
        // The capture may start now.
        h.send(&json!({"id":6,"cmd":"capture_start","dest_dir":dir}).to_string());
        assert_eq!(h.reply(6)["ok"], json!(true));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn tuner_is_busy_while_capturing() {
        let capture: Vec<Vec<f32>> = (0..5000).map(|_| stereo_tone(0.1, 0.5)).collect();
        let h = tuner_harness(capture, mic_blocks(110.0, 1.0), false);
        let dir = temp_dir("tuner-cap");
        h.send(&json!({"id":1,"cmd":"capture_start","dest_dir":dir}).to_string());
        assert_eq!(h.reply(1)["ok"], json!(true));
        h.send(r#"{"id":2,"cmd":"tuner_start"}"#);
        assert_eq!(h.reply(2)["error"]["code"], json!("busy"));
        h.send(r#"{"id":3,"cmd":"play_tone","hz":110}"#);
        assert_eq!(h.reply(3)["error"]["code"], json!("busy"));
        h.send(r#"{"id":4,"cmd":"capture_cancel"}"#);
        assert_eq!(h.reply(4)["cancelled"], json!(true));
        h.send(r#"{"id":5,"cmd":"tuner_start"}"#);
        assert_eq!(h.reply(5)["ok"], json!(true));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn microphone_end_reports_tuner_stopped_and_frees_the_tuner() {
        let h = tuner_harness(vec![], mic_blocks(196.0, 0.3), false);
        h.send(r#"{"id":1,"cmd":"tuner_start"}"#);
        assert_eq!(h.reply(1)["a4_hz"], json!(440.0));
        wait_for("tuner_stopped", || !h.events("tuner_stopped").is_empty());
        assert_eq!(h.events("tuner_stopped"), vec![json!({"event":"tuner_stopped","reason":"source_ended"})]);
        assert!(!h.events("tuner").is_empty());
        h.send(r#"{"id":2,"cmd":"tuner_stop"}"#);
        assert_eq!(h.reply(2)["stopped"], json!(false));
        // Startable again (this source is empty and ends at once).
        h.send(r#"{"id":3,"cmd":"tuner_start"}"#);
        assert_eq!(h.reply(3)["ok"], json!(true));
        wait_for("second tuner_stopped", || h.events("tuner_stopped").len() == 2);
    }

    #[test]
    fn failing_microphone_answers_and_frees_the_tuner() {
        let lines = Arc::new(Mutex::new(Vec::new()));
        let l2 = lines.clone();
        let out = Out::new(move |s| l2.lock().unwrap().push(serde_json::from_str(&s).unwrap()));
        let devices = Devices {
            capture: Arc::new(|| Box::new(BadBackend(Bad::ZeroChannels)) as Box<dyn Backend>),
            tuner: Arc::new(|| Box::new(BadBackend(Bad::FailAfter(Duration::from_millis(50)))) as Box<dyn Backend>),
            tone: crate::tone::tests::null_factory(false),
            rhythm: crate::rhythm::tests::pump_factory(false, None).0,
        };
        let h = Harness { engine: Engine::with_devices(out, devices), lines };
        h.send(r#"{"id":1,"cmd":"tuner_start"}"#);
        assert_eq!(h.reply(1)["error"]["code"], json!("no_audio_device"));
        wait_for("tuner slot freed", || !h.engine.tuning());
        h.send(r#"{"id":2,"cmd":"tuner_stop"}"#);
        assert_eq!(h.reply(2)["stopped"], json!(false));
        assert!(h.events("tuner_stopped").is_empty());
    }

    #[test]
    fn reference_tone_plays_stops_and_yields_to_the_song() {
        let h = tuner_harness(vec![], vec![], false);
        h.send(r#"{"id":1,"cmd":"play_tone","hz":82.41}"#);
        assert_eq!(h.reply(1), json!({"id":1,"ok":true,"hz":82.41,"instrument":"guitar","duration":2.2}));
        // Replaced by the next one.
        h.send(r#"{"id":2,"cmd":"play_tone","hz":440,"instrument":"violin","duration":1.0}"#);
        assert_eq!(h.reply(2), json!({"id":2,"ok":true,"hz":440.0,"instrument":"violin","duration":1.0}));
        h.send(r#"{"id":3,"cmd":"stop_tone"}"#);
        assert_eq!(h.reply(3)["stopped"], json!(true));
        h.send(r#"{"id":4,"cmd":"stop_tone"}"#);
        assert_eq!(h.reply(4)["stopped"], json!(false));
        // Works with no track; `play` stops it (and answers no_track here).
        h.send(r#"{"id":5,"cmd":"play_tone","hz":41.2,"instrument":"bass"}"#);
        assert_eq!(h.reply(5)["ok"], json!(true));
        h.send(r#"{"id":6,"cmd":"play"}"#);
        assert_eq!(h.reply(6)["error"]["code"], json!("no_track"));
        h.send(r#"{"id":7,"cmd":"stop_tone"}"#);
        assert_eq!(h.reply(7)["stopped"], json!(false));
        // A tone during the tuner is fine.
        let h = tuner_harness(vec![], mic_blocks(110.0, 10.0), false);
        h.send(r#"{"id":1,"cmd":"tuner_start"}"#);
        assert_eq!(h.reply(1)["ok"], json!(true));
        h.send(r#"{"id":2,"cmd":"play_tone","hz":110}"#);
        assert_eq!(h.reply(2)["ok"], json!(true));
    }

    #[test]
    fn capture_start_stops_the_reference_tone() {
        let capture: Vec<Vec<f32>> = (0..5000).map(|_| stereo_tone(0.1, 0.5)).collect();
        let h = tuner_harness(capture, vec![], false);
        let dir = temp_dir("tone-cap");
        h.send(r#"{"id":1,"cmd":"play_tone","hz":110,"duration":5}"#);
        assert_eq!(h.reply(1)["ok"], json!(true));
        h.send(&json!({"id":2,"cmd":"capture_start","dest_dir":dir}).to_string());
        assert_eq!(h.reply(2)["ok"], json!(true));
        // Our own tone must not be recorded: already stopped by capture_start.
        h.send(r#"{"id":3,"cmd":"stop_tone"}"#);
        assert_eq!(h.reply(3)["stopped"], json!(false));
        h.send(r#"{"id":4,"cmd":"capture_cancel"}"#);
        assert_eq!(h.reply(4)["cancelled"], json!(true));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn missing_output_device_fails_the_tone() {
        let h = tuner_harness(vec![], vec![], true);
        h.send(r#"{"id":1,"cmd":"play_tone","hz":196,"instrument":"guitar"}"#);
        assert_eq!(h.reply(1)["error"]["code"], json!("no_audio_device"));
        h.send(r#"{"id":2,"cmd":"stop_tone"}"#);
        assert_eq!(h.reply(2)["stopped"], json!(false));
    }

    #[test]
    fn quit_stops_tuner_and_tone() {
        let h = tuner_harness(vec![], mic_blocks(110.0, 30.0), false);
        h.send(r#"{"id":1,"cmd":"tuner_start"}"#);
        assert_eq!(h.reply(1)["ok"], json!(true));
        h.send(r#"{"id":2,"cmd":"play_tone","hz":110}"#);
        assert_eq!(h.reply(2)["ok"], json!(true));
        assert!(matches!(h.engine.handle_line(r#"{"id":3,"cmd":"quit"}"#), Control::Quit));
        assert_eq!(h.reply(3)["ok"], json!(true));
        assert!(!h.engine.tuning());
        let n = h.events("tuner").len();
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(h.events("tuner").len(), n, "readings after quit");
        assert!(h.events("tuner_stopped").is_empty());
        // EOF after quit (main calls shutdown again): idempotent.
        h.engine.shutdown();
        h.send(r#"{"id":4,"cmd":"tuner_stop"}"#);
        assert_eq!(h.reply(4)["stopped"], json!(false));
    }

    /// A 5/4 Take Five comping pattern at `bpm` (3 + 2, eighths).
    fn rhythm_start(id: i64, bpm: f64) -> String {
        let steps: Vec<Value> = (0..10)
            .map(|i| {
                let strum = match i {
                    0 | 6 => "D",
                    3 | 8 => "U",
                    _ => "-",
                };
                json!({"strum": strum, "kick": if i == 0 { 1.0 } else { 0.0 }, "snare": if i == 6 { 0.8 } else { 0.0 },
                       "hat": 0.5, "click": if i % 2 == 0 { 1.0 } else { 0.0 }})
            })
            .collect();
        json!({"id": id, "cmd": "rhythm_start", "bpm": bpm, "beats_per_bar": 5, "subdivision": 2, "swing": 0.2,
               "steps": steps, "chord_freqs": [77.78, 116.54, 155.56, 185.0, 233.08, 311.13]})
        .to_string()
    }

    #[test]
    fn rhythm_start_update_stop_and_validation() {
        let h = tuner_harness(vec![], vec![], false);
        for (id, bad) in [
            (1, r#"{"id":1,"cmd":"rhythm_start"}"#),
            (2, r#"{"id":2,"cmd":"rhythm_start","bpm":300,"beats_per_bar":4,"subdivision":1,"steps":[{}]}"#),
            (3, r#"{"id":3,"cmd":"rhythm_start","bpm":120,"beats_per_bar":13,"subdivision":1,"steps":[{}]}"#),
            (4, r#"{"id":4,"cmd":"rhythm_start","bpm":120,"beats_per_bar":4,"subdivision":1,"steps":[{"strum":"Z"}]}"#),
            (5, r#"{"id":5,"cmd":"rhythm_update","swing":0.9}"#),
            (6, r#"{"id":6,"cmd":"rhythm_preview_hit","kind":"cowbell"}"#),
            (7, r#"{"id":7,"cmd":"rhythm_preview_hit"}"#),
        ] {
            h.send(bad);
            assert_eq!(h.reply(id)["error"]["code"], json!("bad_request"), "{bad}");
        }
        h.send(r#"{"id":8,"cmd":"rhythm_update","bpm":100}"#);
        assert_eq!(h.reply(8)["updated"], json!(false));
        h.send(r#"{"id":9,"cmd":"rhythm_stop"}"#);
        assert_eq!(h.reply(9)["stopped"], json!(false));
        h.send(&rhythm_start(10, 220.0));
        assert_eq!(h.reply(10), json!({"id":10,"ok":true,"bpm":220.0,"total_steps":10}));
        // 5/4: the beats go 1..5, then bar 2.
        wait_for("bar 2", || h.events("rhythm_tick").iter().any(|t| t["bar"] == json!(2)));
        let beats: Vec<i64> = h
            .events("rhythm_tick")
            .iter()
            .filter(|t| t["bar"] == json!(1))
            .map(|t| t["beat"].as_i64().unwrap())
            .collect();
        assert_eq!(*beats.iter().max().unwrap(), 5, "{beats:?}");
        // Live update: new tempo and ramp, no restart.
        h.send(r#"{"id":11,"cmd":"rhythm_update","bpm":180,"ramp":{"target_bpm":200,"step_bpm":5,"every_bars":1},"mutes":{"click":true}}"#);
        assert_eq!(h.reply(11)["updated"], json!(true));
        wait_for("180+ BPM", || h.events("rhythm_tick").last().is_some_and(|t| t["bpm"].as_f64().unwrap() >= 180.0 && t["bpm"].as_f64().unwrap() < 220.0));
        assert!(h.events("rhythm_tick").last().unwrap()["bar"].as_i64().unwrap() >= 2, "restarted");
        h.send(r#"{"id":12,"cmd":"rhythm_update","ramp":null}"#);
        assert_eq!(h.reply(12)["updated"], json!(true));
        h.send(r#"{"id":13,"cmd":"rhythm_preview_hit","kind":"hat_open","velocity":0.5}"#);
        assert_eq!(h.reply(13), json!({"id":13,"ok":true,"played":true}));
        h.send(r#"{"id":14,"cmd":"rhythm_stop"}"#);
        assert_eq!(h.reply(14)["stopped"], json!(true));
        wait_for("final tick", || h.events("rhythm_tick").last().is_some_and(|t| t["playing"] == json!(false)));
        assert!(h.events("rhythm_stopped").is_empty());
    }

    #[test]
    fn rhythm_excludes_song_tuner_tone_and_capture() {
        let capture: Vec<Vec<f32>> = (0..5000).map(|_| stereo_tone(0.1, 0.5)).collect();
        let h = tuner_harness(capture, mic_blocks(110.0, 30.0), false);
        let dir = temp_dir("rhythm-cap");
        // rhythm_start stops the tuner and the reference tone.
        h.send(r#"{"id":1,"cmd":"tuner_start"}"#);
        assert_eq!(h.reply(1)["ok"], json!(true));
        h.send(r#"{"id":2,"cmd":"play_tone","hz":110,"duration":5}"#);
        assert_eq!(h.reply(2)["ok"], json!(true));
        h.send(&rhythm_start(3, 120.0));
        assert_eq!(h.reply(3)["ok"], json!(true));
        assert!(!h.engine.tuning(), "tuner still running");
        h.send(r#"{"id":4,"cmd":"stop_tone"}"#);
        assert_eq!(h.reply(4)["stopped"], json!(false));
        // tuner_start stops the rhythm.
        h.send(r#"{"id":5,"cmd":"tuner_start"}"#);
        assert_eq!(h.reply(5)["ok"], json!(true));
        h.send(r#"{"id":6,"cmd":"rhythm_stop"}"#);
        assert_eq!(h.reply(6)["stopped"], json!(false));
        // (The fake microphone's script was used up by the first session:
        // this one may already have ended on its own.)
        h.send(r#"{"id":7,"cmd":"tuner_stop"}"#);
        assert_eq!(h.reply(7)["ok"], json!(true));
        // play stops the rhythm (and answers no_track here).
        h.send(&rhythm_start(8, 120.0));
        assert_eq!(h.reply(8)["ok"], json!(true));
        h.send(r#"{"id":9,"cmd":"play"}"#);
        assert_eq!(h.reply(9)["error"]["code"], json!("no_track"));
        h.send(r#"{"id":10,"cmd":"rhythm_stop"}"#);
        assert_eq!(h.reply(10)["stopped"], json!(false));
        // capture_start stops the rhythm; while capturing, rhythm_start is busy.
        h.send(&rhythm_start(11, 120.0));
        assert_eq!(h.reply(11)["ok"], json!(true));
        h.send(&json!({"id":12,"cmd":"capture_start","dest_dir":dir}).to_string());
        assert_eq!(h.reply(12)["ok"], json!(true));
        h.send(r#"{"id":13,"cmd":"rhythm_stop"}"#);
        assert_eq!(h.reply(13)["stopped"], json!(false));
        h.send(&rhythm_start(14, 120.0));
        assert_eq!(h.reply(14)["error"]["code"], json!("busy"));
        h.send(r#"{"id":15,"cmd":"rhythm_preview_hit","kind":"kick"}"#);
        assert_eq!(h.reply(15)["error"]["code"], json!("busy"));
        h.send(r#"{"id":16,"cmd":"capture_cancel"}"#);
        assert_eq!(h.reply(16)["cancelled"], json!(true));
        wait_for("capture slot freed", || !h.engine.capturing());
        h.send(&rhythm_start(17, 120.0));
        assert_eq!(h.reply(17)["ok"], json!(true));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn quit_stops_the_rhythm_before_replying() {
        let h = tuner_harness(vec![], vec![], false);
        h.send(&rhythm_start(1, 200.0));
        assert_eq!(h.reply(1)["ok"], json!(true));
        wait_for("ticks", || h.events("rhythm_tick").len() > 3);
        assert!(matches!(h.engine.handle_line(r#"{"id":2,"cmd":"quit"}"#), Control::Quit));
        // Joined before the reply: no tick comes after it.
        assert!(h.engine.rhythm.is_shut_down());
        let after_reply = {
            let lines = h.lines.lock().unwrap();
            let at = lines.iter().position(|v| v["id"] == json!(2)).expect("quit reply");
            lines[at + 1..].iter().filter(|v| v["event"] == json!("rhythm_tick")).count()
        };
        assert_eq!(after_reply, 0);
        let n = h.events("rhythm_tick").len();
        std::thread::sleep(Duration::from_millis(80));
        assert_eq!(h.events("rhythm_tick").len(), n, "ticks after quit");
        assert!(h.events("rhythm_stopped").is_empty());
        h.engine.shutdown();
    }

    #[test]
    fn missing_output_device_fails_the_rhythm() {
        let h = tuner_harness(vec![], vec![], true);
        h.send(&rhythm_start(1, 120.0));
        assert_eq!(h.reply(1)["error"]["code"], json!("no_audio_device"));
        h.send(r#"{"id":2,"cmd":"rhythm_preview_hit","kind":"strum_d","chord_freqs":[110,165,220]}"#);
        assert_eq!(h.reply(2)["error"]["code"], json!("no_audio_device"));
    }

    fn stereo_tone(secs: f64, amp: f32) -> Vec<f32> {
        (0..(secs * 8000.0) as usize)
            .flat_map(|i| {
                let v = amp * (i as f32 * 0.3).sin();
                [v, v]
            })
            .collect()
    }

    #[test]
    fn capture_records_saves_and_loads() {
        let mut script: Vec<Vec<f32>> = (0..30).map(|_| stereo_tone(0.1, 0.5)).collect();
        script.extend((0..2000).map(|_| stereo_tone(0.1, 0.0)));
        let h = fake_harness(script);
        let dir = temp_dir("cap");
        h.send(r#"{"id":1,"cmd":"capture_stop"}"#);
        assert_eq!(h.reply(1)["error"]["code"], json!("not_capturing"));
        h.send(&json!({"id":2,"cmd":"capture_start","dest_dir":dir,"max_seconds":60}).to_string());
        assert_eq!(h.reply(2), json!({"id":2,"ok":true,"rate":8000,"channels":2}));
        h.send(&json!({"id":3,"cmd":"capture_start","dest_dir":dir}).to_string());
        assert_eq!(h.reply(3)["error"]["code"], json!("busy"));
        h.send(r#"{"id":4,"cmd":"play"}"#);
        assert_eq!(h.reply(4)["error"]["code"], json!("busy"));
        // Auto-stop after 10 s of silence following the 3 s of sound.
        let t0 = Instant::now();
        while h.events("capture_stopped").is_empty() {
            assert!(t0.elapsed() < Duration::from_secs(30), "no auto stop");
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(h.events("capture_stopped")[0]["reason"], json!("silence"));
        let levels = h.events("capture");
        assert!(levels.len() >= 60, "{} level events", levels.len());
        assert_eq!(levels[0]["silent"], json!(false));
        assert!(levels[0]["level_rms"].as_f64().unwrap() > 0.3);
        assert_eq!(levels.last().unwrap()["silent"], json!(true));
        h.send(r#"{"id":5,"cmd":"capture_stop"}"#);
        let r = h.reply(5);
        assert_eq!(r["ok"], json!(true), "{r}");
        assert_eq!(r["source"], json!("capture"));
        assert_eq!(r["sample_rate"], json!(8000));
        assert!((r["duration"].as_f64().unwrap() - 4.0).abs() < 0.25, "{r}");
        assert!(dir.join("audio.wav").is_file());
        assert_eq!(r["audio_path"], json!(dir.join("audio.wav")));
        // It is the current track now.
        h.send(r#"{"id":6,"cmd":"seek","position":1.0}"#);
        assert_eq!(h.reply(6)["ok"], json!(true));
        h.send(r#"{"id":7,"cmd":"capture_cancel"}"#);
        assert_eq!(h.reply(7)["error"]["code"], json!("not_capturing"));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn capture_cancel_and_bad_params() {
        let script: Vec<Vec<f32>> = (0..5000).map(|_| stereo_tone(0.1, 0.5)).collect();
        let h = fake_harness(script);
        let dir = temp_dir("cap2");
        h.send(r#"{"id":1,"cmd":"capture_start"}"#);
        assert_eq!(h.reply(1)["error"]["code"], json!("bad_request"));
        h.send(&json!({"id":2,"cmd":"capture_start","dest_dir":dir,"max_seconds":7201}).to_string());
        assert_eq!(h.reply(2)["error"]["code"], json!("bad_request"));
        h.send(&json!({"id":3,"cmd":"capture_start","dest_dir":"rel/dir"}).to_string());
        assert_eq!(h.reply(3)["error"]["code"], json!("bad_request"));
        h.send(&json!({"id":4,"cmd":"capture_start","dest_dir":dir,"stop_on_silence":false}).to_string());
        assert_eq!(h.reply(4)["ok"], json!(true));
        std::thread::sleep(Duration::from_millis(50));
        h.send(r#"{"id":5,"cmd":"capture_cancel"}"#);
        assert_eq!(h.reply(5)["cancelled"], json!(true));
        assert!(!dir.join("audio.wav").exists());
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn cancelled_job_never_commits() {
        let slot = Mutex::new(None);
        let job = Arc::new(Job { cancel: Arc::new(AtomicBool::new(false)) });
        *slot.lock().unwrap() = Some(job.clone());
        // The job finished its work, then cancel arrived before the commit.
        job.cancel.store(true, Ordering::SeqCst);
        let mut committed = false;
        let r = Engine::finish_job(&slot, &job, Ok(1), |_| {
            committed = true;
            Ok(json!({}))
        });
        assert_eq!(r.unwrap_err().code, ErrorCode::Cancelled);
        assert!(!committed);
        assert!(slot.lock().unwrap().is_none());
    }

    /// agy r1 #8: once `cancel` answered `cancelled: true`, a job that then
    /// fails (a silent capture, an unreadable file, even a panic) answers
    /// `cancelled` too, not its own error. Without a cancel the error stays.
    #[test]
    fn cancelled_job_that_fails_answers_cancelled() {
        for code in [ErrorCode::NothingCaptured, ErrorCode::Io, ErrorCode::Internal] {
            let slot = Mutex::new(None);
            let job = Arc::new(Job { cancel: Arc::new(AtomicBool::new(false)) });
            *slot.lock().unwrap() = Some(job.clone());
            job.cancel.store(true, Ordering::SeqCst);
            let r: EResult<Value> = Engine::finish_job(&slot, &job, err::<i32>(code, "failed"), |_| Ok(json!({})));
            assert_eq!(r.unwrap_err().code, ErrorCode::Cancelled, "{code:?}");
            assert!(slot.lock().unwrap().is_none());
            let job = Arc::new(Job { cancel: Arc::new(AtomicBool::new(false)) });
            *slot.lock().unwrap() = Some(job.clone());
            let r: EResult<Value> = Engine::finish_job(&slot, &job, err::<i32>(code, "failed"), |_| Ok(json!({})));
            assert_eq!(r.unwrap_err().code, code);
        }
    }

    /// agy r1 #7: a capture that failed to start frees the `capture_stop`
    /// job it reserved while it still holds the capture slot. It used to free
    /// the slot first, so a new capture could start and reserve its own save
    /// job in between, and this release then took that job away (the new
    /// save ran outside the job slot and could not be cancelled). Here the
    /// release is held up (save-job lock): the slot must not be free meanwhile.
    #[test]
    fn failed_capture_releases_its_job_before_freeing_the_slot() {
        use std::sync::TryLockError;
        let (player_tx, _player_rx) = mpsc::channel();
        let job = Arc::new(Job { cancel: Arc::new(AtomicBool::new(false)) });
        let sink = Arc::new(CaptureSink {
            out: Out::new(|_| {}),
            dest_dir: PathBuf::from("/nonexistent"),
            player_tx,
            track_slot: Arc::new(Mutex::new(None)),
            mix_cancel: Arc::new(Mutex::new(None)),
            capture_slot: Arc::new(Mutex::new(Some(CapState::Finishing))),
            save_job: Arc::new(Mutex::new(Some(job.clone()))),
            job_slot: Arc::new(Mutex::new(Some(job))),
        });
        let (_ctl_tx, ctl_rx) = mpsc::channel::<Ctl>();
        let hold = sink.save_job.lock().unwrap();
        let s2 = sink.clone();
        let h = std::thread::spawn(move || s2.fail_pending(&ctl_rx, "test"));
        let start = Instant::now();
        loop {
            match sink.capture_slot.try_lock() {
                Ok(cap) => assert!(cap.is_some(), "capture slot free while the old job was still reserved"),
                Err(TryLockError::WouldBlock) => {
                    // Held across the release, not just for a moment.
                    std::thread::sleep(Duration::from_millis(100));
                    match sink.capture_slot.try_lock() {
                        Err(TryLockError::WouldBlock) => break,
                        Ok(cap) => panic!("capture slot released before the job (free: {})", cap.is_none()),
                        Err(e) => panic!("{e}"),
                    }
                }
                Err(e) => panic!("{e}"),
            }
            assert!(start.elapsed() < Duration::from_secs(5), "fail_pending never took the capture slot");
            std::thread::yield_now();
        }
        drop(hold);
        h.join().unwrap();
        assert!(sink.capture_slot.lock().unwrap().is_none());
        assert!(sink.save_job.lock().unwrap().is_none());
        assert!(sink.job_slot.lock().unwrap().is_none());
    }

    fn silent_track(secs: f64) -> Track {
        let rate = 44100u32;
        let frames = (secs * rate as f64) as usize;
        Track {
            id: NEXT_TRACK_ID.fetch_add(1, Ordering::Relaxed),
            mono: vec![0.0; (secs * ANALYSIS_RATE as f64) as usize],
            pcm: Arc::new(vec![0.0; frames]),
            duration: secs,
            sample_rate: rate,
            channels: 1,
            audio_path: PathBuf::from("/nonexistent/song.wav"),
            title: None,
            genre: None,
            reused: None,
            source: None,
            analysis: Mutex::new(None),
            tag: Mutex::new(None),
        }
    }

    /// agy r1 #16: a cancel during the first tagging of a track answers
    /// `cancelled` right after it, so the stage no longer reports the jump to
    /// 15 % (or 40.5 % for `melody` with beats) or starts its threads first.
    #[test]
    fn cancel_during_tagging_stops_before_the_stage() {
        let track = silent_track(13.0);
        // Already cancelled, and cancelled at the first tagging report.
        let cancel = AtomicBool::new(true);
        let mut reports = Vec::new();
        let r = tag_for_job(&track, &cancel, &mut |f| reports.push(f));
        assert_eq!(r.unwrap_err().code, ErrorCode::Cancelled);
        assert!(reports.iter().all(|f| *f < TAG_SHARE), "{reports:?}");
        let cancel = AtomicBool::new(false);
        let r = tag_for_job(&track, &cancel, &mut |_| cancel.store(true, Ordering::SeqCst));
        assert_eq!(r.unwrap_err().code, ErrorCode::Cancelled);
        // Not cancelled: the tagging share as before.
        let (_, base) = tag_for_job(&track, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert_eq!(base, TAG_SHARE);
        let short = silent_track(5.0);
        assert_eq!(tag_for_job(&short, &AtomicBool::new(false), &mut |_| {}).unwrap().1, 0.0);
        assert_eq!(tag_for_job(&short, &AtomicBool::new(true), &mut |_| {}).unwrap_err().code, ErrorCode::Cancelled);
    }

    /// agy r1 #18: `progress` never goes back within a stage (a YouTube
    /// client fallback restarts its download at 0); a NaN counts as no step.
    #[test]
    fn progress_never_goes_back() {
        let lines = Arc::new(Mutex::new(Vec::<Value>::new()));
        let l2 = lines.clone();
        let mut send = progress_sender(Out::new(move |s| l2.lock().unwrap().push(serde_json::from_str(&s).unwrap())), "download");
        send(f64::NAN);
        send(0.5);
        std::thread::sleep(Duration::from_millis(260));
        send(0.1);
        std::thread::sleep(Duration::from_millis(260));
        send(0.6);
        send(1.0);
        let got: Vec<f64> = lines.lock().unwrap().iter().map(|v| v["fraction"].as_f64().unwrap()).collect();
        assert!(got.windows(2).all(|w| w[0] <= w[1]), "{got:?}");
        assert_eq!(got, vec![0.0, 0.5, 0.5, 0.6, 1.0]);
    }

    /// agy r1 #19: a 120-minute track has up to 28 800 beats (240 BPM); the
    /// old cap of 5 000 refused the melody/band backfill of a long track and
    /// dropped its cached chords and sections.
    #[test]
    fn long_track_lists_are_accepted() {
        let n = 28_800;
        let beats: Vec<f64> = (0..n).map(|i| i as f64 * 0.25).collect();
        let chords: Vec<Value> =
            (0..n).map(|i| json!({"start": i as f64 * 0.25, "end": (i + 1) as f64 * 0.25, "label": "C"})).collect();
        let sections: Vec<Value> =
            (0..n).map(|i| json!({"start": i as f64 * 0.25, "end": (i + 1) as f64 * 0.25, "kind": "solo"})).collect();
        let req = |k: &str, v: Value| Request { id: json!(1), cmd: "band".into(), params: [(k.to_string(), v)].into_iter().collect() };
        assert_eq!(Engine::melody_beats_param(&req("beats", json!(beats))).unwrap().unwrap().len(), n);
        assert_eq!(Engine::parse_chords_value(&json!(chords)).unwrap().len(), n);
        assert_eq!(Engine::parse_sections_value(&json!(sections)).unwrap().len(), n);
        let too_many: Vec<f64> = (0..=MAX_LIST_ENTRIES).map(|i| i as f64).collect();
        assert_eq!(Engine::melody_beats_param(&req("beats", json!(too_many))).unwrap_err().code, ErrorCode::BadRequest);
        let too_many: Vec<Value> = (0..=MAX_LIST_ENTRIES).map(|_| json!({"start": 0.0, "end": 1.0, "label": "C"})).collect();
        assert_eq!(Engine::parse_chords_value(&json!(too_many)).unwrap_err().code, ErrorCode::BadRequest);
    }

    #[test]
    fn panicking_job_replies_internal_and_frees_the_slot() {
        let h = Harness::new();
        let job = h.engine.begin_job().unwrap();
        h.engine
            .spawn_job("t", job, json!(77), |_| -> EResult<i32> { panic!("boom") }, |_| json!({}))
            .unwrap();
        assert_eq!(h.reply(77)["error"]["code"], json!("internal"));
        h.send(r#"{"id":78,"cmd":"analyse"}"#);
        assert_eq!(h.reply(78)["error"]["code"], json!("no_track"));
    }

    #[test]
    fn analyse_is_busy_while_loading() {
        let h = Harness::new();
        let dir = temp_dir("eng-busy-an");
        let p = dir.join("long.wav");
        write_wav(&p, &vec![0.05; 44100 * 300], 1, 44100);
        h.send(&json!({"id":1,"cmd":"load","path":p}).to_string());
        h.send(r#"{"id":2,"cmd":"analyse"}"#);
        assert_eq!(h.reply(2)["error"]["code"], json!("busy"));
        h.send(r#"{"id":3,"cmd":"cancel"}"#);
        h.reply(1);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn nan_wav_does_not_wedge_the_engine() {
        let h = Harness::new();
        let dir = temp_dir("eng-nan");
        let p = dir.join("nan.wav");
        let mut v: Vec<f32> = (0..44100).map(|i| (i as f32 * 0.05).sin() * 0.5).collect();
        v[10] = f32::NAN;
        let data: Vec<u8> = v.iter().flat_map(|x| x.to_le_bytes()).collect();
        crate::decode::tests::write_wav_raw(&p, &data, 1, 44100, 3, 32);
        h.send(&json!({"id":1,"cmd":"load","path":p}).to_string());
        assert_eq!(h.reply(1)["ok"], json!(true));
        h.send(r#"{"id":2,"cmd":"analyse"}"#);
        let a = h.reply(2);
        assert_eq!(a["ok"], json!(true));
        assert!(a["tuning_cents"].is_number());
        std::fs::remove_dir_all(dir).ok();
    }

    /// Backends that misbehave on start.
    enum Bad {
        FailAfter(Duration),
        Panic,
        ZeroChannels,
    }
    struct BadBackend(Bad);
    impl Backend for BadBackend {
        fn start(&mut self, _tx: mpsc::SyncSender<Vec<f32>>) -> EResult<Format> {
            match self.0 {
                Bad::FailAfter(d) => {
                    std::thread::sleep(d);
                    err(ErrorCode::NoAudioDevice, "PipeWire is not running")
                }
                Bad::Panic => panic!("backend panic"),
                Bad::ZeroChannels => Ok(Format { rate: 48000, channels: 0 }),
            }
        }
        fn stop(&mut self) {}
    }

    fn bad_harness(make: fn() -> Bad) -> Harness {
        let lines = Arc::new(Mutex::new(Vec::new()));
        let l2 = lines.clone();
        let out = Out::new(move |s| l2.lock().unwrap().push(serde_json::from_str(&s).unwrap()));
        let factory = Arc::new(move || Box::new(BadBackend(make())) as Box<dyn Backend>);
        Harness { engine: Engine::with_backend(out, factory), lines }
    }

    #[test]
    fn stop_or_cancel_during_failed_start_gets_a_reply() {
        let h = bad_harness(|| Bad::FailAfter(Duration::from_millis(200)));
        let dir = temp_dir("cap-fail");
        h.send(&json!({"id":1,"cmd":"capture_start","dest_dir":dir}).to_string());
        h.send(r#"{"id":2,"cmd":"capture_cancel"}"#);
        h.send(r#"{"id":3,"cmd":"capture_stop"}"#);
        assert_eq!(h.reply(1)["error"]["code"], json!("no_audio_device"));
        assert_eq!(h.reply(2)["ok"], json!(false));
        assert_eq!(h.reply(3)["ok"], json!(false));
        // Nothing stays reserved.
        h.send(r#"{"id":4,"cmd":"analyse"}"#);
        assert_eq!(h.reply(4)["error"]["code"], json!("no_track"));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn panicking_capture_backend_does_not_wedge() {
        let h = bad_harness(|| Bad::Panic);
        let dir = temp_dir("cap-panic");
        h.send(&json!({"id":1,"cmd":"capture_start","dest_dir":dir}).to_string());
        assert_eq!(h.reply(1)["error"]["code"], json!("internal"));
        h.send(&json!({"id":2,"cmd":"capture_start","dest_dir":dir}).to_string());
        assert_eq!(h.reply(2)["error"]["code"], json!("internal"), "not busy");
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn zero_channel_capture_format_is_refused() {
        let h = bad_harness(|| Bad::ZeroChannels);
        let dir = temp_dir("cap-zero");
        h.send(&json!({"id":1,"cmd":"capture_start","dest_dir":dir}).to_string());
        assert_eq!(h.reply(1)["error"]["code"], json!("no_audio_device"));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn second_stop_is_answered_and_saving_blocks_loads() {
        let script: Vec<Vec<f32>> = (0..20000).map(|_| stereo_tone(0.1, 0.5)).collect();
        let h = fake_harness(script);
        let dir = temp_dir("cap-2stop");
        h.send(&json!({"id":1,"cmd":"capture_start","dest_dir":dir,"max_seconds":900}).to_string());
        assert_eq!(h.reply(1)["ok"], json!(true));
        std::thread::sleep(Duration::from_millis(300));
        h.send(r#"{"id":2,"cmd":"capture_stop"}"#);
        h.send(r#"{"id":3,"cmd":"capture_stop"}"#);
        h.send(r#"{"id":4,"cmd":"capture_cancel"}"#);
        assert_eq!(h.reply(2)["source"], json!("capture"));
        for id in [3, 4] {
            let code = h.reply(id)["error"]["code"].clone();
            assert!(code == json!("busy") || code == json!("not_capturing"), "{id}: {code}");
        }
        std::fs::remove_dir_all(dir).ok();
    }

    /// agy M5: a `cancel` while `capture_stop` saves wins atomically: when
    /// it answered `cancelled: true`, the stop answers `cancelled` and no
    /// `audio.wav` (nor a temporary file) is left; the recording used to be
    /// written and renamed into place before the cancel was looked at.
    #[test]
    fn cancel_while_saving_leaves_no_audio_file() {
        let mut seen_cancel = false;
        for round in 0..3 {
            // 1000 s of stereo 8 kHz tone in 10 s blocks: saving takes a while.
            let script: Vec<Vec<f32>> = (0..100).map(|_| stereo_tone(10.0, 0.5)).collect();
            let h = fake_harness(script);
            let dir = temp_dir(&format!("cap-cancel-{round}"));
            h.send(&json!({"id":1,"cmd":"capture_start","dest_dir":dir,"stop_on_silence":false}).to_string());
            assert_eq!(h.reply(1)["ok"], json!(true));
            std::thread::sleep(Duration::from_millis(400));
            h.send(r#"{"id":2,"cmd":"capture_stop"}"#);
            h.send(r#"{"id":3,"cmd":"cancel"}"#);
            let (stop, cancel) = (h.reply(2), h.reply(3));
            let files: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name()).collect();
            if cancel["cancelled"] == json!(true) {
                seen_cancel = true;
                assert_eq!(stop["error"]["code"], json!("cancelled"), "{stop}");
                assert!(files.is_empty(), "left behind: {files:?}");
            } else {
                assert_eq!(stop["ok"], json!(true), "{stop}");
                assert_eq!(files, vec![std::ffi::OsString::from("audio.wav")]);
            }
            std::fs::remove_dir_all(dir).ok();
            if seen_cancel {
                break;
            }
        }
        assert!(seen_cancel, "the cancel never reached the save");
    }

    #[test]
    fn capture_stop_waits_for_a_running_load() {
        let script: Vec<Vec<f32>> = (0..20000).map(|_| stereo_tone(0.1, 0.5)).collect();
        let h = fake_harness(script);
        let dir = temp_dir("cap-load");
        let p = dir.join("long.wav");
        write_wav(&p, &vec![0.05; 44100 * 300], 1, 44100);
        h.send(&json!({"id":1,"cmd":"capture_start","dest_dir":dir}).to_string());
        assert_eq!(h.reply(1)["ok"], json!(true));
        h.send(&json!({"id":2,"cmd":"load","path":p}).to_string());
        h.send(r#"{"id":3,"cmd":"capture_stop"}"#);
        assert_eq!(h.reply(3)["error"]["code"], json!("busy"));
        h.send(r#"{"id":4,"cmd":"cancel"}"#);
        h.reply(2);
        h.send(r#"{"id":5,"cmd":"capture_stop"}"#);
        assert_eq!(h.reply(5)["source"], json!("capture"));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn tiny_max_seconds_is_rejected() {
        let h = fake_harness(vec![]);
        let dir = temp_dir("cap-tiny");
        h.send(&json!({"id":1,"cmd":"capture_start","dest_dir":dir,"max_seconds":0.1}).to_string());
        assert_eq!(h.reply(1)["error"]["code"], json!("bad_request"));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn symlinked_dest_dir_with_trailing_slash_is_refused() {
        let h = fake_harness(vec![]);
        let dir = temp_dir("cap-link");
        std::fs::create_dir_all(dir.join("outside")).unwrap();
        std::os::unix::fs::symlink(dir.join("outside"), dir.join("link")).unwrap();
        let d = format!("{}/link/", dir.display());
        h.send(&json!({"id":1,"cmd":"capture_start","dest_dir":d}).to_string());
        assert_eq!(h.reply(1)["error"]["code"], json!("io"));
        std::fs::write(dir.join("outside/audio.m4a"), b"x").unwrap();
        let d = format!("{}/link/.", dir.display());
        h.send(&json!({"id":2,"cmd":"load","url":"https://youtu.be/dQw4w9WgXcQ","dest_dir":d}).to_string());
        assert_eq!(h.reply(2)["error"]["code"], json!("io"));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn melody_accepts_optional_beats_and_key_and_rejects_bad_params() {
        let h = Harness::new();
        let dir = temp_dir("eng-mel-params");
        let p = song_wav(&dir);
        h.send(&json!({"id":1,"cmd":"load","path":p}).to_string());
        assert_eq!(h.reply(1)["ok"], json!(true));
        // Bad params → bad_request.
        h.send(r#"{"id":2,"cmd":"melody","beats":"nope"}"#);
        assert_eq!(h.reply(2)["error"]["code"], json!("bad_request"));
        h.send(r#"{"id":3,"cmd":"melody","beats":[-1.0]}"#);
        assert_eq!(h.reply(3)["error"]["code"], json!("bad_request"));
        h.send(r#"{"id":4,"cmd":"melody","key":{"root":"H","mode":"minor"}}"#);
        assert_eq!(h.reply(4)["error"]["code"], json!("bad_request"));
        h.send(r#"{"id":5,"cmd":"melody","key":{"root":"E","mode":"dorian"}}"#);
        assert_eq!(h.reply(5)["error"]["code"], json!("bad_request"));
        h.send(r#"{"id":55,"cmd":"melody","capture":"turbo"}"#);
        assert_eq!(h.reply(55)["error"]["code"], json!("bad_request"));
        h.send(r#"{"id":56,"cmd":"analyse","capture":42}"#);
        assert_eq!(h.reply(56)["error"]["code"], json!("bad_request"));
        // Valid beats + key without prior analyse (defaults to capture: "max").
        h.send(r#"{"id":6,"cmd":"melody","beats":[0.0,0.5,1.0,1.5,2.0],"key":{"root":"G","mode":"major"}}"#);
        let m = h.reply(6);
        assert_eq!(m["ok"], json!(true), "{m}");
        assert_eq!(m["capture"], json!("max"), "{m}");
        assert!(m["notes"].is_array() && m["sections"].is_array(), "{m}");
        assert!(h.events("progress").iter().any(|e| e["stage"] == json!("melody")));
        // Explicit capture levels ("standard", "high").
        h.send(r#"{"id":7,"cmd":"melody","capture":"standard"}"#);
        let ms = h.reply(7);
        assert_eq!(ms["ok"], json!(true), "{ms}");
        assert_eq!(ms["capture"], json!("standard"), "{ms}");
        h.send(r#"{"id":8,"cmd":"analyse","capture":"high"}"#);
        let ah = h.reply(8);
        assert_eq!(ah["ok"], json!(true), "{ah}");
        assert_eq!(ah["melody"]["capture"], json!("high"), "{ah}");
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn set_mix_mutes_valid_channels_and_ignores_unknown_names() {
        let h = Harness::new();
        // Before loading a track → no_track.
        h.send(r#"{"id":1,"cmd":"set_mix","muted":["violin"]}"#);
        assert_eq!(h.reply(1)["error"]["code"], json!("no_track"));

        let dir = temp_dir("eng-set-mix");
        let p = song_wav(&dir);
        h.send(&json!({"id":2,"cmd":"load","path":p}).to_string());
        assert_eq!(h.reply(2)["ok"], json!(true));

        // Bad type → bad_request.
        h.send(r#"{"id":3,"cmd":"set_mix","muted":"violin"}"#);
        assert_eq!(h.reply(3)["error"]["code"], json!("bad_request"));

        // Valid channels + unknown channel ignored gracefully.
        h.send(r#"{"id":4,"cmd":"set_mix","muted":["violin","bass","future_instrument","lead"]}"#);
        let r4 = h.reply(4);
        assert_eq!(r4["ok"], json!(true), "{r4}");
        assert_eq!(r4["muted"], json!(["violin", "bass", "lead"]));

        // Unmute all returns cleanly.
        h.send(r#"{"id":5,"cmd":"set_mix","muted":[]}"#);
        let r5 = h.reply(5);
        assert_eq!(r5["ok"], json!(true), "{r5}");
        assert_eq!(r5["muted"], json!([]));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn set_mix_answers_on_a_malformed_sibling_analysis_json() {
        // Reversed spans, huge, negative and non-numeric times in a reopened song's
        // analysis.json used to slice a reversed / overflowing frame range and kill the
        // mixer thread without a reply (set_mix then waited for the RPC timeout).
        let h = Harness::new();
        let dir = temp_dir("eng-set-mix-bad-json");
        let p = song_wav(&dir);
        let bad = json!({
            "melody": {"notes": [
                {"start": 5.0, "end": 0.1, "midi": 64, "instrument": "violin"},
                {"start": 0.1, "end": 1e300, "midi": 64, "instrument": "violin"},
                {"start": -3.0, "end": 1.0, "midi": 64, "instrument": "violin"},
                {"start": 0.2, "end": 0.9, "midi": 99999, "instrument": "violin"},
                {"start": 0.2, "end": 0.9, "midi": 64, "instrument": "violin"}
            ]},
            "band": {
                "bass": [{"start": 9.0, "end": 1.0, "midi": 40}, {"start": 0.0, "end": 1e300, "midi": 40}],
                "drums": [{"time": 1e300}, {"time": -1.0}, {"time": 0.5}]
            }
        });
        std::fs::write(dir.join("analysis.json"), bad.to_string()).unwrap();
        h.send(&json!({"id":1,"cmd":"load","path":p}).to_string());
        assert_eq!(h.reply(1)["ok"], json!(true));
        h.send(r#"{"id":2,"cmd":"set_mix","muted":["violin","bass","drums"]}"#);
        let r = h.reply(2);
        assert_eq!(r["ok"], json!(true), "{r}");
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn guarded_turns_a_worker_panic_into_an_internal_error() {
        let r = guarded("the YouTube search", || panic!("boom"));
        let e = r.unwrap_err();
        assert_eq!(e.code.as_str(), "internal");
        assert!(e.message.contains("the YouTube search failed"), "{}", e.message);
        assert_eq!(guarded("x", || Ok(json!(1))).unwrap(), json!(1));
    }

    #[test]
    fn melody_uses_the_detected_beats_per_bar() {
        assert_eq!(beats_per_bar_of(&json!("5/4")), Some(5));
        assert_eq!(beats_per_bar_of(&json!("6/8")), Some(6));
        assert_eq!(beats_per_bar_of(&json!("3/4")), Some(3));
        for bad in [json!(null), json!("4"), json!("x/4"), json!("1/4"), json!("13/8"), json!(5)] {
            assert_eq!(beats_per_bar_of(&bad), None, "{bad}");
        }
    }
}
