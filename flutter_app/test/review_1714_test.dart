// 1.7.14 (Omarchy Chords marketplace review #16363, ported from the plugin's 1.4.16):
// - a tuner stop keeps the tuner on and busy until the engine confirmed it; a stop that fails or is
//   not answered ends the engine process (the microphone closes with it) before the state clears;
// - live rhythm updates are coalesced: one request in flight, one pending set, latest values.
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

Future<void> _settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  group('tuner stop waits for the engine', () {
    test('the tuner stays on and busy until tuner_stop is answered; readings meanwhile are ignored', () async {
      final engine = TestEngine();
      final m = ChordsModel(testServices(engine: engine).services);
      addTearDown(m.dispose);
      await m.startTuner();
      expect(m.tunerListening, isTrue);
      engine.tunerStopDelay = const Duration(milliseconds: 250);

      final stop = m.stopTuner();
      expect(m.tunerListening, isTrue, reason: 'not "off" before the engine confirmed');
      expect(m.tunerBusy, isTrue);
      expect(m.tunerStopping, isTrue);
      engine.emitTuner(hz: 440, midi: 69, cents: 0);
      await _settle();
      expect(m.tunerEvent, isNull, reason: 'a reading while stopping is ignored');
      // a start while stopping is refused, a second stop joins the first
      await m.startTuner();
      final again = m.stopTuner();
      await Future.wait([stop, again]);
      expect(engine.calls.where((c) => c.startsWith('tuner_start')), hasLength(1));
      expect(engine.calls.where((c) => c == 'tuner_stop'), hasLength(1));
      expect(m.tunerListening, isFalse);
      expect(m.tunerBusy, isFalse);
      expect(m.tunerStopping, isFalse);
      expect(engine.tuning, isFalse);
      expect(engine.kills, 0);
    });

    test('a stop the engine does not confirm ends the engine process before the state clears', () async {
      final engine = TestEngine()..failTunerStop = 'timeout';
      final m = ChordsModel(testServices(engine: engine).services);
      addTearDown(m.dispose);
      final notices = <String>[];
      final sub = m.notices.listen((n) => notices.add(n.text));
      addTearDown(sub.cancel);
      await m.startTuner();
      expect(engine.tuning, isTrue);

      // the moment the window first shows the tuner as off, the engine is already ended
      int? killsWhenOff;
      void watch() {
        if (!m.tunerListening && killsWhenOff == null) killsWhenOff = engine.kills;
      }

      m.addListener(watch);
      await m.stopTuner();
      m.removeListener(watch);
      expect(killsWhenOff, 1);
      expect(engine.kills, 1, reason: 'the engine process was ended');
      expect(engine.tuning, isFalse, reason: 'the microphone went with it');
      expect(engine.calls.indexOf('tuner_stop'), lessThan(engine.calls.indexOf('kill')));
      expect(m.tunerListening, isFalse);
      expect(m.tunerBusy, isFalse);
      expect(m.tunerStopping, isFalse);
      await _settle();
      expect(notices, contains('The audio engine stopped.'));
    });

    test('the stop after a failed start is confirmed the same way while the start stays busy', () async {
      final engine = TestEngine()
        ..tunerStartTimesOut = true
        ..failTunerStop = 'timeout'
        ..tunerStopDelay = const Duration(milliseconds: 200);
      final m = ChordsModel(testServices(engine: engine).services);
      addTearDown(m.dispose);
      final start = m.startTuner();
      await _settle(80);
      expect(engine.calls, contains('tuner_stop'));
      expect(m.tunerBusy, isTrue, reason: 'busy until the engine confirmed or was ended');
      expect(engine.kills, 0);
      await start;
      expect(engine.kills, 1);
      expect(engine.tuning, isFalse);
      expect(m.tunerBusy, isFalse);
      expect(m.tunerListening, isFalse);
    });
  });

  test('live rhythm updates: one request in flight, one pending set, the latest values', () async {
    final engine = TestEngine();
    final m = ChordsModel(testServices(engine: engine).services);
    addTearDown(m.dispose);
    await m.startRhythm();
    expect(m.rhythmPlaying, isTrue);
    engine.rhythmUpdateDelay = const Duration(milliseconds: 120);
    for (var i = 0; i < 20; i++) {
      m.setRhythmBpm(100.0 + i);
    }
    m.toggleRhythmMute(m.rhythmMutes.keys.first);
    await _settle(500);
    expect(engine.calls.where((c) => c == 'rhythm_update'), hasLength(2));
    expect(engine.rhythmUpdateBpms, [100.0, 119.0]);
    expect(engine.rhythmBpm, 119.0);
  });
}
