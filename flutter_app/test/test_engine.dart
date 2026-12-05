// A timed fake of the engine for the window's tests (the core's FakeEngine answers at once;
// these tests need progress over time, Cancel, a playing clock and a recording): no processes,
// no audio, no network.
import 'dart:async';
import 'dart:io';

import 'package:maprisma_chords/core_bridge.dart';
import 'package:path/path.dart' as p;

class TestEngine implements EngineBackend, KillableEngine {
  TestEngine({AnalysisResult? analysis, this.melodyResult, this.bandResult, this.duration = 32, this.title = 'Fake song', this.tick = const Duration(milliseconds: 30), this.failLoad, this.failMelody, this.loadSteps = 3, this.stepTime = const Duration(milliseconds: 20)})
      : analysis = analysis ?? demoAnalysis();

  final AnalysisResult analysis;
  final Melody? melodyResult;
  final BandAnalysis? bandResult;
  final double duration;
  final String title;
  final Duration tick;

  /// An error code load or melody fails with (e.g. 'youtube_unavailable').
  final String? failLoad;
  final String? failMelody;
  final int loadSteps;
  final Duration stepTime;

  final calls = <String>[];

  /// The genre tag a loaded file answers with (the engine's optional `genre`).
  String? genre;
  final _events = StreamController<EngineEvent>.broadcast();
  Timer? _clock, _capture;
  double position = 0, factor = 1, captured = 0;
  double? loopA, loopB;
  List<String> mutedChannels = const [];
  List<YouTubeVideo> searchResults = const [];
  bool failSearch = false;

  /// An error code analyse fails with (e.g. 'timeout'), and the last load's max_seconds.
  String? failAnalyse;
  int? lastLoadMaxSeconds;
  Completer<List<YouTubeVideo>>? searchGate;
  bool failSetMix = false;
  bool playing = false, disposed = false, _cancelled = false;
  String? _captureDir;

  /// How long speed/loop answers take (a slow engine).
  Duration rpcDelay = Duration.zero;

  /// How long seek answers take.
  Duration seekDelay = Duration.zero;

  /// How long capture_start takes to answer.
  Duration captureStartDelay = Duration.zero;

  /// How long play() takes to answer (it reports playing first, as the engine does).
  Duration playDelay = Duration.zero;

  /// The engine process dies on pause().
  bool dieOnPause = false;

  /// How long pause() takes to answer.
  Duration pauseDelay = Duration.zero;

  /// pause() sends no position event (a slow engine).
  bool quietPause = false;

  /// The engine process ends by itself.
  void die([int code = 1]) {
    _capture?.cancel();
    _clock?.cancel();
    capturing = false;
    playing = false;
    tuning = false;
    rhythmPlaying = false;
    playingToneHz = null;
    _emit(EngineExitedEvent(code));
  }

  /// No capture events at all (PipeWire delivers nothing while the sink is idle).
  bool silentCapture = false;
  bool capturing = false;

  /// Tuner fake state.
  bool tuning = false;
  double tunerA4Hz = 440.0;
  /// tuner_start opens the microphone but then answers with a `timeout` error.
  bool tunerStartTimesOut = false;

  /// tuner_stop takes this long to answer (the microphone thread is joined).
  Duration tunerStopDelay = Duration.zero;

  /// tuner_stop fails with this error code (e.g. 'timeout': the engine did not confirm in time);
  /// the microphone stays open in the engine until the process is ended.
  String? failTunerStop;

  /// killProcess() calls (the engine process was ended at once).
  int kills = 0;

  /// killProcess() is not confirmed: false answers false and the process lives on; an error
  /// object is thrown instead (1.7.15: the window must then keep the tuner on).
  bool killConfirms = true;
  Object? killThrows;

  /// rhythm_update takes this long to answer (a slow engine); the bpm each request carried.
  Duration rhythmUpdateDelay = Duration.zero;
  final rhythmUpdateBpms = <double?>[];

  /// stop_tone takes this long to answer.
  Duration stopToneDelay = Duration.zero;

  String? failTunerStart;
  double? playingToneHz;
  String? playingToneInstrument;

  /// Rhythm sequencer fake state.
  bool rhythmPlaying = false;
  double rhythmBpm = 120.0;
  String? lastRhythmKit;
  String? lastRhythmUpdateKit;
  String? lastRhythmPreviewKit;
  List<double>? lastRhythmPreviewChordFreqs;
  String? failRhythmStart;

  void emitTuner({double? hz, int? midi, double? cents, double clarity = 0.94, double rms = 0.14}) {
    _emit(TunerEvent(hz: hz, midi: midi, cents: cents, clarity: clarity, rms: rms));
  }

  void emitTunerStopped({String reason = 'source_ended'}) {
    tuning = false;
    _emit(TunerStoppedEvent(reason: reason));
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
    _emit(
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

  void emitRhythmStopped({String reason = 'audio_error'}) {
    rhythmPlaying = false;
    _emit(RhythmStoppedEvent(reason: reason));
  }

  /// Levels reported while listening (cycled).
  List<double> levels = const [.2, .5, .35, .7, .1];

  /// Four bars each of G, Em, C, D at 120 BPM (two seconds a bar).
  static AnalysisResult demoAnalysis({int bars = 16}) {
    const names = ['G', 'Em', 'C', 'D'];
    return AnalysisResult(
      key: DetectedKey(key: MusicalKey.parse('G'), confidence: .8),
      tempoBpm: 120,
      beats: [for (var i = 0; i < bars * 4; i++) i * .5],
      downbeats: [for (var i = 0; i < bars; i++) i * 2.0],
      chords: [for (var i = 0; i < bars; i++) TimedChord(start: i * 2.0, end: i * 2.0 + 2, chord: Chord.parse(names[i % 4]))],
      tempoAlternatives: const [60, 240],
      melody: Melody.empty,
      band: BandAnalysis.empty,
    );
  }

  /// A progress report of a background task (melody, a decode for the open song).
  void emitProgress(EngineProgressStage stage, double fraction) => _emit(ProgressEvent(stage: stage, fraction: fraction));

  void _emit(EngineEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  @override
  Stream<EngineEvent> get events => _events.stream;
  @override
  Stream<ProgressEvent> get progressEvents => events.where((e) => e is ProgressEvent).cast<ProgressEvent>();
  @override
  Stream<PositionEvent> get positionEvents => events.where((e) => e is PositionEvent).cast<PositionEvent>();
  @override
  Stream<TunerEvent> get tunerEvents => events.where((e) => e is TunerEvent).cast<TunerEvent>();
  @override
  Stream<RhythmTickEvent> get rhythmTickEvents => events.where((e) => e is RhythmTickEvent).cast<RhythmTickEvent>();

  @override
  Future<EngineHello> hello() async => EngineHello(version: 'test', formats: const ['wav', 'mp3'], youtube: true);

  Future<void> _stages(List<EngineProgressStage> stages) async {
    _cancelled = false;
    for (final stage in stages) {
      for (var i = 1; i <= loadSteps; i++) {
        await Future<void>.delayed(stepTime);
        if (_cancelled) throw EngineError('cancelled', 'cancelled');
        _emit(ProgressEvent(stage: stage, fraction: i / loadSteps));
      }
    }
  }

  @override
  Future<EngineLoadResult> loadFile(String path, {required String destDir, int? maxSeconds}) async {
    calls.add('load $path');
    lastLoadMaxSeconds = maxSeconds;
    await _stages([EngineProgressStage.decode]);
    if (failLoad != null) throw EngineError(failLoad!, '');
    position = 0;
    return EngineLoadResult(duration: duration, sampleRate: 44100, audioPath: path, genre: genre);
  }

  @override
  Future<EngineLoadResult> loadUrl(String url, {required String destDir, int? maxSeconds}) async {
    calls.add('load $url');
    await _stages([EngineProgressStage.download, EngineProgressStage.decode]);
    if (failLoad != null) throw EngineError(failLoad!, failLoad == 'youtube_unavailable' ? 'The video is age-restricted.' : '');
    final audio = File(p.join(destDir, 'audio.m4a'))..writeAsBytesSync(List.filled(64, 1));
    position = 0;
    return EngineLoadResult(title: title, duration: duration, sampleRate: 44100, audioPath: audio.path);
  }

  String? lastCapture;

  @override
  Future<AnalysisResult> analyse({String? capture}) async {
    lastCapture = capture;
    calls.add('analyse');
    await _stages([EngineProgressStage.analyse]);
    if (failAnalyse != null) throw EngineError(failAnalyse!, '');
    return analysis;
  }

  @override
  Future<Melody> melody({List<double>? beats, MusicalKey? key, String? capture}) async {
    lastCapture = capture;
    calls.add('melody');
    await _stages([EngineProgressStage.melody]);
    if (failMelody != null) throw EngineError(failMelody!, '');
    return melodyResult ?? analysis.melody ?? Melody.empty;
  }

  @override
  Future<BandAnalysis> band({
    List<double>? beats,
    List<TimedChord>? chords,
    List<MelodySection>? sections,
  }) async {
    calls.add('band');
    await _stages([EngineProgressStage.band]);
    return bandResult ?? analysis.band ?? BandAnalysis.empty;
  }

  @override
  Future<void> play() async {
    calls.add('play');
    playing = true;
    if (playDelay > Duration.zero) {
      _emit(PositionEvent(t: position, playing: true));
      await Future<void>.delayed(playDelay);
    }
    _clock?.cancel();
    _clock = Timer.periodic(tick, (_) {
      position += tick.inMicroseconds / 1e6 * factor;
      if (loopA != null && loopB != null && position >= loopB!) position = loopA!;
      if (position >= duration) {
        position = duration;
        playing = false;
        _clock?.cancel();
      }
      _emit(PositionEvent(t: position, playing: playing));
    });
    _emit(PositionEvent(t: position, playing: true));
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    await Future<void>.delayed(pauseDelay);
    if (dieOnPause) {
      // as the real client: the request fails at once, the exit event comes a moment later
      _clock?.cancel();
      playing = false;
      Future<void>.delayed(const Duration(milliseconds: 20), die);
      throw EngineError('process_exited', 'Engine closed stdout unexpectedly');
    }
    playing = false;
    _clock?.cancel();
    if (!quietPause) _emit(PositionEvent(t: position, playing: false));
  }

  @override
  Future<void> seek(double positionSeconds) async {
    calls.add('seek ${positionSeconds.toStringAsFixed(1)}');
    await Future<void>.delayed(seekDelay);
    position = positionSeconds.clamp(0, duration);
    _emit(PositionEvent(t: position, playing: playing));
  }

  @override
  Future<void> setSpeed(double f) async {
    calls.add('speed $f');
    await Future<void>.delayed(rpcDelay);
    factor = f;
  }

  @override
  Future<void> setLoop(double? a, double? b) async {
    calls.add('loop $a $b');
    await Future<void>.delayed(rpcDelay);
    loopA = a;
    loopB = b;
  }

  @override
  Future<void> cancel() async {
    calls.add('cancel');
    _cancelled = true;
  }

  @override
  Future<void> captureStart({required String destDir, int maxSeconds = maxCaptureSeconds, bool stopOnSilence = true}) async {
    calls.add('capture_start $maxSeconds $stopOnSilence');
    await Future<void>.delayed(captureStartDelay);
    captured = 0;
    _captureDir = destDir;
    capturing = true;
    var i = 0;
    _capture?.cancel();
    if (silentCapture) return;
    _capture = Timer.periodic(const Duration(milliseconds: 200), (_) {
      captured += .2;
      final level = levels[i++ % levels.length];
      _emit(CaptureEvent(seconds: captured, level: level, silent: level < .15));
      if (captured >= maxSeconds) endCapture('max_seconds');
    });
  }

  /// The engine stops a recording by itself (silence after the song).
  void endCapture([String reason = 'silence']) {
    _capture?.cancel();
    _emit(CaptureStoppedEvent(reason: reason, seconds: captured));
  }

  @override
  Future<EngineLoadResult> captureStop() async {
    calls.add('capture_stop');
    _capture?.cancel();
    capturing = false;
    final dir = _captureDir;
    if (dir == null) throw EngineError('not_capturing', 'no capture running');
    _captureDir = null;
    if (captured < 2) throw EngineError('nothing_captured', 'the desktop played no sound');
    final audio = File(p.join(dir, 'audio.wav'))..writeAsBytesSync(List.filled(64, 0));
    return EngineLoadResult(duration: captured, sampleRate: 48000, audioPath: audio.path);
  }

  @override
  Future<void> captureCancel() async {
    calls.add('capture_cancel');
    _capture?.cancel();
    capturing = false;
    _captureDir = null;
  }

  @override
  Future<void> setMix(List<String> muted) async {
    calls.add('set_mix ${muted.join(',')}');
    if (rpcDelay > Duration.zero) await Future<void>.delayed(rpcDelay);
    if (failSetMix) throw EngineError('internal', 'mix failed');
    mutedChannels = List.unmodifiable(muted);
  }

  @override
  Future<List<YouTubeVideo>> searchYouTube(String query, {int limit = 6, int? maxSeconds}) async {
    calls.add('youtube_search $query');
    if (searchGate != null) {
      final gate = searchGate!;
      searchGate = null;
      return gate.future;
    }
    if (rpcDelay > Duration.zero) await Future<void>.delayed(rpcDelay);
    if (failSearch) throw EngineError('network', 'offline');
    return searchResults.take(limit).toList();
  }

  double? tunerMinHz;
  double? tunerMaxHz;

  @override
  Future<void> tunerStart({double a4Hz = 440.0, double? minHz, double? maxHz}) async {
    calls.add('tuner_start $a4Hz');
    if (rpcDelay > Duration.zero) await Future<void>.delayed(rpcDelay);
    if (failTunerStart != null) throw EngineError(failTunerStart!, 'tuner unavailable');
    playing = false;
    tuning = true;
    tunerA4Hz = a4Hz;
    tunerMinHz = minHz;
    tunerMaxHz = maxHz;
    // the engine opened the microphone, but the answer came too late for the app
    if (tunerStartTimesOut) throw EngineError('timeout', 'tuner_start timed out');
  }

  @override
  Future<void> tunerStop() async {
    calls.add('tuner_stop');
    if (tunerStopDelay > Duration.zero) await Future<void>.delayed(tunerStopDelay);
    if (failTunerStop != null) throw EngineError(failTunerStop!, 'tuner_stop failed');
    tuning = false;
  }

  @override
  Future<bool> killProcess({Duration wait = const Duration(seconds: 2)}) async {
    calls.add('kill');
    kills++;
    if (killThrows != null) throw killThrows!;
    if (!killConfirms) return false;
    die(-9);
    return true;
  }

  @override
  Future<void> playTone({required double hz, String instrument = 'guitar', double duration = 2.2}) async {
    calls.add('play_tone $instrument ${hz.toStringAsFixed(1)}');
    playingToneHz = hz;
    playingToneInstrument = instrument;
  }

  @override
  Future<void> stopTone() async {
    calls.add('stop_tone');
    if (stopToneDelay > Duration.zero) await Future<void>.delayed(stopToneDelay);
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
    calls.add('rhythm_start ${bpm.round()} $beatsPerBar/$beatUnit');
    if (rpcDelay > Duration.zero) await Future<void>.delayed(rpcDelay);
    if (failRhythmStart != null) throw EngineError(failRhythmStart!, 'rhythm unavailable');
    playing = false;
    tuning = false;
    playingToneHz = null;
    rhythmPlaying = true;
    rhythmBpm = bpm;
    if (kit != null) lastRhythmKit = kit;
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
    calls.add('rhythm_update');
    rhythmUpdateBpms.add(bpm);
    if (rhythmUpdateDelay > Duration.zero) await Future<void>.delayed(rhythmUpdateDelay);
    if (bpm != null) rhythmBpm = bpm;
    if (kit != null) {
      lastRhythmKit = kit;
      lastRhythmUpdateKit = kit;
    }
    return rhythmPlaying;
  }

  @override
  Future<void> rhythmStop() async {
    calls.add('rhythm_stop');
    rhythmPlaying = false;
  }

  @override
  Future<void> rhythmPreviewHit({
    required String kind,
    double velocity = 0.85,
    List<double>? chordFreqs,
    String? kit,
  }) async {
    calls.add('rhythm_preview_hit $kind');
    lastRhythmPreviewChordFreqs = chordFreqs == null ? null : List<double>.of(chordFreqs);
    if (kit != null) {
      lastRhythmKit = kit;
      lastRhythmPreviewKit = kit;
    }
  }

  @override
  Future<void> quit() async => calls.add('quit');

  @override
  Future<void> dispose() async {
    _clock?.cancel();
    _capture?.cancel();
    disposed = true;
    if (!_events.isClosed) await _events.close();
  }
}

/// Answers from a list, for the window's AI tests (no helper is run).
class FakeAnswers {
  FakeAnswers(this.answers, {this.ready = true, this.delay = const Duration(milliseconds: 20), this.helpers});
  final List<String> answers;
  final bool ready;
  final Duration delay;
  final List<Map<String, dynamic>>? helpers;
  final prompts = <String>[];
  final usedHelpers = <String>[];
  var _i = 0;

  /// How often the helper list was checked (probed).
  var stateCalls = 0;

  /// Set: the helper check waits for it (Ask AI stays "not known yet" until it completes).
  Completer<void>? statesGate;

  ChordsAi ai(Map<String, String> env, {String? Function()? helperOverride}) => ChordsAi(
    environment: env,
    helperOverride: helperOverride,
    statesOverride: () async {
      stateCalls++;
      final gate = statesGate;
      if (gate != null) await gate.future;
      return helpers ??
        (ready
            ? [
                {'id': 'fake', 'name': 'Fake Helper', 'signed_in': true, 'installed': true, 'local': false},
              ]
            : []);
    },
    askOverride: (helper, prompt) async {
      usedHelpers.add(helper);
      prompts.add(prompt);
      await Future<void>.delayed(delay);
      if (_i >= answers.length) throw AskError('no more answers');
      return answers[_i++];
    },
  );
}
