/// Client for the `maprisma-chords-engine` subprocess (JSON lines on stdin/stdout),
/// plus [FakeEngine] for deterministic in-memory tests.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'song.dart';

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
  });

  final String? title;
  final double duration;
  final int sampleRate;
  final String audioPath;

  Map<String, Object?> toJson() => {
    if (title != null) 'title': title,
    'duration': duration,
    'sample_rate': sampleRate,
    'audio_path': audioPath,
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
    final sampleRate = rawSampleRate.toInt();
    if (duration.isNaN || duration.isInfinite || duration < 0 || sampleRate <= 0) {
      throw EngineError('protocol', 'Invalid load reply values: $json');
    }
    return EngineLoadResult(
      title: rawTitle as String?,
      duration: duration,
      sampleRate: sampleRate,
      audioPath: rawAudioPath,
    );
  }
}

/// Stage reported in a [ProgressEvent].
enum EngineProgressStage {
  download,
  decode,
  analyse;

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

/// Common interface implemented by [EngineClient] (subprocess) and [FakeEngine] (tests).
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

/// The longest Listen recording the engine takes (seconds).
const maxCaptureSeconds = 900;

abstract interface class EngineBackend {
  /// All engine events (`progress` and `position`).
  Stream<EngineEvent> get events;

  /// Filtered stream of [ProgressEvent]s.
  Stream<ProgressEvent> get progressEvents;

  /// Filtered stream of [PositionEvent]s.
  Stream<PositionEvent> get positionEvents;

  Future<EngineHello> hello();

  /// Loads a local audio file into the engine, storing artifacts in [destDir].
  Future<EngineLoadResult> loadFile(String path, {required String destDir});

  /// Downloads and loads a YouTube URL into the engine, saving `audio.m4a` in [destDir].
  Future<EngineLoadResult> loadUrl(String url, {required String destDir});

  /// Runs chord, beat, and key detection on the currently loaded track.
  Future<AnalysisResult> analyse();

  Future<void> play();
  Future<void> pause();
  Future<void> seek(double positionSeconds);

  /// Sets time-stretched playback speed (`factor` in `0.5..1.0`).
  Future<void> setSpeed(double factor);

  /// Sets A–B playback loop (`0 <= a < b`) or clears the loop when both are `null`.
  Future<void> setLoop(double? a, double? b);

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

  /// Requests graceful exit of the engine process.
  Future<void> quit();

  /// Tears down the engine and ensures any child process is terminated.
  Future<void> dispose();
}

/// Subprocess client speaking the JSON-lines protocol to `maprisma-chords-engine`.
///
/// Protocol summary:
/// - Requests: `{"id": N, "cmd": "...", ...}\n`
/// - Replies: `{"id": N, "ok": true, ...}` or `{"id": N, "ok": false, "error": {"code": "...", "message": "..."}}`
/// - Events: `{"event": "progress", "stage": "download|decode|analyse", "fraction": 0.5}`
///   or `{"event": "position", "t": 12.3, "playing": true}`
final class EngineClient implements EngineBackend {
  EngineClient({
    this.executable = 'maprisma-chords-engine',
    this.arguments = const [],
    this.workingDirectory,
    this.environment,
    this.defaultTimeout = const Duration(seconds: 30),
    this.loadTimeout = const Duration(minutes: 3),
    this.analyseTimeout = const Duration(minutes: 3),
    this.maxLineChars = 4 * 1024 * 1024,
  });

  final String executable;
  final List<String> arguments;
  final String? workingDirectory;
  final Map<String, String>? environment;
  final Duration defaultTimeout;
  final Duration loadTimeout;
  final Duration analyseTimeout;
  final int maxLineChars;

  Process? _process;
  StreamSubscription<String>? _stdoutSub;
  StreamSubscription<List<int>>? _stderrSub;
  final _events = StreamController<EngineEvent>.broadcast();
  final _pending = <int, Completer<Map<String, Object?>>>{};
  final _lineBuf = StringBuffer();
  var _discardingLine = false;
  var _lastWasCr = false;
  var _nextId = 1;
  var _disposed = false;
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
    proc.stdin.done.ignore();

    // Drain stderr so the child never blocks on a full stderr pipe.
    _stderrSub = proc.stderr.listen((_) {}, onError: (_) {});

    _lineBuf.clear();
    _discardingLine = false;
    _lastWasCr = false;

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
        }
      }),
    );
  }

  /// Splits UTF-8 chunks into lines while bounding buffered memory to [maxLineChars].
  void _onStdoutChunk(String chunk) {
    if (chunk.isEmpty) return;
    var start = 0;
    if (_lastWasCr) {
      _lastWasCr = false;
      if (chunk.codeUnitAt(0) == 0x0A) {
        start = 1;
      }
    }

    var segStart = start;
    for (var i = start; i < chunk.length; i++) {
      final cu = chunk.codeUnitAt(i);
      if (cu == 0x0A || cu == 0x0D) {
        _appendSegment(chunk, segStart, i);
        if (_discardingLine) {
          _discardingLine = false;
          _lineBuf.clear();
        } else {
          final line = _lineBuf.toString();
          _lineBuf.clear();
          _onLine(line);
        }
        if (cu == 0x0D) {
          if (i + 1 < chunk.length && chunk.codeUnitAt(i + 1) == 0x0A) {
            i++;
          } else if (i + 1 == chunk.length) {
            _lastWasCr = true;
          }
        }
        segStart = i + 1;
      }
    }
    if (segStart < chunk.length) {
      _appendSegment(chunk, segStart, chunk.length);
    }
  }

  void _appendSegment(String chunk, int start, int end) {
    if (_discardingLine || end <= start) return;
    final segLen = end - start;
    if (_lineBuf.length + segLen > maxLineChars) {
      _lineBuf.clear();
      _discardingLine = true;
      return;
    }
    _lineBuf.write(start == 0 && end == chunk.length ? chunk : chunk.substring(start, end));
  }

  void _onLine(String line) {
    if (line.isEmpty || line.length > maxLineChars) return;
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    final map = Map<String, Object?>.from(decoded);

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
          _events.add(
            ProgressEvent(
              stage: EngineProgressStage.parse(stageRaw),
              fraction: fraction.clamp(0.0, 1.0),
            ),
          );
        } on FormatException {
          // ignore unknown stage
        }
      }
    } else if (kind == 'capture') {
      final rawSeconds = map['seconds'];
      final rawLevel = map['level_rms'];
      final seconds = rawSeconds is num ? rawSeconds.toDouble() : null;
      final level = rawLevel is num ? rawLevel.toDouble() : 0.0;
      if (seconds != null && !seconds.isNaN && !seconds.isInfinite && !level.isNaN && !level.isInfinite) {
        _events.add(CaptureEvent(seconds: seconds, level: level.clamp(0.0, 1.0), silent: map['silent'] == true));
      }
    } else if (kind == 'capture_stopped') {
      final reason = map['reason'];
      final rawSeconds = map['seconds'];
      final seconds = rawSeconds is num && !rawSeconds.isNaN && !rawSeconds.isInfinite ? rawSeconds.toDouble() : 0.0;
      _events.add(CaptureStoppedEvent(reason: reason is String ? reason : '', seconds: seconds));
    } else if (kind == 'position') {
      final rawT = map['t'];
      final rawPlaying = map['playing'];
      final t = rawT is num ? rawT.toDouble() : null;
      if (t != null && !t.isNaN && !t.isInfinite && rawPlaying is bool) {
        _events.add(PositionEvent(t: t, playing: rawPlaying));
      }
    }
  }

  void _onStdoutClosed() {
    if (!_discardingLine && _lineBuf.isNotEmpty) {
      final trailing = _lineBuf.toString();
      _lineBuf.clear();
      _onLine(trailing);
    }
    _lineBuf.clear();
    _discardingLine = false;
    _lastWasCr = false;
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

    final id = _nextId++;
    final completer = Completer<Map<String, Object?>>();
    _pending[id] = completer;

    final payload = <String, Object?>{'id': id, 'cmd': cmd, ...params};
    try {
      proc.stdin.writeln(jsonEncode(payload));
      await proc.stdin.flush();
    } on Object catch (e) {
      _pending.remove(id);
      throw EngineError('process_exited', 'Failed writing to engine stdin: $e');
    }

    final limit = timeout ?? defaultTimeout;
    try {
      return await completer.future.timeout(limit);
    } on TimeoutException {
      _pending.remove(id);
      throw EngineError('timeout', 'Engine command "$cmd" timed out after ${limit.inMilliseconds}ms');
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
  Future<EngineLoadResult> loadFile(String path, {required String destDir}) async {
    final reply = await _request(
      'load',
      {'path': path, 'dest_dir': destDir},
      loadTimeout,
    );
    try {
      return EngineLoadResult.fromJson(reply);
    } on EngineError {
      rethrow;
    } on Object catch (e) {
      throw EngineError('protocol', 'Invalid load reply: $e');
    }
  }

  @override
  Future<EngineLoadResult> loadUrl(String url, {required String destDir}) async {
    final reply = await _request(
      'load',
      {'url': url, 'dest_dir': destDir},
      loadTimeout,
    );
    try {
      return EngineLoadResult.fromJson(reply);
    } on EngineError {
      rethrow;
    } on Object catch (e) {
      throw EngineError('protocol', 'Invalid load reply: $e');
    }
  }

  @override
  Future<AnalysisResult> analyse() async {
    final reply = await _request('analyse', const {}, analyseTimeout);
    try {
      return AnalysisResult.fromJson(reply);
    } on EngineError {
      rethrow;
    } on Object catch (e) {
      throw EngineError('protocol', 'Invalid analyse reply: $e');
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
    if (factor.isNaN || factor < 0.5 || factor > 1.0) {
      throw RangeError('speed factor must be in 0.5..1.0, got $factor');
    }
    await _request('speed', {'factor': factor});
  }

  @override
  Future<void> setLoop(double? a, double? b) async {
    if (a == null && b == null) {
      await _request('loop', const {'a': null, 'b': null});
      return;
    }
    if (a == null || b == null || a < 0 || b <= a || a.isNaN || b.isNaN) {
      throw ArgumentError('loop requires both a and b with 0 <= a < b');
    }
    await _request('loop', {'a': a, 'b': b});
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
  }

  @override
  Future<EngineLoadResult> captureStop() async {
    final reply = await _request('capture_stop', const {}, loadTimeout);
    try {
      return EngineLoadResult.fromJson(reply);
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
  Future<void> quit() async {
    if (_process == null || _disposed) return;
    try {
      await _request('quit', const {}, const Duration(seconds: 2));
    } on EngineError {
      // process may already exit before replying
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
  Future<EngineLoadResult> loadFile(String path, {required String destDir}) async {
    _check('load', {'path': path, 'dest_dir': destDir});
    emitProgress(EngineProgressStage.decode, 0.5);
    emitProgress(EngineProgressStage.decode, 1.0);
    return loadResult;
  }

  @override
  Future<EngineLoadResult> loadUrl(String url, {required String destDir}) async {
    _check('load', {'url': url, 'dest_dir': destDir});
    emitProgress(EngineProgressStage.download, 0.5);
    emitProgress(EngineProgressStage.download, 1.0);
    emitProgress(EngineProgressStage.decode, 1.0);
    return loadResult;
  }

  @override
  Future<AnalysisResult> analyse() async {
    _check('analyse');
    emitProgress(EngineProgressStage.analyse, 0.5);
    emitProgress(EngineProgressStage.analyse, 1.0);
    return analysisResult;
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
    if (factor.isNaN || factor < 0.5 || factor > 1.0) {
      throw RangeError('speed factor must be in 0.5..1.0, got $factor');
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
    if (a == null || b == null || a < 0 || b <= a || a.isNaN || b.isNaN) {
      throw ArgumentError('loop requires both a and b with 0 <= a < b');
    }
    _check('loop', {'a': a, 'b': b});
    loopRange = (a, b);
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

  void emitCaptureStopped({String reason = 'silence', double seconds = 30.0}) {
    if (!_events.isClosed) _events.add(CaptureStoppedEvent(reason: reason, seconds: seconds));
  }

  @override
  Future<void> captureStart({required String destDir, int maxSeconds = maxCaptureSeconds, bool stopOnSilence = true}) async {
    if (maxSeconds < 1 || maxSeconds > maxCaptureSeconds) {
      throw RangeError.range(maxSeconds, 1, maxCaptureSeconds, 'maxSeconds');
    }
    _check('capture_start', {'dest_dir': destDir, 'max_seconds': maxSeconds, 'stop_on_silence': stopOnSilence});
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

  @override
  Future<void> quit() async {
    _check('quit');
    playing = false;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    playing = false;
    if (!_events.isClosed) {
      await _events.close();
    }
  }
}
