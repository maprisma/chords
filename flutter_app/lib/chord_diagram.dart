// The chord box diagram used everywhere (sheet row, practice, settings preview; the PDF draws
// the same layout with DiagramLayout): six strings, four or five frets, x/o above the nut,
// finger dots with their numbers, a barre bar, the root marked by a ring. Left-handed mirrors
// the strings. [pop] 0→1 lets the finger dots pop in one after another (Practice).
import 'dart:math';

import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'theme.dart';

/// Where things go in a diagram of [size] (shared by the painter and the PDF export).
class DiagramLayout {
  DiagramLayout(this.size, this.shape, {this.leftHanded = false, this.frets = 4});
  final Size size;
  final GuitarShape shape;
  final bool leftHanded;
  final int frets;

  /// Room above the nut for x/o and at the left for the "5fr" label.
  double get top => size.height * .16;
  double get left => size.width * .2;
  double get right => size.width * .08;
  double get bottom => size.height * .04;
  double get gridWidth => size.width - left - right;
  double get gridHeight => size.height - top - bottom;
  double get stringGap => gridWidth / 5;
  double get fretGap => gridHeight / frets;
  double get dotRadius => min(stringGap, fretGap) * .42;

  /// x of string [s] (0 = low E): low E at the left, or at the right when left-handed.
  double stringX(int s) => left + stringGap * (leftHanded ? 5 - s : s);

  /// y of the middle of fret [f] (absolute fret number) in the window starting at baseFret.
  double fretY(int f) => top + fretGap * (f - shape.baseFret + .5);

  /// Fret lines' y, the nut first.
  List<double> get fretLines => [for (var i = 0; i <= frets; i++) top + fretGap * i];

  Offset dot(int s) => Offset(stringX(s), fretY(shape.frets[s]));
}

class ChordDiagramColors {
  const ChordDiagramColors({required this.grid, required this.dot, required this.onDot, required this.muted, required this.label, required this.root});
  final Color grid, dot, onDot, muted, label, root;

  factory ChordDiagramColors.of(BuildContext context, {bool highlight = false}) {
    final s = Theme.of(context).colorScheme;
    return ChordDiagramColors(
      grid: s.onSurface.withValues(alpha: .55),
      dot: highlight ? s.primary : s.onSurface,
      onDot: highlight ? s.onPrimary : s.surface,
      muted: s.onSurfaceVariant,
      label: s.onSurfaceVariant,
      root: s.primary,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ChordDiagramColors &&
      other.grid == grid &&
      other.dot == dot &&
      other.onDot == onDot &&
      other.muted == muted &&
      other.label == label &&
      other.root == root;

  @override
  int get hashCode => Object.hash(grid, dot, onDot, muted, label, root);
}

final class _DiagramTexts {
  static final _cache = <(String, int, int, String?, bool), TextPainter>{};

  static TextPainter get(String text, double size, Color color, String? fontFamily, bool bold) {
    final sz = max(6, size.round());
    final key = (text, sz, color.toARGB32(), fontFamily, bold);
    final hit = _cache[key];
    if (hit != null) return hit;
    if (_cache.length >= 256) {
      for (final tp in _cache.values) {
        tp.dispose();
      }
      _cache.clear();
    }
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontSize: sz.toDouble(),
          color: color,
          fontFamily: fontFamily,
          fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
          height: 1,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    _cache[key] = tp;
    return tp;
  }
}

class ChordDiagramPainter extends CustomPainter {
  ChordDiagramPainter({required this.shape, required this.colors, this.root, this.leftHanded = false, this.pop = 1, this.showFingers = true, this.fontFamily, this.capo = 0});
  final GuitarShape shape;
  final ChordDiagramColors colors;

  /// The chord's root pitch class: its lowest note gets a ring.
  final int? root;
  final bool leftHanded, showFingers;
  final double pop;
  final String? fontFamily;
  final int capo;

  /// The scale (0…~1.15) of dot [i] of [n] at pop progress [t]: one after another, with a little
  /// overshoot.
  static double dotScale(int i, int n, double t) {
    if (t >= 1) return 1;
    final start = n <= 1 ? 0.0 : i / n * .55;
    final local = ((t - start) / .45).clamp(0.0, 1.0);
    return Curves.easeOutBack.transform(local);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final l = DiagramLayout(size, shape, leftHanded: leftHanded);
    final stroke = max(1.0, size.width / 90);
    final grid = Paint()
      ..color = colors.grid
      ..strokeWidth = stroke;
    for (var s = 0; s < 6; s++) {
      // Graduated string gauges: slightly thicker on low E, thinner on high e.
      final gauge = 1.3 - (s / 5.0) * 0.45;
      canvas.drawLine(Offset(l.stringX(s), l.top), Offset(l.stringX(s), l.top + l.gridHeight), grid..strokeWidth = stroke * gauge);
    }
    final lines = l.fretLines;
    for (var i = 0; i < lines.length; i++) {
      final nut = i == 0 && shape.baseFret == 1;
      final nutPaint = Paint()
        ..color = (nut && capo > 0) ? colors.root : colors.grid
        ..strokeWidth = nut ? stroke * 3.5 : stroke;
      canvas.drawLine(Offset(l.left - stroke / 2, lines[i]), Offset(l.left + l.gridWidth + stroke / 2, lines[i]), nutPaint);
    }
    grid.strokeWidth = stroke;
    if (shape.baseFret > 1) {
      _text(canvas, '${shape.baseFret}fr', Offset(l.left * .45, l.fretY(shape.baseFret)), l.fretGap * .42, colors.label, center: true);
    } else if (capo > 0) {
      _text(canvas, 'C$capo', Offset(l.left * .45, l.top + stroke), l.fretGap * .36, colors.root, center: true, bold: true);
    }
    // x and o above the nut
    final mark = l.top * .32;
    for (var s = 0; s < 6; s++) {
      final c = Offset(l.stringX(s), l.top * .5);
      if (shape.frets[s] < 0) {
        final p = Paint()
          ..color = colors.muted
          ..strokeWidth = stroke * 1.3
          ..strokeCap = StrokeCap.round;
        canvas.drawLine(c + Offset(-mark * .7, -mark * .7), c + Offset(mark * .7, mark * .7), p);
        canvas.drawLine(c + Offset(-mark * .7, mark * .7), c + Offset(mark * .7, -mark * .7), p);
      } else if (shape.frets[s] == 0) {
        final isRoot = root != null && _lowestRoot() == s;
        canvas.drawCircle(c, mark * .75, Paint()
          ..color = isRoot ? colors.root : colors.muted
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke * (isRoot ? 2 : 1.3));
      }
    }
    final fretted = [for (var s = 0; s < 6; s++) if (shape.frets[s] > 0) s];
    final n = fretted.length + (shape.barre == null ? 0 : 1);
    var order = 0;
    // the barre first (smooth arched ribbon)
    final b = shape.barre;
    if (b != null) {
      final k = dotScale(order++, n, pop);
      if (k > 0) {
        final y = l.fretY(b.fret);
        final x1 = l.stringX(b.fromString), x2 = l.stringX(b.toStringIndex);
        final leftX = min(x1, x2), rightX = max(x1, x2);
        final r = l.dotRadius * k;
        final rect = Rect.fromLTRB(leftX - r, y - r * .92, rightX + r, y + r * .92);
        canvas.drawRRect(RRect.fromRectAndRadius(rect, Radius.circular(r)), Paint()..color = colors.dot);
        // Subtle arched highlight ribbon across the top of the barre.
        final arch = min(r * 0.45, l.fretGap * 0.16);
        final path = Path()
          ..moveTo(leftX, y - r * .35)
          ..quadraticBezierTo((leftX + rightX) / 2, y - r * .35 - arch, rightX, y - r * .35);
        canvas.drawPath(
          path,
          Paint()
            ..color = colors.onDot.withValues(alpha: .16)
            ..style = PaintingStyle.stroke
            ..strokeWidth = max(1.0, stroke * 1.1)
            ..strokeCap = StrokeCap.round,
        );
      }
    }
    final rootString = _lowestRoot();
    for (final s in fretted) {
      final underBarre = b != null && shape.frets[s] == b.fret && s >= min(b.fromString, b.toStringIndex) && s <= max(b.fromString, b.toStringIndex) && shape.fingers[s] == b.finger;
      final k = underBarre ? dotScale(0, n, pop) : dotScale(order++, n, pop);
      if (k <= 0) continue;
      final c = l.dot(s);
      final r = l.dotRadius * k;
      if (!underBarre) canvas.drawCircle(c, r, Paint()..color = colors.dot);
      if (s == rootString) {
        canvas.drawCircle(c, r + stroke * 1.6, Paint()
          ..color = colors.root
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke * 1.4);
      }
      if (showFingers && shape.fingers[s] > 0 && k > .6 && !(underBarre && s != b.toStringIndex)) {
        _text(canvas, '${shape.fingers[s]}', c, r * 1.45, colors.onDot, center: true, bold: true);
      }
    }
  }

  /// The lowest sounding string that plays the root.
  int? _lowestRoot() {
    if (root == null) return null;
    for (var s = 0; s < 6; s++) {
      if (shape.frets[s] >= 0 && (standardTuning[s] + shape.frets[s]) % 12 == root) return s;
    }
    return null;
  }

  void _text(Canvas canvas, String text, Offset at, double size, Color color, {bool center = false, bool bold = false}) {
    final tp = _DiagramTexts.get(text, size, color, fontFamily, bold);
    tp.paint(canvas, center ? at - Offset(tp.width / 2, tp.height / 2) : at);
  }

  @override
  bool shouldRepaint(ChordDiagramPainter old) =>
      old.shape != shape ||
      old.pop != pop ||
      old.leftHanded != leftHanded ||
      old.colors != colors ||
      old.root != root ||
      old.showFingers != showFingers ||
      old.fontFamily != fontFamily ||
      old.capo != capo;
}

/// A chord's name over its diagram.
class ChordDiagram extends StatelessWidget {
  const ChordDiagram({super.key, required this.chord, this.label, this.width = 72, this.leftHanded = false, this.pop = 1, this.highlight = false, this.showName = true, this.naming = NoteNaming.standard, this.shapeOf = GuitarShapes.shapeFor, this.capo = 0});
  final Chord chord;

  /// The name as shown; default: the chord spelled in [naming].
  final String? label;
  final NoteNaming naming;

  /// Where the voicing comes from (tests give a missing or bass-less one).
  final GuitarShape? Function(Chord) shapeOf;
  final double width;
  final bool leftHanded, highlight, showName;
  final double pop;
  final int capo;

  @override
  Widget build(BuildContext context) {
    final shape = shapeOf(chord);
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final name = label ?? chord.spell(naming: naming);
    return Semantics(
      label: name,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showName)
            Text(name, style: (width > 140 ? text.headlineSmall : (width >= 88 ? text.titleMedium : text.titleSmall))?.copyWith(color: highlight ? accentText(context) : null, fontWeight: FontWeight.w600), maxLines: 1),
          if (shape == null)
            // an exotic chord without a voicing in the table
            Tooltip(
              message: tr('No diagram for this chord'),
              child: Container(
                key: const ValueKey('no-diagram'),
                width: width,
                height: width * 1.15,
                alignment: Alignment.center,
                decoration: BoxDecoration(border: Border.all(color: scheme.outlineVariant), borderRadius: BorderRadius.circular(cornerSizes(context).small)),
                child: Text('?', style: text.titleLarge?.copyWith(color: scheme.onSurfaceVariant)),
              ),
            )
          else
          SizedBox(
            width: width,
            height: width * 1.15,
            child: CustomPaint(
              painter: ChordDiagramPainter(
                shape: shape,
                root: chord.root.pitchClass,
                colors: ChordDiagramColors.of(context, highlight: highlight),
                leftHanded: leftHanded,
                pop: pop,
                showFingers: width >= 44,
                fontFamily: fontFamily({'ui': Theme.of(context).textTheme.bodyMedium?.fontFamily}, 'ui'),
                capo: capo,
              ),
            ),
          ),
          if (shape != null && shape.bassOmitted)
            Text(tr('without the bass note'), key: const ValueKey('bass-omitted'), style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant)),
        ],
      ),
    );
  }
}
