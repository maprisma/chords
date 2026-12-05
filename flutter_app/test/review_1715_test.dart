// 1.7.15 (Omarchy Chords marketplace review #16363 on 9937d34, ported from the plugin's 1.4.17): when
// the engine neither confirms `tuner_stop` nor is confirmed gone after the kill, the window never says
// the microphone is off. No exit is synthesized, the engine is kept, the tuner stays on with an error,
// and no new start goes out until a stop is confirmed, the engine closes the microphone itself, or the
// process really exits.
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

const _stuck = 'Could not stop the microphone: the engine did not exit. Close Maprisma Chords to release it.';

Future<void> _settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  group('an unconfirmed tuner stop keeps the tuner on', () {
    late TestEngine engine;
    late ChordsModel m;
    late List<String> notices;

    Future<void> stuck({bool throws = false}) async {
      engine = TestEngine()
        ..failTunerStop = 'timeout'
        ..killConfirms = false;
      if (throws) engine.killThrows = StateError('kill failed');
      m = ChordsModel(testServices(engine: engine).services);
      addTearDown(m.dispose);
      notices = <String>[];
      final sub = m.notices.listen((n) => notices.add(n.text));
      addTearDown(sub.cancel);
      await m.startTuner();
      expect(m.tunerListening, isTrue);
      var everOff = false;
      void watch() => everOff = everOff || !m.tunerListening;
      m.addListener(watch);
      await m.stopTuner();
      m.removeListener(watch);
      await _settle();
      expect(everOff, isFalse, reason: 'never shown as off while the microphone may be open');
    }

    void expectStuckOn() {
      expect(engine.kills, greaterThanOrEqualTo(1));
      expect(m.tunerListening, isTrue, reason: 'the microphone indicator stays on');
      expect(m.tunerStopping, isFalse);
      expect(m.tunerBusy, isFalse, reason: 'Stop can be pressed again');
      expect(m.tunerError, _stuck);
      expect(engine.disposed, isFalse, reason: 'the engine is kept, no exit is synthesized');
      expect(notices, isNot(contains('The audio engine stopped.')));
    }

    test('kill answers false: on, with the error, and a new start is blocked', () async {
      await stuck();
      expectStuckOn();
      await m.startTuner();
      expect(engine.calls.where((c) => c.startsWith('tuner_start')), hasLength(1));
      expect(m.tunerListening, isTrue);
    });

    test('kill throws: the same', () async {
      await stuck(throws: true);
      expectStuckOn();
    });

    test('a tuner setting change while stuck sends nothing', () async {
      await stuck();
      engine.calls.clear();
      m.setTunerA4Hz(442);
      await _settle(100);
      expect(engine.calls.where((c) => c.startsWith('tuner_')), isEmpty);
      expectStuckOn();
    });

    test('a real engine exit clears it and a start is allowed again', () async {
      await stuck();
      engine.die(-9);
      await _settle();
      expect(m.tunerListening, isFalse);
      expect(m.tunerError, isNull);
      engine.failTunerStop = null;
      await m.startTuner();
      expect(engine.calls.where((c) => c.startsWith('tuner_start')), hasLength(2));
      expect(m.tunerListening, isTrue);
    });

    test('a second stop the engine confirms clears it', () async {
      await stuck();
      engine.failTunerStop = null;
      await m.stopTuner();
      expect(m.tunerListening, isFalse);
      expect(m.tunerBusy, isFalse);
      expect(m.tunerError, isNull);
      await m.startTuner();
      expect(engine.calls.where((c) => c.startsWith('tuner_start')), hasLength(2));
    });

    test('the engine closing the microphone itself clears it', () async {
      await stuck();
      engine.emitTunerStopped();
      await _settle();
      expect(m.tunerListening, isFalse);
      engine.failTunerStop = null;
      await m.startTuner();
      expect(engine.calls.where((c) => c.startsWith('tuner_start')), hasLength(2));
    });
  });

  test('a failed start whose stop is unconfirmed shows the tuner on', () async {
    final engine = TestEngine()
      ..tunerStartTimesOut = true
      ..failTunerStop = 'timeout'
      ..killConfirms = false;
    final m = ChordsModel(testServices(engine: engine).services);
    addTearDown(m.dispose);
    await m.startTuner();
    await _settle();
    expect(engine.kills, 1);
    expect(m.tunerListening, isTrue);
    expect(m.tunerBusy, isFalse);
    expect(m.tunerError, _stuck);
    expect(engine.disposed, isFalse);
  });
}
