// Compact 2-octave Piano / Keys chord diagram (vector white + black keys, chord tones lit,
// root marked with a crisp dot, and spelled note names underneath).
import 'dart:math';

import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'theme.dart';

/// Computes ordered MIDI-offset keys (`0..23`, where `0 = C`, `12 = C+1`) for [chord],
/// placing the bass/root first in the lower octave and stacking chord tones cleanly above it.
List<int> pianoKeysForChord(Chord chord) {
  final rootPc = chord.root.pitchClass;
  final pcs = chord.pitchClasses;
  final keys = <int>[];
  final bassPc = chord.bass?.pitchClass;
  if (bassPc != null && bassPc != rootPc) {
    keys.add(bassPc);
  }
  final rootKey = (bassPc != null && bassPc > rootPc) ? rootPc + 12 : rootPc;
  keys.add(rootKey);
  final rest = [
    for (final pc in pcs)
      if (pc != rootPc && pc != bassPc) pc,
  ];
  for (final pc in rest) {
    var k = pc;
    while (k <= rootKey) {
      k += 12;
    }
    if (k < 24 && !keys.contains(k)) keys.add(k);
  }
  keys.sort();
  return keys;
}

/// Spelled chord tones (root first, e.g. `E · G · B`) in the chosen [naming].
String pianoNotesReadout(Chord chord, NoteNaming naming) {
  final preferFlat = chord.root.preferFlat;
  final rootPc = chord.root.pitchClass;
  final ordered = <int>[rootPc];
  final rest = [
    for (final pc in chord.pitchClasses)
      if (pc != rootPc) (pc - rootPc + 12) % 12,
  ]..sort();
  for (final interval in rest) {
    ordered.add((rootPc + interval) % 12);
  }
  return [for (final pc in ordered) Note(pc, preferFlat: preferFlat).spell(naming: naming)].join(' · ');
}

/// Vector 2-octave Piano keyboard chord diagram matching [ChordDiagram]'s visual footprint.
class PianoChordDiagram extends StatelessWidget {
  const PianoChordDiagram({
    super.key,
    required this.chord,
    required this.label,
    required this.noteNames,
    this.width = 112,
    this.highlight = false,
    this.showNotes = true,
  });

  final Chord chord;
  final String label;
  final NoteNaming noteNames;
  final double width;
  final bool highlight;
  final bool showNotes;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final keys = pianoKeysForChord(chord);
    final rootPc = chord.root.pitchClass;
    final kbWidth = max(68.0, width);
    final kbHeight = (kbWidth * 0.44).clamp(32.0, 74.0);
    return SizedBox(
      width: kbWidth,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (label.isNotEmpty) ...[
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: (width >= 100 ? text.titleSmall : text.labelMedium)?.copyWith(
                fontWeight: FontWeight.w700,
                color: highlight ? accentText(context) : scheme.onSurface,
              ),
            ),
            const SizedBox(height: 4),
          ],
          SizedBox(
            width: kbWidth,
            height: kbHeight,
            child: CustomPaint(
              painter: PianoChordPainter(
                keys: keys,
                rootPitchClass: rootPc,
                scheme: scheme,
                highlight: highlight,
              ),
            ),
          ),
          if (showNotes) ...[
            const SizedBox(height: 3),
            Text(
              pianoNotesReadout(chord, noteNames),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
  }
}

/// Paints a crisp 2-octave (14 white keys, 10 black keys) piano keyboard highlighting [keys].
class PianoChordPainter extends CustomPainter {
  const PianoChordPainter({
    required this.keys,
    required this.rootPitchClass,
    required this.scheme,
    this.highlight = false,
  });

  final List<int> keys;
  final int rootPitchClass;
  final ColorScheme scheme;
  final bool highlight;

  static const _whitePcs = [0, 2, 4, 5, 7, 9, 11];
  // Black key pitch classes and their left offset in white-key widths within one octave.
  static const _blackSpecs = <(int pc, double slot)>[
    (1, 0.65),
    (3, 1.65),
    (6, 3.65),
    (8, 4.65),
    (10, 5.65),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final active = keys.toSet();
    final isDark = scheme.brightness == Brightness.dark;
    final whiteFill = isDark ? const Color(0xFFEAE5DC) : const Color(0xFFFCFBF8);
    final blackFill = isDark ? const Color(0xFF1F1D1B) : const Color(0xFF232120);
    final border = Paint()
      ..color = scheme.outline.withValues(alpha: .65)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.9;
    final wKey = size.width / 14.0;
    final outer = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(4));

    canvas.save();
    canvas.clipRRect(outer);

    // 14 white keys across 2 octaves.
    for (var oct = 0; oct < 2; oct++) {
      for (var i = 0; i < 7; i++) {
        final keyNum = oct * 12 + _whitePcs[i];
        final x = (oct * 7 + i) * wKey;
        final rect = Rect.fromLTWH(x, 0, wKey, size.height);
        final on = active.contains(keyNum);
        final isRoot = on && (_whitePcs[i] == rootPitchClass);
        canvas.drawRect(rect, Paint()..color = on ? scheme.primary.withValues(alpha: isRoot ? .95 : .72) : whiteFill);
        canvas.drawRect(rect, border);
        if (on) {
          final dotR = min(wKey * 0.24, 3.2);
          final cy = size.height - dotR * 2.2;
          if (isRoot) {
            canvas.drawCircle(Offset(x + wKey / 2, cy), dotR * 1.15, Paint()..color = scheme.onPrimary);
          } else {
            canvas.drawCircle(
              Offset(x + wKey / 2, cy),
              dotR * 0.85,
              Paint()..color = scheme.onPrimary.withValues(alpha: .78),
            );
          }
        }
      }
    }

    // 10 black keys on top.
    final bW = wKey * 0.68;
    final bH = size.height * 0.60;
    for (var oct = 0; oct < 2; oct++) {
      for (final (pc, slot) in _blackSpecs) {
        final keyNum = oct * 12 + pc;
        final x = (oct * 7 + slot) * wKey;
        final rect = RRect.fromRectAndCorners(
          Rect.fromLTWH(x, 0, bW, bH),
          bottomLeft: const Radius.circular(2),
          bottomRight: const Radius.circular(2),
        );
        final on = active.contains(keyNum);
        final isRoot = on && (pc == rootPitchClass);
        canvas.drawRRect(rect, Paint()..color = on ? scheme.primary : blackFill);
        canvas.drawRRect(
          rect,
          Paint()
            ..color = on ? scheme.onPrimary.withValues(alpha: .6) : Colors.black54
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.8,
        );
        if (on) {
          final dotR = min(bW * 0.28, 2.5);
          canvas.drawCircle(
            Offset(x + bW / 2, bH - dotR * 2.1),
            isRoot ? dotR * 1.15 : dotR * 0.8,
            Paint()..color = scheme.onPrimary,
          );
        }
      }
    }

    canvas.restore();
    canvas.drawRRect(
      outer,
      Paint()
        ..color = highlight ? scheme.primary : scheme.outlineVariant
        ..style = PaintingStyle.stroke
        ..strokeWidth = highlight ? 1.3 : 1.0,
    );
  }

  @override
  bool shouldRepaint(PianoChordPainter old) =>
      old.rootPitchClass != rootPitchClass || old.scheme != scheme || old.highlight != highlight || old.keys.join(',') != keys.join(',');
}
