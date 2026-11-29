// Standard musical notation lane for Practice's Timeline: a 5-line staff supporting
// guitar treble 8vb, concert treble (violin/keys), and bass guitar F-clef 8vb, with vector
// clefs, key signature from the song's sounding key, diatonic noteheads with ledger lines,
// bar-scoped accidentals, stems, flags, 8va/8vb brackets and sustain guides, scrolling in
// lockstep with the chords and solo lanes.
import 'dart:math';

import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'model.dart';
import 'timeline_view.dart';

/// Clef used to render the notation lane for the chosen instrument.
enum NotationClef { treble8vb, treble, bass8vb }

/// Clef for timeline instrument id (`guitar`/`guitar1`/`guitar2`/`all` → treble 8vb,
/// `violin`/`saxophone`/`trumpet`/`flute`/`keys`/`lead` → concert treble, `bass` → bass F-clef 8vb).
NotationClef clefForInstrument(String instrument) => switch (instrument) {
  'violin' || 'saxophone' || 'trumpet' || 'flute' || 'keys' || 'lead' => NotationClef.treble,
  'bass' => NotationClef.bass8vb,
  _ => NotationClef.treble8vb,
};

/// Standard rhythm duration class for one notehead.
enum NoteDurationKind { whole, half, quarter, eighth, sixteenth }

/// Key signature on the treble or bass staff: positive = sharps (1..7), negative = flats (-1..-7).
class KeySignature {
  const KeySignature(this.fifths);

  /// Circle-of-fifths count (`-7..+7`): positive = sharps, negative = flats, 0 = C major / A minor.
  final int fifths;

  /// Order of sharp letters (F, C, G, D, A, E, B) as C=0..B=6.
  static const sharpLetters = [3, 0, 4, 1, 5, 2, 6];

  /// Order of flat letters (B, E, A, D, G, C, F) as C=0..B=6.
  static const flatLetters = [6, 2, 5, 1, 4, 0, 3];

  /// Treble-clef staff steps (E4 = 0, F5 = 8) where each sharp sits.
  static const sharpSteps = [8, 5, 9, 6, 3, 7, 4];

  /// Treble-clef staff steps (E4 = 0, F5 = 8) where each flat sits.
  static const flatSteps = [4, 7, 3, 6, 2, 5, 1];

  /// Bass-clef staff steps (G2 = 0, A3 = 8) where each sharp sits.
  static const bassSharpSteps = [6, 3, 7, 4, 1, 5, 2];

  /// Bass-clef staff steps (G2 = 0, A3 = 8) where each flat sits.
  static const bassFlatSteps = [2, 5, 1, 4, 0, 3, -1];

  /// Alteration (`-1`, `0`, `+1`) applied by this key signature to diatonic letter `0..6` (C..B).
  int alterationForLetter(int letter) {
    if (fifths > 0) {
      for (var i = 0; i < fifths && i < 7; i++) {
        if (sharpLetters[i] == letter) return 1;
      }
    } else if (fifths < 0) {
      final count = -fifths;
      for (var i = 0; i < count && i < 7; i++) {
        if (flatLetters[i] == letter) return -1;
      }
    }
    return 0;
  }

  /// Key signature for [key] (null → C major / 0 accidentals).
  static KeySignature forKey(MusicalKey? key) {
    if (key == null) return const KeySignature(0);
    // Relative major pitch class (minor tonic + 3 semitones).
    final majorPc = key.mode == KeyMode.minor ? (key.root.pitchClass + 3) % 12 : key.root.pitchClass;
    final flat = key.root.preferFlat;
    final fifths = switch (majorPc) {
      0 => 0, // C / Am
      7 => 1, // G / Em
      2 => 2, // D / Bm
      9 => 3, // A / F#m
      4 => 4, // E / C#m
      11 => 5, // B / G#m
      6 => flat ? -6 : 6, // Gb/Ebm vs F#/D#m
      1 => -5, // Db / Bbm
      8 => -4, // Ab / Fm
      3 => -3, // Eb / Cm
      10 => -2, // Bb / Gm
      5 => -1, // F / Dm
      _ => 0,
    };
    return KeySignature(fifths);
  }
}

/// Diatonic placement of one written MIDI pitch on the treble staff.
class StaffNote {
  const StaffNote({required this.step, required this.accidental, this.alteration = 0});

  /// Diatonic step relative to E4 (bottom line = 0, G4 = 2, B4 = 4, D5 = 6, F5 = 8).
  final int step;

  /// Explicit accidental to print relative to the key signature alone: `-1` = ♭, `0` = ♮,
  /// `+1` = ♯, `null` = covered by the key signature (no symbol needed).
  final int? accidental;

  /// Absolute pitch alteration of this spelled note (`-1` = flat, `0` = natural, `+1` = sharp),
  /// used for bar-scoped accidental cancellation/persistence.
  final int alteration;
}

/// Diatonic letter (`C=0..B=6`) for a treble-staff [step] relative to E4 (`0` = E = `2`).
int diatonicLetterOfStep(int step) => ((step + 2) % 7 + 7) % 7;

/// Diatonic letter (`C=0..B=6`) for a bass-staff [step] relative to G2 (`0` = G = `4`).
int diatonicLetterOfBassStep(int step) => ((step + 4) % 7 + 7) % 7;

int? _letterOfPitchName(String name) {
  if (name.isEmpty) return null;
  return switch (name[0].toUpperCase()) {
    'C' => 0,
    'D' => 1,
    'E' => 2,
    'F' => 3,
    'G' => 4,
    'A' => 5,
    'B' => 6,
    _ => null,
  };
}

StaffNote _staffNoteForWrittenMidi(
  int written,
  KeySignature sig, {
  required int refOctave,
  required int refLetter,
  MusicalKey? key,
}) {
  final pc = ((written % 12) + 12) % 12;
  final octave = (written ~/ 12) - 1;
  // Natural pitch class for each letter C=0, D=1, E=2, F=3, G=4, A=5, B=6.
  const naturalPc = [0, 2, 4, 5, 7, 9, 11];

  // 1. Prefer a letter whose key-signature pitch matches this exact pitch class (no accidental!).
  for (var letter = 0; letter < 7; letter++) {
    final sigAlt = sig.alterationForLetter(letter);
    if ((naturalPc[letter] + sigAlt + 12) % 12 == pc) {
      var oct = octave;
      if (letter == 0 && sigAlt == -1 && pc == 11) oct += 1; // Cb in next octave
      if (letter == 6 && sigAlt == 1 && pc == 0) oct -= 1; // B# in previous octave
      final step = (oct - refOctave) * 7 + letter - refLetter;
      return StaffNote(step: step, accidental: null, alteration: sigAlt);
    }
  }

  // 2. Raised leading tone in a minor key (harmonic minor V chord): spell on the 7th scale degree.
  if (key != null && key.mode == KeyMode.minor && pc == (key.root.pitchClass + 11) % 12) {
    final tonicLetter = _letterOfPitchName(key.root.name);
    if (tonicLetter != null) {
      final letter = (tonicLetter + 6) % 7;
      final diff = (pc - naturalPc[letter] + 12) % 12;
      if (diff == 0 || diff == 1 || diff == 11) {
        final alt = diff == 11 ? -1 : diff;
        var oct = octave;
        if (letter == 6 && alt == 1 && pc == 0) oct -= 1; // B#
        if (letter == 0 && alt == -1 && pc == 11) oct += 1; // Cb
        final step = (oct - refOctave) * 7 + letter - refLetter;
        final sigAlt = sig.alterationForLetter(letter);
        return StaffNote(step: step, accidental: alt == sigAlt ? null : alt, alteration: alt);
      }
    }
  }

  // 3. Natural pitch class whose letter was altered by the key signature → print natural (♮).
  for (var letter = 0; letter < 7; letter++) {
    if (naturalPc[letter] == pc) {
      final step = (octave - refOctave) * 7 + letter - refLetter;
      return StaffNote(step: step, accidental: 0, alteration: 0);
    }
  }

  // 4. Chromatic note outside the key signature: spell with flats in flat keys, sharps otherwise.
  final useFlat = sig.fifths < 0;
  const sharpMap = {1: 0, 3: 1, 6: 3, 8: 4, 10: 5}; // C#, D#, F#, G#, A#
  const flatMap = {1: 1, 3: 2, 6: 4, 8: 5, 10: 6}; // Db, Eb, Gb, Ab, Bb
  final letter = (useFlat ? flatMap[pc] : sharpMap[pc])!;
  final alt = useFlat ? -1 : 1;
  final step = (octave - refOctave) * 7 + letter - refLetter;
  return StaffNote(step: step, accidental: alt, alteration: alt);
}

/// Maps [soundingMidi] (guitar concert pitch, written one octave higher on treble clef `8vb`)
/// to its diatonic staff step, key-relative accidental, and absolute alteration under [sig].
StaffNote staffNoteForGuitarMidi(int soundingMidi, KeySignature sig, {MusicalKey? key}) =>
    _staffNoteForWrittenMidi(soundingMidi + 12, sig, refOctave: 4, refLetter: 2, key: key);

/// Maps [soundingMidi] (violin / keys concert pitch on standard treble clef, E4 = step 0)
/// to its diatonic staff step, key-relative accidental, and absolute alteration under [sig].
StaffNote staffNoteForConcertMidi(int soundingMidi, KeySignature sig, {MusicalKey? key}) =>
    _staffNoteForWrittenMidi(soundingMidi, sig, refOctave: 4, refLetter: 2, key: key);

/// Maps [soundingMidi] (bass guitar concert pitch, written one octave higher on bass F-clef `8vb`,
/// G2 = step 0, F3 = step 6, A3 = step 8) to its diatonic staff step and accidental under [sig].
StaffNote staffNoteForBassMidi(int soundingMidi, KeySignature sig, {MusicalKey? key}) =>
    _staffNoteForWrittenMidi(soundingMidi + 12, sig, refOctave: 2, refLetter: 4, key: key);

/// Maps [soundingMidi] for the given [clef] to its diatonic staff placement.
StaffNote staffNoteForClef(int soundingMidi, NotationClef clef, KeySignature sig, {MusicalKey? key}) => switch (clef) {
  NotationClef.treble8vb => staffNoteForGuitarMidi(soundingMidi, sig, key: key),
  NotationClef.treble => staffNoteForConcertMidi(soundingMidi, sig, key: key),
  NotationClef.bass8vb => staffNoteForBassMidi(soundingMidi, sig, key: key),
};

/// Resolves which accidental (`-1`, `0`, `+1`, or `null`) should be printed for each note in
/// [notes], enforcing standard bar-scoped accidental persistence and cancellation across [bars].
List<int?> resolveBarAccidentals(List<StaffNote> notes, List<int> bars, KeySignature sig) {
  final out = List<int?>.filled(notes.length, null);
  final barAlts = <int, int>{};
  int? curBar;
  for (var i = 0; i < notes.length; i++) {
    final b = bars[i];
    if (curBar != b) {
      barAlts.clear();
      curBar = b;
    }
    final sn = notes[i];
    final activeAlt = barAlts[sn.step] ?? sig.alterationForLetter(diatonicLetterOfStep(sn.step));
    if (activeAlt != sn.alteration) {
      out[i] = sn.alteration;
      barAlts[sn.step] = sn.alteration;
    }
  }
  return out;
}

/// Rhythm classification of a note lasting [durationSeconds] at [beatLength] seconds per beat.
NoteDurationKind noteDurationKind(double durationSeconds, double beatLength) {
  final beats = beatLength > 0 ? durationSeconds / beatLength : durationSeconds * 2;
  if (beats >= 3.0) return NoteDurationKind.whole;
  if (beats >= 1.5) return NoteDurationKind.half;
  if (beats >= 0.75) return NoteDurationKind.quarter;
  if (beats >= 0.375) return NoteDurationKind.eighth;
  return NoteDurationKind.sixteenth;
}

/// Real musical notation lane (treble 8vb, concert treble, or bass F-clef 8vb, key signature,
/// noteheads, stems, flags, ledgers, and 8va/8vb brackets).
class NotationLanePainter extends CustomPainter {
  NotationLanePainter({
    required this.clock,
    required this.seconds,
    required this.scheme,
    required this.radius,
    required this.scaler,
    required this.labelStyle,
    required this.talking,
    this.instrument = 'all',
  }) : super(repaint: clock);

  final TimelineClock clock;
  final double seconds;
  final ColorScheme scheme;
  final double radius;
  final TextScaler scaler;
  final TextStyle labelStyle;
  final String talking;
  final String instrument;

  PracticeController get p => clock.p;

  NotationClef get clef => clefForInstrument(instrument);

  /// The note lit (sounding under the play line), -1 when none.
  int get current => switch (instrument) {
    'all' => p.noteAt(clock.highlight),
    'guitar' || 'guitar1' || 'guitar2' || 'guitar3' => p.tabNoteAt(p.tabFor(instrument), p.inTalkFor(instrument), clock.highlight),
    'violin' => p.violinNoteAt(clock.highlight),
    'bass' => p.bassNoteAt(clock.highlight),
    _ => p.melodyNoteAt(p.melodyFor(instrument), clock.highlight),
  };

  /// Least height where the 5-line staff and ledger lines remain crisp and readable.
  static double minHeight(TextScaler scaler) => max(112.0, scaler.scale(12) * 8.5);

  /// Distance between two adjacent staff lines (`2` diatonic steps), sized so the full
  /// standard guitar range E3 (`step = -7`) through C6 (`step = 12`) fits with ledger lines.
  double _lineGap(Size size) => (size.height / 12.2).clamp(6.0, 12.2);

  /// Y position of diatonic [step] (`0` = bottom line, `4` = middle line, `8` = top line).
  double stepY(int step, Size size) {
    final gap = _lineGap(size);
    // Guitar 8vb sits slightly lower (3 ledger lines below E4); concert treble & bass sit centered.
    final staffCenter = size.height * (clef == NotationClef.treble8vb ? 0.45 : 0.50);
    return staffCenter - (step - 4) * (gap / 2);
  }

  /// Width of the left clef + key-signature gutter.
  double gutterWidth(Size size, KeySignature sig) {
    final gap = _lineGap(size);
    final accCount = sig.fifths.abs();
    return gap * 3.1 + (accCount > 0 ? accCount * gap * 0.85 + gap * 0.5 : 0);
  }

  int _noteCount() => switch (instrument) {
    'all' => p.tab.length,
    'guitar' || 'guitar1' || 'guitar2' || 'guitar3' => p.tabFor(instrument).length,
    'violin' => p.violinNotes.length,
    'bass' => p.bassTab.length,
    _ => p.melodyFor(instrument).length,
  };

  ({double start, double end, int midi, bool playable, bool talk}) _noteAt(int i) => switch (instrument) {
    'all' => (
      start: p.tab[i].start,
      end: p.tab[i].end,
      midi: p.tab[i].midi,
      playable: p.tab[i].isPlayable,
      talk: i < p.inTalk.length && p.inTalk[i],
    ),
    'guitar' || 'guitar1' || 'guitar2' || 'guitar3' => () {
      final list = p.tabFor(instrument);
      final talks = p.inTalkFor(instrument);
      final n = list[i];
      return (start: n.start, end: n.end, midi: n.midi, playable: n.isPlayable, talk: i < talks.length && talks[i]);
    }(),
    'violin' => () {
      final n = p.violinNotes[i];
      return (start: n.start, end: n.end, midi: n.midi, playable: true, talk: i < p.violinInTalk.length && p.violinInTalk[i]);
    }(),
    'bass' => () {
      final n = p.bassTab[i];
      return (start: n.start, end: n.end, midi: n.midi, playable: true, talk: false);
    }(),
    _ => () {
      final n = p.melodyFor(instrument)[i];
      return (start: n.start, end: n.end, midi: n.midi, playable: true, talk: p.talks.any((x) => x.containsTime(n.start)));
    }(),
  };

  int _firstNoteFrom(double t, int count) {
    var lo = 0, hi = count;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_noteAt(mid).start < t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final g = TimelineGeometry(size.width, seconds, clock.t);
    final sig = KeySignature.forKey(p.soundingKey);
    final gap = _lineGap(size);
    final gutter = gutterWidth(size, sig);

    final all = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.drawRRect(all, Paint()..color = scheme.surfaceContainerLow);
    canvas.save();
    canvas.clipRRect(all);

    // Solo sections shaded (filtered to this instrument when tagged), talking marked.
    for (final s in p.solos) {
      if (instrument != 'all' && instrument != 'bass' && s.instrument != null && s.instrument != instrument) continue;
      final x1 = g.xOf(s.start), x2 = g.xOf(s.end);
      if (x2 < 0 || x1 > size.width) continue;
      canvas.drawRect(Rect.fromLTRB(x1, 0, x2, size.height), Paint()..color = scheme.primary.withValues(alpha: .09));
    }
    for (final s in p.talks) {
      final x1 = g.xOf(s.start), x2 = g.xOf(s.end);
      if (x2 < 0 || x1 > size.width) continue;
      canvas.drawRect(Rect.fromLTRB(x1, 0, x2, size.height), Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .08));
      final tp = TextPainter(
        text: TextSpan(
          text: talking,
          style: labelStyle.copyWith(color: scheme.onSurfaceVariant, fontStyle: FontStyle.italic),
        ),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: max(0, x2 - x1 - 8));
      tp.paint(canvas, Offset(max(x1 + 4, min(gutter + 4, x2 - tp.width - 4)), 2));
    }

    // Shared bar lines, beat ticks, and A–B loop.
    paintTimelineGrid(canvas, size, g, p, scheme);

    // The five staff lines: steps 0, 2, 4, 6, 8.
    final staffPaint = Paint()
      ..color = scheme.onSurfaceVariant.withValues(alpha: .48)
      ..strokeWidth = 1.0;
    for (var line = 0; line < 5; line++) {
      final y = stepY(line * 2, size);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), staffPaint);
    }

    // Notes in view (with bar-scoped accidental persistence/cancellation and 8va/8vb octave shifts
    // instead of clamping high/low pitches to a wrong staff position).
    final count = _noteCount();
    final lit = current;
    final beatLen = p.beatLength;
    final rx = gap * 0.62;
    final ry = gap * 0.45;
    final ledgerPaint = Paint()..strokeWidth = 1.05;
    final isBass = clef == NotationClef.bass8vb;

    int barOf(double t) {
      if (p.beats.isNotEmpty) {
        final b = p.beatAt(t);
        return b < 0 ? -1 : b ~/ PracticeController.beatsPerBar;
      }
      return (t / max(0.25, beatLen * PracticeController.beatsPerBar)).floor();
    }

    // Start scanning from the beginning of the bar containing g.from so earlier accidentals
    // in the first visible bar are active.
    var scanFrom = g.from - max(4.0, beatLen * PracticeController.beatsPerBar * 2);
    if (p.beats.isNotEmpty) {
      final b0 = p.beatAt(g.from);
      if (b0 >= 0) {
        final barStartBeat = (b0 ~/ PracticeController.beatsPerBar) * PracticeController.beatsPerBar;
        scanFrom = min(scanFrom, p.beats[barStartBeat] - 0.01);
      }
    }

    final barAlts = <int, int>{};
    int? curBar;
    // Collect octave-shifted runs (`8va` above step 12, `8vb` below step -7) for dashed brackets.
    final octSpans = <({int shift, double x1, double x2})>[];

    var i = _firstNoteFrom(scanFrom, count);
    for (; i < count; i++) {
      final n = _noteAt(i);
      if (n.start > g.to) break;
      if (!n.playable) continue;
      final sn = staffNoteForClef(n.midi, clef, sig, key: p.soundingKey);
      final bar = barOf(n.start);
      if (curBar != bar) {
        barAlts.clear();
        curBar = bar;
      }
      final letter = isBass ? diatonicLetterOfBassStep(sn.step) : diatonicLetterOfStep(sn.step);
      final activeAlt = barAlts[sn.step] ?? sig.alterationForLetter(letter);
      final int? printAcc = activeAlt == sn.alteration ? null : sn.alteration;
      if (printAcc != null) {
        barAlts[sn.step] = sn.alteration;
      }

      final x1 = g.xOf(n.start), x2 = g.xOf(n.end);
      if (x2 < -40) continue;

      // Shift extreme high/low notes by exact octaves with an 8va/8vb bracket (never falsify pitch).
      var drawStep = sn.step;
      var octShift = 0;
      while (drawStep > 12) {
        drawStep -= 7;
        octShift += 1;
      }
      while (drawStep < -7) {
        drawStep += 7;
        octShift -= 1;
      }
      if (octShift != 0) {
        final sx1 = x1 - rx;
        final sx2 = max(x2, x1 + rx * 2.2);
        if (octSpans.isNotEmpty && octSpans.last.shift == octShift && sx1 <= octSpans.last.x2 + gap * 3.5) {
          final prev = octSpans.removeLast();
          octSpans.add((shift: octShift, x1: prev.x1, x2: max(prev.x2, sx2)));
        } else {
          octSpans.add((shift: octShift, x1: sx1, x2: sx2));
        }
      }

      final y = stepY(drawStep, size);
      final on = i == lit;
      final past = n.end <= clock.highlight;
      final talk = n.talk;

      final color = on
          ? scheme.primary
          : (talk
                ? scheme.onSurfaceVariant.withValues(alpha: .42)
                : (past ? scheme.onSurfaceVariant.withValues(alpha: .72) : scheme.onSurface));

      // Subtle sustain bar behind long notes so exact hold length stays clear on the timeline.
      if (x2 - x1 > rx * 2.6) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTRB(x1 + rx * .6, y - ry * .42, x2, y + ry * .42), Radius.circular(ry * .42)),
          Paint()..color = scheme.primary.withValues(alpha: on ? .38 : (talk ? .08 : (past ? .11 : .20))),
        );
      }

      // Exact ledger lines whenever the drawn note sits outside the 5-line staff.
      ledgerPaint.color = color.withValues(alpha: on ? .85 : .55);
      if (drawStep <= -2) {
        for (var s = -2; s >= drawStep; s -= 2) {
          final ly = stepY(s, size);
          canvas.drawLine(Offset(x1 - rx * 1.45, ly), Offset(x1 + rx * 1.45, ly), ledgerPaint);
        }
      } else if (drawStep >= 10) {
        for (var s = 10; s <= drawStep; s += 2) {
          final ly = stepY(s, size);
          canvas.drawLine(Offset(x1 - rx * 1.45, ly), Offset(x1 + rx * 1.45, ly), ledgerPaint);
        }
      }

      // Soft accent halo behind the currently sounding note.
      if (on) {
        canvas.drawCircle(Offset(x1, y), rx * 1.9, Paint()..color = scheme.primary.withValues(alpha: .20));
      }

      // Explicit bar-scoped accidental to the left of the notehead.
      if (printAcc != null) {
        _drawAccidental(canvas, printAcc, Offset(x1 - rx * 2.0, y), gap, color);
      }

      // Notehead + stem + flags according to duration.
      final kind = noteDurationKind(n.end - n.start, beatLen);
      final hollow = kind == NoteDurationKind.whole || kind == NoteDurationKind.half;

      canvas.save();
      canvas.translate(x1, y);
      canvas.rotate(-0.30);
      final headRect = Rect.fromCenter(center: Offset.zero, width: rx * 2, height: ry * 2);
      if (hollow) {
        canvas.drawOval(headRect, Paint()..color = scheme.surfaceContainerLow);
        canvas.drawOval(
          headRect,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = max(1.5, gap * 0.17),
        );
      } else {
        canvas.drawOval(headRect, Paint()..color = color);
      }
      canvas.restore();

      if (kind != NoteDurationKind.whole) {
        final stemUp = drawStep < 4;
        final stemX = stemUp ? x1 + rx * 0.88 : x1 - rx * 0.88;
        final stemLen = gap * 3.1;
        // Extend stem to the middle line if the note is very far outside the staff.
        final midY = stepY(4, size);
        final rawEnd = stemUp ? min(y - stemLen, midY) : max(y + stemLen, midY);
        final stemEnd = rawEnd.clamp(3.0, size.height - 3.0).toDouble();
        canvas.drawLine(
          Offset(stemX, y),
          Offset(stemX, stemEnd),
          Paint()
            ..color = color
            ..strokeWidth = max(1.25, gap * 0.13)
            ..strokeCap = StrokeCap.round,
        );
        final flags = kind == NoteDurationKind.eighth ? 1 : (kind == NoteDurationKind.sixteenth ? 2 : 0);
        for (var f = 0; f < flags; f++) {
          final fy = stemUp ? stemEnd + f * gap * 0.55 : stemEnd - f * gap * 0.55;
          final dir = stemUp ? 1.0 : -1.0;
          final path = Path()
            ..moveTo(stemX, fy)
            ..cubicTo(
              stemX + gap * 0.65,
              fy + dir * gap * 0.35,
              stemX + gap * 0.85,
              fy + dir * gap * 0.95,
              stemX + gap * 0.25,
              fy + dir * gap * 1.45,
            );
          canvas.drawPath(
            path,
            Paint()
              ..color = color
              ..style = PaintingStyle.stroke
              ..strokeWidth = max(1.4, gap * 0.16)
              ..strokeCap = StrokeCap.round,
          );
        }
      }
    }

    // Draw crisp dashed 8va / 8vb brackets over/under octave-shifted runs.
    if (octSpans.isNotEmpty) {
      final bPaint = Paint()
        ..color = scheme.onSurfaceVariant.withValues(alpha: .82)
        ..strokeWidth = 1.0;
      for (final sp in octSpans) {
        final above = sp.shift > 0;
        final label = sp.shift >= 2 ? '15ma' : (sp.shift <= -2 ? '15mb' : (above ? '8va' : '8vb'));
        final tp = TextPainter(
          text: TextSpan(
            text: label,
            style: labelStyle.copyWith(
              fontSize: max(8.5, gap * 0.85),
              fontWeight: FontWeight.w700,
              fontStyle: FontStyle.italic,
              color: scheme.onSurfaceVariant,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        final by = above ? max(2.0, stepY(12, size) - tp.height - 2) : min(size.height - tp.height - 2, stepY(-7, size) + 2);
        final lx = max(gutter + 4, sp.x1);
        if (lx > sp.x2) continue;
        tp.paint(canvas, Offset(lx, by));
        final lineY = by + tp.height * 0.55;
        var dx = lx + tp.width + 4;
        while (dx < sp.x2) {
          canvas.drawLine(Offset(dx, lineY), Offset(min(dx + 4, sp.x2), lineY), bPaint);
          dx += 7;
        }
        canvas.drawLine(Offset(sp.x2, lineY), Offset(sp.x2, lineY + (above ? 4 : -4)), bPaint);
      }
    }

    // Left gutter: opaque backdrop + staff line stubs + clef + key signature.
    canvas.drawRect(Rect.fromLTWH(0, 0, gutter, size.height), Paint()..color = scheme.surfaceContainerLow.withValues(alpha: .94));
    for (var line = 0; line < 5; line++) {
      final y = stepY(line * 2, size);
      canvas.drawLine(Offset(4, y), Offset(gutter, y), staffPaint);
    }
    if (isBass) {
      _drawBassClef(canvas, size, gap, scheme.onSurfaceVariant);
    } else {
      _drawTrebleClef(canvas, size, gap, scheme.onSurfaceVariant, showEight: clef == NotationClef.treble8vb);
    }
    if (sig.fifths != 0) {
      final count = sig.fifths.abs();
      final steps = isBass
          ? (sig.fifths > 0 ? KeySignature.bassSharpSteps : KeySignature.bassFlatSteps)
          : (sig.fifths > 0 ? KeySignature.sharpSteps : KeySignature.flatSteps);
      final acc = sig.fifths > 0 ? 1 : -1;
      for (var k = 0; k < count && k < 7; k++) {
        final ax = gap * 2.9 + k * gap * 0.85;
        final ay = stepY(steps[k], size);
        _drawAccidental(canvas, acc, Offset(ax, ay), gap * 0.92, scheme.onSurfaceVariant);
      }
    }

    canvas.restore();
    paintPlayLine(canvas, size, g, scheme);
  }

  /// Crisp vector treble clef (G clef) anchored on G4 (step 2), optionally with `8` below (guitar 8vb).
  void _drawTrebleClef(Canvas canvas, Size size, double gap, Color color, {required bool showEight}) {
    final cx = gap * 1.35;
    final yG4 = stepY(2, size);
    final yE4 = stepY(0, size);
    final yF5 = stepY(8, size);

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.45, gap * 0.17)
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    // Classic G-clef spiral + upper loop + descending stem with bottom hook.
    final p = Path()
      // Inner curl around G4
      ..moveTo(cx + gap * 0.15, yG4 + gap * 0.48)
      ..cubicTo(cx - gap * 0.65, yG4 + gap * 0.42, cx - gap * 0.72, yG4 - gap * 0.55, cx + gap * 0.05, yG4 - gap * 0.52)
      ..cubicTo(cx + gap * 0.78, yG4 - gap * 0.48, cx + gap * 0.82, yE4 + gap * 0.12, cx + gap * 0.08, yE4 + gap * 0.22)
      ..cubicTo(cx - gap * 0.82, yE4 + gap * 0.32, cx - gap * 0.92, yG4 - gap * 1.05, cx + gap * 0.05, yF5 + gap * 0.45)
      // Upper teardrop loop above F5
      ..cubicTo(cx + gap * 0.62, yF5 - gap * 0.15, cx + gap * 0.42, yF5 - gap * 1.25, cx + gap * 0.04, yF5 - gap * 1.22)
      ..cubicTo(cx - gap * 0.28, yF5 - gap * 1.18, cx - gap * 0.22, yF5 - gap * 0.10, cx + gap * 0.02, yE4 + gap * 1.08)
      // Lower tail hook
      ..cubicTo(cx + gap * 0.10, yE4 + gap * 1.55, cx - gap * 0.42, yE4 + gap * 1.62, cx - gap * 0.46, yE4 + gap * 1.28);
    canvas.drawPath(p, stroke);
    canvas.drawCircle(Offset(cx - gap * 0.46, yE4 + gap * 1.24), max(1.3, gap * 0.14), Paint()..color = color);

    // Small "8" underneath for guitar 8vb clef when there is room.
    final eightY = yE4 + gap * 1.72;
    if (showEight && eightY + 8 < size.height) {
      final tp = TextPainter(
        text: TextSpan(
          text: '8',
          style: labelStyle.copyWith(
            fontSize: max(8.0, gap * 0.78),
            fontWeight: FontWeight.w700,
            fontStyle: FontStyle.italic,
            color: color,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(cx - tp.width / 2, eightY));
    }
  }

  /// Crisp vector bass F-clef anchored on F3 (step 6) with two dots straddling the F3 line and `8` below.
  void _drawBassClef(Canvas canvas, Size size, double gap, Color color) {
    final cx = gap * 1.05;
    final yF3 = stepY(6, size);
    final yA3 = stepY(8, size);
    final yG2 = stepY(0, size);

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.65, gap * 0.20)
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    canvas.drawCircle(Offset(cx - gap * 0.20, yF3), max(2.1, gap * 0.26), Paint()..color = color);
    final curve = Path()
      ..moveTo(cx - gap * 0.20, yF3)
      ..cubicTo(cx - gap * 0.15, yA3 - gap * 0.15, cx + gap * 0.95, yA3 - gap * 0.12, cx + gap * 0.92, yF3 + gap * 0.35)
      ..cubicTo(cx + gap * 0.88, yF3 + gap * 1.45, cx + gap * 0.22, yG2 - gap * 0.15, cx - gap * 0.38, yG2 + gap * 0.18);
    canvas.drawPath(curve, stroke);

    // Two classic dots in spaces 5 (E3) and 7 (G3) to the right of the curve.
    final dotR = max(1.45, gap * 0.16);
    canvas.drawCircle(Offset(cx + gap * 1.32, stepY(7, size)), dotR, Paint()..color = color);
    canvas.drawCircle(Offset(cx + gap * 1.32, stepY(5, size)), dotR, Paint()..color = color);

    final eightY = yG2 + gap * 0.55;
    if (eightY + 8 < size.height) {
      final tp = TextPainter(
        text: TextSpan(
          text: '8',
          style: labelStyle.copyWith(
            fontSize: max(8.0, gap * 0.78),
            fontWeight: FontWeight.w700,
            fontStyle: FontStyle.italic,
            color: color,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(cx + gap * 0.30 - tp.width / 2, eightY));
    }
  }

  /// Crisp vector accidental (`+1` sharp, `-1` flat, `0` natural) centered at [c].
  void _drawAccidental(Canvas canvas, int kind, Offset c, double gap, Color color) {
    final s = gap * 0.46;
    final p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = max(1.05, gap * 0.115)
      ..strokeCap = StrokeCap.round;

    if (kind > 0) {
      // Sharp (♯)
      canvas.drawLine(Offset(c.dx - s * .36, c.dy - s * 1.25), Offset(c.dx - s * .36, c.dy + s * 1.25), p);
      canvas.drawLine(Offset(c.dx + s * .36, c.dy - s * 1.35), Offset(c.dx + s * .36, c.dy + s * 1.15), p);
      final bar = Paint()
        ..color = color
        ..strokeWidth = max(1.4, gap * 0.16)
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(Offset(c.dx - s * .85, c.dy - s * .25), Offset(c.dx + s * .85, c.dy - s * .55), bar);
      canvas.drawLine(Offset(c.dx - s * .85, c.dy + s * .55), Offset(c.dx + s * .85, c.dy + s * .25), bar);
    } else if (kind < 0) {
      // Flat (♭)
      canvas.drawLine(Offset(c.dx - s * .35, c.dy - s * 1.55), Offset(c.dx - s * .35, c.dy + s * .72), p);
      final belly = Path()
        ..moveTo(c.dx - s * .35, c.dy - s * .05)
        ..cubicTo(c.dx + s * .75, c.dy - s * .42, c.dx + s * .78, c.dy + s * .42, c.dx - s * .35, c.dy + s * .72);
      canvas.drawPath(belly, p);
    } else {
      // Natural (♮)
      canvas.drawLine(Offset(c.dx - s * .35, c.dy - s * 1.35), Offset(c.dx - s * .35, c.dy + s * .48), p);
      canvas.drawLine(Offset(c.dx + s * .35, c.dy - s * .48), Offset(c.dx + s * .35, c.dy + s * 1.35), p);
      final bar = Paint()
        ..color = color
        ..strokeWidth = max(1.3, gap * 0.15);
      canvas.drawLine(Offset(c.dx - s * .35, c.dy - s * .32), Offset(c.dx + s * .35, c.dy - s * .52), bar);
      canvas.drawLine(Offset(c.dx - s * .35, c.dy + s * .52), Offset(c.dx + s * .35, c.dy + s * .32), bar);
    }
  }

  @override
  bool shouldRepaint(NotationLanePainter old) => true;
}
