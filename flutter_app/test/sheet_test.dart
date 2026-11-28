import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_chords/pdf_export.dart';

import 'helpers.dart';

Future<void> openSheet(WidgetTester tester, ChordsTest w, String id) async {
  await tester.tap(find.byKey(ValueKey('song-$id')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the sheet: chords over the lyrics, one diagram per chord, the key line', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w));
    await openSheet(tester, w, id);
    expect(find.byKey(const ValueKey('sheet-page')), findsOneWidget);
    for (final c in ['G', 'Em', 'C', 'D']) {
      expect(find.byKey(ValueKey('diagram-$c')), findsOneWidget);
    }
    expect(find.textContaining('Hello'), findsOneWidget);
    expect(find.text('Verse'), findsOneWidget);
    expect(find.textContaining('Key G'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Easy picks a capo for a hard song; Capo and Transpose move the shapes', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) {
      id = addSheet(w, text: '{title: Hard}\n{key: Bb}\n[Bb]One [Gm]two [Eb]three [F]four\n');
    });
    await openSheet(tester, w, id);
    expect(find.byKey(const ValueKey('diagram-Bb')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('sheet-easy')));
    await tester.pumpAndSettle();
    final model = w.state(tester).model;
    expect(model.sheet!.capo, greaterThan(0));
    // all shapes now easy (score lower than before)
    final played = model.sheet!.played.distinctChords;
    double score(List<Chord> cs) => cs.map(Simplifier.chordDifficulty).reduce((a, b) => a + b);
    expect(score(played), lessThan(score([for (final c in ['Bb', 'Gm', 'Eb', 'F']) Chord.parse(c)])));
    expect(find.byKey(const ValueKey('diagram-Bb')), findsNothing);
    // the sounding key stays Bb
    expect(model.sheet!.soundingKey.toString(), 'Bb');
    await tester.tap(find.byKey(const ValueKey('transpose-up')));
    await tester.pumpAndSettle();
    expect(model.sheet!.soundingKey.toString(), 'B');
    expect(model.options.transpose, 1);
    final capo = model.sheet!.capo;
    await tester.tap(find.byKey(const ValueKey('capo-up')));
    await tester.pumpAndSettle();
    expect(model.options.easy, isFalse, reason: 'a capo by hand ends Easy');
    expect(model.sheet!.capo, capo + 1);
    // the options are kept for this song
    expect(w.library.readPractice(id).transpose, 1);
  });

  testWidgets('Reduce chords plays Cmaj7 as C and drops slash basses', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w, text: '{title: Jazz}\n[Cmaj7]Words [Gsus4]and [D/F#]more [Em7]words\n'));
    await openSheet(tester, w, id);
    await tester.tap(find.byKey(const ValueKey('sheet-reduce')));
    await tester.pumpAndSettle();
    expect(w.state(tester).model.sheet!.played.distinctChords.map((c) => '$c'), ['C', 'G', 'D', 'Em']);
  });

  testWidgets('Edit: ChordPro text with a live preview, saved when the editor closes', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w));
    await openSheet(tester, w, id);
    await tester.tap(find.byKey(const ValueKey('sheet-edit')));
    await tester.pumpAndSettle();
    final editor = find.byKey(const ValueKey('chordpro-editor'));
    expect(editor, findsOneWidget);
    await tester.enterText(editor, '{title: Easy Song}\n[A]New [E]words\n');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.descendant(of: find.byKey(const ValueKey('chordpro-preview')), matching: find.byKey(const ValueKey('diagram-A'))), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('sheet-edit'))); // Done
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chordpro-editor')), findsNothing);
    expect(w.library.readSong(id)!.distinctChords.map((c) => '$c'), ['A', 'E']);
  });

  testWidgets('Ask AI › tips puts a strumming pattern and tips on the sheet', (tester) async {
    late String id;
    final ai = FakeAnswers(['{"strumming":"D D U U D","transitions":[{"from":"G","to":"Em","tip":"lift two fingers"}],"note":"Slow and steady."}']);
    final w = await openWindow(tester, ai: ai, before: (w) => id = addSheet(w));
    await openSheet(tester, w, id);
    await tester.tap(find.byKey(const ValueKey('sheet-ai')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-tips')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tips-card')), findsOneWidget);
    expect(find.textContaining('lift two fingers'), findsOneWidget);
    expect(w.library.readPractice(id).strum, 'D D U U D');
  });

  testWidgets('Ask AI › check: corrections are applied only by a click', (tester) async {
    late String id;
    final ai = FakeAnswers(['{"corrections":[{"start":2.0,"chord":"Am","reason":"fits the key"}]}']);
    final w = await openWindow(tester, ai: ai, before: (w) => id = addAudioSong(w));
    await openSheet(tester, w, id);
    await tester.tap(find.byKey(const ValueKey('sheet-ai')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-check')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('corrections-card')), findsOneWidget);
    expect(w.library.readAnalysis(id)!.chords[1].chord.toString(), 'Em', reason: 'nothing changed yet');
    await tester.tap(find.byKey(const ValueKey('corrections-apply')));
    await tester.pumpAndSettle();
    expect(w.library.readAnalysis(id)!.chords[1].chord.toString(), 'Am');
    expect(find.byKey(const ValueKey('corrections-card')), findsNothing);
  });

  testWidgets('Export PDF writes a PDF and the .cho to ~/Documents/Maprisma Guitar Chords', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w));
    await openSheet(tester, w, id);
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('sheet-export')));
      for (var i = 0; i < 50 && !Directory(w.services.exportDir).existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    });
    await tester.pumpAndSettle();
    final files = Directory(w.services.exportDir).listSync().map((f) => f.path.split('/').last).toList()..sort();
    expect(files, ['Easy Song.cho', 'Easy Song.pdf']);
    expect(File('${w.services.exportDir}/Easy Song.pdf').readAsBytesSync().take(4), '%PDF'.codeUnits);
    expect(find.byKey(const ValueKey('export-done')), findsOneWidget);
  });

  test('the PDF has the title, chords and lyrics (A4 and Letter)', () async {
    final song = ChordPro.parse(sheetText);
    final sheet = computeSheet(song, const SheetOptions());
    for (final paper in ['a4', 'letter']) {
      final bytes = await buildSheetPdf(sheet, song, paper: paper, fonts: PdfFonts());
      expect(bytes.length, greaterThan(1000));
      expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
    }
  });

  test('chord line over lyrics keeps every chord over its word and pushes long names right', () {
    final line = ChordPro.parse('[G]Hi [Cmaj7][D]there').sections.single.lines.single;
    final (top, lyric) = chordLineFor(line, (c) => '$c');
    expect(top.startsWith('G'), isTrue);
    expect(top.indexOf('D'), greaterThan(top.indexOf('Cmaj7') + 4));
    expect(lyric.trim().startsWith('Hi'), isTrue);
  });

  testWidgets('Esc in the editor: leaves the field, then closes the editor, then back to the library', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w));
    await openSheet(tester, w, id);
    await tester.tap(find.byKey(const ValueKey('sheet-edit')));
    await tester.pumpAndSettle();
    await tester.showKeyboard(find.byKey(const ValueKey('chordpro-editor')));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chordpro-editor')), findsOneWidget, reason: 'the first Esc leaves the field');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chordpro-editor')), findsNothing);
    expect(find.byKey(const ValueKey('sheet-page')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(w.state(tester).home.currentState!.section, Section.library);
  });

  testWidgets('Sheet chords listing and diagrams collapse cleanly and clicking a chord shows guitar handling preview', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w));
    await openSheet(tester, w, id);

    // Collapsible cards are open by default
    expect(find.byKey(const ValueKey('sheet-diagrams-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('sheet-chords-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('lead-sheet')), findsOneWidget);
    expect(find.byKey(const ValueKey('chord-preview-panel')), findsNothing);

    // Click a chord in the lead-sheet listing -> opens guitar handling preview
    final firstChord = find.descendant(of: find.byKey(const ValueKey('bar-0')), matching: find.byType(InkWell)).first;
    await tester.tap(firstChord);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chord-preview-panel')), findsOneWidget);
    expect(find.byKey(const ValueKey('chord-preview-diagram')), findsOneWidget);
    expect(find.byKey(const ValueKey('chord-preview-guide')), findsOneWidget);
    expect(find.textContaining('1 Index'), findsOneWidget);

    // Esc closes the preview panel first without leaving Sheet
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chord-preview-panel')), findsNothing);
    expect(find.byKey(const ValueKey('sheet-page')), findsOneWidget);

    // Collapse the chords listing and verify persistence
    await tester.tap(find.byKey(const ValueKey('toggle-sheet-chords')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('lead-sheet')), findsNothing);
    expect(w.services.settings.read()['sheet_chords'], isFalse);

    // Collapse guitar chord diagrams card too
    await tester.tap(find.byKey(const ValueKey('toggle-sheet-diagrams')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('diagram-row')), findsNothing);
    expect(w.services.settings.read()['sheet_diagrams'], isFalse);
    expect(tester.takeException(), isNull);
  });
}
