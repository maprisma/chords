import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/beat_lane.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/timeline_view.dart';

import 'helpers.dart';

Future<void> _openPractice(WidgetTester tester, ChordsTest w, String id) async {
  await w.state(tester).model.open(id);
  w.state(tester).home.currentState!.open(Section.practice);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Beat lane starts open as second lane by default and toggles cleanly', (tester) async {
    late String id;
    // Beat grid with pickup beat: downbeats start at beat index 1 (0.5, 2.5, 4.5, ...).
    final shiftedAnalysis = TestEngine.demoAnalysis().copyWith(
      beats: [for (var i = 0; i < 64; i++) i * 0.5],
      downbeats: [for (var i = 0; i < 15; i++) 0.5 + i * 2.0],
    );
    final w = await openWindow(
      tester,
      size: const Size(1280, 800),
      before: (w) => id = addAudioSong(w, title: 'Beat Song', analysis: shiftedAnalysis),
    );
    await _openPractice(tester, w, id);

    // Open by default (timeline_beat: true) and positioned second right beneath Chords.
    expect(w.state(tester).model.showBeatLane, isTrue);
    expect(w.services.settings.read()['timeline_beat'], isTrue);
    expect(find.byKey(const ValueKey('card-beat')), findsOneWidget);
    expect(find.byKey(const ValueKey('timeline-beat')), findsOneWidget);
    final chordsRect = tester.getRect(find.byKey(const ValueKey('card-chords')));
    final beatRect = tester.getRect(find.byKey(const ValueKey('card-beat')));
    expect(beatRect.top, greaterThanOrEqualTo(chordsRect.bottom - 1));
    expect(find.byKey(const ValueKey('beat-lane-bpm')), findsOneWidget);
    expect(find.text('120 BPM'), findsOneWidget);
    expect(find.byKey(const ValueKey('beat-lane-meter')), findsOneWidget);
    expect(find.byKey(const ValueKey('beat-lane-meter-sig')), findsOneWidget);

    // Painter tracks downbeat phase and updates current beat/bar on seek.
    final painter = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-beat'))).painter! as BeatLanePainter;
    final p = w.state(tester).model.practice!;
    expect(p.beatPhase, 1);
    await p.seek(0.5);
    await tester.pump();
    expect(painter.currentBeat, 1);
    expect(painter.currentBeatInBar, 1);
    expect(painter.currentBar, 1);

    await p.seek(1.5);
    await tester.pump();
    expect(painter.currentBeat, 3);
    expect(painter.currentBeatInBar, 3);

    // Override meter to 5/4 (e.g. Take Five) via Beat lane header pill.
    await tester.tap(find.byKey(const ValueKey('beat-lane-meter-sig')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('5/4').last);
    await tester.pumpAndSettle();
    expect(w.state(tester).model.effectiveTimeSignature.label, '5/4');
    expect(p.beatsPerBar, 5);
    expect(find.descendant(of: find.byKey(const ValueKey('beat-lane-meter')), matching: find.text('5')), findsOneWidget);

    // Toggle closed via card header, then open again via dock pill.
    final headerToggle = find.byKey(const ValueKey('toggle-lane-beat'));
    await tester.ensureVisible(headerToggle);
    await tester.tap(headerToggle);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('timeline-beat')), findsNothing);
    expect(w.services.settings.read()['timeline_beat'], isFalse);

    final dockPill = find.byKey(const ValueKey('dock-lane-beat'));
    await tester.ensureVisible(dockPill);
    await tester.tap(dockPill);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('timeline-beat')), findsOneWidget);
    expect(w.services.settings.read()['timeline_beat'], isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Beat timeline setting persists to settings.json and syncs with Settings page', (tester) async {
    late String id;
    final w = await openWindow(
      tester,
      size: const Size(1280, 800),
      before: (w) => id = addAudioSong(w, title: 'Settings Sync Song'),
    );
    await _openPractice(tester, w, id);
    expect(w.services.settings.read()['timeline_beat'], isTrue);

    // Open Settings and verify the toggle reflects `true`.
    w.state(tester).home.currentState!.open(Section.settings);
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('settings-timeline-beat'));
    await tester.scrollUntilVisible(toggle, 200, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    expect(toggle, findsOneWidget);
    final sw = tester.widget<Switch>(find.descendant(of: toggle, matching: find.byType(Switch)));
    expect(sw.value, isTrue);

    // Turn off in Settings -> persists false and collapses the Beat lane in Practice.
    await tester.tap(find.descendant(of: toggle, matching: find.byType(Switch)));
    await tester.pumpAndSettle();
    expect(w.services.settings.read()['timeline_beat'], isFalse);
    expect(w.state(tester).model.showBeatLane, isFalse);

    w.state(tester).home.currentState!.open(Section.practice);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('timeline-beat')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Beat info button opens explanation dialog and renders cleanly at wide and narrow sizes', (tester) async {
    for (final size in const [Size(1280, 800), Size(720, 600)]) {
      late String id;
      final w = await openWindow(
        tester,
        size: size,
        settings: {'timeline_beat': true},
        before: (w) => id = addAudioSong(w, title: 'Layout Song'),
      );
      await _openPractice(tester, w, id);

      expect(find.byKey(const ValueKey('timeline-beat')), findsOneWidget);
      final infoBtn = find.byKey(const ValueKey('beat-lane-info'));
      await tester.ensureVisible(infoBtn);
      await tester.tap(infoBtn);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('beat-info-dialog')), findsOneWidget);
      expect(find.text('What is a beat?'), findsOneWidget);
      expect(
        find.text('A beat is the steady pulse you tap your foot to. Beat 1 marks the start of each bar; & sits halfway between beats.'),
        findsOneWidget,
      );
      expect(find.text('1 Bar start'), findsOneWidget);
      expect(find.text('2 3 4 Beat'), findsOneWidget);
      expect(find.text('& Off-beat'), findsOneWidget);

      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('beat-info-dialog')), findsNothing);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('Beat lane works in reduced-motion mode and when no beats are detected', (tester) async {
    late String id;
    final w = await openWindow(
      tester,
      size: const Size(1280, 800),
      settings: {'timeline_beat': true},
      before: (w) => id = addAudioSong(w, title: 'Reduced Motion Song'),
    );
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();
    await _openPractice(tester, w, id);

    final state = tester.state<TimelineViewState>(find.byKey(const ValueKey('timeline-view')));
    expect(state.clock.reduced, isTrue);
    expect(find.byKey(const ValueKey('timeline-beat')), findsOneWidget);

    var repaints = 0;
    void count() => repaints++;
    state.clock.addListener(count);
    addTearDown(() => state.clock.removeListener(count));

    final p = w.state(tester).model.practice!;
    await p.seek(1.5);
    await tester.pump();
    expect(state.clock.t, 1.5);
    expect(repaints, greaterThan(0));
    expect(tester.takeException(), isNull);

    // Also render BeatLanePainter standalone under MediaQuery(disableAnimations: true) with empty beats.
    final emptyAnalysis = TestEngine.demoAnalysis().copyWith(beats: const [], downbeats: const []);
    final emptyId = addAudioSong(w, title: 'No Beats Song', analysis: emptyAnalysis);
    await _openPractice(tester, w, emptyId);
    expect(find.byKey(const ValueKey('timeline-beat')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Verify explicit MediaQuery(disableAnimations: true) wrapper around BeatLaneHeaderTrailing + BeatLanePainter.
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: Column(
              children: [
                BeatLaneHeaderTrailing(clock: state.clock, bpm: 120),
                SizedBox(
                  width: 600,
                  height: 100,
                  child: CustomPaint(
                    painter: BeatLanePainter(
                      clock: state.clock,
                      seconds: 8,
                      scheme: ColorScheme.fromSeed(seedColor: Colors.orange, brightness: Brightness.dark),
                      scaler: TextScaler.noScaling,
                      labelStyle: const TextStyle(fontSize: 11),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
