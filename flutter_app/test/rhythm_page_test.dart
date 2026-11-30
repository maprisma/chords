import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_chords/rhythm_page.dart';
import 'package:maprisma_chords/rhythm_painter.dart';
import 'package:maprisma_chords/theme.dart';

import 'helpers.dart';

Future<({ChordsTest env, ChordsModel model})> _pumpRhythmPage(
  WidgetTester tester, {
  Size size = const Size(1280, 860),
  TestEngine? engine,
  VoidCallback? onBack,
  VoidCallback? onAskAiRhythm,
  DateTime Function()? now,
  Map<String, dynamic> look = darkLook,
  Future<void> Function(ChordsTest env, ChordsModel model)? beforePump,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final env = testServices(engine: engine);
  final model = ChordsModel(env.services);
  addTearDown(model.dispose);
  await beforePump?.call(env, model);

  final theme = appTheme(
    look['is_dark'] == false ? Brightness.light : Brightness.dark,
    (look['colors'] as Map?) ?? const {},
    ((look['rounding'] as num?) ?? 10).toDouble(),
  );

  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      theme: theme,
      home: Scaffold(
        body: RhythmPage(
          model: model,
          onBack: onBack ?? () {},
          onAskAiRhythm: onAskAiRhythm ?? () {},
          now: now,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (env: env, model: model);
}

void main() {
  testWidgets('RhythmPage renders with zero overflow across 4 window sizes', (tester) async {
    for (final sz in const [Size(1600, 960), Size(1100, 640), Size(740, 480), Size(540, 420)]) {
      final res = await _pumpRhythmPage(
        tester,
        size: sz,
        look: sz.width < 600 ? lightLook : darkLook,
      );
      expect(tester.takeException(), isNull, reason: 'No overflow at $sz');
      expect(find.byKey(const ValueKey('rhythm-stage')), findsOneWidget);
      expect(find.byKey(const ValueKey('rhythm-sequencer')), findsOneWidget);
      expect(find.byKey(const ValueKey('rhythm-preset-dropdown')), findsOneWidget);
      expect(find.byKey(const ValueKey('rhythm-meter-dropdown')), findsOneWidget);
      expect(find.byKey(const ValueKey('rhythm-kit-dropdown')), findsOneWidget);

      // Expand Speed Trainer controls too and verify still zero overflow.
      await tester.ensureVisible(find.byKey(const ValueKey('rhythm-ramp-toggle')));
      await tester.tap(find.byKey(const ValueKey('rhythm-ramp-toggle')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'No overflow with Speed Trainer open at $sz');
      expect(find.byKey(const ValueKey('rhythm-ramp-controls')), findsOneWidget);
      expect(res.model.rhythmRampEnabled, isTrue);
    }
  });

  testWidgets('Switch preset to Take Five 5/4, play/stop, and receive live rhythmTick updates', (tester) async {
    final engine = TestEngine();
    final res = await _pumpRhythmPage(tester, engine: engine);
    final m = res.model;

    // Switch preset dropdown to Take Five Jazz (5/4).
    await tester.tap(find.byKey(const ValueKey('rhythm-preset-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Take Five Jazz').last);
    await tester.pumpAndSettle();

    expect(m.activeRhythm.id, 'builtin_take_five_5_4');
    expect(m.activeRhythm.beatsPerBar, 5);
    expect(m.activeRhythm.beatUnit, 4);
    expect(find.textContaining('Take Five Jazz · 5/4'), findsOneWidget);

    // Enable 1-bar count-in and start playback.
    await tester.tap(find.byKey(const ValueKey('rhythm-count-in')));
    await tester.pumpAndSettle();
    expect(m.rhythmCountInBars, 1);

    await tester.tap(find.byKey(const ValueKey('rhythm-play-btn')));
    await tester.pumpAndSettle();
    expect(m.rhythmPlaying, isTrue);
    expect(engine.rhythmPlaying, isTrue);
    expect(engine.calls, contains('rhythm_start ${m.activeRhythm.bpm.round()} 5/4'));

    // Emit count-in tick followed by groove step ticks (including BPM ramp update).
    engine.emitRhythmTick(countingIn: true, bar: 0, beat: 2, step: 0, stepProgress: 0.4, bpm: 170);
    await tester.pump();
    expect(m.rhythmTick.value?.countingIn, isTrue);
    expect(m.rhythmTick.value?.beat, 2);

    engine.emitRhythmTick(countingIn: false, bar: 1, beat: 4, step: 6, stepProgress: 0.5, bpm: 175);
    await tester.pump();
    await tester.pump();
    expect(m.rhythmTick.value?.step, 6);
    expect(m.activeRhythm.bpm, closeTo(175.0, 0.1));
    expect(find.text('175'), findsOneWidget);

    // Stop playback.
    await tester.tap(find.byKey(const ValueKey('rhythm-play-btn')));
    await tester.pumpAndSettle();
    expect(m.rhythmPlaying, isFalse);
    expect(engine.rhythmPlaying, isFalse);
    expect(engine.calls, contains('rhythm_stop'));
  });

  testWidgets('Editing step pads previews hits when paused and pushes rhythm_update when playing', (tester) async {
    final engine = TestEngine();
    final res = await _pumpRhythmPage(tester, engine: engine);
    final m = res.model;

    // Step 0 of Basic Rock starts with StrumStroke.down -> tap cycles D -> U -> X -> - -> D.
    expect(m.activeRhythm.steps[0].strum, StrumStroke.down);
    await tester.tap(find.byKey(const ValueKey('rhythm-pad-strum-0')));
    await tester.pump();
    expect(m.activeRhythm.steps[0].strum, StrumStroke.up);
    expect(engine.calls, contains('rhythm_preview_hit strum_u'));
    expect(m.rhythmDirty, isTrue);

    await tester.tap(find.byKey(const ValueKey('rhythm-pad-strum-0')));
    await tester.pump();
    expect(m.activeRhythm.steps[0].strum, StrumStroke.mute);
    expect(engine.calls, contains('rhythm_preview_hit strum_x'));

    await tester.tap(find.byKey(const ValueKey('rhythm-pad-strum-0')));
    await tester.pump();
    expect(m.activeRhythm.steps[0].strum, StrumStroke.rest);

    await tester.tap(find.byKey(const ValueKey('rhythm-pad-strum-0')));
    await tester.pump();
    expect(m.activeRhythm.steps[0].strum, StrumStroke.down);
    expect(engine.calls, contains('rhythm_preview_hit strum_d'));

    // Kick step 1 starts at 0.0 -> 0.85 -> 1.0 -> 0.0.
    expect(m.activeRhythm.steps[1].kick, 0.0);
    await tester.tap(find.byKey(const ValueKey('rhythm-pad-kick-1')));
    await tester.pump();
    expect(m.activeRhythm.steps[1].kick, closeTo(0.85, 0.01));
    expect(engine.calls, contains('rhythm_preview_hit kick'));

    // Mute toggle on snare lane.
    await tester.tap(find.byKey(const ValueKey('rhythm-mute-snare')));
    await tester.pump();
    expect(m.rhythmMutes['snare'], isTrue);

    // Start playing and edit snare pad -> sends rhythm_update instead of preview hit.
    await tester.tap(find.byKey(const ValueKey('rhythm-play-btn')));
    await tester.pumpAndSettle();
    engine.calls.clear();
    await tester.tap(find.byKey(const ValueKey('rhythm-pad-snare-1')));
    await tester.pump();
    expect(m.activeRhythm.steps[1].snare, closeTo(0.85, 0.01));
    expect(engine.calls, contains('rhythm_update'));
  });

  testWidgets('Tap Tempo, keyboard shortcuts (Space/T), time signature & subdivision switching', (tester) async {
    var fakeNow = DateTime.utc(2026, 11, 30, 12, 0, 0);
    final engine = TestEngine();
    final res = await _pumpRhythmPage(
      tester,
      engine: engine,
      now: () => fakeNow,
    );
    final m = res.model;

    // 4 taps 500 ms apart -> 120 BPM.
    for (var i = 0; i < 4; i++) {
      await tester.tap(find.byKey(const ValueKey('rhythm-tap-tempo')));
      await tester.pump();
      fakeNow = fakeNow.add(const Duration(milliseconds: 500));
    }
    expect(m.activeRhythm.bpm, closeTo(120.0, 0.5));

    // Switch time signature to 7/8 via dropdown.
    await tester.tap(find.byKey(const ValueKey('rhythm-meter-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('7/8').last);
    await tester.pumpAndSettle();
    expect(m.activeRhythm.beatsPerBar, 7);
    expect(m.activeRhythm.beatUnit, 8);
    expect(m.activeRhythm.subdivision, 1);

    // Switch subdivision to 2×.
    await tester.tap(find.text('2×'));
    await tester.pumpAndSettle();
    expect(m.activeRhythm.subdivision, 2);
    expect(m.activeRhythm.totalSteps, 14);

    // Focus page and test Space (play/stop) & T (tap tempo at 600ms -> 100 BPM).
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    // Re-focus page root via tapping the stage.
    await tester.tap(find.byKey(const ValueKey('rhythm-stage')));
    await tester.pump();
    final focusNode = Focus.of(tester.element(find.byKey(const ValueKey('rhythm-stage'))));
    focusNode.requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(m.rhythmPlaying, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(m.rhythmPlaying, isFalse);

    // Reset tap gap (> 2.5s) then tap 'T' 3 times at 600 ms -> 100 BPM.
    fakeNow = fakeNow.add(const Duration(seconds: 5));
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      fakeNow = fakeNow.add(const Duration(milliseconds: 600));
    }
    expect(m.activeRhythm.bpm, closeTo(100.0, 0.5));
  });

  testWidgets('Save modified preset to RhythmLibrary, Export JSON, and Ask AI / Extract actions', (tester) async {
    var askAiCalled = false;
    final engine = TestEngine();
    final res = await _pumpRhythmPage(
      tester,
      engine: engine,
      onAskAiRhythm: () => askAiCalled = true,
      beforePump: (env, model) async {
        final songId = addAudioSong(env, title: 'Groove Song');
        model.refresh();
        await model.open(songId);
      },
    );
    final m = res.model;

    // Modify active built-in preset and save via Save As dialog.
    m.setRhythmBpm(132);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('rhythm-save-btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('rhythm-save-name-field')), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('rhythm-save-name-field')), 'My Studio Groove');
    await tester.tap(find.byKey(const ValueKey('rhythm-save-confirm')));
    await tester.pumpAndSettle();

    expect(m.activeRhythm.name, 'My Studio Groove');
    expect(m.activeRhythm.isBuiltIn, isFalse);
    expect(m.rhythmDirty, isFalse);
    expect(m.rhythms.list().any((p) => p.name == 'My Studio Groove'), isTrue);

    // Export button writes .rhythm.json into exportDir.
    await tester.tap(find.byKey(const ValueKey('rhythm-export-btn')));
    await tester.pumpAndSettle();
    final exported = File('${res.env.services.exportDir}/My Studio Groove.rhythm.json');
    expect(exported.existsSync(), isTrue);
    expect(exported.statSync().mode & 0x1ff, 0x180); // private
    // a second export never replaces the first one
    final first = exported.readAsStringSync();
    await tester.tap(find.byKey(const ValueKey('rhythm-export-btn')));
    await tester.pumpAndSettle();
    expect(File('${res.env.services.exportDir}/My Studio Groove (2).rhythm.json').existsSync(), isTrue);
    expect(exported.readAsStringSync(), first);

    // Ask AI button triggers callback.
    await tester.tap(find.byKey(const ValueKey('rhythm-ask-ai')));
    await tester.pump();
    expect(askAiCalled, isTrue);

    // Extract from current song creates a song-extracted rhythm preset.
    await tester.tap(find.byKey(const ValueKey('rhythm-extract-song')));
    await tester.pumpAndSettle();
    expect(m.activeRhythm.source, RhythmSource.song);
    expect(m.activeRhythm.name, contains('Groove Song'));
  });

  testWidgets('Percussion kit dropdown previews when stopped and live-updates when playing', (tester) async {
    final engine = TestEngine();
    final res = await _pumpRhythmPage(tester, engine: engine);
    final m = res.model;

    // Basic Rock defaults to 'acoustic'.
    expect(m.rhythmKit, 'acoustic');
    expect(find.byKey(const ValueKey('rhythm-kit-dropdown')), findsOneWidget);

    // Selecting 'Cajón & Shaker' while stopped updates model and previews a snare hit with 'cajon'.
    await tester.tap(find.byKey(const ValueKey('rhythm-kit-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cajón & Shaker').last);
    await tester.pumpAndSettle();

    expect(m.rhythmKit, 'cajon');
    expect(m.activeRhythm.kit, 'cajon');
    expect(m.rhythmDirty, isTrue);
    expect(engine.calls, contains('rhythm_preview_hit snare'));
    expect(engine.lastRhythmPreviewKit, 'cajon');

    // Starting playback forwards the active kit ('cajon') to rhythmStart.
    engine.calls.clear();
    await tester.tap(find.byKey(const ValueKey('rhythm-play-btn')));
    await tester.pumpAndSettle();
    expect(m.rhythmPlaying, isTrue);
    expect(engine.lastRhythmKit, 'cajon');

    // Switching to 'Jazz Brushes' while playing live-updates via rhythmUpdate(kit: 'jazz').
    engine.calls.clear();
    await tester.tap(find.byKey(const ValueKey('rhythm-kit-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Jazz Brushes').last);
    await tester.pumpAndSettle();

    expect(m.rhythmKit, 'jazz');
    expect(engine.calls, contains('rhythm_update'));
    expect(engine.calls, isNot(contains('rhythm_preview_hit snare')));
    expect(engine.lastRhythmUpdateKit, 'jazz');

    // Switching to 'Electronic 808' while playing live-updates via rhythmUpdate(kit: 'electronic').
    engine.calls.clear();
    await tester.tap(find.byKey(const ValueKey('rhythm-kit-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Electronic 808').last);
    await tester.pumpAndSettle();

    expect(m.rhythmKit, 'electronic');
    expect(engine.calls, contains('rhythm_update'));
    expect(engine.lastRhythmUpdateKit, 'electronic');

    // Switching preset to Bossa Nova Groove while playing carries its smart default kit ('latin').
    engine.calls.clear();
    await tester.tap(find.byKey(const ValueKey('rhythm-preset-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Bossa Nova Groove').last);
    await tester.pumpAndSettle();

    expect(m.rhythmKit, 'latin');
    expect(engine.calls, contains('rhythm_update'));
    expect(engine.lastRhythmUpdateKit, 'latin');

    // Switching to 'Tabla & Manjira' updates model.rhythmKit to 'tabla' cleanly.
    engine.calls.clear();
    await tester.tap(find.byKey(const ValueKey('rhythm-kit-dropdown')));
    await tester.pumpAndSettle();
    for (final kit in RhythmKit.values) {
      expect(find.text(kit.label), findsWidgets, reason: 'Dropdown lists ${kit.id}');
    }
    await tester.tap(find.text('Tabla & Manjira').last);
    await tester.pumpAndSettle();

    expect(m.rhythmKit, 'tabla');
    expect(m.activeRhythm.kit, 'tabla');
    expect(engine.calls, contains('rhythm_update'));
    expect(engine.lastRhythmUpdateKit, 'tabla');

    // Switching preset to Odd 7/8 Groove carries its default 'darbuka' kit.
    engine.calls.clear();
    await tester.tap(find.byKey(const ValueKey('rhythm-preset-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Odd 7/8 Groove').last);
    await tester.pumpAndSettle();

    expect(m.rhythmKit, 'darbuka');
    expect(engine.calls, contains('rhythm_update'));
    expect(engine.lastRhythmUpdateKit, 'darbuka');
  });

  testWidgets('All 10 percussion kits render without overflow at narrow and wide sizes', (tester) async {
    for (final sz in const [Size(540, 420), Size(1440, 900)]) {
      final res = await _pumpRhythmPage(tester, size: sz);
      final m = res.model;

      // Verify the dropdown exposes all 10 RhythmKit values.
      final dropdown = tester.widget<DropdownButton<RhythmKit>>(
        find.byKey(const ValueKey('rhythm-kit-dropdown')),
      );
      expect(dropdown.items?.map((i) => i.value).toList(), RhythmKit.values);
      expect(dropdown.items?.length, 10);

      // Verify opening the dropdown renders without overflow at this window size.
      await tester.ensureVisible(find.byKey(const ValueKey('rhythm-kit-dropdown')));
      await tester.tap(find.byKey(const ValueKey('rhythm-kit-dropdown')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'No overflow opening kit dropdown at $sz');

      if (sz.height >= 700) {
        for (final kit in RhythmKit.values) {
          expect(find.text(kit.label), findsWidgets, reason: 'Kit ${kit.id} visible at $sz');
        }
      } else {
        // At short 420px height the 10-item menu scrolls; scroll to the bottom item.
        await tester.scrollUntilVisible(
          find.text('Taiko & Hyōshigi'),
          120,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'No overflow scrolling kit menu at $sz');
      }

      // Select 'Taiko & Hyōshigi' and verify zero overflow.
      await tester.tap(find.text('Taiko & Hyōshigi').last);
      await tester.pumpAndSettle();
      expect(m.rhythmKit, 'taiko');
      expect(tester.takeException(), isNull, reason: 'No overflow with taiko selected at $sz');

      // Cycle through all 10 kits at this window size and confirm zero overflow.
      for (final kit in RhythmKit.values) {
        m.setRhythmKit(kit.id);
        await tester.pumpAndSettle();
        expect(m.rhythmKit, kit.id);
        expect(tester.takeException(), isNull, reason: 'No overflow with ${kit.id} selected at $sz');
      }
    }
  });

  testWidgets('Web Rhythm Packs dialog auditions, installs curated pack, and imports .rhythm.json file', (tester) async {
    final engine = TestEngine();
    final res = await _pumpRhythmPage(tester, engine: engine);
    final m = res.model;
    final initialCount = m.allRhythmPresets.length;

    // Open Web Packs & Import dialog.
    await tester.tap(find.byKey(const ValueKey('rhythm-web-packs')));
    await tester.pumpAndSettle();

    // Audition Blue Rondo 9/8 preview preset.
    await tester.tap(find.byKey(const ValueKey('web-pack-audition-web_blue_rondo_9_8')));
    await tester.pumpAndSettle();
    expect(m.rhythmPlaying, isTrue);
    expect(m.activeRhythm.name, 'Blue Rondo 9/8');

    // Install the Odd Meters & Jazz Classics pack.
    final pack = curatedWebRhythmPacks.first;
    await tester.tap(find.byKey(ValueKey('web-pack-install-${pack.id}')));
    await tester.pumpAndSettle();

    expect(m.allRhythmPresets.length, initialCount + pack.previewPresets.length);
    expect(m.rhythms.list().any((p) => p.name == 'Blue Rondo 9/8' && p.source == RhythmSource.web), isTrue);

    // A second download while one runs does nothing (Enter pressed twice).
    m.rhythmImportingWeb = true;
    expect(await m.importRhythmFromUrl('https://example.com/pack.json'), isEmpty);
    m.rhythmImportingWeb = false;

    // An oversized paste into the URL field is cut to the URL limit.
    await tester.ensureVisible(find.byKey(const ValueKey('web-pack-url-field')));
    await tester.enterText(find.byKey(const ValueKey('web-pack-url-field')), 'https://example.com/${'x' * 5000}');
    await tester.pump();
    final urlField = tester.widget<TextField>(find.byKey(const ValueKey('web-pack-url-field')));
    expect(urlField.controller!.text.length, maxRhythmUrlChars);
    urlField.controller!.clear();

    // Import a .rhythm.json file via the fake file chooser.
    final sampleFile = File('${res.env.dir.path}/custom_import.rhythm.json')
      ..writeAsStringSync(exportPresetJson(builtInRhythmPresets.first.copyWith(id: 'tmp_1', name: 'File Imported Beat')));
    res.env.chosen.next = sampleFile.path;

    await tester.ensureVisible(find.byKey(const ValueKey('web-pack-import-file')));
    await tester.tap(find.byKey(const ValueKey('web-pack-import-file')));
    await tester.pumpAndSettle();

    expect(m.rhythms.list().any((p) => p.name == 'File Imported Beat' && p.source == RhythmSource.file), isTrue);
  });

  testWidgets('RhythmMiniStripPainter renders cleanly at compact sizes', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(Brightness.dark, darkLook['colors'] as Map, 10),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 112,
              height: 24,
              child: Builder(
                builder: (context) => CustomPaint(
                  painter: RhythmMiniStripPainter(
                    preset: builtInRhythmPresets[4], // Take Five 5/4
                    scheme: Theme.of(context).colorScheme,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
