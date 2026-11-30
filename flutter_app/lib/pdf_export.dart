// Export PDF (the Dart pdf package, our own layout): title, key/capo line, a diagram of every
// chord, then chords over the lyrics in a monospace layout, on A4 or Letter. The .cho goes
// next to it (model.export).
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Size;

import 'package:flutter/material.dart' show BuildContext, ScaffoldMessenger, SnackBar, Text, SelectableText, ValueKey;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'chord_diagram.dart' show DiagramLayout;
import 'core_bridge.dart';
import 'labels.dart';
import 'model.dart';
import 'sheet_page.dart' show sheetBlocks;

/// The line under the PDF's title: key, capo and the tempo as shown (half/double time included).
List<String> pdfFacts(SheetResult sheet, Song base, {double? tempo, NoteNaming noteNames = NoteNaming.standard}) => [
  if (sheet.soundingKey != null) trf('Key {0}', [keyName(sheet.soundingKey, noteNames)]),
  if (sheet.capo > 0) trf('Capo {0}', [sheet.capo]),
  if ((tempo ?? base.tempo) case final t? when t.isFinite && t > 0) trf('{0} BPM', [t.round()]),
];

/// Tab lines as staves (the empty lines between them dropped).
List<List<String>> tabStaves(List<String> lines) {
  final out = <List<String>>[[]];
  for (final l in lines) {
    if (l.isEmpty) {
      if (out.last.isNotEmpty) out.add([]);
    } else {
      out.last.add(l);
    }
  }
  return [for (final s in out) if (s.isNotEmpty) s];
}

/// Characters in a PDF tab line: the page's width in 9 pt monospace.
const pdfTabWidth = 88;

/// Bars as lead-sheet rows for the monospace PDF: four bars a row, "| A      | F#m    |".
List<String> leadSheetRows(List<List<Chord>> bars, String Function(Chord) name, {int perRow = 4}) {
  final cells = [for (final b in bars) b.map(name).join(' ')];
  final width = cells.fold<int>(6, (w, c) => c.length + 2 > w ? c.length + 2 : w);
  return [
    for (var r = 0; r < cells.length; r += perRow)
      '| ${[for (final c in cells.skip(r).take(perRow)) c.padRight(width)].join('| ')}|',
  ];
}

/// Fonts with wide character coverage when the system has them (no download, no program);
/// else the PDF's built-in Helvetica/Courier with the text kept to Latin-1.
class PdfFonts {
  PdfFonts({this.sans, this.sansBold, this.mono, this.monoBold});
  final pw.Font? sans, sansBold, mono, monoBold;
  bool get unicode => sans != null && mono != null;

  static const _dirs = ['/usr/share/fonts', '/usr/local/share/fonts'];

  static pw.Font? _find(List<String> names) {
    for (final dir in _dirs) {
      final d = Directory(dir);
      if (!d.existsSync()) continue;
      try {
        for (final f in d.listSync(recursive: true, followLinks: false).whereType<File>()) {
          final n = f.uri.pathSegments.last;
          if (names.contains(n)) return pw.Font.ttf(ByteData.sublistView(f.readAsBytesSync()));
        }
      } on Object {
        continue;
      }
    }
    return null;
  }

  static PdfFonts? _cached;
  static PdfFonts system() => _cached ??= PdfFonts(
    sans: _find(const ['DejaVuSans.ttf', 'NotoSans-Regular.ttf', 'LiberationSans-Regular.ttf']),
    sansBold: _find(const ['DejaVuSans-Bold.ttf', 'NotoSans-Bold.ttf', 'LiberationSans-Bold.ttf']),
    mono: _find(const ['DejaVuSansMono.ttf', 'NotoSansMono-Regular.ttf', 'LiberationMono-Regular.ttf']),
    monoBold: _find(const ['DejaVuSansMono-Bold.ttf', 'NotoSansMono-Bold.ttf', 'LiberationMono-Bold.ttf']),
  );
}

/// [s] for the built-in fonts: Latin-1 only.
String _latin1(String s) => String.fromCharCodes(s.runes.map((r) => r <= 0xff ? r : (r == 0x2019 || r == 0x2018 ? 0x27 : (r == 0x201c || r == 0x201d ? 0x22 : (r == 0x2013 || r == 0x2014 ? 0x2d : 0x3f)))));

/// The chord line over [lyrics]: each name at its offset, pushed right when the one before is long.
(String, String) chordLineFor(SongLine l, String Function(Chord) name) {
  final chords = [...l.chords]..sort((a, b) => a.offset - b.offset);
  final top = StringBuffer();
  var lyric = l.lyrics;
  var shift = 0;
  for (final c in chords) {
    final want = c.offset + shift;
    if (top.length > want) {
      // no room: pad the lyrics at this point so the chord stays over its word
      final extra = top.length + 1 - want;
      final at = (c.offset + shift).clamp(0, lyric.length);
      lyric = '${lyric.substring(0, at)}${' ' * extra}${lyric.substring(at)}';
      shift += extra;
    }
    while (top.length < c.offset + shift) {
      top.write(' ');
    }
    top.write(name(c.chord));
    top.write(' ');
  }
  return (top.toString().trimRight(), lyric);
}

/// A chord line and its words cut into pieces of at most [columns] characters at the same
/// columns, so every chord stays over its word on the next line too (at a space when there is one).
List<(String, String)> splitColumns(String chords, String words, int columns) {
  final out = <(String, String)>[];
  var top = chords, low = words;
  final width = columns < 8 ? 8 : columns;
  while (top.length > width || low.length > width) {
    var cut = width;
    // the last space of the words (and not inside a chord name) before the edge
    for (var i = width; i > width ~/ 2; i--) {
      final wordGap = i >= low.length || low[i] == ' ';
      final chordGap = i >= top.length || top[i] == ' ' || (i > 0 && top[i - 1] == ' ');
      if (wordGap && chordGap) {
        cut = i;
        break;
      }
    }
    String head(String s) => s.length <= cut ? s : s.substring(0, cut);
    String rest(String s) => s.length <= cut ? '' : s.substring(cut);
    out.add((head(top).trimRight(), head(low).trimRight()));
    top = rest(top);
    low = rest(low);
    // the next piece starts at its first chord or word
    final lead = RegExp(r'^ *').firstMatch(low)!.group(0)!.length;
    final chordLead = RegExp(r'^ *').firstMatch(top)!.group(0)!.length;
    // only one of the two lines goes on: its own lead is dropped (an empty line would keep it)
    final drop = top.trim().isEmpty ? lead : (low.trim().isEmpty ? chordLead : (lead < chordLead ? lead : chordLead));
    top = top.substring(drop.clamp(0, top.length));
    low = low.substring(drop.clamp(0, low.length));
  }
  if (top.trim().isNotEmpty || low.trim().isNotEmpty) out.add((top.trimRight(), low.trimRight()));
  return out;
}

/// The monospace columns of a sheet line on [format] (48 pt margins). A character is a little
/// over 0.6 em in the fonts used (DejaVu Sans Mono 0.602 em: 79 columns at 0.6 overflowed A4 by
/// a hair, so the words wrapped while their chord line did not); 0.61 em leaves room.
int pdfLineColumns(PdfPageFormat format, {double fontSize = 10.5}) => ((format.width - 96) / (fontSize * .61)).floor();

/// The footer's title, cut so the page number always fits.
String footerTitle(String title, {int max = 60}) => title.length <= max ? title : '${title.substring(0, max - 1).trimRight()}…';

Future<Uint8List> buildSheetPdf(SheetResult sheet, Song base, {String paper = 'a4', bool leftHanded = false, NoteNaming noteNames = NoteNaming.standard, PdfFonts? fonts, double? tempo, List<SoloTab> solos = const [], bool compress = true}) async {
  final f = fonts ?? PdfFonts.system();
  final clean = f.unicode ? (String s) => s : _latin1;
  final sans = f.sans ?? pw.Font.helvetica();
  final bold = f.sansBold ?? f.sans ?? pw.Font.helveticaBold();
  final mono = f.mono ?? pw.Font.courier();
  final monoBold = f.monoBold ?? f.mono ?? pw.Font.courierBold();
  final played = sheet.played;
  String name(Chord c) => chordName(c, noteNames);
  final facts = pdfFacts(sheet, base, tempo: tempo, noteNames: noteNames);
  const ink = PdfColor.fromInt(0xff1c1c1c), soft = PdfColor.fromInt(0xff6b6b6b), accent = PdfColor.fromInt(0xff1f5fbf);
  final doc = pw.Document(title: clean(played.title), author: clean(played.artist), creator: 'Maprisma Chords', compress: compress);
  final tabStyle = pw.TextStyle(font: mono, fontSize: 9, color: ink);
  final chordStyle = pw.TextStyle(font: monoBold, fontSize: 10.5, color: accent);
  final lyricStyle = pw.TextStyle(font: mono, fontSize: 10.5, color: ink);
  final format = paper == 'letter' ? PdfPageFormat.letter : PdfPageFormat.a4;
  // monospace columns of a line, so long lines are cut (both lines alike), not wrapped
  final columns = pdfLineColumns(format);
  pw.Widget lineBlock(SongLine block) {
    final (chordLine, words) = chordLineFor(block, name);
    final pieces = block.chords.isEmpty ? [('', words)] : splitColumns(chordLine, words, columns);
    return pw.Padding(
      padding: const pw.EdgeInsets.only(bottom: 4),
      child: pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          for (final (top, low) in pieces) ...[
            if (block.chords.isNotEmpty) pw.Text(clean(top), style: chordStyle, softWrap: false),
            // under chords the words never wrap by themselves (splitColumns cut them already)
            pw.Text(clean(low), style: lyricStyle, softWrap: block.chords.isEmpty),
          ],
        ],
      ),
    );
  }

  List<pw.Widget> blockWidgets(SongSection s) => [
    for (final block in sheetBlocks(s))
      if (block is List<List<Chord>>)
        for (final row in leadSheetRows(block, name))
          pw.Padding(padding: const pw.EdgeInsets.only(bottom: 3), child: pw.Text(clean(row), style: chordStyle))
      else if (block is SongLine && block.comment != null)
        pw.Text(clean(block.comment!), style: pw.TextStyle(font: sans, fontSize: 10, color: soft, fontStyle: pw.FontStyle.italic))
      else if (block is SongLine)
        lineBlock(block),
  ];
  doc.addPage(pw.MultiPage(
    pageFormat: format,
    margin: const pw.EdgeInsets.fromLTRB(48, 44, 48, 44),
    footer: (context) => pw.Align(
      alignment: pw.Alignment.centerRight,
      child: pw.Text(clean('${footerTitle(played.title)} · ${context.pageNumber}/${context.pagesCount}'), style: pw.TextStyle(font: sans, fontSize: 8, color: soft), maxLines: 1),
    ),
    build: (context) => [
      pw.Text(clean(played.title.isEmpty ? tr('Untitled') : played.title), style: pw.TextStyle(font: bold, fontSize: 22, color: ink)),
      if (played.artist.isNotEmpty) pw.Text(clean(played.artist), style: pw.TextStyle(font: sans, fontSize: 12, color: soft)),
      if (facts.isNotEmpty) pw.Padding(padding: const pw.EdgeInsets.only(top: 4), child: pw.Text(clean(facts.join(' · ')), style: pw.TextStyle(font: sans, fontSize: 10, color: soft))),
      pw.SizedBox(height: 14),
      pw.Wrap(
        spacing: 12,
        runSpacing: 10,
        children: [
          for (final c in played.distinctChords)
            pw.Column(
              mainAxisSize: pw.MainAxisSize.min,
              children: [
                pw.Text(clean(name(c)), style: pw.TextStyle(font: bold, fontSize: 10, color: ink)),
                pw.SizedBox(width: 46, height: 53, child: pw.CustomPaint(size: const PdfPoint(46, 53), painter: (canvas, size) => _diagram(canvas, size, c, leftHanded))),
                if ((GuitarShapes.shapeFor(c)?.baseFret ?? 1) > 1) pw.Text(trf('fret {0}', [GuitarShapes.shapeFor(c)!.baseFret]), style: pw.TextStyle(font: sans, fontSize: 7, color: soft)),
              ],
            ),
        ],
      ),
      pw.SizedBox(height: 16),
      for (final s in played.sections)
        ...() {
          final blocks = blockWidgets(s);
          if (s.name.isEmpty) return blocks;
          final heading = pw.Padding(padding: const pw.EdgeInsets.only(top: 8, bottom: 4), child: pw.Text(clean(s.name), style: pw.TextStyle(font: bold, fontSize: 11, color: accent)));
          // a heading never stays alone at the bottom of a page: it keeps with its first block
          return [
            pw.Container(child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [heading, if (blocks.isNotEmpty) blocks.first])),
            ...blocks.skip(1),
          ];
        }(),
      // the solos as tab under the chords
      for (var i = 0; i < solos.length; i++) ...[
        pw.Padding(
          padding: const pw.EdgeInsets.only(top: 10, bottom: 4),
          child: pw.Text(clean('${solos.length == 1 ? tr('Solo') : trf('Solo {0}', [i + 1])} · ${durationLabel(solos[i].start)}–${durationLabel(solos[i].end)}'), style: pw.TextStyle(font: bold, fontSize: 11, color: accent)),
        ),
        // one stave (six lines) never splits over two pages
        for (final stave in tabStaves(solos[i].lines))
          pw.Padding(
            padding: const pw.EdgeInsets.only(bottom: 6),
            child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [for (final l in stave) pw.Text(clean(l), style: tabStyle)]),
          ),
      ],
      pw.SizedBox(height: 18),
      pw.Text(clean(tr('Made with Maprisma Chords')), style: pw.TextStyle(font: sans, fontSize: 7, color: soft)),
    ],
  ));
  return doc.save();
}

/// The diagram in PDF coordinates (y up): DiagramLayout's y-down positions flipped.
void _diagram(PdfGraphics canvas, PdfPoint size, Chord chord, bool leftHanded) {
  final shape = GuitarShapes.shapeFor(chord);
  if (shape == null) return;
  final l = DiagramLayout(Size(size.x, size.y), shape, leftHanded: leftHanded);
  double y(double v) => size.y - v;
  const ink = PdfColor.fromInt(0xff1c1c1c);
  canvas
    ..setStrokeColor(ink)
    ..setFillColor(ink)
    ..setLineWidth(.6);
  for (var s = 0; s < 6; s++) {
    canvas.drawLine(l.stringX(s), y(l.top), l.stringX(s), y(l.top + l.gridHeight));
  }
  canvas.strokePath();
  final lines = l.fretLines;
  for (var i = 0; i < lines.length; i++) {
    canvas
      ..setLineWidth(i == 0 && shape.baseFret == 1 ? 2.2 : .6)
      ..drawLine(l.left, y(lines[i]), l.left + l.gridWidth, y(lines[i]))
      ..strokePath();
  }
  final mark = l.top * .3;
  canvas.setLineWidth(.6);
  for (var s = 0; s < 6; s++) {
    final cx = l.stringX(s), cy = y(l.top * .5);
    if (shape.frets[s] < 0) {
      canvas
        ..drawLine(cx - mark, cy - mark, cx + mark, cy + mark)
        ..drawLine(cx - mark, cy + mark, cx + mark, cy - mark)
        ..strokePath();
    } else if (shape.frets[s] == 0) {
      canvas
        ..drawEllipse(cx, cy, mark, mark)
        ..strokePath();
    }
  }
  final b = shape.barre;
  if (b != null) {
    final r = l.dotRadius;
    final x1 = l.stringX(b.fromString), x2 = l.stringX(b.toStringIndex);
    final lo = x1 < x2 ? x1 : x2, hi = x1 < x2 ? x2 : x1;
    canvas
      ..drawRRect(lo - r, y(l.fretY(b.fret)) - r, hi - lo + 2 * r, 2 * r, r, r)
      ..fillPath();
  }
  for (var s = 0; s < 6; s++) {
    if (shape.frets[s] <= 0) continue;
    final c = l.dot(s);
    canvas
      ..drawEllipse(c.dx, y(c.dy), l.dotRadius, l.dotRadius)
      ..fillPath();
  }
}

/// Builds the PDF of the open song, saves it with the .cho in ~/Documents/Maprisma Chords and
/// says where.
Future<String?> exportSheet(BuildContext context, ChordsModel model, Map<String, dynamic> settings) async {
  final sheet = model.sheet, base = model.base;
  if (sheet == null || base == null) return null;
  final messenger = ScaffoldMessenger.of(context);
  try {
    final bytes = await buildSheetPdf(sheet, base, paper: settings['paper'] as String? ?? 'a4', leftHanded: settings['left_handed'] == true, noteNames: namingOf(settings['note_names'] as String?), tempo: model.shownTempo, solos: model.soloTabsFor(width: pdfTabWidth));
    final path = model.export(bytes);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(key: const ValueKey('export-done'), content: SelectableText(trf('Saved as {0} (and the .cho next to it)', [homeShort(path)]))));
    return path;
  } on Object catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(exportFolderProblem(e, model.services.exportDir) ?? trf('The PDF could not be saved: {0}', ['$e']))));
    return null;
  }
}
