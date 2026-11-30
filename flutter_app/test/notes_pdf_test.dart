// Notes PDF (lib/notes_pdf.dart): the clefs, the layout, the pages and the export, ported from
// omarchy-chords' tests/ui_sheet/test_notes_pdf.py and test_review_r2.py (Notes parts).
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_chords/notation_lane.dart';
import 'package:maprisma_chords/notes_pdf.dart';
import 'package:maprisma_chords/pdf_export.dart' show PdfFonts;

import 'helpers.dart';

/// 120 BPM, 8 bars of 4/4.
final beats = [for (var i = 0; i < 33; i++) i * .5];

List<NotesNote> notesOf(List<(double, double, int)> spec) => [for (final (a, b, m) in spec) NotesNote(a, b, m)];

NotesSource source({int count = 400, String inst = 'guitar1', int transpose = 0, int capo = 0}) {
  final b = [for (var i = 0; i < count + 8; i++) i * .5];
  final pitches = inst != 'bass' ? const [64, 66, 67, 69, 71, 72, 74, 76] : const [40, 43, 45, 47];
  final ns = [for (var i = 0; i < count; i++) NotesNote(i * .5 + (i % 3 != 0 ? .01 : -.01), i * .5 + (i.isOdd ? .24 : .45), pitches[i % pitches.length])];
  final tl = <NotesMark>[for (var i = 0; i < count ~/ 4; i++) (start: i * 2.0, chord: Chord.parse(const ['G', 'D', 'Em', 'C'][i % 4]))];
  final tab = inst.startsWith('guitar') ? 'guitar' : (inst == 'bass' ? 'bass' : null);
  return NotesSource(
    title: 'Long Song',
    artist: 'Band',
    instrument: inst,
    instrumentName: notesInstrumentLabel(inst),
    notes: ns,
    beats: b,
    firstDownbeat: 0.0,
    tempo: 120,
    key: MusicalKey.parse('G'),
    timeline: tl,
    tab: tab,
    transpose: transpose,
    capo: capo,
  );
}

/// The PDF's page sizes and its page count (uncompressed).
({Set<String> boxes, int pages}) pdfFacts(List<int> data) {
  final s = String.fromCharCodes(data);
  final boxes = {for (final m in RegExp(r'/MediaBox\s*\[\s*0\s+0\s+([\d.]+)\s+([\d.]+)\s*\]').allMatches(s)) '${double.parse(m[1]!).toStringAsFixed(1)} ${double.parse(m[2]!).toStringAsFixed(1)}'};
  final pages = RegExp(r'/Type\s*/Page(?!s)').allMatches(s).length;
  return (boxes: boxes, pages: pages);
}

/// A band analysis: Guitar 1, Violin and Keys solos, a bass line.
AnalysisResult bandAnalysis() => TestEngine.demoAnalysis().copyWith(
  melody: Melody(
    instruments: const ['guitar1', 'violin', 'keys'],
    notes: [
      for (var i = 0; i < 16; i++) MelodyNote(start: i * .5, end: i * .5 + .4, midi: 64 + i % 5, instrument: 'guitar1'),
      for (var i = 0; i < 8; i++) MelodyNote(start: 8 + i * .5, end: 8 + i * .5 + .45, midi: 76 + i % 3, instrument: 'violin'),
      for (var i = 0; i < 8; i++) MelodyNote(start: 12 + i * .25, end: 12 + i * .25 + .2, midi: 72 + i % 4, instrument: 'keys'),
    ],
  ),
  band: BandAnalysis(isBand: true, instruments: const ['chords', 'solo', 'bass', 'drums'], bass: [for (var i = 0; i < 8; i++) BassNote(start: i * 1.0, end: i * 1.0 + .9, midi: 31 + i % 4)]),
);

void main() {
  group('clef', () {
    test('per instrument', () {
      final low = notesOf([(0, 1, 50), (1, 2, 52)]), high = notesOf([(0, 1, 72), (1, 2, 74)]);
      for (final inst in ['guitar', 'guitar1', 'guitar2', 'guitar3']) {
        expect(clefForNotes(inst, high), NotationClef.treble8vb);
      }
      for (final inst in ['violin', 'saxophone', 'trumpet', 'flute', 'keys']) {
        expect(clefForNotes(inst, low), NotationClef.treble);
      }
      expect(clefForNotes('bass', low), NotationClef.bass8vb);
      expect(clefForNotes('lead', low), NotationClef.treble8vb);
      expect(clefForNotes('lead', high), NotationClef.treble);
    });
  });

  group('pages', () {
    test('paper size and page count', () async {
      final src = source();
      for (final (paper, size) in [('a4', '595.3 841.9'), ('letter', '612.0 792.0')]) {
        final data = await buildNotesPdf(src, paper: paper, fonts: PdfFonts(), compress: false);
        expect(String.fromCharCodes(data.take(4)), '%PDF');
        final facts = pdfFacts(data);
        expect(facts.boxes, {size});
        final lay = NotesLayout(src, paper: paper);
        expect(lay.pageCount, greaterThan(2));
        expect(facts.pages, lay.pageCount);
        // 4 bars a system at most, every bar on a page once
        expect(lay.systems.every((s) => s.bars.length <= 4), isTrue);
        expect([for (final pg in lay.pages) for (final (_, s) in pg) ...s.bars], [for (var i = 0; i < lay.bars.length; i++) i]);
      }
      expect(pdfFacts(await buildNotesPdf(source(count: 12), fonts: PdfFonts(), compress: false)).pages, 1);
    });

    test('every instrument renders, with and without transpose', () async {
      for (final inst in notesInstrumentOrder) {
        for (final t in [0, 3]) {
          final data = await buildNotesPdf(source(count: 40, inst: inst, transpose: t, capo: 2), paper: 'letter', fonts: PdfFonts());
          expect(String.fromCharCodes(data.take(4)), '%PDF', reason: inst);
        }
      }
      // no notes at all still makes a page
      expect(pdfFacts(await buildNotesPdf(source(count: 0), fonts: PdfFonts(), compress: false)).pages, 1);
    });

    test('the notes are drawn: far more drawing than on an empty page', () async {
      int ops(List<int> d) => RegExp(r' c\n| c ').allMatches(String.fromCharCodes(d)).length;
      final full = await buildNotesPdf(source(count: 40), fonts: PdfFonts(), compress: false);
      final empty = await buildNotesPdf(source(count: 0), fonts: PdfFonts(), compress: false);
      expect(ops(full), greaterThan(3 * math.max(1, ops(empty))));
    });

    test('the "No notes" line has its own room', () {
      final full = NotesLayout(source(count: 12)), empty = NotesLayout(source(count: 0));
      expect(empty.pages.first.first.$1 - full.pages.first.first.$1, closeTo(notesEmptyNoteHeight, 1e-9));
    });
  });

  group('layout', () {
    test('tab frets follow the capo', () {
      final f0 = [for (final row in NotesLayout(source(count: 8)).placed) for (final pl in row) ?pl.fret];
      final f2 = [for (final row in NotesLayout(source(count: 8, capo: 2)).placed) for (final pl in row) ?pl.fret];
      expect(f0, isNotEmpty);
      expect(f2, isNotEmpty);
      final pairs = [for (var i = 0; i < math.min(f0.length, f2.length); i++) (f0[i], f2[i])];
      expect(pairs.every((x) => x.$2.$2 <= x.$1.$2), isTrue);
      expect(pairs.any((x) => x.$2.$2 == x.$1.$2 - 2 && x.$2.$1 == x.$1.$1), isTrue);
      expect(NotesLayout(source(count: 8, inst: 'bass')).tabLines, 4);
      expect(NotesLayout(source(count: 8, inst: 'violin')).tabLines, 0);
    });

    test('accidentals per bar', () {
      // G major: F# is in the key; F natural prints ♮ once a bar, again in the next bar
      final src = NotesSource(title: 't', instrument: 'violin', instrumentName: 'Violin', notes: notesOf([(0, .5, 66), (.5, 1, 65), (1, 1.5, 65), (2, 2.5, 65)]), beats: beats, firstDownbeat: 0, tempo: 120, key: MusicalKey.parse('G'));
      final lay = NotesLayout(src);
      final accs = [
        for (final row in lay.placed.take(2)) [for (final pl in row) if (!pl.event.isRest) pl.acc],
      ];
      expect(accs, [
        [null, 0, null],
        [0],
      ]);
    });

    test('a tied accidental does not cover the new bar (NM12)', () {
      // C major: F# tied over the bar line (no sign on the tied part), then a fresh F# in the
      // same bar needs its sharp again
      final src = NotesSource(title: 't', instrument: 'violin', instrumentName: 'Violin', notes: notesOf([(1.5, 2.5, 66), (3.0, 3.5, 66)]), beats: beats, firstDownbeat: 0, tempo: 120, key: MusicalKey.parse('C'));
      final bar1 = [for (final pl in NotesLayout(src).placed[1]) if (!pl.event.isRest) (pl.event.tied, pl.acc)];
      expect(bar1.first, (true, null));
      expect(bar1.last, (false, 1));
    });

    test('broken notes never hang or crash the layout (NH2)', () async {
      final src = source(count: 8);
      src.notes = [...src.notes, const NotesNote(double.negativeInfinity, 1, 60), const NotesNote(1, double.infinity, 62), const NotesNote(1e9, 1e9 + 1, 64), const NotesNote(double.nan, double.nan, 65)];
      src.duration = double.infinity;
      final watch = Stopwatch()..start();
      final lay = NotesLayout(src);
      expect(lay.bars.length, lessThan(50));
      final data = await buildNotesPdf(src, fonts: PdfFonts());
      expect(String.fromCharCodes(data.take(4)), '%PDF');
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });
  });

  group('file names', () {
    test('no path characters, capped, numbered', () {
      expect(notesFileName('Demo/Song', 'Guitar 1'), 'Demo Song – Guitar 1');
      expect(notesFileName('', ''), 'song – notes');
      expect(notesFileName('.hidden', 'Violin'), 'song – Violin');
      final long = notesFileName('🎸' * 90, 'Guitar 1');
      expect(long.runes.length, lessThan(100));
      expect(long.split(' – ').first.codeUnits.isNotEmpty, isTrue);
      expect(notesFileName('x' * 120, 'Keys').split(' – ').first.length, 80);
    });

    test('1.6.4: invisible characters go; a folder others can write to is refused; no overwrite', () {
      expect(notesFileName('Song\u202e\u200bfdp.exe', 'Guitar'), 'Songfdp.exe – Guitar');
      final dir = Directory.systemTemp.createTempSync('notes-export');
      addTearDown(() => dir.deleteSync(recursive: true));
      final shared = Directory('${dir.path}/shared')..createSync();
      Process.runSync('chmod', ['0777', shared.path]);
      expect(() => saveNotesPdf(shared.path, 'A – Guitar', [37, 80]), throwsA(isA<FileSystemException>()));
      final folder = '${dir.path}/Exports';
      final first = saveNotesPdf(folder, 'A – Guitar', [37, 80]);
      expect(File(first).statSync().mode & 0x1ff, 0x180);
      expect(Directory(folder).statSync().mode & 0x1ff, 0x1c0);
      final victim = File('${dir.path}/victim.txt')..writeAsStringSync('keep');
      Link('$folder/A – Guitar (2).pdf').createSync(victim.path);
      expect(saveNotesPdf(folder, 'A – Guitar', [37, 80]), '$folder/A – Guitar (3).pdf');
      expect(victim.readAsStringSync(), 'keep');
    });
  });

  group('the open song', () {
    late ChordsTest w;
    late ChordsModel m;

    setUp(() {
      w = testServices();
      m = ChordsModel(w.services);
      addTearDown(m.dispose);
    });

    test('instruments offered and files written, never over a file', () async {
      final id = addAudioSong(w, title: 'Demo Song', analysis: bandAnalysis());
      await m.open(id);
      expect([for (final (i, _) in notesInstruments(m)) i], ['guitar1', 'violin', 'keys', 'bass', 'lead']);
      expect(notesInstruments(m).last.$2, 'Lead line');
      final paths = <String>[];
      for (final (inst, _) in notesInstruments(m)) {
        final path = await exportNotesPdf(m, inst, {'paper': 'letter'});
        expect(path, isNotNull, reason: inst);
        paths.add(path!);
        expect(File(path).statSync().mode & 0x1ff, 0x180);
        expect(File(path).readAsBytesSync().take(4), '%PDF'.codeUnits);
      }
      expect(paths.first.split('/').last, 'Demo Song – Guitar 1.pdf');
      expect(File(paths.first).parent.path, w.services.exportDir);
      expect(paths.toSet(), hasLength(paths.length));
      // again: a new file next to it, never over the old one
      final before = File(paths.first).readAsBytesSync();
      final again = await exportNotesPdf(m, 'guitar1', const {});
      expect(again!.split('/').last, 'Demo Song – Guitar 1 (2).pdf');
      expect(File(paths.first).readAsBytesSync(), before);
    });

    test('transpose moves the notes, the capo the tab only', () async {
      final id = addAudioSong(w, analysis: bandAnalysis());
      await m.open(id);
      final a = notesSource(m, 'violin')!;
      m.setOptions(m.options.copyWith(transpose: 2));
      final b = notesSource(m, 'violin')!;
      expect([for (final n in a.notes) n.midi + 2], [for (final n in b.notes) n.midi]);
      expect(b.transpose, 2);
      expect(notesSource(m, 'guitar1')!.tab, 'guitar');
      expect(notesSource(m, 'bass')!.tab, 'bass');
      expect(notesSource(m, 'violin')!.tab, isNull);
    });

    test('a song without notes offers nothing and says so', () async {
      final id = addSheet(w);
      await m.open(id);
      expect(notesInstruments(m), isEmpty);
      final notices = <String>[];
      final sub = m.notices.listen((n) => notices.add(n.text));
      addTearDown(sub.cancel);
      expect(await exportNotesPdf(m, 'lead', const {}), isNull);
      await Future<void>.delayed(Duration.zero);
      expect(notices, ['No notes found for this instrument.']);
    });

    test('sample pages (NOTES_PDF_OUT)', () async {
      final out = Platform.environment['NOTES_PDF_OUT'];
      if (out == null || out.isEmpty) return;
      final id = addAudioSong(w, title: 'Demo Song', analysis: bandAnalysis());
      await m.open(id);
      for (final inst in ['guitar1', 'violin', 'keys', 'bass', 'lead']) {
        File('$out/demo-$inst.pdf').writeAsBytesSync(await buildNotesPdf(notesSource(m, inst)!));
      }
      // 60 s of random 8ths and 16ths with jittered beats, transposed +2, capo 2
      final r = math.Random(7);
      final jb = [for (var i = 0; i < 130; i++) i * .46 + (r.nextDouble() - .5) * .02];
      final ns = <NotesNote>[];
      var t = 0.3;
      while (t < 58) {
        final d = r.nextBool() ? .23 : .115;
        ns.add(NotesNote(t + (r.nextDouble() - .5) * .03, t + d * .9, 52 + r.nextInt(22)));
        t += d * (r.nextInt(6) == 0 ? 2 : 1);
      }
      final syn = NotesSource(
        title: 'Synthetic Song',
        artist: 'Test',
        instrument: 'guitar1',
        instrumentName: 'Guitar 1',
        notes: ns,
        beats: jb,
        firstDownbeat: jb[0],
        tempo: 130,
        key: MusicalKey.parse('A'),
        timeline: [for (var i = 0; i < 30; i++) (start: i * 1.84, chord: Chord.parse(const ['G', 'D', 'Em', 'C'][i % 4]))],
        tab: 'guitar',
        transpose: 2,
        capo: 2,
      );
      File('$out/synthetic-guitar1.pdf').writeAsBytesSync(await buildNotesPdf(syn));
    });
  });
}
