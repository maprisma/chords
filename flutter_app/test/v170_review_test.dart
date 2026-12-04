import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/open_uri.dart';
import 'package:maprisma_chords/sheet_page.dart';
import 'package:maprisma_chords/theme.dart';
import 'package:path/path.dart' as p;

import 'helpers.dart';

String _sampleRhythmJson({String name = 'Custom Groove'}) => jsonEncode({
  'version': 1,
  'name': name,
  'style': 'Acoustic',
  'bpm': 108,
  'beats_per_bar': 4,
  'beat_unit': 4,
  'subdivision': 2,
  'bars': 1,
  'steps': [
    {'strum': 'D', 'kick': 1.0, 'click': 1.0},
    {'strum': '-'},
    {'strum': 'D', 'snare': 0.9, 'click': 0.6},
    {'strum': 'U'},
    {'strum': '-', 'kick': 0.8, 'click': 0.6},
    {'strum': 'U'},
    {'strum': 'D', 'snare': 0.9, 'click': 0.6},
    {'strum': 'U'},
  ],
});

void main() {
  group('v1.7.0 WCAG contrast & theme', () {
    test('onColor picks exact higher-contrast foreground across dark, light, and bright colours', () {
      expect(onColor(Colors.black), Colors.white);
      expect(onColor(Colors.white), Colors.black);
      // Bright yellow / mint green / orange accents must get dark text (luminance > ~0.179).
      expect(onColor(const Color(0xFF4ADE80)), Colors.black);
      expect(onColor(const Color(0xFFFACC15)), Colors.black);
      expect(onColor(const Color(0xFFFB923C)), Colors.black);
      // Deep navy / dark emerald must get white text.
      expect(onColor(const Color(0xFF1E3A8A)), Colors.white);
      expect(onColor(const Color(0xFF14532D)), Colors.white);
      // Verify contrast ratio is always >= 4.5 for any opaque colour.
      for (final c in const [
        Color(0xFF3A944A),
        Color(0xFFED5B00),
        Color(0xFFC88800),
        Color(0xFF2CE868),
        Color(0xFFFF2E93),
        Color(0xFF3584E4),
      ]) {
        expect(contrastRatio(c, onColor(c)), greaterThanOrEqualTo(4.5));
      }
    });

    test('appTheme enforces primary contrast >= 3.0 and WCAG on* colours', () {
      // Very dark accent on dark background must be lifted to >= 3.0 contrast.
      final dark = appTheme(Brightness.dark, const {
        'background': '#101216',
        'foreground': '#f0f2f5',
        'accent': '#1e2230',
        'red': '#ff6b6b',
      }, 10);
      final ds = dark.colorScheme;
      expect(contrastRatio(ds.primary, ds.surface), greaterThanOrEqualTo(3.0));
      expect(ds.onPrimary, onColor(ds.primary));
      expect(ds.onSecondary, onColor(ds.secondary));
      expect(ds.onTertiary, onColor(ds.tertiary));
      expect(ds.onError, onColor(ds.error));
      expect(contrastRatio(ds.onPrimary, ds.primary), greaterThanOrEqualTo(4.5));
      expect(contrastRatio(ds.onError, ds.error), greaterThanOrEqualTo(4.5));

      // Pale accent on light background must be darkened to >= 3.0 contrast.
      final light = appTheme(Brightness.light, const {
        'background': '#fafafa',
        'foreground': '#141414',
        'accent': '#e6f0ff',
      }, 10);
      final ls = light.colorScheme;
      expect(contrastRatio(ls.primary, ls.surface), greaterThanOrEqualTo(3.0));
      expect(ls.onPrimary, onColor(ls.primary));
    });
  });

  group('v1.7.0 OpenURI hardening', () {
    test('validatePortalUri accepts valid http(s) URLs and rejects malformed/oversized/control inputs', () async {
      expect(validatePortalUri('https://example.com/path?a=1#top'), isNotNull);
      expect(validatePortalUri('http://music.example.org:8080/chords'), isNotNull);

      // Missing authority / host
      expect(validatePortalUri('https:///only-path'), isNull);
      expect(validatePortalUri('https://'), isNull);
      expect(validatePortalUri('http:example.com'), isNull);

      // Disallowed schemes
      expect(validatePortalUri('file:///etc/passwd'), isNull);
      expect(validatePortalUri('javascript:alert(1)'), isNull);

      // Control characters & whitespace
      expect(validatePortalUri('https://example.com/a b'), isNull);
      expect(validatePortalUri('https://example.com/\nfoo'), isNull);
      expect(validatePortalUri('https://example.com/\x00bar'), isNull);
      expect(validatePortalUri('https://example.com/\x7fdel'), isNull);

      // Length cap (> 4096)
      final over = 'https://example.com/${'a' * 4080}';
      expect(over.length, greaterThan(maxPortalUriLength));
      expect(validatePortalUri(over), isNull);
      expect(await openUriWithPortal(over), isFalse);
      expect(await openUriWithPortal('https:///no-host'), isFalse);
    });
  });

  group('v1.7.0 lifecycle, Tuner, and Rhythm import parity', () {
    testWidgets('hiding or pausing the window stops Rhythm playback cleanly', (tester) async {
      final engine = TestEngine();
      final w = await openWindow(tester, engine: engine);
      w.state(tester).home.currentState!.open(Section.rhythm);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('rhythm-play-btn')));
      await tester.pumpAndSettle();
      expect(w.state(tester).model.rhythmPlaying, isTrue);
      expect(engine.rhythmPlaying, isTrue);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pumpAndSettle();
      expect(w.state(tester).model.rhythmPlaying, isFalse);
      expect(engine.rhythmPlaying, isFalse);
      expect(engine.calls, contains('rhythm_stop'));
    });

    testWidgets('Tuner has Back button, Ukulele presets, and Chromatic mode', (tester) async {
      final engine = TestEngine();
      final w = await openWindow(tester, engine: engine);
      w.state(tester).home.currentState!.open(Section.tuner);
      await tester.pumpAndSettle();

      // Switch to Ukulele (G4 C4 E4 A4) and Low-G (G3 C4 E4 A4).
      await tester.tap(find.text('Ukulele'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('tuner-stage-ukulele')), findsOneWidget);
      expect(find.text('G4'), findsOneWidget);
      expect(find.text('C4'), findsOneWidget);
      expect(find.text('E4'), findsOneWidget);
      expect(find.text('A4'), findsOneWidget);

      // Plucking Ukulele string sends plucked 'guitar' voice to engine at G4 (~392 Hz).
      await tester.tap(find.byKey(const ValueKey('tuner-string-0')));
      await tester.pump();
      expect(engine.playingToneInstrument, 'guitar');
      expect(engine.playingToneHz, closeTo(392.0, 0.2));
      await tester.tap(find.byKey(const ValueKey('tuner-play-ref-btn')));
      await tester.pump(const Duration(milliseconds: 400));

      // Switch to Low-G preset.
      await tester.tap(find.byKey(const ValueKey('tuner-preset-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Low-G').last);
      await tester.pumpAndSettle();
      expect(find.text('G3'), findsWidgets);

      // Enable Chromatic mode and start mic: F#4 (~370 Hz) is shown directly as F#4, not snapped to E4/G3.
      await tester.tap(find.byKey(const ValueKey('tuner-chromatic-chip')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('tuner-listen-btn')));
      await tester.pumpAndSettle();
      expect(find.text('Listening (Chromatic) — play any note…'), findsOneWidget);

      engine.emitTuner(hz: midiToHz(66), midi: 66, cents: 0.0, clarity: 0.96, rms: 0.20);
      await tester.pump();
      await tester.pump();
      expect(find.text('F#4'), findsOneWidget);
      expect(find.text('In tune!'), findsOneWidget);

      // Back button navigates to Library and stops the mic.
      await tester.tap(find.byKey(const ValueKey('tuner-back')));
      await tester.pumpAndSettle();
      expect(w.state(tester).home.currentState!.section, Section.library);
      expect(engine.tuning, isFalse);
    });

    testWidgets('.rhythm.json imports via Ctrl+O file chooser, Ctrl+V paste/file://, and CLI openWords + --last', (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('chords-v170-');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final rFile1 = File(p.join(tempDir.path, 'chooser.rhythm.json'))
        ..writeAsStringSync(_sampleRhythmJson(name: 'Chooser Groove'));
      final rFile2 = File(p.join(tempDir.path, 'pasted.rhythm.json'))
        ..writeAsStringSync(_sampleRhythmJson(name: 'Pasted Groove'));
      final rFile3 = File(p.join(tempDir.path, 'cli.rhythm.json'))
        ..writeAsStringSync(_sampleRhythmJson(name: 'CLI Groove'));

      late String songA, songB;
      final w = await openWindow(
        tester,
        before: (w) {
          songA = addSheet(w, text: '{title: Song A}\n[G]one\n');
          songB = addSheet(w, text: '{title: Song B}\n[C]two\n');
        },
      );
      w.chosen.next = rFile1.path;
      final home = w.state(tester).home.currentState!;

      // 1. Ctrl+O file chooser includes Rhythm presets filter and imports .rhythm.json into Rhythm page.
      await tester.runAsync(() => home.chooseAudioFile());
      await tester.pumpAndSettle();
      expect(w.chosen.lastFilters.any((f) => f.patterns.contains('*.rhythm.json')), isTrue);
      expect(home.section, Section.rhythm);
      expect(w.state(tester).model.activeRhythm.name, 'Chooser Groove');

      // 2. Paste / takeText handles file:// URI pointing to .rhythm.json.
      home.open(Section.library);
      await tester.pumpAndSettle();
      await tester.runAsync(() => home.takeText(Uri.file(rFile2.path).toString()));
      await tester.pumpAndSettle();
      expect(home.section, Section.rhythm);
      expect(w.state(tester).model.activeRhythm.name, 'Pasted Groove');

      // 3. CLI openWords handles file:// URI pointing to .rhythm.json.
      home.open(Section.library);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        home.openWords([Uri.file(rFile3.path).toString()]);
        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await tester.pumpAndSettle();
      expect(home.section, Section.rhythm);
      expect(w.state(tester).model.activeRhythm.name, 'CLI Groove');

      // 4. --last opens the most recently played song.
      w.library.markPlayed(songA);
      home.open(Section.library);
      await tester.pumpAndSettle();
      home.openWords(const ['--last']);
      await tester.pumpAndSettle();
      expect(home.section, Section.sheet);
      expect(w.state(tester).model.currentId, songA);
      expect(songB, isNot(songA));
    });
  });

  group('v1.7.0 musician improvements', () {
    testWidgets('Sheet audible chord preview computes voicing/capo/A4 freqs and triggers strum_d', (tester) async {
      final engine = TestEngine();
      late String id;
      final w = await openWindow(
        tester,
        engine: engine,
        before: (w) => id = addSheet(w, text: '{title: Strum Test}\n[G]Hello [C]world [D]today\n'),
      );
      await w.state(tester).model.open(id);
      w.state(tester).home.currentState!.open(Section.sheet);
      await tester.pumpAndSettle();

      // Verify helper respects Capo, Open vs Barre, Piano, Bass, and concert pitch A4.
      final openG = chordPreviewFrequencies(Chord.parse('G'), mode: 'guitar', capo: 0, preferOpen: true);
      final capo2G = chordPreviewFrequencies(Chord.parse('G'), mode: 'guitar', capo: 2, preferOpen: true);
      expect(openG.length, 6);
      expect(capo2G.first / openG.first, closeTo(1.12246, 0.001)); // +2 semitones

      final pianoC = chordPreviewFrequencies(Chord.parse('C'), mode: 'piano', capo: 0);
      expect(pianoC.length, 3);
      final bassE = chordPreviewFrequencies(Chord.parse('Em'), mode: 'bass', capo: 0);
      expect(bassE.first, closeTo(41.20, 0.1)); // E1

      // Open chord preview panel for G and tap Hear this chord.
      await tester.tap(find.byKey(const ValueKey('diagram-G')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chord-preview-play')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('chord-preview-play')));
      await tester.pump();
      expect(engine.calls, contains('rhythm_preview_hit strum_d'));
      expect(engine.lastRhythmPreviewChordFreqs, isNotNull);
      expect(engine.lastRhythmPreviewChordFreqs!.first, closeTo(openG.first, 0.1));
    });

    testWidgets('Practice count-in plays click_accent on beat 1 and click on beats 2..4', (tester) async {
      final engine = TestEngine();
      late String id;
      final w = await openWindow(
        tester,
        engine: engine,
        settings: {'practice_count_in': true},
        before: (w) => id = addSheet(w, text: '{title: Count Clicks}\n{tempo: 120}\n[G]a [C]b [D]c [Em]d\n'),
      );
      await w.state(tester).model.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('practice-play')));
      await tester.pump();
      expect(engine.calls, contains('rhythm_preview_hit click_accent'));

      // Advance through beats 2, 3, 4 (500 ms per beat at 120 BPM).
      await tester.pump(const Duration(milliseconds: 520));
      await tester.pump(const Duration(milliseconds: 520));
      await tester.pump(const Duration(milliseconds: 520));
      expect(engine.calls.where((c) => c == 'rhythm_preview_hit click_accent').length, 1);
      expect(engine.calls.where((c) => c == 'rhythm_preview_hit click').length, 3);

      // Cancel / pause before leaving.
      await tester.tap(find.byKey(const ValueKey('practice-play')));
      await tester.pumpAndSettle();
    });

    testWidgets('Sheet hands-free Auto-scroll scrolls lyrics, changes speed, and stops on Esc', (tester) async {
      final lines = List.generate(40, (i) => '[G]Verse line $i with [C]chords and [D]lyrics to scroll').join('\n');
      late String id;
      final w = await openWindow(
        tester,
        size: const Size(1000, 620),
        before: (w) => id = addSheet(w, text: '{title: Long Song}\n$lines\n'),
      );
      await w.state(tester).model.open(id);
      w.state(tester).home.currentState!.open(Section.sheet);
      await tester.pumpAndSettle();

      final scrollFinder = find.byKey(const ValueKey('sheet-scroll'));
      final listView = tester.widget<ListView>(scrollFinder);
      final ctrl = listView.controller!;
      expect(ctrl.offset, 0.0);

      // Switch speed to Fast.
      await tester.tap(find.byKey(const ValueKey('sheet-autoscroll-speed')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Fast').last);
      await tester.pumpAndSettle();

      // Start Auto-scroll and pump frames.
      await tester.tap(find.byKey(const ValueKey('sheet-autoscroll')));
      await tester.pump();
      expect(w.state(tester).model.sheetAutoScrolling, isTrue);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(ctrl.offset, greaterThan(20.0));

      // Esc stops auto-scroll without leaving the Sheet page.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(w.state(tester).model.sheetAutoScrolling, isFalse);
      expect(w.state(tester).home.currentState!.section, Section.sheet);
    });

    testWidgets('Help shows Tuner card & shortcuts and Settings › Your data mentions rhythms & Tuner mic', (tester) async {
      final w = await openWindow(tester);
      final home = w.state(tester).home.currentState!;

      home.open(Section.help);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey('help-tuner')), findsOneWidget);
      expect(find.byKey(const ValueKey('help-shortcuts')), findsOneWidget);
      expect(find.text('1 … 6'), findsOneWidget);

      home.open(Section.settings);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Your data'), 250, scrollable: find.byType(Scrollable).last);
      expect(find.textContaining('rhythms'), findsOneWidget);
      expect(find.textContaining('Tuner microphone'), findsOneWidget);
    });
  });

  group('v1.7.1 Ask AI direct helper selector', () {
    testWidgets('Ask AI helper dropdown lists CLI agents and local LLMs, saves ai_helper, updates token hint, refreshes, and disables while busy', (tester) async {
      final ai = FakeAnswers(
        const ['{"answer":"Use a light pick grip.","tips":[]}'],
        delay: const Duration(milliseconds: 250),
        helpers: const [
          {'id': 'claude', 'name': 'Claude Code', 'signed_in': true, 'installed': true, 'local': false},
          {'id': 'codex', 'name': 'Codex', 'signed_in': true, 'installed': true, 'local': false},
          {'id': 'ollama:llama3.2', 'name': 'Ollama · llama3.2', 'signed_in': true, 'installed': true, 'local': false},
          {'id': 'llama:gemma-4', 'name': 'llama.cpp · gemma-4', 'signed_in': true, 'installed': true, 'local': true},
          {'id': 'lmstudio:qwen2.5', 'name': 'LM Studio · qwen2.5', 'signed_in': true, 'installed': true, 'local': true},
          // an agent is never local (1.7.5), even with a local flag from an older helper list
          {'id': 'pi', 'name': 'pi · mistral', 'signed_in': true, 'installed': true, 'local': true},
        ],
      );
      final w = await openWindow(tester, ai: ai);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('nav-askAi')));
      await tester.pumpAndSettle();

      final selectFinder = find.byKey(const ValueKey('ask-ai-helper-select'));
      final refreshFinder = find.byKey(const ValueKey('ask-ai-helper-refresh'));
      expect(selectFinder, findsOneWidget);
      expect(refreshFinder, findsOneWidget);

      // Default is Automatic (Claude Code) and token hint shows cloud agent notice.
      expect(tester.widget<DropdownButton<String>>(selectFinder).value, '');
      expect(find.text('Automatic (Claude Code)'), findsOneWidget);
      expect(find.text('Uses the tokens of Claude Code'), findsOneWidget);

      // Open dropdown and verify CLI agents (pi too) and the model servers with their addresses
      // (1.7.9: never a "Local" label) are there.
      await tester.tap(selectFinder);
      await tester.pumpAndSettle();
      expect(find.text('Claude Code').last, findsOneWidget);
      expect(find.text('Codex').last, findsOneWidget);
      expect(find.text('Ollama · llama3.2 at 127.0.0.1:11434').last, findsOneWidget);
      expect(find.text('llama.cpp · gemma-4 at 127.0.0.1:8080').last, findsOneWidget);
      expect(find.text('LM Studio · qwen2.5 at 127.0.0.1:1234').last, findsOneWidget);
      expect(find.textContaining('(Local)'), findsNothing);
      expect(find.text('pi · mistral').last, findsOneWidget);
      expect(find.text('pi · mistral (Local)'), findsNothing);

      // Pick Ollama: persists ai_helper; no cost card, the destination and warning stay (1.7.9).
      await tester.tap(find.text('Ollama · llama3.2 at 127.0.0.1:11434').last);
      await tester.pumpAndSettle();
      expect(w.services.settings.read()['ai_helper'], 'ollama:llama3.2');
      expect(tester.widget<DropdownButton<String>>(selectFinder).value, 'ollama:llama3.2');
      expect(find.byKey(const ValueKey('ask-ai-token-hint')), findsNothing);
      expect(find.text('Your question goes to Ollama · llama3.2 at 127.0.0.1:11434.'), findsOneWidget);
      expect(find.byKey(const ValueKey('ask-ai-warning')), findsOneWidget);
      expect(find.textContaining('never leaves this computer'), findsNothing);

      // Pick llama.cpp.
      await tester.tap(selectFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.text('llama.cpp · gemma-4 at 127.0.0.1:8080').last);
      await tester.pumpAndSettle();
      expect(w.services.settings.read()['ai_helper'], 'llama:gemma-4');
      expect(find.text('No API tokens with llama.cpp · gemma-4'), findsOneWidget);

      // Pick LM Studio.
      await tester.tap(selectFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.text('LM Studio · qwen2.5 at 127.0.0.1:1234').last);
      await tester.pumpAndSettle();
      expect(w.services.settings.read()['ai_helper'], 'lmstudio:qwen2.5');
      expect(find.text('No API tokens with LM Studio · qwen2.5'), findsOneWidget);
      expect(find.text('Your question goes to LM Studio · qwen2.5 at 127.0.0.1:1234.'), findsOneWidget);

      // Verify Settings › AI reflects the same saved ai_helper in sync.
      w.state(tester).home.currentState!.open(Section.settings);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-helper')), 250, scrollable: find.byType(Scrollable).last);
      await tester.pumpAndSettle();
      final settingsDrop = tester.widget<DropdownButton<String>>(
        find.descendant(of: find.byKey(const ValueKey('settings-ai-helper')), matching: find.byType(DropdownButton<String>)),
      );
      expect(settingsDrop.value, 'lmstudio:qwen2.5');

      // Return to Ask AI, tap Refresh button, then verify dropdown disables while an Ask is running.
      w.state(tester).home.currentState!.open(Section.askAi);
      await tester.pumpAndSettle();
      await tester.tap(refreshFinder);
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.refresh_rounded), findsOneWidget);

      // Start an Ask: dropdown must be disabled while model.aiBusy is true, and dispatch to lmstudio:qwen2.5.
      await tester.tap(find.byKey(const ValueKey('ask-category-chords')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('ask-ai-field')), 'How do I hold a pick?');
      await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(w.state(tester).model.aiBusy, isTrue);
      expect(tester.widget<DropdownButton<String>>(selectFinder).onChanged, isNull);

      await tester.pumpAndSettle();
      expect(w.state(tester).model.aiBusy, isFalse);
      expect(tester.widget<DropdownButton<String>>(selectFinder).onChanged, isNotNull);
      expect(ai.usedHelpers, ['lmstudio:qwen2.5']);

      // Switch back to Automatic ('') -> saves '' and restores cloud agent token hint.
      await tester.tap(selectFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Automatic (Claude Code)').last);
      await tester.pumpAndSettle();
      expect(w.services.settings.read()['ai_helper'], '');
      expect(find.text('Uses the tokens of Claude Code'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
