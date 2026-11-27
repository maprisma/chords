// Stand-in for the core's EngineClient / FakeEngine (plan §1 protocol, §2 client).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'song.dart';
import 'theory.dart';

sealed class EngineEvent {
  const EngineEvent();
}

/// `progress {stage: download|decode|analyse, fraction}`.
class EngineProgress extends EngineEvent {
  const EngineProgress(this.stage, this.fraction);
  final String stage;
  final double fraction;
}

/// `position {t, playing}`, about every 30 ms while playing.
class EnginePosition extends EngineEvent {
  const EnginePosition(this.t, this.playing);
  final double t;
  final bool playing;
}

/// `capture {seconds, level_rms, silent}` about five times a second while listening.
class EngineCapture extends EngineEvent {
  const EngineCapture(this.seconds, this.level, this.silent);
  final double seconds;

  /// RMS level 0…1.
  final double level;
  final bool silent;
}

/// The engine ended a capture by itself (silence after the song, or max_seconds): the window
/// asks for the result with capture_stop. Assumed event `capture_ended {reason}`.
class EngineCaptureEnded extends EngineEvent {
  const EngineCaptureEnded(this.reason);
  final String reason;
}

/// The engine process ended (crash or quit).
class EngineGone extends EngineEvent {
  const EngineGone(this.message);
  final String message;
}

class EngineError implements Exception {
  const EngineError(this.code, [this.message = '']);

  /// unsupported_format, youtube_unavailable, network, too_long, no_audio_device, cancelled,
  /// not_installed, engine_exited, timeout, protocol.
  final String code;
  final String message;
  @override
  String toString() => message.isEmpty ? code : '$code: $message';
}

class LoadResult {
  const LoadResult({this.title, required this.duration, this.sampleRate = 22050, required this.audioPath});
  final String? title;
  final double duration;
  final int sampleRate;
  final String audioPath;
}

class Analysis {
  const Analysis({this.keyRoot, this.keyMode = 'major', this.keyConfidence = 0, this.tempo, this.beats = const [], this.downbeats = const [], this.chords = const []});
  final String? keyRoot;
  final String keyMode;
  final double keyConfidence;
  final double? tempo;
  final List<double> beats, downbeats;
  final List<TimedChord> chords;

  /// "G", "Em".
  String? get key => keyRoot == null ? null : '$keyRoot${keyMode == 'minor' ? 'm' : ''}';

  Map<String, Object?> toJson() => {
    'key': {'root': keyRoot, 'mode': keyMode, 'confidence': keyConfidence},
    'tempo_bpm': tempo,
    'beats': beats,
    'downbeats': downbeats,
    'chords': [for (final c in chords) {'start': c.start, 'end': c.end, 'label': c.chord?.toString() ?? 'N'}],
  };

  static Analysis fromJson(Object? v) {
    if (v is! Map) return const Analysis();
    double? d(Object? x) => x is num ? x.toDouble() : null;
    final k = v['key'] is Map ? v['key'] as Map : const {};
    return Analysis(
      keyRoot: k['root'] is String && Note.parse(k['root'] as String) != null ? k['root'] as String : null,
      keyMode: k['mode'] == 'minor' ? 'minor' : 'major',
      keyConfidence: d(k['confidence']) ?? 0,
      tempo: d(v['tempo_bpm']),
      beats: [for (final b in (v['beats'] as List? ?? const [])) ?d(b)],
      downbeats: [for (final b in (v['downbeats'] as List? ?? const [])) ?d(b)],
      chords: [
        for (final c in (v['chords'] as List? ?? const []))
          if (c is Map && d(c['start']) != null && d(c['end']) != null) TimedChord(start: d(c['start'])!, end: d(c['end'])!, chord: Chord.tryParse('${c['label']}')),
      ],
    );
  }
}

/// What the window needs from `maprisma-chords-engine`.
abstract interface class ChordsEngine {
  Stream<EngineEvent> get events;
  Future<Map<String, Object?>> hello();
  Future<LoadResult> load({String? path, String? url, required String destDir});
  Future<Analysis> analyse();
  Future<void> play();
  Future<void> pause();
  Future<void> seek(double position);
  Future<void> speed(double factor);
  Future<void> loop(double? a, double? b);
  Future<void> cancel();

  /// Listen: record the desktop's sound into [destDir] (at most [maxSeconds], ≤ 900).
  Future<void> captureStart({required String destDir, int maxSeconds = 900, bool stopOnSilence = true});

  /// The recording so far, saved; the reply is like load's (source "capture").
  Future<LoadResult> captureStop();
  Future<void> captureCancel();
  Future<void> dispose();
}

/// The real engine: a child process speaking JSON lines; started on first use, killed on dispose.
class EngineClient implements ChordsEngine {
  EngineClient({String? program}) : program = program ?? findEngine();

  final String? program;
  Process? _process;
  int _next = 1;
  final _pending = <int, Completer<Map<String, Object?>>>{};
  final _events = StreamController<EngineEvent>.broadcast();
  bool _disposed = false;

  /// Next to the window's program (bundle/bin), else on PATH.
  static String? findEngine() {
    final here = p.join(p.dirname(Platform.resolvedExecutable), 'bin', 'maprisma-chords-engine');
    if (File(here).existsSync()) return here;
    for (final dir in (Platform.environment['PATH'] ?? '').split(':')) {
      if (dir.isEmpty) continue;
      final f = p.join(dir, 'maprisma-chords-engine');
      if (File(f).existsSync()) return f;
    }
    return null;
  }

  @override
  Stream<EngineEvent> get events => _events.stream;

  Future<Process> _start() async {
    final running = _process;
    if (running != null) return running;
    final exe = program;
    if (exe == null) throw const EngineError('not_installed', 'maprisma-chords-engine is not installed');
    final proc = await Process.start(exe, const []);
    _process = proc;
    proc.stderr.drain<void>().ignore();
    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(_line, onDone: () {
      _process = null;
      for (final c in _pending.values) {
        if (!c.isCompleted) c.completeError(const EngineError('engine_exited'));
      }
      _pending.clear();
      if (!_disposed) _events.add(const EngineGone('engine_exited'));
    });
    return proc;
  }

  void _line(String line) {
    if (line.length > 4 * 1024 * 1024) return;
    Object? v;
    try {
      v = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (v is! Map) return;
    final m = Map<String, Object?>.from(v);
    if (m['id'] is int) {
      final c = _pending.remove(m['id']);
      if (c == null || c.isCompleted) return;
      if (m['ok'] == true) {
        c.complete(m);
      } else {
        final e = m['error'] is Map ? m['error'] as Map : const {};
        c.completeError(EngineError('${e['code'] ?? 'error'}', '${e['message'] ?? ''}'));
      }
      return;
    }
    double d(Object? x) => x is num ? x.toDouble() : 0;
    switch (m['event']) {
      case 'progress':
        _events.add(EngineProgress('${m['stage']}', d(m['fraction']).clamp(0, 1)));
      case 'position':
        _events.add(EnginePosition(d(m['t']), m['playing'] == true));
      case 'capture':
        _events.add(EngineCapture(d(m['seconds']), d(m['level_rms']).clamp(0, 1).toDouble(), m['silent'] == true));
      case 'capture_ended':
        _events.add(EngineCaptureEnded('${m['reason'] ?? ''}'));
    }
  }

  Future<Map<String, Object?>> _call(String cmd, [Map<String, Object?> args = const {}, Duration timeout = const Duration(seconds: 10)]) async {
    if (_disposed) throw const EngineError('engine_exited');
    final proc = await _start();
    final id = _next++;
    final c = Completer<Map<String, Object?>>();
    _pending[id] = c;
    proc.stdin.writeln(jsonEncode({'id': id, 'cmd': cmd, ...args}));
    return c.future.timeout(timeout, onTimeout: () {
      _pending.remove(id);
      throw const EngineError('timeout');
    });
  }

  @override
  Future<Map<String, Object?>> hello() => _call('hello');

  @override
  Future<LoadResult> load({String? path, String? url, required String destDir}) async {
    final r = await _call('load', {'path': ?path, 'url': ?url, 'dest_dir': destDir}, const Duration(minutes: 10));
    return LoadResult(
      title: r['title'] is String ? r['title'] as String : null,
      duration: (r['duration'] as num?)?.toDouble() ?? 0,
      sampleRate: (r['sample_rate'] as num?)?.toInt() ?? 22050,
      audioPath: '${r['audio_path'] ?? path ?? ''}',
    );
  }

  @override
  Future<Analysis> analyse() async => Analysis.fromJson(await _call('analyse', const {}, const Duration(minutes: 5)));

  @override
  Future<void> captureStart({required String destDir, int maxSeconds = 900, bool stopOnSilence = true}) =>
      _call('capture_start', {'dest_dir': destDir, 'max_seconds': maxSeconds.clamp(1, 900), 'stop_on_silence': stopOnSilence});

  @override
  Future<LoadResult> captureStop() async {
    final r = await _call('capture_stop', const {}, const Duration(minutes: 2));
    return LoadResult(
      title: r['title'] is String ? r['title'] as String : null,
      duration: (r['duration'] as num?)?.toDouble() ?? 0,
      sampleRate: (r['sample_rate'] as num?)?.toInt() ?? 22050,
      audioPath: '${r['audio_path'] ?? ''}',
    );
  }

  @override
  Future<void> captureCancel() => _call('capture_cancel');

  @override
  Future<void> play() => _call('play');
  @override
  Future<void> pause() => _call('pause');
  @override
  Future<void> seek(double position) => _call('seek', {'position': position});
  @override
  Future<void> speed(double factor) => _call('speed', {'factor': factor.clamp(.5, 1.0)});
  @override
  Future<void> loop(double? a, double? b) => _call('loop', {'loop': a == null || b == null ? null : {'a': a, 'b': b}});
  @override
  Future<void> cancel() async {
    if (_process == null) return;
    await _call('cancel');
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    final proc = _process;
    if (proc != null) {
      try {
        proc.stdin.writeln(jsonEncode({'id': _next++, 'cmd': 'quit'}));
        await proc.stdin.flush();
      } on Object {
        // gone already
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      proc.kill(ProcessSignal.sigkill);
    }
    _disposed = true;
    await _events.close();
  }
}

/// An engine without audio or processes, for tests and screenshots: [load] reports progress and
/// [analysis]; play ticks a clock (every [tick]) at the speed set.
class FakeEngine implements ChordsEngine {
  FakeEngine({Analysis? analysis, this.duration = 32, this.title = 'Fake song', this.tick = const Duration(milliseconds: 30), this.failLoad, this.loadSteps = 3, this.stepTime = const Duration(milliseconds: 20)}) : analysis = analysis ?? demoAnalysis();

  final Analysis analysis;
  final double duration;
  final String title;
  final Duration tick;

  /// An error code [load] fails with (e.g. 'youtube_unavailable').
  final String? failLoad;
  final int loadSteps;
  final Duration stepTime;

  final calls = <String>[];
  final _events = StreamController<EngineEvent>.broadcast();
  Timer? _clock;
  double position = 0, factor = 1;
  double? loopA, loopB;
  bool playing = false, _cancelled = false, disposed = false;

  /// Four bars each of G, Em, C, D at 120 BPM (two seconds a bar).
  static Analysis demoAnalysis({double bars = 16}) {
    final chords = <TimedChord>[];
    const names = ['G', 'Em', 'C', 'D'];
    for (var i = 0; i < bars; i++) {
      chords.add(TimedChord(start: i * 2.0, end: i * 2.0 + 2, chord: Chord.parse(names[i % 4])));
    }
    return Analysis(keyRoot: 'G', keyMode: 'major', keyConfidence: .8, tempo: 120, beats: [for (var i = 0; i < bars * 4; i++) i * .5], downbeats: [for (var i = 0; i < bars; i++) i * 2.0], chords: chords);
  }

  @override
  Stream<EngineEvent> get events => _events.stream;

  @override
  Future<Map<String, Object?>> hello() async {
    calls.add('hello');
    return {'version': 'fake', 'formats': ['wav', 'flac', 'mp3', 'ogg', 'm4a'], 'youtube': true};
  }

  @override
  Future<LoadResult> load({String? path, String? url, required String destDir}) async {
    calls.add('load ${path ?? url}');
    _cancelled = false;
    final stages = url != null ? ['download', 'decode'] : ['decode'];
    for (final stage in stages) {
      for (var i = 1; i <= loadSteps; i++) {
        await Future<void>.delayed(stepTime);
        if (_cancelled) throw const EngineError('cancelled');
        if (!_events.isClosed) _events.add(EngineProgress(stage, i / loadSteps));
      }
    }
    if (failLoad != null) throw EngineError(failLoad!);
    position = 0;
    return LoadResult(title: url != null ? title : null, duration: duration, audioPath: path ?? p.join(destDir, 'audio.m4a'));
  }

  @override
  Future<Analysis> analyse() async {
    calls.add('analyse');
    for (var i = 1; i <= loadSteps; i++) {
      await Future<void>.delayed(stepTime);
      if (_cancelled) throw const EngineError('cancelled');
      if (!_events.isClosed) _events.add(EngineProgress('analyse', i / loadSteps));
    }
    return analysis;
  }

  void _emit() {
    if (!_events.isClosed) _events.add(EnginePosition(position, playing));
  }

  @override
  Future<void> play() async {
    calls.add('play');
    playing = true;
    _clock?.cancel();
    _clock = Timer.periodic(tick, (_) {
      position += tick.inMicroseconds / 1e6 * factor;
      if (loopA != null && loopB != null && position >= loopB!) position = loopA!;
      if (position >= duration) {
        position = duration;
        playing = false;
        _clock?.cancel();
      }
      _emit();
    });
    _emit();
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    playing = false;
    _clock?.cancel();
    _emit();
  }

  @override
  Future<void> seek(double to) async {
    calls.add('seek ${to.toStringAsFixed(1)}');
    position = to.clamp(0, duration);
    _emit();
  }

  @override
  Future<void> speed(double f) async {
    calls.add('speed $f');
    factor = f.clamp(.5, 1.0);
  }

  @override
  Future<void> loop(double? a, double? b) async {
    calls.add('loop $a $b');
    loopA = a;
    loopB = b;
  }

  @override
  Future<void> cancel() async {
    calls.add('cancel');
    _cancelled = true;
  }

  Timer? _capture;
  double captured = 0;
  String? _captureDir;

  /// Levels the fake reports while listening (cycled).
  List<double> levels = const [.2, .5, .35, .7, .1];

  @override
  Future<void> captureStart({required String destDir, int maxSeconds = 900, bool stopOnSilence = true}) async {
    calls.add('capture_start $maxSeconds $stopOnSilence');
    captured = 0;
    _captureDir = destDir;
    var i = 0;
    _capture?.cancel();
    _capture = Timer.periodic(const Duration(milliseconds: 200), (_) {
      captured += .2;
      final level = levels[i++ % levels.length];
      if (!_events.isClosed) _events.add(EngineCapture(captured, level, level < .15));
      if (captured >= maxSeconds) {
        _capture?.cancel();
        if (!_events.isClosed) _events.add(const EngineCaptureEnded('max_seconds'));
      }
    });
  }

  /// The fake ends a capture by itself (as on silence).
  void endCapture([String reason = 'silence']) {
    _capture?.cancel();
    if (!_events.isClosed) _events.add(EngineCaptureEnded(reason));
  }

  @override
  Future<LoadResult> captureStop() async {
    calls.add('capture_stop');
    _capture?.cancel();
    final dir = _captureDir;
    if (dir == null) throw const EngineError('protocol', 'no capture running');
    final path = p.join(dir, 'audio.wav');
    File(path).writeAsBytesSync(List.filled(64, 0));
    _captureDir = null;
    return LoadResult(duration: captured, audioPath: path);
  }

  @override
  Future<void> captureCancel() async {
    calls.add('capture_cancel');
    _capture?.cancel();
    _captureDir = null;
  }

  @override
  Future<void> dispose() async {
    _clock?.cancel();
    _capture?.cancel();
    disposed = true;
    if (!_events.isClosed) await _events.close();
  }
}
