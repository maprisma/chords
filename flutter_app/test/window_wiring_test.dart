import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_core_kit/process.dart' show RunOutput;
import 'package:maprisma_core_kit/testing.dart' show FakeProcessRunner;
import 'package:maprisma_ui/testing.dart';

import 'helpers.dart';

const tilingOn = '[Plugins]\nmaprisma-tilingEnabled=true\n';
const tilingOff = '[Plugins]\nmaprisma-tilingEnabled=false\n';

/// `hyprctl -j clients` / `-j monitors` for this process's window at (300, 200), [floating] or tiled.
FakeProcessRunner fakeHyprctl({bool floating = true}) {
  final clients = '[{"pid": $pid, "floating": $floating, "fullscreen": 0, "at": [300, 200], "size": [1200, 760]}]';
  const monitors = '[{"x": 0, "y": 0, "width": 2560, "height": 1440, "scale": 1.0}]';
  return FakeProcessRunner(fallback: const RunOutput(exitCode: 0, stdout: '', stderr: ''))
    ..on(['hyprctl', '-j', 'clients'], RunOutput(exitCode: 0, stdout: clients, stderr: ''))
    ..on(['hyprctl', '-j', 'monitors'], const RunOutput(exitCode: 0, stdout: monitors, stderr: ''));
}

Directory tempDir() {
  final dir = Directory.systemTemp.createTempSync('chords-desktop-');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

/// Resizes the view (didChangeMetrics → the size controller samples geometry at once).
Future<void> resizeView(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  await tester.pump();
}

Map<String, Object?> lastTitlebar(FakeWindowChannel window) => Map<String, Object?>.from(window.argumentsOf('titlebar').last! as Map);

/// The window's wiring to the runner over the kit's AppWindowEvents and window controllers
/// (kit 0.6.0), with an in-memory channel and a private desktop (never the real config).
void main() {
  testWidgets('start: the close button is guarded and the title bar gets the palette\'s header colours', (tester) async {
    final window = FakeWindowChannel();
    final w = await openWindow(tester, window: window);
    expect(window.hasHandler, isTrue);
    expect(window.methods.toSet(), {'guard', 'titlebar'});
    expect(window.argumentsOf('guard'), [true]);
    final s = Theme.of(tester.element(find.byType(ChordsHome))).colorScheme;
    String hex(Color c) => '#${(c.toARGB32() & 0xffffff).toRadixString(16).padLeft(6, '0')}';
    expect(lastTitlebar(window), {'dark': true, 'background': hex(s.surface), 'foreground': hex(s.onSurface), 'border': hex(s.outlineVariant)});
    expect(w.state(tester).look, darkLook);
  });

  testWidgets('a light look: titlebar dark false; a new appearance sends it again', (tester) async {
    final window = FakeWindowChannel();
    final w = await openWindow(tester, window: window, look: lightLook);
    expect(lastTitlebar(window)['dark'], isFalse);
    window.clear();
    w.state(tester).setSetting('appearance', 'dark');
    await tester.pump();
    expect(window.argumentsOf('titlebar'), hasLength(1));
    expect(lastTitlebar(window)['dark'], isTrue);
  });

  testWidgets('a new desktop look (read again on a light/dark change): the window and the title bar follow', (tester) async {
    final window = FakeWindowChannel();
    Map<String, dynamic> current = lightLook;
    var reads = 0;
    final w = await openWindow(
      tester,
      window: window,
      look: lightLook,
      readLook: () async {
        reads++;
        return current;
      },
    );
    expect(lastTitlebar(window)['dark'], isFalse);
    window.clear();
    current = darkLook;
    tester.binding.handlePlatformBrightnessChanged();
    await tester.pump();
    await tester.pump();
    expect(reads, 1);
    expect(window.argumentsOf('titlebar'), hasLength(1));
    expect(lastTitlebar(window)['dark'], isTrue);
    expect(w.state(tester).look, darkLook);
    await tester.pump(const Duration(milliseconds: 400)); // the theme cross-fades
    expect(Theme.of(tester.element(find.byType(ChordsHome))).brightness, Brightness.dark, reason: 'the window is built again');
    // the same look again: nothing new is sent
    await tester.pump(const Duration(seconds: 3));
    tester.binding.handlePlatformBrightnessChanged();
    await tester.pump();
    expect(reads, 2);
    expect(window.argumentsOf('titlebar'), hasLength(1));
  });

  testWidgets('open: a second start reads the library again, then its words go to the window (--page settings)', (tester) async {
    final window = FakeWindowChannel();
    final w = await openWindow(tester, window: window);
    expect(w.library.list(), isEmpty);
    // a song the CLI added meanwhile
    addSheet(w);
    w.state(tester).model.windowHidden = true;
    expect(await window.send('open', ['--page', 'settings']), isNull);
    await tester.pumpAndSettle();
    expect(w.state(tester).home.currentState!.section, Section.settings);
    expect(w.state(tester).model.windowHidden, isFalse);
    expect(w.state(tester).model.entries, hasLength(1));
  });

  testWidgets('close-request right after a resize: saved at once (before the 500 ms), then close', (tester) async {
    final window = FakeWindowChannel(geometryAnswer: {'width': 1111, 'height': 777, 'free': true});
    final w = await openWindow(tester, window: window);
    await window.send('open', ['--page', 'settings']);
    await tester.pumpAndSettle();
    window.clear();
    await resizeView(tester, const Size(1300, 820));
    await tester.pump(const Duration(milliseconds: 100));
    expect(w.services.settings.read()['window_size'], isNull, reason: 'not yet: the 500 ms run');
    await window.send('close-request');
    expect(w.services.settings.read()['window_size'], [1111, 777]);
    expect(window.methods, ['geometry', 'close']);
    expect(w.state(tester).model.windowHidden, isFalse, reason: 'nothing runs: the app ends');
    await tester.pump(const Duration(milliseconds: 600));
  });

  testWidgets('close-request while an import runs: the window only hides (windowHidden), busy(true) first', (tester) async {
    final window = FakeWindowChannel();
    final w = await openWindow(tester, window: window);
    window.clear();
    final src = File('${w.dir.path}/x.wav')..writeAsBytesSync([1, 2, 3]);
    final done = w.state(tester).model.importFile(src.path);
    await tester.pump(const Duration(milliseconds: 10));
    expect(window.argumentsOf('busy'), [true]);
    await window.send('close-request');
    expect(w.state(tester).model.windowHidden, isTrue);
    expect(window.methods.last, 'close');
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    await done;
    await tester.pump();
    expect(window.argumentsOf('busy'), [true, false]);
  });

  testWidgets('a resize is saved as window_size 500 ms later, a size that is not free never', (tester) async {
    final window = FakeWindowChannel(geometryAnswer: {'width': 1200, 'height': 760, 'free': true});
    final w = await openWindow(tester, window: window);
    await resizeView(tester, const Size(1200, 760));
    await tester.pump(const Duration(milliseconds: 400));
    expect(w.services.settings.read()['window_size'], isNull);
    await tester.pump(const Duration(milliseconds: 150));
    expect(w.services.settings.read()['window_size'], [1200, 760]);
    window.geometryAnswer = {'width': 2560, 'height': 1440, 'free': false};
    await resizeView(tester, const Size(1400, 900));
    await tester.pump(const Duration(milliseconds: 600));
    expect(w.services.settings.read()['window_size'], [1200, 760]);
  });

  for (final (name, desktop, kwinrc, floating, saves) in [
    ('KDE, Maprisma Tiling off: saved', 'KDE', tilingOff, true, true),
    ('KDE, Maprisma Tiling on: not saved (the script sizes the window)', 'KDE', tilingOn, true, false),
    ('COSMIC: saved', 'COSMIC', tilingOn, true, true),
    ('Hyprland, floating: saved', 'Hyprland', null, true, true),
    ('Hyprland, tiled: not saved', 'Hyprland', null, false, false),
  ]) {
    testWidgets('size per desktop — $name', (tester) async {
      final runner = fakeHyprctl(floating: floating);
      final window = FakeWindowChannel(geometryAnswer: {'width': 1200, 'height': 760, 'free': true});
      final w = await openWindow(
        tester,
        window: window,
        windowEnvironment: privateDesktop(tempDir(), desktop, kwinrc: kwinrc),
        windowProcessRunner: runner,
      );
      await resizeView(tester, const Size(1200, 760));
      await tester.pump(const Duration(milliseconds: 600));
      expect(w.services.settings.read()['window_size'], saves ? [1200, 760] : isNull);
      final asked = runner.argvs.any((a) => a.join(' ') == 'hyprctl -j clients');
      expect(asked, desktop == 'Hyprland', reason: 'hyprctl (faked) only on Hyprland');
    });
  }

  testWidgets('Hyprland: the saved place is restored on start and the place is kept on hiding', (tester) async {
    final runner = fakeHyprctl();
    final w = await openWindow(
      tester,
      window: FakeWindowChannel(),
      settings: const {
        'window_position': [10, 20],
      },
      windowEnvironment: privateDesktop(tempDir(), 'Hyprland', live: true),
      windowProcessRunner: runner,
    );
    await tester.pump(const Duration(milliseconds: 100));
    final moves = [
      for (final a in runner.argvs)
        if (a.length == 3 && a[1] == 'eval') a[2],
    ];
    expect(moves, hasLength(1));
    expect(moves.single, contains('x = 10, y = 20'));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    expect(w.services.settings.read()['window_position'], [300, 200]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Esc on the library and Ctrl+W hide the window through the app\'s channel', (tester) async {
    final window = FakeWindowChannel();
    final w = await openWindow(tester, window: window);
    window.clear();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(window.methods, ['hide']);
    expect(w.state(tester).model.windowHidden, isTrue);
    w.state(tester).model.windowHidden = false;
    window.clear();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(window.methods, ['hide']);
    expect(w.state(tester).model.windowHidden, isTrue);
  });

  testWidgets('an empty Flutter clipboard asks the runner\'s GTK clipboard (the app\'s channel)', (tester) async {
    final window = FakeWindowChannel(answers: {'clipboard': 'G      Em\nHello my friend\nC      D\nHow are you'});
    final w = await openWindow(tester, window: window);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': ''};
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    window.clear();
    await w.state(tester).home.currentState!.pasteFromClipboard();
    await pumpUntil(tester, find.byKey(const ValueKey('chordpro-editor')));
    expect(window.methods, contains('clipboard'));
    expect(w.library.list().single.source.kind, SourceKind.paste);
  });

  testWidgets('unknown runner methods are not swallowed', (tester) async {
    final window = FakeWindowChannel();
    await openWindow(tester, window: window);
    await expectLater(window.send('check'), throwsA(isA<MissingPluginException>()));
  });

  testWidgets('the app gone: the handler is removed', (tester) async {
    final window = FakeWindowChannel();
    await openWindow(tester, window: window);
    await tester.pumpWidget(const SizedBox());
    expect(window.hasHandler, isFalse);
  });
}
