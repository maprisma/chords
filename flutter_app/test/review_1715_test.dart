// 1.7.15 (Omarchy Chords marketplace review #16363 on 9937d34, ported from the plugin's 1.4.17): when
// the engine neither confirms `tuner_stop` nor is confirmed gone after the kill, the window never says
// the microphone is off. No exit is synthesized, the engine is kept, the tuner stays on with an error,
// and no new start goes out until a stop is confirmed, the engine closes the microphone itself, or the
// process really exits.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

const _stuck = 'Could not stop the microphone: the engine did not exit. Close Maprisma Chords to end it.';

Future<void> _settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  group('an unconfirmed tuner stop keeps the tuner on', () {
    late TestEngine engine;
    late ChordsModel m;
    late List<String> notices;
    late ChordsTest t;

    Future<void> stuck({bool throws = false, bool hidden = false}) async {
      engine = TestEngine()
        ..failTunerStop = 'timeout'
        ..killConfirms = false;
      if (throws) engine.killThrows = StateError('kill failed');
      t = testServices(engine: engine);
      m = ChordsModel(t.services);
      m.windowHidden = hidden;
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
      expect(m.tunerMicStuck, isTrue);
      // a notice on every page (agy r1)
      expect(notices.where((n) => n == _stuck), hasLength(1));
    }

    test('stuck while the window is hidden: a desktop notification says so', () async {
      await stuck(hidden: true);
      expectStuckOn();
      expect(t.notified.map((n) => n.$2), contains(_stuck));
    });

    test('a reference tone while stuck keeps the error and is not sent', () async {
      await stuck();
      engine.calls.clear();
      await m.playTunerString(0);
      expect(m.tunerError, _stuck);
      expect(engine.calls.where((c) => c.startsWith('play_tone')), isEmpty);
    });

    test('endEngine disposes the engine (the quit path while stuck)', () async {
      await stuck();
      await m.endEngine();
      expect(engine.disposed, isTrue);
    });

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

  group('app.dart wiring (read as source: the quit ends the test process otherwise)', () {
    final src = File('lib/app.dart').readAsStringSync();
    test('every close or hide quits for real while the microphone may be open', () {
      expect(src, contains('onExit: Platform.isWindows ? () => unawaited(_quitAndStopEngine())'));
      expect(src, contains('canUpdate: Platform.isWindows ? () => mounted && !model.busy'));
      final quit = src.indexOf('Future<void> _quitAndStopEngine()');
      expect(quit, greaterThan(0));
      final body = src.substring(quit, src.indexOf('\n  }\n', quit));
      expect(body, contains('await model.endEngine()'));
      expect(body, contains('exit(0)'));
      // the close button (also while an import runs) and every hide (Esc, Ctrl+W, the bar's --toggle)
      final close = src.indexOf('onCloseRequest: () async {');
      expect(src.indexOf('if (model.tunerMicStuck) return _quitAndStopEngine();', close), greaterThan(close));
      final hidden = src.indexOf('void didChangeAppLifecycleState');
      final stuck = src.indexOf('model.tunerMicStuck', hidden);
      expect(stuck, greaterThan(hidden));
      expect(stuck, lessThan(src.indexOf('model.stopTunerSession()', hidden)));
    });
  });
}
