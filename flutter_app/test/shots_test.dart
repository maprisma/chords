// Offscreen pictures of the window for the look check (MAPRISMA_SHOTS=<folder>), on a temporary
// HOME with demo songs; without MAPRISMA_SHOTS they only check that every state draws.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/home.dart';

import 'helpers.dart';
import 'page_shots.dart';

const demo = '''{title: Knockin' Demo}
{artist: Practice Band}
{key: G}
{tempo: 76}
{start_of_verse}
[G]Mama, take this [D]badge off of [Am]me
[G]I can't use it [D]any[C]more
{end_of_verse}
{start_of_chorus}
[G]Knock, knock, [D]knockin' on [Am]heaven's door
[G]Knock, knock, [D]knockin' on [C]heaven's door
{end_of_chorus}
''';

void main() {
  setUpAll(loadShotFonts);

  for (final (name, look) in [('dark', darkLook), ('light', lightLook)]) {
    testWidgets('shots: library, sheet, editor, practice, settings ($name)', (tester) async {
      late String id;
      final w = await openWindow(tester, look: look, before: (w) {
        id = addSheet(w, text: demo);
        final a = addAudioSong(w, title: 'Riff from a file');
        w.library.update(w.library.get(a)!.copyWith(tags: ['to learn'], favourite: true));
        addSheet(w, text: '{title: Wonderwall (AI)}\n{key: F#m}\n{capo: 2}\n[Em7]a [G]b [Dsus4]c [A7sus4]d\n');
      });
      await saveShot(tester, '$name-1-library');
      await tester.ensureVisible(find.byKey(ValueKey('song-$id')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('song-$id')));
      await tester.pumpAndSettle();
      await saveShot(tester, '$name-2-sheet');
      await tester.tap(find.byKey(const ValueKey('sheet-easy')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sheet-edit')));
      await tester.pumpAndSettle();
      await saveShot(tester, '$name-3-editor');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('practice-loop')));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump(const Duration(milliseconds: 4300));
      await tester.pump(const Duration(milliseconds: 120));
      await saveShot(tester, '$name-4-practice-pop');
      await tester.pump(const Duration(milliseconds: 900));
      await saveShot(tester, '$name-5-practice');
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      w.state(tester).home.currentState!.open(Section.settings);
      await tester.pumpAndSettle();
      await saveShot(tester, '$name-6-settings');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('shots: import running, narrow window', (tester) async {
    final w = await openWindow(tester, size: const Size(760, 700));
    await saveShot(tester, 'dark-7-narrow');
    final done = w.state(tester).model.importUrl('https://youtu.be/dQw4w9WgXcQ');
    await tester.pump(const Duration(milliseconds: 45));
    await saveShot(tester, 'dark-8-importing');
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    await done;
    w.state(tester).home.currentState!.open(Section.library);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('listen')));
    await tester.pump(const Duration(milliseconds: 3220));
    await tester.pump(const Duration(milliseconds: 200));
    await saveShot(tester, 'dark-9-listening');
    await tester.tap(find.byKey(const ValueKey('recording-cancel')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
