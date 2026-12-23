import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_chords/notes_pdf.dart';
import 'package:maprisma_chords/pdf_export.dart';
import 'package:maprisma_chords/timeline_view.dart';

import 'helpers.dart';

/// The demo song (G Em C D, two seconds each, 120 BPM) with a detected melody: a solo from 8 to
/// 12 s (E4 open e, G4, a sustained A4, B4), a note before it, and a teacher talking 20–24 s.
AnalysisResult melodyAnalysis() => TestEngine.demoAnalysis().copyWith(
  melody: Melody(
    notes: [
      MelodyNote(start: 2.0, end: 2.4, midi: 64),
      MelodyNote(start: 8.0, end: 8.5, midi: 64),
      MelodyNote(start: 8.5, end: 9.0, midi: 67),
      MelodyNote(start: 9.0, end: 10.5, midi: 69),
      MelodyNote(start: 10.5, end: 11.0, midi: 71),
      // a note while talking: shown dimmed, never lit
      MelodyNote(start: 21.0, end: 21.5, midi: 60),
    ],
    sections: [
      MelodySection(start: 0, end: 8, kind: MelodySectionKind.rhythm),
      MelodySection(start: 8, end: 12, kind: MelodySectionKind.solo),
      MelodySection(start: 20, end: 24, kind: MelodySectionKind.speech),
    ],
  ),
);

Future<void> openTimeline(WidgetTester tester, ChordsTest w, String id) async {
  await w.state(tester).model.open(id);
  w.state(tester).home.currentState!.open(Section.practice);
  await tester.pumpAndSettle();
}

ChordsLanePainter chordsPainter(WidgetTester tester) => tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-chords'))).painter! as ChordsLanePainter;
SoloLanePainter soloPainter(WidgetTester tester) => tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-solo'))).painter! as SoloLanePainter;

void main() {
  testWidgets('Timeline is the default view; Big chord is kept per song', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    expect(find.byKey(const ValueKey('timeline-view')), findsOneWidget);
    expect(find.byKey(const ValueKey('current-chord')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('view-big')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('current-chord')), findsOneWidget);
    expect(find.byKey(const ValueKey('timeline-view')), findsNothing);
    expect(w.library.readPractice(id).view, PracticeView.big);
    // opened again: still Big chord
    await openTimeline(tester, w, id);
    expect(find.byKey(const ValueKey('current-chord')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('view-timeline')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('timeline-view')), findsOneWidget);
    expect(w.library.readPractice(id).view, PracticeView.timeline);
  });

  testWidgets('switching the view on a song not practised yet keeps the default speed', (tester) async {
    late String id;
    final w = await openWindow(
      tester,
      settings: {'default_speed': 75},
      before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()),
    );
    await openTimeline(tester, w, id);
    expect(w.state(tester).model.practice!.speed, .75);
    await tester.tap(find.byKey(const ValueKey('view-big')));
    await tester.pumpAndSettle();
    expect(w.library.readPractice(id).speed, .75);
    await openTimeline(tester, w, id);
    expect(w.state(tester).model.practice!.speed, .75);
  });

  testWidgets('the position lights the chord and the note under the play line; the next chord pulses', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final p = w.state(tester).model.practice!;
    // the tab: E4 on the open high e, then G4, A4, B4 in open position, and the note while talking
    expect((p.tab.first.string, p.tab.first.fret), (5, 0));
    expect(p.tab.length, 6);
    expect(p.inTalk, [false, false, false, false, false, true]);
    expect(p.solos.single.start, 8);
    expect(p.talks.single.start, 20);
    expect(p.spans.single.label, 'Solo');
    for (final n in p.tab) {
      expect(standardGuitarTuning[n.string] + n.fret, n.midi, reason: 'sounds as detected');
    }

    await p.seek(9.2);
    await tester.pump();
    expect(chordsPainter(tester).current, 4, reason: 'G from 8 to 10 s');
    expect(soloPainter(tester).current, 3, reason: 'the sustained A4 (9–10.5 s)');
    expect(chordsPainter(tester).pulse, isNull, reason: 'more than a beat before the change');
    await p.seek(9.7);
    await tester.pump();
    final pulse = chordsPainter(tester).pulse!;
    expect(pulse.index, 5);
    expect(pulse.amount, inInclusiveRange(0, 1));
    await p.seek(11.5);
    await tester.pump();
    expect(soloPainter(tester).current, -1, reason: 'no note sounds at 11.5 s');
    expect(chordsPainter(tester).current, 5);
  });

  testWidgets('zoom Live (0 s) / 2 / 4 / 8 / 16 s; dragging scrubs, a click jumps', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final m = w.state(tester).model;
    final p = m.practice!;
    expect(m.timelineSeconds, 8);
    expect(chordsPainter(tester).seconds, 8);
    await tester.tap(find.text('Live'));
    await tester.pumpAndSettle();
    expect(m.timelineSeconds, 0);
    expect(chordsPainter(tester).seconds, ChordsModel.liveWindowSeconds);
    await tester.tap(find.text('2 s'));
    await tester.pumpAndSettle();
    expect(m.timelineSeconds, 2);
    expect(chordsPainter(tester).seconds, 2);
    await tester.tap(find.text('4 s'));
    await tester.pumpAndSettle();
    expect(m.timelineSeconds, 4);
    expect(chordsPainter(tester).seconds, 4);
    expect(soloPainter(tester).seconds, 4);
    await tester.tap(find.text('16 s'));
    await tester.pumpAndSettle();
    expect(chordsPainter(tester).seconds, 16);
    expect(w.services.settings.read()['timeline_seconds'], 16);

    final width = tester.getSize(find.byKey(const ValueKey('timeline-chords'))).width;
    final perSecond = width / 16;
    // the music dragged to the left: later in the song
    await tester.timedDrag(find.byKey(const ValueKey('timeline-chords')), Offset(-perSecond * 4, 0), const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(p.position.value, closeTo(4, .3));
    await tester.timedDrag(find.byKey(const ValueKey('timeline-solo')), Offset(perSecond * 2, 0), const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(p.position.value, closeTo(2, .3));
    // a click right of the play line jumps ahead by that distance
    final box = tester.getRect(find.byKey(const ValueKey('timeline-chords')));
    await tester.tapAt(Offset(box.left + width * playLineAt + perSecond * 3, box.center.dy));
    await tester.pumpAndSettle();
    expect(p.position.value, closeTo(5, .2));
  });

  testWidgets('the A–B loop is shaded on both lanes', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final p = w.state(tester).model.practice!;
    final scheme = Theme.of(tester.element(find.byKey(const ValueKey('timeline-view')))).colorScheme;
    final shade = scheme.tertiary.withValues(alpha: .14);
    expect(tester.renderObject(find.byKey(const ValueKey('timeline-chords'))), isNot(paints..something((m, args) => m == #drawRect && (args[1] as Paint).color.toARGB32() == shade.toARGB32())));
    await p.seek(2.5);
    await p.markLoop();
    await p.seek(4.5);
    await p.markLoop();
    await p.seek(3);
    await tester.pumpAndSettle();
    expect((p.loopA, p.loopB), (2.0, 6.0));
    final size = tester.getSize(find.byKey(const ValueKey('timeline-chords')));
    final g = TimelineGeometry(size.width, w.state(tester).model.effectiveTimelineSeconds, 3);
    for (final lane in ['timeline-chords', 'timeline-solo']) {
      final h = tester.getSize(find.byKey(ValueKey(lane))).height;
      final top = lane == 'timeline-chords' ? chordsPainter(tester).rulerHeight() : 0.0;
      final want = Rect.fromLTRB(g.xOf(2), top, g.xOf(6), h);
      expect(
        tester.renderObject(find.byKey(ValueKey(lane))),
        paints..something((m, args) {
          if (m != #drawRect || (args[1] as Paint).color.toARGB32() != shade.toARGB32()) return false;
          final r = args[0] as Rect;
          return (r.left - want.left).abs() < .01 && (r.right - want.right).abs() < .01 && (r.top - want.top).abs() < .01 && (r.bottom - want.bottom).abs() < .01;
        }),
        reason: lane,
      );
    }
  });

  testWidgets('reduced motion: no pulsing, the lanes move a beat at a time', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();
    await openTimeline(tester, w, id);
    final p = w.state(tester).model.practice!;
    final state = tester.state<TimelineViewState>(find.byKey(const ValueKey('timeline-view')));
    expect(state.clock.reduced, isTrue);
    await p.seek(9.7);
    await tester.pump();
    expect(state.clock.t, 9.5, reason: 'snapped to the beat');
    expect(chordsPainter(tester).pulse!.amount, 1, reason: 'a steady mark, no pulse');
    await p.seek(9.9);
    await tester.pump();
    expect(chordsPainter(tester).pulse!.amount, 1);
    expect(state.clock.t, 9.5);
  });

  testWidgets('smooth: while playing the clock runs on between reports, without rebuilding the lanes', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final p = w.state(tester).model.practice!;
    final state = tester.state<TimelineViewState>(find.byKey(const ValueKey('timeline-view')));
    final painter = chordsPainter(tester);
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(p.playing, isTrue);
    expect(state.clock.t, greaterThan(0));
    expect(identical(chordsPainter(tester), painter) || chordsPainter(tester).clock == painter.clock, isTrue);
    final rebuilt = chordsPainter(tester);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(identical(chordsPainter(tester), rebuilt), isTrue, reason: 'frames repaint, the widgets stay');
    await tester.tap(find.byKey(const ValueKey('practice-play')));
    await tester.pumpAndSettle();
    expect(p.playing, isFalse);
  });

  testWidgets('no melody: “No solo detected”; a clock song labels the sheet’s sections', (tester) async {
    late String id, sheetId;
    final w = await openWindow(
      tester,
      before: (w) {
        id = addAudioSong(w);
        sheetId = addSheet(w, text: '{title: Parts}\n{tempo: 120}\n{start_of_verse}\n[G]a [C]b\n{end_of_verse}\n{start_of_chorus}\n[D]c\n{end_of_chorus}\n');
      },
    );
    await openTimeline(tester, w, id);
    expect(find.byKey(const ValueKey('no-solo')), findsOneWidget);
    expect(find.text('No solo detected'), findsOneWidget);
    await openTimeline(tester, w, sheetId);
    expect(find.text('No solo detected'), findsOneWidget);
    final p = w.state(tester).model.practice!;
    expect([for (final s in p.spans) (s.label, s.start, s.end)], [('Verse', 0.0, 4.0), ('Chorus', 4.0, 6.0)]);
  });

  testWidgets('narrow windows and 1.5× text: no overflow', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    for (final size in const [Size(1280, 860), Size(820, 600), Size(640, 480)]) {
      late String id;
      final w = await openWindow(
        tester,
        size: size,
        before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()),
      );
      expect(MediaQuery.textScalerOf(tester.element(find.byType(Scaffold).first)).scale(10), 15);
      await openTimeline(tester, w, id);
      expect(find.byKey(const ValueKey('timeline-view')), findsOneWidget, reason: '$size');
      expect(tester.takeException(), isNull, reason: '$size');
      await w.state(tester).model.practice!.seek(9.2);
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '$size');
    }
  });

  testWidgets('the sheet shows the solo as tab; it follows Transpose', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    final m = w.state(tester).model;
    await m.open(id);
    w.state(tester).home.currentState!.open(Section.sheet);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('solo-tabs')), findsOneWidget);
    expect(find.textContaining('Solo · 0:08–0:12'), findsOneWidget);
    String tab() => tester.widget<SelectableText>(find.byKey(const ValueKey('solo-tab-0'))).data!;
    final solo = m.analysis!.melody!;
    // the frets as the core maps the solo's notes (sounding pitch, standard tuning, no capo)
    List<int> frets(int transpose) => [for (final n in TabMapper.map(solo.notesIn(solo.soloSections.single), transpose: transpose, dropOutOfRange: true)) n.fret];
    List<int> shown() => [for (final x in RegExp(r'(?<=-)(\d+)(?=-)').allMatches(tab().split('\n').map((l) => l.substring(2)).join())) int.parse(x[0]!)]..sort();
    expect([for (final l in tab().split('\n').take(6)) l.substring(0, 2)], ['e|', 'B|', 'G|', 'D|', 'A|', 'E|'], reason: 'high e on top');
    expect(shown(), frets(0)..sort());
    final before = tab();
    m.setOptions(m.options.copyWith(transpose: 2));
    await tester.pumpAndSettle();
    expect(tab(), isNot(before));
    expect(shown(), frets(2)..sort(), reason: 'the tab follows Transpose');
  });

  testWidgets('a sheet without a melody has no tab', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w));
    await w.state(tester).model.open(id);
    w.state(tester).home.currentState!.open(Section.sheet);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('solo-tabs')), findsNothing);
  });

  test('the PDF has the solo tab under the chords', () async {
    final a = melodyAnalysis();
    final song = Simplifier.fromTimeline(a.chords, a.beats, downbeats: a.downbeats, title: 'Tab', tempo: 120);
    final sheet = computeSheet(song, const SheetOptions());
    final solos = soloTabs(a.melody, capo: 0, width: pdfTabWidth);
    expect(solos.single.lines.first, startsWith('e|-'));
    final bytes = await buildSheetPdf(sheet, song, fonts: PdfFonts(), solos: solos, compress: false);
    final raw = String.fromCharCodes(bytes);
    expect(raw, contains('(${solos.single.lines.first.replaceAll('|', '|')}'));
    expect(raw, contains('(E|-'));
    expect(raw, contains('Solo'));
    final none = String.fromCharCodes(await buildSheetPdf(sheet, song, fonts: PdfFonts(), compress: false));
    expect(none, isNot(contains('(e|-')));
  });

  test('tab staves stay together in the PDF', () {
    expect(tabStaves(['e|-1-|', 'B|---|', '', 'e|-2-|', 'B|---|', '']), [
      ['e|-1-|', 'B|---|'],
      ['e|-2-|', 'B|---|'],
    ]);
    expect(tabStaves(const []), isEmpty);
  });

  testWidgets('the exported .cho has the solo as a tab block', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    final m = w.state(tester).model;
    await m.open(id);
    final pdf = m.export([37, 80, 68, 70]);
    final cho = File(pdf.replaceAll(RegExp(r'\.pdf$'), '.cho')).readAsStringSync();
    expect(cho, contains('{start_of_tab: Solo}'));
    expect(cho, contains('e|-'));
    expect(cho, contains('B|-'));
    expect(cho, contains('{end_of_tab}'));
  });

  testWidgets('review 1.6.3 r2: PDF/ChordPro exports are new private files, never through links or FIFOs', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    final m = w.state(tester).model;
    await m.open(id);
    final dir = m.services.exportDir;
    final first = m.export([37, 80, 68, 70]);
    final stem = first.substring(0, first.length - 4);
    expect(File(first).statSync().mode & 0x1ff, 0x180);
    expect(File('$stem.cho').statSync().mode & 0x1ff, 0x180);
    expect(Directory(dir).statSync().mode & 0x1ff, 0x1c0);
    // (2): a symlink as .pdf, (3): a FIFO as .cho: both skipped, nothing written through them
    final victim = File('${w.dir.path}/victim.txt')..writeAsStringSync('keep');
    Link('$stem (2).pdf').createSync(victim.path);
    Process.runSync('mkfifo', ['$stem (3).cho']);
    final next = m.export([37, 80, 68, 70]);
    expect(next, '$stem (4).pdf');
    expect(File('$stem (4).cho').existsSync(), isTrue);
    expect(victim.readAsStringSync(), 'keep');
    expect(File(first).readAsBytesSync(), [37, 80, 68, 70]);
  });

  testWidgets('1.6.4: a ChordPro that cannot be written takes its new PDF with it', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    final m = w.state(tester).model;
    await m.open(id);
    debugFailWriteAfter = 16; // the 4-byte PDF fits, the ChordPro fails (disk full)
    try {
      expect(() => m.export([37, 80, 68, 70]), throwsA(isA<FileSystemException>()));
    } finally {
      debugFailWriteAfter = null;
    }
    final left = Directory(m.services.exportDir).listSync().map((e) => e.path.split('/').last).toList();
    expect(left.where((n) => n.endsWith('.pdf') || n.endsWith('.cho')), isEmpty);
  });

  testWidgets('1.6.5: an export folder others can change is refused with what to do', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    final m = w.state(tester).model;
    await m.open(id);
    final dir = Directory(m.services.exportDir)..createSync(recursive: true);
    Process.runSync('chmod', ['0775', dir.path]); // made by hand with umask 0002
    final notices = <String>[];
    final sub = m.notices.listen((n) => notices.add(n.text));
    addTearDown(sub.cancel);
    Object? error;
    try {
      m.export([37, 80, 68, 70]);
    } on Object catch (e) {
      error = e;
    }
    expect(error, isA<FileSystemException>());
    expect(exportFolderProblem(error!, dir.path), contains('chmod 700'));
    expect(exportFolderProblem(const FileSystemException('write', '/x', OSError('No space left on device', 28)), dir.path), isNull);
    m.exportRhythmPreset(builtInRhythmPresets.first);
    await tester.pump();
    expect(notices.last, contains('chmod 700'));
    expect(dir.listSync(), isEmpty); // nothing was written there
    Process.runSync('chmod', ['0700', dir.path]);
    expect(m.exportRhythmPreset(builtInRhythmPresets.first), isNotNull); // fixed: it works
  });

  test('1.6.5 r: the chmod hint shows ~ but gives a command with the full, single-quoted path', () {
    final home = Platform.environment['HOME']!;
    final under = '$home/Documents/It\'s \$HOME `x`';
    final msg = exportFolderProblem(FileSystemException('not a private folder of yours', under, const OSError('Permission denied', 13)), under)!;
    expect(msg, contains("~/Documents/It's \$HOME `x`")); // shown short
    final quoted = shellQuote(under);
    expect(quoted, "'$home/Documents/It'\\''s \$HOME `x`'");
    expect(msg, contains('chmod 700 $quoted'));
    // the command as given reaches exactly that path in a real shell: no ~, $ or ` expansion
    final echoed = Process.runSync('sh', ['-c', 'printf %s $quoted']).stdout as String;
    expect(echoed, under);
  });

  test('1.6.5 r: a group-writable folder is recognised without the English message text; chmod fixes it', () {
    final root = Directory.systemTemp.createTempSync('chords-export');
    addTearDown(() => root.deleteSync(recursive: true));
    final dir = Directory('${root.path}/Mike\'s \$exports')..createSync();
    Process.runSync('chmod', ['0775', dir.path]);
    // the kit's message as a German window shows it
    final e = FileSystemException('kein privater Ordner von dir', dir.path, const OSError('Permission denied', 13));
    final msg = exportFolderProblem(e, dir.path)!;
    expect(msg, contains('chmod 700 ${shellQuote(dir.path)}'));
    // other permission errors in a private folder are not this case
    Process.runSync('chmod', ['0700', dir.path]);
    final other = FileSystemException('open', dir.path, const OSError('Permission denied', 13));
    expect(exportFolderProblem(other, dir.path), isNull);
    Process.runSync('chmod', ['0775', dir.path]);
    // running the suggested command fixes the folder
    expect(Process.runSync('sh', ['-c', 'chmod 700 ${shellQuote(dir.path)}']).exitCode, 0);
    expect(dir.statSync().mode & 0x1ff, 0x1c0);
    expect(saveNotesPdf(dir.path, 'A – Guitar', [37]), endsWith('.pdf'));
  });

  testWidgets('--song <id> opens a library song (with --page practice: Practice), at its saved loop', (tester) async {
    late String id;
    final w = await openWindow(
      tester,
      before: (w) {
        id = addAudioSong(w, analysis: melodyAnalysis());
        w.library.writePractice(id, const PracticeState(loopStart: 8, loopEnd: 12));
      },
    );
    w.state(tester).openWords(['--page', 'practice', '--song', id]);
    await tester.pumpAndSettle();
    expect(w.state(tester).home.currentState!.section, Section.practice);
    expect(find.byKey(const ValueKey('timeline-view')), findsOneWidget);
    expect(w.state(tester).model.practice!.position.value, 8, reason: 'starts at the loop’s A');
    // an unknown id does nothing
    w.state(tester).openWords(['--song', 'nope']);
    await tester.pumpAndSettle();
    expect(w.state(tester).model.currentId, id);
  });

  testWidgets('the solo lane follows Capo, Transpose and Easy: frets + capo give the recorded pitch + transpose', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final m = w.state(tester).model;
    final recorded = {for (final n in m.analysis!.melody!.notes) n.start: n.midi};
    for (final o in [const SheetOptions(capo: 2), const SheetOptions(transpose: 3), const SheetOptions(transpose: -2, capo: 1), const SheetOptions(easy: true, transpose: 1)]) {
      m.setOptions(o);
      await tester.pumpAndSettle();
      final p = m.practice!, capo = m.sheet!.capo;
      expect(p.tab, isNotEmpty, reason: '$o');
      for (final n in p.tab) {
        expect(standardGuitarTuning[n.string] + capo + n.fret, recorded[n.start]! + o.transpose, reason: '${o.transpose}/${o.capo}/${o.easy} at ${n.start}');
      }
    }
  });

  group('review 1', () {
    testWidgets('1: applying the AI’s chord corrections keeps the melody', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
      await openTimeline(tester, w, id);
      final m = w.state(tester).model;
      m.corrections = CheckDetectionResult(
        corrections: [DetectionCorrection(start: 2.0, chord: Chord.parse('Am'), reason: '')],
      );
      m.applyCorrections();
      await tester.pumpAndSettle();
      expect(w.library.readAnalysis(id)!.chords[1].chord.toString(), 'Am');
      expect(w.library.readAnalysis(id)!.melody, melodyAnalysis().melody);
      expect(m.analysis!.melody, melodyAnalysis().melody);
      expect(m.practice!.tab, isNotEmpty);
    });

    test('2: the lanes never ask for more height than there is', () {
      for (final scale in [1.0, 1.5, 2.0, 3.0]) {
        final scaler = TextScaler.linear(scale);
        for (var h = 100.0; h <= 1000; h += 0.5) {
          final (chords, solo, fits) = TimelineViewState.laneHeights(h, scaler);
          expect(solo, greaterThanOrEqualTo(SoloLanePainter.minHeight(scaler) - 1e-9));
          if (fits) expect(chords + solo + scaler.scale(14) * 1.6 * 2 + 8, lessThanOrEqualTo(h + 1e-9), reason: '$h × $scale');
        }
      }
    });

    testWidgets('2: 1280×860 at 2× text: no overflow', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      late String id;
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
      await openTimeline(tester, w, id);
      expect(tester.takeException(), isNull);
    });

    testWidgets('3: a scrub still on its way doesn’t move the next song; a closed song’s player does nothing', (tester) async {
      late String a, b;
      final w = await openWindow(
        tester,
        before: (w) {
          a = addAudioSong(w, title: 'A', analysis: melodyAnalysis());
          b = addAudioSong(w, title: 'B', analysis: melodyAnalysis());
        },
      );
      await openTimeline(tester, w, a);
      final m = w.state(tester).model;
      // play once so the engine holds A's audio, then a slow engine
      await tester.tap(find.byKey(const ValueKey('practice-play')));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.byKey(const ValueKey('practice-play')));
      await tester.pumpAndSettle();
      w.engine.seekDelay = const Duration(milliseconds: 300);
      final old = m.practice!;
      final g = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('timeline-chords'))));
      for (var i = 0; i < 6; i++) {
        await g.moveBy(const Offset(-40, 0));
        await tester.pump(const Duration(milliseconds: 10));
      }
      await g.up();
      await m.open(b);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pump();
      final now = m.practice!;
      expect(now, isNot(old));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(now.position.value, 0, reason: 'B stays where it starts');
      // the old player is disposed: its controls do nothing and throw nothing
      await old.seek(3);
      await old.play();
      await old.step(1);
      await old.setSpeed(.5);
      await old.markLoop();
      await old.clearLoop();
      await old.pause();
      expect(tester.takeException(), isNull);
      // and scrubbing works again on B
      w.engine.seekDelay = Duration.zero;
      await tester.timedDrag(find.byKey(const ValueKey('timeline-chords')), const Offset(-100, 0), const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(now.position.value, greaterThan(0));
    });

    testWidgets('4: --song while an import runs is refused; it keeps the open song and page', (tester) async {
      late String a, b;
      final engine = TestEngine(analysis: melodyAnalysis(), loadSteps: 10, stepTime: const Duration(milliseconds: 100));
      final w = await openWindow(
        tester,
        engine: engine,
        before: (w) {
          a = addAudioSong(w, title: 'A', analysis: melodyAnalysis());
          b = addAudioSong(w, title: 'B', analysis: melodyAnalysis());
        },
      );
      await openTimeline(tester, w, a);
      final m = w.state(tester).model;
      final file = File('${w.dir.path}/new.wav')..writeAsBytesSync(List.filled(64, 1));
      unawaited(m.importFile(file.path));
      await tester.pump(const Duration(milliseconds: 50));
      expect(m.busy, isTrue);
      w.state(tester).openWords(['--page', 'sheet', '--song', b]);
      await tester.pump();
      expect(m.currentId, a);
      expect(w.state(tester).home.currentState!.section, Section.practice);
      expect(find.text('An import is running; wait for it or cancel it.'), findsOneWidget);
      await m.cancelImport();
      await tester.pumpAndSettle();
      // not busy: --song opens it on the page asked for
      w.state(tester).openWords(['--page', 'practice', '--song', b]);
      await tester.pumpAndSettle();
      expect(m.currentId, b);
      expect(w.state(tester).home.currentState!.section, Section.practice);
    });

    testWidgets('5: narrow windows and large text: the controls wrap, nothing overflows', (tester) async {
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      for (final (size, scale) in const [(Size(480, 480), 1.0), (Size(480, 760), 1.5), (Size(560, 480), 1.5), (Size(640, 480), 2.0), (Size(700, 420), 1.5)]) {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        late String id;
        final w = await openWindow(
          tester,
          size: size,
          before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()),
        );
        await openTimeline(tester, w, id);
        expect(tester.takeException(), isNull, reason: '$size × $scale');
        expect(find.byKey(const ValueKey('practice-view')), findsOneWidget);
      }
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });

    testWidgets('6: chips on the top and bottom strings stay inside the lane', (tester) async {
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      for (final scale in [1.0, 1.5, 2.0]) {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        late String id;
        final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
        await openTimeline(tester, w, id);
        final painter = soloPainter(tester);
        for (final h in [SoloLanePainter.minHeight(painter.scaler), 160.0, 300.0]) {
          final size = Size(800, h);
          final chip = painter.chipHeight(size);
          expect(painter.stringY(5, size) - chip / 2, greaterThanOrEqualTo(0), reason: 'e at $h × $scale');
          expect(painter.stringY(0, size) + chip / 2, lessThanOrEqualTo(h), reason: 'E at $h × $scale');
        }
      }
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });

    testWidgets('7a: reduced motion: ½× moves the shown beat at once', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await openTimeline(tester, w, id);
      final m = w.state(tester).model, p = m.practice!;
      final state = tester.state<TimelineViewState>(find.byKey(const ValueKey('timeline-view')));
      await p.seek(9.7);
      await tester.pump();
      expect(state.clock.t, 9.5);
      m.setTempoFactor(.5);
      await tester.pump();
      expect(state.clock.t, p.beats[p.beatAt(9.7)]);
      expect(state.clock.t, 9.0);
    });

    testWidgets('7b/c: a slower speed doesn’t jump back; what is lit is what is under the play line', (tester) async {
      late String id;
      // position reports only every 200 ms: the lanes run on between them
      final engine = TestEngine(analysis: melodyAnalysis(), tick: const Duration(milliseconds: 400));
      final w = await openWindow(
        tester,
        engine: engine,
        before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()),
      );
      await openTimeline(tester, w, id);
      final p = w.state(tester).model.practice!;
      final state = tester.state<TimelineViewState>(find.byKey(const ValueKey('timeline-view')));
      await p.seek(7.9);
      await tester.tap(find.byKey(const ValueKey('practice-play')));
      await tester.pump();
      for (var i = 0; i < 16; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final t = state.clock.t;
      expect(t, greaterThan(state.clock.now), reason: 'ahead of the last report');
      expect(chordsPainter(tester).current, p.indexAt(t));
      expect(soloPainter(tester).current, p.noteAt(t));
      expect(t, greaterThan(8.0));
      expect(chordsPainter(tester).current, 4, reason: 'G starts at 8 s; the last report said 7.9');
      unawaited(p.setSpeed(.5));
      await tester.pump(const Duration(milliseconds: 16));
      expect(state.clock.t, greaterThanOrEqualTo(t));
      await tester.tap(find.byKey(const ValueKey('practice-play')));
      await tester.pumpAndSettle();
    });

    testWidgets('8: the .cho is the core’s export with the sheet’s transpose and capo', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
      final m = w.state(tester).model;
      await m.open(id);
      m.setOptions(const SheetOptions(transpose: 2, capo: 1));
      final pdf = m.export([37, 80, 68, 70]);
      final cho = File(pdf.replaceAll(RegExp(r'\.pdf$'), '.cho')).readAsStringSync();
      final s = m.sheet!;
      expect(cho, ChordPro.write(s.played, melody: m.analysis!.melody, melodyTranspose: 2, capo: s.capo, barStarts: m.analysis!.downbeats));
      expect(cho, contains('{start_of_tab'));
    });

    testWidgets('9: the solo label follows the language', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
      await openTimeline(tester, w, id);
      final p = w.state(tester).model.practice!;
      expect(p.spans.single.label, 'Solo');
      addTearDown(() => configureLanguage('en'));
      configureLanguage('it');
      expect(p.spans.single.label, 'Assolo');
      configureLanguage('fr');
      expect(tr('Talking'), 'Parlé');
      configureLanguage('en');
    });
  });

  group('review 2', () {
    testWidgets('1: a tap on the next song while the last song’s seek is on its way still seeks', (tester) async {
      late String a, b;
      final w = await openWindow(
        tester,
        before: (w) {
          a = addAudioSong(w, title: 'A', analysis: melodyAnalysis());
          b = addAudioSong(w, title: 'B', analysis: melodyAnalysis());
        },
      );
      await openTimeline(tester, w, a);
      final m = w.state(tester).model;
      await tester.tap(find.byKey(const ValueKey('practice-play')));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.byKey(const ValueKey('practice-play')));
      await tester.pumpAndSettle();
      w.engine.seekDelay = const Duration(milliseconds: 300);
      Rect lane() => tester.getRect(find.byKey(const ValueKey('timeline-chords')));
      await tester.tapAt(Offset(lane().left + lane().width * .7, lane().center.dy));
      await tester.pump(const Duration(milliseconds: 50));
      await m.open(b);
      await tester.pump();
      final pb = m.practice!;
      await tester.tapAt(Offset(lane().left + lane().width * .7, lane().center.dy));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      // 70 % of the width, the play line at 30 %: 0.4 × effectiveTimelineSeconds on
      expect(pb.position.value, closeTo(0.4 * m.effectiveTimelineSeconds, .05));
    });

    testWidgets('2: reduced motion: a note starting inside a beat lights at once', (tester) async {
      late String id;
      final a = melodyAnalysis().copyWith(
        melody: Melody(
          notes: [MelodyNote(start: 8.2, end: 8.45, midi: 64), MelodyNote(start: 9.0, end: 10.0, midi: 69)],
          sections: [MelodySection(start: 8, end: 12, kind: MelodySectionKind.solo)],
        ),
      );
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: a));
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await openTimeline(tester, w, id);
      final p = w.state(tester).model.practice!;
      final state = tester.state<TimelineViewState>(find.byKey(const ValueKey('timeline-view')));
      p.enginePosition(8.0, true);
      await tester.pump();
      var repaints = 0;
      state.clock.addListener(() => repaints++);
      p.enginePosition(8.1, true);
      await tester.pump();
      expect(repaints, 0, reason: 'nothing changed: no repaint');
      p.enginePosition(8.3, true);
      await tester.pump();
      expect(state.clock.t, 8.0, reason: 'the lanes stay on the beat');
      expect(soloPainter(tester).current, 0);
      expect(repaints, 1, reason: 'the note lit: the lane repaints');
      p.enginePosition(8.46, true);
      await tester.pump();
      expect(soloPainter(tester).current, -1);
      expect(repaints, 2, reason: 'the note ended: repaint again');
      p.enginePosition(8.46, false);
      await tester.pump();
    });

    testWidgets('3: a speed change while waiting at B doesn’t run past B', (tester) async {
      late String id;
      final engine = _SilentPlayEngine();
      final w = await openWindow(
        tester,
        engine: engine,
        before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()),
      );
      await openTimeline(tester, w, id);
      final p = w.state(tester).model.practice!;
      final state = tester.state<TimelineViewState>(find.byKey(const ValueKey('timeline-view')));
      p.loopA = 8.0;
      p.loopB = 12.0;
      p.position.value = 11.95;
      await tester.pump();
      unawaited(p.play());
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(state.clock.t, 12.0, reason: 'waiting at B');
      unawaited(p.setSpeed(.5));
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(state.clock.t, lessThanOrEqualTo(12.0));
      unawaited(p.pause());
      await tester.pumpAndSettle();
    });
  });

  testWidgets('a note while someone talks is drawn dimmed, not dropped, and never lit', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    final p = w.state(tester).model.practice!;
    final talk = p.tab.indexWhere((n) => n.start == 21.0);
    expect(talk, isNonNegative, reason: 'kept in the solo lane');
    expect(p.inTalk[talk], isTrue);
    await p.seek(21.2);
    await tester.pump();
    expect(p.noteAt(21.2), -1);
    expect(soloPainter(tester).current, -1, reason: 'not lit under the play line');
    final scheme = Theme.of(tester.element(find.byKey(const ValueKey('timeline-view')))).colorScheme;
    final dim = SoloLanePainter.talkChip(scheme).toARGB32();
    bool fill(Object? paint, int argb) => paint is Paint && paint.style == PaintingStyle.fill && paint.color.toARGB32() == argb;
    final lane = tester.renderObject(find.byKey(const ValueKey('timeline-solo')));
    expect(lane, paints..something((m, args) => m == #drawRRect && fill(args[1], dim)), reason: 'its chip is dimmed');
    expect(lane, isNot(paints..something((m, args) => m == #drawRRect && fill(args[1], scheme.primary.toARGB32()))), reason: 'no lit chip');
  });

  testWidgets('Timeline shows live guitar chord dock (current + next diagrams) and updates on seek', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()));
    await openTimeline(tester, w, id);
    expect(find.byKey(const ValueKey('timeline-guitar-dock')), findsOneWidget);
    expect(find.byKey(const ValueKey('timeline-guitar-current')), findsOneWidget);
    expect(find.byKey(const ValueKey('timeline-guitar-next')), findsOneWidget);
    // At t=0: G is current, Em is next
    expect(find.descendant(of: find.byKey(const ValueKey('timeline-guitar-current')), matching: find.text('G')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const ValueKey('timeline-guitar-next')), matching: find.text('Em')), findsOneWidget);
    // Seek to 2.2 s -> Em is current, C is next
    await w.state(tester).model.practice!.seek(2.2);
    await tester.pump();
    expect(find.descendant(of: find.byKey(const ValueKey('timeline-guitar-current')), matching: find.text('Em')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const ValueKey('timeline-guitar-next')), matching: find.text('C')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Audio channels on the right sidebar mute and unmute instruments cleanly', (tester) async {
    late String id;
    final multiAnalysis = AnalysisResult(
      key: DetectedKey(key: MusicalKey.parse('Em'), confidence: 0.9),
      tempoBpm: 120,
      beats: [for (var i = 0; i < 32; i++) i * 0.5],
      downbeats: [for (var i = 0; i < 32; i += 4) i * 0.5],
      chords: [TimedChord(start: 0, end: 16, chord: Chord.parse('Em'), confidence: 0.9)],
      melody: Melody(
        version: 5,
        instruments: const ['guitar', 'violin'],
        notes: [
          MelodyNote(start: 1.0, end: 1.5, midi: 52, instrument: 'guitar'),
          MelodyNote(start: 2.0, end: 2.5, midi: 67, instrument: 'violin'),
        ],
        sections: [MelodySection(start: 0, end: 16, kind: MelodySectionKind.solo, instrument: 'violin')],
      ),
      band: BandAnalysis(
        isBand: true,
        instruments: const ['chords', 'solo', 'bass', 'drums'],
        bass: [BassNote(start: 0.0, end: 1.0, midi: 40, confidence: 0.9)],
        drums: [DrumHit(time: 0.5, kind: DrumKind.kick, velocity: 0.9)],
      ),
    );
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, analysis: multiAnalysis));
    await openTimeline(tester, w, id);

    expect(find.byKey(const ValueKey('timeline-audio-channels')), findsOneWidget);
    expect(find.byKey(const ValueKey('mute-channel-guitar')), findsOneWidget);
    expect(find.byKey(const ValueKey('mute-channel-violin')), findsOneWidget);
    expect(find.byKey(const ValueKey('mute-channel-bass')), findsOneWidget);
    expect(find.byKey(const ValueKey('mute-channel-drums')), findsOneWidget);
    expect(find.byKey(const ValueKey('unmute-all-channels')), findsNothing);

    // Mute violin -> engine receives ['violin'] and Unmute all appears.
    await tester.ensureVisible(find.byKey(const ValueKey('mute-channel-violin')));
    await tester.tap(find.byKey(const ValueKey('mute-channel-violin')));
    await tester.pumpAndSettle();
    expect(w.engine.mutedChannels, ['violin']);
    expect(find.byKey(const ValueKey('unmute-all-channels')), findsOneWidget);

    // Mute drums as well -> engine receives ['drums', 'violin'].
    await tester.ensureVisible(find.byKey(const ValueKey('mute-channel-drums')));
    await tester.tap(find.byKey(const ValueKey('mute-channel-drums')));
    await tester.pumpAndSettle();
    expect(w.engine.mutedChannels, ['drums', 'violin']);

    // Engine failure rolls back UI state instead of lying.
    w.engine.failSetMix = true;
    await tester.ensureVisible(find.byKey(const ValueKey('mute-channel-bass')));
    await tester.tap(find.byKey(const ValueKey('mute-channel-bass')));
    await tester.pumpAndSettle();
    expect(w.state(tester).model.isChannelMuted('bass'), isFalse);
    w.engine.failSetMix = false;

    // Unmute all -> engine receives [] and Unmute all disappears.
    await tester.ensureVisible(find.byKey(const ValueKey('unmute-all-channels')));
    await tester.tap(find.byKey(const ValueKey('unmute-all-channels')));
    await tester.pumpAndSettle();
    expect(w.engine.mutedChannels, isEmpty);
    expect(find.byKey(const ValueKey('unmute-all-channels')), findsNothing);
  });

  testWidgets('Selected or All instruments show related timelines in a scrollable section', (tester) async {
    late String id;
    final multi = AnalysisResult(
      key: DetectedKey(key: MusicalKey.parse('C'), confidence: 0.9),
      tempoBpm: 112,
      beats: [for (var i = 0; i < 16; i++) i * 0.5],
      downbeats: [for (var i = 0; i < 16; i += 4) i * 0.5],
      chords: [
        TimedChord(start: 0, end: 4, chord: Chord.parse('C'), confidence: 0.9),
        TimedChord(start: 4, end: 8, chord: Chord.parse('G'), confidence: 0.9),
      ],
      melody: Melody(
        version: 5,
        instruments: const ['guitar', 'violin', 'keys'],
        notes: [
          MelodyNote(start: 0.0, end: 1.0, midi: 64, velocity: 0.9, instrument: 'guitar'),
          MelodyNote(start: 1.0, end: 2.0, midi: 67, velocity: 0.9, instrument: 'guitar'),
          MelodyNote(start: 0.0, end: 1.2, midi: 76, velocity: 0.9, instrument: 'violin'),
          MelodyNote(start: 2.0, end: 3.0, midi: 79, velocity: 0.9, instrument: 'violin'),
          MelodyNote(start: 0.5, end: 1.5, midi: 60, velocity: 0.85, instrument: 'keys'),
          MelodyNote(start: 2.5, end: 3.5, midi: 62, velocity: 0.85, instrument: 'keys'),
        ],
      ),
      band: BandAnalysis(
        isBand: true,
        instruments: const ['chords', 'solo', 'bass', 'drums'],
        bass: [
          BassNote(start: 0.0, end: 1.0, midi: 36, velocity: 0.9),
          BassNote(start: 1.0, end: 2.0, midi: 43, velocity: 0.9),
        ],
        drums: [
          DrumHit(time: 0.0, kind: DrumKind.kick),
          DrumHit(time: 0.5, kind: DrumKind.snare),
        ],
      ),
    );
    final w = await openWindow(
      tester,
      size: const Size(1200, 680),
      before: (w) => id = addAudioSong(w, title: 'Full Ensemble', analysis: multi),
    );
    await w.state(tester).model.open(id);
    w.state(tester).home.currentState!.open(Section.practice);
    await tester.pumpAndSettle();

    // Default All: dedicated related timelines for Guitar, Violin, Keys, plus Bass & Drums cards, inside a scrollable viewport.
    expect(find.byKey(const ValueKey('card-inst-guitar')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-inst-violin')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-inst-keys')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-bass')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-drums')), findsOneWidget);
    expect(find.byKey(const ValueKey('timeline-scroll')), findsOneWidget);

    // Scroll down to verify the lane section scrolls while BOTH the right sidebar AND fixed bottom play line stay pinned!
    final beforeScrollY = tester.getTopLeft(find.byKey(const ValueKey('card-drums'))).dy;
    final dockYBefore = tester.getTopLeft(find.byKey(const ValueKey('timeline-guitar-dock'))).dy;
    final playYBefore = tester.getCenter(find.byKey(const ValueKey('practice-play'))).dy;
    final seekYBefore = tester.getCenter(find.byKey(const ValueKey('practice-seek'))).dy;
    expect((playYBefore - seekYBefore).abs(), lessThan(20));

    await tester.drag(find.byKey(const ValueKey('timeline-scroll')), const Offset(0, -300));
    await tester.pumpAndSettle();
    final afterScrollY = tester.getTopLeft(find.byKey(const ValueKey('card-drums'))).dy;
    final dockYAfter = tester.getTopLeft(find.byKey(const ValueKey('timeline-guitar-dock'))).dy;
    final playYAfter = tester.getCenter(find.byKey(const ValueKey('practice-play'))).dy;
    expect(afterScrollY, lessThan(beforeScrollY));
    expect(dockYAfter, closeTo(dockYBefore, 1.0));
    expect(playYAfter, closeTo(playYBefore, 1.0));

    // Select Violin -> shows Violin timeline only (hides Guitar, Keys, Bass, Drums).
    await tester.ensureVisible(find.byKey(const ValueKey('filter-inst-violin')));
    await tester.tap(find.byKey(const ValueKey('filter-inst-violin')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('card-inst-violin')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-inst-guitar')), findsNothing);
    expect(find.byKey(const ValueKey('card-inst-keys')), findsNothing);
    expect(find.byKey(const ValueKey('card-bass')), findsNothing);
    expect(find.byKey(const ValueKey('card-drums')), findsNothing);

    // Add Drums via multi-select -> shows Violin AND automatically opens Drums timeline & persists setting!
    await tester.ensureVisible(find.byKey(const ValueKey('filter-inst-drums')));
    await tester.tap(find.byKey(const ValueKey('filter-inst-drums')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('card-inst-violin')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-drums')), findsOneWidget);
    expect(find.byKey(const ValueKey('timeline-drums')), findsOneWidget);
    expect(tester.getSize(find.byKey(const ValueKey('timeline-drums'))).height, greaterThan(40));
    expect(w.services.settings.read()['timeline_drums'], isTrue);

    // Deselect Violin so ONLY Drums is selected -> Notation stays on 'all' (never empty 'drums').
    await tester.ensureVisible(find.byKey(const ValueKey('filter-inst-violin')));
    await tester.tap(find.byKey(const ValueKey('filter-inst-violin')));
    await tester.pumpAndSettle();
    expect(w.state(tester).model.soloInstrument, 'drums');
    expect(w.state(tester).model.effectiveNotationInstrument, 'all');

    // Tap All -> restores all 5 instrument cards and scrollable lanes.
    await tester.ensureVisible(find.byKey(const ValueKey('filter-inst-all')));
    await tester.tap(find.byKey(const ValueKey('filter-inst-all')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('card-inst-guitar')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-inst-violin')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-inst-keys')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-bass')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-drums')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Guitar + Drums song shows dedicated Guitar & Drums lanes and filters cleanly', (tester) async {
    late String id;
    final duo = AnalysisResult(
      key: DetectedKey(key: MusicalKey.parse('G'), confidence: 0.9),
      tempoBpm: 120,
      beats: [for (var i = 0; i < 16; i++) i * 0.5],
      downbeats: [for (var i = 0; i < 16; i += 4) i * 0.5],
      chords: [TimedChord(start: 0, end: 8, chord: Chord.parse('G'), confidence: 0.9)],
      melody: Melody(
        version: 5,
        instruments: const ['guitar'],
        notes: [
          MelodyNote(start: 0.0, end: 1.0, midi: 55, velocity: 0.9, instrument: 'guitar'),
          MelodyNote(start: 1.0, end: 2.0, midi: 59, velocity: 0.9, instrument: 'guitar'),
        ],
      ),
      band: BandAnalysis(
        isBand: true,
        instruments: const ['chords', 'solo', 'drums'],
        drums: [
          DrumHit(time: 0.0, kind: DrumKind.kick),
          DrumHit(time: 0.5, kind: DrumKind.snare),
        ],
      ),
    );
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w, title: 'Guitar Duo', analysis: duo));
    await openTimeline(tester, w, id);

    expect(find.byKey(const ValueKey('card-inst-guitar')), findsOneWidget);
    expect(find.byKey(const ValueKey('card-drums')), findsOneWidget);
    expect(find.byKey(const ValueKey('filter-inst-guitar')), findsOneWidget);
    expect(find.byKey(const ValueKey('filter-inst-drums')), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('filter-inst-drums')));
    await tester.tap(find.byKey(const ValueKey('filter-inst-drums')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('card-inst-guitar')), findsNothing);
    expect(find.byKey(const ValueKey('timeline-drums')), findsOneWidget);
    expect(w.state(tester).model.effectiveNotationInstrument, 'all');
    expect(tester.takeException(), isNull);
  });

  testWidgets('Chords timeline lane switches between Guitar and Piano, and lanes reorder by drag-and-drop', (tester) async {
    late String id;
    final w = await openWindow(
      tester,
      settings: const {'timeline_beat': false, 'timeline_griffe': false},
      before: (w) => id = addAudioSong(w, analysis: melodyAnalysis()),
    );
    await openTimeline(tester, w, id);

    // 1. First Chords lane header has Guitar/Piano toggle synced with ChordsLanePainter & model.
    expect(find.byKey(const ValueKey('chords-lane-mode')), findsOneWidget);
    var chordsPainter = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-chords'))).painter! as ChordsLanePainter;
    expect(chordsPainter.chordMode, 'guitar');

    await tester.tap(find.byKey(const ValueKey('chords-lane-mode-piano')));
    await tester.pumpAndSettle();
    chordsPainter = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-chords'))).painter! as ChordsLanePainter;
    expect(chordsPainter.chordMode, 'piano');
    expect(w.state(tester).model.chordDiagramMode, 'piano');
    expect(w.services.settings.read()['chord_mode'], 'piano');

    await tester.tap(find.byKey(const ValueKey('chords-lane-mode-guitar')));
    await tester.pumpAndSettle();
    chordsPainter = tester.widget<CustomPaint>(find.byKey(const ValueKey('timeline-chords'))).painter! as ChordsLanePainter;
    expect(chordsPainter.chordMode, 'guitar');

    // 2. Drag Notation lane handle onto Chords card -> Notation moves above Chords and persists in settings.
    final chordsTopBefore = tester.getTopLeft(find.byKey(const ValueKey('card-chords'))).dy;
    final notationTopBefore = tester.getTopLeft(find.byKey(const ValueKey('card-notation'))).dy;
    expect(chordsTopBefore, lessThan(notationTopBefore));

    final handleCenter = tester.getCenter(find.byKey(const ValueKey('drag-lane-notation')));
    final targetCenter = tester.getCenter(find.byKey(const ValueKey('card-chords')));
    final gesture = await tester.startGesture(handleCenter);
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.moveTo(targetCenter);
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.up();
    await tester.pumpAndSettle();

    final chordsTopAfter = tester.getTopLeft(find.byKey(const ValueKey('card-chords'))).dy;
    final notationTopAfter = tester.getTopLeft(find.byKey(const ValueKey('card-notation'))).dy;
    expect(notationTopAfter, lessThan(chordsTopAfter));
    expect((w.services.settings.read()['timeline_lane_order'] as List).first, 'notation');
    expect(tester.takeException(), isNull);
  });

  testWidgets('split cards share identical height and interval bar aligns with right sidebar width', (tester) async {
    final dualAnalysis = AnalysisResult(
      key: DetectedKey(key: MusicalKey.parse('Em'), confidence: .9),
      tempoBpm: 120,
      beats: [for (var i = 0; i < 64; i++) i * .5],
      downbeats: [for (var i = 0; i < 16; i++) i * 2.0],
      chords: [for (var i = 0; i < 16; i++) TimedChord(start: i * 2.0, end: i * 2.0 + 2, chord: Chord.parse('Em'))],
      melody: Melody(
        notes: [
          for (var i = 0; i < 12; i++)
            MelodyNote(start: i * 0.5, end: i * 0.5 + 0.4, midi: 64 + (i % 5), instrument: i.isEven ? 'guitar1' : 'guitar2'),
        ],
        sections: [MelodySection(start: 0, end: 8, kind: MelodySectionKind.solo, instrument: 'guitar1')],
        instruments: const ['guitar1', 'guitar2'],
        version: ChordsModel.currentMelodyVersion,
        capture: 'max',
      ),
      band: BandAnalysis.empty,
    );
    late String id;
    final w = await openWindow(
      tester,
      size: const Size(1440, 860),
      settings: const {'timeline_beat': false, 'timeline_griffe': false},
      before: (w) => id = addAudioSong(w, title: 'Dual Guitar', analysis: dualAnalysis),
    );
    await openTimeline(tester, w, id);
    w.state(tester).model.setTimelineSplit(true);
    await tester.pumpAndSettle();

    final chordsRect = tester.getRect(find.byKey(const ValueKey('card-chords')));
    final g1Rect = tester.getRect(find.byKey(const ValueKey('card-inst-guitar1')));
    final g2Rect = tester.getRect(find.byKey(const ValueKey('card-inst-guitar2')));
    final notationRect = tester.getRect(find.byKey(const ValueKey('card-notation')));
    expect(g1Rect.height, closeTo(chordsRect.height, 0.5));
    expect(g2Rect.height, closeTo(chordsRect.height, 0.5));
    expect(notationRect.height, closeTo(chordsRect.height, 0.5));
    expect(g2Rect.top, closeTo(chordsRect.top, 0.5));
    expect(notationRect.bottom, closeTo(g1Rect.bottom, 0.5));

    final zoomRect = tester.getRect(find.byKey(const ValueKey('timeline-zoom')));
    final dockRect = tester.getRect(find.byKey(const ValueKey('timeline-guitar-dock')));
    expect(zoomRect.width, closeTo(dockRect.width, 0.5));
    expect(zoomRect.left, closeTo(dockRect.left, 0.5));
    expect(zoomRect.right, closeTo(dockRect.right, 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('right sidebar toggles cleanly, expands timelines, and persists setting', (tester) async {
    late String id;
    final w = await openWindow(
      tester,
      size: const Size(1280, 860),
      before: (w) => id = addAudioSong(w, title: 'Sidebar Toggle', analysis: melodyAnalysis()),
    );
    await openTimeline(tester, w, id);

    expect(find.byKey(const ValueKey('timeline-guitar-dock')), findsOneWidget);
    final widthWithSidebar = tester.getRect(find.byKey(const ValueKey('card-chords'))).width;

    await tester.tap(find.byKey(const ValueKey('timeline-sidebar-toggle')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('timeline-guitar-dock')), findsNothing);
    final widthHidden = tester.getRect(find.byKey(const ValueKey('card-chords'))).width;
    expect(widthHidden, greaterThan(widthWithSidebar + 120));
    expect(w.services.settings.read()['timeline_sidebar'], isFalse);

    await tester.tap(find.byKey(const ValueKey('timeline-sidebar-toggle')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('timeline-guitar-dock')), findsOneWidget);
    expect(w.services.settings.read()['timeline_sidebar'], isTrue);
    expect(tester.takeException(), isNull);
  });
}

/// An engine whose play() sends no position (the lanes run on by themselves).
class _SilentPlayEngine extends TestEngine {
  _SilentPlayEngine() : super(analysis: melodyAnalysis());
  @override
  Future<void> play() async {
    playing = true;
  }
}
