// Practice: the beginner replay, in two views (kept per song): Timeline (the default,
// timeline_view.dart: a chords lane and a solo lane scrolling under a play line) or Big chord.
// Big chord, synced to the player's position:
// - a chord lane scrolling right → left (blocks as long as the chords, a play line, the A–B loop
//   shaded, beat ticks with bigger downbeats);
// - the current chord as a big diagram whose finger dots pop in one after another, a soft flash
//   on every change;
// - the next chord small inside a countdown ring (beats until the change);
// - the bar's beat dots (downbeat bigger) and the strum arrows of the pattern;
// - speed 50 / 75 / 100 %, A–B loop, restart; Space = play/pause, ← / → = chord back / on.
// Reduced motion (the desktop's setting): no pop or flash, only the highlight.
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_look.dart';
import 'bass_diagram.dart';
import 'chord_diagram.dart';
import 'core_bridge.dart';
import 'labels.dart';
import 'model.dart';
import 'piano_diagram.dart';
import 'sheet_page.dart' show TempoChoice;
import 'theme.dart';
import 'timeline_view.dart';

class PracticePage extends StatefulWidget {
  const PracticePage({super.key, required this.model, required this.settings, required this.onBack, this.onSetting});
  final ChordsModel model;
  final Map<String, dynamic> settings;
  final VoidCallback onBack;
  final void Function(String key, Object? value)? onSetting;
  @override
  State<PracticePage> createState() => PracticePageState();
}

class PracticePageState extends State<PracticePage> with TickerProviderStateMixin {
  PracticeController? c;
  late final pop = AnimationController(vsync: this, duration: const Duration(milliseconds: 650), value: 1);
  late final flash = AnimationController(vsync: this, duration: const Duration(milliseconds: 450));
  final focus = FocusNode(debugLabel: 'practice');
  int _shown = -2;
  bool _tooltipsHiddenLocally = false;

  NoteNaming get noteNames => namingOf(widget.settings['note_names'] as String?);
  bool get leftHanded => widget.settings['left_handed'] == true;
  bool get showTimelineTooltips => widget.settings['timeline_tooltips'] != false && !_tooltipsHiddenLocally;

  void _hideTimelineTooltips() {
    if (widget.onSetting != null) {
      widget.onSetting!('timeline_tooltips', false);
    } else {
      try {
        widget.model.services.settings.set('timeline_tooltips', false);
      } on Object {
        // ignore if store unavailable in standalone tests
      }
      if (mounted) setState(() => _tooltipsHiddenLocally = true);
    }
    widget.model.notice(tr('Timeline tooltips hidden. Turn them back on in Settings.'));
  }

  @override
  void initState() {
    super.initState();
    c = widget.model.openPractice();
    c?.addListener(_changed);
    c?.position.addListener(_moved);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) focus.requestFocus();
    });
  }

  @override
  void dispose() {
    c?.removeListener(_changed);
    // the controller may be gone already (another song opened)
    if (widget.model.practice == c) c?.position.removeListener(_moved);
    pop.dispose();
    flash.dispose();
    focus.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  bool get _reduced => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  /// A new chord under the play line: the dots pop in again and the stage flashes.
  void _moved() {
    final p = c;
    if (p == null || !mounted) return;
    final i = p.indexAt(p.position.value);
    if (i == _shown) return;
    final first = _shown == -2;
    _shown = i;
    if (_reduced || first) {
      pop.value = 1;
      return;
    }
    pop.forward(from: 0);
    if (p.playing) flash.forward(from: 0);
  }

  KeyEventResult _key(FocusNode node, KeyEvent e) {
    final p = c;
    if (p == null || e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isAltPressed || keys.isMetaPressed) return KeyEventResult.ignored;
    if (e.logicalKey == LogicalKeyboardKey.space && e is KeyDownEvent) {
      unawaited(p.toggle());
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.arrowLeft) {
      unawaited(p.step(-1));
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.arrowRight) {
      unawaited(p.step(1));
      return KeyEventResult.handled;
    }
    if (e is KeyDownEvent && (e.logicalKey == LogicalKeyboardKey.keyN || e.logicalKey == LogicalKeyboardKey.keyP)) {
      final (prev, next) = p.adjacentSpans(widget.model.soloInstrument, p.position.value);
      final target = e.logicalKey == LogicalKeyboardKey.keyN ? next : prev;
      if (target != null) {
        unawaited(p.seek(target));
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  /// Another song was opened while Practice shows: its player instead of the old one.
  void _follow() {
    final now = widget.model.practice ?? (widget.model.hasSong ? widget.model.openPractice() : null);
    if (now == null || now == c) return;
    c?.removeListener(_changed);
    c = now
      ..addListener(_changed)
      ..position.addListener(_moved);
    _shown = -2;
  }

  @override
  Widget build(BuildContext context) {
    _follow();
    final p = c;
    final m = widget.model;
    final sheet = m.sheet;
    if (p == null || sheet == null) return const SizedBox.shrink();
    final subtitle = [
      if (p.loading) tr('Starting…'),
      if (sheet.capo > 0) trf('Capo {0}', [sheet.capo]),
      if (!p.hasAudio) trf('No audio: a clock plays the chords at {0} BPM', [(m.shownTempo ?? 90).round()]),
      if (p.hasAudio && m.options.transpose != 0) tr('Transposed: the recording still sounds in its own key'),
    ].join(' · ');
    return Focus(
      focusNode: focus,
      onKeyEvent: _key,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          WindowHeader(
            title: trf('Practice: {0}', [m.base!.title.isEmpty ? (m.current?.title ?? '') : m.base!.title]),
            subtitle: subtitle.isEmpty ? null : subtitle,
            tr: tr,
            backKey: const ValueKey('practice-back'),
            onBack: widget.onBack,
          ),
          Expanded(
            child: p.timeline.isEmpty
                ? Center(child: Text(tr('This song has no chords to practise yet.'), key: const ValueKey('practice-empty')))
                : m.practiceView == PracticeView.timeline
                ? TimelineView(
                    key: const ValueKey('timeline-view'),
                    controller: p,
                    model: m,
                    noteNames: noteNames,
                    leftHanded: leftHanded,
                    showTooltips: showTimelineTooltips,
                    onHideTooltips: _hideTimelineTooltips,
                  )
                : ValueListenableBuilder<double>(valueListenable: p.position, builder: (context, t, _) => _stage(context, p, t)),
          ),
          // a very low window: the controls take at most part of the height and scroll
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: max(96.0, MediaQuery.sizeOf(context).height * .4)),
            child: SingleChildScrollView(key: const ValueKey('practice-transport'), child: _transport(context, p)),
          ),
        ],
      ),
    );
  }

  Widget _viewSwitch(BuildContext context) => SegmentedButton<PracticeView>(
    key: const ValueKey('practice-view'),
    showSelectedIcon: false,
    style: const ButtonStyle(visualDensity: VisualDensity.compact),
    // icons with their names as tooltips
    segments: [
      ButtonSegment(
        value: PracticeView.timeline,
        icon: const Icon(Icons.view_timeline_outlined, key: ValueKey('view-timeline')),
        tooltip: tr('Timeline'),
      ),
      ButtonSegment(
        value: PracticeView.big,
        icon: const Icon(Icons.grid_on_outlined, key: ValueKey('view-big')),
        tooltip: tr('Big chord'),
      ),
    ],
    selected: {widget.model.practiceView},
    onSelectionChanged: (v) {
      widget.model.setPracticeView(v.first);
      // the keys (Space, ← / →) stay with the page
      focus.requestFocus();
    },
  );

  Widget _stage(BuildContext context, PracticeController p, double t) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final i = p.indexAt(t);
    final cur = i >= 0 ? p.timeline[i] : null;
    final nextIndex = i + 1 < p.timeline.length ? i + 1 : -1;
    final next = nextIndex >= 0 ? p.timeline[nextIndex] : null;
    final beatLen = p.beatLength;
    final untilNext = next == null ? 0.0 : max(0.0, next.start - t);
    final beatsLeft = next == null ? 0 : (untilNext / beatLen).ceil();
    final progress = cur == null ? 0.0 : ((t - cur.start) / max(.001, cur.duration)).clamp(0.0, 1.0);
    final beat = p.beatAt(t);
    final beatInBar = beat < 0 ? -1 : beat % PracticeController.beatsPerBar;
    final beatFrac = beat < 0 ? 0.0 : ((t - p.beats[beat]) / beatLen).clamp(0.0, .999);
    return LayoutBuilder(
      builder: (context, box) {
        final big = (min(box.maxWidth * .32, box.maxHeight - 250)).clamp(130.0, 260.0);
        return Padding(
          padding: const EdgeInsets.all(AppSpace.lg),
          child: Column(
            children: [
              SizedBox(
                key: const ValueKey('chord-lane'),
                // a low window: the lane gives up height first
                height: min(96.0, box.maxHeight * .2),
                child: CustomPaint(
                  size: Size.infinite,
                  painter: ChordLanePainter(
                    timeline: p.timeline,
                    beats: p.beats,
                    t: t,
                    loopA: p.loopA,
                    loopB: p.loopB,
                    names: [for (final x in p.timeline) x.chord == null ? '' : chordName(x.chord!, noteNames)],
                    scheme: scheme,
                    radius: cornerSizes(context).control,
                    style: text.titleMedium!.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const SizedBox(height: AppSpace.lg),
              Expanded(
                // a small window or a large text size: the stage shrinks instead of overflowing
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      // the current chord, big, with a soft flash behind it on a change
                      AnimatedBuilder(
                        animation: Listenable.merge([pop, flash]),
                        builder: (context, _) {
                          final glow = _reduced ? 0.0 : (1 - Curves.easeOut.transform(flash.value)) * (flash.isAnimating ? 1 : 0);
                          return Container(
                            key: const ValueKey('current-chord'),
                            padding: const EdgeInsets.all(AppSpace.lg),
                            decoration: BoxDecoration(
                              color: Color.lerp(scheme.surfaceContainerLow, scheme.primary.withValues(alpha: .25), glow),
                              borderRadius: BorderRadius.circular(corners(context)),
                              border: Border.all(color: Color.lerp(scheme.outlineVariant, scheme.primary, max(glow, cur == null ? 0 : .35))!, width: 1.5),
                              boxShadow: glow > 0
                                  ? [
                                      BoxShadow(
                                        color: scheme.primary.withValues(alpha: .35 * glow),
                                        blurRadius: 32 * glow,
                                        spreadRadius: 4 * glow,
                                      ),
                                    ]
                                  : null,
                            ),
                            child: cur?.chord == null
                                ? SizedBox(
                                    width: big,
                                    height: big * 1.35,
                                    child: Center(child: Text(i < 0 ? tr('Get ready…') : tr('No chord'), style: text.titleMedium)),
                                  )
                                : (widget.model.chordDiagramMode == 'piano'
                                      ? PianoChordDiagram(chord: cur!.chord!, label: chordName(cur.chord!, noteNames), noteNames: noteNames, width: big * 1.15, highlight: true)
                                      : (widget.model.chordDiagramMode == 'bass'
                                            ? BassChordDiagram(chord: cur!.chord!, label: chordName(cur.chord!, noteNames), width: big * .95, leftHanded: leftHanded, highlight: true)
                                            : ChordDiagram(chord: cur!.chord!, label: chordName(cur.chord!, noteNames), width: big, leftHanded: leftHanded, highlight: true, pop: _reduced ? 1 : pop.value))),
                          );
                        },
                      ),
                      const SizedBox(width: AppSpace.xl),
                      // the next chord in its countdown ring
                      Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(tr('Next'), style: text.labelLarge?.copyWith(color: scheme.onSurfaceVariant)),
                          const SizedBox(height: AppSpace.sm),
                          SizedBox(
                            key: const ValueKey('next-chord'),
                            width: big * .62,
                            height: big * .62,
                            child: CustomPaint(
                              painter: CountdownRingPainter(
                                progress: next == null ? 0 : progress,
                                color: scheme.primary,
                                track: scheme.outlineVariant,
                                urgent: beatsLeft <= 1 && next != null ? markColors(context).fresh : null,
                              ),
                              child: Center(
                                child: next?.chord == null
                                    ? Text('—', style: text.headlineSmall)
                                    : FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: widget.model.chordDiagramMode == 'piano'
                                            ? PianoChordDiagram(chord: next!.chord!, label: chordName(next.chord!, noteNames), noteNames: noteNames, width: big * .48, showNotes: false)
                                            : (widget.model.chordDiagramMode == 'bass'
                                                  ? BassChordDiagram(chord: next!.chord!, label: chordName(next.chord!, noteNames), width: big * .34, leftHanded: leftHanded, showFingers: false)
                                                  : ChordDiagram(chord: next!.chord!, label: chordName(next.chord!, noteNames), width: big * .34, leftHanded: leftHanded)),
                                      ),
                              ),
                            ),
                          ),
                          const SizedBox(height: AppSpace.sm),
                          Text(
                            key: const ValueKey('beats-left'),
                            next == null ? tr('Last chord') : (beatsLeft == 1 ? tr('in 1 beat') : trf('in {0} beats', [beatsLeft])),
                            style: text.bodyMedium?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpace.md),
              ConstrainedBox(
                // a low window: the beat dots and strum arrows shrink instead of overflowing
                constraints: BoxConstraints(maxHeight: box.maxHeight * .3),
                child: FittedBox(fit: BoxFit.scaleDown, child: _beatsAndStrum(context, p, beatInBar, beatFrac)),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _beatsAndStrum(BuildContext context, PracticeController p, int beatInBar, double beatFrac) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final pattern = p.strum.padRight(8).substring(0, 8);
    final slot = beatInBar < 0 ? -1 : beatInBar * 2 + (beatFrac >= .5 ? 1 : 0);
    return Column(
      children: [
        Row(
          key: const ValueKey('beat-dots'),
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var b = 0; b < PracticeController.beatsPerBar; b++)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpace.sm),
                child: AnimatedContainer(
                  duration: _reduced ? Duration.zero : const Duration(milliseconds: 90),
                  width: (b == 0 ? 20.0 : 14.0) * (b == beatInBar && !_reduced ? 1.25 : 1),
                  height: (b == 0 ? 20.0 : 14.0) * (b == beatInBar && !_reduced ? 1.25 : 1),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: b == beatInBar ? scheme.primary : (b < beatInBar ? scheme.primary.withValues(alpha: .35) : scheme.surfaceContainerHighest),
                    border: Border.all(color: b == 0 ? scheme.primary : scheme.outlineVariant, width: b == 0 ? 2 : 1),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: AppSpace.sm),
        Row(
          key: const ValueKey('strum-arrows'),
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var s = 0; s < 8; s++)
              SizedBox(
                width: 34,
                child: Column(
                  children: [
                    Icon(
                      pattern[s] == 'D' ? Icons.arrow_downward : (pattern[s] == 'U' ? Icons.arrow_upward : Icons.remove),
                      size: s == slot && !_reduced ? 28 : 22,
                      color: pattern[s] == ' ' ? scheme.outlineVariant : (s == slot ? scheme.primary : scheme.onSurfaceVariant),
                    ),
                    Text(s.isEven ? '${s ~/ 2 + 1}' : '&', style: text.labelSmall?.copyWith(color: s == slot ? scheme.primary : scheme.onSurfaceVariant)),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _transport(BuildContext context, PracticeController p) {
    final text = Theme.of(context).textTheme;
    final loopLabel = p.loopA == null ? tr('Loop A–B') : (p.loopB == null ? tr('Set B') : tr('New loop'));
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainerLow,
      child: LayoutBuilder(
        builder: (context, box) {
          final textScale = MediaQuery.textScalerOf(context).scale(1);
          final times = box.maxWidth >= 520 * textScale;
          final singleLine = box.maxWidth >= 1120 * textScale;
          final playOnSeekLine = box.maxWidth >= 680 * textScale;

          final playButtonList = <Widget>[
            IconButton(
              key: const ValueKey('practice-restart'),
              tooltip: tr('Restart'),
              visualDensity: VisualDensity.compact,
              onPressed: () => unawaited(p.restart()),
              icon: const Icon(Icons.replay, size: 20),
            ),
            IconButton(
              key: const ValueKey('practice-prev'),
              tooltip: tr('Chord back (←)'),
              visualDensity: VisualDensity.compact,
              onPressed: () => unawaited(p.step(-1)),
              icon: const Icon(Icons.skip_previous, size: 22),
            ),
            IconButton.filled(
              key: const ValueKey('practice-play'),
              tooltip: p.loading ? tr('Starting…') : (p.playing ? tr('Pause') : tr('Play')),
              visualDensity: VisualDensity.compact,
              onPressed: () => unawaited(p.toggle()),
              icon: p.loading
                  ? SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: scheme.onPrimary),
                    )
                  : Icon(p.playing ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 22),
            ),
            IconButton(
              key: const ValueKey('practice-next'),
              tooltip: tr('Chord on (→)'),
              visualDensity: VisualDensity.compact,
              onPressed: () => unawaited(p.step(1)),
              icon: const Icon(Icons.skip_next, size: 22),
            ),
          ];
          final playButtons = Row(mainAxisSize: MainAxisSize.min, children: playButtonList);

          final speedAndLoop = <Widget>[
            if (widget.model.base?.tempo != null) TempoChoice(model: widget.model),
            SegmentedButton<double>(
              key: const ValueKey('practice-speed'),
              showSelectedIcon: false,
              style: const ButtonStyle(visualDensity: VisualDensity.compact),
              segments: [
                for (final f in const [.5, .75, 1.0]) ButtonSegment(value: f, label: Text('${(f * 100).round()} %')),
              ],
              selected: {_nearestSpeed(p.speed)},
              onSelectionChanged: (s) => unawaited(p.setSpeed(s.first)),
            ),
            OutlinedButton.icon(
              key: const ValueKey('practice-loop'),
              style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
              onPressed: () => unawaited(p.markLoop()),
              icon: const Icon(Icons.repeat, size: 17),
              label: Text(loopLabel),
            ),
            if (p.loopA != null)
              IconButton(
                key: const ValueKey('practice-loop-clear'),
                tooltip: tr('Clear the loop'),
                visualDensity: VisualDensity.compact,
                onPressed: () => unawaited(p.clearLoop()),
                icon: const Icon(Icons.close, size: 18),
              ),
          ];

          final seekSlider = ValueListenableBuilder<double>(
            valueListenable: p.position,
            builder: (context, t, _) => Row(
              children: [
                if (times) Text(durationLabel(t), style: text.bodySmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 4,
                          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                          overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                        ),
                        child: Slider(
                          key: const ValueKey('practice-seek'),
                          value: t.clamp(0, max(p.duration, .001)),
                          max: max(p.duration, .001),
                          onChanged: (v) => unawaited(p.seek(v)),
                        ),
                      ),
                      if (p.duration > 0 && p.activitySpansFor(widget.model.soloInstrument).isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          child: SizedBox(
                            key: const ValueKey('practice-activity-strip'),
                            height: 4,
                            child: CustomPaint(
                              painter: _ActivityStripPainter(
                                duration: p.duration,
                                allSpans: p.activitySpansFor('all'),
                                activeSpans: p.activitySpansFor(widget.model.soloInstrument),
                                accent: widget.model.soloInstrument == 'all' ? scheme.primary : scheme.tertiary,
                                muted: scheme.outlineVariant,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (times) Text(durationLabel(p.duration), style: text.bodySmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
              ],
            ),
          );

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (p.loading)
                _reduced
                    ? Container(key: const ValueKey('practice-loading'), height: 3, color: scheme.primary)
                    : const LinearProgressIndicator(key: ValueKey('practice-loading'), minHeight: 3)
              else
                const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.fromLTRB(AppSpace.md, AppSpace.xs, AppSpace.md, AppSpace.sm),
                child: singleLine
                    ? Row(
                        children: [
                          playButtons,
                          const SizedBox(width: AppSpace.sm),
                          Expanded(child: seekSlider),
                          const SizedBox(width: AppSpace.sm),
                          for (final w in speedAndLoop) ...[
                            w,
                            const SizedBox(width: AppSpace.xs),
                          ],
                          _viewSwitch(context),
                        ],
                      )
                    : playOnSeekLine
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              playButtons,
                              const SizedBox(width: AppSpace.xs),
                              Expanded(child: seekSlider),
                              const SizedBox(width: AppSpace.xs),
                              _viewSwitch(context),
                            ],
                          ),
                          const SizedBox(height: AppSpace.xs),
                          Wrap(
                            alignment: WrapAlignment.center,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: AppSpace.sm,
                            runSpacing: AppSpace.xs,
                            children: speedAndLoop,
                          ),
                        ],
                      )
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Expanded(child: seekSlider),
                              const SizedBox(width: AppSpace.xs),
                              _viewSwitch(context),
                            ],
                          ),
                          const SizedBox(height: AppSpace.xs),
                          Wrap(
                            alignment: WrapAlignment.center,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: AppSpace.sm,
                            runSpacing: AppSpace.xs,
                            children: [...playButtonList, ...speedAndLoop],
                          ),
                        ],
                      ),
              ),
            ],
          );
        },
      ),
    );
  }

  static double _nearestSpeed(double s) => const [.5, .75, 1.0].reduce((a, b) => (a - s).abs() <= (b - s).abs() ? a : b);
}

/// The lane: chord blocks moving right → left past a play line at a third of the width.
class ChordLanePainter extends CustomPainter {
  ChordLanePainter({
    required this.timeline,
    required this.beats,
    required this.t,
    required this.names,
    required this.scheme,
    required this.radius,
    required this.style,
    this.loopA,
    this.loopB,
    this.pixelsPerSecond = 110,
  });
  final List<TimedChord> timeline;
  final List<double> beats;
  final double t;
  final List<String> names;
  final ColorScheme scheme;
  final double radius;
  final TextStyle style;
  final double? loopA, loopB;
  final double pixelsPerSecond;

  double playX(Size size) => size.width / 3;
  double xOf(double time, Size size) => playX(size) + (time - t) * pixelsPerSecond;

  @override
  void paint(Canvas canvas, Size size) {
    final lane = Rect.fromLTWH(0, 0, size.width, size.height - 18);
    canvas.drawRRect(RRect.fromRectAndRadius(lane, Radius.circular(radius)), Paint()..color = scheme.surfaceContainerLow);
    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(Rect.fromLTWH(0, 0, size.width, size.height), Radius.circular(radius)));
    if (loopA != null) {
      final a = xOf(loopA!, size), b = loopB == null ? a + 3 : xOf(loopB!, size);
      canvas.drawRect(Rect.fromLTRB(a, 0, b, lane.bottom), Paint()..color = scheme.tertiary.withValues(alpha: .16));
      for (final x in [a, if (loopB != null) b]) {
        canvas.drawLine(
          Offset(x, 0),
          Offset(x, lane.bottom),
          Paint()
            ..color = scheme.tertiary
            ..strokeWidth = 2,
        );
      }
    }
    for (var i = 0; i < timeline.length; i++) {
      final c = timeline[i];
      final x1 = xOf(c.start, size), x2 = xOf(c.end, size);
      if (x2 < -10 || x1 > size.width + 10) continue;
      final now = t >= c.start && t < c.end;
      final past = c.end <= t;
      final block = Rect.fromLTRB(x1 + 2, lane.top + 10, x2 - 2, lane.bottom - 10);
      if (block.width <= 0) continue;
      final fill = c.chord == null
          ? Colors.transparent
          : now
          ? scheme.primary
          : (past ? scheme.surfaceContainerHigh.withValues(alpha: .6) : scheme.surfaceContainerHighest);
      canvas.drawRRect(RRect.fromRectAndRadius(block, Radius.circular(min(radius, 10))), Paint()..color = fill);
      if (!now && c.chord != null) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(block, Radius.circular(min(radius, 10))),
          Paint()
            ..color = scheme.outlineVariant
            ..style = PaintingStyle.stroke,
        );
      }
      if (names[i].isNotEmpty && block.width > 18) {
        final tp = TextPainter(
          text: TextSpan(
            text: names[i],
            style: style.copyWith(color: now ? scheme.onPrimary : (past ? scheme.onSurfaceVariant : scheme.onSurface)),
          ),
          textDirection: TextDirection.ltr,
          maxLines: 1,
          ellipsis: '…',
        )..layout(maxWidth: max(0, block.width - 12));
        tp.paint(canvas, Offset(max(block.left + 8, min(8, block.right - tp.width - 8)), block.center.dy - tp.height / 2));
      }
    }
    // beat ticks under the lane, the bar's first beat longer
    final tick = Paint()..color = scheme.onSurfaceVariant;
    for (var b = 0; b < beats.length; b++) {
      final x = xOf(beats[b], size);
      if (x < 0 || x > size.width) continue;
      final down = b % PracticeController.beatsPerBar == 0;
      canvas.drawLine(Offset(x, lane.bottom + 4), Offset(x, lane.bottom + (down ? 16 : 9)), tick..strokeWidth = down ? 2 : 1);
    }
    canvas.restore();
    // the play line
    final px = playX(size);
    canvas.drawLine(
      Offset(px, 0),
      Offset(px, lane.bottom),
      Paint()
        ..color = scheme.onSurface
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round,
    );
    final head = Path()
      ..moveTo(px - 7, 0)
      ..lineTo(px + 7, 0)
      ..lineTo(px, 9)
      ..close();
    canvas.drawPath(head, Paint()..color = scheme.onSurface);
  }

  @override
  bool shouldRepaint(ChordLanePainter old) => old.t != t || old.timeline != timeline || old.loopA != loopA || old.loopB != loopB || old.scheme != scheme;
}

/// A ring that fills as the current chord runs out (amber on the last beat).
class CountdownRingPainter extends CustomPainter {
  CountdownRingPainter({required this.progress, required this.color, required this.track, this.urgent});
  final double progress;
  final Color color, track;
  final Color? urgent;

  @override
  void paint(Canvas canvas, Size size) {
    final r = min(size.width, size.height) / 2 - 4;
    final center = size.center(Offset.zero);
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..color = track
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5,
    );
    if (progress <= 0) return;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: r),
      -pi / 2,
      2 * pi * progress,
      false,
      Paint()
        ..color = urgent ?? color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(CountdownRingPainter old) => old.progress != progress || old.color != color || old.urgent != urgent;
}

/// Thin presence strip under the seek slider showing where the selected instrument plays.
class _ActivityStripPainter extends CustomPainter {
  const _ActivityStripPainter({
    required this.duration,
    required this.allSpans,
    required this.activeSpans,
    required this.accent,
    required this.muted,
  });

  final double duration;
  final List<(double, double)> allSpans;
  final List<(double, double)> activeSpans;
  final Color accent, muted;

  @override
  void paint(Canvas canvas, Size size) {
    if (duration <= 0) return;
    final track = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(2));
    canvas.drawRRect(track, Paint()..color = muted.withValues(alpha: .28));
    final dimPaint = Paint()..color = muted.withValues(alpha: .55);
    for (final (s, e) in allSpans) {
      final x1 = (s / duration * size.width).clamp(0.0, size.width);
      final x2 = max(x1 + 2.0, (e / duration * size.width).clamp(0.0, size.width));
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTRB(x1, 0, x2, size.height), const Radius.circular(2)), dimPaint);
    }
    final activePaint = Paint()..color = accent;
    for (final (s, e) in activeSpans) {
      final x1 = (s / duration * size.width).clamp(0.0, size.width);
      final x2 = max(x1 + 3.0, (e / duration * size.width).clamp(0.0, size.width));
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTRB(x1, 0, x2, size.height), const Radius.circular(2)), activePaint);
    }
  }

  @override
  bool shouldRepaint(_ActivityStripPainter old) =>
      old.duration != duration || old.accent != accent || old.activeSpans.length != activeSpans.length || old.allSpans.length != allSpans.length;
}
