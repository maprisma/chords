// Optional Beat Timeline Lane for Practice:
// - BeatLanePainter: CustomPainter driven by [TimelineClock] (zero per-frame widget rebuilds),
//   showing bar numbers, glowing Beat 1 downbeat diamonds/pillars aligned to real detected
//   downbeats, Beats 2/3/4 circular pulse nodes, `&` off-beat midpoint markers, play-line beat
//   bloom rings (disabled under reduced motion), and a compact built-in beginner legend strip.
// - BeatLaneHeaderTrailing: compact live BPM pill, live 4-beat mini meter (`1 2 3 4`), and a `?`
//   info button explaining what a beat is in plain, friendly language.
import 'dart:math';

import 'package:flutter/material.dart';

import 'app_look.dart';
import 'core_bridge.dart';
import 'model.dart';
import 'timeline_view.dart';

/// Cached [TextPainter]s for [BeatLanePainter] so 60 fps frames avoid repeated text layout.
class _BeatTexts {
  _BeatTexts(this.scaler);
  final TextScaler scaler;
  final _cache = <(String, TextStyle), TextPainter>{};

  TextPainter get(String text, TextStyle style) {
    if (_cache.length > 240) {
      for (final tp in _cache.values) {
        tp.dispose();
      }
      _cache.clear();
    }
    return _cache.putIfAbsent(
      (text, style),
      () => TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout(),
    );
  }
}

/// Builds a dynamic beat-legend label for [beatsPerBar] (e.g. `'2 3 4 Beat'` for 4/4,
/// `'2 3 4 5 Beat'` for 5/4, `'2 3 Beat'` for 3/4, `'2–6 Beat'` for 6/8+).
String beatLegendLabel(int beatsPerBar) {
  if (beatsPerBar == 4) return tr('2 3 4 Beat');
  if (beatsPerBar <= 2) return trf('{0} Beat', ['2']);
  if (beatsPerBar <= 5) {
    final nums = [for (var b = 2; b <= beatsPerBar; b++) '$b'].join(' ');
    return trf('{0} Beat', [nums]);
  }
  return trf('{0} Beat', ['2–$beatsPerBar']);
}

/// Optional Beat timeline lane synced to [TimelineClock].
class BeatLanePainter extends CustomPainter {
  BeatLanePainter({
    required this.clock,
    required this.seconds,
    required this.scheme,
    this.radius = 0,
    required this.scaler,
    required this.labelStyle,
    this.barLabel = 'Bar',
    this.legendDownbeat = '1 Bar start',
    this.legendBeat = '2 3 4 Beat',
    this.legendOffbeat = '& Off-beat',
    this.noBeatsLabel = 'No beats detected',
  }) : _texts = _BeatTexts(scaler),
       super(repaint: clock);

  final TimelineClock clock;
  final double seconds;
  final ColorScheme scheme;
  final double radius;
  final TextScaler scaler;
  final TextStyle labelStyle;
  final String barLabel;
  final String legendDownbeat;
  final String legendBeat;
  final String legendOffbeat;
  final String noBeatsLabel;
  final _BeatTexts _texts;

  PracticeController get p => clock.p;

  /// Active beat index at `clock.highlight`, or `-1` before the first beat / when no beats exist.
  int get currentBeat => p.beatAt(clock.highlight);

  /// 1-based beat in the bar (`1..4`) at `clock.highlight`, or `0` when none.
  int get currentBeatInBar => currentBeat < 0 ? 0 : p.beatInBar(currentBeat);

  /// 1-based bar number at `clock.highlight`, or `0` when none.
  int get currentBar => currentBeat < 0 ? 0 : p.barNumber(currentBeat);

  /// Minimum readable height for the beat lane at [scaler] (~92 px at 1× text scale).
  static double minHeight(TextScaler scaler) => max(92.0, scaler.scale(12) * 7.6);

  @override
  void paint(Canvas canvas, Size size) {
    final g = TimelineGeometry(size.width, seconds, clock.t);
    final all = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.drawRRect(all, Paint()..color = scheme.surfaceContainerLow);
    canvas.save();
    canvas.clipRRect(all);

    paintTimelineGrid(canvas, size, g, p, scheme);

    final topAreaH = max(17.0, scaler.scale(10) * 1.55);
    final legendH = max(17.0, scaler.scale(10) * 1.55);
    final laneTop = topAreaH + 2;
    final laneBottom = max(laneTop + 20.0, size.height - legendH - 4);
    final runwayY = laneTop + (laneBottom - laneTop) * 0.50;

    // Sleek horizontal rhythm runway track in the middle of the lane.
    canvas.drawLine(
      Offset(0, runwayY),
      Offset(size.width, runwayY),
      Paint()
        ..color = scheme.outlineVariant.withValues(alpha: .26)
        ..strokeWidth = 3.2,
    );
    canvas.drawLine(
      Offset(0, runwayY),
      Offset(size.width, runwayY),
      Paint()
        ..color = scheme.outlineVariant.withValues(alpha: .72)
        ..strokeWidth = 1.15,
    );
    canvas.drawLine(
      Offset(0, runwayY),
      Offset(g.playX, runwayY),
      Paint()
        ..color = scheme.primary.withValues(alpha: .32)
        ..strokeWidth = 2.0,
    );

    final beats = p.beats;
    if (beats.isEmpty) {
      final emptyTp = _texts.get(noBeatsLabel, labelStyle.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w500));
      emptyTp.paint(canvas, Offset((size.width - emptyTp.width) / 2, runwayY - emptyTp.height / 2));
      _paintLegend(canvas, size, legendH);
      canvas.restore();
      paintPlayLine(canvas, size, g, scheme);
      return;
    }

    final t = clock.highlight;
    final cur = p.beatAt(t);

    // Live Play-Line Beat Bloom (within 180 ms of a beat crossing the play line; disabled in reduced motion).
    if (!clock.reduced) {
      _paintPlayLineBloom(canvas, g, runwayY, beats, cur, t);
    }

    final first = max(0, p.beatAt(g.from) - 1);
    final beatNumStyleBase = labelStyle.copyWith(
      fontSize: min(12.0, (labelStyle.fontSize ?? 11) + 0.5),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final barStyleBase = labelStyle.copyWith(
      fontSize: max(9.5, (labelStyle.fontSize ?? 11) - 1.0),
      fontWeight: FontWeight.w700,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final offStyleBase = labelStyle.copyWith(
      fontSize: max(9.0, (labelStyle.fontSize ?? 11) - 1.5),
      fontWeight: FontWeight.w600,
    );

    // Pass 1: off-beat subdivisions (`&`) halfway between consecutive beats when pixel spacing >= 36 px.
    for (var i = first; i + 1 < beats.length && beats[i] <= g.to; i++) {
      final x = g.xOf(beats[i]);
      final nextX = g.xOf(beats[i + 1]);
      if (nextX - x < 36.0) continue;
      final midX = (x + nextX) * 0.5;
      if (midX < -20 || midX > size.width + 20) continue;
      final midT = (beats[i] + beats[i + 1]) * 0.5;
      final offHit = !clock.reduced && (midT - t).abs() <= 0.085;
      final offPast = midT < t - 0.085;
      final offColor = offHit
          ? scheme.tertiary
          : scheme.onSurfaceVariant.withValues(alpha: offPast ? .34 : .64);

      canvas.drawLine(
        Offset(midX, runwayY - 4.5),
        Offset(midX, runwayY + 4.5),
        Paint()
          ..color = offColor.withValues(alpha: offHit ? .75 : .45)
          ..strokeWidth = 1.0,
      );
      if (offHit) {
        canvas.drawCircle(Offset(midX, runwayY), 6.0, Paint()..color = scheme.tertiary.withValues(alpha: .20));
      }
      canvas.drawCircle(Offset(midX, runwayY), offHit ? 3.2 : 2.3, Paint()..color = offColor);
      final ampTp = _texts.get('&', offStyleBase.copyWith(color: offColor));
      final ampY = min(laneBottom - ampTp.height, runwayY + 5.5);
      ampTp.paint(canvas, Offset(midX - ampTp.width / 2, ampY));
    }

    // Pass 2: beat markers (Beat 1 downbeat pillar + diamond + bar pill; Beats 2/3/4 circular pulse nodes).
    for (var i = first; i < beats.length && beats[i] <= g.to + p.beatLength; i++) {
      final bt = beats[i];
      final x = g.xOf(bt);
      if (x < -36 || x > size.width + 36) continue;

      final numInBar = p.beatInBar(i);
      final downbeat = p.isDownbeat(i);
      final barNum = p.barNumber(i);
      final dt = (bt - t).abs();
      final proximity = clock.reduced ? (i == cur ? 1.0 : 0.0) : (1.0 - (dt / 0.18).clamp(0.0, 1.0));
      final active = i == cur || (!clock.reduced && dt <= 0.12);
      final past = bt < t - 0.12 && i != cur;

      if (downbeat) {
        // Prominent tall accent pillar marking bar start.
        canvas.drawLine(
          Offset(x, laneTop),
          Offset(x, laneBottom),
          Paint()
            ..color = scheme.primary.withValues(alpha: active ? .82 : (past ? .24 : .52))
            ..strokeWidth = active ? 3.4 : 2.2
            ..strokeCap = StrokeCap.round,
        );

        // Compact bar number pill (`Bar 1`, `Bar 2`, …) above the downbeat.
        final barTp = _texts.get(
          '$barLabel $barNum',
          barStyleBase.copyWith(color: active ? scheme.onPrimary : (past ? scheme.onSurfaceVariant : scheme.onSurface)),
        );
        final pillW = barTp.width + 10;
        final pillH = min(topAreaH - 2, barTp.height + 3);
        final pillRect = Rect.fromCenter(center: Offset(x, 2 + pillH / 2), width: pillW, height: pillH);
        final pillRRect = RRect.fromRectAndRadius(pillRect, const Radius.circular(4));
        canvas.drawRRect(
          pillRRect,
          Paint()..color = active ? scheme.primary : (past ? scheme.surfaceContainerHigh : scheme.surfaceContainerHighest),
        );
        canvas.drawRRect(
          pillRRect,
          Paint()
            ..style = PaintingStyle.stroke
            ..color = scheme.primary.withValues(alpha: active ? 1.0 : (past ? .28 : .58))
            ..strokeWidth = 1.0,
        );
        barTp.paint(canvas, Offset(pillRect.center.dx - barTp.width / 2, pillRect.center.dy - barTp.height / 2));

        // Glowing radial halo when near the play line (inspired by Maprisma's map lights).
        if (proximity > 0 || active) {
          final haloR = 16.0 + 10.0 * proximity;
          final haloAlpha = (0.16 + 0.28 * proximity).clamp(0.0, 0.45);
          canvas.drawCircle(
            Offset(x, runwayY),
            haloR,
            Paint()
              ..shader = RadialGradient(
                colors: [scheme.primary.withValues(alpha: haloAlpha), scheme.primary.withValues(alpha: 0.0)],
              ).createShader(Rect.fromCircle(center: Offset(x, runwayY), radius: haloR)),
          );
        }

        // Crisp diamond orb node with bold "1".
        final r = active ? 12.6 : 11.0;
        final diamond = Path()
          ..moveTo(x, runwayY - r)
          ..lineTo(x + r, runwayY)
          ..lineTo(x, runwayY + r)
          ..lineTo(x - r, runwayY)
          ..close();
        canvas.drawPath(
          diamond,
          Paint()..color = active ? scheme.primary : (past ? scheme.surfaceContainerHigh : scheme.primary.withValues(alpha: .90)),
        );
        canvas.drawPath(
          diamond,
          Paint()
            ..style = PaintingStyle.stroke
            ..color = active ? scheme.onPrimary.withValues(alpha: .48) : (past ? scheme.primary.withValues(alpha: .42) : scheme.primary)
            ..strokeWidth = active ? 1.6 : 1.15,
        );

        final numTp = _texts.get(
          '1',
          beatNumStyleBase.copyWith(
            fontWeight: FontWeight.w800,
            color: past ? scheme.onSurfaceVariant : scheme.onPrimary,
          ),
        );
        numTp.paint(canvas, Offset(x - numTp.width / 2, runwayY - numTp.height / 2));
      } else {
        // Non-downbeat pulse nodes: honor time signature's musical secondary accent (e.g. Beat 3 in 4/4, Beat 4 in 5/4 or 6/8).
        final isSecondary = numInBar == p.timeSignature.secondaryAccentBeat;
        final r = (isSecondary ? 9.6 : 8.4) + (active ? 1.4 : 0.0);

        if (proximity > 0) {
          final glowColor = isSecondary ? scheme.primary : scheme.tertiary;
          final haloR = r + 9.0 * proximity;
          canvas.drawCircle(
            Offset(x, runwayY),
            haloR,
            Paint()
              ..shader = RadialGradient(
                colors: [glowColor.withValues(alpha: 0.25 * proximity), glowColor.withValues(alpha: 0.0)],
              ).createShader(Rect.fromCircle(center: Offset(x, runwayY), radius: haloR)),
          );
        }

        canvas.drawCircle(
          Offset(x, runwayY),
          r,
          Paint()
            ..color = active
                ? scheme.primary
                : (past
                    ? scheme.surfaceContainerHigh
                    : (isSecondary ? scheme.surfaceContainerHighest : scheme.surfaceContainer)),
        );
        canvas.drawCircle(
          Offset(x, runwayY),
          r,
          Paint()
            ..style = PaintingStyle.stroke
            ..color = active
                ? scheme.primary
                : (past
                    ? scheme.outlineVariant.withValues(alpha: .65)
                    : (isSecondary ? scheme.primary.withValues(alpha: .72) : scheme.outline.withValues(alpha: .72)))
            ..strokeWidth = active ? 1.8 : (isSecondary ? 1.45 : 1.15),
        );

        final numTp = _texts.get(
          '$numInBar',
          beatNumStyleBase.copyWith(
            fontWeight: (isSecondary || active) ? FontWeight.w700 : FontWeight.w600,
            color: active ? scheme.onPrimary : (past ? scheme.onSurfaceVariant.withValues(alpha: .70) : scheme.onSurface),
          ),
        );
        numTp.paint(canvas, Offset(x - numTp.width / 2, runwayY - numTp.height / 2));
      }
    }

    _paintLegend(canvas, size, legendH);
    canvas.restore();
    paintPlayLine(canvas, size, g, scheme);
  }

  void _paintPlayLineBloom(Canvas canvas, TimelineGeometry g, double runwayY, List<double> beats, int cur, double t) {
    var nearestIdx = -1;
    var nearestDt = double.infinity;
    final candidates = <int>[
      if (cur >= 0) cur,
      if (cur + 1 < beats.length) cur + 1,
      if (cur < 0 && beats.isNotEmpty) 0,
    ];
    for (final idx in candidates) {
      final d = (beats[idx] - t).abs();
      if (d < nearestDt) {
        nearestDt = d;
        nearestIdx = idx;
      }
    }
    const window = 0.180;
    if (nearestIdx < 0 || nearestDt > window) return;

    final raw = (1.0 - nearestDt / window).clamp(0.0, 1.0);
    final bloom = raw * raw * (3.0 - 2.0 * raw);
    final down = p.isDownbeat(nearestIdx);
    final color = down ? scheme.primary : scheme.tertiary;
    final center = Offset(g.playX, runwayY);

    // Warm radial glow on the play line.
    final haloR = down ? 34.0 : 24.0;
    canvas.drawCircle(
      center,
      haloR,
      Paint()
        ..shader = RadialGradient(
          colors: [color.withValues(alpha: (down ? 0.34 : 0.22) * bloom), color.withValues(alpha: 0.0)],
        ).createShader(Rect.fromCircle(center: center, radius: haloR)),
    );

    // Expanding pulse ring.
    final ringProgress = 1.0 - raw;
    final ringR = (down ? 11.5 : 9.0) + ringProgress * (down ? 22.0 : 14.5);
    canvas.drawCircle(
      center,
      ringR,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = down ? 2.2 : 1.5
        ..color = color.withValues(alpha: bloom * (down ? 0.72 : 0.48)),
    );
  }

  /// Compact translucent legend strip at the bottom-left edge:
  /// `◆ 1 Bar start · ● 2 3 4 Beat · · & Off-beat`.
  void _paintLegend(Canvas canvas, Size size, double legendH) {
    final maxPillW = size.width - 12;
    if (maxPillW < 60) return;

    final textStyle = labelStyle.copyWith(
      fontSize: max(9.0, (labelStyle.fontSize ?? 11) - 1.5),
      color: scheme.onSurfaceVariant,
      fontWeight: FontWeight.w600,
    );
    final sepTp = _texts.get('·', textStyle.copyWith(color: scheme.onSurfaceVariant.withValues(alpha: .55)));
    final downTp = _texts.get(legendDownbeat, textStyle.copyWith(color: scheme.onSurface));
    final beatTp = _texts.get(legendBeat, textStyle);
    final offTp = _texts.get(legendOffbeat, textStyle);

    const padX = 8.0;
    const iconGap = 4.0;
    const sepGap = 6.0;
    const diamondW = 8.0;
    const circleW = 7.0;
    const dotW = 5.0;

    final seg1W = diamondW + iconGap + downTp.width;
    final seg2W = sepGap + sepTp.width + sepGap + circleW + iconGap + beatTp.width;
    final seg3W = sepGap + sepTp.width + sepGap + dotW + iconGap + offTp.width;

    var contentW = seg1W;
    var showSeg2 = false;
    var showSeg3 = false;
    if (padX * 2 + contentW + seg2W <= maxPillW) {
      contentW += seg2W;
      showSeg2 = true;
      if (padX * 2 + contentW + seg3W <= maxPillW) {
        contentW += seg3W;
        showSeg3 = true;
      }
    }
    if (padX * 2 + contentW > maxPillW) return;

    final pillW = padX * 2 + contentW;
    final pillH = min(legendH, max(15.0, downTp.height + 4));
    final pillRect = Rect.fromLTWH(6, size.height - pillH - 2, pillW, pillH);
    final pillRRect = RRect.fromRectAndRadius(pillRect, Radius.circular(pillH / 2));

    canvas.drawRRect(pillRRect, Paint()..color = scheme.surfaceContainer.withValues(alpha: .90));
    canvas.drawRRect(
      pillRRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..color = scheme.outlineVariant.withValues(alpha: .75)
        ..strokeWidth = 0.85,
    );

    final cy = pillRect.center.dy;
    var cursor = pillRect.left + padX;

    // ◆ 1 Bar start
    final dcx = cursor + diamondW / 2;
    const dr = 3.5;
    final dPath = Path()
      ..moveTo(dcx, cy - dr)
      ..lineTo(dcx + dr, cy)
      ..lineTo(dcx, cy + dr)
      ..lineTo(dcx - dr, cy)
      ..close();
    canvas.drawPath(dPath, Paint()..color = scheme.primary);
    cursor += diamondW + iconGap;
    downTp.paint(canvas, Offset(cursor, cy - downTp.height / 2));
    cursor += downTp.width;

    // · ● 2 3 4 Beat
    if (showSeg2) {
      cursor += sepGap;
      sepTp.paint(canvas, Offset(cursor, cy - sepTp.height / 2));
      cursor += sepTp.width + sepGap;
      canvas.drawCircle(Offset(cursor + circleW / 2, cy), 3.0, Paint()..color = scheme.surfaceContainerHighest);
      canvas.drawCircle(
        Offset(cursor + circleW / 2, cy),
        3.0,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = scheme.primary.withValues(alpha: .78)
          ..strokeWidth = 1.2,
      );
      cursor += circleW + iconGap;
      beatTp.paint(canvas, Offset(cursor, cy - beatTp.height / 2));
      cursor += beatTp.width;
    }

    // · · & Off-beat
    if (showSeg3) {
      cursor += sepGap;
      sepTp.paint(canvas, Offset(cursor, cy - sepTp.height / 2));
      cursor += sepTp.width + sepGap;
      canvas.drawCircle(Offset(cursor + dotW / 2, cy), 2.0, Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .75));
      cursor += dotW + iconGap;
      offTp.paint(canvas, Offset(cursor, cy - offTp.height / 2));
    }
  }

  @override
  bool shouldRepaint(BeatLanePainter old) =>
      old.clock != clock ||
      old.seconds != seconds ||
      old.scheme != scheme ||
      old.radius != radius ||
      old.scaler != scaler ||
      old.labelStyle != labelStyle ||
      old.barLabel != barLabel ||
      old.legendDownbeat != legendDownbeat ||
      old.legendBeat != legendBeat ||
      old.legendOffbeat != legendOffbeat ||
      old.noBeatsLabel != noBeatsLabel;
}

/// Header trailing widget for the Beat timeline card:
/// - Clickable Time Signature pill (e.g. `5/4 ▾`) to view/override the song's meter,
/// - Current BPM pill (e.g. `120 BPM` when `bpm > 0`),
/// - Live mini beat meter (`1 .. N`) lighting up on the active beat,
/// - Optional "Practice this rhythm" button to extract the song's groove into Rhythm Practice,
/// - Compact `?` info button (`ValueKey('beat-lane-info')`) explaining what a beat is.
class BeatLaneHeaderTrailing extends StatelessWidget {
  const BeatLaneHeaderTrailing({
    super.key,
    required this.clock,
    this.bpm,
    this.availableWidth = double.infinity,
    this.timeSignature,
    this.detectedTimeSignature,
    this.isTimeSignatureOverride = false,
    this.onTimeSignatureChanged,
    this.onExtractRhythm,
  });

  final TimelineClock clock;
  final double? bpm;
  final double availableWidth;
  final TimeSignature? timeSignature;
  final TimeSignature? detectedTimeSignature;
  final bool isTimeSignatureOverride;
  final ValueChanged<TimeSignature?>? onTimeSignatureChanged;
  final VoidCallback? onExtractRhythm;

  static String get _explanation =>
      tr('A beat is the steady pulse you tap your foot to. Beat 1 marks the start of each bar; & sits halfway between beats.');

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final ts = timeSignature ?? clock.p.timeSignature;
    final det = detectedTimeSignature ?? ts;
    final showBpm = bpm != null && bpm!.isFinite && bpm! > 0 && availableWidth >= 320 * scale;
    final showMeter = availableWidth >= 230 * scale;
    final showSig = availableWidth >= 180 * scale;
    final showExtract = onExtractRhythm != null && availableWidth >= 380 * scale;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showSig) ...[
          if (onTimeSignatureChanged != null)
            Tooltip(
              message: tr('Time signature'),
              child: PopupMenuButton<String>(
                key: const ValueKey('beat-lane-meter-sig'),
                padding: EdgeInsets.zero,
                tooltip: '',
                onSelected: (v) {
                  if (v == 'auto') {
                    onTimeSignatureChanged!(null);
                  } else {
                    final parsed = TimeSignature.tryParse(v);
                    if (parsed != null) onTimeSignatureChanged!(parsed);
                  }
                },
                itemBuilder: (context) => [
                  PopupMenuItem<String>(
                    value: 'auto',
                    child: Row(
                      children: [
                        Icon(
                          !isTimeSignatureOverride ? Icons.check : Icons.auto_awesome,
                          size: 16,
                          color: !isTimeSignatureOverride ? scheme.primary : scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: AppSpace.sm),
                        Text(trf('Auto ({0})', [det.label])),
                      ],
                    ),
                  ),
                  const PopupMenuDivider(),
                  for (final preset in TimeSignature.presets)
                    PopupMenuItem<String>(
                      value: preset.label,
                      child: Row(
                        children: [
                          Icon(
                            isTimeSignatureOverride && ts == preset ? Icons.check : Icons.music_note_outlined,
                            size: 16,
                            color: isTimeSignatureOverride && ts == preset ? scheme.primary : scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: AppSpace.sm),
                          Text(preset.label),
                        ],
                      ),
                    ),
                ],
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: isTimeSignatureOverride
                        ? scheme.primary.withValues(alpha: .16)
                        : scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: isTimeSignatureOverride
                          ? scheme.primary.withValues(alpha: .65)
                          : scheme.outlineVariant,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        ts.label,
                        maxLines: 1,
                        softWrap: false,
                        style: text.labelSmall?.copyWith(
                          fontWeight: FontWeight.w800,
                          color: isTimeSignatureOverride ? scheme.primary : scheme.onSurface,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(width: 1),
                      Icon(
                        Icons.arrow_drop_down,
                        size: 14,
                        color: isTimeSignatureOverride ? scheme.primary : scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            )
          else
            Container(
              key: const ValueKey('beat-lane-meter-sig'),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Text(
                ts.label,
                maxLines: 1,
                softWrap: false,
                style: text.labelSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          const SizedBox(width: AppSpace.xs),
        ],
        if (showBpm) ...[
          Container(
            key: const ValueKey('beat-lane-bpm'),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: scheme.outlineVariant),
            ),
            child: Text(
              trf('{0} BPM', [bpm!.round()]),
              maxLines: 1,
              softWrap: false,
              style: text.labelSmall?.copyWith(
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(width: AppSpace.xs),
        ],
        if (showMeter) ...[
          _LiveBeatMeter(clock: clock),
          const SizedBox(width: AppSpace.xs),
        ],
        if (showExtract) ...[
          Tooltip(
            message: tr('Practice this rhythm'),
            child: InkWell(
              key: const ValueKey('beat-lane-extract-rhythm'),
              onTap: onExtractRhythm,
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Container(
                  width: max(22.0, 20.0 * min(scale, 1.35)),
                  height: max(22.0, 20.0 * min(scale, 1.35)),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    shape: BoxShape.circle,
                    border: Border.all(color: scheme.outlineVariant),
                  ),
                  alignment: Alignment.center,
                  child: Icon(Icons.graphic_eq_rounded, size: 13, color: scheme.primary),
                ),
              ),
            ),
          ),
        ],
        Tooltip(
          message: _explanation,
          excludeFromSemantics: true,
          child: Semantics(
            button: true,
            label: tr('What is a beat?'),
            child: InkWell(
              key: const ValueKey('beat-lane-info'),
              onTap: () => _showBeatInfoDialog(context),
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Container(
                  width: max(22.0, 20.0 * min(scale, 1.35)),
                  height: max(22.0, 20.0 * min(scale, 1.35)),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    shape: BoxShape.circle,
                    border: Border.all(color: scheme.outlineVariant),
                  ),
                  alignment: Alignment.center,
                  child: Icon(Icons.help_outline_rounded, size: 14, color: scheme.onSurfaceVariant),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _showBeatInfoDialog(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        key: const ValueKey('beat-info-dialog'),
        title: Row(
          children: [
            Icon(Icons.av_timer_rounded, size: 20, color: scheme.primary),
            const SizedBox(width: AppSpace.sm),
            Flexible(child: Text(tr('What is a beat?'))),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_explanation, style: text.bodyMedium),
              const SizedBox(height: AppSpace.md),
              Wrap(
                spacing: AppSpace.sm,
                runSpacing: AppSpace.xs,
                children: [
                  _legendBadge(
                    context,
                    marker: Transform.rotate(
                      angle: pi / 4,
                      child: Container(width: 8, height: 8, color: scheme.primary),
                    ),
                    label: tr('1 Bar start'),
                    accent: true,
                  ),
                  _legendBadge(
                    context,
                    marker: Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: scheme.surfaceContainerHighest,
                        border: Border.all(color: scheme.primary.withValues(alpha: .78), width: 1.4),
                      ),
                    ),
                    label: beatLegendLabel(clock.p.beatsPerBar),
                  ),
                  _legendBadge(
                    context,
                    marker: Container(
                      width: 5,
                      height: 5,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    label: tr('& Off-beat'),
                  ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(tr('Close')),
          ),
        ],
      ),
    );
  }

  Widget _legendBadge(BuildContext context, {required Widget marker, required String label, bool accent = false}) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: accent ? scheme.primary.withValues(alpha: .14) : scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: accent ? scheme.primary.withValues(alpha: .5) : scheme.outlineVariant),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(width: 11, height: 11, child: Center(child: marker)),
          const SizedBox(width: 5),
          Text(
            label,
            style: text.labelSmall?.copyWith(
              color: accent ? scheme.onSurface : scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

/// Lightweight live 4-beat meter (`1 2 3 4`) that only rebuilds when the active beat changes.
class _LiveBeatMeter extends StatefulWidget {
  const _LiveBeatMeter({required this.clock});
  final TimelineClock clock;

  @override
  State<_LiveBeatMeter> createState() => _LiveBeatMeterState();
}

class _LiveBeatMeterState extends State<_LiveBeatMeter> {
  int _beatInBar = 0;
  int _beatsPerBar = 4;
  bool _hasBeats = false;

  @override
  void initState() {
    super.initState();
    widget.clock.addListener(_sync);
    widget.clock.p.addListener(_sync);
    _read();
  }

  @override
  void didUpdateWidget(_LiveBeatMeter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.clock != widget.clock) {
      oldWidget.clock.removeListener(_sync);
      oldWidget.clock.p.removeListener(_sync);
      widget.clock.addListener(_sync);
      widget.clock.p.addListener(_sync);
    }
    _read();
  }

  @override
  void dispose() {
    widget.clock.removeListener(_sync);
    widget.clock.p.removeListener(_sync);
    super.dispose();
  }

  bool _read() {
    final p = widget.clock.p;
    final has = p.beats.isNotEmpty;
    final idx = has ? p.beatAt(widget.clock.highlight) : -1;
    final bib = idx < 0 ? 0 : p.beatInBar(idx);
    final bpb = p.beatsPerBar;
    if (has == _hasBeats && bib == _beatInBar && bpb == _beatsPerBar) return false;
    _hasBeats = has;
    _beatInBar = bib;
    _beatsPerBar = bpb;
    return true;
  }

  void _sync() {
    if (_read() && mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final scaler = MediaQuery.textScalerOf(context);
    final dotSize = max(16.0, min(22.0, scaler.scale(10) * 1.65));

    return Container(
      key: const ValueKey('beat-lane-meter'),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var b = 1; b <= _beatsPerBar; b++) ...[
            if (b > 1) const SizedBox(width: 2),
            Builder(
              builder: (_) {
                final on = _hasBeats && _beatInBar == b;
                final isDownbeat = b == 1;
                final fill = on
                    ? (isDownbeat ? scheme.primary : scheme.primary.withValues(alpha: .74))
                    : (isDownbeat ? scheme.primary.withValues(alpha: .16) : Colors.transparent);
                final fg = on
                    ? scheme.onPrimary
                    : (isDownbeat ? scheme.primary : scheme.onSurfaceVariant.withValues(alpha: .72));
                return Container(
                  width: dotSize,
                  height: dotSize,
                  decoration: BoxDecoration(
                    color: fill,
                    shape: BoxShape.circle,
                    border: on || !isDownbeat
                        ? null
                        : Border.all(color: scheme.primary.withValues(alpha: .45), width: 1),
                  ),
                  alignment: Alignment.center,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '$b',
                      maxLines: 1,
                      style: text.labelSmall?.copyWith(
                        fontSize: 10,
                        fontWeight: isDownbeat || on ? FontWeight.w800 : FontWeight.w600,
                        color: fg,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}
