// Band instrument timeline painters for Practice:
// - BassLanePainter: 4-string bass guitar tab (G, D, A, E — high G on top), fret chips with
//   sustain bars, lighting up under the play line.
// - DrumsLanePainter: 3 percussion rows (Hi-hat ×, Snare ◆, Kick ●) scaled by hit velocity,
//   flashing cleanly as hits cross the play line.
import 'dart:math';

import 'package:flutter/material.dart';

import 'app_look.dart';
import 'core_bridge.dart';
import 'model.dart';
import 'timeline_view.dart';

/// 4-string Bass tab lane (high G on top, low E on bottom), synced to [TimelineClock].
class BassLanePainter extends CustomPainter {
  BassLanePainter({
    required this.clock,
    required this.seconds,
    required this.scheme,
    required this.radius,
    required this.scaler,
    required this.fretStyle,
    required this.labelStyle,
  }) : super(repaint: clock);

  final TimelineClock clock;
  final double seconds;
  final ColorScheme scheme;
  final double radius;
  final TextScaler scaler;
  final TextStyle fretStyle, labelStyle;

  PracticeController get p => clock.p;

  static const _labels = ['E', 'A', 'D', 'G'];

  static double minHeight(TextScaler scaler) {
    final chip = SoloLanePainter.chipText(scaler);
    return 3 * chip * 1.15 + 2 * (chip / 2 + 6);
  }

  double _pad(Size size) => max(max(AppSpace.sm, size.height * .10), SoloLanePainter.chipText(scaler, fretStyle.fontSize ?? 12) / 2 + 4);

  double stringY(int string, Size size) {
    final pad = _pad(size);
    final gap = (size.height - 2 * pad) / 3;
    return pad + (3 - string) * gap;
  }

  /// Currently sounding bass note index into `p.bassTab`, or -1.
  int get current => p.bassNoteAt(clock.highlight);

  @override
  void paint(Canvas canvas, Size size) {
    final g = TimelineGeometry(size.width, seconds, clock.t);
    final all = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.drawRRect(all, Paint()..color = scheme.surfaceContainerLow);
    canvas.save();
    canvas.clipRRect(all);

    paintTimelineGrid(canvas, size, g, p, scheme);

    // 4 bass strings (thicker towards low E).
    final line = Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .48);
    for (var s = 0; s < 4; s++) {
      final y = stringY(s, size);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), line..strokeWidth = 1.2 + (3 - s) * .25);
    }

    final pad = _pad(size);
    final gap = (size.height - 2 * pad) / 3;
    final chipH = min(gap * .88, SoloLanePainter.chipText(scaler, fretStyle.fontSize ?? 12));
    final lit = current;
    final notes = p.bassTab;

    var i = _firstBassFrom(notes, g.from - 30);
    for (; i < notes.length && notes[i].start <= g.to; i++) {
      final n = notes[i];
      final x1 = g.xOf(n.start), x2 = g.xOf(n.end);
      if (x2 < -40) continue;
      final y = stringY(n.string, size);
      final on = i == lit;
      final past = n.end <= clock.highlight;

      if (x2 - x1 > chipH) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTRB(x1, y - chipH * .20, x2, y + chipH * .20), Radius.circular(chipH * .20)),
          Paint()..color = scheme.secondary.withValues(alpha: on ? .75 : (past ? .16 : .34)),
        );
      }
      final tp = TextPainter(
        text: TextSpan(
          text: '${n.fret}',
          style: fretStyle.copyWith(color: on ? scheme.onPrimary : (past ? scheme.onSurfaceVariant : scheme.onSurface)),
        ),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final w = max(chipH, tp.width + 8);
      final chip = RRect.fromRectAndRadius(Rect.fromLTWH(x1 - w / 2, y - chipH / 2, w, chipH), Radius.circular(min(radius, chipH / 2)));
      canvas.drawRRect(chip, Paint()..color = on ? scheme.primary : (past ? scheme.surfaceContainerHigh : scheme.surfaceContainerHighest));
      canvas.drawRRect(
        chip,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = on ? scheme.primary : scheme.outline.withValues(alpha: past ? .4 : .8),
      );
      tp.paint(canvas, Offset(x1 - tp.width / 2, y - tp.height / 2));
    }

    // Left string labels gutter.
    final names = [
      for (var s = 0; s < 4; s++)
        TextPainter(
          text: TextSpan(text: _labels[s], style: labelStyle.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600)),
          textDirection: TextDirection.ltr,
          textScaler: scaler,
        )..layout(),
    ];
    final gutter = names.map((t) => t.width).reduce(max) + 10;
    canvas.drawRect(Rect.fromLTWH(0, 0, gutter, size.height), Paint()..color = scheme.surfaceContainerLow.withValues(alpha: .92));
    for (var s = 0; s < 4; s++) {
      names[s].paint(canvas, Offset(5, stringY(s, size) - names[s].height / 2));
    }

    canvas.restore();
    paintPlayLine(canvas, size, g, scheme);
  }

  static int _firstBassFrom(List<BassTabNote> list, double t) {
    var lo = 0, hi = list.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid].start < t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  @override
  bool shouldRepaint(BassLanePainter old) => true;
}

/// 3-row Drums / Groove lane (Hi-hat ×, Snare ◆, Kick ●), synced to [TimelineClock].
class DrumsLanePainter extends CustomPainter {
  DrumsLanePainter({
    required this.clock,
    required this.seconds,
    required this.scheme,
    required this.radius,
    required this.scaler,
    required this.labelStyle,
    this.hatLabel = 'Hat',
    this.snareLabel = 'Snare',
    this.kickLabel = 'Kick',
  }) : super(repaint: clock);

  final TimelineClock clock;
  final double seconds;
  final ColorScheme scheme;
  final double radius;
  final TextScaler scaler;
  final TextStyle labelStyle;
  final String hatLabel, snareLabel, kickLabel;

  PracticeController get p => clock.p;

  List<String> get _labels => [hatLabel, snareLabel, kickLabel];

  static double minHeight(TextScaler scaler) => max(76.0, scaler.scale(12) * 5.6);

  double _rowY(int row, Size size) {
    final pad = max(14.0, size.height * .20);
    final gap = (size.height - 2 * pad) / 2;
    return pad + row * gap;
  }

  static int _rowOf(DrumKind kind) => switch (kind) {
    DrumKind.hat => 0,
    DrumKind.snare => 1,
    DrumKind.kick => 2,
  };

  @override
  void paint(Canvas canvas, Size size) {
    final g = TimelineGeometry(size.width, seconds, clock.t);
    final all = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.drawRRect(all, Paint()..color = scheme.surfaceContainerLow);
    canvas.save();
    canvas.clipRRect(all);

    paintTimelineGrid(canvas, size, g, p, scheme);

    final linePaint = Paint()
      ..color = scheme.onSurfaceVariant.withValues(alpha: .35)
      ..strokeWidth = 1;
    for (var r = 0; r < 3; r++) {
      final y = _rowY(r, size);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), linePaint);
    }

    final hits = p.drums;
    var i = _firstHitFrom(hits, g.from);
    for (; i < hits.length && hits[i].time <= g.to; i++) {
      final h = hits[i];
      final x = g.xOf(h.time);
      final y = _rowY(_rowOf(h.kind), size);
      final dt = (h.time - clock.highlight).abs();
      final on = dt <= 0.085;
      final past = h.time < clock.highlight - 0.085;
      final r = (4.0 + 3.2 * h.velocity) * (on ? 1.25 : 1.0);
      final col = on
          ? scheme.primary
          : (past
                ? scheme.onSurfaceVariant.withValues(alpha: .42)
                : switch (h.kind) {
                    DrumKind.kick => scheme.primary.withValues(alpha: .88),
                    DrumKind.snare => scheme.tertiary.withValues(alpha: .90),
                    DrumKind.hat => scheme.onSurface.withValues(alpha: .78),
                  });

      if (on) {
        canvas.drawCircle(Offset(x, y), r * 1.9, Paint()..color = scheme.primary.withValues(alpha: .22));
      }
      switch (h.kind) {
        case DrumKind.kick:
          canvas.drawCircle(Offset(x, y), r, Paint()..color = col);
        case DrumKind.snare:
          final diamond = Path()
            ..moveTo(x, y - r * 1.15)
            ..lineTo(x + r * 1.15, y)
            ..lineTo(x, y + r * 1.15)
            ..lineTo(x - r * 1.15, y)
            ..close();
          canvas.drawPath(diamond, Paint()..color = col);
        case DrumKind.hat:
          final xp = Paint()
            ..color = col
            ..strokeWidth = on ? 2.1 : 1.6
            ..strokeCap = StrokeCap.round;
          canvas.drawLine(Offset(x - r * .85, y - r * .85), Offset(x + r * .85, y + r * .85), xp);
          canvas.drawLine(Offset(x + r * .85, y - r * .85), Offset(x - r * .85, y + r * .85), xp);
      }
    }

    // Left gutter: HH / SD / BD labels.
    final names = [
      for (var r = 0; r < 3; r++)
        TextPainter(
          text: TextSpan(text: _labels[r], style: labelStyle.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600)),
          textDirection: TextDirection.ltr,
          textScaler: scaler,
        )..layout(),
    ];
    final gutter = names.map((t) => t.width).reduce(max) + 10;
    canvas.drawRect(Rect.fromLTWH(0, 0, gutter, size.height), Paint()..color = scheme.surfaceContainerLow.withValues(alpha: .92));
    for (var r = 0; r < 3; r++) {
      names[r].paint(canvas, Offset(5, _rowY(r, size) - names[r].height / 2));
    }

    canvas.restore();
    paintPlayLine(canvas, size, g, scheme);
  }

  static int _firstHitFrom(List<DrumHit> hits, double t) {
    var lo = 0, hi = hits.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (hits[mid].time < t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  @override
  bool shouldRepaint(DrumsLanePainter old) => true;
}

/// Spells a MIDI pitch (e.g. `69` → `A4`, `66` → `F#4` or `Sol#4`) in the chosen [naming].
String _spellMidi(int midi, NoteNaming naming, {bool preferFlat = false}) {
  final name = Note(midi % 12, preferFlat: preferFlat).spell(naming: naming);
  final oct = (midi ~/ 12) - 1;
  return '$name$oct';
}

String _romanPosition(int pos) => switch (pos) {
  3 => 'III',
  5 => 'V',
  7 => 'VII',
  _ => '',
};

/// 4-string Violin solo lane (high E on top down to G), showing spelled pitch chips with
/// sustain bars and position shifts (III / V / VII), synced to [TimelineClock].
class ViolinLanePainter extends CustomPainter {
  ViolinLanePainter({
    required this.clock,
    required this.seconds,
    required this.scheme,
    required this.radius,
    required this.scaler,
    required this.fretStyle,
    required this.labelStyle,
    required this.talking,
    required this.noteNames,
  }) : super(repaint: clock);

  final TimelineClock clock;
  final double seconds;
  final ColorScheme scheme;
  final double radius;
  final TextScaler scaler;
  final TextStyle fretStyle, labelStyle;
  final String talking;
  final NoteNaming noteNames;

  PracticeController get p => clock.p;

  static const _labels = ['G', 'D', 'A', 'E'];

  static double minHeight(TextScaler scaler) {
    final chip = SoloLanePainter.chipText(scaler);
    return 3 * chip * 1.2 + 2 * (chip / 2 + 8);
  }

  double _pad(Size size) => max(max(AppSpace.sm, size.height * .11), SoloLanePainter.chipText(scaler, fretStyle.fontSize ?? 12) / 2 + 5);

  double stringY(int string, Size size) {
    final pad = _pad(size);
    final gap = (size.height - 2 * pad) / 3;
    return pad + (3 - string) * gap;
  }

  /// Currently sounding violin note index into `p.violinNotes`, or -1.
  int get current => p.violinNoteAt(clock.highlight);

  @override
  void paint(Canvas canvas, Size size) {
    final g = TimelineGeometry(size.width, seconds, clock.t);
    final all = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.drawRRect(all, Paint()..color = scheme.surfaceContainerLow);
    canvas.save();
    canvas.clipRRect(all);

    for (final s in p.solos) {
      if (s.instrument != null && s.instrument != 'violin') continue;
      final x1 = g.xOf(s.start), x2 = g.xOf(s.end);
      if (x2 < 0 || x1 > size.width) continue;
      canvas.drawRect(Rect.fromLTRB(x1, 0, x2, size.height), Paint()..color = scheme.tertiary.withValues(alpha: .10));
    }

    final names = [
      for (var s = 0; s < 4; s++)
        TextPainter(
          text: TextSpan(text: _labels[s], style: labelStyle.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600)),
          textDirection: TextDirection.ltr,
          textScaler: scaler,
        )..layout(),
    ];
    final gutter = names.map((t) => t.width).reduce(max) + 10;

    for (final s in p.talks) {
      final x1 = g.xOf(s.start), x2 = g.xOf(s.end);
      if (x2 < 0 || x1 > size.width) continue;
      canvas.drawRect(Rect.fromLTRB(x1, 0, x2, size.height), Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .08));
      final tp = TextPainter(
        text: TextSpan(text: talking, style: labelStyle.copyWith(color: scheme.onSurfaceVariant, fontStyle: FontStyle.italic)),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: max(0, x2 - x1 - 8));
      tp.paint(canvas, Offset(max(x1 + 4, min(gutter + 4, x2 - tp.width - 4)), 2));
    }

    paintTimelineGrid(canvas, size, g, p, scheme);

    // 4 violin strings (thinner towards high E).
    final line = Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .46);
    for (var s = 0; s < 4; s++) {
      final y = stringY(s, size);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), line..strokeWidth = 1.0 + (3 - s) * .20);
    }

    final pad = _pad(size);
    final gap = (size.height - 2 * pad) / 3;
    final chipH = min(gap * .86, SoloLanePainter.chipText(scaler, fretStyle.fontSize ?? 12));
    final lit = current;
    final notes = p.violinNotes;
    final preferFlat = p.soundingKey?.root.preferFlat ?? false;
    var lastPos = 1;

    var i = _firstViolinFrom(notes, g.from - 30);
    for (; i < notes.length && notes[i].start <= g.to; i++) {
      final n = notes[i];
      final x1 = g.xOf(n.start), x2 = g.xOf(n.end);
      if (x2 < -40) continue;
      final y = stringY(n.string, size);
      final on = i == lit;
      final past = n.end <= clock.highlight;
      final talk = i < p.violinInTalk.length && p.violinInTalk[i];

      if (x2 - x1 > chipH) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTRB(x1, y - chipH * .20, x2, y + chipH * .20), Radius.circular(chipH * .20)),
          Paint()..color = scheme.tertiary.withValues(alpha: on ? .78 : (talk ? .10 : (past ? .16 : .34))),
        );
      }
      final label = _spellMidi(n.midi, noteNames, preferFlat: preferFlat);
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: fretStyle.copyWith(
            fontSize: (fretStyle.fontSize ?? 12) * .92,
            color: on ? scheme.onPrimary : (talk ? scheme.onSurfaceVariant.withValues(alpha: .55) : (past ? scheme.onSurfaceVariant : scheme.onSurface)),
          ),
        ),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final w = max(chipH, tp.width + 8);
      final chip = RRect.fromRectAndRadius(Rect.fromLTWH(x1 - w / 2, y - chipH / 2, w, chipH), Radius.circular(min(radius, chipH / 2)));
      canvas.drawRRect(chip, Paint()..color = on ? scheme.primary : (talk ? SoloLanePainter.talkChip(scheme) : (past ? scheme.surfaceContainerHigh : scheme.surfaceContainerHighest)));
      canvas.drawRRect(
        chip,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = n.semitones == 0 ? 1.5 : 1.0
          ..color = on ? scheme.primary : (n.semitones == 0 ? scheme.tertiary : scheme.outline.withValues(alpha: talk ? .25 : (past ? .4 : .8))),
      );
      tp.paint(canvas, Offset(x1 - tp.width / 2, y - tp.height / 2));

      if (n.position >= 3 && n.position != lastPos) {
        final posLabel = _romanPosition(n.position);
        if (posLabel.isNotEmpty) {
          final ptp = TextPainter(
            text: TextSpan(text: posLabel, style: labelStyle.copyWith(fontSize: 9, fontWeight: FontWeight.w700, color: scheme.tertiary)),
            textDirection: TextDirection.ltr,
          )..layout();
          final py = max(1.0, y - chipH / 2 - ptp.height);
          ptp.paint(canvas, Offset(x1 - ptp.width / 2, py));
        }
      }
      if (n.position > 0) lastPos = n.position;
    }

    canvas.drawRect(Rect.fromLTWH(0, 0, gutter, size.height), Paint()..color = scheme.surfaceContainerLow.withValues(alpha: .92));
    for (var s = 0; s < 4; s++) {
      names[s].paint(canvas, Offset(5, stringY(s, size) - names[s].height / 2));
    }

    canvas.restore();
    paintPlayLine(canvas, size, g, scheme);
  }

  static int _firstViolinFrom(List<ViolinNote> list, double t) {
    var lo = 0, hi = list.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid].start < t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  @override
  bool shouldRepaint(ViolinLanePainter old) => true;
}

/// Compact pitch-ribbon lane for Keys / Lead melodic notes, synced to [TimelineClock].
class KeysLanePainter extends CustomPainter {
  KeysLanePainter({
    required this.clock,
    required this.seconds,
    required this.scheme,
    required this.radius,
    required this.scaler,
    required this.fretStyle,
    required this.labelStyle,
    required this.noteNames,
    this.instrument = 'keys',
  }) : super(repaint: clock);

  final TimelineClock clock;
  final double seconds;
  final ColorScheme scheme;
  final double radius;
  final TextScaler scaler;
  final TextStyle fretStyle, labelStyle;
  final NoteNaming noteNames;
  final String instrument;

  PracticeController get p => clock.p;

  int get current => p.melodyNoteAt(p.melodyFor(instrument), clock.highlight);

  static double minHeight(TextScaler scaler) => max(88.0, scaler.scale(12) * 6.5);

  @override
  void paint(Canvas canvas, Size size) {
    final g = TimelineGeometry(size.width, seconds, clock.t);
    final all = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.drawRRect(all, Paint()..color = scheme.surfaceContainerLow);
    canvas.save();
    canvas.clipRRect(all);

    paintTimelineGrid(canvas, size, g, p, scheme);

    final notes = p.melodyFor(instrument);
    var loMidi = 48, hiMidi = 84;
    if (notes.isNotEmpty) {
      var minM = 127, maxM = 0;
      for (final n in notes) {
        if (n.midi < minM) minM = n.midi;
        if (n.midi > maxM) maxM = n.midi;
      }
      loMidi = max(24, minM - 3);
      hiMidi = min(108, max(maxM + 3, loMidi + 12));
    }
    final pad = max(12.0, size.height * .12);
    double midiY(int m) {
      final frac = ((m - loMidi) / max(1, hiMidi - loMidi)).clamp(0.0, 1.0);
      return size.height - pad - frac * (size.height - 2 * pad);
    }

    // Octave C guide lines.
    final guide = Paint()
      ..color = scheme.onSurfaceVariant.withValues(alpha: .32)
      ..strokeWidth = 1;
    final cLabels = <(double, TextPainter)>[];
    for (var m = ((loMidi + 11) ~/ 12) * 12; m <= hiMidi; m += 12) {
      final y = midiY(m);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), guide);
      final tp = TextPainter(
        text: TextSpan(text: _spellMidi(m, noteNames), style: labelStyle.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600)),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
      )..layout();
      cLabels.add((y, tp));
    }

    final chipH = min(20.0, SoloLanePainter.chipText(scaler, fretStyle.fontSize ?? 12));
    final lit = current;
    final preferFlat = p.soundingKey?.root.preferFlat ?? false;
    for (var i = 0; i < notes.length; i++) {
      final n = notes[i];
      if (n.start > g.to) break;
      if (n.end < g.from - 2) continue;
      final x1 = g.xOf(n.start), x2 = g.xOf(n.end);
      final y = midiY(n.midi);
      final on = i == lit;
      final past = n.end <= clock.highlight;
      final barW = max(chipH, x2 - x1);
      final bar = RRect.fromRectAndRadius(Rect.fromLTWH(x1, y - chipH / 2, barW, chipH), Radius.circular(min(radius, chipH / 2)));
      canvas.drawRRect(bar, Paint()..color = on ? scheme.primary : (past ? scheme.surfaceContainerHigh : scheme.surfaceContainerHighest));
      canvas.drawRRect(
        bar,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = on ? scheme.primary : scheme.outline.withValues(alpha: past ? .4 : .8),
      );
      final tp = TextPainter(
        text: TextSpan(
          text: _spellMidi(n.midi, noteNames, preferFlat: preferFlat),
          style: fretStyle.copyWith(fontSize: (fretStyle.fontSize ?? 12) * .88, color: on ? scheme.onPrimary : (past ? scheme.onSurfaceVariant : scheme.onSurface)),
        ),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout(maxWidth: max(0, barW - 6));
      tp.paint(canvas, Offset(x1 + 4, y - tp.height / 2));
    }

    if (cLabels.isNotEmpty) {
      final gutter = cLabels.map((e) => e.$2.width).reduce(max) + 10;
      canvas.drawRect(Rect.fromLTWH(0, 0, gutter, size.height), Paint()..color = scheme.surfaceContainerLow.withValues(alpha: .92));
      for (final (y, tp) in cLabels) {
        tp.paint(canvas, Offset(5, y - tp.height / 2));
      }
    }

    canvas.restore();
    paintPlayLine(canvas, size, g, scheme);
  }

  @override
  bool shouldRepaint(KeysLanePainter old) => true;
}
