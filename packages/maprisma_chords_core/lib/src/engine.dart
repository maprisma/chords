/// Client for the `maprisma-chords-engine` subprocess (JSON lines on stdin/stdout),
/// plus [FakeEngine] for deterministic in-memory tests.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'band.dart';
import 'line_splitter.dart';
import 'melody.dart';
import 'song.dart';
import 'theory.dart';
import 'tuner.dart' show tunerHzInRange;

/// Error returned by the audio engine or transport layer.
final class EngineError implements Exception {
  EngineError(this.code, this.message);

  /// Protocol error codes: `unsupported_format`, `youtube_unavailable`,
  /// `network`, `too_long`, `no_audio_device`, `cancelled`, plus client codes
  /// (`timeout`, `process_exited`, `protocol`, `disposed`, `spawn_failed`).
  final String code;
  final String message;

  @override
  String toString() => 'EngineError($code): $message';
}

/// Reply to the `hello` command.
final class EngineHello {
  EngineHello({
    required this.version,
    required List<String> formats,
    required this.youtube,
  }) : formats = List<String>.unmodifiable(formats);

  final String version;
  final List<String> formats;
  final bool youtube;

  Map<String, Object?> toJson() => {
    'version': version,
    'formats': formats,
    'youtube': youtube,
  };

  factory EngineHello.fromJson(Map<String, Object?> json) {
    final rawVersion = json['version'];
    if (rawVersion != null && rawVersion is! String) {
      throw EngineError('protocol', 'Invalid hello version: $rawVersion');
    }
    final version = (rawVersion as String?) ?? '0.0.0';
    final rawFormats = json['formats'];
    if (rawFormats != null && rawFormats is! List) {
      throw EngineError('protocol', 'Invalid hello formats: $rawFormats');
    }
    final formats = <String>[];
    if (rawFormats is List) {
      for (final f in rawFormats) {
        if (f is! String) {
          throw EngineError('protocol', 'Invalid format entry in hello: $f');
        }
        formats.add(f);
      }
    }
    final rawYoutube = json['youtube'];
    if (rawYoutube != null && rawYoutube is! bool) {
      throw EngineError('protocol', 'Invalid hello youtube flag: $rawYoutube');
    }
    final youtube = (rawYoutube as bool?) ?? false;
    return EngineHello(version: version, formats: formats, youtube: youtube);
  }
}

/// Reply to the `load` command.
final class EngineLoadResult {
  const EngineLoadResult({
    this.title,
    required this.duration,
    required this.sampleRate,
    required this.audioPath,
    this.genre,
  });

  final String? title;
  final double duration;
  final int sampleRate;
  final String audioPath;

  /// A local file's genre tag (at most [maxGenreChars] characters), `null` when it has none.
  final String? genre;

  /// The longest genre a reply may carry (longer ones are cut).
  static const maxGenreChars = 80;

  Map<String, Object?> toJson() => {
    if (title != null) 'title': title,
    'duration': duration,
    'sample_rate': sampleRate,
    'audio_path': audioPath,
    if (genre != null) 'genre': genre,
  };

  factory EngineLoadResult.fromJson(Map<String, Object?> json) {
    final rawDuration = json['duration'];
    final rawSampleRate = json['sample_rate'];
    final rawAudioPath = json['audio_path'];
    final rawTitle = json['title'];
    if (rawDuration is! num ||
        rawSampleRate is! num ||
        rawAudioPath is! String ||
        (rawTitle != null && rawTitle is! String)) {
      throw EngineError('protocol', 'Invalid load reply: $json');
    }
    final duration = rawDuration.toDouble();
    // `1e400` decodes to Infinity: toInt() would throw UnsupportedError, not a protocol error
    if (!rawSampleRate.isFinite || !duration.isFinite || duration < 0) {
      throw EngineError('protocol', 'Invalid load reply values: $json');
    }
    final sampleRate = rawSampleRate.toInt();
    if (sampleRate <= 0) throw EngineError('protocol', 'Invalid load reply values: $json');
    // optional and additive (older engines have none): anything but a non-blank string is none
    final rawGenre = json['genre'];
    String? genre;
    if (rawGenre is String && rawGenre.trim().isNotEmpty) {
      final runes = rawGenre.trim().runes;
      genre = String.fromCharCodes(runes.take(maxGenreChars)).trim();
    }
    return EngineLoadResult(
      title: rawTitle as String?,
      duration: duration,
      sampleRate: sampleRate,
      audioPath: rawAudioPath,
      genre: genre,
    );
  }
}

/// Stage reported in a [ProgressEvent].
enum EngineProgressStage {
  download,
  decode,
  analyse,
  melody,
  band;

  static EngineProgressStage parse(String value) {
    for (final s in values) {
      if (s.name == value) return s;
    }
    throw FormatException('Unknown progress stage: "$value"');
  }
}

/// Unsolicited event emitted by the engine on stdout (`{"event":"…",…}`).
sealed class EngineEvent {
  const EngineEvent();
}

/// Progress update during `load` or `analyse`.
final class ProgressEvent extends EngineEvent {
  const ProgressEvent({required this.stage, required this.fraction});

  final EngineProgressStage stage;
  final double fraction;

  @override
  String toString() => 'ProgressEvent(${stage.name}, $fraction)';

  @override
  bool operator ==(Object other) =>
      other is ProgressEvent && stage == other.stage && fraction == other.fraction;

  @override
  int get hashCode => Object.hash(stage, fraction);
}

/// Playback position update (~30 ms cadence while playing).
final class PositionEvent extends EngineEvent {
  const PositionEvent({required this.t, required this.playing});

  final double t;
  final bool playing;

  @override
  String toString() => 'PositionEvent(t: $t, playing: $playing)';

  @override
  bool operator ==(Object other) =>
      other is PositionEvent && t == other.t && playing == other.playing;

  @override
  int get hashCode => Object.hash(t, playing);
}

/// `capture {seconds, level_rms, silent}`: about five times a second while Listen records the
/// desktop's sound.
final class CaptureEvent extends EngineEvent {
  const CaptureEvent({required this.seconds, required this.level, required this.silent});

  final double seconds;

  /// RMS level 0..1.
  final double level;
  final bool silent;

  @override
  String toString() => 'CaptureEvent($seconds s, level $level, silent: $silent)';

  @override
  bool operator ==(Object other) =>
      other is CaptureEvent && seconds == other.seconds && level == other.level && silent == other.silent;

  @override
  int get hashCode => Object.hash(seconds, level, silent);
}

/// `capture_stopped {reason, seconds}`: the engine stopped a recording by itself (`reason`:
/// `max_seconds`, `silence` or `source_ended`); save and load it with
/// [EngineBackend.captureStop] (or throw it away with [EngineBackend.captureCancel]).
final class CaptureStoppedEvent extends EngineEvent {
  const CaptureStoppedEvent({required this.reason, required this.seconds});

  final String reason;
  final double seconds;

  @override
  String toString() => 'CaptureStoppedEvent($reason, $seconds s)';

  @override
  bool operator ==(Object other) => other is CaptureStoppedEvent && reason == other.reason && seconds == other.seconds;

  @override
  int get hashCode => Object.hash(reason, seconds);
}

/// Why the engine ends a recording by itself (engine/README.md).
/// Longest beats/chords/sections list the engine accepts (engine MAX_LIST_ENTRIES: a 120-min track at 240 BPM has 28 800 beats).
const maxEngineListEntries = 40000;

const captureStopReasons = {'max_seconds', 'silence', 'source_ended'};

/// Live microphone pitch update emitted every ~45 ms while the tuner is running.
final class TunerEvent extends EngineEvent {
  const TunerEvent({
    required this.hz,
    required this.midi,
    required this.cents,
    required this.clarity,
    required this.rms,
  });

  /// Detected fundamental frequency in Hz, or `null` when silent/unvoiced.
  final double? hz;

  /// Nearest MIDI note relative to the active A4 reference, or `null` when unvoiced.
  final int? midi;

  /// Signed cents offset from [midi] (`-50..+50`), or `null` when unvoiced.
  final double? cents;

  /// Pitch periodicity clarity (`0..1`).
  final double clarity;

  /// Input RMS level (`0..1`).
  final double rms;

  bool get voiced => hz != null && midi != null && cents != null;

  @override
  String toString() => 'TunerEvent(hz: $hz, midi: $midi, cents: $cents, clarity: $clarity, rms: $rms)';

  @override
  bool operator ==(Object other) =>
      other is TunerEvent &&
      hz == other.hz &&
      midi == other.midi &&
      cents == other.cents &&
      clarity == other.clarity &&
      rms == other.rms;

  @override
  int get hashCode => Object.hash(hz, midi, cents, clarity, rms);
}

/// Emitted when the microphone tuner stream ends unexpectedly (`source_ended` or `error`).
final class TunerStoppedEvent extends EngineEvent {
  const TunerStoppedEvent({required this.reason});

  final String reason;

  @override
  String toString() => 'TunerStoppedEvent($reason)';

  @override
  bool operator ==(Object other) => other is TunerStoppedEvent && reason == other.reason;

  @override
  int get hashCode => reason.hashCode;
}

const tunerStopReasons = {'source_ended', 'error'};
const double tunerA4Min = 415.0, tunerA4Max = 466.0;
const double toneHzMin = 25.0, toneHzMax = 2000.0;
const double toneDurationMin = 0.2, toneDurationMax = 5.0;
const toneInstruments = {'guitar', 'violin', 'bass'};

/// Live sequencer position update emitted every ~25 ms and on step boundaries while the
/// rhythm trainer is playing.
final class RhythmTickEvent extends EngineEvent {
  const RhythmTickEvent({
    required this.playing,
    required this.countingIn,
    required this.bar,
    required this.beat,
    required this.step,
    required this.stepProgress,
    required this.bpm,
  });

  final bool playing;
  final bool countingIn;

  /// 1-based bar number (`0` during count-in).
  final int bar;

  /// 1-based beat in the bar (`1..beatsPerBar`).
  final int beat;

  /// 0-based step index into the pattern (`0..totalSteps-1`).
  final int step;

  /// Fractional progress (`0..1`) through the current step.
  final double stepProgress;

  /// Active tempo in BPM (tracks live BPM trainer ramping).
  final double bpm;

  @override
  String toString() =>
      'RhythmTickEvent(playing: $playing, countingIn: $countingIn, bar: $bar, beat: $beat, step: $step, bpm: $bpm)';

  @override
  bool operator ==(Object other) =>
      other is RhythmTickEvent &&
      playing == other.playing &&
      countingIn == other.countingIn &&
      bar == other.bar &&
      beat == other.beat &&
      step == other.step &&
      stepProgress == other.stepProgress &&
      bpm == other.bpm;

  @override
  int get hashCode => Object.hash(playing, countingIn, bar, beat, step, stepProgress, bpm);
}

/// Emitted when the rhythm audio stream stops unexpectedly (`audio_error`).
final class RhythmStoppedEvent extends EngineEvent {
  const RhythmStoppedEvent({required this.reason});

  final String reason;

  @override
  String toString() => 'RhythmStoppedEvent($reason)';

  @override
  bool operator ==(Object other) => other is RhythmStoppedEvent && reason == other.reason;

  @override
  int get hashCode => reason.hashCode;
}

const rhythmStopReasons = {'audio_error'};
const rhythmPreviewKinds = {
  'kick',
  'snare',
  'hat',
  'hat_open',
  'click_accent',
  'click',
  'click_sub',
  'strum_d',
  'strum_u',
  'strum_x',
};
const double rhythmBpmMin = 30.0, rhythmBpmMax = 240.0;

/// The engine process ended without being asked to (a crash, PipeWire gone, killed). The next
/// request starts a new one.
final class EngineExitedEvent extends EngineEvent {
  const EngineExitedEvent(this.code);

  final int code;

  @override
  String toString() => 'EngineExitedEvent($code)';

  @override
  bool operator ==(Object other) => other is EngineExitedEvent && code == other.code;

  @override
  int get hashCode => code.hashCode;
}

/// Default maximum song/video/capture import length (30 minutes).
/// The engine's `speed` range (time-stretch that keeps the pitch): 40–120 %.
const engineSpeedMin = 0.4, engineSpeedMax = 1.2;

const defaultMaxImportMinutes = 30;

/// Supported choices for Settings › Maximum import length (minutes).
const maxImportMinuteChoices = <int>[15, 30, 60, 120];

/// Default Listen recording length (seconds, 30 minutes).
const defaultCaptureSeconds = defaultMaxImportMinutes * 60;

/// Hard ceiling for Listen recording and track import length (seconds, 120 minutes).
const maxCaptureSeconds = 120 * 60;

/// A real, importable YouTube video/stream returned by `youtube_search`.
final class YouTubeVideo {
  const YouTubeVideo({
    required this.id,
    required this.title,
    required this.channel,
    required this.durationText,
    required this.durationSeconds,
    required this.url,
  });

  final String id;
  final String title;
  final String channel;
  final String durationText;
  final int durationSeconds;
  final String url;

  static YouTubeVideo? tryFromJson(Map<String, Object?> j) {
    final id = j['id'];
    final title = j['title'];
    final url = j['url'];
    if (id is! String || title is! String || url is! String || id.isEmpty || title.isEmpty || url.isEmpty) {
      return null;
    }
    final channel = j['channel'] is String ? j['channel']! as String : '';
    final durationText = j['duration_text'] is String ? j['duration_text']! as String : '';
    final rawDuration = j['duration_seconds'];
    // a non-finite length (`1e400` decodes to Infinity) is unknown, like a missing one
    final durationSeconds = rawDuration is num && rawDuration.isFinite && rawDuration >= 0 ? rawDuration.round() : 0;
    return YouTubeVideo(
      id: id,
      title: title,
      channel: channel,
      durationText: durationText,
      durationSeconds: durationSeconds,
      url: url,
    );
  }
}

/// Common interface implemented by [EngineClient] (subprocess) and [FakeEngine] (tests).
// ---------------------------------------------------------------------------
// Request timeouts
// ---------------------------------------------------------------------------

/// Long jobs report `progress` (every 1 % step and at least every 250 ms while a stage reports,
/// engine README). A fixed deadline failed every song whose analysis took longer than it (about
/// 19 minutes of audio at 180 s), so these jobs time out only after this long *without progress*
/// (no new stage, no higher fraction of one of the command's stages), counted from the request
/// and from each step. The engine runs one such job at a time, so a progress event belongs to the
/// job that is running.
const idleTimeouts = <String, Duration>{
  'load': Duration(seconds: 120),
  'analyse': Duration(seconds: 240),
  'melody': Duration(seconds: 240),
  'band': Duration(seconds: 240),
};

const _analysisStages = {EngineProgressStage.analyse, EngineProgressStage.melody, EngineProgressStage.band};

/// The progress stages that count for each long job.
const progressStages = <String, Set<EngineProgressStage>>{
  'load': {EngineProgressStage.download, EngineProgressStage.decode},
  'analyse': _analysisStages,
  'melody': _analysisStages,
  'band': _analysisStages,
};

/// Commands that hold the engine's single job slot: on a client timeout `cancel` is sent first.
const jobCommands = {'load', 'analyse', 'melody', 'band', 'capture_stop'};

/// The idle timeout of [cmd] (time without progress), or `null` when [cmd] reports no progress
/// (it has a fixed [requestTimeout]).
Duration? idleTimeoutFor(String cmd) => idleTimeouts[cmd];

const _fixedTimeouts = <String, Duration>{
  'capture_stop': Duration(seconds: 180),
  'set_mix': Duration(seconds: 90),
  'youtube_search': Duration(seconds: 25),
  'quit': Duration(seconds: 2),
};

/// Commands that do long work without progress events: their timeout grows with the audio.
const _perMinute = <String, double>{'capture_stop': 6, 'set_mix': 6};

/// The fixed timeout of a command without progress (default 30 s), plus 6 s per minute of audio
/// for `capture_stop` (the recording so far) and `set_mix` (the loaded track), up to 120 minutes.
Duration requestTimeout(String cmd, [double? durationSeconds]) {
  final base = _fixedTimeouts[cmd] ?? const Duration(seconds: 30);
  final perMinute = _perMinute[cmd];
  final d = durationSeconds;
  if (perMinute == null || d == null || !d.isFinite || d <= 0) return base;
  final minutes = d / 60 > 120 ? 120.0 : d / 60;
  return base + Duration(microseconds: (perMinute * minutes * 1e6).round());
}

final _monotonic = Stopwatch()..start();

/// The idle timeout of one long engine request (`load`, `analyse`, `melody`, `band`).
///
/// [note] every event while the request is pending: it counts when it is a [ProgressEvent] of
/// one of the command's stages that is new or whose fraction went up. [remaining] is how long the
/// caller may still wait; when [expired], send `cancel` and fail the request. [clock] is a
/// monotonic clock (tests pass a fake).
final class ProgressWatchdog {
  ProgressWatchdog(this.cmd, {Duration? idle, Duration Function()? clock})
    : idle = idle ?? idleTimeoutFor(cmd) ?? (throw ArgumentError.value(cmd, 'cmd', 'reports no progress; use requestTimeout()')),
      stages = progressStages[cmd] ?? const {},
      _clock = clock ?? (() => _monotonic.elapsed) {
    if (this.idle <= Duration.zero) throw ArgumentError.value(idle, 'idle', 'must be > 0');
    _last = _clock();
  }

  final String cmd;
  final Duration idle;
  final Set<EngineProgressStage> stages;
  final Duration Function() _clock;
  late Duration _last;
  final _fractions = <EngineProgressStage, double>{};

  /// Whether [event] is progress of this request (the idle time starts again).
  bool note(EngineEvent event) {
    if (event is! ProgressEvent || !stages.contains(event.stage)) return false;
    // NaN would never compare as "not higher" again and keep the request alive for ever
    if (!event.fraction.isFinite) return false;
    final before = _fractions[event.stage];
    if (before != null && event.fraction <= before) return false;
    _fractions[event.stage] = event.fraction;
    _last = _clock();
    return true;
  }

  Duration get remaining {
    final left = idle - (_clock() - _last);
    return left.isNegative ? Duration.zero : left;
  }

  bool get expired => remaining == Duration.zero;
}

abstract interface class EngineBackend {
  /// All engine events (`progress`, `position`, `capture`, `capture_stopped`, and the process's end).
  Stream<EngineEvent> get events;

  /// Filtered stream of [ProgressEvent]s.
  Stream<ProgressEvent> get progressEvents;

  /// Filtered stream of [PositionEvent]s.
  Stream<PositionEvent> get positionEvents;

  /// Filtered stream of live microphone [TunerEvent]s.
  Stream<TunerEvent> get tunerEvents;

  /// Filtered stream of live [RhythmTickEvent]s while the rhythm sequencer is running.
  Stream<RhythmTickEvent> get rhythmTickEvents;

  Future<EngineHello> hello();

  /// Loads a local audio file into the engine, storing artifacts in [destDir].
  Future<EngineLoadResult> loadFile(String path, {required String destDir, int? maxSeconds});

  /// Downloads and loads a YouTube URL into the engine, saving `audio.m4a` in [destDir].
  Future<EngineLoadResult> loadUrl(String url, {required String destDir, int? maxSeconds});

  /// Runs chord, beat, and key detection on the currently loaded track.
  Future<AnalysisResult> analyse({String? capture});

  /// Runs melody / solo detection on the currently loaded track, optionally using known
  /// [beats], [key], and note [capture] level (`'standard'`, `'high'`, `'max'`).
  Future<Melody> melody({List<double>? beats, MusicalKey? key, String? capture});

  /// Runs band & per-instrument detection (bass, drums, active instruments) on the loaded track.
  Future<BandAnalysis> band({
    List<double>? beats,
    List<TimedChord>? chords,
    List<MelodySection>? sections,
  });

  Future<void> play();
  Future<void> pause();
  Future<void> seek(double positionSeconds);

  /// Sets time-stretched playback speed (`factor` in `0.4..1.2`, [engineSpeedMin]..[engineSpeedMax]).
  Future<void> setSpeed(double factor);

  /// Sets A–B playback loop (`0 <= a < b`) or clears the loop when both are `null`.
  Future<void> setLoop(double? a, double? b);

  /// Updates the set of muted per-instrument audio channels (e.g. `['violin', 'bass']`).
  Future<void> setMix(List<String> muted);

  /// Searches YouTube for real, importable videos/streams matching [query].
  Future<List<YouTubeVideo>> searchYouTube(String query, {int limit = 6, int? maxSeconds});

  /// Cancels an active `load` or `analyse` command.
  Future<void> cancel();

  /// Listen: records the desktop's sound (PipeWire, the default sink's monitor) for [destDir]
  /// (at most [maxSeconds], ≤ 900; with [stopOnSilence] it stops 10 s after the sound ends).
  /// Emits [CaptureEvent]s, then [CaptureStoppedEvent] when it stops by itself. Errors:
  /// `busy` (already recording), `no_audio_device` (no PipeWire). Our own playback pauses.
  Future<void> captureStart({required String destDir, int maxSeconds = maxCaptureSeconds, bool stopOnSilence = true});

  /// Ends the recording, saves `dest_dir/audio.wav` and loads it as the current track; the reply
  /// is like `load`'s (plus `source: "capture"`). Errors: `not_capturing`, `nothing_captured`.
  Future<EngineLoadResult> captureStop();

  /// Throws the recording away.
  Future<void> captureCancel();

  /// Starts live microphone pitch detection (PipeWire default mic source) relative to [a4Hz],
  /// optionally restricted to `[minHz, maxHz]` (Hz, within `28..1400`).
  Future<void> tunerStart({double a4Hz = 440.0, double? minHz, double? maxHz});

  /// Stops live microphone pitch detection (idempotent).
  Future<void> tunerStop();

  /// Plays a synthesized reference tone at [hz] for [instrument] (`'guitar'`, `'violin'`, `'bass'`).
  Future<void> playTone({required double hz, String instrument = 'guitar', double duration = 2.2});

  /// Stops any currently playing synthesized reference tone (idempotent).
  Future<void> stopTone();

  /// Starts the real-time sample-accurate rhythm sequencer.
  Future<void> rhythmStart({
    required double bpm,
    required int beatsPerBar,
    int beatUnit = 4,
    int subdivision = 2,
    double swing = 0.0,
    int countInBars = 0,
    required List<Map<String, Object?>> steps,
    Map<String, bool>? mutes,
    Map<String, double>? volumes,
    List<double>? chordFreqs,
    Map<String, Object?>? ramp,
    String? kit,
  });

  /// Live hot-updates the running rhythm sequencer without losing phase.
  /// Returns `true` if the sequencer was running and accepted the update.
  Future<bool> rhythmUpdate({
    double? bpm,
    int? beatsPerBar,
    int? beatUnit,
    int? subdivision,
    double? swing,
    List<Map<String, Object?>>? steps,
    Map<String, bool>? mutes,
    Map<String, double>? volumes,
    List<double>? chordFreqs,
    Map<String, Object?>? ramp,
    bool clearRamp = false,
    String? kit,
  });

  /// Stops the rhythm sequencer with a click-free fade-out (idempotent).
  Future<void> rhythmStop();

  /// Auditions a single drum, click, or guitar strum hit (`kick`, `snare`, `hat`, `strum_d`, ...).
  Future<void> rhythmPreviewHit({
    required String kind,
    double velocity = 0.85,
    List<double>? chordFreqs,
    String? kit,
  });

  /// Requests graceful exit of the engine process.
  Future<void> quit();

  /// Tears down the engine and ensures any child process is terminated.
  Future<void> dispose();
}

/// How long the engine has to confirm a `tuner_stop` (it answers only once the microphone is
/// closed); past it the window ends the engine process ([KillableEngine.killProcess]) instead of
/// waiting longer.
const defaultTunerStopTimeout = Duration(seconds: 5);

/// An engine backend whose process can be ended at once: what it held open (the microphone, the
/// sound output) closes with it. For a `tuner_stop` the engine did not confirm.
abstract interface class KillableEngine {
  /// Ends the running engine process (SIGKILL) and waits up to [wait] for it, without disposing
  /// the client: its pending requests fail, [EngineExitedEvent] follows, and the next request
  /// starts a new engine. True only when the process has exited (its exit code is known) or none
  /// was started; false when it did not end within [wait], and after dispose.
  Future<bool> killProcess({Duration wait = const Duration(seconds: 2)});
}

/// Subprocess client speaking the JSON-lines protocol to `maprisma-chords-engine`.
///
/// Protocol summary:
/// - Requests: `{"id": N, "cmd": "...", ...}\n`
/// - Replies: `{"id": N, "ok": true, ...}` or `{"id": N, "ok": false, "error": {"code": "...", "message": "..."}}`
/// - Events: `{"event": "progress", "stage": "download|decode|analyse", "fraction": 0.5}`
///   or `{"event": "position", "t": 12.3, "playing": true}`
final class EngineClient implements EngineBackend, KillableEngine {
  EngineClient({
    this.executable = 'maprisma-chords-engine',
    this.arguments = const [],
    this.workingDirectory,
    this.environment,
    this.defaultTimeout = const Duration(seconds: 30),
    this.loadTimeout = const Duration(seconds: 120),
    this.analyseTimeout = const Duration(seconds: 240),
    this.searchTimeout = const Duration(seconds: 25),
    this.tunerStopTimeout = defaultTunerStopTimeout,
    this.maxLineChars = 4 * 1024 * 1024,
  });

  final String executable;
  final List<String> arguments;
  final String? workingDirectory;
  final Map<String, String>? environment;

  /// Timeout of the short commands (play, seek, hello, …).
  final Duration defaultTimeout;

  /// `load`: how long it may go *without progress* ([ProgressWatchdog]); a download or decode
  /// that keeps reporting progress never times out.
  final Duration loadTimeout;

  /// `analyse`, `melody`, `band`: how long they may go without progress.
  final Duration analyseTimeout;

  /// `youtube_search` (no job slot: a timeout sends no `cancel`).
  final Duration searchTimeout;

  /// `tuner_stop`: the engine answers once the microphone is closed ([defaultTunerStopTimeout]).
  final Duration tunerStopTimeout;
  final int maxLineChars;

  /// The pending long requests' watchdogs (they see every progress event).
  final _dogs = <ProgressWatchdog>{};

  /// The recording's length so far (capture events) and the loaded track's: `capture_stop` and
  /// `set_mix` get more time for long audio ([requestTimeout]).
  double _captureSeconds = 0;
  double _trackSeconds = 0;

  /// The running (or last) recording's length as the engine reported it (capture /
  /// capture_stopped events); `capture_stop`'s timeout grows with it.
  double get recordedSeconds => _captureSeconds;

  Process? _process;
  StreamSubscription<String>? _stdoutSub;
  StreamSubscription<List<int>>? _stderrSub;
  final _events = StreamController<EngineEvent>.broadcast();
  final _pending = <int, Completer<Map<String, Object?>>>{};
  late final _splitter = BoundedLineSplitter(maxLineChars: maxLineChars, onLine: _collectLine);

  /// The lines of the stdout chunk being read, parsed, on their way to [_dispatch] (see
  /// [_onStdoutChunk]).
  final _inbox = <Map<String, Object?>>[];

  /// Characters of an unfinished stdout line held right now (at most [maxLineChars]).
  int get bufferedStdoutChars => _splitter.bufferedLength;
  var _nextId = 1;
  var _disposed = false;
  var _quitting = false;
  Future<void> _writes = Future.value();
  Future<void>? _starting;

  bool get isRunning => _process != null && !_disposed;
  bool get isDisposed => _disposed;

  @override
  Stream<EngineEvent> get events => _events.stream;

  @override
  Stream<ProgressEvent> get progressEvents =>
      _events.stream.where((e) => e is ProgressEvent).cast<ProgressEvent>();

  @override
  Stream<PositionEvent> get positionEvents =>
      _events.stream.where((e) => e is PositionEvent).cast<PositionEvent>();

  @override
  Stream<TunerEvent> get tunerEvents =>
      _events.stream.where((e) => e is TunerEvent).cast<TunerEvent>();

  @override
  Stream<RhythmTickEvent> get rhythmTickEvents =>
      _events.stream.where((e) => e is RhythmTickEvent).cast<RhythmTickEvent>();

  /// Spawns the engine process if not already running.
  Future<void> start() {
    if (_disposed) {
      throw EngineError('disposed', 'EngineClient has been disposed');
    }
    if (_process != null) return Future.value();
    return _starting ??= _spawn().whenComplete(() => _starting = null);
  }

  Future<void> _spawn() async {
    Process proc;
    try {
      proc = await Process.start(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        environment: environment,
      );
    } on ProcessException catch (e) {
      throw EngineError('spawn_failed', 'Failed to start $executable: ${e.message}');
    }
    if (_disposed) {
      proc.kill(ProcessSignal.sigkill);
      throw EngineError('disposed', 'EngineClient was disposed during start');
    }
    _process = proc;
    // a write stuck on the previous process must not hold up this one
    _writes = Future.value();
    proc.stdin.done.ignore();

    // Drain stderr so the child never blocks on a full stderr pipe.
    _stderrSub = proc.stderr.listen((_) {}, onError: (_) {});

    _splitter.reset();
    _inbox.clear();

    _stdoutSub = proc.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(
          _onStdoutChunk,
          onError: (_) {},
          onDone: _onStdoutClosed,
        );

    unawaited(
      proc.exitCode.then((code) {
        if (identical(_process, proc)) {
          _process = null;
          _failAllPending(
            EngineError('process_exited', 'Engine exited with code $code'),
          );
          // nothing is waiting for a reply while Listen records or a song plays: say so
          if (!_disposed && !_quitting && !_events.isClosed) _events.add(EngineExitedEvent(code));
          _quitting = false;
        }
      }),
    );
  }

  /// One piece of the engine's stdout: its lines are collected ([_collectLine]) and handed on in
  /// one drain ([_drainInbox]), in order, with a `rhythm_tick` that directly follows another tick
  /// replacing it (the latest position wins). A window that was busy for a while therefore gets
  /// one tick per run of ticks, not a queue of 30-60 Hz events piling up behind it; replies and
  /// all other events are never dropped or reordered. The pipe is read a chunk at a time as the
  /// window gets to it; what the engine writes meanwhile waits in the pipe (its writes block).
  void _onStdoutChunk(String chunk) {
    _splitter.add(chunk);
    _drainInbox();
  }

  void _collectLine(String line) {
    final map = _parseLine(line);
    if (map == null) return;
    if (_isRhythmTick(map) && _inbox.isNotEmpty && _isRhythmTick(_inbox.last)) {
      _inbox[_inbox.length - 1] = map;
    } else {
      _inbox.add(map);
    }
  }

  static bool _isRhythmTick(Map<String, Object?> map) => map['event'] == 'rhythm_tick';

  void _drainInbox() {
    if (_inbox.isEmpty) return;
    final items = List<Map<String, Object?>>.of(_inbox);
    _inbox.clear();
    for (final map in items) {
      try {
        _dispatch(map);
      } on Object {
        // one bad line must not drop the ones after it
      }
    }
  }

  Map<String, Object?>? _parseLine(String line) {
    if (line.isEmpty || line.length > maxLineChars) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    return Map<String, Object?>.from(decoded);
  }

  void _dispatch(Map<String, Object?> map) {
    if (map.containsKey('event')) {
      _handleEvent(map);
      return;
    }

    final id = map['id'];
    if (id is! int) return;
    final completer = _pending.remove(id);
    if (completer == null || completer.isCompleted) return;

    try {
      final ok = map['ok'];
      if (ok is! bool) {
        completer.completeError(
          EngineError('protocol', 'Malformed "ok" field in reply $id'),
        );
        return;
      }
      if (ok) {
        completer.complete(map);
      } else {
        final err = map['error'];
        if (err is Map) {
          final rawCode = err['code'];
          final rawMessage = err['message'];
          if ((rawCode != null && rawCode is! String) ||
              (rawMessage != null && rawMessage is! String)) {
            completer.completeError(
              EngineError('protocol', 'Malformed error payload in reply $id'),
            );
            return;
          }
          final code = (rawCode as String?) ?? 'engine_error';
          final message = (rawMessage as String?) ?? 'Unknown engine error';
          completer.completeError(EngineError(code, message));
        } else if (err == null) {
          completer.completeError(EngineError('engine_error', 'Request $id failed'));
        } else {
          completer.completeError(
            EngineError('protocol', 'Malformed error field in reply $id'),
          );
        }
      }
    } on Object catch (e) {
      if (!completer.isCompleted) {
        completer.completeError(
          EngineError('protocol', 'Malformed reply for request $id: $e'),
        );
      }
    }
  }

  void _handleEvent(Map<String, Object?> map) {
    if (_events.isClosed) return;
    final kind = map['event'];
    if (kind == 'progress') {
      final stageRaw = map['stage'];
      final rawFraction = map['fraction'];
      final fraction = rawFraction is num ? rawFraction.toDouble() : null;
      if (stageRaw is String && fraction != null && !fraction.isNaN && !fraction.isInfinite) {
        try {
          final event = ProgressEvent(
            stage: EngineProgressStage.parse(stageRaw),
            fraction: fraction.clamp(0.0, 1.0),
          );
          for (final dog in _dogs) {
            dog.note(event);
          }
          _events.add(event);
        } on FormatException {
          // ignore unknown stage
        }
      }
    } else if (kind == 'capture') {
      // every field must be there and of its type, else the event is dropped
      final rawSeconds = map['seconds'];
      final rawLevel = map['level_rms'];
      final rawSilent = map['silent'];
      if (rawSeconds is num && rawLevel is num && rawSilent is bool) {
        final seconds = rawSeconds.toDouble(), level = rawLevel.toDouble();
        if (seconds.isFinite && seconds >= 0 && level.isFinite) {
          _captureSeconds = seconds;
          _events.add(CaptureEvent(seconds: seconds, level: level.clamp(0.0, 1.0), silent: rawSilent));
        }
      }
    } else if (kind == 'capture_stopped') {
      final reason = map['reason'];
      final rawSeconds = map['seconds'];
      if (reason is String && captureStopReasons.contains(reason) && rawSeconds is num && rawSeconds.isFinite && rawSeconds >= 0) {
        _captureSeconds = rawSeconds.toDouble();
        _events.add(CaptureStoppedEvent(reason: reason, seconds: rawSeconds.toDouble()));
      }
    } else if (kind == 'position') {
      final rawT = map['t'];
      final rawPlaying = map['playing'];
      final t = rawT is num ? rawT.toDouble() : null;
      if (t != null && !t.isNaN && !t.isInfinite && rawPlaying is bool) {
        _events.add(PositionEvent(t: t, playing: rawPlaying));
      }
    } else if (kind == 'tuner') {
      final rawHz = map['hz'];
      final rawMidi = map['midi'];
      final rawCents = map['cents'];
      final rawClarity = map['clarity'];
      final rawRms = map['rms'];
      if (rawClarity is num && rawRms is num && rawClarity.isFinite && rawRms.isFinite) {
        final clarity = rawClarity.toDouble().clamp(0.0, 1.0);
        final rms = rawRms.toDouble().clamp(0.0, 1.0);
        if (rawHz == null && rawMidi == null && rawCents == null) {
          _events.add(TunerEvent(hz: null, midi: null, cents: null, clarity: clarity, rms: rms));
        } else if (rawHz is num &&
            rawMidi is num &&
            rawCents is num &&
            tunerHzInRange(rawHz.toDouble()) &&
            rawMidi.isFinite &&
            rawCents.isFinite) {
          _events.add(
            TunerEvent(
              hz: rawHz.toDouble(),
              midi: rawMidi.round(),
              cents: rawCents.toDouble().clamp(-50.0, 50.0),
              clarity: clarity,
              rms: rms,
            ),
          );
        }
      }
    } else if (kind == 'tuner_stopped') {
      final reason = map['reason'];
      if (reason is String && tunerStopReasons.contains(reason)) {
        _events.add(TunerStoppedEvent(reason: reason));
      }
    } else if (kind == 'rhythm_tick') {
      final playing = map['playing'];
      final countingIn = map['counting_in'];
      final rawBar = map['bar'];
      final rawBeat = map['beat'];
      final rawStep = map['step'];
      final rawProg = map['step_progress'];
      final rawBpm = map['bpm'];
      if (playing is bool &&
          countingIn is bool &&
          rawBar is num &&
          rawBeat is num &&
          rawStep is num &&
          rawProg is num &&
          rawBpm is num &&
          rawBar.isFinite &&
          rawBeat.isFinite &&
          rawStep.isFinite &&
          rawProg.isFinite &&
          rawBpm.isFinite) {
        _events.add(
          RhythmTickEvent(
            playing: playing,
            countingIn: countingIn,
            bar: rawBar.toInt(),
            beat: rawBeat.toInt(),
            step: rawStep.toInt(),
            stepProgress: rawProg.toDouble().clamp(0.0, 1.0),
            bpm: rawBpm.toDouble(),
          ),
        );
      }
    } else if (kind == 'rhythm_stopped') {
      final reason = map['reason'];
      if (reason is String && rhythmStopReasons.contains(reason)) {
        _events.add(RhythmStoppedEvent(reason: reason));
      }
    }
  }

  void _onStdoutClosed() {
    _splitter.close();
    _drainInbox();
    if (!_disposed && _pending.isNotEmpty) {
      _failAllPending(
        EngineError('process_exited', 'Engine closed stdout unexpectedly'),
      );
    }
  }

  void _failAllPending(EngineError error) {
    final entries = _pending.values.toList();
    _pending.clear();
    for (final c in entries) {
      if (!c.isCompleted) c.completeError(error);
    }
  }

  /// Fire-and-forget `cancel` (its reply has no waiter and is dropped).
  void _sendCancel() {
    final proc = _process;
    if (proc == null || _disposed) return;
    final id = _nextId++;
    final write = _writes.then((_) async {
      proc.stdin.writeln(jsonEncode({'id': id, 'cmd': 'cancel'}));
      await proc.stdin.flush();
    });
    _writes = write.then((_) {}, onError: (_) {});
    write.ignore();
  }

  /// Sends [cmd] and waits for its reply. `load`, `analyse`, `melody` and `band` wait as long as
  /// they report progress ([ProgressWatchdog] with [loadTimeout] / [analyseTimeout] as idle
  /// time), the others [timeout] (default [defaultTimeout]). A job command ([jobCommands]) that
  /// times out gets a `cancel` first, so it does not hold the engine's job slot; then
  /// `EngineError('timeout')`.
  Future<Map<String, Object?>> _request(
    String cmd, [
    Map<String, Object?> params = const {},
    Duration? timeout,
  ]) async {
    if (_disposed) {
      throw EngineError('disposed', 'EngineClient has been disposed');
    }
    await start();
    final proc = _process;
    if (proc == null) {
      throw EngineError('process_exited', 'Engine process is not running');
    }

    // the watchdog first: a bad idle time (<= 0) throws before anything is pending
    final idle = idleTimeoutFor(cmd) == null ? null : (cmd == 'load' ? loadTimeout : analyseTimeout);
    final dog = idle == null ? null : ProgressWatchdog(cmd, idle: idle);
    final id = _nextId++;
    final completer = Completer<Map<String, Object?>>();
    _pending[id] = completer;
    // a handler at once: the process may end (and fail this request) while the line is still
    // being flushed, and that error must not go unhandled (it still reaches the awaits below)
    completer.future.ignore();
    final limit = idle ?? timeout ?? defaultTimeout;
    if (dog != null) _dogs.add(dog);

    try {
      final payload = <String, Object?>{'id': id, 'cmd': cmd, ...params};
      try {
        // one write at a time: two flushes at once are refused by the sink
        final write = _writes.then((_) async {
          proc.stdin.writeln(jsonEncode(payload));
          await proc.stdin.flush();
        });
        _writes = write.then((_) {}, onError: (_) {});
        await write;
      } on Object catch (e) {
        _pending.remove(id);
        throw EngineError('process_exited', 'Failed writing to engine stdin: $e');
      }

      try {
        if (dog == null) return await completer.future.timeout(limit);
        // inactivity watchdog: every new progress gives the job its full idle time again
        while (true) {
          final left = dog.remaining;
          if (left == Duration.zero) throw TimeoutException(null);
          try {
            return await completer.future.timeout(left);
          } on TimeoutException {
            continue;
          }
        }
      } on TimeoutException {
        _pending.remove(id);
        if (jobCommands.contains(cmd)) _sendCancel();
        throw EngineError('timeout', 'Engine command "$cmd" timed out after ${limit.inMilliseconds}ms');
      }
    } finally {
      if (dog != null) _dogs.remove(dog);
    }
  }

  @override
  Future<EngineHello> hello() async {
    final reply = await _request('hello');
    try {
      return EngineHello.fromJson(reply);
    } on EngineError {
      rethrow;
    } on Object catch (e) {
      throw EngineError('protocol', 'Invalid hello reply: $e');
    }
  }

  @override
  Future<EngineLoadResult> loadFile(String path, {required String destDir, int? maxSeconds}) async {
    final reply = await _request(
      'load',
      {'path': path, 'dest_dir': destDir, 'max_seconds': ?maxSeconds},
      loadTimeout,
    );
    try {
      return _loaded(EngineLoadResult.fromJson(reply));
    } on EngineError {
      rethrow;
    } on Object catch (e) {
      throw EngineError('protocol', 'Invalid load reply: $e');
    }
  }

  @override
  Future<EngineLoadResult> loadUrl(String url, {required String destDir, int? maxSeconds}) async {
    final reply = await _request(
      'load',
      {'url': url, 'dest_dir': destDir, 'max_seconds': ?maxSeconds},
      loadTimeout,
    );
    try {
      return _loaded(EngineLoadResult.fromJson(reply));
    } on EngineError {
      rethrow;
    } on Object catch (e) {
      throw EngineError('protocol', 'Invalid load reply: $e');
    }
  }

  EngineLoadResult _loaded(EngineLoadResult r) {
    _trackSeconds = r.duration;
    return r;
  }

  @override
  Future<AnalysisResult> analyse({String? capture}) async {
    final params = <String, Object?>{'capture': ?capture};
    final reply = await _request('analyse', params, analyseTimeout);
    try {
      return AnalysisResult.fromJson(reply);
    } on EngineError {
      rethrow;
    } on Object catch (e) {
      throw EngineError('protocol', 'Invalid analyse reply: $e');
    }
  }

  @override
  Future<Melody> melody({List<double>? beats, MusicalKey? key, String? capture}) async {
    final params = <String, Object?>{};
    if (beats != null && beats.isNotEmpty && beats.length <= maxEngineListEntries && beats.every((b) => b.isFinite && b >= 0)) {
      params['beats'] = [for (final b in beats) (b * 1000).round() / 1000];
    }
    if (key != null) {
      params['key'] = {'root': key.root.name, 'mode': key.mode.name};
    }
    if (capture != null) {
      params['capture'] = capture;
    }
    final reply = await _request('melody', params, analyseTimeout);
    try {
      return Melody.fromJson(reply);
    } on EngineError {
      rethrow;
    } on Object catch (e) {
      throw EngineError('protocol', 'Invalid melody reply: $e');
    }
  }

  @override
  Future<BandAnalysis> band({
    List<double>? beats,
    List<TimedChord>? chords,
    List<MelodySection>? sections,
  }) async {
    final params = <String, Object?>{};
    if (beats != null && beats.isNotEmpty && beats.length <= maxEngineListEntries && beats.every((b) => b.isFinite && b >= 0)) {
      params['beats'] = [for (final b in beats) (b * 1000).round() / 1000];
    }
    if (sections != null && sections.isNotEmpty && sections.length <= 2000) {
      params['sections'] = [
        for (final s in sections)
          {
            'start': (s.start * 1000).round() / 1000,
            'end': (s.end * 1000).round() / 1000,
            'kind': s.kind.name,
          },
      ];
    }
    if (chords != null && chords.isNotEmpty && chords.length <= 1200) {
      params['chords'] = [
        for (final c in chords)
          {
            'start': (c.start * 1000).round() / 1000,
            'end': (c.end * 1000).round() / 1000,
            'label': c.label,
            'confidence': (c.confidence * 1000).round() / 1000,
          },
      ];
    }
    // Keep the JSON request well under the engine's 64 KiB stdin line limit.
    if (params.containsKey('chords') && jsonEncode(params).length > 48000) {
      params.remove('chords');
    }
    if (params.containsKey('sections') && jsonEncode(params).length > 48000) {
      params.remove('sections');
    }
    final reply = await _request('band', params, analyseTimeout);
    try {
      return BandAnalysis.fromJson(reply);
    } on EngineError {
      rethrow;
    } on Object catch (e) {
      throw EngineError('protocol', 'Invalid band reply: $e');
    }
  }

  @override
  Future<void> play() async {
    await _request('play');
  }

  @override
  Future<void> pause() async {
    await _request('pause');
  }

  @override
  Future<void> seek(double positionSeconds) async {
    if (positionSeconds.isNaN || positionSeconds.isInfinite || positionSeconds < 0) {
      throw ArgumentError.value(positionSeconds, 'positionSeconds', 'must be finite and >= 0');
    }
    await _request('seek', {'position': positionSeconds});
  }

  @override
  Future<void> setSpeed(double factor) async {
    if (factor.isNaN || factor < engineSpeedMin || factor > engineSpeedMax) {
      throw RangeError('speed factor must be in $engineSpeedMin..$engineSpeedMax, got $factor');
    }
    await _request('speed', {'factor': factor});
  }

  @override
  Future<void> setLoop(double? a, double? b) async {
    if (a == null && b == null) {
      await _request('loop', const {'a': null, 'b': null});
      return;
    }
    if (a == null || b == null || !a.isFinite || !b.isFinite || a < 0 || b <= a) {
      throw ArgumentError('loop requires both a and b with 0 <= a < b');
    }
    await _request('loop', {'a': a, 'b': b});
  }

  @override
  Future<void> setMix(List<String> muted) async {
    await _request('set_mix', {'muted': muted}, requestTimeout('set_mix', _trackSeconds));
  }

  @override
  Future<List<YouTubeVideo>> searchYouTube(String query, {int limit = 6, int? maxSeconds}) async {
    final reply = await _request(
      'youtube_search',
      {'query': query, 'limit': limit, 'max_seconds': ?maxSeconds},
      searchTimeout,
    );
    final raw = reply['videos'];
    if (raw is! List) return const [];
    final out = <YouTubeVideo>[];
    for (final item in raw) {
      if (item is Map<String, Object?>) {
        final v = YouTubeVideo.tryFromJson(item);
        if (v != null) out.add(v);
      }
    }
    return out;
  }

  @override
  Future<void> cancel() async {
    await _request('cancel');
  }

  @override
  Future<void> captureStart({required String destDir, int maxSeconds = maxCaptureSeconds, bool stopOnSilence = true}) async {
    if (maxSeconds < 1 || maxSeconds > maxCaptureSeconds) {
      throw RangeError.range(maxSeconds, 1, maxCaptureSeconds, 'maxSeconds');
    }
    await _request('capture_start', {'dest_dir': destDir, 'max_seconds': maxSeconds, 'stop_on_silence': stopOnSilence});
    // only once it started: a refused start (`busy`) must not shorten the running capture's
    // capture_stop timeout
    _captureSeconds = 0;
  }

  @override
  Future<EngineLoadResult> captureStop() async {
    final reply = await _request('capture_stop', const {}, requestTimeout('capture_stop', _captureSeconds));
    try {
      return _loaded(EngineLoadResult.fromJson(reply));
    } on EngineError {
      rethrow;
    } on Object catch (e) {
      throw EngineError('protocol', 'Invalid capture_stop reply: $e');
    }
  }

  @override
  Future<void> captureCancel() async {
    await _request('capture_cancel');
  }

  @override
  Future<void> tunerStart({double a4Hz = 440.0, double? minHz, double? maxHz}) async {
    if (!a4Hz.isFinite || a4Hz < tunerA4Min || a4Hz > tunerA4Max) {
      throw RangeError('a4Hz must be in $tunerA4Min..$tunerA4Max, got $a4Hz');
    }
    final params = <String, Object?>{'a4_hz': a4Hz};
    if (minHz != null) {
      if (!minHz.isFinite || minHz < 28.0 || minHz > 1400.0) {
        throw RangeError('minHz must be in 28..1400, got $minHz');
      }
      params['min_hz'] = minHz;
    }
    if (maxHz != null) {
      if (!maxHz.isFinite || maxHz < 28.0 || maxHz > 1400.0) {
        throw RangeError('maxHz must be in 28..1400, got $maxHz');
      }
      params['max_hz'] = maxHz;
    }
    if (minHz != null && maxHz != null && minHz + 1.0 > maxHz) {
      throw RangeError('minHz ($minHz) must be at least 1 Hz below maxHz ($maxHz)');
    }
    await _request('tuner_start', params);
  }

  /// Answered by the engine once the microphone is closed; fails with `timeout` after
  /// [tunerStopTimeout] (the caller then ends the engine: [killProcess]).
  @override
  Future<void> tunerStop() async {
    await _request('tuner_stop', const {}, tunerStopTimeout);
  }

  @override
  Future<void> playTone({required double hz, String instrument = 'guitar', double duration = 2.2}) async {
    if (!hz.isFinite || hz < toneHzMin || hz > toneHzMax) {
      throw RangeError('hz must be in $toneHzMin..$toneHzMax, got $hz');
    }
    if (!toneInstruments.contains(instrument)) {
      throw ArgumentError.value(instrument, 'instrument', 'must be one of $toneInstruments');
    }
    if (!duration.isFinite || duration < toneDurationMin || duration > toneDurationMax) {
      throw RangeError('duration must be in $toneDurationMin..$toneDurationMax, got $duration');
    }
    await _request('play_tone', {'hz': hz, 'instrument': instrument, 'duration': duration});
  }

  @override
  Future<void> stopTone() async {
    await _request('stop_tone');
  }

  @override
  Future<void> rhythmStart({
    required double bpm,
    required int beatsPerBar,
    int beatUnit = 4,
    int subdivision = 2,
    double swing = 0.0,
    int countInBars = 0,
    required List<Map<String, Object?>> steps,
    Map<String, bool>? mutes,
    Map<String, double>? volumes,
    List<double>? chordFreqs,
    Map<String, Object?>? ramp,
    String? kit,
  }) async {
    if (!bpm.isFinite || bpm < rhythmBpmMin || bpm > rhythmBpmMax) {
      throw RangeError('bpm must be in $rhythmBpmMin..$rhythmBpmMax, got $bpm');
    }
    if (beatsPerBar < 2 || beatsPerBar > 12) {
      throw RangeError.range(beatsPerBar, 2, 12, 'beatsPerBar');
    }
    if (beatUnit != 4 && beatUnit != 8) {
      throw ArgumentError.value(beatUnit, 'beatUnit', 'must be 4 or 8');
    }
    if (subdivision < 1 || subdivision > 4) {
      throw RangeError.range(subdivision, 1, 4, 'subdivision');
    }
    if (!swing.isFinite || swing < 0.0 || swing > 0.5) {
      throw RangeError('swing must be in 0.0..0.5, got $swing');
    }
    if (countInBars < 0 || countInBars > 2) {
      throw RangeError.range(countInBars, 0, 2, 'countInBars');
    }
    if (steps.isEmpty || steps.length > 192) {
      throw RangeError.range(steps.length, 1, 192, 'steps.length');
    }
    await _request('rhythm_start', {
      'bpm': bpm,
      'beats_per_bar': beatsPerBar,
      'beat_unit': beatUnit,
      'subdivision': subdivision,
      'swing': swing,
      'count_in_bars': countInBars,
      'steps': steps,
      'mutes': ?mutes,
      'volumes': ?volumes,
      'chord_freqs': ?chordFreqs,
      'ramp': ?ramp,
      'kit': ?kit,
    });
  }

  @override
  Future<bool> rhythmUpdate({
    double? bpm,
    int? beatsPerBar,
    int? beatUnit,
    int? subdivision,
    double? swing,
    List<Map<String, Object?>>? steps,
    Map<String, bool>? mutes,
    Map<String, double>? volumes,
    List<double>? chordFreqs,
    Map<String, Object?>? ramp,
    bool clearRamp = false,
    String? kit,
  }) async {
    final params = <String, Object?>{};
    if (bpm != null) {
      if (!bpm.isFinite || bpm < rhythmBpmMin || bpm > rhythmBpmMax) {
        throw RangeError('bpm must be in $rhythmBpmMin..$rhythmBpmMax, got $bpm');
      }
      params['bpm'] = bpm;
    }
    if (beatsPerBar != null) {
      if (beatsPerBar < 2 || beatsPerBar > 12) {
        throw RangeError.range(beatsPerBar, 2, 12, 'beatsPerBar');
      }
      params['beats_per_bar'] = beatsPerBar;
    }
    if (beatUnit != null) {
      if (beatUnit != 4 && beatUnit != 8) {
        throw ArgumentError.value(beatUnit, 'beatUnit', 'must be 4 or 8');
      }
      params['beat_unit'] = beatUnit;
    }
    if (subdivision != null) {
      if (subdivision < 1 || subdivision > 4) {
        throw RangeError.range(subdivision, 1, 4, 'subdivision');
      }
      params['subdivision'] = subdivision;
    }
    if (swing != null) {
      if (!swing.isFinite || swing < 0.0 || swing > 0.5) {
        throw RangeError('swing must be in 0.0..0.5, got $swing');
      }
      params['swing'] = swing;
    }
    if (steps != null) {
      if (steps.isEmpty || steps.length > 192) {
        throw RangeError.range(steps.length, 1, 192, 'steps.length');
      }
      params['steps'] = steps;
    }
    if (mutes != null) params['mutes'] = mutes;
    if (volumes != null) params['volumes'] = volumes;
    if (chordFreqs != null) params['chord_freqs'] = chordFreqs;
    if (kit != null) params['kit'] = kit;
    if (clearRamp) {
      params['ramp'] = null;
    } else if (ramp != null) {
      params['ramp'] = ramp;
    }
    if (params.isEmpty) return true;
    final reply = await _request('rhythm_update', params);
    return reply['updated'] == true;
  }

  @override
  Future<void> rhythmStop() async {
    await _request('rhythm_stop');
  }

  @override
  Future<void> rhythmPreviewHit({
    required String kind,
    double velocity = 0.85,
    List<double>? chordFreqs,
    String? kit,
  }) async {
    if (!rhythmPreviewKinds.contains(kind)) {
      throw ArgumentError.value(kind, 'kind', 'must be one of $rhythmPreviewKinds');
    }
    if (!velocity.isFinite || velocity < 0.0 || velocity > 1.0) {
      throw RangeError('velocity must be in 0.0..1.0, got $velocity');
    }
    await _request('rhythm_preview_hit', {
      'kind': kind,
      'velocity': velocity,
      'chord_freqs': ?chordFreqs,
      'kit': ?kit,
    });
  }

  @override
  Future<void> quit() async {
    if (_process == null || _disposed) return;
    // asked to end: that is no EngineExitedEvent
    _quitting = true;
    try {
      await _request('quit', const {}, const Duration(seconds: 2));
    } on EngineError catch (e) {
      // process may already exit before replying; an engine that is still running after an
      // unanswered quit did not quit: a later exit must be reported again
      if (e.code != 'process_exited' && _process != null) _quitting = false;
    }
  }

  @override
  Future<bool> killProcess({Duration wait = const Duration(seconds: 2)}) async {
    final proc = _process;
    // no process: it exited (its exit code came) or none was started; after dispose() it was
    // dropped before it may have ended, so nothing is confirmed then
    if (proc == null) return !_disposed;
    proc.kill(ProcessSignal.sigkill);
    try {
      await proc.exitCode.timeout(wait);
      return true;
    } on TimeoutException {
      return false;
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _failAllPending(EngineError('disposed', 'EngineClient disposed'));

    final proc = _process;
    _process = null;
    if (proc != null) {
      try {
        proc.stdin.writeln(jsonEncode({'id': _nextId++, 'cmd': 'quit'}));
      } on Object {
        // ignore
      }
      unawaited(proc.stdin.close().catchError((_) {}));
      try {
        await proc.exitCode.timeout(const Duration(milliseconds: 250));
      } on TimeoutException {
        proc.kill(ProcessSignal.sigterm);
        try {
          await proc.exitCode.timeout(const Duration(milliseconds: 250));
        } on TimeoutException {
          proc.kill(ProcessSignal.sigkill);
          await proc.exitCode.timeout(const Duration(seconds: 1), onTimeout: () => -1);
        }
      }
    }

    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    _stdoutSub = null;
    _stderrSub = null;
    if (!_events.isClosed) {
      await _events.close();
    }
  }
}

/// Deterministic in-memory [EngineBackend] for unit and integration tests.
final class FakeEngine implements EngineBackend {
  FakeEngine({
    EngineHello? helloResult,
    EngineLoadResult? loadResult,
    AnalysisResult? analysisResult,
  }) : helloResult =
           helloResult ??
           EngineHello(
             version: '0.1.0-fake',
             formats: const ['wav', 'flac', 'mp3', 'ogg', 'm4a'],
             youtube: true,
           ),
       loadResult =
           loadResult ??
           const EngineLoadResult(
             title: 'Fake Song',
             duration: 180.0,
             sampleRate: 22050,
             audioPath: '/tmp/audio.m4a',
           ),
       analysisResult =
           analysisResult ??
           AnalysisResult(
             tempoBpm: 120.0,
             beats: const [0.0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5],
             downbeats: const [0.0, 2.0],
             chords: [
               TimedChord(start: 0.0, end: 2.0, label: 'G', confidence: 0.95),
               TimedChord(start: 2.0, end: 4.0, label: 'C', confidence: 0.92),
             ],
           );

  EngineHello helloResult;
  EngineLoadResult loadResult;
  AnalysisResult analysisResult;

  /// Optional override returned by [melody]; defaults to `analysisResult.melody ?? Melody.empty`.
  Melody? melodyResult;

  /// Optional override returned by [band]; defaults to `analysisResult.band ?? BandAnalysis.empty`.
  BandAnalysis? bandResult;

  /// If non-null, the next command throws this error (and clears it).
  EngineError? nextError;

  /// Optional per-command error overrides (`cmd -> EngineError`).
  final Map<String, EngineError> commandErrors = {};

  /// Recorded history of commands sent to this fake engine.
  final List<Map<String, Object?>> commands = [];

  bool playing = false;
  double position = 0.0;
  double speed = 1.0;
  (double, double)? loopRange;
  bool disposed = false;

  final _events = StreamController<EngineEvent>.broadcast();

  @override
  Stream<EngineEvent> get events => _events.stream;

  @override
  Stream<ProgressEvent> get progressEvents =>
      _events.stream.where((e) => e is ProgressEvent).cast<ProgressEvent>();

  @override
  Stream<PositionEvent> get positionEvents =>
      _events.stream.where((e) => e is PositionEvent).cast<PositionEvent>();

  @override
  Stream<TunerEvent> get tunerEvents =>
      _events.stream.where((e) => e is TunerEvent).cast<TunerEvent>();

  @override
  Stream<RhythmTickEvent> get rhythmTickEvents =>
      _events.stream.where((e) => e is RhythmTickEvent).cast<RhythmTickEvent>();

  void emitProgress(EngineProgressStage stage, double fraction) {
    if (!_events.isClosed) {
      _events.add(ProgressEvent(stage: stage, fraction: fraction));
    }
  }

  void emitPosition(double t, bool isPlaying) {
    position = t;
    playing = isPlaying;
    if (!_events.isClosed) {
      _events.add(PositionEvent(t: t, playing: isPlaying));
    }
  }

  void _check(String cmd, [Map<String, Object?> params = const {}]) {
    if (disposed) {
      throw EngineError('disposed', 'FakeEngine disposed');
    }
    commands.add({'cmd': cmd, ...params});
    final oneShot = nextError;
    if (oneShot != null) {
      nextError = null;
      throw oneShot;
    }
    final mapped = commandErrors[cmd];
    if (mapped != null) throw mapped;
  }

  @override
  Future<EngineHello> hello() async {
    _check('hello');
    return helloResult;
  }

  @override
  Future<EngineLoadResult> loadFile(String path, {required String destDir, int? maxSeconds}) async {
    _check('load', {'path': path, 'dest_dir': destDir, 'max_seconds': ?maxSeconds});
    emitProgress(EngineProgressStage.decode, 0.5);
    emitProgress(EngineProgressStage.decode, 1.0);
    return loadResult;
  }

  @override
  Future<EngineLoadResult> loadUrl(String url, {required String destDir, int? maxSeconds}) async {
    _check('load', {'url': url, 'dest_dir': destDir, 'max_seconds': ?maxSeconds});
    emitProgress(EngineProgressStage.download, 0.5);
    emitProgress(EngineProgressStage.download, 1.0);
    emitProgress(EngineProgressStage.decode, 1.0);
    return loadResult;
  }

  @override
  Future<AnalysisResult> analyse({String? capture}) async {
    _check('analyse', {'capture': ?capture});
    emitProgress(EngineProgressStage.analyse, 0.5);
    emitProgress(EngineProgressStage.analyse, 1.0);
    return analysisResult;
  }

  @override
  Future<Melody> melody({List<double>? beats, MusicalKey? key, String? capture}) async {
    _check('melody', {
      'beats': ?beats,
      if (key != null) 'key': {'root': key.root.name, 'mode': key.mode.name},
      'capture': ?capture,
    });
    emitProgress(EngineProgressStage.melody, 0.5);
    emitProgress(EngineProgressStage.melody, 1.0);
    return melodyResult ?? analysisResult.melody ?? Melody.empty;
  }

  @override
  Future<BandAnalysis> band({
    List<double>? beats,
    List<TimedChord>? chords,
    List<MelodySection>? sections,
  }) async {
    _check('band', {'beats': ?beats, 'chords': ?chords, 'sections': ?sections});
    emitProgress(EngineProgressStage.band, 0.5);
    emitProgress(EngineProgressStage.band, 1.0);
    return bandResult ?? analysisResult.band ?? BandAnalysis.empty;
  }

  @override
  Future<void> play() async {
    _check('play');
    emitPosition(position, true);
  }

  @override
  Future<void> pause() async {
    _check('pause');
    emitPosition(position, false);
  }

  @override
  Future<void> seek(double positionSeconds) async {
    if (positionSeconds.isNaN || positionSeconds.isInfinite || positionSeconds < 0) {
      throw ArgumentError.value(positionSeconds, 'positionSeconds', 'must be finite and >= 0');
    }
    _check('seek', {'position': positionSeconds});
    emitPosition(positionSeconds, playing);
  }

  @override
  Future<void> setSpeed(double factor) async {
    if (factor.isNaN || factor < engineSpeedMin || factor > engineSpeedMax) {
      throw RangeError('speed factor must be in $engineSpeedMin..$engineSpeedMax, got $factor');
    }
    _check('speed', {'factor': factor});
    speed = factor;
  }

  @override
  Future<void> setLoop(double? a, double? b) async {
    if (a == null && b == null) {
      _check('loop', const {'a': null, 'b': null});
      loopRange = null;
      return;
    }
    if (a == null || b == null || !a.isFinite || !b.isFinite || a < 0 || b <= a) {
      throw ArgumentError('loop requires both a and b with 0 <= a < b');
    }
    _check('loop', {'a': a, 'b': b});
    loopRange = (a, b);
  }

  List<String> mutedChannels = const [];

  @override
  Future<void> setMix(List<String> muted) async {
    _check('set_mix', {'muted': muted});
    mutedChannels = List.unmodifiable(muted);
  }

  List<YouTubeVideo> searchResults = const [];

  @override
  Future<List<YouTubeVideo>> searchYouTube(String query, {int limit = 6, int? maxSeconds}) async {
    _check('youtube_search', {'query': query, 'limit': limit, 'max_seconds': ?maxSeconds});
    return searchResults.take(limit).toList();
  }

  @override
  Future<void> cancel() async {
    _check('cancel');
  }

  /// What [captureStop] answers (no file is written).
  EngineLoadResult captureResult = const EngineLoadResult(duration: 30.0, sampleRate: 48000, audioPath: '/tmp/audio.wav');
  bool capturing = false;

  void emitCapture(double seconds, double level, {bool silent = false}) {
    if (!_events.isClosed) _events.add(CaptureEvent(seconds: seconds, level: level, silent: silent));
  }

  /// As if the engine process had ended by itself.
  void emitExited([int code = 1]) {
    playing = false;
    capturing = false;
    tuning = false;
    playingToneHz = null;
    if (!_events.isClosed) _events.add(EngineExitedEvent(code));
  }

  void emitCaptureStopped({String reason = 'silence', double seconds = 30.0}) {
    if (!_events.isClosed) _events.add(CaptureStoppedEvent(reason: reason, seconds: seconds));
  }

  bool tuning = false;
  double tunerA4Hz = 440.0;
  double? playingToneHz;
  String? playingToneInstrument;
  bool rhythmPlaying = false;
  double rhythmBpm = 120.0;
  String? lastRhythmKit;
  List<Map<String, Object?>> rhythmSteps = const [];

  void emitTuner({double? hz, int? midi, double? cents, double clarity = 0.92, double rms = 0.12}) {
    if (!_events.isClosed) {
      _events.add(TunerEvent(hz: hz, midi: midi, cents: cents, clarity: clarity, rms: rms));
    }
  }

  void emitTunerStopped({String reason = 'source_ended'}) {
    tuning = false;
    if (!_events.isClosed) _events.add(TunerStoppedEvent(reason: reason));
  }

  void emitRhythmTick({
    bool playing = true,
    bool countingIn = false,
    int bar = 1,
    int beat = 1,
    int step = 0,
    double stepProgress = 0.0,
    double? bpm,
  }) {
    rhythmPlaying = playing;
    if (bpm != null) rhythmBpm = bpm;
    if (!_events.isClosed) {
      _events.add(
        RhythmTickEvent(
          playing: playing,
          countingIn: countingIn,
          bar: bar,
          beat: beat,
          step: step,
          stepProgress: stepProgress,
          bpm: bpm ?? rhythmBpm,
        ),
      );
    }
  }

  void emitRhythmStopped({String reason = 'audio_error'}) {
    rhythmPlaying = false;
    if (!_events.isClosed) _events.add(RhythmStoppedEvent(reason: reason));
  }

  @override
  Future<void> captureStart({required String destDir, int maxSeconds = maxCaptureSeconds, bool stopOnSilence = true}) async {
    if (maxSeconds < 1 || maxSeconds > maxCaptureSeconds) {
      throw RangeError.range(maxSeconds, 1, maxCaptureSeconds, 'maxSeconds');
    }
    _check('capture_start', {'dest_dir': destDir, 'max_seconds': maxSeconds, 'stop_on_silence': stopOnSilence});
    if (capturing || tuning) {
      throw EngineError('busy', 'Another audio capture or tuner session is active');
    }
    // as the engine: our own playback pauses while recording
    playing = false;
    capturing = true;
  }

  @override
  Future<EngineLoadResult> captureStop() async {
    _check('capture_stop');
    capturing = false;
    return captureResult;
  }

  @override
  Future<void> captureCancel() async {
    _check('capture_cancel');
    capturing = false;
  }

  double? tunerMinHz;
  double? tunerMaxHz;

  @override
  Future<void> tunerStart({double a4Hz = 440.0, double? minHz, double? maxHz}) async {
    if (!a4Hz.isFinite || a4Hz < tunerA4Min || a4Hz > tunerA4Max) {
      throw RangeError('a4Hz must be in $tunerA4Min..$tunerA4Max, got $a4Hz');
    }
    if (minHz != null && (!minHz.isFinite || minHz < 28.0 || minHz > 1400.0)) {
      throw RangeError('minHz must be in 28..1400, got $minHz');
    }
    if (maxHz != null && (!maxHz.isFinite || maxHz < 28.0 || maxHz > 1400.0)) {
      throw RangeError('maxHz must be in 28..1400, got $maxHz');
    }
    if (minHz != null && maxHz != null && minHz + 1.0 > maxHz) {
      throw RangeError('minHz ($minHz) must be at least 1 Hz below maxHz ($maxHz)');
    }
    final params = <String, Object?>{'a4_hz': a4Hz, 'min_hz': ?minHz, 'max_hz': ?maxHz};
    _check('tuner_start', params);
    if (capturing || tuning) {
      throw EngineError('busy', 'Another audio capture or tuner session is active');
    }
    playing = false;
    tuning = true;
    tunerA4Hz = a4Hz;
    tunerMinHz = minHz;
    tunerMaxHz = maxHz;
  }

  @override
  Future<void> tunerStop() async {
    _check('tuner_stop');
    tuning = false;
  }

  @override
  Future<void> playTone({required double hz, String instrument = 'guitar', double duration = 2.2}) async {
    if (!hz.isFinite || hz < toneHzMin || hz > toneHzMax) {
      throw RangeError('hz must be in $toneHzMin..$toneHzMax, got $hz');
    }
    if (!toneInstruments.contains(instrument)) {
      throw ArgumentError.value(instrument, 'instrument', 'must be one of $toneInstruments');
    }
    if (!duration.isFinite || duration < toneDurationMin || duration > toneDurationMax) {
      throw RangeError('duration must be in $toneDurationMin..$toneDurationMax, got $duration');
    }
    _check('play_tone', {'hz': hz, 'instrument': instrument, 'duration': duration});
    playingToneHz = hz;
    playingToneInstrument = instrument;
  }

  @override
  Future<void> stopTone() async {
    _check('stop_tone');
    playingToneHz = null;
    playingToneInstrument = null;
  }

  @override
  Future<void> rhythmStart({
    required double bpm,
    required int beatsPerBar,
    int beatUnit = 4,
    int subdivision = 2,
    double swing = 0.0,
    int countInBars = 0,
    required List<Map<String, Object?>> steps,
    Map<String, bool>? mutes,
    Map<String, double>? volumes,
    List<double>? chordFreqs,
    Map<String, Object?>? ramp,
    String? kit,
  }) async {
    _check('rhythm_start', {
      'bpm': bpm,
      'beats_per_bar': beatsPerBar,
      'beat_unit': beatUnit,
      'subdivision': subdivision,
      'swing': swing,
      'count_in_bars': countInBars,
      'steps': steps,
      'mutes': ?mutes,
      'volumes': ?volumes,
      'chord_freqs': ?chordFreqs,
      'ramp': ?ramp,
      'kit': ?kit,
    });
    if (capturing) {
      throw EngineError('busy', 'Another audio capture session is active');
    }
    playing = false;
    tuning = false;
    playingToneHz = null;
    rhythmPlaying = true;
    rhythmBpm = bpm;
    if (kit != null) lastRhythmKit = kit;
    rhythmSteps = steps;
  }

  @override
  Future<bool> rhythmUpdate({
    double? bpm,
    int? beatsPerBar,
    int? beatUnit,
    int? subdivision,
    double? swing,
    List<Map<String, Object?>>? steps,
    Map<String, bool>? mutes,
    Map<String, double>? volumes,
    List<double>? chordFreqs,
    Map<String, Object?>? ramp,
    bool clearRamp = false,
    String? kit,
  }) async {
    _check('rhythm_update', {
      'bpm': ?bpm,
      'beats_per_bar': ?beatsPerBar,
      'beat_unit': ?beatUnit,
      'subdivision': ?subdivision,
      'swing': ?swing,
      'steps': ?steps,
      'mutes': ?mutes,
      'volumes': ?volumes,
      'chord_freqs': ?chordFreqs,
      'kit': ?kit,
      if (clearRamp) 'ramp': null else 'ramp': ?ramp,
    });
    if (bpm != null) rhythmBpm = bpm;
    if (steps != null) rhythmSteps = steps;
    if (kit != null) lastRhythmKit = kit;
    return rhythmPlaying;
  }

  @override
  Future<void> rhythmStop() async {
    _check('rhythm_stop');
    rhythmPlaying = false;
  }

  @override
  Future<void> rhythmPreviewHit({
    required String kind,
    double velocity = 0.85,
    List<double>? chordFreqs,
    String? kit,
  }) async {
    _check('rhythm_preview_hit', {
      'kind': kind,
      'velocity': velocity,
      'chord_freqs': ?chordFreqs,
      'kit': ?kit,
    });
    if (kit != null) lastRhythmKit = kit;
  }

  @override
  Future<void> quit() async {
    _check('quit');
    playing = false;
    capturing = false;
    tuning = false;
    rhythmPlaying = false;
    playingToneHz = null;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    playing = false;
    capturing = false;
    tuning = false;
    rhythmPlaying = false;
    playingToneHz = null;
    if (!_events.isClosed) {
      await _events.close();
    }
  }
}
