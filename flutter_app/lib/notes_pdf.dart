// Notes PDF: one instrument's detected notes as written music (staff + tab), on A4 or Letter.
// The port of omarchy-chords' ui/notes_pdf.py; the rhythm logic is the core's
// notes_quantise.dart, this file collects the notes and draws them with the pdf package's
// low-level graphics (our own layout, like pdf_export.dart).
//
// - Which notes (notesInstruments, notesSource): the melody notes of one solo instrument as the
//   analysis tagged them (Guitar, Guitar 1/2/3, Violin, Saxophone, Trumpet, Flute, Keys; untagged
//   notes are "Guitar", as in Practice), the bass line ('bass') when the band analysis has one,
//   or the lead line ('lead': every melody note, one line). Easy thins the melody as Practice
//   does.
// - As played: Transpose moves every note (concert pitch); guitar tab frets count from the
//   sheet's capo. Chord names are the capo shapes for guitar, the sounding chords otherwise.
// - Staff: the clef of Practice's notation lane (the lead line treble 8vb when it lies mostly
//   below middle C), the key signature of the sounding key, beatsPerBar/4 on the first system,
//   bar lines and numbers, ledger lines, bar-wise accidentals (none on a tied-over note), stems,
//   flags, beams inside a beat, dots, ties, rests; a tab staff under a guitar or bass staff.
// - Systems of up to 4 bars (fewer when dense or the paper is narrow), never split over two
//   pages; "Made with Maprisma Chords" and page numbers in the footer.
// - File: <export folder>/<title> – <instrument>.pdf, private, numbered, never over a file.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'core_bridge.dart';
import 'labels.dart';
import 'model.dart';
import 'notation_lane.dart' show KeySignature, NotationClef, clefForInstrument, diatonicLetterOfBassStep, diatonicLetterOfStep, staffNoteForClef;
import 'pdf_export.dart' show PdfFonts;

const _guitars = {'guitar', 'guitar1', 'guitar2', 'guitar3'};

/// The order instruments are offered in.
const notesInstrumentOrder = ['guitar', 'guitar1', 'guitar2', 'guitar3', 'violin', 'saxophone', 'trumpet', 'flute', 'keys', 'bass', 'lead'];

/// Staff space (pt) and tab line distance.
const notesGap = 6.4;
const notesTabGap = 6.6;
const notesMaxBars = 4;
const _marginX = 48.0, _marginY = 44.0;

/// The room of the "No notes found" line under the header (page 1, empty line only).
const notesEmptyNoteHeight = 20.0;

const _ink = PdfColor.fromInt(0xff1c1c1c), _soft = PdfColor.fromInt(0xff6b6b6b), _accent = PdfColor.fromInt(0xff1f5fbf);

String notesInstrumentLabel(String id) => id == 'lead' ? tr('Lead line') : instrumentDisplayName(id);

// --- the notes ---------------------------------------------------------------------------------

/// One note as played (seconds, sounding MIDI).
class NotesNote {
  const NotesNote(this.start, this.end, this.midi);
  final double start, end;
  final int midi;
}

/// A chord change as shown ([chord] null: no chord).
typedef NotesMark = ({double start, Chord? chord});

Map<String, List<MelodyNote>> _melodyByInstrument(Melody? melody) {
  final out = <String, List<MelodyNote>>{};
  if (melody == null) return out;
  final found = [for (final i in melody.instruments) if (i.isNotEmpty) i];
  for (final n in melody.notes) {
    final inst = (n.instrument == null || n.instrument!.isEmpty) ? 'guitar' : n.instrument!;
    if (!found.contains(inst)) found.add(inst);
  }
  for (final inst in found) {
    final notes = [
      for (final n in melody.notes)
        if (((n.instrument == null || n.instrument!.isEmpty) ? 'guitar' : n.instrument!) == inst) n,
    ];
    if (notes.isNotEmpty) out[inst] = notes;
  }
  return out;
}

/// (id, name) of every instrument with notes in the open song, then the lead line.
List<(String id, String label)> notesInstruments(ChordsModel m) {
  final a = m.analysis;
  if (a == null || m.sheet == null) return const [];
  final melody = a.melody;
  final by = _melodyByInstrument(melody);
  // 'bass' is the band's bass line and 'lead' every melody note: melody notes tagged 'lead' (the
  // engine's catch-all solo class) or 'bass' are only offered through those two, once each
  // (two options with one key crashed the dialog)
  bool own(String i) => i != 'bass' && i != 'lead';
  final ids = [
    for (final i in notesInstrumentOrder)
      if (own(i) && by.containsKey(i)) i,
    for (final i in by.keys)
      if (!notesInstrumentOrder.contains(i) && own(i)) i,
  ];
  if (a.band != null && a.band!.bass.isNotEmpty) ids.add('bass');
  if (melody != null && melody.notes.isNotEmpty) ids.add('lead');
  return [for (final i in ids) (i, notesInstrumentLabel(i))];
}

/// The chord name over the staff: a non-guitar part reads the sounding chord, so the capo
/// shape is moved by [NotesSource.chordShift], spelt in the song's sounding key (Bb, not A#, in F).
Chord notesChordShown(NotesSource source, Chord chord) => source.chordShift != 0 ? chord.transpose(source.chordShift, key: source.key) : chord;

/// Everything the PDF needs, already as played.
class NotesSource {
  NotesSource({
    required this.title,
    this.artist,
    required this.instrument,
    required this.instrumentName,
    required this.notes,
    this.beats = const [],
    this.firstDownbeat,
    this.tempo,
    this.key,
    this.beatsPerBar = 4,
    this.beatUnit = 4,
    this.timeline = const [],
    this.chordShift = 0,
    this.transpose = 0,
    this.capo = 0,
    this.tab,
    this.naming = NoteNaming.standard,
    this.duration = 0,
  });
  final String title;
  final String? artist;
  final String instrument, instrumentName;
  List<NotesNote> notes;
  final List<double> beats;
  final double? firstDownbeat, tempo;
  final MusicalKey? key;
  final int beatsPerBar;
  final int beatUnit;
  final List<NotesMark> timeline;

  /// Semitones the chord names move (the capo for non-guitar parts: the sounding chords).
  final int chordShift;
  final int transpose, capo;

  /// 'guitar', 'bass' or null: the tab staff under the notes.
  final String? tab;
  final NoteNaming naming;
  double duration;
}

bool _finiteTime(double t) => t.isFinite && t.abs() <= notesMaxGridSeconds;

bool _noteOk(NotesNote n) => _finiteTime(n.start) && _finiteTime(n.end) && n.end > n.start && n.midi >= 0 && n.midi <= 127;

double _duration(double? v) => v != null && v.isFinite && v >= 0 && v <= notesMaxGridSeconds ? v : 0.0;

/// The notes of [instrument] in the open song as played.
NotesSource? notesSource(ChordsModel m, String instrument, {NoteNaming naming = NoteNaming.standard}) {
  final a = m.analysis, sheet = m.sheet;
  if (a == null || sheet == null) return null;
  final transpose = m.options.transpose.clamp(-24, 24);
  final capo = sheet.capo.clamp(0, 12);
  final melody = a.melody;
  final raw = <NotesNote>[];
  if (instrument == 'bass') {
    for (final n in a.band?.bass ?? const <BassNote>[]) {
      raw.add(NotesNote(n.start, n.end, n.midi));
    }
  } else {
    var mel = instrument == 'lead' ? (melody?.notes ?? const <MelodyNote>[]) : (_melodyByInstrument(melody)[instrument] ?? const <MelodyNote>[]);
    final easy = m.options.easy ? m.shownTempo : null;
    if (easy != null && easy > 0 && mel.isNotEmpty) {
      try {
        mel = TabMapper.simplify(mel, tempoBpm: easy);
      } on Object {
        // the notes as found
      }
    }
    for (final n in mel) {
      raw.add(NotesNote(n.start, n.end, n.midi));
    }
  }
  final notes = [
    for (final n in raw)
      if (_noteOk(NotesNote(n.start, n.end, n.midi + transpose))) NotesNote(n.start, n.end, n.midi + transpose),
  ];
  var beats = m.beats.isNotEmpty ? m.beats : a.beats;
  if (m.tempoFactor != 1.0) beats = scaleBeats(beats, m.tempoFactor);
  final downs = a.downbeats;
  final recorded = m.base?.timeline ?? a.chords;
  final timeline = <NotesMark>[
    for (final c in recorded)
      if (_finiteTime(c.start)) (start: c.start, chord: c.chord == null ? null : _mapped(sheet, c.chord!)),
  ];
  final played = sheet.played;
  final title = (m.current?.title.isNotEmpty ?? false) ? m.current!.title : (played.title.isNotEmpty ? played.title : tr('Untitled'));
  final tab = _guitars.contains(instrument) ? 'guitar' : (instrument == 'bass' ? 'bass' : null);
  final tempo = m.shownTempo ?? (a.tempoBpm.isFinite && a.tempoBpm > 0 ? a.tempoBpm : null);
  final ts = m.effectiveTimeSignature;
  final effDowns = m.effectiveDownbeats(beats);
  return NotesSource(
    title: title,
    artist: played.artist.isEmpty ? null : played.artist,
    instrument: instrument,
    instrumentName: notesInstrumentLabel(instrument),
    notes: notes,
    beats: beats,
    firstDownbeat: effDowns.isEmpty ? (downs.isEmpty ? null : downs.first) : effDowns.first,
    tempo: tempo,
    key: sheet.soundingKey,
    beatsPerBar: ts.beatsPerBar,
    beatUnit: ts.beatUnit,
    timeline: timeline,
    chordShift: tab == 'guitar' ? 0 : capo,
    transpose: transpose,
    capo: capo,
    tab: tab,
    naming: naming,
    duration: _duration(m.current?.durationSeconds),
  );
}

Chord _mapped(SheetResult sheet, Chord c) {
  try {
    return sheet.map(c);
  } on Object {
    return c;
  }
}

/// The clef of the notation lane; the lead line by its range (mostly below middle C: the
/// guitar's treble 8vb).
NotationClef clefForNotes(String instrument, List<NotesNote> notes) {
  if (instrument == 'lead') {
    final mids = [for (final n in notes) n.midi]..sort();
    if (mids.isNotEmpty && mids[mids.length ~/ 2] < 60) return NotationClef.treble8vb;
    return NotationClef.treble;
  }
  return clefForInstrument(instrument);
}

/// Grid note index → (string 0 = lowest, fret) for the tab staff.
Map<int, (int, int)> notesTabPositions(NotesSource source, List<GridNote> line, BeatGrid grid) {
  if (source.tab == null || line.isEmpty) return const {};
  // the line as written (one note at a time), so the frets follow what the staff shows
  final timed = <(double, double, int)>[];
  for (final g in line) {
    final a = math.max(0.0, grid.slotToTime(g.onset.toDouble()));
    timed.add((a, math.max(a, grid.slotToTime(g.end.toDouble())), g.midi));
  }
  final out = <int, (int, int)>{};
  try {
    if (source.tab == 'guitar') {
      final tab = TabMapper.map([for (final (s, e, midi) in timed) MelodyNote(start: s, end: e, midi: midi)], capo: source.capo.clamp(0, 12));
      for (var i = 0; i < tab.length && i < timed.length; i++) {
        final t = tab[i];
        if (!t.outOfRange && t.string >= 0) out[i] = (t.string, t.fret);
      }
    } else {
      final tab = mapBassTab([for (final (s, e, midi) in timed) BassNote(start: s, end: e, midi: midi)]);
      // mapBassTab leaves out what has no place: match by time and pitch
      var k = 0;
      for (final t in tab) {
        while (k < timed.length && ((timed[k].$1 - t.start).abs() > 1e-6 || timed[k].$3 != t.midi)) {
          k++;
        }
        if (k < timed.length) {
          out[k] = (t.string, t.fret);
          k++;
        }
      }
    }
  } on Object {
    return const {}; // the notation still prints
  }
  return out;
}

// --- layout ------------------------------------------------------------------------------------

/// One written event placed in its bar.
class NotesPlaced {
  NotesPlaced(this.event);
  final NoteEvent event;
  double x = 0;
  int step = 0;

  /// The accidental printed (-1 ♭, 0 ♮, +1 ♯), null: none.
  int? acc;

  /// (string, fret) on the tab staff.
  (int, int)? fret;
  int index = -1;
}

/// One line of up to [notesMaxBars] bars.
class NotesSystem {
  NotesSystem(this.bars, this.first, this.topSteps, this.bottomSteps);
  final List<int> bars;
  final bool first;
  final double topSteps, bottomSteps;
  double height = 0;
}

int _letter(int step, NotationClef clef) => clef == NotationClef.bass8vb ? diatonicLetterOfBassStep(step) : diatonicLetterOfStep(step);

/// The page geometry of one Notes PDF.
class NotesLayout {
  NotesLayout(this.source, {String paper = 'a4'}) {
    final format = paper == 'letter' ? PdfPageFormat.letter : PdfPageFormat.a4;
    width = format.width;
    height = format.height;
    contentW = width - 2 * _marginX;
    // only finite times within the grid's reach (a NotesSource made by hand may hold any)
    final notes = [for (final n in source.notes) if (_noteOk(n)) n];
    final start = notes.isEmpty ? 0.0 : notes.map((n) => n.start).reduce(math.min);
    final end = [for (final n in notes) n.end, _duration(source.duration)].reduce(math.max);
    grid = BeatGrid(source.beats, beatsPerBar: source.beatsPerBar, firstDownbeat: source.firstDownbeat, tempoBpm: source.tempo, start: start, end: end);
    line = quantiseNotes([for (final n in notes) (start: n.start, end: n.end, midi: n.midi)], grid);
    final lastBar = line.fold<int>(0, (v, g) => math.max(v, g.end));
    final barCount = math.max(1, (lastBar + grid.barSlots - 1) ~/ grid.barSlots);
    bars = barsOf(line, grid, barCount: barCount);
    clef = clefForNotes(source.instrument, notes);
    sig = KeySignature.forKey(source.key);
    final frets = notesTabPositions(source, line, grid);
    final bySource = {for (var i = 0; i < line.length; i++) line[i].source: i};
    for (final mk in chordMarks<Chord>(source.timeline, grid, bars.length)) {
      marks.putIfAbsent(mk.bar, () => []).add((mk.slot, mk.chord));
    }
    for (final b in bars) {
      final row = <NotesPlaced>[];
      final alts = <int, int>{};
      for (final e in b.events) {
        final pl = NotesPlaced(e);
        if (!e.isRest) {
          final sn = staffNoteForClef(e.midi!, clef, sig, key: source.key);
          pl.step = sn.step;
          final active = alts[sn.step] ?? sig.alterationForLetter(_letter(sn.step, clef));
          if (active != sn.alteration && !e.tied) pl.acc = sn.alteration;
          // a note tied over the bar line shows no accidental, so it sets none for the rest of
          // the bar either: a later same note writes its own
          if (!e.tied) alts[sn.step] = sn.alteration;
          final gi = bySource[e.source] ?? -1;
          pl.index = gi;
          if (!e.tied) pl.fret = frets[gi];
        }
        row.add(pl);
      }
      placed.add(row);
    }
    tabLines = source.tab == 'guitar' ? 6 : (source.tab == 'bass' ? 4 : 0);
    systems = _systems();
  }

  final NotesSource source;
  late final double width, height, contentW;
  late final BeatGrid grid;
  late final List<GridNote> line;
  late final List<NoteBar> bars;
  late final NotationClef clef;
  late final KeySignature sig;
  final marks = <int, List<(int, Chord)>>{};
  final placed = <List<NotesPlaced>>[];
  late final int tabLines;
  late final List<NotesSystem> systems;

  double headWidth(bool first) {
    final acc = sig.fifths.abs();
    var w = notesGap * 3.4 + (acc > 0 ? acc * notesGap * .9 + notesGap * .6 : 0);
    if (first) w += notesGap * 2.4;
    return w;
  }

  static double weight(NotesPlaced pl) {
    final e = pl.event;
    if (e.barRest) return 3.0;
    var w = 1.0 + 0.62 * (math.log(math.max(1, e.value)) / math.ln2);
    if (pl.acc != null) w += .55;
    if (e.dots > 0) w += .3;
    return w;
  }

  double barMinWidth(int i) =>
      notesGap * 2.0 + placed[i].fold<double>(0, (s, p) => s + notesGap * (1.7 + (p.acc != null ? 1.0 : 0) + (p.event.dots > 0 ? .5 : 0)));

  List<NotesSystem> _systems() {
    final out = <NotesSystem>[];
    var i = 0;
    final maxBars = contentW >= 420 ? notesMaxBars : math.max(1, contentW ~/ 105);
    while (i < bars.length) {
      final first = out.isEmpty;
      final room = contentW - headWidth(first);
      var n = 0;
      var used = 0.0;
      while (i + n < bars.length && n < maxBars) {
        final need = barMinWidth(i + n);
        if (n > 0 && used + need > room) break;
        used += need;
        n++;
      }
      final count = math.max(1, n);
      final list = [for (var k = i; k < i + count; k++) k];
      final steps = [
        for (final b in list)
          for (final pl in placed[b])
            if (!pl.event.isRest) pl.step,
      ];
      final top = [8.0, for (final s in steps) (s + (s < 4 ? 7 : 0)).toDouble()].reduce(math.max) - 8;
      final bottom = [0.0, for (final s in steps) (s - (s >= 4 ? 7 : 0)).toDouble()].reduce(math.min);
      final sys = NotesSystem(list, first, top, bottom);
      sys.height = systemHeight(sys);
      out.add(sys);
      i += count;
    }
    return out;
  }

  /// From the system's top to the staff's bottom line.
  double staffOffset(NotesSystem s) {
    const chordRow = 15.0;
    final above = math.max(notesGap * 1.2, s.topSteps * notesGap / 2 + notesGap * .8);
    return chordRow + above + 4 * notesGap;
  }

  /// From the staff's bottom line to what is drawn lowest (the clef's 8 included).
  static double below(NotesSystem s) => math.max(notesGap * 2.6, -s.bottomSteps * notesGap / 2 + notesGap * .9);

  double systemHeight(NotesSystem s) {
    final tab = tabLines > 0 ? 8 + (tabLines - 1) * notesTabGap : 0;
    return staffOffset(s) + below(s) + tab + 16;
  }

  /// The header's height on page 1 (title, artist, facts, as-played line; the "No notes" line).
  double get headerHeight => 18 * 1.2 + 2 + (source.artist != null ? 16 : 0) + 16 + 14 + 14 + (line.isEmpty ? notesEmptyNoteHeight : 0);

  /// The systems on pages as (top, system); page 1 starts under the header, a system never
  /// splits.
  late final List<List<(double, NotesSystem)>> pages = () {
    final bottom = height - _marginY - 18;
    final out = <List<(double, NotesSystem)>>[[]];
    var y = _marginY + headerHeight;
    for (final s in systems) {
      if (y + s.height > bottom && out.last.isNotEmpty) {
        out.add([]);
        y = _marginY;
      }
      out.last.add((y, s));
      y += s.height;
    }
    return out;
  }();

  int get pageCount => pages.length;
}

/// Pages of the Notes PDF of [source] on [paper].
int notesPageCount(NotesSource source, {String paper = 'a4'}) => NotesLayout(source, paper: paper).pageCount;

// --- drawing -----------------------------------------------------------------------------------

/// Top-down page coordinates on the pdf package's bottom-up graphics.
class _Pen {
  _Pen(this.g, this.h, this.sans, this.bold, this.unicode);
  final PdfGraphics g;
  final double h;
  final PdfFont sans, bold;
  final bool unicode;

  double y(double v) => h - v;

  void line(double x1, double y1, double x2, double y2, PdfColor c, double w, {bool round = false}) {
    g
      ..setStrokeColor(c)
      ..setLineWidth(w)
      ..setLineCap(round ? PdfLineCap.round : PdfLineCap.butt)
      ..moveTo(x1, y(y1))
      ..lineTo(x2, y(y2))
      ..strokePath();
  }

  void circle(double cx, double cy, double r, PdfColor c) {
    g
      ..setFillColor(c)
      ..drawEllipse(cx, y(cy), r, r)
      ..fillPath();
  }

  void rect(double x, double top, double w, double hh, PdfColor c) {
    g
      ..setFillColor(c)
      ..drawRect(x, y(top + hh), w, hh)
      ..fillPath();
  }

  void moveTo(double x, double yy) => g.moveTo(x, y(yy));
  void lineTo(double x, double yy) => g.lineTo(x, y(yy));
  void curveTo(double x1, double y1, double x2, double y2, double x3, double y3) => g.curveTo(x1, y(y1), x2, y(y2), x3, y(y3));

  /// A rotated ellipse (cairo's rotate: positive = clockwise on the page) as a sub-path.
  void ellipse(double cx, double cy, double rx, double ry, double angle, {bool reverse = false}) {
    const k = 0.5522847498;
    final ca = math.cos(angle), sa = math.sin(angle);
    (double, double) pt(double ux, double uy) {
      final x = ux * rx, yy = uy * ry;
      return (cx + x * ca - yy * sa, cy + x * sa + yy * ca);
    }

    var quads = <List<(double, double)>>[
      [(1, k), (k, 1), (0, 1)],
      [(-k, 1), (-1, k), (-1, 0)],
      [(-1, -k), (-k, -1), (0, -1)],
      [(k, -1), (1, -k), (1, 0)],
    ];
    var start = (1.0, 0.0);
    if (reverse) {
      quads = [
        [(1, -k), (k, -1), (0, -1)],
        [(-k, -1), (-1, -k), (-1, 0)],
        [(-1, k), (-k, 1), (0, 1)],
        [(k, 1), (1, k), (1, 0)],
      ];
      start = (1.0, 0.0);
    }
    final s = pt(start.$1, start.$2);
    moveTo(s.$1, s.$2);
    for (final q in quads) {
      final a = pt(q[0].$1, q[0].$2), b = pt(q[1].$1, q[1].$2), c = pt(q[2].$1, q[2].$2);
      curveTo(a.$1, a.$2, b.$1, b.$2, c.$1, c.$2);
    }
    g.closePath();
  }

  String clean(String s) => unicode
      ? s
      : String.fromCharCodes(s.runes.map((r) => r <= 0xff ? r : (r == 0x2019 || r == 0x2018 ? 0x27 : (r == 0x201c || r == 0x201d ? 0x22 : (r == 0x2013 || r == 0x2014 ? 0x2d : (r == 0x266f ? 0x23 : (r == 0x266d ? 0x62 : 0x3f)))))));

  double width(String s, double size, {bool strong = false}) => s.isEmpty ? 0 : (strong ? bold : sans).stringMetrics(clean(s)).advanceWidth * size;

  /// [s] cut with "…" to fit [max].
  String fit(String s, double size, double max, {bool strong = false}) {
    if (width(s, size, strong: strong) <= max) return s;
    final ell = unicode ? '…' : '...';
    final runes = s.runes.toList();
    var n = runes.length;
    while (n > 0 && width('${String.fromCharCodes(runes.take(n))}$ell', size, strong: strong) > max) {
      n--;
    }
    return '${String.fromCharCodes(runes.take(n)).trimRight()}$ell';
  }

  /// [s] with its top at [top] (as a Pango layout is placed); returns its width.
  double text(String s, double x, double top, double size, PdfColor c, {bool strong = false, bool center = false, bool right = false, double? maxWidth}) {
    var t = maxWidth == null ? s : fit(s, size, math.max(4, maxWidth), strong: strong);
    t = clean(t);
    if (t.isEmpty) return 0;
    final font = strong ? bold : sans;
    final w = width(t, size, strong: strong);
    var xx = x;
    if (center) {
      xx -= w / 2;
    } else if (right) {
      xx -= w;
    }
    // a Pango layout's line is about 1.17 × the size; the baseline at the font's ascent in it
    final base = top + size * (0.085 + font.ascent);
    g
      ..setFillColor(c)
      ..drawString(font, size, t, xx, y(base));
    return w;
  }
}

class _Painter {
  _Painter(this.pen, this.lay);
  final _Pen pen;
  final NotesLayout lay;
  static const gap = notesGap;

  double _stepY(num step) => -step * gap / 2;

  void trebleClef(double x0, double y0, {required bool eight}) {
    final cx = x0 + gap * 1.35;
    final yG4 = y0 + _stepY(2), yE4 = y0 + _stepY(0), yF5 = y0 + _stepY(8);
    pen
      ..moveTo(cx + gap * 0.15, yG4 + gap * 0.48)
      ..curveTo(cx - gap * 0.65, yG4 + gap * 0.42, cx - gap * 0.72, yG4 - gap * 0.55, cx + gap * 0.05, yG4 - gap * 0.52)
      ..curveTo(cx + gap * 0.78, yG4 - gap * 0.48, cx + gap * 0.82, yE4 + gap * 0.12, cx + gap * 0.08, yE4 + gap * 0.22)
      ..curveTo(cx - gap * 0.82, yE4 + gap * 0.32, cx - gap * 0.92, yG4 - gap * 1.05, cx + gap * 0.05, yF5 + gap * 0.45)
      ..curveTo(cx + gap * 0.62, yF5 - gap * 0.15, cx + gap * 0.42, yF5 - gap * 1.25, cx + gap * 0.04, yF5 - gap * 1.22)
      ..curveTo(cx - gap * 0.28, yF5 - gap * 1.18, cx - gap * 0.22, yF5 - gap * 0.10, cx + gap * 0.02, yE4 + gap * 1.08)
      ..curveTo(cx + gap * 0.10, yE4 + gap * 1.55, cx - gap * 0.42, yE4 + gap * 1.62, cx - gap * 0.46, yE4 + gap * 1.28);
    pen.g
      ..setStrokeColor(_ink)
      ..setLineWidth(math.max(1.45, gap * 0.17))
      ..setLineCap(PdfLineCap.round)
      ..setLineJoin(PdfLineJoin.round)
      ..strokePath();
    pen.circle(cx - gap * 0.46, yE4 + gap * 1.24, gap * 0.16, _ink);
    if (eight) {
      final fs = math.max(5.5, gap * 0.95);
      pen.text('8', cx, yE4 + gap * 1.6, fs, _ink, strong: true, center: true);
    }
  }

  void bassClef(double x0, double y0) {
    final cx = x0 + gap * 1.05;
    final yF3 = y0 + _stepY(6), yA3 = y0 + _stepY(8), yG2 = y0 + _stepY(0);
    pen.circle(cx - gap * 0.20, yF3, gap * 0.3, _ink);
    pen
      ..moveTo(cx - gap * 0.20, yF3)
      ..curveTo(cx - gap * 0.15, yA3 - gap * 0.15, cx + gap * 0.95, yA3 - gap * 0.12, cx + gap * 0.92, yF3 + gap * 0.35)
      ..curveTo(cx + gap * 0.88, yF3 + gap * 1.45, cx + gap * 0.22, yG2 - gap * 0.15, cx - gap * 0.38, yG2 + gap * 0.18);
    pen.g
      ..setStrokeColor(_ink)
      ..setLineWidth(math.max(1.65, gap * 0.20))
      ..setLineCap(PdfLineCap.round)
      ..setLineJoin(PdfLineJoin.round)
      ..strokePath();
    pen.circle(cx + gap * 1.32, y0 + _stepY(7), gap * 0.16, _ink);
    pen.circle(cx + gap * 1.32, y0 + _stepY(5), gap * 0.16, _ink);
    final fs = math.max(5.5, gap * 0.95);
    pen.text('8', cx + gap * 0.30, yG2 + gap * 0.45, fs, _ink, strong: true, center: true);
  }

  /// +1 sharp, -1 flat, 0 natural, centred at (cx, cy); [size] about one staff space.
  void accidental(int kind, double cx, double cy, double size) {
    final s = size * 0.46;
    final thin = math.max(1.05, size * 0.115);
    if (kind > 0) {
      pen.line(cx - s * .36, cy - s * 1.25, cx - s * .36, cy + s * 1.25, _ink, thin, round: true);
      pen.line(cx + s * .36, cy - s * 1.35, cx + s * .36, cy + s * 1.15, _ink, thin, round: true);
      final bar = math.max(1.4, size * 0.16);
      pen.line(cx - s * .85, cy - s * .25, cx + s * .85, cy - s * .55, _ink, bar, round: true);
      pen.line(cx - s * .85, cy + s * .55, cx + s * .85, cy + s * .25, _ink, bar, round: true);
    } else if (kind < 0) {
      pen.line(cx - s * .35, cy - s * 1.55, cx - s * .35, cy + s * .72, _ink, thin, round: true);
      pen
        ..moveTo(cx - s * .35, cy - s * .05)
        ..curveTo(cx + s * .75, cy - s * .42, cx + s * .78, cy + s * .42, cx - s * .35, cy + s * .72);
      pen.g
        ..setStrokeColor(_ink)
        ..setLineWidth(thin)
        ..setLineCap(PdfLineCap.round)
        ..strokePath();
    } else {
      pen.line(cx - s * .35, cy - s * 1.35, cx - s * .35, cy + s * .48, _ink, thin, round: true);
      pen.line(cx + s * .35, cy - s * .48, cx + s * .35, cy + s * 1.35, _ink, thin, round: true);
      final bar = math.max(1.3, size * 0.15);
      pen.line(cx - s * .35, cy - s * .32, cx + s * .35, cy - s * .52, _ink, bar);
      pen.line(cx - s * .35, cy + s * .52, cx + s * .35, cy + s * .32, _ink, bar);
    }
  }

  /// One system: the bottom staff line at y0.
  void system(NotesSystem s, double top) {
    const x0 = _marginX;
    final y0 = top + lay.staffOffset(s);
    final right = x0 + lay.contentW;
    for (var k = 0; k < 5; k++) {
      pen.line(x0, y0 - k * gap, right, y0 - k * gap, _ink, .6);
    }
    if (lay.clef == NotationClef.bass8vb) {
      bassClef(x0, y0);
    } else {
      trebleClef(x0, y0, eight: lay.clef == NotationClef.treble8vb);
    }
    final sig = lay.sig;
    var hx = x0 + gap * 3.4;
    if (sig.fifths != 0) {
      final bass = lay.clef == NotationClef.bass8vb;
      final steps = bass ? (sig.fifths > 0 ? KeySignature.bassSharpSteps : KeySignature.bassFlatSteps) : (sig.fifths > 0 ? KeySignature.sharpSteps : KeySignature.flatSteps);
      for (var k = 0; k < math.min(7, sig.fifths.abs()); k++) {
        accidental(sig.fifths > 0 ? 1 : -1, hx + k * gap * .9 + gap * .3, y0 + _stepY(steps[k]), gap * .95);
      }
      hx += sig.fifths.abs() * gap * .9 + gap * .6;
    }
    if (s.first) {
      // the time signature: each digit fills two staff spaces
      for (final (n, st) in [(lay.grid.beatsPerBar, 6), (lay.source.beatUnit, 2)]) {
        final size = gap * 2.15;
        final mid = y0 + _stepY(st);
        // the digits' height is about .73 of the size: centred on the step
        pen.text('$n', hx + gap * .9, mid + size * .365 - size * (0.085 + pen.bold.ascent), size, _ink, strong: true, center: true);
      }
    }
    double? ty;
    if (lay.tabLines > 0) {
      ty = y0 + NotesLayout.below(s) + 8;
      for (var k = 0; k < lay.tabLines; k++) {
        pen.line(x0, ty + k * notesTabGap, right, ty + k * notesTabGap, _soft, .5);
      }
      const letters = 'TAB';
      final mid = ty + (lay.tabLines - 1) * notesTabGap / 2;
      for (var k = 0; k < 3; k++) {
        pen.text(letters[k], x0 + gap * 1.2, mid - 9.5 + k * 6.2, 6.5, _ink, strong: true, center: true);
      }
    }
    final head = lay.headWidth(s.first);
    final bw = (lay.contentW - head) / s.bars.length;
    var bx = x0 + head;
    for (var k = 0; k < s.bars.length; k++) {
      bar(s.bars[k], bx, bx + bw, y0, ty, top, firstInSystem: k == 0);
      bx += bw;
    }
    final bottom = ty != null ? ty + (lay.tabLines - 1) * notesTabGap : y0;
    final topLine = y0 - 4 * gap;
    pen.line(x0, topLine, x0, bottom, _ink, .8);
    if (s.bars.isNotEmpty && s.bars.last == lay.bars.length - 1) {
      pen.line(right - 3, topLine, right - 3, bottom, _ink, .6);
      pen.line(right - .8, topLine, right - .8, bottom, _ink, 1.6);
    }
  }

  void _xs(List<NotesPlaced> row, double x1, double x2) {
    const padL = gap * 1.3, padR = gap * .9;
    final weights = [for (final p in row) NotesLayout.weight(p)];
    final total = weights.fold<double>(0, (a, b) => a + b);
    final avail = (x2 - x1) - padL - padR;
    var x = x1 + padL;
    for (var i = 0; i < row.length; i++) {
      row[i].x = x + (row[i].acc != null ? gap * .6 : 0);
      x += avail * weights[i] / (total == 0 ? 1 : total);
    }
  }

  void bar(int b, double x1, double x2, double y0, double? ty, double top, {required bool firstInSystem}) {
    final row = lay.placed[b];
    _xs(row, x1, x2);
    final bottom = ty != null ? ty + (lay.tabLines - 1) * notesTabGap : y0;
    pen.line(x2, y0 - 4 * gap, x2, bottom, _ink, .8);
    if (firstInSystem) {
      // the bar number over the clef (clear of the notes)
      pen.text('${b + 1}', _marginX, y0 - 4 * gap - gap * 1.6 - 9, 6.5, _soft);
    }
    // chord names
    for (final (slot, chord) in lay.marks[b] ?? const <(int, Chord)>[]) {
      final x = _slotX(row, slot, x1, x2);
      final shown = notesChordShown(lay.source, chord);
      pen.text(chordName(shown, lay.source.naming), x - 2, top + 1, 9.5, _accent, strong: true, maxWidth: (x2 - x) + 20);
    }
    final groups = beamGroups(lay.bars[b]);
    final inGroup = <int, int>{
      for (var gi = 0; gi < groups.length; gi++)
        for (final i in groups[gi]) i: gi,
    };
    final stems = <int, bool>{};
    for (var i = 0; i < row.length; i++) {
      final p = row[i];
      final e = p.event;
      if (e.isRest) {
        rest(p, y0);
        continue;
      }
      final up = inGroup.containsKey(i) ? _stemUp([for (final j in groups[inGroup[i]!]) row[j]]) : p.step < 4;
      note(p, y0, up, flag: !inGroup.containsKey(i));
      stems[i] = up;
      final fret = p.fret;
      if (fret != null && ty != null) {
        final (string, f) = fret;
        final yy = ty + (lay.tabLines - 1 - string) * notesTabGap;
        const size = 7.5;
        final w = pen.width('$f', size, strong: true);
        pen.rect(p.x - w / 2 - 1, yy - size * .45, w + 2, size * .9, PdfColors.white);
        pen.text('$f', p.x, yy - size * .6, size, _ink, strong: true, center: true);
      }
    }
    for (final grp in groups) {
      beam([for (final j in grp) row[j]], y0, stems[grp.first] ?? true);
    }
    // ties: to the next note; into the next bar (its first note is at its left padding), and a
    // tie arriving at the first bar of a system starts at the clef
    for (var i = 0; i < row.length; i++) {
      final p = row[i];
      if (p.event.isRest) continue;
      final below = stems[i] ?? true;
      final y = y0 - p.step * gap / 2 + (below ? gap * .55 : -gap * .55);
      if (i == 0 && firstInSystem && p.event.tied) tie(x1 - gap * 1.4, p.x - gap * .75, y, below);
      if (!p.event.tie) continue;
      var xa = p.x + gap * .75;
      var xb = i + 1 < row.length ? row[i + 1].x - gap * .75 : x2 + gap * .55;
      if (xb - xa < gap * .9) {
        // close neighbours (16ths): the tie from the middle of one head to the next
        xa = p.x + gap * .2;
        xb = (i + 1 < row.length ? row[i + 1].x : x2 + gap * 1.3) - gap * .2;
      }
      tie(xa, xb, y, below);
    }
  }

  void tie(double xa, double xb, double y, bool below) {
    final d = below ? 1 : -1;
    final h = math.min(gap * .9, math.max(gap * .4, (xb - xa) * .18)) * d;
    pen
      ..moveTo(xa, y)
      ..curveTo(xa + (xb - xa) * .25, y + h, xa + (xb - xa) * .75, y + h, xb, y)
      ..curveTo(xa + (xb - xa) * .75, y + h * .7, xa + (xb - xa) * .25, y + h * .7, xa, y);
    pen.g
      ..setFillColor(_ink)
      ..fillPath();
  }

  static bool _stemUp(List<NotesPlaced> group) => group.fold<int>(0, (s, p) => s + p.step) / group.length < 4;

  void note(NotesPlaced p, double y0, bool up, {required bool flag}) {
    final e = p.event;
    final y = y0 - p.step * gap / 2;
    const rx = gap * .62, ry = gap * .43;
    // ledger lines
    if (p.step <= -2) {
      for (var st = -2; st >= p.step; st -= 2) {
        pen.line(p.x - rx * 1.6, y0 - st * gap / 2, p.x + rx * 1.6, y0 - st * gap / 2, _ink, .7);
      }
    } else if (p.step >= 10) {
      for (var st = 10; st <= p.step; st += 2) {
        pen.line(p.x - rx * 1.6, y0 - st * gap / 2, p.x + rx * 1.6, y0 - st * gap / 2, _ink, .7);
      }
    }
    if (p.acc != null) accidental(p.acc!, p.x - rx - gap * .75, y, gap * .95);
    final hollow = e.base >= 8;
    pen.ellipse(p.x, y, rx, ry, -0.35);
    if (hollow) pen.ellipse(p.x, y, rx * .62, ry * .5, -0.35, reverse: true);
    pen.g
      ..setFillColor(_ink)
      ..fillPath(evenOdd: hollow);
    if (e.dots > 0) {
      final dy = y - (p.step % 2 == 0 ? gap / 2 : 0);
      pen.circle(p.x + rx + gap * .5, dy, gap * .17, _ink);
    }
    if (e.base >= 16) return;
    final sx = up ? p.x + rx * .93 : p.x - rx * .93;
    const length = gap * 3.4;
    final mid = y0 - 4 * gap / 2;
    var end = up ? y - length : y + length;
    // stems from far ledger notes reach the middle line
    end = up ? math.min(end, mid) : math.max(end, mid);
    if (flag || e.base > 2) pen.line(sx, y, sx, end, _ink, .75);
    if (flag && e.base <= 2) {
      final n = e.base == 2 ? 1 : 2;
      final d = up ? 1 : -1;
      for (var k = 0; k < n; k++) {
        final fy = end + k * gap * .75 * d;
        pen
          ..moveTo(sx, fy)
          ..curveTo(sx + gap * .9, fy + d * gap * .6, sx + gap * 1.1, fy + d * gap * 1.4, sx + gap * .45, fy + d * gap * 2.1)
          ..curveTo(sx + gap * .85, fy + d * gap * 1.3, sx + gap * .6, fy + d * gap * .9, sx, fy + d * gap * .55);
        pen.g
          ..setFillColor(_ink)
          ..fillPath();
      }
    }
  }

  void beam(List<NotesPlaced> group, double y0, bool up) {
    final heads = [for (final p in group) y0 - p.step * gap / 2];
    final xs = [for (final p in group) up ? p.x + gap * .62 * .93 : p.x - gap * .62 * .93];
    final d = up ? -1 : 1;
    const length = gap * 3.2;
    final yA = heads.first + d * length, yB = heads.last + d * length;
    final slope = ((yB - yA) / math.max(1.0, xs.last - xs.first)).clamp(-.25, .25);
    double beamY(double x, [double shift = 0]) => yA + slope * (x - xs.first) + shift;
    // every stem at least `length` long: move the beam away from the heads
    var shift = 0.0;
    for (var i = 0; i < xs.length; i++) {
      final need = heads[i] + d * length - beamY(xs[i]);
      if ((up && need < shift) || (!up && need > shift)) shift = need;
    }
    const th = gap * .48;
    for (var i = 0; i < xs.length; i++) {
      pen.line(xs[i], heads[i], xs[i], beamY(xs[i], shift), _ink, .75);
    }
    void seg(double xa, double xb, double off) {
      final ya = beamY(xa, shift) - d * off, yb = beamY(xb, shift) - d * off;
      pen
        ..moveTo(xa, ya)
        ..lineTo(xb, yb)
        ..lineTo(xb, yb + (up ? th : -th))
        ..lineTo(xa, ya + (up ? th : -th));
      pen.g
        ..closePath()
        ..setFillColor(_ink)
        ..fillPath();
    }

    seg(xs.first - .35, xs.last + .35, 0);
    // the second beam of the 16ths: between neighbours, a stub for a lone one
    const off = th + gap * .28;
    final n = group.length;
    for (var k = 0; k < n; k++) {
      if (group[k].event.base != 1) continue;
      final next = k + 1 < n && group[k + 1].event.base == 1;
      final prev = k > 0 && group[k - 1].event.base == 1;
      if (next) {
        seg(xs[k] - .35, xs[k + 1] + .35, off);
      } else if (!prev) {
        if (k + 1 < n) {
          seg(xs[k] - .35, xs[k] + gap * 1.1, off);
        } else {
          seg(xs[k] - gap * 1.1, xs[k] + .35, off);
        }
      }
    }
  }

  void rest(NotesPlaced p, double y0) {
    final e = p.event;
    final x = p.x;
    double sy(num st) => y0 - st * gap / 2;
    if (e.barRest || e.base == 16) {
      pen.rect(x - gap * .6, sy(6), gap * 1.2, gap * .5, _ink);
    } else if (e.base == 8) {
      pen.rect(x - gap * .6, sy(4) - gap * .5, gap * 1.2, gap * .5, _ink);
    } else if (e.base == 4) {
      pen
        ..moveTo(x - gap * .25, sy(7.2))
        ..lineTo(x + gap * .35, sy(5.6))
        ..lineTo(x - gap * .2, sy(4.2))
        ..lineTo(x + gap * .35, sy(2.6))
        ..curveTo(x - gap * .3, sy(3.0), x - gap * .45, sy(1.9), x + gap * .05, sy(1.4));
      pen.g
        ..setStrokeColor(_ink)
        ..setLineWidth(gap * .32)
        ..setLineJoin(PdfLineJoin.round)
        ..setLineCap(PdfLineCap.round)
        ..strokePath();
    } else {
      final n = e.base == 2 ? 1 : 2;
      const top = 5.0;
      for (var k = 0; k < n; k++) {
        final cy = sy(top - k * 2);
        final cx = x - gap * .35 - k * gap * .2;
        pen.circle(cx, cy, gap * .22, _ink);
        pen
          ..moveTo(cx, cy + gap * .1)
          ..curveTo(x - gap * .05 - k * gap * .2, cy + gap * .25, x + gap * .25 - k * gap * .2, cy, x + gap * .4 - k * gap * .2, cy - gap * .25);
        pen.g
          ..setStrokeColor(_ink)
          ..setLineWidth(gap * .16)
          ..setLineCap(PdfLineCap.butt)
          ..strokePath();
      }
      pen.line(x + gap * .4, sy(top) - gap * .25, x - gap * .15 - (n - 1) * gap * .4, sy(top - 2 * n - .5), _ink, gap * .16);
    }
    if (e.dots > 0) pen.circle(x + gap * .9, sy(5), gap * .17, _ink);
  }

  double _slotX(List<NotesPlaced> row, int slot, double x1, double x2) {
    for (var k = 0; k < row.length; k++) {
      final p = row[k];
      final e = p.event;
      final span = e.barRest ? lay.grid.barSlots : e.value;
      if (e.slot <= slot && slot < e.slot + (e.barRest ? 1 << 30 : e.value)) {
        final nx = k + 1 < row.length ? row[k + 1].x : x2 - gap;
        return p.x + (nx - p.x) * (slot - e.slot) / math.max(1, span) - gap * .5;
      }
    }
    return x1 + gap;
  }
}

String _asPlayedNote(NotesSource s) {
  final parts = [
    if (s.transpose != 0) trf('transposed {0}', [s.transpose > 0 ? '+${s.transpose}' : '${s.transpose}']),
    if (s.tab == 'guitar' && s.capo > 0) trf('tab with capo {0}', [s.capo]),
    tr('concert pitch'),
  ];
  return trf('As played: {0}', [parts.join(', ')]);
}

void _drawPage(_Pen pen, NotesLayout lay, int n, _Painter painter) {
  final source = lay.source;
  if (n == 1) {
    var yy = _marginY;
    pen.text(source.title, _marginX, yy, 18, _ink, strong: true, maxWidth: lay.contentW);
    yy += 18 * 1.2 + 2;
    if (source.artist != null) {
      pen.text(source.artist!, _marginX, yy, 11, _soft, maxWidth: lay.contentW);
      yy += 16;
    }
    final facts = [
      source.instrumentName,
      if (source.key != null) trf('Key {0}', [keyName(source.key, source.naming)]),
      if (source.tempo case final t? when t.isFinite && t > 0) trf('{0} BPM', [t.round()]),
      '${lay.grid.beatsPerBar}/${source.beatUnit}',
    ];
    pen.text(facts.join(' · '), _marginX, yy, 10.5, _ink, strong: true, maxWidth: lay.contentW);
    yy += 16;
    pen.text(_asPlayedNote(source), _marginX, yy, 8.5, _soft, maxWidth: lay.contentW);
    // in its own room above the first system (see headerHeight), not over bar 1
    if (lay.line.isEmpty) pen.text(tr('No notes found for this instrument.'), _marginX, yy + 16, 10, _soft);
  }
  for (final (top, s) in lay.pages[n - 1]) {
    painter.system(s, top);
  }
  final total = lay.pages.length;
  final fy = lay.height - _marginY + 4;
  final made = tr('Made with Maprisma Chords');
  pen.text(made, _marginX, fy, 8, _soft);
  final end = ' · $n/$total';
  final ew = pen.width(end, 8), mw = pen.width(made, 8);
  final room = math.max(10.0, lay.contentW - ew - mw - 24);
  final name = pen.fit('${source.title} – ${source.instrumentName}', 8, room);
  final tw = pen.width(name, 8);
  pen.text(name, lay.width - _marginX - ew - tw, fy, 8, _soft);
  pen.text(end, lay.width - _marginX, fy, 8, _soft, right: true);
}

/// The Notes PDF of [source] as bytes ([fonts]: the system's, else the built-in ones).
Future<Uint8List> buildNotesPdf(NotesSource source, {String paper = 'a4', PdfFonts? fonts, bool compress = true}) async {
  final lay = NotesLayout(source, paper: paper);
  final doc = PdfDocument(compress: compress);
  final f = fonts ?? PdfFonts.system();
  PdfFont font(pw.Font? ttf, PdfFont Function() builtIn) => ttf is pw.TtfFont ? PdfTtfFont(doc, ttf.data) : builtIn();
  final sans = font(f.sans, () => PdfFont.helvetica(doc));
  final bold = font(f.sansBold ?? f.sans, () => PdfFont.helveticaBold(doc));
  final unicode = f.sans is pw.TtfFont;
  String meta(String s) => s.replaceAll(RegExp(r'[\x00-\x1f]'), ' ');
  PdfInfo(doc, title: meta('${source.title} – ${source.instrumentName}'), author: source.artist == null ? null : meta(source.artist!), creator: 'Maprisma Chords');
  final format = paper == 'letter' ? PdfPageFormat.letter : PdfPageFormat.a4;
  for (var n = 1; n <= lay.pages.length; n++) {
    final page = PdfPage(doc, pageFormat: format);
    final pen = _Pen(page.getGraphics(), lay.height, sans, bold, unicode);
    _drawPage(pen, lay, n, _Painter(pen, lay));
  }
  return doc.save();
}

// --- saving ------------------------------------------------------------------------------------

/// The most UTF-8 bytes of one name part (title or instrument): with the other part, " – ",
/// " (999)" and ".pdf" a name stays under the 255-byte limit.
const notesSafeNameBytes = 100;

String _safe(String s) {
  var t = dropInvisible(s).replaceAll(RegExp(r'[/\\\x00-\x1f\x7f-\x9f]'), ' ').trim().replaceAll(RegExp(r'\s+'), ' ');
  if (t.isEmpty || t.startsWith('.')) return '';
  final runes = t.runes.toList();
  if (runes.length > 80) t = String.fromCharCodes(runes.take(80));
  while (utf8.encode(t).length > notesSafeNameBytes) {
    final r = t.runes.toList();
    t = String.fromCharCodes(r.take(r.length - 1));
  }
  return t.trimRight();
}

/// `<title> – <instrument>` without path characters (no extension).
String notesFileName(String title, String instrumentName) => '${_safe(title).isEmpty ? 'song' : _safe(title)} – ${_safe(instrumentName).isEmpty ? 'notes' : _safe(instrumentName)}';

/// Writes [data] as a new private file in [folder]: `<name>.pdf`, else `<name> (2).pdf` …,
/// never over a file. Like the song and rhythm exports, the folder must be this user's own
/// and not writable by others (made `0700` when missing), and is pinned by its descriptor.
String saveNotesPdf(String folder, String name, List<int> data) {
  final dir = PrivateFolder.open(folder);
  try {
    for (var n = 1; n < 1000; n++) {
      final file = n == 1 ? '$name.pdf' : '$name ($n).pdf';
      if (dir.taken(file)) continue;
      try {
        dir.writeNew(file, data);
        return p.join(dir.path, file);
      } on FileSystemException catch (e) {
        if (e.osError?.errorCode == 17) continue; // made meanwhile: the next number
        rethrow;
      }
    }
    throw FileSystemException('too many files with this name', p.join(dir.path, '$name.pdf'));
  } finally {
    dir.close();
  }
}

/// Builds the Notes PDF of [instrument] (an id of [notesInstruments]) for the open song, saves
/// it in the export folder and says where (a notice); the path, or null.
Future<String?> exportNotesPdf(ChordsModel m, String instrument, Map<String, dynamic> settings) async {
  try {
    final source = notesSource(m, instrument, naming: namingOf(settings['note_names'] as String?));
    if (source == null || source.notes.isEmpty) {
      m.notice(tr('No notes found for this instrument.'));
      return null;
    }
    final data = await buildNotesPdf(source, paper: settings['paper'] == 'letter' ? 'letter' : 'a4');
    final path = saveNotesPdf(m.services.exportDir, notesFileName(source.title, source.instrumentName), data);
    m.notice(trf('Saved as {0}', [homeShort(path)]));
    return path;
  } on Object catch (e) {
    m.notice(exportFolderProblem(e, m.services.exportDir) ?? trf('The PDF could not be saved: {0}', ['$e']));
    return null;
  }
}
