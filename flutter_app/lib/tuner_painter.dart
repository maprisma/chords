// Bespoke animated CustomPainters for the Maprisma Chords Tuner page:
// - [InstrumentTunerPainter]: studio-lit 3D-beveled headstock, animated tuning pegs with
//   directional tighten/loosen arcs, physics-driven vibrating standing-wave strings, and
//   glowing harmonic orb nodes (inspired by Maprisma's map_3d / map_lights) tailored to
//   Guitar (3+3), Violin (carved scroll + pegbox + bow shimmer), and Bass (4-in-line / 4+1
//   with cloverleaf keys and coiled heavy strings).
// - [TunerGaugePainter]: smooth spring-damped precision cents arc meter (-50¢ .. +50¢).
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'theme.dart';

/// Clamps [value] into `[lo, hi]`, safely returning [hi] when a very narrow viewport has `hi < lo`.
double _safeClamp(double value, double lo, double hi) =>
    hi <= lo ? hi : value.clamp(lo, hi);

/// Shared geometry for hit-testing strings and tuning pegs on [InstrumentTunerPainter].
final class InstrumentStageGeometry {
  InstrumentStageGeometry({
    required this.size,
    required this.instrument,
    required this.stringCount,
  }) {
    final w = math.max(80.0, size.width);
    final h = math.max(120.0, size.height);
    cx = w * 0.5;
    nutY = switch (instrument) {
      TunerInstrument.violin => h * 0.56,
      TunerInstrument.bass => h * 0.54,
      TunerInstrument.guitar => h * 0.52,
      TunerInstrument.ukulele => h * 0.50,
    };
    bottomY = math.max(nutY + 24.0, h - 18.0);
    neckHalfW = switch (instrument) {
      TunerInstrument.guitar => _safeClamp(math.min(w * 0.145, h * 0.125), 22.0, math.min(82.0, w * 0.22)),
      TunerInstrument.violin => _safeClamp(math.min(w * 0.095, h * 0.088), 16.0, math.min(58.0, w * 0.18)),
      TunerInstrument.bass => _safeClamp(math.min(w * 0.140, h * 0.120), 22.0, math.min(80.0, w * 0.22)),
      TunerInstrument.ukulele => _safeClamp(math.min(w * 0.125, h * 0.110), 20.0, math.min(72.0, w * 0.21)),
    };
    headTopY = switch (instrument) {
      TunerInstrument.violin => h * 0.10,
      TunerInstrument.bass => h * 0.09,
      TunerInstrument.guitar => h * 0.10,
      TunerInstrument.ukulele => h * 0.12,
    };

    // Nut X positions (lowest-pitched string on the left -> highest on the right).
    final nutPad = neckHalfW * 0.22;
    final nutSpan = (neckHalfW - nutPad) * 2;
    nutXs = List<double>.generate(stringCount, (i) {
      if (stringCount <= 1) return cx;
      return (cx - neckHalfW + nutPad) + nutSpan * (i / (stringCount - 1));
    });
    // Bottom fan-out X positions (slightly wider along the fingerboard).
    final botHalfW = neckHalfW * 1.18;
    final botPad = botHalfW * 0.20;
    final botSpan = (botHalfW - botPad) * 2;
    bottomXs = List<double>.generate(stringCount, (i) {
      if (stringCount <= 1) return cx;
      return (cx - botHalfW + botPad) + botSpan * (i / (stringCount - 1));
    });

    // Post (capstan) and peg handle coordinates per instrument.
    posts = <Offset>[];
    pegs = <Offset>[];
    pegIsLeft = <bool>[];

    switch (instrument) {
      case TunerInstrument.guitar:
        // Classic 3+3 layout: left side bottom->top = strings 0, 1, 2 (E2, A2, D3);
        // right side top->bottom = strings 3, 4, 5 (G3, B3, E4).
        final headHalfW = _safeClamp(neckHalfW * 1.48, 30.0, math.min(126.0, w * 0.30));
        final pegOut = _safeClamp(headHalfW + 34.0, headHalfW + 14.0, w * 0.40);
        final rows = [
          nutY - (nutY - headTopY) * 0.24,
          nutY - (nutY - headTopY) * 0.54,
          nutY - (nutY - headTopY) * 0.82,
        ];
        final half = (stringCount + 1) ~/ 2;
        for (var i = 0; i < stringCount; i++) {
          final left = i < half;
          final rowIdx = left ? i : (stringCount - 1 - i);
          final y = rows[rowIdx.clamp(0, rows.length - 1)];
          final postX = left ? cx - headHalfW * 0.56 : cx + headHalfW * 0.56;
          final pegX = left ? cx - pegOut : cx + pegOut;
          posts.add(Offset(postX, y));
          pegs.add(Offset(pegX, y));
          pegIsLeft.add(left);
        }

      case TunerInstrument.violin:
        // Authentic violin pegbox layout:
        // Left (bass side): G3 (index 0, lower), D4 (index 1, upper).
        // Right (treble side): A4 (index 2, upper), E5 (index 3, lower).
        final boxHalfW = _safeClamp(neckHalfW * 0.92, 16.0, math.min(56.0, w * 0.22));
        final pegOut = _safeClamp(boxHalfW + 52.0, boxHalfW + 18.0, w * 0.38);
        final boxTop = headTopY + (nutY - headTopY) * 0.34;
        final boxH = nutY - boxTop;
        final ys = [
          boxTop + boxH * 0.72, // G3 (left lower)
          boxTop + boxH * 0.28, // D4 (left upper)
          boxTop + boxH * 0.20, // A4 (right upper)
          boxTop + boxH * 0.62, // E5 (right lower)
        ];
        final leftFlags = [true, true, false, false];
        for (var i = 0; i < stringCount; i++) {
          final left = i < leftFlags.length ? leftFlags[i] : (i % 2 == 0);
          final y = i < ys.length ? ys[i] : boxTop + boxH * (0.25 + 0.5 * i / math.max(1, stringCount - 1));
          posts.add(Offset(nutXs[i], y));
          pegs.add(Offset(left ? cx - pegOut : cx + pegOut, y));
          pegIsLeft.add(left);
        }

      case TunerInstrument.bass:
        // 4-in-line Fender-style headstock (all 4 cloverleaf keys on left),
        // or 4+1 for 5-string bass (B0..D2 on left, G2 on right).
        final fiveString = stringCount >= 5;
        final leftCount = fiveString ? stringCount - 1 : stringCount;
        final headH = nutY - headTopY;
        final postBaseX = cx - neckHalfW * 0.52;
        final pegOutLeft = _safeClamp(neckHalfW * 1.95 + 26.0, neckHalfW + 16.0, w * 0.40);
        final pegOutRight = _safeClamp(neckHalfW * 1.65 + 24.0, neckHalfW + 14.0, w * 0.38);
        for (var i = 0; i < stringCount; i++) {
          if (fiveString && i == stringCount - 1) {
            final y = nutY - headH * 0.30;
            posts.add(Offset(cx + neckHalfW * 0.55, y));
            pegs.add(Offset(cx + pegOutRight, y));
            pegIsLeft.add(false);
          } else {
            // Lowest string (i=0) closest to nut, highest left string near tip.
            final frac = leftCount <= 1 ? 0.5 : (0.18 + 0.70 * (i / (leftCount - 1)));
            final y = nutY - headH * frac;
            final xDrift = (frac - 0.18) * neckHalfW * 0.36;
            posts.add(Offset(postBaseX + xDrift, y));
            pegs.add(Offset(cx - pegOutLeft + xDrift * 0.4, y));
            pegIsLeft.add(true);
          }
        }

      case TunerInstrument.ukulele:
        // Classic 2+2 ukulele headstock: left side bottom->top = strings 0, 1 (G, C);
        // right side top->bottom = strings 2, 3 (E, A).
        final headHalfW = _safeClamp(neckHalfW * 1.40, 26.0, math.min(108.0, w * 0.28));
        final pegOut = _safeClamp(headHalfW + 30.0, headHalfW + 14.0, w * 0.39);
        final rows = [
          nutY - (nutY - headTopY) * 0.30,
          nutY - (nutY - headTopY) * 0.72,
        ];
        final half = (stringCount + 1) ~/ 2;
        for (var i = 0; i < stringCount; i++) {
          final left = i < half;
          final rowIdx = left ? i : (stringCount - 1 - i);
          final y = rows[rowIdx.clamp(0, rows.length - 1)];
          final postX = left ? cx - headHalfW * 0.54 : cx + headHalfW * 0.54;
          final pegX = left ? cx - pegOut : cx + pegOut;
          posts.add(Offset(postX, y));
          pegs.add(Offset(pegX, y));
          pegIsLeft.add(left);
        }
    }
  }

  final Size size;
  final TunerInstrument instrument;
  final int stringCount;

  late final double cx, nutY, bottomY, neckHalfW, headTopY;
  late final List<double> nutXs, bottomXs;
  late final List<Offset> posts, pegs;
  late final List<bool> pegIsLeft;

  /// Returns the string index (`0..stringCount-1`) hit by [pos] (either near a peg or a string),
  /// or `null` if nothing was hit.
  int? hitTest(Offset pos) {
    // 1. Check tuning pegs + badges first (generous 28 px tap target).
    var bestIdx = -1;
    var bestDist = 30.0;
    for (var i = 0; i < pegs.length; i++) {
      final d = (pos - pegs[i]).distance;
      if (d < bestDist) {
        bestDist = d;
        bestIdx = i;
      }
      // Also allow tapping anywhere in the label zone beside the peg (including edge-clamped labels).
      final labelRect = pegIsLeft[i]
          ? Rect.fromLTRB(4.0, pegs[i].dy - 18.0, pegs[i].dx - 8.0, pegs[i].dy + 18.0)
          : Rect.fromLTRB(pegs[i].dx + 8.0, pegs[i].dy - 18.0, size.width - 4.0, pegs[i].dy + 18.0);
      if (labelRect.contains(pos)) {
        return i;
      }
    }
    if (bestIdx >= 0) return bestIdx;

    // 2. Check vibrating string segment below the nut.
    if (pos.dy >= nutY - 8 && pos.dy <= bottomY + 12) {
      final t = ((pos.dy - nutY) / math.max(1.0, bottomY - nutY)).clamp(0.0, 1.0);
      var strDist = 18.0;
      for (var i = 0; i < stringCount; i++) {
        final sx = nutXs[i] + (bottomXs[i] - nutXs[i]) * t;
        final d = (pos.dx - sx).abs();
        if (d < strDist) {
          strDist = d;
          bestIdx = i;
        }
      }
    }
    return bestIdx >= 0 ? bestIdx : null;
  }
}

/// Animation snapshot driven smoothly by a Ticker in [TunerPage].
final class TunerAnimState extends ChangeNotifier {
  double phase = 0.0; // continuous radians for standing-wave motion
  double amplitude = 0.0; // 0..1 active string vibration amplitude
  double bowProgress = 0.0; // 0..1 smooth violin bow-stroke cycle
  double pegAngle = 0.0; // subtle directional peg turn oscillation (-1..+1)
  double lockGlow = 0.0; // 0..1 emerald resonance glow when in tune
  double ripple = 0.0; // 0..1 expanding celebration ring on in-tune lock
  double needleCents = 0.0; // spring-smoothed cents (-50..+50)
  int? activeString; // vibrating / detected string index
  TunerDirection? direction;
  bool voiced = false;

  void notify() => notifyListeners();
}

/// Studio-rendered animated instrument stage for Guitar, Violin, and Bass.
class InstrumentTunerPainter extends CustomPainter {
  InstrumentTunerPainter({
    required this.anim,
    required this.instrument,
    required this.preset,
    required this.naming,
    required this.scheme,
    required this.tunedColor,
    required this.tunedStrings,
    required this.lockedString,
    required this.playingString,
    required this.labelStyle,
    required this.tightenLabel,
    required this.loosenLabel,
    required this.reducedMotion,
  }) : super(repaint: anim);

  final TunerAnimState anim;
  final TunerInstrument instrument;
  final TuningPreset preset;
  final NoteNaming naming;
  final ColorScheme scheme;
  final Color tunedColor;
  final Set<int> tunedStrings;
  final int? lockedString;
  final int? playingString;
  final TextStyle labelStyle;
  final String tightenLabel;
  final String loosenLabel;
  final bool reducedMotion;

  Color get _flatColor => const Color(0xFF3B82F6); // crisp sky-blue (too low)
  Color get _sharpColor => const Color(0xFFEF6C2E); // warm amber-orange (too high)

  Color _stateColor(TunerDirection? dir) => switch (dir) {
    TunerDirection.inTune => tunedColor,
    TunerDirection.flat => _flatColor,
    TunerDirection.sharp => _sharpColor,
    null => scheme.primary,
  };

  @override
  void paint(Canvas canvas, Size size) {
    final g = InstrumentStageGeometry(
      size: size,
      instrument: instrument,
      stringCount: preset.strings.length,
    );
    final dark = scheme.brightness == Brightness.dark;
    final rawActive = anim.activeString ?? playingString ?? lockedString;
    final activeIdx = (rawActive != null && rawActive >= 0 && rawActive < preset.strings.length) ? rawActive : null;
    final activeColor = _stateColor(anim.voiced ? anim.direction : null);

    _paintBackdrop(canvas, size, g, dark, activeColor);
    _paintNeckAndHeadstock(canvas, g, dark);
    _paintNutAndFrets(canvas, g, dark);
    _paintStrings(canvas, g, dark, activeIdx, activeColor);
    if (instrument == TunerInstrument.violin && activeIdx != null && anim.amplitude > 0.08) {
      _paintViolinBowShimmer(canvas, g, activeIdx, activeColor);
    }
    _paintPegs(canvas, g, dark, activeIdx, activeColor);
    if (activeIdx != null && anim.lockGlow > 0.04) {
      _paintInTuneHarmony(canvas, g, activeIdx);
    }
  }

  void _paintBackdrop(Canvas canvas, Size size, InstrumentStageGeometry g, bool dark, Color accent) {
    final rect = Offset.zero & size;
    // Studio overhead radial spotlight (inspired by map_3d.dart).
    final spotCenter = Offset(g.cx, g.nutY * 0.72);
    final spotRadius = math.max(size.width, size.height) * 0.72;
    final glowAlpha = (dark ? 0.16 : 0.10) + anim.lockGlow * 0.12 + anim.amplitude * 0.05;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: Alignment((spotCenter.dx / size.width) * 2 - 1, (spotCenter.dy / size.height) * 2 - 1),
          radius: 0.95,
          colors: [
            accent.withValues(alpha: glowAlpha.clamp(0.0, 0.35)),
            scheme.surfaceContainerLow.withValues(alpha: 0.0),
          ],
        ).createShader(rect),
    );

    // Subtle concentric acoustic soundwaves behind the neck when vibrating.
    if (anim.amplitude > 0.06 && !reducedMotion) {
      final waveCenter = Offset(g.cx, (g.nutY + g.bottomY) * 0.52);
      for (var k = 0; k < 3; k++) {
        final t = ((anim.phase * 0.14 + k / 3.0) % 1.0);
        final r = spotRadius * (0.14 + t * 0.44);
        final a = (1.0 - t) * anim.amplitude * (dark ? 0.22 : 0.14);
        canvas.drawCircle(
          waveCenter,
          r,
          Paint()
            ..color = accent.withValues(alpha: a.clamp(0.0, 0.28))
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.4,
        );
      }
    }
  }

  void _paintNeckAndHeadstock(Canvas canvas, InstrumentStageGeometry g, bool dark) {
    // 1. Neck extending from nut to bottom.
    final botHalfW = g.neckHalfW * 1.18;
    final neckPath = Path()
      ..moveTo(g.cx - g.neckHalfW, g.nutY)
      ..lineTo(g.cx + g.neckHalfW, g.nutY)
      ..lineTo(g.cx + botHalfW, g.bottomY + 18)
      ..lineTo(g.cx - botHalfW, g.bottomY + 18)
      ..close();

    // Soft cast shadow behind neck & headstock.
    final shadowPaint = Paint()
      ..color = Colors.black.withValues(alpha: dark ? 0.46 : 0.18)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12);

    final headPath = _buildHeadstockPath(g);

    canvas.save();
    canvas.translate(0, 5);
    canvas.drawPath(neckPath, shadowPaint);
    canvas.drawPath(headPath, shadowPaint);
    canvas.restore();

    // Instrument-authentic wood & finish palettes.
    final (woodLight, woodMid, woodDark, boardColor) = switch (instrument) {
      TunerInstrument.guitar => dark
          ? (const Color(0xFF6B422B), const Color(0xFF47291A), const Color(0xFF28150C), const Color(0xFF231915))
          : (const Color(0xFF8A583B), const Color(0xFF613A24), const Color(0xFF3E2213), const Color(0xFF32241E)),
      TunerInstrument.violin => dark
          ? (const Color(0xFFB56A28), const Color(0xFF844112), const Color(0xFF4A1F06), const Color(0xFF1A191C))
          : (const Color(0xFFCC7D32), const Color(0xFF9C5118), const Color(0xFF5D2A09), const Color(0xFF222024)),
      TunerInstrument.bass => dark
          ? (const Color(0xFF3F4654), const Color(0xFF282D38), const Color(0xFF171A21), const Color(0xFF271F1B))
          : (const Color(0xFFD7B585), const Color(0xFFB48C56), const Color(0xFF8A6534), const Color(0xFF3A2B22)),
      TunerInstrument.ukulele => dark
          ? (const Color(0xFF9C5D32), const Color(0xFF6E3D1E), const Color(0xFF3E1F0D), const Color(0xFF2A1D16))
          : (const Color(0xFFBE7944), const Color(0xFF8F5428), const Color(0xFF5A3114), const Color(0xFF3D2A20)),
    };

    // Draw neck fingerboard with 3D cylindrical side shading.
    final neckRect = Rect.fromLTRB(g.cx - botHalfW, g.nutY, g.cx + botHalfW, g.bottomY + 18);
    canvas.drawPath(
      neckPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            Color.lerp(boardColor, Colors.black, 0.35)!,
            Color.lerp(boardColor, Colors.white, dark ? 0.08 : 0.14)!,
            boardColor,
            Color.lerp(boardColor, Colors.black, 0.42)!,
          ],
          stops: const [0.0, 0.32, 0.70, 1.0],
        ).createShader(neckRect),
    );
    // Crisp side edge binding on neck.
    canvas.drawPath(
      neckPath,
      Paint()
        ..color = Colors.white.withValues(alpha: dark ? 0.12 : 0.25)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );

    // Draw headstock with directional wood/sheen gradient.
    final headRect = headPath.getBounds();
    canvas.drawPath(
      headPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [woodLight, woodMid, woodDark],
          stops: const [0.0, 0.52, 1.0],
        ).createShader(headRect),
    );

    // Subtle specular rim bevel (inspired by map_3d.dart).
    canvas.drawPath(
      headPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Colors.white.withValues(alpha: dark ? 0.26 : 0.42),
            Colors.white.withValues(alpha: 0.04),
            Colors.black.withValues(alpha: 0.35),
          ],
        ).createShader(headRect)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6,
    );

    // Instrument-specific headstock carved details.
    switch (instrument) {
      case TunerInstrument.guitar:
      case TunerInstrument.ukulele:
        // Subtle vertical wood grain & truss-rod bell cover (guitar).
        final grainPaint = Paint()
          ..color = Colors.black.withValues(alpha: 0.10)
          ..strokeWidth = 1.0;
        for (var k = -2; k <= 2; k++) {
          final gx = g.cx + k * g.neckHalfW * 0.38;
          canvas.drawLine(Offset(gx, g.headTopY + 14), Offset(gx * 0.96 + g.cx * 0.04, g.nutY - 4), grainPaint);
        }
        if (instrument == TunerInstrument.guitar) {
          final bell = Path()
            ..moveTo(g.cx, g.nutY - 28)
            ..quadraticBezierTo(g.cx + 12, g.nutY - 14, g.cx + 10, g.nutY - 3)
            ..lineTo(g.cx - 10, g.nutY - 3)
            ..quadraticBezierTo(g.cx - 12, g.nutY - 14, g.cx, g.nutY - 28)
            ..close();
          canvas.drawPath(bell, Paint()..color = Colors.black.withValues(alpha: 0.36));
          canvas.drawPath(
            bell,
            Paint()
              ..color = Colors.white.withValues(alpha: 0.16)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 0.8,
          );
        }

      case TunerInstrument.violin:
        // Recessed dark ebony pegbox channel + carved volute scroll at the crown!
        final boxTop = g.headTopY + (g.nutY - g.headTopY) * 0.34;
        final boxW = g.neckHalfW * 0.62;
        final channel = RRect.fromRectAndRadius(
          Rect.fromLTRB(g.cx - boxW, boxTop, g.cx + boxW, g.nutY - 2),
          const Radius.circular(6),
        );
        canvas.drawRRect(
          channel,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              colors: const [Color(0xFF140D08), Color(0xFF28190E), Color(0xFF0E0906)],
            ).createShader(channel.outerRect),
        );
        // Spiral volute scroll ornament at top of violin headstock.
        final scrollCenter = Offset(g.cx, g.headTopY + (boxTop - g.headTopY) * 0.48);
        final scrollR = ((boxTop - g.headTopY) * 0.44).clamp(12.0, 26.0);
        canvas.drawCircle(
          scrollCenter,
          scrollR,
          Paint()
            ..shader = RadialGradient(
              center: const Alignment(-0.35, -0.35),
              colors: [woodLight, woodMid, woodDark],
            ).createShader(Rect.fromCircle(center: scrollCenter, radius: scrollR)),
        );
        // Concentric carved spiral arcs.
        final spiral = Path();
        for (var s = 0; s <= 40; s++) {
          final frac = s / 40.0;
          final angle = frac * math.pi * 3.1 - math.pi * 0.5;
          final r = scrollR * (0.86 - frac * 0.68);
          final pt = Offset(scrollCenter.dx + math.cos(angle) * r, scrollCenter.dy + math.sin(angle) * r);
          if (s == 0) {
            spiral.moveTo(pt.dx, pt.dy);
          } else {
            spiral.lineTo(pt.dx, pt.dy);
          }
        }
        canvas.drawPath(
          spiral,
          Paint()
            ..color = Colors.black.withValues(alpha: 0.45)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.0
            ..strokeCap = StrokeCap.round,
        );
        canvas.drawCircle(
          scrollCenter,
          scrollR * 0.22,
          Paint()..color = const Color(0xFFE7BA7A).withValues(alpha: 0.72),
        );

      case TunerInstrument.bass:
        // Metallic round string-tree retainer & sleek headstock sheen arc.
        final treePos = Offset(g.cx + g.neckHalfW * 0.24, g.nutY - (g.nutY - g.headTopY) * 0.56);
        canvas.drawCircle(treePos + const Offset(0, 1.5), 6.0, Paint()..color = Colors.black.withValues(alpha: 0.35));
        canvas.drawCircle(
          treePos,
          5.5,
          Paint()
            ..shader = const RadialGradient(
              center: Alignment(-0.4, -0.4),
              colors: [Color(0xFFF3F5F8), Color(0xFF9AA3B0), Color(0xFF4A5260)],
            ).createShader(Rect.fromCircle(center: treePos, radius: 5.5)),
        );
    }
  }

  Path _buildHeadstockPath(InstrumentStageGeometry g) {
    final nw = g.neckHalfW;
    final top = g.headTopY;
    final nut = g.nutY;
    final h = nut - top;

    switch (instrument) {
      case TunerInstrument.guitar:
      case TunerInstrument.ukulele:
        final hw = _safeClamp(
          nw * (instrument == TunerInstrument.ukulele ? 1.40 : 1.48),
          26.0,
          math.min(instrument == TunerInstrument.ukulele ? 108.0 : 126.0, g.size.width * 0.30),
        );
        return Path()
          ..moveTo(g.cx - nw, nut)
          ..cubicTo(g.cx - nw * 1.15, nut - h * 0.14, g.cx - hw, nut - h * 0.22, g.cx - hw * 0.96, nut - h * 0.52)
          ..cubicTo(g.cx - hw * 0.94, top + h * 0.14, g.cx - hw * 0.88, top + h * 0.04, g.cx - hw * 0.64, top + 4)
          // Classic subtle crown dip at headstock top.
          ..quadraticBezierTo(g.cx - hw * 0.25, top - 2, g.cx, top + 6)
          ..quadraticBezierTo(g.cx + hw * 0.25, top - 2, g.cx + hw * 0.64, top + 4)
          ..cubicTo(g.cx + hw * 0.88, top + h * 0.04, g.cx + hw * 0.94, top + h * 0.14, g.cx + hw * 0.96, nut - h * 0.52)
          ..cubicTo(g.cx + hw, nut - h * 0.22, g.cx + nw * 1.15, nut - h * 0.14, g.cx + nw, nut)
          ..close();

      case TunerInstrument.violin:
        final bw = _safeClamp(nw * 1.06, 20.0, math.min(64.0, g.size.width * 0.24));
        final boxTop = top + h * 0.34;
        return Path()
          ..moveTo(g.cx - nw, nut)
          ..cubicTo(g.cx - bw * 1.12, nut - h * 0.22, g.cx - bw, boxTop + h * 0.12, g.cx - bw * 0.72, boxTop)
          ..quadraticBezierTo(g.cx - bw * 0.95, top + h * 0.16, g.cx, top)
          ..quadraticBezierTo(g.cx + bw * 0.95, top + h * 0.16, g.cx + bw * 0.72, boxTop)
          ..cubicTo(g.cx + bw, boxTop + h * 0.12, g.cx + bw * 1.12, nut - h * 0.22, g.cx + nw, nut)
          ..close();

      case TunerInstrument.bass:
        final lw = _safeClamp(nw * 1.62, 34.0, math.min(126.0, g.size.width * 0.32));
        final rw = _safeClamp(nw * 1.24, 28.0, math.min(96.0, g.size.width * 0.26));
        return Path()
          ..moveTo(g.cx - nw, nut)
          ..cubicTo(g.cx - lw * 0.98, nut - h * 0.10, g.cx - lw * 1.04, nut - h * 0.55, g.cx - lw * 0.72, top + h * 0.14)
          ..cubicTo(g.cx - lw * 0.45, top - 4, g.cx + rw * 0.52, top - 2, g.cx + rw * 0.85, top + h * 0.18)
          ..cubicTo(g.cx + rw * 1.10, top + h * 0.36, g.cx + rw * 0.60, nut - h * 0.32, g.cx + nw * 1.06, nut - h * 0.14)
          ..quadraticBezierTo(g.cx + nw * 1.02, nut - h * 0.04, g.cx + nw, nut)
          ..close();
    }
  }

  void _paintNutAndFrets(Canvas canvas, InstrumentStageGeometry g, bool dark) {
    // Ivory/ebony nut bar.
    final nutRect = RRect.fromRectAndRadius(
      Rect.fromLTRB(g.cx - g.neckHalfW - 1, g.nutY - 4, g.cx + g.neckHalfW + 1, g.nutY + 4),
      const Radius.circular(2.5),
    );
    final nutColor = instrument == TunerInstrument.violin ? const Color(0xFF1F1D20) : const Color(0xFFF0E7D5);
    canvas.drawRRect(
      nutRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color.lerp(nutColor, Colors.white, 0.28)!,
            nutColor,
            Color.lerp(nutColor, Colors.black, 0.25)!,
          ],
        ).createShader(nutRect.outerRect),
    );

    // Fret bars (Guitar & Bass only; Violin is fretless!).
    if (instrument != TunerInstrument.violin) {
      final span = g.bottomY - g.nutY;
      final fretFracs = [0.34, 0.66, 0.94];
      for (var f = 0; f < fretFracs.length; f++) {
        final y = g.nutY + span * fretFracs[f];
        final hw = g.neckHalfW * (1.0 + 0.18 * fretFracs[f]);
        canvas.drawLine(
          Offset(g.cx - hw + 2, y),
          Offset(g.cx + hw - 2, y),
          Paint()
            ..color = const Color(0xFFD0D5DD).withValues(alpha: dark ? 0.50 : 0.72)
            ..strokeWidth = 2.0,
        );
        // Subtle pearl position marker dot on fret 3 area.
        if (f == 1) {
          final dotY = g.nutY + span * ((fretFracs[0] + fretFracs[1]) * 0.5);
          canvas.drawCircle(
            Offset(g.cx, dotY),
            instrument == TunerInstrument.bass ? 4.8 : 3.8,
            Paint()..color = const Color(0xFFEAE3D2).withValues(alpha: 0.42),
          );
        }
      }
    } else {
      // Violin fine-tuner bridge hint near the bottom of the fingerboard.
      final bridgeY = g.bottomY - 8;
      final hw = g.neckHalfW * 1.12;
      canvas.drawLine(
        Offset(g.cx - hw, bridgeY),
        Offset(g.cx + hw, bridgeY),
        Paint()
          ..color = const Color(0xFFD9B37C).withValues(alpha: 0.45)
          ..strokeWidth = 2.6
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  void _paintStrings(Canvas canvas, InstrumentStageGeometry g, bool dark, int? activeIdx, Color activeColor) {
    final n = preset.strings.length;
    for (var i = 0; i < n; i++) {
      final isActive = activeIdx == i;
      final isTuned = tunedStrings.contains(i);
      final nutPt = Offset(g.nutXs[i], g.nutY);
      final botPt = Offset(g.bottomXs[i], g.bottomY + 12);
      final postPt = g.posts[i];

      // Realistic progressive string thickness (heaviest on lowest string index 0).
      final baseW = switch (instrument) {
        TunerInstrument.bass => 3.5 - (i / math.max(1, n - 1)) * 1.5,
        TunerInstrument.guitar => 2.5 - (i / math.max(1, n - 1)) * 1.35,
        TunerInstrument.violin => 1.8 - (i / math.max(1, n - 1)) * 0.75,
        TunerInstrument.ukulele => 1.85 - (i / math.max(1, n - 1)) * 0.45,
      };

      final idleColor = switch (instrument) {
        TunerInstrument.guitar => i < 3 ? const Color(0xFFD8A86C) : const Color(0xFFDCE3EC),
        TunerInstrument.violin => i == 0 ? const Color(0xFFC8CDD6) : (i == 3 ? const Color(0xFFE6C875) : const Color(0xFFD9DFE8)),
        TunerInstrument.bass => const Color(0xFFC6CFD9),
        TunerInstrument.ukulele => const Color(0xFFECE6D8), // nylon fluorocarbon strings
      };
      final lineColor = isActive
          ? Color.lerp(idleColor, activeColor, anim.voiced || playingString == i ? 0.85 : 0.45)!
          : (isTuned ? Color.lerp(idleColor, tunedColor, 0.45)! : idleColor.withValues(alpha: dark ? 0.72 : 0.82));

      // Upper headstock segment (post -> nut).
      canvas.drawLine(
        postPt,
        nutPt,
        Paint()
          ..color = lineColor.withValues(alpha: isActive ? 0.95 : 0.75)
          ..strokeWidth = math.max(1.0, baseW * 0.85)
          ..strokeCap = StrokeCap.round,
      );

      // Vibrating neck segment (nut -> bottom).
      final amp = isActive && !reducedMotion
          ? anim.amplitude *
              switch (instrument) {
                TunerInstrument.bass => 11.5,
                TunerInstrument.guitar => 8.5,
                TunerInstrument.violin => 6.0,
                TunerInstrument.ukulele => 7.2,
              }
          : 0.0;

      if (amp > 0.25) {
        // Multi-layer standing wave: blurred luminous aura + harmonic ghost + crisp core!
        final wavePath = _standingWavePath(nutPt, botPt, amp, anim.phase, harmonic2: 0.22);
        final ghostPath = _standingWavePath(nutPt, botPt, amp * 0.65, anim.phase + math.pi, harmonic2: 0.15);

        // Glowing halo behind vibrating string.
        canvas.drawPath(
          wavePath,
          Paint()
            ..color = activeColor.withValues(alpha: (0.28 + anim.lockGlow * 0.26).clamp(0.0, 0.55))
            ..style = PaintingStyle.stroke
            ..strokeWidth = baseW + 6.0
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5),
        );
        // Ghost opposite phase for authentic fast-string motion blur.
        canvas.drawPath(
          ghostPath,
          Paint()
            ..color = activeColor.withValues(alpha: 0.34)
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(1.0, baseW * 0.9),
        );
        // Primary bright vibrating string.
        canvas.drawPath(
          wavePath,
          Paint()
            ..color = Color.lerp(lineColor, Colors.white, 0.32)!
            ..style = PaintingStyle.stroke
            ..strokeWidth = baseW + 0.5
            ..strokeCap = StrokeCap.round,
        );
      } else {
        // Static / resting string (with subtle glow if selected).
        if (isActive) {
          canvas.drawLine(
            nutPt,
            botPt,
            Paint()
              ..color = activeColor.withValues(alpha: 0.26)
              ..strokeWidth = baseW + 5.0
              ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
          );
        }
        canvas.drawLine(
          nutPt,
          botPt,
          Paint()
            ..color = lineColor
            ..strokeWidth = baseW
            ..strokeCap = StrokeCap.round,
        );
      }

      // Bass coiled-wire highlight ticks on resting or lightly vibrating strings.
      if (instrument == TunerInstrument.bass && amp < 2.0) {
        final coilPaint = Paint()
          ..color = Colors.white.withValues(alpha: dark ? 0.22 : 0.32)
          ..strokeWidth = 0.8;
        final steps = ((botPt.dy - nutPt.dy) / 5.5).floor();
        for (var s = 1; s < steps; s++) {
          final f = s / steps;
          final px = nutPt.dx + (botPt.dx - nutPt.dx) * f;
          final py = nutPt.dy + (botPt.dy - nutPt.dy) * f;
          canvas.drawLine(Offset(px - baseW * 0.45, py - 1.2), Offset(px + baseW * 0.45, py + 1.2), coilPaint);
        }
      }
    }
  }

  Path _standingWavePath(Offset a, Offset b, double amp, double phase, {double harmonic2 = 0.2}) {
    const steps = 32;
    final path = Path();
    final dx = b.dx - a.dx;
    final dy = b.dy - a.dy;
    final len = math.max(1.0, math.sqrt(dx * dx + dy * dy));
    final nx = -dy / len;
    final ny = dx / len;
    final cos1 = math.cos(phase);
    final cos2 = math.cos(phase * 2.05 + 0.7);

    for (var s = 0; s <= steps; s++) {
      final u = s / steps;
      final env = math.sin(math.pi * u);
      final disp = amp * (env * cos1 + harmonic2 * math.sin(2 * math.pi * u) * cos2);
      final x = a.dx + dx * u + nx * disp;
      final y = a.dy + dy * u + ny * disp;
      if (s == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    return path;
  }

  /// Violin-exclusive glowing bow-stroke shimmer sliding smoothly across the bowed string.
  void _paintViolinBowShimmer(Canvas canvas, InstrumentStageGeometry g, int activeIdx, Color accent) {
    if (reducedMotion || activeIdx < 0 || activeIdx >= g.nutXs.length) return;
    final bowY = g.nutY + (g.bottomY - g.nutY) * 0.62;
    final stringX = g.nutXs[activeIdx] + (g.bottomXs[activeIdx] - g.nutXs[activeIdx]) * 0.62;
    final sweep = math.sin(anim.bowProgress * math.pi * 2); // -1..+1 smooth back-and-forth bow
    final bowLen = g.neckHalfW * 2.6;
    final x1 = stringX - bowLen * 0.5 + sweep * 26.0;
    final x2 = stringX + bowLen * 0.5 + sweep * 26.0;

    // Translucent bow-hair ribbon.
    canvas.drawLine(
      Offset(x1, bowY - 2),
      Offset(x2, bowY + 2),
      Paint()
        ..shader = LinearGradient(
          colors: [
            Colors.white.withValues(alpha: 0.0),
            const Color(0xFFFFF5E1).withValues(alpha: 0.55 * anim.amplitude),
            Colors.white.withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromPoints(Offset(x1, bowY), Offset(x2, bowY)))
        ..strokeWidth = 3.2
        ..strokeCap = StrokeCap.round,
    );

    // Rosin bow-contact radiant halo on the active string.
    final contact = Offset(stringX, bowY);
    final haloR = 16.0 + anim.amplitude * 10.0;
    canvas.drawCircle(
      contact,
      haloR,
      Paint()
        ..shader = RadialGradient(
          colors: [
            Colors.white.withValues(alpha: 0.65 * anim.amplitude),
            accent.withValues(alpha: 0.38 * anim.amplitude),
            accent.withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromCircle(center: contact, radius: haloR)),
    );
  }

  void _paintPegs(Canvas canvas, InstrumentStageGeometry g, bool dark, int? activeIdx, Color activeColor) {
    for (var i = 0; i < preset.strings.length; i++) {
      final s = preset.strings[i];
      final post = g.posts[i];
      final peg = g.pegs[i];
      final left = g.pegIsLeft[i];
      final isActive = activeIdx == i;
      final isTuned = tunedStrings.contains(i);
      final pegAccent = isActive ? activeColor : (isTuned ? tunedColor : scheme.outlineVariant);

      // Horizontal shaft connecting headstock capstan post to tuning key.
      canvas.drawLine(
        post,
        peg,
        Paint()
          ..color = instrument == TunerInstrument.violin
              ? const Color(0xFF2B2320)
              : (dark ? const Color(0xFFA7B0BC) : const Color(0xFF7D8694))
          ..strokeWidth = instrument == TunerInstrument.bass ? 4.8 : 3.2
          ..strokeCap = StrokeCap.round,
      );

      // Metallic capstan post / string bushing inside headstock.
      final postR = instrument == TunerInstrument.bass
          ? 7.2
          : (instrument == TunerInstrument.guitar || instrument == TunerInstrument.ukulele ? 5.2 : 3.4);
      canvas.drawCircle(post + const Offset(0, 1.2), postR + 1.0, Paint()..color = Colors.black.withValues(alpha: 0.35));
      canvas.drawCircle(
        post,
        postR,
        Paint()
          ..shader = RadialGradient(
            center: const Alignment(-0.35, -0.35),
            colors: instrument == TunerInstrument.violin
                ? const [Color(0xFF4A3D37), Color(0xFF1F1A18)]
                : const [Color(0xFFF3F6FA), Color(0xFF9EA7B4), Color(0xFF535B66)],
          ).createShader(Rect.fromCircle(center: post, radius: postR)),
      );

      // Active peg halo + directional Tighten / Loosen rotation arrow!
      if (isActive) {
        final haloR = instrument == TunerInstrument.bass ? 24.0 : 20.0;
        canvas.drawCircle(
          peg,
          haloR,
          Paint()
            ..shader = RadialGradient(
              colors: [
                activeColor.withValues(alpha: anim.voiced || playingString == i ? 0.38 : 0.22),
                activeColor.withValues(alpha: 0.0),
              ],
            ).createShader(Rect.fromCircle(center: peg, radius: haloR)),
        );

        // Directional turn arrow arc when voiced and flat/sharp.
        if (anim.voiced && (anim.direction == TunerDirection.flat || anim.direction == TunerDirection.sharp)) {
          final tighten = anim.direction == TunerDirection.flat;
          // On left pegs: turning counter-clockwise tightens (visual cue up/away);
          // on right pegs: turning clockwise tightens.
          final cw = left ? !tighten : tighten;
          final arcR = instrument == TunerInstrument.bass ? 20.0 : 17.5;
          final startA = left ? math.pi * 0.65 : -math.pi * 0.35;
          final sweepA = (cw ? 1.0 : -1.0) * math.pi * 0.72;
          final arcPaint = Paint()
            ..color = activeColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.4
            ..strokeCap = StrokeCap.round;
          canvas.drawArc(Rect.fromCircle(center: peg, radius: arcR), startA, sweepA, false, arcPaint);

          // Arrowhead at end of arc.
          final endA = startA + sweepA;
          final tip = Offset(peg.dx + math.cos(endA) * arcR, peg.dy + math.sin(endA) * arcR);
          final tangent = endA + (cw ? math.pi / 2 : -math.pi / 2);
          final head1 = tip - Offset(math.cos(tangent - 0.5) * 6.5, math.sin(tangent - 0.5) * 6.5);
          final head2 = tip - Offset(math.cos(tangent + 0.5) * 6.5, math.sin(tangent + 0.5) * 6.5);
          canvas.drawLine(tip, head1, arcPaint);
          canvas.drawLine(tip, head2, arcPaint);

          // Compact Tighten / Loosen cue badge above the active peg.
          final cueText = tighten ? '↑ $tightenLabel' : '↓ $loosenLabel';
          final cueTp = TextPainter(
            text: TextSpan(
              text: cueText,
              style: labelStyle.copyWith(
                color: onColor(activeColor),
                fontSize: 10,
                fontWeight: FontWeight.w700,
              ),
            ),
            textDirection: TextDirection.ltr,
          )..layout();
          final cueW = cueTp.width + 10;
          final cueH = cueTp.height + 4;
          final cxCue = _safeClamp(peg.dx - cueW / 2, 4.0, math.max(4.0, g.size.width - cueW - 4.0));
          final cyCue = math.max(4.0, peg.dy - arcR - cueH - 4.0);
          final cueRect = RRect.fromRectAndRadius(Rect.fromLTWH(cxCue, cyCue, cueW, cueH), const Radius.circular(999));
          canvas.drawRRect(cueRect, Paint()..color = activeColor);
          cueTp.paint(canvas, Offset(cueRect.left + 5, cueRect.top + 2));
          cueTp.dispose();
        }
      }

      // Draw instrument-specific tuning key head (animated tilt while flat/sharp!).
      final tilt = (isActive && !reducedMotion) ? anim.pegAngle * 0.42 : 0.0;
      canvas.save();
      canvas.translate(peg.dx, peg.dy);
      canvas.rotate(tilt);
      _paintPegHandle(canvas, dark, isActive, isTuned, pegAccent);
      canvas.restore();

      // Floating note label pill beside each peg (e.g. "E2", "H3", "G3") + green ✓ if tuned.
      final labelText = s.label(naming: naming);
      final badgeColor = isActive
          ? activeColor
          : (isTuned ? tunedColor : scheme.surfaceContainerHighest);
      final textColor = (isActive || isTuned) ? onColor(badgeColor) : scheme.onSurface;
      final tp = TextPainter(
        text: TextSpan(
          text: isTuned && !isActive ? '$labelText ✓' : labelText,
          style: labelStyle.copyWith(
            color: textColor,
            fontWeight: isActive || isTuned ? FontWeight.w700 : FontWeight.w600,
            fontSize: 11.5,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();

      final pillW = tp.width + 12;
      final pillH = tp.height + 6;
      final gap = instrument == TunerInstrument.bass ? 18.0 : 15.0;
      final pillX = left ? (peg.dx - gap - pillW) : (peg.dx + gap);
      final pillRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(_safeClamp(pillX, 4.0, math.max(4.0, g.size.width - pillW - 4.0)), peg.dy - pillH / 2, pillW, pillH),
        const Radius.circular(999),
      );
      canvas.drawRRect(pillRect, Paint()..color = badgeColor);
      if (!isActive && !isTuned) {
        canvas.drawRRect(
          pillRect,
          Paint()
            ..color = scheme.outlineVariant
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.0,
        );
      }
      tp.paint(canvas, Offset(pillRect.left + 6, pillRect.top + 3));
      tp.dispose();
    }
  }

  void _paintPegHandle(Canvas canvas, bool dark, bool isActive, bool isTuned, Color accent) {
    switch (instrument) {
      case TunerInstrument.guitar:
      case TunerInstrument.ukulele:
        // Rounded butterbean tuning button with metallic gradient.
        final rect = RRect.fromRectAndRadius(const Rect.fromLTRB(-7, -11, 7, 11), const Radius.circular(6));
        canvas.drawRRect(
          rect,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: isActive
                  ? [Color.lerp(accent, Colors.white, 0.35)!, accent, Color.lerp(accent, Colors.black, 0.25)!]
                  : (dark
                        ? const [Color(0xFFE2E7EE), Color(0xFF9EA8B5), Color(0xFF5D6572)]
                        : const [Color(0xFFFAFBFC), Color(0xFFC0C7D1), Color(0xFF7A8390)]),
            ).createShader(rect.outerRect),
        );
        canvas.drawRRect(
          rect,
          Paint()
            ..color = isActive || isTuned ? accent : Colors.black.withValues(alpha: 0.28)
            ..style = PaintingStyle.stroke
            ..strokeWidth = isActive ? 1.8 : 1.0,
        );

      case TunerInstrument.violin:
        // Classic sculpted ebony violin peg paddle with ivory center pip!
        final paddle = RRect.fromRectAndRadius(const Rect.fromLTRB(-11, -7.5, 11, 7.5), const Radius.circular(7));
        canvas.drawRRect(
          paddle,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: isActive
                  ? [Color.lerp(accent, Colors.white, 0.22)!, Color.lerp(accent, Colors.black, 0.22)!]
                  : const [Color(0xFF473A34), Color(0xFF241D1A), Color(0xFF14100E)],
            ).createShader(paddle.outerRect),
        );
        canvas.drawRRect(
          paddle,
          Paint()
            ..color = isActive || isTuned ? accent : Colors.white.withValues(alpha: 0.16)
            ..style = PaintingStyle.stroke
            ..strokeWidth = isActive ? 1.8 : 1.0,
        );
        // Ivory pip ornament.
        canvas.drawCircle(Offset.zero, 2.2, Paint()..color = const Color(0xFFF3E9D2).withValues(alpha: 0.85));

      case TunerInstrument.bass:
        // Iconic large cloverleaf ("elephant-ear") chrome bass tuning key!
        final clover = Path()
          ..addOval(const Rect.fromLTRB(-9, -13, 9, 13))
          ..addOval(const Rect.fromLTRB(-12, -8, 12, 8));
        canvas.drawPath(
          clover,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: isActive
                  ? [Color.lerp(accent, Colors.white, 0.40)!, accent, Color.lerp(accent, Colors.black, 0.22)!]
                  : const [Color(0xFFF7F9FC), Color(0xFFB5BECB), Color(0xFF66707E)],
            ).createShader(const Rect.fromLTRB(-12, -13, 12, 13)),
        );
        canvas.drawCircle(
          Offset.zero,
          3.2,
          Paint()..color = Colors.black.withValues(alpha: 0.22),
        );
        canvas.drawPath(
          clover,
          Paint()
            ..color = isActive || isTuned ? accent : Colors.black.withValues(alpha: 0.30)
            ..style = PaintingStyle.stroke
            ..strokeWidth = isActive ? 1.8 : 1.0,
        );
    }
  }

  /// Luminous emerald harmonic orb & celebration ripple (inspired by map_lights.dart) when in tune.
  void _paintInTuneHarmony(Canvas canvas, InstrumentStageGeometry g, int activeIdx) {
    if (activeIdx < 0 || activeIdx >= g.nutXs.length) return;
    final midX = (g.nutXs[activeIdx] + g.bottomXs[activeIdx]) * 0.5;
    final midY = (g.nutY + g.bottomY) * 0.5;
    final center = Offset(midX, midY);
    final glow = anim.lockGlow;

    // Outer emerald halo orb.
    final orbR = 14.0 + glow * 10.0;
    canvas.drawCircle(
      center,
      orbR,
      Paint()
        ..shader = RadialGradient(
          colors: [
            Colors.white.withValues(alpha: 0.90 * glow),
            tunedColor.withValues(alpha: 0.65 * glow),
            tunedColor.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.42, 1.0],
        ).createShader(Rect.fromCircle(center: center, radius: orbR)),
    );

    // Expanding celebration ring when newly locked in tune.
    if (anim.ripple > 0.01 && !reducedMotion) {
      final rr = 10.0 + anim.ripple * 44.0;
      final ra = (1.0 - anim.ripple) * 0.65;
      canvas.drawCircle(
        center,
        rr,
        Paint()
          ..color = tunedColor.withValues(alpha: ra.clamp(0.0, 0.7))
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2,
      );
    }
  }

  @override
  bool shouldRepaint(covariant InstrumentTunerPainter old) =>
      old.instrument != instrument ||
      old.preset != preset ||
      old.naming != naming ||
      old.scheme != scheme ||
      old.tunedColor != tunedColor ||
      old.lockedString != lockedString ||
      old.playingString != playingString ||
      old.tunedStrings.length != tunedStrings.length ||
      !old.tunedStrings.containsAll(tunedStrings) ||
      old.labelStyle != labelStyle ||
      old.tightenLabel != tightenLabel ||
      old.loosenLabel != loosenLabel ||
      old.reducedMotion != reducedMotion;
}

/// Precision semicircular cents gauge (`-50¢ .. 0¢ .. +50¢`) with smooth spring-damped needle.
class TunerGaugePainter extends CustomPainter {
  TunerGaugePainter({
    required this.anim,
    required this.scheme,
    required this.tunedColor,
    required this.labelStyle,
    required this.reducedMotion,
  }) : super(repaint: anim);

  final TunerAnimState anim;
  final ColorScheme scheme;
  final Color tunedColor;
  final TextStyle labelStyle;
  final bool reducedMotion;

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width * 0.5;
    final cy = size.height * 0.88;
    final radius = _safeClamp(math.min(size.width * 0.44, size.height * 0.80), 46.0, 220.0);
    const sweepTotal = math.pi * 0.84; // ~151° arc
    const startAngle = -math.pi * 0.5 - sweepTotal / 2;

    double angleForCents(double cents) =>
        -math.pi * 0.5 + (cents.clamp(-50.0, 50.0) / 50.0) * (sweepTotal / 2);

    // Background track arc.
    final arcRect = Rect.fromCircle(center: Offset(cx, cy), radius: radius);
    canvas.drawArc(
      arcRect,
      startAngle,
      sweepTotal,
      false,
      Paint()
        ..color = scheme.outlineVariant.withValues(alpha: 0.45)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 8
        ..strokeCap = StrokeCap.round,
    );

    // Center emerald in-tune sweet spot (±4¢).
    final sweetStart = angleForCents(-inTuneToleranceCents);
    final sweetEnd = angleForCents(inTuneToleranceCents);
    canvas.drawArc(
      arcRect,
      sweetStart,
      sweetEnd - sweetStart,
      false,
      Paint()
        ..color = tunedColor.withValues(alpha: 0.55 + anim.lockGlow * 0.45)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 10
        ..strokeCap = StrokeCap.round,
    );

    // Tick marks every 5 cents (major ticks at -50, -25, 0, +25, +50).
    for (var c = -50; c <= 50; c += 5) {
      final a = angleForCents(c.toDouble());
      final major = c % 25 == 0;
      final zero = c == 0;
      final rIn = radius - (zero ? 12 : (major ? 11 : 7));
      final rOut = radius + (zero ? 6 : 2);
      canvas.drawLine(
        Offset(cx + math.cos(a) * rIn, cy + math.sin(a) * rIn),
        Offset(cx + math.cos(a) * rOut, cy + math.sin(a) * rOut),
        Paint()
          ..color = zero
              ? tunedColor
              : scheme.onSurfaceVariant.withValues(alpha: major ? 0.85 : 0.45)
          ..strokeWidth = zero ? 2.6 : (major ? 1.8 : 1.0)
          ..strokeCap = StrokeCap.round,
      );
      if (major && radius >= 68) {
        final txt = c == 0 ? '0' : (c > 0 ? '+$c' : '$c');
        final tp = TextPainter(
          text: TextSpan(
            text: txt,
            style: labelStyle.copyWith(
              fontSize: 10,
              fontWeight: zero ? FontWeight.w700 : FontWeight.w500,
              color: zero ? tunedColor : scheme.onSurfaceVariant,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        final rLbl = radius - (zero ? 25 : 24);
        tp.paint(
          canvas,
          Offset(cx + math.cos(a) * rLbl - tp.width / 2, cy + math.sin(a) * rLbl - tp.height / 2),
        );
        tp.dispose();
      }
    }

    // Active needle.
    final cents = anim.needleCents.clamp(-50.0, 50.0);
    final needleA = angleForCents(cents);
    final needleColor = !anim.voiced
        ? scheme.onSurfaceVariant.withValues(alpha: 0.40)
        : switch (anim.direction) {
            TunerDirection.inTune => tunedColor,
            TunerDirection.flat => const Color(0xFF3B82F6),
            TunerDirection.sharp => const Color(0xFFEF6C2E),
            null => scheme.primary,
          };

    final tip = Offset(cx + math.cos(needleA) * (radius - 2), cy + math.sin(needleA) * (radius - 2));
    final hub = Offset(cx, cy);

    // Subtle colored arc trail from 0¢ to current needle position when voiced.
    if (anim.voiced) {
      final zeroA = angleForCents(0);
      canvas.drawArc(
        arcRect,
        math.min(zeroA, needleA),
        (needleA - zeroA).abs(),
        false,
        Paint()
          ..color = needleColor.withValues(alpha: 0.35)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 8
          ..strokeCap = StrokeCap.round,
      );
    }

    // Needle body + luminous tip orb (map_lights.dart style!).
    canvas.drawLine(
      hub,
      tip,
      Paint()
        ..color = needleColor
        ..strokeWidth = anim.voiced ? 3.2 : 2.0
        ..strokeCap = StrokeCap.round,
    );
    if (anim.voiced) {
      canvas.drawCircle(
        tip,
        10.0,
        Paint()
          ..shader = RadialGradient(
            colors: [
              Colors.white.withValues(alpha: 0.9),
              needleColor.withValues(alpha: 0.55),
              needleColor.withValues(alpha: 0.0),
            ],
          ).createShader(Rect.fromCircle(center: tip, radius: 10.0)),
      );
    }

    // Center hub jewel.
    canvas.drawCircle(hub, 7.5, Paint()..color = scheme.surfaceContainerHighest);
    canvas.drawCircle(
      hub,
      5.0,
      Paint()..color = needleColor,
    );
  }

  @override
  bool shouldRepaint(covariant TunerGaugePainter old) =>
      old.scheme != scheme || old.tunedColor != tunedColor || old.reducedMotion != reducedMotion;
}
