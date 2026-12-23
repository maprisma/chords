import 'dart:math';

import 'package:flutter/material.dart';
import 'package:maprisma_chords_core/maprisma_chords_core.dart';

import 'chord_diagram.dart';
import 'labels.dart';
import 'timeline_view.dart';

/// Bounded TextPainter cache for [GriffeLanePainter] to avoid per-frame allocations.
class _GriffeTexts {
  static final Map<(String, int, int, int, String?, int), TextPainter> _cache = {};

  static TextPainter get(
    String text,
    TextStyle style, {
    required double maxWidth,
  }) {
    final widthKey = maxWidth.isFinite ? maxWidth.round() : -1;
    final key = (
      text,
      style.color?.toARGB32() ?? 0,
      ((style.fontSize ?? 12) * 10).round(),
      style.fontWeight?.value ?? 400,
      style.fontFamily,
      widthKey,
    );
    return _cache.putIfAbsent(key, () {
      if (_cache.length >= 256) {
        final oldest = _cache.remove(_cache.keys.first);
        oldest?.dispose();
      }
      final tp = TextPainter(
        text: TextSpan(text: text, style: style),
        maxLines: 1,
        ellipsis: '…',
        textDirection: TextDirection.ltr,
      );
      tp.layout(maxWidth: maxWidth);
      return tp;
    });
  }
}

/// Synchronized "Guitar Griffe" (guitar chord fingering diagram) timeline lane.
///
/// Shares [TimelineClock], [TimelineGeometry], bar/beat grid, and play line with
/// [NotationLanePainter] so guitarists see beat-locked fingering diagrams right
/// alongside the notes/sheet line at 60 fps with zero widget rebuilds per tick.
class GriffeLanePainter extends CustomPainter {
  GriffeLanePainter({
    required this.clock,
    required this.seconds,
    required this.scheme,
    required this.radius,
    required this.scaler,
    required this.labelStyle,
    required this.noteNames,
    required this.leftHanded,
    required this.preferOpen,
    required this.capo,
  }) : super(repaint: clock);

  final TimelineClock clock;
  final double seconds;
  final ColorScheme scheme;
  final double radius;
  final TextScaler scaler;
  final TextStyle labelStyle;
  final NoteNaming noteNames;
  final bool leftHanded;
  final bool preferOpen;
  final int capo;

  static double minHeight(TextScaler scaler) => max(124.0, scaler.scale(11) * 9.6);

  /// Binary search for the first chord whose `end >= t`.
  static int _firstVisible(List<TimedChord> tl, double t) {
    var lo = 0, hi = tl.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (tl[mid].end < t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final p = clock.p;
    final tl = p.timeline;
    final g = TimelineGeometry(size.width, seconds, clock.t);
    final barStripH = max(16.0, scaler.scale(10) + 5);

    paintTimelineGrid(canvas, size, g, p, scheme, top: barStripH);

    // Subtle bar/section ruler at top.
    final rulerBg = Paint()..color = scheme.surfaceContainerHighest.withValues(alpha: .42);
    canvas.drawRect(Rect.fromLTWH(0, 0, size.width, barStripH), rulerBg);
    canvas.drawLine(
      Offset(0, barStripH),
      Offset(size.width, barStripH),
      Paint()..color = scheme.outlineVariant.withValues(alpha: .55),
    );

    if (tl.isEmpty) {
      paintPlayLine(canvas, size, g, scheme);
      return;
    }

    final current = p.indexAt(clock.highlight);
    final cardTop = barStripH + 5;
    final railH = 5.0;
    final cardH = max(72.0, size.height - cardTop - railH - 8);
    final baseCardW = (cardH * 0.72).clamp(64.0, 92.0);
    final first = _firstVisible(tl, g.from - 2.0);

    // Next-chord anticipation progress (0..1 during final beat before transition).
    double nextPrep = 0;
    if (!clock.reduced && current >= 0 && current + 1 < tl.length) {
      final nextStart = tl[current + 1].start;
      final beatDur = p.beats.length >= 2 ? max(0.25, (p.beats[1] - p.beats[0]).abs()) : 0.6;
      final rem = nextStart - clock.t;
      if (rem > 0 && rem <= beatDur) {
        nextPrep = (1.0 - rem / beatDur).clamp(0.0, 1.0);
      }
    }

    for (var i = first; i < tl.length; i++) {
      final c = tl[i];
      if (c.start > g.to + 1.0) break;
      final x1 = g.xOf(c.start);
      final x2 = g.xOf(c.end);
      final isCurrent = i == current;
      final isNext = i == current + 1;
      final isPast = c.end <= clock.highlight;

      // Anti-collision width when the next chord follows quickly.
      var cardW = baseCardW;
      if (i + 1 < tl.length) {
        final gapPx = g.xOf(tl[i + 1].start) - x1;
        if (gapPx > 0 && gapPx < cardW + 6) {
          cardW = max(50.0, gapPx - 4);
        }
      }

      // Sticky active grip stays framed near the play line until pushed left by the next chord.
      var cardX = x1;
      if (isCurrent) {
        final stickyX = g.playX - cardW * 0.25;
        cardX = max(x1, stickyX);
        if (i + 1 < tl.length) {
          final maxBeforeNext = g.xOf(tl[i + 1].start) - cardW - 5;
          cardX = min(cardX, maxBeforeNext);
        }
      }

      if (cardX + cardW < -8 || cardX > size.width + 8) continue;

      final cardRect = Rect.fromLTWH(cardX, cardTop, cardW, cardH);
      final r = min(radius, 8.0);
      final rrect = RRect.fromRectAndRadius(cardRect, Radius.circular(r));

      // Sustain rail underneath showing exact start..end hold duration.
      final railY = cardTop + cardH + 3;
      final railLeft = max(0.0, x1);
      final railRight = min(size.width, max(x1 + 4, x2));
      if (railRight > railLeft) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTRB(railLeft, railY, railRight, railY + railH - 1), const Radius.circular(2)),
          Paint()
            ..color = isCurrent
                ? scheme.primary.withValues(alpha: .72)
                : isPast
                ? scheme.onSurface.withValues(alpha: .16)
                : scheme.outlineVariant.withValues(alpha: .55),
        );
      }

      // Active glow (reduced-motion safe).
      if (isCurrent && !clock.reduced) {
        canvas.drawRRect(
          rrect,
          Paint()
            ..color = scheme.primary.withValues(alpha: .26)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
        );
      }

      // Card surface & border.
      final alpha = isPast ? 0.45 : 1.0;
      canvas.drawRRect(
        rrect,
        Paint()
          ..color = isCurrent
              ? scheme.primary.withValues(alpha: .14)
              : scheme.surfaceContainerLow.withValues(alpha: isPast ? .55 : .92),
      );
      canvas.drawRRect(
        rrect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = isCurrent ? 2.0 : (isNext && nextPrep > 0 ? 1.5 : 1.0)
          ..color = isCurrent
              ? scheme.primary
              : (isNext && nextPrep > 0)
              ? scheme.primary.withValues(alpha: .35 + nextPrep * .45)
              : scheme.outlineVariant.withValues(alpha: isPast ? .35 : .75),
      );

      // Next-chord anticipation countdown bar along the top edge.
      if (isNext && nextPrep > 0) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(cardRect.left + 2, cardRect.top + 1.5, (cardRect.width - 4) * nextPrep, 2.5),
            const Radius.circular(1.5),
          ),
          Paint()..color = scheme.primary.withValues(alpha: .85),
        );
      }

      // Chord name label at top of card.
      final chord = c.chord;
      final title = chord == null ? '—' : chordName(chord, noteNames);
      final titleH = max(14.0, scaler.scale(11) + 2);
      final titleTp = _GriffeTexts.get(
        title,
        labelStyle.copyWith(
          fontSize: min(13.0, scaler.scale(11.5)),
          fontWeight: isCurrent ? FontWeight.w800 : FontWeight.w600,
          color: (isCurrent ? scheme.primary : scheme.onSurface).withValues(alpha: alpha),
        ),
        maxWidth: max(12.0, cardW - 8),
      );
      titleTp.paint(canvas, Offset(cardRect.left + (cardW - titleTp.width) / 2, cardRect.top + 3));

      // Guitar diagram inside card body.
      final diagTop = cardRect.top + titleH + 2;
      final diagH = max(24.0, cardRect.bottom - diagTop - 4);
      final diagW = min(cardW - 8, diagH * 0.92);
      final diagLeft = cardRect.left + (cardW - diagW) / 2;

      final shape = chord == null ? null : GuitarShapes.shapeFor(chord, preferOpen: preferOpen);
      if (shape != null) {
        final pop = (isCurrent && !clock.reduced) ? ((clock.t - c.start) / 0.28).clamp(0.0, 1.0) : 1.0;
        final dColors = ChordDiagramColors(
          grid: scheme.onSurface.withValues(alpha: .52 * alpha),
          dot: (isCurrent ? scheme.primary : scheme.onSurface).withValues(alpha: alpha),
          onDot: (isCurrent ? scheme.onPrimary : scheme.surface).withValues(alpha: alpha),
          muted: scheme.onSurfaceVariant.withValues(alpha: alpha),
          label: scheme.onSurfaceVariant.withValues(alpha: alpha),
          root: scheme.primary.withValues(alpha: alpha),
        );
        canvas.save();
        canvas.translate(diagLeft, diagTop);
        ChordDiagramPainter(
          shape: shape,
          colors: dColors,
          root: chord!.root.pitchClass,
          leftHanded: leftHanded,
          pop: pop,
          showFingers: diagW >= 42,
          fontFamily: labelStyle.fontFamily,
          capo: capo,
        ).paint(canvas, Size(diagW, diagH));
        canvas.restore();
      } else {
        final qTp = _GriffeTexts.get(
          '?',
          labelStyle.copyWith(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: scheme.onSurfaceVariant.withValues(alpha: alpha),
          ),
          maxWidth: cardW,
        );
        qTp.paint(canvas, Offset(cardRect.center.dx - qTp.width / 2, diagTop + (diagH - qTp.height) / 2));
      }
    }

    paintPlayLine(canvas, size, g, scheme);
  }

  @override
  bool shouldRepaint(GriffeLanePainter old) =>
      old.clock != clock ||
      old.seconds != seconds ||
      old.scheme != scheme ||
      old.radius != radius ||
      old.noteNames != noteNames ||
      old.leftHanded != leftHanded ||
      old.preferOpen != preferOpen ||
      old.capo != capo;
}

/// Compact right-side controls in the Guitar Griffe lane header: Open/Barre voicing toggle,
/// Capo badge, and quick Left-handed mirror toggle.
class GriffeLaneHeaderTrailing extends StatelessWidget {
  const GriffeLaneHeaderTrailing({
    super.key,
    required this.preferOpen,
    required this.capo,
    required this.leftHanded,
    required this.onToggleVoicing,
    required this.onToggleLeftHanded,
  });

  final bool preferOpen;
  final int capo;
  final bool leftHanded;
  final VoidCallback onToggleVoicing;
  final VoidCallback onToggleLeftHanded;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.labelSmall;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (capo > 0) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: s.primary.withValues(alpha: .14),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: s.primary.withValues(alpha: .45)),
            ),
            child: Text('Capo $capo', style: style?.copyWith(color: s.primary, fontWeight: FontWeight.w700)),
          ),
          const SizedBox(width: 6),
        ],
        InkWell(
          key: const ValueKey('griffe-voicing-toggle'),
          borderRadius: BorderRadius.circular(999),
          onTap: onToggleVoicing,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: s.surfaceContainerHighest.withValues(alpha: .7),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: s.outlineVariant),
            ),
            child: Text(preferOpen ? tr('Open') : tr('Barre'), style: style),
          ),
        ),
        const SizedBox(width: 4),
        Tooltip(
          message: tr('Left-handed'),
          child: InkWell(
            key: const ValueKey('griffe-lefty-toggle'),
            borderRadius: BorderRadius.circular(999),
            onTap: onToggleLeftHanded,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: leftHanded ? s.primary.withValues(alpha: .18) : Colors.transparent,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: leftHanded ? s.primary : s.outlineVariant),
              ),
              child: Text('L', style: style?.copyWith(color: leftHanded ? s.primary : s.onSurfaceVariant, fontWeight: FontWeight.w700)),
            ),
          ),
        ),
      ],
    );
  }
}
