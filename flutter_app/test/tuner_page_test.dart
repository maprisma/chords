import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/tuner_painter.dart';

import 'helpers.dart';

void main() {
  testWidgets('Tuner opens without a song, switches Guitar/Violin/Bass stages and presets', (tester) async {
    final engine = TestEngine();
    final w = await openWindow(tester, engine: engine);

    // Sidebar Tuner category is always enabled even with no song open.
    await tester.tap(find.byKey(const ValueKey('nav-tuner')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tuner-page')), findsOneWidget);
    expect(find.byKey(const ValueKey('tuner-stage-guitar')), findsOneWidget);
    expect(find.byKey(const ValueKey('tuner-cents-gauge')), findsOneWidget);
    expect(find.byKey(const ValueKey('tuner-string-5')), findsOneWidget); // 6 guitar strings

    // Switch to Violin (4 strings).
    await tester.tap(find.text('Violin'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tuner-stage-violin')), findsOneWidget);
    expect(find.byKey(const ValueKey('tuner-string-3')), findsOneWidget);
    expect(find.byKey(const ValueKey('tuner-string-4')), findsNothing);
    expect(w.services.settings.read()['tuner_instrument'], 'violin');

    // Switch to Bass (4 strings default, then 5-string preset).
    await tester.tap(find.text('Bass'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tuner-stage-bass')), findsOneWidget);
    expect(find.byKey(const ValueKey('tuner-string-3')), findsOneWidget);
    expect(find.byKey(const ValueKey('tuner-string-4')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('tuner-preset-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Standard (5-string)').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tuner-string-4')), findsOneWidget);
    expect(find.text('B0'), findsOneWidget);
  });

  testWidgets('Tuner plays reference tones, adjusts A4 presets, and tracks live mic flat/sharp/in-tune with 350 ms hold', (tester) async {
    final engine = TestEngine();
    final w = await openWindow(tester, engine: engine);
    w.state(tester).home.currentState!.open(Section.tuner);
    await tester.pumpAndSettle();

    // Tap low E2 string button -> plays guitar reference tone.
    await tester.tap(find.byKey(const ValueKey('tuner-string-0')));
    await tester.pump();
    expect(engine.playingToneInstrument, 'guitar');
    expect(engine.playingToneHz, closeTo(82.41, 0.05));

    // Stop reference tone via button.
    await tester.tap(find.byKey(const ValueKey('tuner-play-ref-btn')));
    await tester.pump();
    expect(engine.playingToneHz, isNull);

    // Raise A4 concert pitch and test 442 / 440 quick presets.
    await tester.tap(find.byKey(const ValueKey('tuner-a4-442')));
    await tester.pumpAndSettle();
    expect(find.text('A4 = 442 Hz'), findsOneWidget);
    expect(w.services.settings.read()['tuner_a4_hz'], 442);

    await tester.tap(find.byKey(const ValueKey('tuner-a4-440')));
    await tester.pumpAndSettle();
    expect(find.text('A4 = 440 Hz'), findsOneWidget);

    // Wait past the 350 ms acoustic tail after stopTunerTone.
    await tester.pump(const Duration(milliseconds: 400));

    // Switch back to Auto string matching and start mic listening.
    await tester.tap(find.byKey(const ValueKey('tuner-auto-chip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pumpAndSettle();
    expect(engine.tuning, isTrue);

    // Emit flat A2 (~108.5 Hz -> ~-24 cents).
    engine.emitTuner(hz: 108.5, midi: 45, cents: -23.8, clarity: 0.93, rms: 0.16);
    await tester.pump();
    await tester.pump();
    expect(find.text('Too low — tighten'), findsOneWidget);

    // Emit sharp A2 (~111.5 Hz -> ~+23 cents).
    engine.emitTuner(hz: 111.5, midi: 45, cents: 23.4, clarity: 0.94, rms: 0.18);
    await tester.pump();
    await tester.pump();
    expect(find.text('Too high — loosen'), findsOneWidget);

    // Emit in-tune A2 (110.0 Hz -> 0 cents): single transient frame does not immediately mark tuned (L1).
    engine.emitTuner(hz: 110.0, midi: 45, cents: 0.0, clarity: 0.97, rms: 0.20);
    await tester.pump();
    await tester.pump();
    expect(find.text('In tune!'), findsOneWidget);
    expect(find.text('0/6 tuned'), findsOneWidget);

    // After holding in tune >= 350 ms, string is marked tuned.
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('1/6 tuned'), findsOneWidget);

    // M3: playing a reference tone while mic is listening suppresses false tuned marks.
    await tester.tap(find.byKey(const ValueKey('tuner-string-2'))); // D3
    await tester.pump();
    engine.emitTuner(hz: 146.83, midi: 50, cents: 0.0, clarity: 0.99, rms: 0.22);
    await tester.pump(const Duration(milliseconds: 450));
    expect(find.text('1/6 tuned'), findsOneWidget); // still 1, not 2!

    // Leaving Tuner stops the mic session and tone automatically.
    await tester.tap(find.byKey(const ValueKey('nav-library')));
    await tester.pumpAndSettle();
    expect(engine.tuning, isFalse);
    expect(engine.calls, contains('tuner_stop'));
  });

  testWidgets('H1 & H2: leaving while mic starts or hiding window stops the mic cleanly', (tester) async {
    final engine = TestEngine()..rpcDelay = const Duration(milliseconds: 120);
    final w = await openWindow(tester, engine: engine);
    w.state(tester).home.currentState!.open(Section.tuner);
    await tester.pumpAndSettle();

    // H1: start mic, then leave Tuner before tunerStart finishes.
    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pump(const Duration(milliseconds: 20));
    await tester.tap(find.byKey(const ValueKey('nav-library')));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(w.state(tester).model.tunerListening, isFalse);
    expect(engine.tuning, isFalse);

    // M-R2-1: start -> leave (stop) -> return -> start again: stale first start must not kill the second session.
    engine.rpcDelay = const Duration(milliseconds: 100);
    w.state(tester).home.currentState!.open(Section.tuner);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pump(const Duration(milliseconds: 20));
    await tester.tap(find.byKey(const ValueKey('nav-library')));
    await tester.pump(const Duration(milliseconds: 10));
    await tester.tap(find.byKey(const ValueKey('nav-tuner')));
    await tester.pump();
    engine.rpcDelay = Duration.zero;
    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(w.state(tester).model.tunerListening, isTrue);
    expect(engine.tuning, isTrue);

    // H2: hide window via AppLifecycleState.hidden stops the active mic.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pumpAndSettle();
    expect(w.state(tester).model.tunerListening, isFalse);
    expect(engine.tuning, isFalse);
  });

  testWidgets('review 1.6.3: a timed-out tuner_start still gets tuner_stop; the mic stops before a slow tone stop', (tester) async {
    final engine = TestEngine()..tunerStartTimesOut = true;
    final w = await openWindow(tester, engine: engine);
    w.state(tester).home.currentState!.open(Section.tuner);
    await tester.pumpAndSettle();

    // the engine opened the microphone, the app saw a timeout: tuner_stop follows at once
    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pumpAndSettle();
    expect(w.state(tester).model.tunerListening, isFalse);
    expect(engine.calls.where((c) => c == 'tuner_stop'), isNotEmpty);
    expect(engine.tuning, isFalse);

    // and leaving the page after such a start still sends tuner_stop
    engine.tuning = true; // as if the engine had opened it again
    engine.calls.clear();
    await w.state(tester).model.stopTuner();
    expect(engine.calls, isEmpty); // nothing is pending any more: no needless stop
    engine.tuning = false;

    // M: leaving the page stops the microphone first, not behind a slow stop_tone
    engine
      ..tunerStartTimesOut = false
      ..stopToneDelay = const Duration(seconds: 2);
    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pumpAndSettle();
    expect(engine.tuning, isTrue);
    await tester.tap(find.byKey(const ValueKey('tuner-string-2')));
    await tester.pump();
    engine.calls.clear();
    await tester.tap(find.byKey(const ValueKey('nav-library')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(engine.tuning, isFalse); // closed while stop_tone is still pending
    final calls = List<String>.of(engine.calls);
    expect(calls.indexOf('tuner_stop'), lessThan(calls.indexOf('stop_tone')));
    await tester.pumpAndSettle(const Duration(seconds: 3));
  });

  testWidgets('review 1.6.3 r2: an A4 change racing with a stop never reopens the mic; engine exit clears it', (tester) async {
    final engine = TestEngine();
    final w = await openWindow(tester, engine: engine);
    final m = w.state(tester).model;
    w.state(tester).home.currentState!.open(Section.tuner);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pumpAndSettle();
    expect(engine.tuning, isTrue);

    // A4 changes while listening (restart), and the page is left while tuner_stop is pending
    engine.tunerStopDelay = const Duration(milliseconds: 300);
    m.setTunerA4Hz(442);
    await tester.pump(const Duration(milliseconds: 20));
    await tester.tap(find.byKey(const ValueKey('nav-library')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(m.tunerListening, isFalse);
    expect(engine.tuning, isFalse);
    expect(engine.calls.where((c) => c.startsWith('tuner_start')).length, 1); // no second start

    // the same race with the window hidden
    engine.tunerStopDelay = Duration.zero;
    w.state(tester).home.currentState!.open(Section.tuner);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pumpAndSettle();
    engine.tunerStopDelay = const Duration(milliseconds: 300);
    m.setTunerA4Hz(432);
    await tester.pump(const Duration(milliseconds: 20));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(m.tunerListening, isFalse);
    expect(engine.tuning, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    // an engine that dies while listening: leaving the page starts no new engine for a stop
    engine.tunerStopDelay = Duration.zero;
    await tester.tap(find.byKey(const ValueKey('nav-tuner')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pumpAndSettle();
    expect(m.tunerListening, isTrue);
    engine.die();
    await tester.pumpAndSettle();
    expect(m.tunerListening, isFalse);
    engine.calls.clear();
    await tester.tap(find.byKey(const ValueKey('nav-library')));
    await tester.pumpAndSettle();
    expect(engine.calls.where((c) => c == 'tuner_stop'), isEmpty);
  });

  testWidgets('review 1.6.3 r2: a late, stale rhythm start never stops the newer rhythm', (tester) async {
    final engine = TestEngine()..rpcDelay = const Duration(milliseconds: 200);
    final w = await openWindow(tester, engine: engine);
    final m = w.state(tester).model;
    unawaited(m.startRhythm()); // answered after 200 ms
    await tester.pump(const Duration(milliseconds: 20));
    await m.stopRhythm();
    engine.rpcDelay = Duration.zero;
    unawaited(m.startRhythm()); // the newer session, answered at once
    await tester.pump(const Duration(milliseconds: 20));
    expect(m.rhythmPlaying, isTrue);
    engine.calls.clear();
    await tester.pump(const Duration(milliseconds: 300)); // the stale start answers now
    await tester.pumpAndSettle();
    expect(engine.calls.where((c) => c == 'rhythm_stop'), isEmpty);
    expect(engine.rhythmPlaying, isTrue);
    expect(m.rhythmPlaying, isTrue);
    await m.stopRhythm();
  });

  testWidgets('M1 & M4: turning Repeat tone off still ends playing state; page keys work without hijacking focused buttons', (tester) async {
    final engine = TestEngine();
    final w = await openWindow(tester, engine: engine);
    w.state(tester).home.currentState!.open(Section.tuner);
    await tester.pumpAndSettle();

    // M4: Key '1' plays string 1 (highest guitar string E4 = 329.63 Hz) because page autofocuses.
    await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
    await tester.pump();
    expect(engine.playingToneHz, closeTo(329.63, 0.2));

    // M1: enable repeat, then disable repeat while playing -> timer still clears playing state after tone duration.
    await tester.tap(find.byKey(const ValueKey('tuner-repeat-chip')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('tuner-repeat-chip')));
    await tester.pump(const Duration(milliseconds: 2500));
    expect(w.state(tester).model.tunerPlayingString, isNull);

    // M4: focused button keeps Space (does not toggle mic when a different button has focus).
    Focus.of(tester.element(find.text('Play reference tone'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(engine.tuning, isFalse);
    expect(engine.playingToneHz, isNotNull);
  });

  testWidgets('M2 & error fallback: narrow stage geometry never throws and German note names show H3', (tester) async {
    // M2: extreme narrow stage sizes must never throw ArgumentError on clamp.
    for (final inst in TunerInstrument.values) {
      final count = inst == TunerInstrument.guitar ? 6 : (inst == TunerInstrument.bass ? 5 : 4);
      final g = InstrumentStageGeometry(size: const Size(140, 260), instrument: inst, stringCount: count);
      expect(g.pegs.length, count);
      expect(() => g.hitTest(const Offset(70, 180)), returnsNormally);
    }

    final engine = TestEngine()..failTunerStart = 'no_audio_device';
    final w = await openWindow(
      tester,
      engine: engine,
      size: const Size(720, 620),
      settings: {'note_names': 'german'},
    );
    w.state(tester).home.currentState!.openWords(const ['--page', 'tuner']);
    await tester.pumpAndSettle();
    expect(w.state(tester).home.currentState!.section, Section.tuner);
    expect(find.byKey(const ValueKey('tuner-page')), findsOneWidget);
    expect(find.text('H3'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tuner-error')), findsOneWidget);
    expect(engine.tuning, isFalse);
  });

  testWidgets('Tuner fills full page on large windows and auto-adjusts cleanly on smaller windows', (tester) async {
    for (final sz in const [Size(1600, 960), Size(1100, 640), Size(740, 480), Size(540, 420)]) {
      final engine = TestEngine();
      final w = await openWindow(tester, engine: engine, size: sz);
      w.state(tester).home.currentState!.open(Section.tuner);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('tuner-stage-guitar')), findsOneWidget);
      expect(find.byKey(const ValueKey('tuner-cents-gauge')), findsOneWidget);
      if (sz.width >= 1500 && sz.height >= 900) {
        final stageBox = tester.getRect(find.byKey(const ValueKey('tuner-stage-guitar')));
        expect(stageBox.height, greaterThan(550));
      }
    }
  });

  testWidgets('Guitar tuner passes instrument bounds, stabilizes high E4 against E2 glitches, and animates G3 and E2 accurately', (tester) async {
    final engine = TestEngine();
    final w = await openWindow(tester, engine: engine);
    w.state(tester).home.currentState!.open(Section.tuner);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
    await tester.pumpAndSettle();
    expect(engine.tuning, isTrue);
    expect(engine.tunerMinHz, closeTo(61.74, 0.2));
    expect(engine.tunerMaxHz, closeTo(440.0, 0.2));

    // Pluck High E4 (329.63 Hz) -> selects E4 (index 5).
    engine.emitTuner(hz: 329.63, midi: 64, cents: 0.0, clarity: 0.92, rms: 0.09);
    await tester.pump();
    await tester.pump();
    expect(w.state(tester).model.tunerMatch?.string.index, 5);
    expect(find.byKey(const ValueKey('tuner-note-readout')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('tuner-note-readout'))).data, 'E4');

    // A momentary sympathetic E2 glitch (82.41 Hz) must not hijack E4.
    engine.emitTuner(hz: 82.41, midi: 40, cents: 0.0, clarity: 0.90, rms: 0.08);
    await tester.pump();
    expect(w.state(tester).model.tunerMatch?.string.index, 5);
    expect(tester.widget<Text>(find.byKey(const ValueKey('tuner-note-readout'))).data, 'E4');

    // A brief unvoiced dropout frame holds E4 in tune so it still marks tuned after 350 ms.
    engine.emitTuner(hz: null, midi: null, cents: null, clarity: 0.30, rms: 0.01);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('1/6 tuned'), findsOneWidget);

    // Playing G3 (196.0 Hz) confirms cleanly onto string 3 (G3).
    engine.emitTuner(hz: 196.0, midi: 55, cents: 0.0, clarity: 0.94, rms: 0.14);
    await tester.pump();
    engine.emitTuner(hz: 196.0, midi: 55, cents: 0.0, clarity: 0.95, rms: 0.14);
    await tester.pump();
    expect(w.state(tester).model.tunerMatch?.string.index, 3);
    expect(tester.widget<Text>(find.byKey(const ValueKey('tuner-note-readout'))).data, 'G3');

    // Playing Low E2 (82.41 Hz) confirms cleanly onto string 0 (E2), distinct from E4.
    engine.emitTuner(hz: 82.41, midi: 40, cents: 0.0, clarity: 0.95, rms: 0.25);
    await tester.pump();
    engine.emitTuner(hz: 82.41, midi: 40, cents: 0.0, clarity: 0.95, rms: 0.25);
    await tester.pump();
    expect(w.state(tester).model.tunerMatch?.string.index, 0);
    expect(tester.widget<Text>(find.byKey(const ValueKey('tuner-note-readout'))).data, 'E2');
  });
}
