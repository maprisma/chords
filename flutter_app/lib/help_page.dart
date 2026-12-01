// Help page: animated, theme-aware feature previews and a keyboard shortcuts overview.
// Respects desktop reduced motion (freezes at an expressive frame) and lets the user pause or
// resume the animations at any time.
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import 'app_look.dart';
import 'core_bridge.dart';
import 'theme.dart';

class HelpPage extends StatefulWidget {
  const HelpPage({super.key, required this.onBack, required this.onGoLibrary, this.showShortcuts = 0});
  final VoidCallback onBack;
  final VoidCallback onGoLibrary;

  /// Ctrl+?: a new number scrolls to the keyboard shortcuts (0: the top).
  final int showShortcuts;

  @override
  State<HelpPage> createState() => _HelpPageState();
}

class _HelpPageState extends State<HelpPage> with SingleTickerProviderStateMixin {
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 8),
  );
  bool _pausedByUser = false;
  bool _reduced = false;
  final _shortcutsKey = GlobalKey(debugLabel: 'help-shortcuts');

  @override
  void initState() {
    super.initState();
    if (widget.showShortcuts > 0) _scrollToShortcuts();
  }

  @override
  void didUpdateWidget(HelpPage old) {
    super.didUpdateWidget(old);
    if (widget.showShortcuts != old.showShortcuts && widget.showShortcuts > 0) _scrollToShortcuts();
  }

  void _scrollToShortcuts() => WidgetsBinding.instance.addPostFrameCallback((_) {
    final c = _shortcutsKey.currentContext;
    if (mounted && c != null) unawaited(Scrollable.ensureVisible(c, duration: const Duration(milliseconds: 200)));
  });

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final r = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (r != _reduced || (!_anim.isAnimating && !_pausedByUser && !r)) {
      _reduced = r;
      _syncAnim();
    }
  }

  void _syncAnim() {
    if (_reduced || _pausedByUser) {
      _anim.stop();
      if (_anim.value == 0) _anim.value = 0.35;
    } else {
      if (!_anim.isAnimating) _anim.repeat();
    }
  }

  void _toggleMotion() {
    setState(() {
      _pausedByUser = !_pausedByUser;
      _syncAnim();
    });
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final fontFamily = text.bodyMedium?.fontFamily;
    final playing = !_reduced && !_pausedByUser;
    final cards = <_FeatureCardData>[
      _FeatureCardData(
        keyId: 'help-import',
        icon: Icons.library_music_outlined,
        title: tr('Add any song'),
        body: tr('Drop an audio file, paste a YouTube link, record what your desktop plays with Listen, or ask the AI for chords.'),
        painter: (t) => _ImportDemoPainter(t: t, scheme: scheme, fontFamily: fontFamily),
      ),
      _FeatureCardData(
        keyId: 'help-timeline',
        icon: Icons.view_timeline_outlined,
        title: tr('Chords, multi-instrument solos and notation'),
        body: tr('Synced guitar and piano chord diagrams, per-instrument solo timelines (guitar, violin, sax, trumpet, flute, keys) and notation scroll under the play line, with optional bass and drums cards. Stack or split side by side.'),
        painter: (t) => _TimelineDemoPainter(t: t, scheme: scheme, fontFamily: fontFamily),
      ),
      _FeatureCardData(
        keyId: 'help-loop',
        icon: Icons.repeat,
        title: tr('Slow down and loop tricky bars'),
        body: tr('Practise slower or faster (50–100 %, or 40–120 % in wide range) without changing the pitch, hear an optional count-in bar, drag the lanes to scrub, and set an A–B loop over hard transitions.'),
        painter: (t) => _LoopDemoPainter(t: t, scheme: scheme, fontFamily: fontFamily),
      ),
      _FeatureCardData(
        keyId: 'help-capo',
        icon: Icons.auto_fix_high,
        title: tr('Easy capo and transpose'),
        body: tr('Turn on Easy to pick a capo that replaces hard barre chords with simple open shapes — the song still sounds in its original key.'),
        painter: (t) => _CapoDemoPainter(t: t, scheme: scheme, fontFamily: fontFamily),
      ),
      _FeatureCardData(
        keyId: 'help-tuner',
        icon: Icons.tune_outlined,
        title: tr('Tune your instrument'),
        body: tr('Tune Guitar, Violin, Bass and Ukulele — or any pitch in Chromatic mode — with live microphone detection, adjustable A4 concert pitch (430–450 Hz), and plucked reference tones.'),
        painter: (t) => _TunerDemoPainter(t: t, scheme: scheme, fontFamily: fontFamily),
      ),
      _FeatureCardData(
        keyId: 'help-rhythm',
        icon: Icons.graphic_eq_outlined,
        title: tr('Practise rhythms, grooves and strumming'),
        body: tr('Train timing with built-in grooves (3/4, 4/4, 5/4, 6/8, 7/8), extract rhythms from songs, generate patterns with Ask AI, import web packs, or build your own in the 5-lane sequencer with Tap Tempo and Speed Trainer.'),
        painter: (t) => _RhythmDemoPainter(t: t, scheme: scheme, fontFamily: fontFamily),
      ),
      _FeatureCardData(
        keyId: 'help-export',
        icon: Icons.picture_as_pdf_outlined,
        title: tr('Edit, check with AI and export'),
        body: tr('Tweak the ChordPro sheet beside a live preview, let your AI helper suggest chord fixes, voicings and practice tips for any instrument, and export clean PDFs with solo tabs.'),
        painter: (t) => _SheetAiDemoPainter(t: t, scheme: scheme, fontFamily: fontFamily),
      ),
    ];

    final shortcuts = helpShortcuts();

    return Column(
      key: const ValueKey('help-page'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        WindowHeader(
          title: tr('Help'),
          subtitle: tr('Interactive tour of Maprisma Chords’ features and shortcuts.'),
          tr: tr,
          backKey: const ValueKey('help-back'),
          onBack: widget.onBack,
          actions: [
            if (!_reduced)
              OutlinedButton.icon(
                key: const ValueKey('help-toggle-anim'),
                onPressed: _toggleMotion,
                icon: Icon(playing ? Icons.pause : Icons.play_arrow, size: 18),
                label: Text(playing ? tr('Pause previews') : tr('Play previews')),
              ),
            FilledButton.tonalIcon(
              key: const ValueKey('help-start'),
              onPressed: widget.onGoLibrary,
              icon: const Icon(Icons.library_music_outlined, size: 18),
              label: Text(tr('Open Library')),
            ),
          ],
        ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, box) {
              final twoCol = box.maxWidth >= 780;
              return SingleChildScrollView(
                key: const ValueKey('help-scroll'),
                padding: const EdgeInsets.all(AppSpace.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (twoCol)
                      Wrap(
                        spacing: AppSpace.md,
                        runSpacing: AppSpace.md,
                        children: [
                          for (final c in cards)
                            SizedBox(
                              width: (box.maxWidth - AppSpace.lg * 2 - AppSpace.md) / 2,
                              child: _FeatureCard(data: c, anim: _anim),
                            ),
                        ],
                      )
                    else
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final c in cards) ...[
                            _FeatureCard(data: c, anim: _anim),
                            const SizedBox(height: AppSpace.md),
                          ],
                        ],
                      ),
                    const SizedBox(height: AppSpace.lg),
                    // where Ctrl+? scrolls to
                    SizedBox(key: _shortcutsKey, height: 0),
                    SectionCard(
                      key: const ValueKey('help-shortcuts'),
                      title: tr('Keyboard shortcuts'),
                      child: Wrap(
                        spacing: AppSpace.xl,
                        runSpacing: AppSpace.sm,
                        children: [
                          for (final (k, desc) in shortcuts)
                            SizedBox(
                              width: twoCol ? (box.maxWidth - AppSpace.lg * 2 - AppSpace.md * 2 - AppSpace.xl) / 2 : double.infinity,
                              child: Row(
                                children: [
                                  Container(
                                    constraints: const BoxConstraints(minWidth: 74),
                                    padding: const EdgeInsets.symmetric(horizontal: AppSpace.sm, vertical: 3),
                                    decoration: BoxDecoration(
                                      color: scheme.surfaceContainerHigh,
                                      borderRadius: BorderRadius.circular(cornerSizes(context).small),
                                      border: Border.all(color: scheme.outlineVariant),
                                    ),
                                    alignment: Alignment.center,
                                    child: Text(
                                      k,
                                      style: text.labelMedium?.copyWith(fontFamily: monoFont(context), fontWeight: FontWeight.w700, color: accentText(context)),
                                    ),
                                  ),
                                  const SizedBox(width: AppSpace.md),
                                  Expanded(child: Text(desc, style: text.bodySmall)),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Every key of the window, for Help › Keyboard shortcuts (Ctrl+? shows it).
List<(String, String)> helpShortcuts() => [
  (tr('Space'), tr('Play or pause Practice')),
  ('← / →', tr('Jump to the previous or next chord')),
  ('P / N', tr('Jump to the previous or next phrase')),
  ('[ / ]', tr('5 % slower or faster (also − / +)')),
  ('L', tr('Set loop start A, then end B, then clear it')),
  (tr('Shift+L'), tr('Clear the loop')),
  ('${tr('Home')} / R', tr('Restart (from A when a loop is set)')),
  ('T', tr('Tap tempo (on the Rhythm page)')),
  ('1 … 6', tr('Play string reference tone (on the Tuner page)')),
  (tr('Space'), tr('Start or stop Tuner microphone (on the Tuner page)')),
  ('R', tr('Replay current string tone (on the Tuner page)')),
  (tr('Shift+drag'), tr('Loop the chords dragged over (on a Timeline lane)')),
  (tr('Ctrl+O'), tr('Open an audio file or chord sheet')),
  (tr('Ctrl+V'), tr('Paste a YouTube link, audio path or chord sheet')),
  (trf('Ctrl+{0}', ['1 … 8']), tr('Library, Sheet, Practice, Tuner, Rhythm, Ask AI, Help, Settings')),
  (tr('Ctrl+L'), tr('Open Library')),
  (tr('Ctrl+,'), tr('Open Settings')),
  ('F1', tr('Open Help')),
  (tr('Ctrl+?'), tr('Show the keyboard shortcuts')),
  (tr('Ctrl+W'), tr('Hide the window')),
  ('F12', tr('Save a screenshot')),
  (tr('Esc'), tr('Close dialog, go back or hide window')),
];

class _FeatureCardData {
  const _FeatureCardData({required this.keyId, required this.icon, required this.title, required this.body, required this.painter});
  final String keyId;
  final IconData icon;
  final String title;
  final String body;
  final CustomPainter Function(double t) painter;
}

class _FeatureCard extends StatelessWidget {
  const _FeatureCard({required this.data, required this.anim});
  final _FeatureCardData data;
  final Animation<double> anim;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final r = corners(context);
    return Material(
      key: ValueKey(data.keyId),
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(r),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 146,
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLowest,
              border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
            ),
            child: AnimatedBuilder(
              animation: anim,
              builder: (context, _) => CustomPaint(
                size: Size.infinite,
                painter: data.painter(anim.value),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(AppSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(data.icon, size: 18, color: scheme.primary),
                    const SizedBox(width: AppSpace.sm),
                    Expanded(
                      child: Text(data.title, style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpace.xs),
                Text(data.body, style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

void _paintText(Canvas canvas, String text, Offset center, Color color, {double size = 11, FontWeight weight = FontWeight.w700, String? fontFamily}) {
  final tp = TextPainter(
    text: TextSpan(text: text, style: TextStyle(color: color, fontSize: size, fontWeight: weight, fontFamily: fontFamily)),
    textDirection: TextDirection.ltr,
  )..layout();
  tp.paint(canvas, Offset(center.dx - tp.width / 2, center.dy - tp.height / 2));
}

/// 1. Animated Import flow: waveform + YouTube/audio pulses turning into chord blocks and solo chips.
class _ImportDemoPainter extends CustomPainter {
  _ImportDemoPainter({required this.t, required this.scheme, this.fontFamily});
  final double t;
  final ColorScheme scheme;
  final String? fontFamily;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height * .5;
    // Left: live animated waveform bars
    final waveW = size.width * .32;
    const bars = 14;
    for (var i = 0; i < bars; i++) {
      final frac = i / (bars - 1);
      final x = 18 + frac * (waveW - 22);
      final amp = (.25 + .65 * (0.5 + 0.5 * sin(t * 2 * pi * 2 + i * 0.75))) * (1 - (frac - 0.5).abs() * 0.7);
      final h = size.height * .58 * amp;
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(x, cy), width: 4.5, height: h), const Radius.circular(3)),
        Paint()..color = scheme.primary.withValues(alpha: .35 + .5 * amp),
      );
    }

    // Middle: flowing pulse arrow
    final midX = size.width * .42;
    final arrowEnd = size.width * .52;
    canvas.drawLine(
      Offset(midX, cy),
      Offset(arrowEnd, cy),
      Paint()
        ..color = scheme.outlineVariant
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round,
    );
    final pulseX = midX + (arrowEnd - midX) * ((t * 3) % 1.0);
    canvas.drawCircle(Offset(pulseX, cy), 4.5, Paint()..color = scheme.primary);

    // Right: detected chord blocks + solo note chips lighting in sequence
    final rightLeft = size.width * .56;
    final rightW = size.width - rightLeft - 16;
    const chords = ['Em', 'C', 'G', 'D'];
    final active = (t * 4).floor() % chords.length;
    final bw = (rightW - 18) / 4;
    for (var i = 0; i < chords.length; i++) {
      final x = rightLeft + i * (bw + 6);
      final on = i == active;
      final r = RRect.fromRectAndRadius(Rect.fromLTWH(x, size.height * .20, bw, 34), const Radius.circular(7));
      canvas.drawRRect(r, Paint()..color = on ? scheme.primary : scheme.surfaceContainerHighest);
      if (!on) {
        canvas.drawRRect(r, Paint()..color = scheme.outlineVariant..style = PaintingStyle.stroke);
      }
      _paintText(canvas, chords[i], r.center, on ? scheme.onPrimary : scheme.onSurface, size: 12, fontFamily: fontFamily);
    }

    // Mini solo notes row below
    final lineY = size.height * .72;
    canvas.drawLine(Offset(rightLeft, lineY), Offset(rightLeft + rightW, lineY), Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .35));
    canvas.drawLine(Offset(rightLeft, lineY + 12), Offset(rightLeft + rightW, lineY + 12), Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .35));
    const frets = [(0.12, 0, '0'), (0.32, 0, '3'), (0.55, 1, '5'), (0.76, 0, '7'), (0.91, 1, '3')];
    for (var i = 0; i < frets.length; i++) {
      final (fx, row, label) = frets[i];
      final cx = rightLeft + fx * rightW;
      final ny = lineY + row * 12;
      final lit = ((t * 5).floor() % frets.length) == i;
      final chip = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(cx, ny), width: 20, height: 15), const Radius.circular(6));
      canvas.drawRRect(chip, Paint()..color = lit ? scheme.primary : scheme.surfaceContainerHigh);
      _paintText(canvas, label, Offset(cx, ny), lit ? scheme.onPrimary : scheme.onSurface, size: 10, fontFamily: fontFamily);
    }
  }

  @override
  bool shouldRepaint(_ImportDemoPainter old) => old.t != t || old.scheme != scheme || old.fontFamily != fontFamily;
}

/// 2. Live mini 3-lane timeline (Chords + Solo Tab + Real Notation) scrolling under a play line.
class _TimelineDemoPainter extends CustomPainter {
  _TimelineDemoPainter({required this.t, required this.scheme, this.fontFamily});
  final double t;
  final ColorScheme scheme;
  final String? fontFamily;

  @override
  void paint(Canvas canvas, Size size) {
    final playX = size.width * .32;
    const cycle = 4.0;
    final scroll = t * cycle; // 0..4 virtual beats
    final pps = size.width / 3.2;

    canvas.save();
    canvas.clipRect(Offset.zero & size);

    // Band 1: Chords (top)
    final cTop = 10.0, cH = 30.0;
    const chords = ['Em', 'C', 'G', 'D'];
    for (var rep = -1; rep <= 2; rep++) {
      for (var i = 0; i < chords.length; i++) {
        final s = rep * cycle + i.toDouble();
        final x1 = playX + (s - scroll) * pps + 2;
        final x2 = playX + (s + 1 - scroll) * pps - 2;
        if (x2 < 0 || x1 > size.width) continue;
        final on = x1 <= playX && x2 > playX;
        final rr = RRect.fromRectAndRadius(Rect.fromLTRB(x1, cTop, x2, cTop + cH), const Radius.circular(6));
        canvas.drawRRect(rr, Paint()..color = on ? scheme.primary : scheme.surfaceContainerHigh);
        if (!on) canvas.drawRRect(rr, Paint()..color = scheme.outlineVariant..style = PaintingStyle.stroke);
        _paintText(canvas, chords[i], Offset((x1 + x2) / 2, cTop + cH / 2), on ? scheme.onPrimary : scheme.onSurface, size: 11, fontFamily: fontFamily);
      }
    }

    // Band 2: Solo tab (middle, 4 mini string lines + fret chips)
    final sTop = 52.0, sGap = 9.0;
    for (var l = 0; l < 4; l++) {
      canvas.drawLine(Offset(10, sTop + l * sGap), Offset(size.width - 10, sTop + l * sGap), Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .35));
    }

    // Band 3: Real notation (bottom, 5 staff lines + oval noteheads & stems)
    final nTop = 98.0, nGap = 7.0;
    for (var l = 0; l < 5; l++) {
      canvas.drawLine(Offset(10, nTop + l * nGap), Offset(size.width - 10, nTop + l * nGap), Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .38));
    }

    // Synced notes across both Solo tab and Notation!
    const notes = [
      (0.25, 0, '0', 3.0),
      (0.75, 1, '3', 2.0),
      (1.25, 0, '2', 2.5),
      (1.80, 2, '0', 1.5),
      (2.35, 1, '5', 1.0),
      (2.90, 0, '3', 2.0),
      (3.45, 2, '2', 3.5),
    ];
    for (var rep = -1; rep <= 2; rep++) {
      for (final (beat, str, fret, staffPos) in notes) {
        final x = playX + (rep * cycle + beat - scroll) * pps;
        if (x < -16 || x > size.width + 16) continue;
        final on = (x - playX).abs() < 16;

        // Tab chip
        final ty = sTop + str * sGap;
        final chip = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(x, ty), width: 17, height: 13), const Radius.circular(5));
        canvas.drawRRect(chip, Paint()..color = on ? scheme.primary : scheme.surfaceContainerHighest);
        canvas.drawRRect(chip, Paint()..color = on ? scheme.primary : scheme.outlineVariant..style = PaintingStyle.stroke);
        _paintText(canvas, fret, Offset(x, ty), on ? scheme.onPrimary : scheme.onSurface, size: 9, fontFamily: fontFamily);

        // Musical notehead + stem
        final ny = nTop + staffPos * nGap;
        final col = on ? scheme.primary : scheme.onSurface;
        if (on) canvas.drawCircle(Offset(x, ny), 8, Paint()..color = scheme.primary.withValues(alpha: .22));
        canvas.save();
        canvas.translate(x, ny);
        canvas.rotate(-0.3);
        canvas.drawOval(Rect.fromCenter(center: Offset.zero, width: 8.5, height: 6.2), Paint()..color = col);
        canvas.restore();
        final stemUp = staffPos >= 2;
        final sx = stemUp ? x + 3.6 : x - 3.6;
        canvas.drawLine(Offset(sx, ny), Offset(sx, stemUp ? ny - 18 : ny + 18), Paint()..color = col..strokeWidth = 1.3);
      }
    }

    // Play line across all 3 lanes
    canvas.drawLine(Offset(playX, 4), Offset(playX, size.height - 4), Paint()..color = scheme.onSurface..strokeWidth = 2);
    canvas.drawPath(
      Path()..moveTo(playX - 5, 4)..lineTo(playX + 5, 4)..lineTo(playX, 10)..close(),
      Paint()..color = scheme.onSurface,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_TimelineDemoPainter old) => old.t != t || old.scheme != scheme || old.fontFamily != fontFamily;
}

/// 3. Slow down & A–B Loop preview: playhead bouncing cleanly in an A–B region + speed pills.
class _LoopDemoPainter extends CustomPainter {
  _LoopDemoPainter({required this.t, required this.scheme, this.fontFamily});
  final double t;
  final ColorScheme scheme;
  final String? fontFamily;

  @override
  void paint(Canvas canvas, Size size) {
    final left = 22.0, right = size.width - 22.0;
    final trackY = size.height * .42;
    final aX = left + (right - left) * .24;
    final bX = left + (right - left) * .76;

    // Track
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTRB(left, trackY - 14, right, trackY + 14), const Radius.circular(8)),
      Paint()..color = scheme.surfaceContainerHigh,
    );
    // Shaded A–B loop band
    canvas.drawRect(Rect.fromLTRB(aX, trackY - 22, bX, trackY + 22), Paint()..color = scheme.tertiary.withValues(alpha: .16));
    final edge = Paint()..color = scheme.tertiary..strokeWidth = 2;
    canvas.drawLine(Offset(aX, trackY - 22), Offset(aX, trackY + 22), edge);
    canvas.drawLine(Offset(bX, trackY - 22), Offset(bX, trackY + 22), edge);
    _paintText(canvas, 'A', Offset(aX, trackY - 31), scheme.tertiary, size: 11, fontFamily: fontFamily);
    _paintText(canvas, 'B', Offset(bX, trackY - 31), scheme.tertiary, size: 11, fontFamily: fontFamily);

    // Playhead cycling A → B cleanly
    final cycle = (t * 2.5) % 1.0;
    final headX = aX + (bX - aX) * cycle;
    canvas.drawLine(Offset(headX, trackY - 20), Offset(headX, trackY + 20), Paint()..color = scheme.primary..strokeWidth = 2.5..strokeCap = StrokeCap.round);
    canvas.drawCircle(Offset(headX, trackY), 5.5, Paint()..color = scheme.primary);

    // Speed pills below: 50 % / 75 % / 100 % cycling highlight
    const speeds = ['50 %', '75 %', '100 %'];
    final active = (t * 3).floor() % 3;
    final pw = 56.0, gap = 10.0;
    final startX = size.width / 2 - (pw * 3 + gap * 2) / 2;
    final py = size.height * .76;
    for (var i = 0; i < 3; i++) {
      final r = RRect.fromRectAndRadius(Rect.fromLTWH(startX + i * (pw + gap), py - 13, pw, 26), const Radius.circular(7));
      final on = i == active;
      canvas.drawRRect(r, Paint()..color = on ? scheme.primary : scheme.surfaceContainerHighest);
      if (!on) canvas.drawRRect(r, Paint()..color = scheme.outlineVariant..style = PaintingStyle.stroke);
      _paintText(canvas, speeds[i], r.center, on ? scheme.onPrimary : scheme.onSurface, size: 11, fontFamily: fontFamily);
    }
  }

  @override
  bool shouldRepaint(_LoopDemoPainter old) => old.t != t || old.scheme != scheme || old.fontFamily != fontFamily;
}

/// 4. Easy Capo & Transpose: animated capo bar sliding onto fret 2 as barre chord becomes open Em.
class _CapoDemoPainter extends CustomPainter {
  _CapoDemoPainter({required this.t, required this.scheme, this.fontFamily});
  final double t;
  final ColorScheme scheme;
  final String? fontFamily;

  @override
  void paint(Canvas canvas, Size size) {
    // Smooth 0 → 1 → 0 wave for capo on/off
    final phase = (.5 - .5 * cos(t * 2 * pi)).clamp(0.0, 1.0);
    final easyOn = phase > 0.45;

    // Mini fretboard on the left
    final fbLeft = 26.0, fbTop = 22.0, fbW = size.width * .42, fbH = size.height - 44.0;
    for (var s = 0; s < 6; s++) {
      final y = fbTop + s * (fbH / 5);
      canvas.drawLine(Offset(fbLeft, y), Offset(fbLeft + fbW, y), Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .45)..strokeWidth = 1.1);
    }
    for (var f = 0; f <= 4; f++) {
      final x = fbLeft + f * (fbW / 4);
      canvas.drawLine(Offset(x, fbTop), Offset(x, fbTop + fbH), Paint()..color = scheme.outlineVariant..strokeWidth = f == 0 ? 3.5 : 1.2);
    }

    // Sliding capo bar moving smoothly to fret 2
    final capoX = fbLeft + (fbW / 4) * (1.5 * phase);
    if (phase > 0.05) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(capoX, fbTop + fbH / 2), width: 9, height: fbH + 14), const Radius.circular(4)),
        Paint()..color = scheme.primary.withValues(alpha: .85 * phase),
      );
    }

    // Finger dots
    final dotX = fbLeft + (fbW / 4) * (2.5 + 1.0 * (1 - phase));
    for (final s in [1, 2]) {
      final y = fbTop + s * (fbH / 5);
      canvas.drawCircle(Offset(dotX, y), 6, Paint()..color = scheme.primary);
    }

    // Right side: chord transformation badge
    final rx = size.width * .74;
    final fromBox = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(rx, size.height * .32), width: 78, height: 30), const Radius.circular(8));
    final toBox = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(rx, size.height * .70), width: 78, height: 30), const Radius.circular(8));
    canvas.drawRRect(fromBox, Paint()..color = easyOn ? scheme.surfaceContainerHigh : scheme.primary);
    _paintText(canvas, 'F#m', fromBox.center, easyOn ? scheme.onSurfaceVariant : scheme.onPrimary, size: 13, fontFamily: fontFamily);

    _paintText(canvas, '↓', Offset(rx, size.height * .51), scheme.primary, size: 14, fontFamily: fontFamily);

    canvas.drawRRect(toBox, Paint()..color = easyOn ? scheme.primary : scheme.surfaceContainerHigh);
    _paintText(canvas, 'Em', toBox.center, easyOn ? scheme.onPrimary : scheme.onSurfaceVariant, size: 13, fontFamily: fontFamily);
  }

  @override
  bool shouldRepaint(_CapoDemoPainter old) => old.t != t || old.scheme != scheme || old.fontFamily != fontFamily;
}

/// 5. Sheet, Ask AI & Export preview: chord sheet lines with AI check highlight + PDF card.
class _SheetAiDemoPainter extends CustomPainter {
  _SheetAiDemoPainter({required this.t, required this.scheme, this.fontFamily});
  final double t;
  final ColorScheme scheme;
  final String? fontFamily;

  @override
  void paint(Canvas canvas, Size size) {
    final doc = RRect.fromRectAndRadius(Rect.fromLTWH(24, 16, size.width * .52, size.height - 32), const Radius.circular(8));
    canvas.drawRRect(doc, Paint()..color = scheme.surfaceContainerHigh);
    canvas.drawRRect(doc, Paint()..color = scheme.outlineVariant..style = PaintingStyle.stroke);

    // Animated scan line + chord pills inside sheet
    final fixed = (t * 2) % 1.0 > 0.45;
    final pills = [('G', 0.0), (fixed ? 'Em' : 'C?', 1.0), ('C', 2.0), ('D', 3.0)];
    for (var i = 0; i < pills.length; i++) {
      final px = doc.left + 16 + i * ((doc.width - 32) / 4);
      final isTarget = i == 1;
      final r = RRect.fromRectAndRadius(Rect.fromLTWH(px, doc.top + 16, 30, 20), const Radius.circular(5));
      canvas.drawRRect(
        r,
        Paint()..color = isTarget ? (fixed ? scheme.primary : scheme.tertiary.withValues(alpha: .35)) : scheme.surfaceContainerHighest,
      );
      _paintText(canvas, pills[i].$1, r.center, isTarget && fixed ? scheme.onPrimary : scheme.onSurface, size: 10, fontFamily: fontFamily);
    }

    // Fake lyrics/bars lines
    for (var l = 0; l < 3; l++) {
      final y = doc.top + 52 + l * 18;
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(doc.left + 16, y, doc.width * (l == 2 ? .48 : .74), 6), const Radius.circular(3)),
        Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .28),
      );
    }

    // Right side: PDF & .cho export pills pulsing softly
    final rx = doc.right + (size.width - doc.right) / 2;
    final glow = .5 + .5 * sin(t * 2 * pi * 2);
    final pdfBox = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(rx, size.height * .36), width: 72, height: 32), const Radius.circular(8));
    canvas.drawRRect(pdfBox, Paint()..color = scheme.primary.withValues(alpha: .16 + .16 * glow));
    canvas.drawRRect(pdfBox, Paint()..color = scheme.primary..style = PaintingStyle.stroke..strokeWidth = 1.4);
    _paintText(canvas, 'PDF', pdfBox.center, scheme.primary, size: 12, fontFamily: fontFamily);

    final choBox = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(rx, size.height * .66), width: 72, height: 28), const Radius.circular(8));
    canvas.drawRRect(choBox, Paint()..color = scheme.surfaceContainerHighest);
    canvas.drawRRect(choBox, Paint()..color = scheme.outlineVariant..style = PaintingStyle.stroke);
    _paintText(canvas, '.cho', choBox.center, scheme.onSurfaceVariant, size: 11, fontFamily: fontFamily);
  }

  @override
  bool shouldRepaint(_SheetAiDemoPainter old) => old.t != t || old.scheme != scheme || old.fontFamily != fontFamily;
}

/// 6. Rhythm Practice preview: animated circular Groove Wheel (5/4) beside a live D/U/X strumming bar.
class _RhythmDemoPainter extends CustomPainter {
  _RhythmDemoPainter({required this.t, required this.scheme, this.fontFamily});
  final double t;
  final ColorScheme scheme;
  final String? fontFamily;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height * .50;
    final wheelCx = size.width * .28;
    final wheelR = min(size.height * .38, size.width * .19);
    const beats = 5;
    final phase = (t * 2) % 1.0;
    final activeBeat = (phase * beats).floor() % beats;

    // Radar ring
    canvas.drawCircle(
      Offset(wheelCx, cy),
      wheelR,
      Paint()
        ..color = scheme.outlineVariant.withValues(alpha: .55)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
    canvas.drawCircle(
      Offset(wheelCx, cy),
      wheelR * .52,
      Paint()..color = scheme.surfaceContainerHigh,
    );

    // Rotating sweep hand
    final handAngle = -pi / 2 + phase * 2 * pi;
    canvas.drawLine(
      Offset(wheelCx + cos(handAngle) * (wheelR * .52), cy + sin(handAngle) * (wheelR * .52)),
      Offset(wheelCx + cos(handAngle) * (wheelR - 2), cy + sin(handAngle) * (wheelR - 2)),
      Paint()
        ..color = scheme.primary
        ..strokeWidth = 2.4
        ..strokeCap = StrokeCap.round,
    );

    // Beat nodes around wheel (Beat 1 highlighted diamond/accent)
    for (var b = 0; b < beats; b++) {
      final a = -pi / 2 + (b / beats) * 2 * pi;
      final pos = Offset(wheelCx + cos(a) * wheelR, cy + sin(a) * wheelR);
      final on = b == activeBeat;
      final isOne = b == 0;
      final r = isOne ? (on ? 10.0 : 8.5) : (on ? 9.0 : 7.2);
      final fill = on
          ? (isOne ? scheme.tertiary : scheme.primary)
          : (isOne ? scheme.tertiary.withValues(alpha: .28) : scheme.surfaceContainerHighest);
      canvas.drawCircle(pos, r, Paint()..color = fill);
      if (on) {
        canvas.drawCircle(pos, r + 4, Paint()..color = fill.withValues(alpha: .25));
      }
      _paintText(
        canvas,
        '${b + 1}',
        pos,
        on ? scheme.onPrimary : scheme.onSurface,
        size: 9.5,
        fontFamily: fontFamily,
      );
    }
    _paintText(canvas, '5/4', Offset(wheelCx, cy), scheme.onSurface, size: 11, fontFamily: fontFamily);

    // Right side: 5-step strum & groove strip
    final rightLeft = size.width * .50;
    final rightW = size.width - rightLeft - 18;
    const strokes = ['D', 'U', 'X', 'D', 'U'];
    final cellW = (rightW - 16) / strokes.length;
    for (var i = 0; i < strokes.length; i++) {
      final x = rightLeft + i * (cellW + 4);
      final on = i == activeBeat;
      final rect = RRect.fromRectAndRadius(Rect.fromLTWH(x, size.height * .22, cellW, 34), const Radius.circular(7));
      canvas.drawRRect(
        rect,
        Paint()..color = on ? scheme.primary : scheme.surfaceContainerHighest,
      );
      if (!on) {
        canvas.drawRRect(rect, Paint()..color = scheme.outlineVariant..style = PaintingStyle.stroke);
      }
      _paintText(
        canvas,
        strokes[i],
        rect.center,
        on ? scheme.onPrimary : scheme.onSurface,
        size: 12,
        fontFamily: fontFamily,
      );

      // Mini drum pips below (kick / snare / hat)
      final pipY = size.height * .68;
      final hasKick = i == 0 || i == 3;
      final hasSnare = i == 2 || i == 4;
      canvas.drawCircle(
        Offset(rect.center.dx, pipY),
        hasKick ? 4.5 : 2.8,
        Paint()..color = hasKick ? (on ? scheme.tertiary : scheme.primary.withValues(alpha: .7)) : scheme.outlineVariant.withValues(alpha: .4),
      );
      canvas.drawCircle(
        Offset(rect.center.dx, pipY + 14),
        hasSnare ? 4.0 : 2.4,
        Paint()..color = hasSnare ? (on ? scheme.primary : scheme.tertiary.withValues(alpha: .7)) : scheme.outlineVariant.withValues(alpha: .35),
      );
    }
  }

  @override
  bool shouldRepaint(_RhythmDemoPainter old) => old.t != t || old.scheme != scheme || old.fontFamily != fontFamily;
}

/// 7. Tuner preview: animated semicircular cents arc gauge locking onto A4 (440 Hz) + vibrating string.
class _TunerDemoPainter extends CustomPainter {
  _TunerDemoPainter({required this.t, required this.scheme, this.fontFamily});
  final double t;
  final ColorScheme scheme;
  final String? fontFamily;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height * .76;
    final gaugeCx = size.width * .36;
    final r = min(size.height * .56, size.width * .24);
    const sweep = pi * 0.84;
    const startA = -pi * 0.5 - sweep / 2;
    final arcRect = Rect.fromCircle(center: Offset(gaugeCx, cy), radius: r);

    // Background arc track
    canvas.drawArc(
      arcRect,
      startA,
      sweep,
      false,
      Paint()
        ..color = scheme.outlineVariant.withValues(alpha: .5)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6
        ..strokeCap = StrokeCap.round,
    );

    // Center in-tune sweet spot
    canvas.drawArc(
      arcRect,
      -pi * 0.5 - 0.14,
      0.28,
      false,
      Paint()
        ..color = scheme.primary
        ..style = PaintingStyle.stroke
        ..strokeWidth = 7
        ..strokeCap = StrokeCap.round,
    );

    // Needle oscillating gently into tune
    final centsFrac = sin(t * 2 * pi) * (0.45 * (1.0 - 0.65 * (0.5 - 0.5 * cos(t * 2 * pi))));
    final inTune = centsFrac.abs() < 0.12;
    final needleA = -pi * 0.5 + centsFrac * (sweep * 0.45);
    final needleColor = inTune ? scheme.primary : scheme.tertiary;
    canvas.drawLine(
      Offset(gaugeCx, cy),
      Offset(gaugeCx + cos(needleA) * (r - 2), cy + sin(needleA) * (r - 2)),
      Paint()
        ..color = needleColor
        ..strokeWidth = 2.6
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawCircle(Offset(gaugeCx, cy), 4.5, Paint()..color = needleColor);
    _paintText(canvas, 'A4', Offset(gaugeCx, cy - r * .36), inTune ? scheme.primary : scheme.onSurface, size: 13, fontFamily: fontFamily);

    // Right side: 4 mini vibrating tuning strings + pegs
    final left = size.width * .66;
    final right = size.width - 20;
    const labels = ['E2', 'A2', 'D3', 'G3'];
    for (var i = 0; i < labels.length; i++) {
      final y = 26.0 + i * ((size.height - 52.0) / 3);
      final active = i == 1;
      final path = Path()..moveTo(left + 26, y);
      for (var s = 1; s <= 16; s++) {
        final u = s / 16.0;
        final x = left + 26 + (right - left - 26) * u;
        final disp = active ? sin(pi * u) * sin(t * 2 * pi * 6) * 4.5 : 0.0;
        path.lineTo(x, y + disp);
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = active ? needleColor : scheme.onSurfaceVariant.withValues(alpha: .45)
          ..style = PaintingStyle.stroke
          ..strokeWidth = active ? 2.2 : 1.3,
      );
      final pill = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(left + 8, y), width: 28, height: 18), const Radius.circular(9));
      canvas.drawRRect(pill, Paint()..color = active ? needleColor : scheme.surfaceContainerHighest);
      _paintText(canvas, labels[i], pill.center, active ? onColor(needleColor) : scheme.onSurface, size: 9.5, fontFamily: fontFamily);
    }
  }

  @override
  bool shouldRepaint(_TunerDemoPainter old) => old.t != t || old.scheme != scheme || old.fontFamily != fontFamily;
}
