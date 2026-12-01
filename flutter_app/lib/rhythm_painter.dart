// Bespoke animated CustomPainters for the Maprisma Chords Rhythm Practice page
// and Library/Ask AI rhythm cards:
// - [RhythmStagePainter]: studio-lit 2-zone practice stage featuring a circular
//   Groove Wheel / Beat Radar (outer step ring, Beat 1 diamond at 12 o'clock,
//   secondary-accent highlight, continuous sweeping playhead needle, hit bloom,
//   crisp center meter/BPM/count-in readout) and an animated Strumming Hand
//   Pendulum (oscillating pick/arrow, glowing D/U/X stroke emblem, active chord pill).
// - [RhythmMiniStripPainter]: compact 1-bar visual groove fingerprint for preset rows.
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'theme.dart';

/// Clamps [value] into `[lo, hi]`, safely returning [hi] if a very small viewport has `hi < lo`.
double _safeClamp(double value, double lo, double hi) =>
    hi <= lo ? hi : value.clamp(lo, hi);

/// Computes the 0-based absolute step index across multi-bar [preset] for [tick],
/// normalizing both full-pattern `step` (`0..totalSteps-1`) and per-bar `step`
/// (`0..stepsPerBar-1`) together with the unbounded 1-based `bar` counter.
int rhythmAbsoluteStep(RhythmPreset preset, RhythmTickEvent tick) {
  final perBar = math.max(1, preset.stepsPerBar);
  final bars = math.max(1, preset.bars);
  final barIdx = (((tick.bar - 1) % bars) + bars) % bars;
  final stepInBar = ((tick.step % perBar) + perBar) % perBar;
  return (barIdx * perBar + stepInBar).clamp(0, math.max(0, preset.steps.length - 1));
}

/// Computes the 0-based bar index inside [preset] (`0..preset.bars-1`) for [tick].
int rhythmBarIndex(RhythmPreset preset, RhythmTickEvent tick) {
  final bars = math.max(1, preset.bars);
  return (((tick.bar - 1) % bars) + bars) % bars;
}

/// Mutable high-frequency animation state owned by `RhythmPage` and painted
/// directly by [RhythmStagePainter] with zero widget rebuilds per frame.
final class RhythmStageAnimState extends ChangeNotifier {
  /// Expanding hit bloom ring (0..1, decays smoothly after each active hit).
  double bloom = 0.0;

  /// Extra glow pulse on Beat 1 downbeats (0..1).
  double beat1Pulse = 0.0;

  /// Ripple glow behind the active strum emblem (0..1).
  double strumGlow = 0.0;

  /// Smoothly interpolated strumming pendulum position (-1.0 = top/up, +1.0 = bottom/down).
  double pendulumPos = -0.35;

  /// Most recent audible strum stroke (kept briefly for visual clarity between hits).
  StrumStroke activeStroke = StrumStroke.rest;

  /// Last observed step index so transitions trigger fresh blooms cleanly.
  int lastStep = -1;

  /// Last observed bar index (catches 1-step/count-in transitions).
  int lastBar = -1;

  /// Last observed beat index (catches count-in beat transitions).
  int lastBeat = -1;

  void reset() {
    bloom = 0.0;
    beat1Pulse = 0.0;
    strumGlow = 0.0;
    pendulumPos = -0.35;
    activeStroke = StrumStroke.rest;
    lastStep = -1;
    lastBar = -1;
    lastBeat = -1;
    notifyListeners();
  }

  void notify() => notifyListeners();
}

/// Studio-lit responsive 2-zone Rhythm Practice stage:
/// left Circular Groove Wheel / Beat Radar + right Animated Strumming Hand Pendulum.
class RhythmStagePainter extends CustomPainter {
  RhythmStagePainter({
    required this.anim,
    required this.tickListenable,
    required this.preset,
    required this.playing,
    required this.chordName,
    required this.mutes,
    required this.scheme,
    required this.runningColor,
    required this.warmAccent,
    required this.labelStyle,
    required this.countInLabel,
    this.reducedMotion = false,
  }) : super(repaint: Listenable.merge([anim, tickListenable]));

  final RhythmStageAnimState anim;
  final ValueListenable<RhythmTickEvent?> tickListenable;
  final RhythmPreset preset;
  final bool playing;
  final String chordName;
  final Map<String, bool> mutes;
  final ColorScheme scheme;
  final Color runningColor;
  final Color warmAccent;
  final TextStyle labelStyle;
  final String countInLabel;
  final bool reducedMotion;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 4 || size.height <= 4) return;

    final tick = tickListenable.value;
    final isDark = scheme.brightness == Brightness.dark;
    final wideStage = size.width >= 360;

    // 1. Studio-lit subtle radial backdrop.
    final stageRect = Offset.zero & size;
    final stageCenter = wideStage
        ? Offset(size.width * 0.34, size.height * 0.50)
        : Offset(size.width * 0.50, size.height * 0.52);
    final spotRadius = math.max(size.width, size.height) * 0.78;
    final bgInner = isDark
        ? Color.lerp(scheme.surfaceContainerHigh, scheme.primary, 0.08)!
        : Color.lerp(scheme.surfaceContainerLowest, scheme.primary, 0.05)!;
    final bgOuter = isDark ? scheme.surfaceContainerLowest : scheme.surfaceContainer;
    canvas.drawRect(
      stageRect,
      Paint()
        ..shader = RadialGradient(
          center: Alignment(
            (stageCenter.dx / size.width) * 2 - 1,
            (stageCenter.dy / size.height) * 2 - 1,
          ),
          radius: 1.05,
          colors: [bgInner, bgOuter],
        ).createShader(Rect.fromCircle(center: stageCenter, radius: spotRadius)),
    );

    if (wideStage) {
      final splitX = size.width * 0.62;
      final wheelRect = Rect.fromLTWH(8, 8, splitX - 14, size.height - 16);
      final strumRect = Rect.fromLTWH(splitX + 6, 8, size.width - splitX - 14, size.height - 16);

      // Subtle vertical separator glow between the two zones.
      canvas.drawLine(
        Offset(splitX, 18),
        Offset(splitX, size.height - 18),
        Paint()
          ..color = scheme.outlineVariant.withValues(alpha: 0.45)
          ..strokeWidth = 1.0,
      );

      _paintGrooveWheel(canvas, wheelRect, tick, isDark);
      _paintStrumPendulumZone(canvas, strumRect, tick, isDark);
    } else {
      // Narrow stage: wheel fills center + compact strum & chord badge at top-right.
      final wheelRect = Rect.fromLTWH(6, 6, size.width - 12, size.height - 12);
      _paintGrooveWheel(canvas, wheelRect, tick, isDark);
      _paintCompactStrumBadge(canvas, size, tick, isDark);
    }
  }

  void _paintGrooveWheel(Canvas canvas, Rect rect, RhythmTickEvent? tick, bool isDark) {
    final cx = rect.center.dx;
    final cy = rect.center.dy;
    final center = Offset(cx, cy);
    final minDim = math.min(rect.width, rect.height);
    if (minDim < 60) return;

    final outerR = _safeClamp(minDim * 0.44, 28.0, 178.0);
    final beatRingR = outerR * 0.74;
    final innerR = outerR * 0.48;

    final stepsPerBar = math.max(1, preset.stepsPerBar);
    final beatsPerBar = math.max(1, preset.beatsPerBar);
    final ts = TimeSignature(preset.beatsPerBar, preset.beatUnit);
    final secondaryBeat = ts.secondaryAccentBeat;

    final isPlaying = playing && tick != null;
    final countingIn = isPlaying && tick.countingIn;
    final currentBarIdx = isPlaying && !countingIn ? rhythmBarIndex(preset, tick) : 0;
    final barStartStep = currentBarIdx * stepsPerBar;
    final activeStepInBar = isPlaying && !countingIn ? (tick.step % stepsPerBar) : -1;
    final activeBeat1Based = isPlaying ? tick.beat.clamp(1, beatsPerBar).toInt() : -1;

    // Continuous playhead fraction around the 0..1 circle.
    double playheadFrac = 0.0;
    if (isPlaying) {
      if (countingIn) {
        final beatFrac = ((tick.beat - 1).clamp(0, beatsPerBar - 1) + tick.stepProgress.clamp(0.0, 1.0)) / beatsPerBar;
        playheadFrac = beatFrac % 1.0;
      } else {
        final stepFrac = (activeStepInBar + tick.stepProgress.clamp(0.0, 1.0)) / stepsPerBar;
        playheadFrac = stepFrac % 1.0;
      }
    }

    // Subtle concentric radar tracks.
    final trackPaint = Paint()
      ..style = PaintingStyle.stroke
      ..color = scheme.outlineVariant.withValues(alpha: isDark ? 0.35 : 0.45)
      ..strokeWidth = 1.1;
    canvas.drawCircle(center, outerR, trackPaint);
    canvas.drawCircle(center, beatRingR, trackPaint..color = scheme.outlineVariant.withValues(alpha: 0.28));
    canvas.drawCircle(
      center,
      innerR,
      Paint()
        ..color = isDark
            ? scheme.surfaceContainer.withValues(alpha: 0.90)
            : scheme.surfaceContainerLowest.withValues(alpha: 0.94),
    );
    canvas.drawCircle(
      center,
      innerR,
      Paint()
        ..style = PaintingStyle.stroke
        ..color = (isPlaying ? scheme.primary : scheme.outlineVariant).withValues(alpha: isPlaying ? 0.55 : 0.45)
        ..strokeWidth = 1.4,
    );

    // Expanding bloom ring on every active hit.
    if (isPlaying && anim.bloom > 0.02) {
      final bloomT = 1.0 - anim.bloom; // 0 -> 1 expansion
      final bloomR = reducedMotion
          ? outerR + 4.0
          : innerR + (outerR + 12.0 - innerR) * bloomT;
      final bloomColor = (activeBeat1Based == 1 || countingIn) ? warmAccent : runningColor;
      canvas.drawCircle(
        center,
        bloomR,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = bloomColor.withValues(alpha: (anim.bloom * 0.52).clamp(0.0, 0.6))
          ..strokeWidth = 2.0 + anim.bloom * 3.0,
      );
    }

    // Trailing sweep arc behind the playhead when playing.
    if (isPlaying && !reducedMotion) {
      final headAngle = -math.pi / 2 + playheadFrac * math.pi * 2;
      const sweepRad = math.pi * 0.28;
      final sweepColor = countingIn ? warmAccent : runningColor;
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: (outerR + beatRingR) * 0.5),
        headAngle - sweepRad,
        sweepRad,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = (outerR - beatRingR) * 0.85
          ..shader = SweepGradient(
            startAngle: 0,
            endAngle: sweepRad,
            colors: [
              sweepColor.withValues(alpha: 0.0),
              sweepColor.withValues(alpha: 0.24),
            ],
            transform: GradientRotation(headAngle - sweepRad),
          ).createShader(Rect.fromCircle(center: center, radius: outerR)),
      );
    }

    // Outer step ring nodes (every step in the active bar).
    final strumMuted = mutes['strum'] ?? false;
    final kickMuted = mutes['kick'] ?? false;
    final snareMuted = mutes['snare'] ?? false;
    final hatMuted = mutes['hat'] ?? false;

    for (var s = 0; s < stepsPerBar; s++) {
      final stepIndex = barStartStep + s;
      final step = stepIndex < preset.steps.length ? preset.steps[stepIndex] : RhythmStep.empty;
      final angle = -math.pi / 2 + (s / stepsPerBar) * math.pi * 2;
      final cosA = math.cos(angle);
      final sinA = math.sin(angle);
      final pos = Offset(cx + cosA * outerR, cy + sinA * outerR);
      final isBeatStep = s % preset.subdivision == 0;
      final isCurrent = isPlaying && !countingIn && s == activeStepInBar;

      final hasStrum = !strumMuted && step.strum.isAudible;
      final hasKick = !kickMuted && step.kick > 0.05;
      final hasSnare = !snareMuted && step.snare > 0.05;
      final hasHat = !hatMuted && step.hat > 0.05;
      final hasAny = hasStrum || hasKick || hasSnare || hasHat || step.click > 0.05;

      // Subtle radial spoke on beats.
      if (isBeatStep) {
        canvas.drawLine(
          Offset(cx + cosA * (beatRingR + 8), cy + sinA * (beatRingR + 8)),
          Offset(cx + cosA * (outerR - 6), cy + sinA * (outerR - 6)),
          Paint()
            ..color = scheme.outlineVariant.withValues(alpha: 0.35)
            ..strokeWidth = 1.0,
        );
      }

      // Color by dominant active voice on this step.
      Color dotColor;
      if (isCurrent) {
        dotColor = s == 0 ? warmAccent : runningColor;
      } else if (hasStrum) {
        dotColor = switch (step.strum) {
          StrumStroke.down => scheme.primary,
          StrumStroke.up => runningColor,
          StrumStroke.mute => warmAccent,
          StrumStroke.rest => scheme.outlineVariant,
        };
      } else if (hasSnare) {
        dotColor = warmAccent.withValues(alpha: 0.85);
      } else if (hasKick) {
        dotColor = scheme.primary.withValues(alpha: 0.75);
      } else if (hasHat) {
        dotColor = scheme.onSurfaceVariant.withValues(alpha: 0.65);
      } else {
        dotColor = scheme.outlineVariant.withValues(alpha: 0.45);
      }

      final baseR = isBeatStep ? 5.2 : 3.6;
      final dotR = isCurrent ? baseR + 2.4 : (hasAny ? baseR : baseR * 0.72);

      if (isCurrent) {
        canvas.drawCircle(
          pos,
          dotR + 5.5,
          Paint()..color = dotColor.withValues(alpha: 0.30),
        );
      }
      canvas.drawCircle(pos, dotR, Paint()..color = dotColor);

      // Tiny outer pip if kick or snare hits here, giving rhythmic density at a glance.
      if (hasKick || hasSnare) {
        final pipPos = Offset(cx + cosA * (outerR + 8.5), cy + sinA * (outerR + 8.5));
        canvas.drawCircle(
          pipPos,
          hasKick ? 2.4 : 2.0,
          Paint()..color = (hasKick ? scheme.primary : warmAccent).withValues(alpha: isCurrent ? 1.0 : 0.65),
        );
      }
    }

    // Inner Beat Nodes (1..beatsPerBar): Beat 1 diamond at 12 o'clock, Beats 2..N circles.
    final nodeRadius = _safeClamp(minDim * 0.052, 8.5, 14.5);
    for (var b = 1; b <= beatsPerBar; b++) {
      final angle = -math.pi / 2 + ((b - 1) / beatsPerBar) * math.pi * 2;
      final pos = Offset(cx + math.cos(angle) * beatRingR, cy + math.sin(angle) * beatRingR);
      final isBeat1 = b == 1;
      final isSecondary = secondaryBeat == b;
      final isActiveBeat = isPlaying && activeBeat1Based == b;

      if (isBeat1) {
        // Pulsing Beat 1 Diamond at 12 o'clock.
        final pulse = isActiveBeat ? (1.0 + 0.18 * (reducedMotion ? 0.5 : anim.beat1Pulse)) : 1.0;
        final dR = nodeRadius * 1.18 * pulse;
        final diamond = Path()
          ..moveTo(pos.dx, pos.dy - dR)
          ..lineTo(pos.dx + dR, pos.dy)
          ..lineTo(pos.dx, pos.dy + dR)
          ..lineTo(pos.dx - dR, pos.dy)
          ..close();

        if (isActiveBeat) {
          final haloR = dR + 6.0;
          final halo = Path()
            ..moveTo(pos.dx, pos.dy - haloR)
            ..lineTo(pos.dx + haloR, pos.dy)
            ..lineTo(pos.dx, pos.dy + haloR)
            ..lineTo(pos.dx - haloR, pos.dy)
            ..close();
          canvas.drawPath(halo, Paint()..color = warmAccent.withValues(alpha: 0.30));
        }

        canvas.drawPath(
          diamond,
          Paint()
            ..color = isActiveBeat
                ? warmAccent
                : Color.lerp(scheme.surfaceContainerHighest, warmAccent, 0.32)!,
        );
        canvas.drawPath(
          diamond,
          Paint()
            ..style = PaintingStyle.stroke
            ..color = warmAccent
            ..strokeWidth = isActiveBeat ? 2.0 : 1.4,
        );
        _drawCenteredText(
          canvas,
          '1',
          pos,
          labelStyle.copyWith(
            fontSize: _safeClamp(nodeRadius * 0.95, 9.0, 13.0),
            fontWeight: FontWeight.w800,
            color: isActiveBeat ? onColor(warmAccent) : scheme.onSurface,
          ),
        );
      } else {
        // Beats 2..N circular nodes; secondary accent highlighted.
        final r = isSecondary ? nodeRadius * 1.04 : nodeRadius * 0.92;
        final fillColor = isActiveBeat
            ? (countingIn ? warmAccent : runningColor)
            : isSecondary
                ? Color.lerp(scheme.surfaceContainerHighest, scheme.primary, 0.25)!
                : scheme.surfaceContainerHigh;
        final strokeColor = isActiveBeat
            ? (countingIn ? warmAccent : runningColor)
            : isSecondary
                ? scheme.primary
                : scheme.outlineVariant;

        if (isActiveBeat) {
          canvas.drawCircle(pos, r + 5.0, Paint()..color = fillColor.withValues(alpha: 0.28));
        }
        canvas.drawCircle(pos, r, Paint()..color = fillColor);
        canvas.drawCircle(
          pos,
          r,
          Paint()
            ..style = PaintingStyle.stroke
            ..color = strokeColor
            ..strokeWidth = isSecondary || isActiveBeat ? 1.8 : 1.1,
        );
        _drawCenteredText(
          canvas,
          '$b',
          pos,
          labelStyle.copyWith(
            fontSize: _safeClamp(nodeRadius * 0.88, 8.5, 12.0),
            fontWeight: isSecondary || isActiveBeat ? FontWeight.w800 : FontWeight.w600,
            color: isActiveBeat ? onColor(fillColor) : (isSecondary ? scheme.primary : scheme.onSurfaceVariant),
          ),
        );
      }
    }

    // Glowing rotating playhead needle.
    if (isPlaying) {
      final needleAngle = -math.pi / 2 + playheadFrac * math.pi * 2;
      final needleColor = countingIn ? warmAccent : runningColor;
      final start = Offset(
        cx + math.cos(needleAngle) * (innerR + 2),
        cy + math.sin(needleAngle) * (innerR + 2),
      );
      final end = Offset(
        cx + math.cos(needleAngle) * (outerR + 4),
        cy + math.sin(needleAngle) * (outerR + 4),
      );
      // Soft outer glow stroke.
      canvas.drawLine(
        start,
        end,
        Paint()
          ..color = needleColor.withValues(alpha: 0.32)
          ..strokeWidth = 7.0
          ..strokeCap = StrokeCap.round,
      );
      // Crisp needle core.
      canvas.drawLine(
        start,
        end,
        Paint()
          ..color = needleColor
          ..strokeWidth = 2.6
          ..strokeCap = StrokeCap.round,
      );
      canvas.drawCircle(end, 4.0, Paint()..color = Colors.white);
      canvas.drawCircle(
        end,
        4.0,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = needleColor
          ..strokeWidth = 1.6,
      );
    }

    // Center readout: Count-in 1..N OR Time Signature + BPM.
    final liveBpm = (tick?.bpm ?? preset.bpm).round();
    if (countingIn) {
      _drawCenteredText(
        canvas,
        countInLabel.toUpperCase(),
        Offset(cx, cy - innerR * 0.34),
        labelStyle.copyWith(
          fontSize: _safeClamp(innerR * 0.21, 8.5, 11.5),
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
          color: warmAccent,
        ),
      );
      _drawCenteredText(
        canvas,
        '${tick.beat}',
        Offset(cx, cy + innerR * 0.10),
        labelStyle.copyWith(
          fontSize: _safeClamp(innerR * 0.72, 20.0, 44.0),
          fontWeight: FontWeight.w900,
          color: warmAccent,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      );
    } else {
      _drawCenteredText(
        canvas,
        preset.timeSignatureLabel,
        Offset(cx, cy - innerR * 0.16),
        labelStyle.copyWith(
          fontSize: _safeClamp(innerR * 0.56, 16.0, 34.0),
          fontWeight: FontWeight.w900,
          color: scheme.onSurface,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      );
      _drawCenteredText(
        canvas,
        '$liveBpm BPM',
        Offset(cx, cy + innerR * 0.34),
        labelStyle.copyWith(
          fontSize: _safeClamp(innerR * 0.24, 10.0, 14.5),
          fontWeight: FontWeight.w700,
          color: isPlaying ? runningColor : scheme.onSurfaceVariant,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      );
      if (preset.bars > 1 && isPlaying) {
        _drawCenteredText(
          canvas,
          '${currentBarIdx + 1}/${preset.bars}',
          Offset(cx, cy + innerR * 0.64),
          labelStyle.copyWith(
            fontSize: _safeClamp(innerR * 0.18, 8.5, 11.0),
            fontWeight: FontWeight.w600,
            color: scheme.onSurfaceVariant,
          ),
        );
      }
    }
  }

  void _paintStrumPendulumZone(Canvas canvas, Rect rect, RhythmTickEvent? tick, bool isDark) {
    final cx = rect.center.dx;
    final top = rect.top + 6;
    final bot = rect.bottom - 6;
    final availH = math.max(80.0, bot - top);

    final strumMuted = mutes['strum'] ?? false;
    final isPlaying = playing && tick != null && !tick.countingIn;
    final activeStepIdx = isPlaying ? rhythmAbsoluteStep(preset, tick) : -1;
    final currentStep = (activeStepIdx >= 0 && activeStepIdx < preset.steps.length)
        ? preset.steps[activeStepIdx]
        : null;
    final shownStroke = strumMuted
        ? StrumStroke.rest
        : (isPlaying
            ? (currentStep?.strum.isAudible == true ? currentStep!.strum : anim.activeStroke)
            : StrumStroke.rest);

    // 1. Active Chord Pill at the top.
    final pillH = _safeClamp(availH * 0.14, 22.0, 30.0);
    final pillW = _safeClamp(rect.width * 0.56, 54.0, 112.0);
    final pillRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, top + pillH * 0.5), width: pillW, height: pillH),
      Radius.circular(pillH * 0.5),
    );
    canvas.drawRRect(
      pillRect,
      Paint()
        ..color = strumMuted
            ? scheme.surfaceContainerHigh
            : scheme.primary.withValues(alpha: isDark ? 0.22 : 0.14),
    );
    canvas.drawRRect(
      pillRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..color = strumMuted ? scheme.outlineVariant : scheme.primary.withValues(alpha: 0.72)
        ..strokeWidth = 1.3,
    );
    _drawCenteredText(
      canvas,
      chordName,
      pillRect.center,
      labelStyle.copyWith(
        fontSize: _safeClamp(pillH * 0.54, 11.0, 15.0),
        fontWeight: FontWeight.w800,
        color: strumMuted ? scheme.onSurfaceVariant : scheme.primary,
      ),
    );

    // 2. Strumming Hand Pendulum Track + Guitar Strings Hint.
    final trackTop = top + pillH + 16;
    final ribbonH = 22.0;
    final trackBot = math.max(trackTop + 44.0, bot - ribbonH - 12);
    final trackMidY = (trackTop + trackBot) * 0.5;
    final halfSpan = math.max(18.0, (trackBot - trackTop) * 0.42);

    // Subtle 6 horizontal guitar string lines across the pendulum middle.
    final strW = _safeClamp(rect.width * 0.62, 48.0, 124.0);
    for (var s = 0; s < 6; s++) {
      final sy = trackMidY - halfSpan * 0.48 + (halfSpan * 0.96) * (s / 5);
      canvas.drawLine(
        Offset(cx - strW * 0.5, sy),
        Offset(cx + strW * 0.5, sy),
        Paint()
          ..color = scheme.outlineVariant.withValues(alpha: strumMuted ? 0.18 : (0.34 + s * 0.04))
          ..strokeWidth = 1.6 - s * 0.14,
      );
    }

    // Vertical pendulum rail.
    canvas.drawLine(
      Offset(cx, trackTop),
      Offset(cx, trackBot),
      Paint()
        ..color = scheme.outlineVariant.withValues(alpha: 0.35)
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round,
    );

    // Pick / emblem position along the pendulum (-1 top .. +1 bottom).
    final posNorm = isPlaying ? anim.pendulumPos.clamp(-1.0, 1.0) : 0.0;
    final pickY = trackMidY + posNorm * halfSpan;
    final emblemR = _safeClamp(math.min(rect.width * 0.21, halfSpan * 0.65), 18.0, 32.0);
    final emblemCenter = Offset(cx, pickY);

    final strokeColor = switch (shownStroke) {
      StrumStroke.down => scheme.primary,
      StrumStroke.up => runningColor,
      StrumStroke.mute => warmAccent,
      StrumStroke.rest => scheme.onSurfaceVariant,
    };

    // Ripple glow behind the emblem on every strum hit.
    if (isPlaying && !strumMuted && anim.strumGlow > 0.02 && shownStroke.isAudible) {
      final g = anim.strumGlow;
      final rippleR = reducedMotion ? emblemR + 6.0 : emblemR + 4.0 + (1.0 - g) * 18.0;
      canvas.drawCircle(
        emblemCenter,
        rippleR,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = strokeColor.withValues(alpha: (g * 0.58).clamp(0.0, 0.65))
          ..strokeWidth = 2.5,
      );
      canvas.drawCircle(
        emblemCenter,
        emblemR + 5.0,
        Paint()..color = strokeColor.withValues(alpha: (g * 0.24).clamp(0.0, 0.30)),
      );
    }

    // Stylized guitar pick / directional emblem circle.
    final activeFill = shownStroke.isAudible && isPlaying && !strumMuted
        ? strokeColor
        : scheme.surfaceContainerHigh;
    canvas.drawCircle(emblemCenter, emblemR, Paint()..color = activeFill);
    canvas.drawCircle(
      emblemCenter,
      emblemR,
      Paint()
        ..style = PaintingStyle.stroke
        ..color = shownStroke.isAudible && !strumMuted ? strokeColor : scheme.outlineVariant
        ..strokeWidth = 1.8,
    );

    final emblemGlyph = switch (shownStroke) {
      StrumStroke.down => '↓ D',
      StrumStroke.up => '↑ U',
      StrumStroke.mute => '✕ X',
      StrumStroke.rest => strumMuted ? '×' : '—',
    };
    _drawCenteredText(
      canvas,
      emblemGlyph,
      emblemCenter,
      labelStyle.copyWith(
        fontSize: _safeClamp(emblemR * 0.62, 11.0, 18.0),
        fontWeight: FontWeight.w900,
        color: shownStroke.isAudible && isPlaying && !strumMuted
            ? onColor(strokeColor)
            : (shownStroke.isAudible && !strumMuted ? strokeColor : scheme.onSurfaceVariant),
      ),
    );

    // 3. Compact strum sequence ribbon along the bottom of the strum zone.
    final perBar = math.max(1, preset.stepsPerBar);
    final barIdx = isPlaying ? rhythmBarIndex(preset, tick) : 0;
    final barStart = barIdx * perBar;
    final activeInBar = isPlaying ? (tick.step % perBar) : -1;
    final ribbonW = math.max(40.0, rect.width - 12);
    final cellW = ribbonW / perBar;
    final ribbonY = bot - ribbonH * 0.5;
    final startX = rect.left + 6;

    for (var i = 0; i < perBar; i++) {
      final idx = barStart + i;
      final st = idx < preset.steps.length ? preset.steps[idx].strum : StrumStroke.rest;
      final x = startX + (i + 0.5) * cellW;
      final isCur = i == activeInBar;
      final text = st == StrumStroke.rest ? '·' : st.wire;
      if (isCur) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(center: Offset(x, ribbonY), width: math.max(12.0, cellW - 2), height: 18),
            const Radius.circular(4),
          ),
          Paint()..color = runningColor.withValues(alpha: 0.22),
        );
      }
      _drawCenteredText(
        canvas,
        text,
        Offset(x, ribbonY),
        labelStyle.copyWith(
          fontSize: cellW < 14 ? 8.5 : 10.5,
          fontWeight: isCur || st.isAudible ? FontWeight.w800 : FontWeight.w500,
          color: strumMuted
              ? scheme.onSurfaceVariant.withValues(alpha: 0.4)
              : isCur
                  ? runningColor
                  : switch (st) {
                      StrumStroke.down => scheme.primary,
                      StrumStroke.up => runningColor,
                      StrumStroke.mute => warmAccent,
                      StrumStroke.rest => scheme.onSurfaceVariant.withValues(alpha: 0.55),
                    },
        ),
      );
    }
  }

  void _paintCompactStrumBadge(Canvas canvas, Size size, RhythmTickEvent? tick, bool isDark) {
    final strumMuted = mutes['strum'] ?? false;
    final isPlaying = playing && tick != null && !tick.countingIn;
    final activeStepIdx = isPlaying ? rhythmAbsoluteStep(preset, tick) : -1;
    final currentStep = (activeStepIdx >= 0 && activeStepIdx < preset.steps.length)
        ? preset.steps[activeStepIdx]
        : null;
    final shownStroke = strumMuted
        ? StrumStroke.rest
        : (isPlaying
            ? (currentStep?.strum.isAudible == true ? currentStep!.strum : anim.activeStroke)
            : StrumStroke.rest);

    final badgeRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(size.width - 78, 8, 70, 44),
      const Radius.circular(10),
    );
    final strokeColor = switch (shownStroke) {
      StrumStroke.down => scheme.primary,
      StrumStroke.up => runningColor,
      StrumStroke.mute => warmAccent,
      StrumStroke.rest => scheme.outlineVariant,
    };
    canvas.drawRRect(
      badgeRect,
      Paint()..color = scheme.surfaceContainerHigh.withValues(alpha: isDark ? 0.90 : 0.95),
    );
    canvas.drawRRect(
      badgeRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..color = shownStroke.isAudible && isPlaying ? strokeColor : scheme.outlineVariant
        ..strokeWidth = 1.4,
    );
    _drawCenteredText(
      canvas,
      chordName,
      Offset(badgeRect.center.dx, badgeRect.top + 13),
      labelStyle.copyWith(fontSize: 10.5, fontWeight: FontWeight.w800, color: scheme.primary),
    );
    final glyph = switch (shownStroke) {
      StrumStroke.down => '↓ D',
      StrumStroke.up => '↑ U',
      StrumStroke.mute => '✕ X',
      StrumStroke.rest => '—',
    };
    _drawCenteredText(
      canvas,
      glyph,
      Offset(badgeRect.center.dx, badgeRect.top + 31),
      labelStyle.copyWith(
        fontSize: 12.0,
        fontWeight: FontWeight.w900,
        color: shownStroke.isAudible && !strumMuted ? strokeColor : scheme.onSurfaceVariant,
      ),
    );
  }

  void _drawCenteredText(Canvas canvas, String text, Offset center, TextStyle style) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    tp.paint(canvas, Offset(center.dx - tp.width * 0.5, center.dy - tp.height * 0.5));
  }

  @override
  bool shouldRepaint(covariant RhythmStagePainter oldDelegate) =>
      oldDelegate.preset != preset ||
      oldDelegate.playing != playing ||
      oldDelegate.chordName != chordName ||
      oldDelegate.scheme != scheme ||
      oldDelegate.runningColor != runningColor ||
      oldDelegate.warmAccent != warmAccent ||
      oldDelegate.reducedMotion != reducedMotion ||
      !mapEquals(oldDelegate.mutes, mutes);
}

/// Compact 1-bar visual groove strip for Library `RhythmRow` cards, Ask AI preview cards,
/// and the Web Rhythm Packs browser: renders color-coded vertical bars for strum (`D`/`U`/`X`),
/// kick, snare, and hi-hat across the bar's steps.
class RhythmMiniStripPainter extends CustomPainter {
  const RhythmMiniStripPainter({
    required this.preset,
    required this.scheme,
    this.accentColor,
    this.warmColor,
  });

  final RhythmPreset preset;
  final ColorScheme scheme;
  final Color? accentColor;
  final Color? warmColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 4 || size.height <= 4) return;
    final perBar = math.max(1, preset.stepsPerBar);
    final steps = preset.steps.take(perBar).toList(growable: false);
    if (steps.isEmpty) return;

    final primary = accentColor ?? scheme.primary;
    final warm = warmColor ?? const Color(0xFFED5B00);
    final upColor = const Color(0xFF2EA868);
    final hatColor = scheme.onSurfaceVariant.withValues(alpha: 0.65);

    final bg = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(5));
    canvas.drawRRect(bg, Paint()..color = scheme.surfaceContainerHighest.withValues(alpha: 0.55));

    final padX = 4.0;
    final padY = 3.0;
    final innerW = math.max(4.0, size.width - padX * 2);
    final innerH = math.max(4.0, size.height - padY * 2);
    final colW = innerW / perBar;
    final barW = _safeClamp(colW * 0.56, 2.0, 9.0);

    // 4 vertical bands: Hi-hat (top), Strum (upper-mid), Snare (lower-mid), Kick (bottom).
    final hatY = padY;
    final hatH = innerH * 0.18;
    final strumY = padY + innerH * 0.22;
    final strumH = innerH * 0.30;
    final snareY = padY + innerH * 0.56;
    final snareH = innerH * 0.20;
    final kickY = padY + innerH * 0.78;
    final kickH = innerH * 0.22;

    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      final cx = padX + (i + 0.5) * colW;
      final isBeat = i % preset.subdivision == 0;

      // Subtle beat grid hairline.
      if (isBeat && i > 0) {
        final gx = padX + i * colW;
        canvas.drawLine(
          Offset(gx, padY),
          Offset(gx, size.height - padY),
          Paint()
            ..color = scheme.outlineVariant.withValues(alpha: 0.35)
            ..strokeWidth = 0.8,
        );
      }

      // Hi-Hat pip.
      if (step.hat > 0.05) {
        final h = math.max(2.0, hatH * step.hat);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(cx - barW * 0.35, hatY + (hatH - h), barW * 0.7, h),
            const Radius.circular(1.5),
          ),
          Paint()..color = hatColor.withValues(alpha: (0.4 + step.hat * 0.6).clamp(0.3, 1.0)),
        );
      }

      // Strum bar (D / U / X).
      if (step.strum.isAudible) {
        final strumColor = switch (step.strum) {
          StrumStroke.down => primary,
          StrumStroke.up => upColor,
          StrumStroke.mute => warm,
          StrumStroke.rest => Colors.transparent,
        };
        final frac = step.strum == StrumStroke.mute ? 0.55 : 0.95;
        final h = math.max(2.5, strumH * frac);
        final y = step.strum == StrumStroke.up ? strumY : (strumY + strumH - h);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(cx - barW * 0.5, y, barW, h),
            const Radius.circular(2.0),
          ),
          Paint()..color = strumColor,
        );
      }

      // Snare bar.
      if (step.snare > 0.05) {
        final h = math.max(2.0, snareH * step.snare);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(cx - barW * 0.45, snareY + (snareH - h) * 0.5, barW * 0.9, h),
            const Radius.circular(1.5),
          ),
          Paint()..color = warm.withValues(alpha: (0.45 + step.snare * 0.55).clamp(0.35, 1.0)),
        );
      }

      // Kick bar.
      if (step.kick > 0.05) {
        final h = math.max(2.2, kickH * step.kick);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(cx - barW * 0.5, kickY + (kickH - h), barW, h),
            const Radius.circular(1.5),
          ),
          Paint()..color = primary.withValues(alpha: (0.45 + step.kick * 0.55).clamp(0.35, 1.0)),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant RhythmMiniStripPainter oldDelegate) =>
      oldDelegate.preset != preset ||
      oldDelegate.scheme != scheme ||
      oldDelegate.accentColor != accentColor ||
      oldDelegate.warmColor != warmColor;
}
