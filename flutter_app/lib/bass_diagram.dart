// Compact 4-string Bass chord / arpeggio fretboard diagram (E A D G, standard tuning E1 A1 D2 G2),
// mirroring the visual footprint and theming of ChordDiagram and PianoChordDiagram.
import 'dart:math';

import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'theme.dart';

/// Standard 4-string bass open string pitch classes (`E=4, A=9, D=2, G=7`).
const bassOpenPcs = [4, 9, 2, 7];

/// Standard 4-string bass string names (low E to high G).
const bassStringNames = ['E', 'A', 'D', 'G'];

/// A playable 4-string bass chord / arpeggio shape (`frets[0..3]` for E, A, D, G; `-1` = muted, `0` = open).
class BassChordShape {
  const BassChordShape({
    required this.frets,
    required this.fingers,
    required this.baseFret,
  });

  final List<int> frets;
  final List<int> fingers;
  final int baseFret;

  /// Compact 4-string fret readout (e.g. `0 2 2 0` or `× 3 2 0`).
  String readout({bool leftHanded = false}) {
    final order = leftHanded ? const [3, 2, 1, 0] : const [0, 1, 2, 3];
    return [for (final s in order) frets[s] < 0 ? '×' : '${frets[s]}'].join(' ');
  }
}

/// Computes an idiomatic, playable 4-string bass grip (max 4-fret span) for [chord]:
/// - anchors the bass note (slash bass if present, otherwise chord root) on the lowest active string (`E` or `A`, preferring frets `0..7`),
/// - fills upper strings with chord tones (5th, 3rd, 7th, octave) inside the same 4-fret hand box,
/// - assigns ergonomic left-hand fingers `1..4`.
BassChordShape bassShapeForChord(Chord chord) {
  final rootPc = chord.root.pitchClass;
  final anchorPc = chord.bass?.pitchClass ?? rootPc;
  final pcs = chord.pitchClasses.toSet();

  // Pick anchor string (0=E or 1=A) and fret preferring low open/first-position grips.
  var bestAnchorString = 0;
  var bestAnchorFret = (anchorPc - bassOpenPcs[0] + 12) % 12;
  final aFret = (anchorPc - bassOpenPcs[1] + 12) % 12;
  if (aFret <= 5 && bestAnchorFret > 5) {
    bestAnchorString = 1;
    bestAnchorFret = aFret;
  } else if (aFret == 0 && bestAnchorFret > 0) {
    bestAnchorString = 1;
    bestAnchorFret = 0;
  }

  // Hand box window [winLo, winHi] (width 4 frets; open strings always allowed if winLo <= 2).
  final winLo = bestAnchorFret == 0 ? 1 : max(1, bestAnchorFret - 1);
  final winHi = winLo + 3;
  final allowOpen = winLo <= 2;

  final frets = List<int>.filled(4, -1);
  frets[bestAnchorString] = bestAnchorFret;
  final usedPcs = <int>{anchorPc};

  // Priority order for remaining chord tones: 5th (7), 3rd (3/4), 7th (10/11), root (0), others.
  int priority(int pc) {
    final iv = (pc - rootPc + 12) % 12;
    if (iv == 7) return 0; // 5th
    if (iv == 3 || iv == 4) return 1; // minor/major 3rd
    if (iv == 10 || iv == 11) return 2; // 7th
    if (iv == 0) return 3; // octave root
    if (iv == 5 || iv == 2) return 4; // sus4 / sus2
    return 5;
  }

  for (var s = bestAnchorString + 1; s < 4; s++) {
    int? chosenFret;
    var bestScore = 1 << 30;
    for (final pc in pcs) {
      var f = (pc - bassOpenPcs[s] + 12) % 12;
      if (f == 0 && !allowOpen) f = 12;
      if (f != 0 && (f < winLo || f > winHi)) {
        if (f + 12 >= winLo && f + 12 <= winHi) {
          f += 12;
        } else {
          continue;
        }
      }
      // Prefer uncovered chord tones first, then musical priority, then close to anchor fret.
      final alreadyUsed = usedPcs.contains(pc) ? 100 : 0;
      final score = alreadyUsed + priority(pc) * 10 + (f - bestAnchorFret).abs();
      if (score < bestScore) {
        bestScore = score;
        chosenFret = f;
      }
    }
    if (chosenFret != null) {
      frets[s] = chosenFret;
      usedPcs.add((bassOpenPcs[s] + chosenFret) % 12);
    }
  }

  final fretted = [for (final f in frets) if (f > 0) f];
  final minFret = fretted.isEmpty ? 1 : fretted.reduce(min);
  final maxFret = fretted.isEmpty ? 1 : fretted.reduce(max);
  final baseFret = maxFret <= 4 ? 1 : minFret;

  // Ergonomic 1-finger-per-fret assignment relative to minFret.
  final fingers = [
    for (final f in frets)
      if (f <= 0) 0 else (f - minFret + 1).clamp(1, 4),
  ];

  return BassChordShape(frets: frets, fingers: fingers, baseFret: baseFret);
}

/// Vector 4-string Bass chord diagram matching [ChordDiagram]'s visual style and footprint.
class BassChordDiagram extends StatelessWidget {
  const BassChordDiagram({
    super.key,
    required this.chord,
    required this.label,
    this.width = 96,
    this.leftHanded = false,
    this.highlight = false,
    this.showFingers = true,
  });

  final Chord chord;
  final String label;
  final double width;
  final bool leftHanded;
  final bool highlight;
  final bool showFingers;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final shape = bassShapeForChord(chord);
    final gridW = max(54.0, width);
    final gridH = gridW * 1.08;
    return SizedBox(
      width: gridW,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (label.isNotEmpty) ...[
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: (width >= 90 ? text.titleSmall : text.labelMedium)?.copyWith(
                fontWeight: FontWeight.w700,
                color: highlight ? accentText(context) : scheme.onSurface,
              ),
            ),
            const SizedBox(height: 2),
          ],
          SizedBox(
            width: gridW,
            height: gridH,
            child: CustomPaint(
              painter: BassChordPainter(
                shape: shape,
                rootPitchClass: chord.root.pitchClass,
                scheme: scheme,
                leftHanded: leftHanded,
                showFingers: showFingers,
                highlight: highlight,
                fontFamily: text.bodyMedium?.fontFamily,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Paints a crisp 4-string bass fretboard diagram with root highlight, open/muted markers,
/// fret numbers, and string names (E A D G).
class BassChordPainter extends CustomPainter {
  const BassChordPainter({
    required this.shape,
    required this.rootPitchClass,
    required this.scheme,
    this.leftHanded = false,
    this.showFingers = true,
    this.highlight = false,
    this.inverse = false,
    this.fontFamily,
  });

  final BassChordShape shape;
  final int rootPitchClass;
  final ColorScheme scheme;
  final bool leftHanded;
  final bool showFingers;
  final bool highlight;
  final bool inverse;
  final String? fontFamily;

  static const _fretsShown = 4;

  @override
  void paint(Canvas canvas, Size size) {
    final gridCol = inverse ? scheme.onPrimary.withValues(alpha: .72) : scheme.onSurface.withValues(alpha: .58);
    final dotCol = inverse ? scheme.onPrimary : scheme.onSurface;
    final onDotCol = inverse ? scheme.primary : scheme.surface;
    final rootCol = inverse ? scheme.onPrimary : scheme.primary;
    final labelCol = inverse ? scheme.onPrimary : scheme.onSurfaceVariant;

    final leftPad = shape.baseFret > 1 ? size.width * 0.24 : size.width * 0.14;
    final rightPad = size.width * 0.12;
    final topPad = size.height * 0.18;
    final bottomPad = size.height * 0.16;
    final gridW = max(8.0, size.width - leftPad - rightPad);
    final gridH = max(8.0, size.height - topPad - bottomPad);
    final sx = gridW / 3.0;
    final fy = gridH / _fretsShown;

    double stringX(int s) => leftPad + (leftHanded ? (3 - s) : s) * sx;

    // Nut or top fret line.
    canvas.drawLine(
      Offset(leftPad, topPad),
      Offset(leftPad + gridW, topPad),
      Paint()
        ..color = gridCol
        ..strokeWidth = shape.baseFret == 1 ? max(2.2, size.height * 0.036) : 1.0,
    );

    // Fret lines.
    final fretPaint = Paint()
      ..color = gridCol.withValues(alpha: .75)
      ..strokeWidth = 1.0;
    for (var f = 1; f <= _fretsShown; f++) {
      final y = topPad + f * fy;
      canvas.drawLine(Offset(leftPad, y), Offset(leftPad + gridW, y), fretPaint);
    }

    // 4 bass strings (thicker towards low E).
    for (var s = 0; s < 4; s++) {
      final x = stringX(s);
      canvas.drawLine(
        Offset(x, topPad),
        Offset(x, topPad + gridH),
        Paint()
          ..color = gridCol
          ..strokeWidth = 1.0 + (3 - s) * 0.32,
      );
    }

    // Base fret label (e.g. "5fr") when above 1st position.
    if (shape.baseFret > 1) {
      final tp = TextPainter(
        text: TextSpan(
          text: '${shape.baseFret}fr',
          style: TextStyle(
            fontFamily: fontFamily,
            fontSize: (size.height * 0.12).clamp(7.5, 11.5),
            fontWeight: FontWeight.w700,
            color: labelCol,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(max(0.0, leftPad - tp.width - 3), topPad + fy * 0.5 - tp.height / 2));
    }

    // Dots, open circles, muted × marks.
    final dotR = min(sx * 0.34, fy * 0.36).clamp(3.0, 10.5);
    final markR = (dotR * 0.52).clamp(2.2, 5.2);
    final markY = topPad - markR - 3.5;

    for (var s = 0; s < 4; s++) {
      final x = stringX(s);
      final fret = shape.frets[s];
      if (fret < 0) {
        final xp = Paint()
          ..color = labelCol
          ..strokeWidth = 1.3
          ..strokeCap = StrokeCap.round;
        canvas.drawLine(Offset(x - markR, markY - markR), Offset(x + markR, markY + markR), xp);
        canvas.drawLine(Offset(x + markR, markY - markR), Offset(x - markR, markY + markR), xp);
      } else if (fret == 0) {
        final isRoot = bassOpenPcs[s] == rootPitchClass;
        canvas.drawCircle(
          Offset(x, markY),
          markR,
          Paint()
            ..color = isRoot ? rootCol : labelCol
            ..style = PaintingStyle.stroke
            ..strokeWidth = isRoot ? 1.8 : 1.3,
        );
      } else {
        final rel = fret - shape.baseFret + 1;
        if (rel >= 1 && rel <= _fretsShown) {
          final y = topPad + (rel - 0.5) * fy;
          final pc = (bassOpenPcs[s] + fret) % 12;
          final isRoot = pc == rootPitchClass;
          canvas.drawCircle(Offset(x, y), dotR, Paint()..color = isRoot ? rootCol : dotCol);
          if (showFingers && shape.fingers[s] > 0 && dotR >= 5.2) {
            final fp = TextPainter(
              text: TextSpan(
                text: '${shape.fingers[s]}',
                style: TextStyle(
                  fontFamily: fontFamily,
                  fontSize: (dotR * 1.25).clamp(7.0, 11.0),
                  fontWeight: FontWeight.w700,
                  color: isRoot && !inverse ? scheme.onPrimary : onDotCol,
                ),
              ),
              textDirection: TextDirection.ltr,
            )..layout();
            fp.paint(canvas, Offset(x - fp.width / 2, y - fp.height / 2));
          }
        }
      }
    }

    // String names underneath (E A D G) when tall enough.
    if (bottomPad >= 10) {
      final fs = (size.height * 0.115).clamp(7.5, 11.0);
      for (var s = 0; s < 4; s++) {
        final tp = TextPainter(
          text: TextSpan(
            text: bassStringNames[s],
            style: TextStyle(fontFamily: fontFamily, fontSize: fs, fontWeight: FontWeight.w600, color: labelCol),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, Offset(stringX(s) - tp.width / 2, topPad + gridH + 2.5));
      }
    }
  }

  @override
  bool shouldRepaint(BassChordPainter old) =>
      old.shape.frets != shape.frets ||
      old.rootPitchClass != rootPitchClass ||
      old.scheme != scheme ||
      old.leftHanded != leftHanded ||
      old.showFingers != showFingers ||
      old.highlight != highlight ||
      old.inverse != inverse;
}
