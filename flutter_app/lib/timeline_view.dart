// Practice's Timeline view: the song scrolling right → left under a fixed play line (30 % from
// the left), with two lanes:
// - Chords: blocks as long as the chords with the name and a small diagram, the current one
//   in the accent, the next one pulsing gently in the last beat before the change;
// - Solo: six string lines (high e on top), the detected melody as fret chips with sustain bars,
//   the note under the play line lit, solo sections shaded and talking marked.
// Bar lines and beat ticks run across both lanes; section labels sit over the chords. Zoom shows
// 4, 8 or 16 seconds; dragging scrubs (seeks), a click jumps there; the A–B loop is shaded on
// both lanes.
// Smooth: one CustomPainter per lane, repainted by [TimelineClock] (a ticker between the
// player's position reports); no widgets are rebuilt per frame. Reduced motion (the desktop's
// setting): no pulsing, the lanes move in steps of one beat.
import 'dart:async';
import 'dart:math';

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show HardwareKeyboard;

import 'app_look.dart';
import 'band_lanes.dart';
import 'bass_diagram.dart';
import 'beat_lane.dart';
import 'chord_diagram.dart';
import 'griffe_lane.dart';
import 'core_bridge.dart';
import 'labels.dart';
import 'model.dart';
import 'notation_lane.dart';
import 'piano_diagram.dart';
import 'theme.dart';

/// Where the play line sits, as a share of the width.
const playLineAt = .3;

/// Time ↔ x for a lane [width] wide showing [seconds] with [t] under the play line.
class TimelineGeometry {
  const TimelineGeometry(this.width, this.seconds, this.t);
  final double width, seconds, t;
  double get playX => width * playLineAt;
  double get pixelsPerSecond => width / seconds;
  double xOf(double time) => playX + (time - t) * pixelsPerSecond;
  double timeAt(double x) => t + (x - playX) / pixelsPerSecond;

  /// The time span drawn (a little beyond both edges).
  double get from => timeAt(-40);
  double get to => timeAt(width + 40);
}

/// The time the lanes show: the player's position, run on smoothly by a ticker between its
/// reports while playing; in reduced motion snapped to the beat (one step per beat).
class TimelineClock extends ChangeNotifier {
  TimelineClock(this.p, TickerProvider vsync) {
    _ticker = vsync.createTicker(_tick);
    p.position.addListener(_reported);
    p.addListener(_state);
    _anchor = p.position.value;
    t = _shown(_anchor);
    _state();
  }

  final PracticeController p;
  late final Ticker _ticker;

  /// What the lanes show now.
  double t = 0;

  /// The player's own position.
  double get now => p.position.value;

  /// What is lit: what is under the play line ([t]); in reduced motion, where the lanes move a
  /// beat at a time, the player's own position.
  double get highlight => _reduced ? now : t;

  bool _reduced = false;
  bool get reduced => _reduced;
  set reduced(bool v) {
    if (v == _reduced) return;
    _reduced = v;
    _state();
    _set(_shown(now));
  }

  double _anchor = 0;
  Duration _anchorAt = Duration.zero, _elapsed = Duration.zero;

  void _reported() {
    _anchor = now;
    _anchorAt = _elapsed;
    final before = t;
    _set(_shown(_anchor));
    // reduced motion: the lanes stand still inside a beat, but what is lit follows the player
    if (_reduced && _litChanged() && t == before) notifyListeners();
  }

  /// The chord, solo note, pulse, bass note, drum hit, violin note and beat lit at the player's position (reduced motion).
  (int, int, bool, int, int, int, int) _lit = (-2, -2, false, -2, -2, -2, -2);

  bool _litChanged() {
    final x = now, i = p.indexAt(x), n = i + 1;
    final soon = n < p.timeline.length && p.timeline[n].start - x > 0 && p.timeline[n].start - x <= p.beatLength;
    final lit = (i, p.noteAt(x), soon, p.bassNoteAt(x), p.drumHitAt(x), p.violinNoteAt(x), p.beatAt(x));
    if (lit == _lit) return false;
    _lit = lit;
    return true;
  }

  double _speed = 1;

  void _state() {
    final run = p.playing && !_reduced;
    if (run && !_ticker.isActive) {
      _elapsed = Duration.zero;
      _anchorAt = Duration.zero;
      _anchor = now;
      _speed = p.speed;
      _ticker.start();
    } else if (run) {
      // another speed: run on from where the lanes are now, not from the last report
      if (p.speed != _speed) {
        _anchor = t;
        _anchorAt = _elapsed;
        _speed = p.speed;
      }
    } else {
      if (_ticker.isActive) _ticker.stop();
      // stopped, or the beat grid changed (½× / 2×): shown from the position again
      _set(_shown(now));
    }
  }

  void _tick(Duration elapsed) {
    _elapsed = elapsed;
    // run on from the last report at the playing speed; never more than a quarter second ahead
    final ahead = min(.25, (elapsed - _anchorAt).inMicroseconds / 1e6 * _speed);
    var x = _anchor + ahead;
    final b = p.loopB;
    // never past B (also when the lanes wait at B for the wrap to A)
    if (b != null && _anchor <= b && x > b) x = b;
    _set(x.clamp(0, max(p.duration, 0)).toDouble());
  }

  double _shown(double x) {
    if (!_reduced) return x;
    final i = p.beatAt(x);
    return i < 0 ? x : p.beats[i];
  }

  /// The lanes paint again without a new time (a loop being dragged).
  void repaint() => notifyListeners();

  void _set(double x) {
    if (x == t) return;
    t = x;
    notifyListeners();
  }

  @override
  void dispose() {
    _ticker.dispose();
    p.position.removeListener(_reported);
    p.removeListener(_state);
    super.dispose();
  }
}

class TimelineView extends StatefulWidget {
  const TimelineView({
    super.key,
    required this.controller,
    required this.model,
    required this.noteNames,
    this.leftHanded = false,
    this.showTooltips = true,
    this.onHideTooltips,
  });
  final PracticeController controller;
  final ChordsModel model;
  final NoteNaming noteNames;
  final bool leftHanded;
  final bool showTooltips;
  final VoidCallback? onHideTooltips;

  @override
  State<TimelineView> createState() => TimelineViewState();
}

class TimelineViewState extends State<TimelineView> with TickerProviderStateMixin {
  late TimelineClock clock = TimelineClock(widget.controller, this);
  final ScrollController _lanesScroll = ScrollController();
  final Set<String> _collapsedInstruments = <String>{};
  PracticeController get p => widget.controller;

  @override
  void didUpdateWidget(TimelineView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // another song opened: a new player
    if (oldWidget.controller != widget.controller) {
      clock.dispose();
      clock = TimelineClock(widget.controller, this);
      _collapsedInstruments.clear();
      // a scrub of the old song ends with it
      _dragFrom = null;
      _dragDx = 0;
      _pendingSeek = null;
      _loopFrom = _loopTo = null;
      oldWidget.controller.loopPreview = null;
    }
  }

  /// Shift+drag on a lane: the loop being made, from this time to the pointer ([_loopTo], raw:
  /// snapped once, when the drag ends; snapping the shown preview again added a chord).
  double? _loopFrom, _loopTo;

  /// Scrubbing: where the drag started and how far it went.
  double? _dragFrom;
  double _dragDx = 0;
  double? _pendingSeek;
  bool _seeking = false;
  bool? _griffeLeftOverride;

  @override
  void dispose() {
    // a Shift+drag cut short (Big chord view, another page): no preview stays on the lanes
    if (_loopFrom != null) widget.controller.loopPreview = null;
    _loopFrom = _loopTo = null;
    _lanesScroll.dispose();
    clock.dispose();
    super.dispose();
  }

  /// One seek at a time; the last wish wins (the engine answers each one).
  void _seek(double to) {
    if (!to.isFinite) return;
    _pendingSeek = to.clamp(0, max(p.duration, 0)).toDouble();
    if (_seeking) return;
    unawaited(_run());
  }

  Future<void> _run() async {
    _seeking = true;
    // seeks belong to the player they were made for (another song may open meanwhile)
    final player = p;
    try {
      while (_pendingSeek != null && mounted && player == p) {
        final to = _pendingSeek!;
        _pendingSeek = null;
        await player.seek(to);
      }
    } finally {
      _seeking = false;
      // another song opened meanwhile and its seek waited: it runs now, for its own player
      if (mounted && _pendingSeek != null && player != p) unawaited(_run());
    }
  }

  @override
  Widget build(BuildContext context) {
    clock.reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final m = widget.model;
    final zoomValue = m.timelineSeconds;
    final seconds = m.effectiveTimelineSeconds;
    final radius = cornerSizes(context).control;
    final names = [for (final x in p.timeline) x.chord == null ? '' : chordName(x.chord!, widget.noteNames)];
    final muted = text.labelLarge?.copyWith(color: scheme.onSurfaceVariant);
    final fontFamily = text.bodyMedium?.fontFamily;
    // Layout split (stacked horizontally vs split side-by-side vertically) + zoom selector.
    final layoutToggle = SegmentedButton<bool>(
      key: const ValueKey('timeline-layout'),
      showSelectedIcon: false,
      style: const ButtonStyle(visualDensity: VisualDensity.compact),
      segments: [
        ButtonSegment(
          value: false,
          icon: const Icon(Icons.view_agenda_outlined, size: 17),
          tooltip: tr('Stack cards'),
        ),
        ButtonSegment(
          value: true,
          icon: const Icon(Icons.view_column_outlined, size: 17),
          tooltip: tr('Split cards side by side'),
        ),
      ],
      selected: {m.timelineSplit},
      onSelectionChanged: (v) => m.setTimelineSplit(v.first),
    );
    final showSidebar = m.timelineSidebar;
    final sidebarToggle = Tooltip(
      message: tr(showSidebar ? 'Hide sidebar' : 'Show sidebar'),
      child: IconButton(
        key: const ValueKey('timeline-sidebar-toggle'),
        isSelected: showSidebar,
        visualDensity: VisualDensity.compact,
        style: IconButton.styleFrom(
          backgroundColor: showSidebar ? scheme.primary.withValues(alpha: .14) : scheme.surfaceContainerLow,
          foregroundColor: showSidebar ? accentText(context) : scheme.onSurfaceVariant,
          side: BorderSide(color: showSidebar ? scheme.primary.withValues(alpha: .45) : scheme.outlineVariant),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius)),
          minimumSize: const Size(34, 32),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        ),
        icon: Icon(showSidebar ? Icons.view_sidebar : Icons.view_sidebar_outlined, size: 17),
        onPressed: m.toggleTimelineSidebar,
      ),
    );
    final zoomTextStyle = text.labelSmall?.copyWith(
      fontSize: 11.5,
      fontWeight: FontWeight.w600,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final zoom = Tooltip(
      message: tr('Seconds shown'),
      child: Material(
        key: const ValueKey('timeline-zoom'),
        color: scheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius),
          side: BorderSide(color: scheme.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          height: 30,
          child: Row(
            children: [
              for (var i = 0; i < ChordsModel.timelineZooms.length; i++) ...[
                if (i > 0) VerticalDivider(width: 1, thickness: 1, color: scheme.outlineVariant),
                Expanded(
                  child: Builder(
                    builder: (context) {
                      final z = ChordsModel.timelineZooms[i];
                      final selected = z == zoomValue;
                      final label = z == 0 ? tr('Live') : trf('{0} s', [z.round()]);
                      final child = Semantics(
                        button: true,
                        selected: selected,
                        label: label,
                        child: InkWell(
                          onTap: () => m.setTimelineSeconds(z),
                          child: ColoredBox(
                            color: selected ? scheme.secondaryContainer : Colors.transparent,
                            child: Center(
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 2),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    label,
                                    maxLines: 1,
                                    softWrap: false,
                                    style: zoomTextStyle?.copyWith(
                                      color: selected ? scheme.onSecondaryContainer : scheme.onSurface,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                      return z == 0 ? Tooltip(message: tr('Live (0 s)'), child: child) : child;
                    },
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    final scaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(
      builder: (context, box) {
        final innerW = max(200.0, box.maxWidth - AppSpace.lg * 2);
        final innerH = max(0.0, box.maxHeight - AppSpace.md * 2);
        final controlsH = controlsHeight(scaler);
        final availH = max(0.0, innerH - controlsH - AppSpace.sm);
        final wide = innerW >= 620 * scaler.scale(1);
        final wideDock = showSidebar && innerW >= 760 * scaler.scale(1) && availH >= 240;
        final dockW = wideDock ? (innerW * .21).clamp(184.0, 224.0) : 0.0;
        final lanesW = wideDock ? max(220.0, innerW - dockW - AppSpace.sm - 10) : max(200.0, innerW - 10);
        final compactDockH = (!showSidebar || wideDock) ? 0.0 : (availH * .26).clamp(92.0, 118.0);
        final compactFilterH = (showSidebar && !wideDock && p.audioChannels.length > 1) ? max(34.0, scaler.scale(12) * 2.5) : 0.0;
        final lanesAvailH = (!showSidebar || wideDock) ? availH : max(0.0, availH - compactDockH - AppSpace.sm - (compactFilterH > 0 ? compactFilterH + AppSpace.xs : 0));
        final bandBadge = Container(
          key: const ValueKey('band-badge'),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: scheme.primary.withValues(alpha: .14),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: scheme.primary.withValues(alpha: .45)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.groups_outlined, size: 14, color: scheme.primary),
              const SizedBox(width: 4),
              Text(tr('Band'), style: text.labelSmall?.copyWith(color: accentText(context), fontWeight: FontWeight.w700)),
            ],
          ),
        );
        final controls = SizedBox(
          height: controlsH,
          child: wideDock
              ? Row(
                  children: [
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: Row(
                          children: [
                            if (p.isBand) ...[
                              bandBadge,
                              const SizedBox(width: AppSpace.sm),
                            ],
                            Expanded(
                              child: Text(
                                tr('Drag the lanes to move through the song. Shift+drag sets a loop.'),
                                style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: AppSpace.sm),
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  layoutToggle,
                                  const SizedBox(width: 6),
                                  sidebarToggle,
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpace.sm),
                    SizedBox(width: dockW, child: zoom),
                  ],
                )
              : Row(
                  children: [
                    if (p.isBand && wide) ...[
                      bandBadge,
                      const SizedBox(width: AppSpace.sm),
                    ],
                    if (wide) ...[
                      Expanded(
                        child: Text(
                          tr('Drag the lanes to move through the song. Shift+drag sets a loop.'),
                          style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: AppSpace.sm),
                    ],
                    Flexible(
                      flex: wide ? 0 : 1,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              layoutToggle,
                              const SizedBox(width: 6),
                              sidebarToggle,
                              const SizedBox(width: AppSpace.sm),
                              SizedBox(width: 216, child: zoom),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
        );
        final (lanes, _) = _lanes(context, lanesW, lanesAvailH, seconds, names, muted, radius, fontFamily);
        final scrollableLanes = Scrollbar(
          controller: _lanesScroll,
          thumbVisibility: true,
          interactive: true,
          child: SingleChildScrollView(
            key: const ValueKey('timeline-scroll'),
            controller: _lanesScroll,
            primary: false,
            padding: const EdgeInsets.only(right: 10),
            child: lanes,
          ),
        );
        if (!showSidebar) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(AppSpace.lg, AppSpace.md, AppSpace.lg, AppSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                controls,
                const SizedBox(height: AppSpace.sm),
                Expanded(child: scrollableLanes),
              ],
            ),
          );
        }
        final dock = _GuitarChordDock(
          key: const ValueKey('timeline-guitar-dock'),
          clock: clock,
          model: m,
          noteNames: widget.noteNames,
          leftHanded: widget.leftHanded,
          vertical: wideDock,
        );
        if (wideDock) {
          // Keep top controls and right sidebar pinned; the lane section itself scrolls smoothly whenever lanes overflow.
          return Padding(
            padding: const EdgeInsets.fromLTRB(AppSpace.lg, AppSpace.md, AppSpace.lg, AppSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                controls,
                const SizedBox(height: AppSpace.sm),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: scrollableLanes),
                      const SizedBox(width: AppSpace.sm),
                      SizedBox(width: dockW, child: dock),
                    ],
                  ),
                ),
              ],
            ),
          );
        }
        if (lanesAvailH >= 140) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(AppSpace.lg, AppSpace.md, AppSpace.lg, AppSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                controls,
                const SizedBox(height: AppSpace.sm),
                SizedBox(height: compactDockH, child: dock),
                if (compactFilterH > 0) ...[
                  const SizedBox(height: AppSpace.xs),
                  SizedBox(
                    height: compactFilterH,
                    child: _CompactInstrumentBar(model: m, controller: p),
                  ),
                ],
                const SizedBox(height: AppSpace.sm),
                Expanded(child: scrollableLanes),
              ],
            ),
          );
        }
        // Ultra-short narrow window: scroll the whole view so nothing overflows.
        return Scrollbar(
          controller: _lanesScroll,
          thumbVisibility: true,
          interactive: true,
          child: SingleChildScrollView(
            key: const ValueKey('timeline-scroll'),
            controller: _lanesScroll,
            primary: false,
            padding: const EdgeInsets.fromLTRB(AppSpace.lg, AppSpace.md, AppSpace.lg, AppSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                controls,
                const SizedBox(height: AppSpace.sm),
                SizedBox(height: compactDockH, child: dock),
                if (compactFilterH > 0) ...[
                  const SizedBox(height: AppSpace.xs),
                  SizedBox(
                    height: compactFilterH,
                    child: _CompactInstrumentBar(model: m, controller: p),
                  ),
                ],
                const SizedBox(height: AppSpace.sm),
                lanes,
              ],
            ),
          ),
        );
      },
    );
  }

  /// The zoom row's height at the text size.
  static double controlsHeight(TextScaler scaler) => max(40.0, scaler.scale(14) * 2.6);

  /// The heights of the two original lanes in [height]: (chords, solo, fits). Kept for tests.
  static (double, double, bool) laneHeights(double height, TextScaler scaler) {
    final labelH = scaler.scale(14) * 1.6;
    final room = height - labelH * 2 - AppSpace.sm;
    final soloMin = SoloLanePainter.minHeight(scaler);
    final chordsMin = scaler.scale(14) * 1.4 + scaler.scale(12) * 1.6 + 52;
    final fits = room >= soloMin + chordsMin;
    if (!fits) return (chordsMin, soloMin, false);
    // the chords lane up to 42 % (at most 200 px), never taking the solo lane's minimum
    final chordsH = (room * .42).clamp(chordsMin, max(chordsMin, min(200.0, room - soloMin))).toDouble();
    return (chordsH, room - chordsH, true);
  }

  /// Height of one collapsible instrument card header at [scaler].
  static double headerHeight(TextScaler scaler) => max(30.0, scaler.scale(14) * 1.9);

  /// Allocates one uniform body height shared by every open card so cards align evenly
  /// across stacked columns and side-by-side split grids.
  static (double, bool) _uniformLaneHeight(
    double availHeight,
    TextScaler scaler, {
    required int maxCardsInCol,
    required int maxOpenInCol,
    required double maxMinH,
  }) {
    if (maxCardsInCol <= 0) return (0.0, true);
    final headerH = headerHeight(scaler);
    // Each card has header + 2px border (+ 1px divider when open), separated by AppSpace.sm.
    final fixed = (maxCardsInCol - 1) * AppSpace.sm + maxCardsInCol * (headerH + 2) + maxOpenInCol * 1;
    final room = availHeight - fixed;
    if (maxOpenInCol == 0) return (0.0, room >= 0);
    final perOpen = room / maxOpenInCol;
    if (perOpen < maxMinH) {
      return (max(maxMinH, 155.0).floorToDouble(), false);
    }
    final h = maxOpenInCol == 1 ? min(perOpen, 340.0) : perOpen;
    return (h.floorToDouble(), true);
  }

  Widget _melodyEmptyOverlay(BuildContext context, {bool primaryKey = false}) {
    final m = widget.model;
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    if (m.findingMelody) {
      return Center(
        key: primaryKey ? const ValueKey('finding-solo') : null,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: AppSpace.sm),
            Flexible(
              child: Text(
                tr('Finding the solo…'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ],
        ),
      );
    }
    if (m.canFindMelody) {
      return Center(
        child: OutlinedButton.icon(
          key: primaryKey ? const ValueKey('find-solo') : null,
          onPressed: m.busy ? null : () => unawaited(m.findMelody()),
          icon: const Icon(Icons.search, size: 18),
          label: Text(tr('Find the solo')),
        ),
      );
    }
    return Center(
      child: Text(
        key: primaryKey ? const ValueKey('no-solo') : null,
        tr('No solo detected'),
        style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
      ),
    );
  }

  Widget _instrumentCard(
    BuildContext context, {
    required String id,
    required IconData icon,
    required String title,
    required bool open,
    required double laneHeight,
    required double cardWidth,
    required VoidCallback onToggle,
    required Widget Function(double laneWidth) buildBody,
    required ValueChanged<String> onAcceptDrag,
    bool dragAnyAxis = false,
    String? badge,
    Widget? headerTrailing,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final scaler = MediaQuery.textScalerOf(context);
    final h = headerHeight(scaler);
    final r = cornerSizes(context).control;
    final showBadge = badge != null && badge.isNotEmpty && cardWidth >= 240 * scaler.scale(1);
    final dragFeedback = Material(
      elevation: 6,
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(r),
        side: BorderSide(color: scheme.primary, width: 1.5),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpace.md, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.drag_indicator, size: 16, color: scheme.primary),
            const SizedBox(width: AppSpace.xs),
            Icon(icon, size: 15, color: scheme.primary),
            const SizedBox(width: AppSpace.xs),
            Text(title, style: text.labelLarge?.copyWith(color: scheme.onSurface, fontWeight: FontWeight.w700)),
          ],
        ),
      ),
    );
    final dragHandle = Tooltip(
      message: tr('Drag to reorder'),
      child: Draggable<String>(
        key: ValueKey('drag-lane-$id'),
        data: id,
        axis: dragAnyAxis ? null : Axis.vertical,
        feedback: dragFeedback,
        childWhenDragging: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          child: Icon(Icons.drag_indicator, size: 16, color: scheme.primary.withValues(alpha: .45)),
        ),
        child: MouseRegion(
          cursor: SystemMouseCursors.grab,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: Icon(Icons.drag_indicator, size: 16, color: scheme.onSurfaceVariant.withValues(alpha: .7)),
          ),
        ),
      ),
    );

    return DragTarget<String>(
      onWillAcceptWithDetails: (d) => d.data != id,
      onAcceptWithDetails: (d) => onAcceptDrag(d.data),
      builder: (context, candidate, _) {
        final hovered = candidate.isNotEmpty;
        return Material(
          key: ValueKey('card-$id'),
          color: scheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(r),
            side: BorderSide(color: hovered ? scheme.primary : scheme.outlineVariant, width: hovered ? 2 : 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: h,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: AppSpace.xs),
                  child: Row(
                    children: [
                      dragHandle,
                      Expanded(
                        child: Semantics(
                          button: true,
                          expanded: open,
                          label: title,
                          child: InkWell(
                            key: ValueKey('toggle-lane-$id'),
                            onTap: onToggle,
                            borderRadius: BorderRadius.circular(4),
                            child: SizedBox(
                              height: h,
                              child: Row(
                                children: [
                                  Icon(open ? Icons.expand_more : Icons.chevron_right, size: 18, color: scheme.onSurfaceVariant),
                                  const SizedBox(width: AppSpace.xs),
                                  Icon(icon, size: 15, color: open ? scheme.primary : scheme.onSurfaceVariant),
                                  const SizedBox(width: AppSpace.xs),
                                  Expanded(
                                    child: Text(
                                      title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: text.labelLarge?.copyWith(color: open ? scheme.onSurface : scheme.onSurfaceVariant, fontWeight: FontWeight.w600),
                                    ),
                                  ),
                                  if (showBadge) ...[
                                    const SizedBox(width: AppSpace.xs),
                                    Text(
                                      badge,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (headerTrailing != null) ...[
                        const SizedBox(width: AppSpace.xs),
                        headerTrailing,
                      ],
                    ],
                  ),
                ),
              ),
              if (open) ...[
                Divider(height: 1, color: scheme.outlineVariant),
                SizedBox(height: laneHeight, child: buildBody(max(1.0, cardWidth))),
              ],
            ],
          ),
        );
      },
    );
  }

  (Widget, bool) _lanes(BuildContext context, double width, double height, double seconds, List<String> names, TextStyle? muted, double radius, String? fontFamily) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final scaler = MediaQuery.textScalerOf(context);
    final m = widget.model;
    final showChords = m.showChordsLane;
    final showSolo = m.showSoloLane;
    final showNotation = m.showNotationLane;
    final showBass = m.showBassLane;
    final showDrums = m.showDrumsLane;
    final showBeat = m.showBeatLane;
    final bpm = p.effectiveBpm ?? m.shownTempo ?? (p.beats.length >= 2 ? (60.0 / p.beatLength) * p.speed : 0.0);
    final keyBadge = p.soundingKey == null ? null : trf('Key {0}', [keyName(p.soundingKey, widget.noteNames)]);

    Widget scrubbable(double laneWidth, Widget child) => GestureDetector(
      behavior: HitTestBehavior.opaque,
      dragStartBehavior: DragStartBehavior.down,
      onHorizontalDragStart: (d) {
        // Shift+drag: a loop over the chords dragged across (snapped to whole chords)
        if (HardwareKeyboard.instance.isShiftPressed && laneWidth > 0) {
          _loopFrom = TimelineGeometry(laneWidth, seconds, clock.t).timeAt(d.localPosition.dx);
          _loopTo = _loopFrom;
          _dragFrom = null;
          return;
        }
        _loopFrom = _loopTo = null;
        _dragFrom = p.position.value;
        _dragDx = 0;
      },
      onHorizontalDragUpdate: (d) {
        final loopFrom = _loopFrom;
        if (loopFrom != null) {
          final to = _loopTo = TimelineGeometry(laneWidth, seconds, clock.t).timeAt(d.localPosition.dx);
          p.loopPreview = p.snapLoop(loopFrom, to);
          clock.repaint();
          return;
        }
        final from = _dragFrom;
        if (from == null || laneWidth <= 0) return;
        _dragDx += d.delta.dx;
        _seek(from - _dragDx / (laneWidth / seconds));
      },
      onHorizontalDragEnd: (_) {
        _dragFrom = null;
        final from = _loopFrom, to = _loopTo;
        _loopFrom = _loopTo = null;
        if (from != null) {
          // the raw times: setLoopRange snaps them (the preview is already snapped)
          if (to != null && p.loopPreview != null) {
            unawaited(p.setLoopRange(from, to));
          } else {
            p.loopPreview = null;
            clock.repaint();
          }
        }
      },
      onHorizontalDragCancel: () {
        _dragFrom = null;
        if (_loopFrom != null) {
          _loopFrom = _loopTo = null;
          p.loopPreview = null;
          clock.repaint();
        }
      },
      onTapUp: (d) {
        if (laneWidth <= 0) return;
        _seek(TimelineGeometry(laneWidth, seconds, clock.t).timeAt(d.localPosition.dx));
      },
      child: MouseRegion(cursor: SystemMouseCursors.grab, child: child),
    );

    final soloInst = m.soloInstrument;
    final notInst = m.effectiveNotationInstrument;
    final allChannels = p.audioChannels;
    final multiInst = allChannels.length > 1;
    final activeInsts = multiInst ? m.visibleInstruments(allChannels) : const <String>[];
    final notInstLabel = notInst != 'all' ? instrumentDisplayName(notInst) : (multiInst ? tr('All') : null);
    final showNotationHeaderFilter = p.soloInstruments.length > 1;
    final notationBadge = showNotationHeaderFilter ? (keyBadge ?? '') : [?notInstLabel, ?keyBadge].join(' · ');

    IconData iconFor(String inst) => switch (inst) {
      'violin' => Icons.music_note,
      'saxophone' || 'trumpet' || 'flute' => Icons.air,
      'bass' => Icons.waves,
      'drums' => Icons.album_outlined,
      'keys' => Icons.piano_outlined,
      _ => Icons.graphic_eq,
    };
    bool isEmptyFor(String inst) => switch (inst) {
      'violin' => p.violinNotes.isEmpty,
      'bass' => p.bassTab.isEmpty,
      'drums' => p.drums.isEmpty,
      'all' || 'guitar' || 'guitar1' || 'guitar2' || 'guitar3' => p.tabFor(inst).isEmpty,
      _ => p.melodyFor(inst).isEmpty,
    };
    double minHeightFor(String inst) => switch (inst) {
      'violin' => ViolinLanePainter.minHeight(scaler),
      'bass' => BassLanePainter.minHeight(scaler),
      'drums' => DrumsLanePainter.minHeight(scaler),
      'all' || 'guitar' || 'guitar1' || 'guitar2' || 'guitar3' => SoloLanePainter.minHeight(scaler),
      _ => KeysLanePainter.minHeight(scaler),
    };
    final fretStyle = text.labelMedium!.copyWith(fontWeight: FontWeight.w700, fontFeatures: const [FontFeature.tabularFigures()]);
    CustomPainter painterFor(String inst) => switch (inst) {
      'violin' => ViolinLanePainter(
        clock: clock,
        seconds: seconds,
        scheme: scheme,
        radius: 0,
        scaler: scaler,
        fretStyle: fretStyle,
        labelStyle: text.labelSmall!,
        talking: tr('Talking'),
        noteNames: widget.noteNames,
      ),
      'bass' => BassLanePainter(
        clock: clock,
        seconds: seconds,
        scheme: scheme,
        radius: 0,
        scaler: scaler,
        fretStyle: fretStyle,
        labelStyle: text.labelSmall!,
      ),
      'drums' => DrumsLanePainter(
        clock: clock,
        seconds: seconds,
        scheme: scheme,
        radius: 0,
        scaler: scaler,
        labelStyle: text.labelSmall!,
        hatLabel: tr('Hat'),
        snareLabel: tr('Snare'),
        kickLabel: tr('Kick'),
      ),
      'all' || 'guitar' || 'guitar1' || 'guitar2' || 'guitar3' => SoloLanePainter(
        clock: clock,
        seconds: seconds,
        scheme: scheme,
        radius: 0,
        scaler: scaler,
        fretStyle: fretStyle,
        labelStyle: text.labelSmall!,
        talking: tr('Talking'),
        instrument: inst,
      ),
      _ => KeysLanePainter(
        clock: clock,
        seconds: seconds,
        scheme: scheme,
        radius: 0,
        scaler: scaler,
        fretStyle: fretStyle,
        labelStyle: text.labelSmall!,
        noteNames: widget.noteNames,
        instrument: inst,
      ),
    };

    final soloEmpty = isEmptyFor(soloInst);
    final notationEmpty = isEmptyFor(notInst);
    final chordsMin = scaler.scale(14) * 1.4 + scaler.scale(12) * 1.6 + 76;
    final notationMin = NotationLanePainter.minHeight(scaler);
    final bassMin = BassLanePainter.minHeight(scaler);
    final drumsMin = DrumsLanePainter.minHeight(scaler);

    final melodicActive = [for (final i in activeInsts) if (i != 'bass' && i != 'drums') i];
    final showBassCard = p.bassTab.isNotEmpty && (!multiInst || activeInsts.contains('bass'));
    final showDrumsCard = p.drums.isNotEmpty && (!multiInst || activeInsts.contains('drums'));

    ({
      String id,
      IconData icon,
      String title,
      String? badge,
      bool open,
      double minH,
      double weight,
      double? maxH,
      VoidCallback onToggle,
      Widget Function(double laneWidth) buildBody,
    }) buildMelodicSpec(int idx, String inst) {
      final count = p.instrumentCounts[inst];
      final paintKey = idx == 0 ? const ValueKey('timeline-solo') : ValueKey('timeline-inst-$inst');
      final isOpen = showSolo && !_collapsedInstruments.contains(inst);
      return (
        id: 'inst-$inst',
        icon: iconFor(inst),
        title: instrumentDisplayName(inst),
        badge: count != null && count > 0 ? '$count' : null,
        open: isOpen,
        minH: minHeightFor(inst),
        weight: 1.10,
        maxH: 210.0,
        onToggle: () {
          if (!showSolo) {
            _collapsedInstruments.remove(inst);
            m.toggleLane('solo');
          } else {
            setState(() {
              if (!_collapsedInstruments.remove(inst)) {
                _collapsedInstruments.add(inst);
              }
            });
          }
        },
        buildBody: (w) => Stack(
          fit: StackFit.expand,
          children: [
            scrubbable(
              w,
              CustomPaint(
                key: paintKey,
                size: Size.infinite,
                painter: painterFor(inst),
              ),
            ),
            if (isEmptyFor(inst))
              _melodyEmptyOverlay(context, primaryKey: idx == 0)
            else if (widget.showTooltips)
              _EmptyWindowJumpOverlay(
                clock: clock,
                seconds: seconds,
                instrument: inst,
                onJump: _seek,
                onHide: widget.onHideTooltips,
                primaryKey: idx == 0,
              ),
          ],
        ),
      );
    }

    final specs = <({
      String id,
      IconData icon,
      String title,
      String? badge,
      bool open,
      double minH,
      double weight,
      double? maxH,
      VoidCallback onToggle,
      Widget Function(double laneWidth) buildBody,
    })>[
      (
        id: 'chords',
        icon: switch (m.chordDiagramMode) {
          'piano' => Icons.piano_outlined,
          'bass' => Icons.waves,
          _ => Icons.music_note_outlined,
        },
        title: tr('Chords'),
        badge: null,
        open: showChords,
        minH: chordsMin,
        weight: 1.25,
        maxH: 220.0,
        onToggle: () => m.toggleLane('chords'),
        buildBody: (w) => scrubbable(
          w,
          CustomPaint(
            key: const ValueKey('timeline-chords'),
            size: Size.infinite,
            painter: ChordsLanePainter(
              clock: clock,
              seconds: seconds,
              names: names,
              scheme: scheme,
              radius: 0,
              scaler: scaler,
              nameStyle: text.titleSmall!.copyWith(fontWeight: FontWeight.w700),
              labelStyle: text.labelSmall!.copyWith(fontWeight: FontWeight.w600),
              leftHanded: widget.leftHanded,
              fontFamily: fontFamily,
              chordMode: m.chordDiagramMode,
            ),
          ),
        ),
      ),
      (
        id: 'beat',
        icon: Icons.av_timer_rounded,
        title: tr('Beat'),
        badge: null,
        open: showBeat,
        minH: BeatLanePainter.minHeight(scaler),
        weight: 0.72,
        maxH: max(120.0, BeatLanePainter.minHeight(scaler)),
        onToggle: () => m.toggleLane('beat'),
        buildBody: (w) => scrubbable(
          w,
          CustomPaint(
            key: const ValueKey('timeline-beat'),
            size: Size.infinite,
            painter: BeatLanePainter(
              clock: clock,
              seconds: seconds,
              scheme: scheme,
              radius: 0,
              scaler: scaler,
              labelStyle: text.labelSmall!,
              barLabel: tr('Bar'),
              legendDownbeat: tr('1 Bar start'),
              legendBeat: beatLegendLabel(p.beatsPerBar),
              legendOffbeat: tr('& Off-beat'),
              noBeatsLabel: tr('No beats detected'),
            ),
          ),
        ),
      ),
      if (!multiInst)
        (
          id: 'solo',
          icon: iconFor(soloInst),
          title: tr('Solo'),
          badge: soloInst != 'all' ? instrumentDisplayName(soloInst) : null,
          open: showSolo,
          minH: minHeightFor(soloInst),
          weight: 1.15,
          maxH: null,
          onToggle: () => m.toggleLane('solo'),
          buildBody: (w) => Stack(
            fit: StackFit.expand,
            children: [
              scrubbable(
                w,
                CustomPaint(
                  key: const ValueKey('timeline-solo'),
                  size: Size.infinite,
                  painter: painterFor(soloInst),
                ),
              ),
              if (soloEmpty)
                _melodyEmptyOverlay(context, primaryKey: true)
              else if (soloInst != 'all' && widget.showTooltips)
                _EmptyWindowJumpOverlay(
                  clock: clock,
                  seconds: seconds,
                  instrument: soloInst,
                  onJump: _seek,
                  onHide: widget.onHideTooltips,
                ),
            ],
          ),
        )
      else
        for (var idx = 0; idx < melodicActive.length; idx++) buildMelodicSpec(idx, melodicActive[idx]),
      (
        id: 'notation',
        icon: Icons.queue_music,
        title: tr('Notation'),
        badge: notationBadge.isEmpty ? null : notationBadge,
        open: showNotation,
        minH: notationMin,
        weight: 1.15,
        maxH: multiInst ? 190.0 : null,
        onToggle: () => m.toggleLane('notation'),
        buildBody: (w) => Stack(
          fit: StackFit.expand,
          children: [
            scrubbable(
              w,
              CustomPaint(
                key: const ValueKey('timeline-notation'),
                size: Size.infinite,
                painter: NotationLanePainter(
                  clock: clock,
                  seconds: seconds,
                  scheme: scheme,
                  radius: 0,
                  scaler: scaler,
                  labelStyle: text.labelSmall!,
                  talking: tr('Talking'),
                  instrument: notInst,
                ),
              ),
            ),
            if (!showSolo && notationEmpty) _melodyEmptyOverlay(context, primaryKey: true),
          ],
        ),
      ),
      (
        id: 'griffe',
        icon: Icons.grid_on_rounded,
        title: tr('Guitar Griffe'),
        badge: (m.sheet?.capo ?? 0) > 0 ? 'Capo ${m.sheet!.capo}' : null,
        open: m.showGriffeLane,
        minH: GriffeLanePainter.minHeight(scaler),
        weight: 1.25,
        maxH: multiInst ? 195.0 : null,
        onToggle: () => m.toggleLane('griffe'),
        buildBody: (w) => scrubbable(
          w,
          CustomPaint(
            key: const ValueKey('timeline-griffe'),
            size: Size.infinite,
            painter: GriffeLanePainter(
              clock: clock,
              seconds: seconds,
              scheme: scheme,
              radius: 6.0,
              scaler: scaler,
              labelStyle: text.labelSmall!,
              noteNames: widget.noteNames,
              leftHanded: _griffeLeftOverride ?? widget.leftHanded,
              preferOpen: m.griffePreferOpen,
              capo: m.sheet?.capo ?? 0,
            ),
          ),
        ),
      ),
      if (showBassCard)
        (
          id: 'bass',
          icon: Icons.waves,
          title: tr('Bass'),
          badge: multiInst && (p.instrumentCounts['bass'] ?? 0) > 0 ? '${p.instrumentCounts['bass']}' : null,
          open: showBass,
          minH: bassMin,
          weight: 0.95,
          maxH: 150.0,
          onToggle: () => m.toggleLane('bass'),
          buildBody: (w) => Stack(
            fit: StackFit.expand,
            children: [
              scrubbable(
                w,
                CustomPaint(
                  key: const ValueKey('timeline-bass'),
                  size: Size.infinite,
                  painter: BassLanePainter(
                    clock: clock,
                    seconds: seconds,
                    scheme: scheme,
                    radius: 0,
                    scaler: scaler,
                    fretStyle: text.labelMedium!.copyWith(fontWeight: FontWeight.w700, fontFeatures: const [FontFeature.tabularFigures()]),
                    labelStyle: text.labelSmall!,
                  ),
                ),
              ),
              if (multiInst && widget.showTooltips)
                _EmptyWindowJumpOverlay(
                  clock: clock,
                  seconds: seconds,
                  instrument: 'bass',
                  onJump: _seek,
                  onHide: widget.onHideTooltips,
                  primaryKey: melodicActive.isEmpty,
                ),
            ],
          ),
        ),
      if (showDrumsCard)
        (
          id: 'drums',
          icon: Icons.album_outlined,
          title: tr('Drums'),
          badge: multiInst && (p.instrumentCounts['drums'] ?? 0) > 0 ? '${p.instrumentCounts['drums']}' : null,
          open: showDrums,
          minH: drumsMin,
          weight: 0.75,
          maxH: 120.0,
          onToggle: () => m.toggleLane('drums'),
          buildBody: (w) => scrubbable(
            w,
            CustomPaint(
              key: const ValueKey('timeline-drums'),
              size: Size.infinite,
              painter: DrumsLanePainter(
                clock: clock,
                seconds: seconds,
                scheme: scheme,
                radius: 0,
                scaler: scaler,
                labelStyle: text.labelSmall!,
                hatLabel: tr('Hat'),
                snareLabel: tr('Snare'),
                kickLabel: tr('Kick'),
              ),
            ),
          ),
        ),
    ];

    // Apply persisted user drag-and-drop lane order while preserving default relative order for new lanes.
    if (m.laneOrder.isNotEmpty) {
      final orderIndex = {for (var i = 0; i < m.laneOrder.length; i++) m.laneOrder[i]: i};
      final origIndex = {for (var i = 0; i < specs.length; i++) specs[i].id: i};
      specs.sort((a, b) {
        final ia = orderIndex[a.id];
        final ib = orderIndex[b.id];
        if (ia != null && ib != null) return ia.compareTo(ib);
        if (ia != null) return -1;
        if (ib != null) return 1;
        return origIndex[a.id]!.compareTo(origIndex[b.id]!);
      });
    }
    final visibleIds = [for (final s in specs) s.id];
    final split = m.timelineSplit && width >= 640 * scaler.scale(1) && specs.length >= 2;

    Widget buildColumn(List<int> indices, double colWidth, List<double> heights) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var j = 0; j < indices.length; j++) ...[
          if (j > 0) const SizedBox(height: AppSpace.sm),
          _instrumentCard(
            context,
            id: specs[indices[j]].id,
            icon: specs[indices[j]].icon,
            title: specs[indices[j]].title,
            badge: specs[indices[j]].badge,
            open: specs[indices[j]].open,
            laneHeight: heights[j],
            cardWidth: colWidth,
            onToggle: specs[indices[j]].onToggle,
            buildBody: specs[indices[j]].buildBody,
            dragAnyAxis: split,
            onAcceptDrag: (fromId) => m.reorderLanes(fromId, specs[indices[j]].id, visibleIds),
            headerTrailing: specs[indices[j]].id == 'chords'
                ? _ChordModeMiniToggle(
                    key: const ValueKey('chords-lane-mode'),
                    keyPrefix: 'chords-lane-mode',
                    mode: m.chordDiagramMode,
                    onChanged: m.setChordDiagramMode,
                  )
                : (specs[indices[j]].id == 'notation' && showNotationHeaderFilter
                      ? _NotationInstrumentToggle(
                          key: const ValueKey('notation-lane-filter'),
                          instruments: p.soloInstruments,
                          selected: m.notationInstrument,
                          effective: notInst,
                          availableWidth: colWidth,
                          onChanged: m.setNotationInstrument,
                        )
                      : (specs[indices[j]].id == 'griffe'
                            ? GriffeLaneHeaderTrailing(
                                preferOpen: m.griffePreferOpen,
                                capo: m.sheet?.capo ?? 0,
                                leftHanded: _griffeLeftOverride ?? widget.leftHanded,
                                onToggleVoicing: m.toggleGriffePreferOpen,
                                onToggleLeftHanded: () => setState(() {
                                  _griffeLeftOverride = !(_griffeLeftOverride ?? widget.leftHanded);
                                }),
                              )
                            : (specs[indices[j]].id == 'beat'
                                  ? BeatLaneHeaderTrailing(
                                      clock: clock,
                                      bpm: bpm,
                                      availableWidth: colWidth,
                                      timeSignature: m.effectiveTimeSignature,
                                      detectedTimeSignature: m.detectedTimeSignature,
                                      isTimeSignatureOverride: m.practiceState.timeSignature != null,
                                      onTimeSignatureChanged: m.setTimeSignature,
                                      onExtractRhythm: m.currentId == null ? null : () => m.extractRhythmFromCurrentSong(),
                                    )
                                  : null))),
          ),
        ],
      ],
    );

    final openMinH = [for (final s in specs) if (s.open) s.minH].fold(0.0, max);

    if (split) {
      // Balance open cards across both columns first and tuck collapsed cards beneath so open rows align flush.
      final openIds = [for (var i = 0; i < specs.length; i++) if (specs[i].open) i];
      final closedIds = [for (var i = 0; i < specs.length; i++) if (!specs[i].open) i];
      final openCut = (openIds.length / 2).ceil();
      final leftIdx = <int>[
        ...openIds.take(openCut),
        for (var k = 0; k < closedIds.length; k++)
          if (k.isOdd) closedIds[k],
      ];
      final rightIdx = <int>[
        ...openIds.skip(openCut),
        for (var k = 0; k < closedIds.length; k++)
          if (k.isEven) closedIds[k],
      ];
      final colWidth = (width - AppSpace.sm) / 2;
      final leftOpen = leftIdx.where((i) => specs[i].open).length;
      final rightOpen = rightIdx.where((i) => specs[i].open).length;
      final (cardH, fits) = _uniformLaneHeight(
        height,
        scaler,
        maxCardsInCol: max(leftIdx.length, rightIdx.length),
        maxOpenInCol: max(leftOpen, rightOpen),
        maxMinH: openMinH,
      );
      final leftH = [for (final i in leftIdx) specs[i].open ? cardH : 0.0];
      final rightH = [for (final i in rightIdx) specs[i].open ? cardH : 0.0];
      final row = Row(
        key: const ValueKey('timeline-lanes'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: buildColumn(leftIdx, colWidth, leftH)),
          const SizedBox(width: AppSpace.sm),
          Expanded(child: buildColumn(rightIdx, colWidth, rightH)),
        ],
      );
      return (row, fits);
    }

    final allIdx = [for (var i = 0; i < specs.length; i++) i];
    final openCount = specs.where((s) => s.open).length;
    final (cardH, fits) = _uniformLaneHeight(
      height,
      scaler,
      maxCardsInCol: specs.length,
      maxOpenInCol: openCount,
      maxMinH: openMinH,
    );
    final heights = [for (final s in specs) s.open ? cardH : 0.0];
    return (
      KeyedSubtree(key: const ValueKey('timeline-lanes'), child: buildColumn(allIdx, width, heights)),
      fits,
    );
  }
}

/// Text painters made once per painter and reused every frame.
class _Texts {
  _Texts(this.scaler);
  final TextScaler scaler;
  final _cache = <(String, TextStyle, double), TextPainter>{};

  TextPainter get(String s, TextStyle style, {double maxWidth = double.infinity}) {
    // whole pixels: a block's width wobbles by rounding from frame to frame
    final w = maxWidth.isFinite ? max(0.0, maxWidth.floorToDouble()) : maxWidth;
    if (_cache.length > 400) {
      for (final tp in _cache.values) {
        tp.dispose();
      }
      _cache.clear();
    }
    return _get(s, style, w);
  }

  TextPainter _get(String s, TextStyle style, double maxWidth) => _cache.putIfAbsent(
    (s, style, maxWidth),
    () => TextPainter(
      text: TextSpan(text: s, style: style),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: maxWidth),
  );
}

/// Bar lines, beat ticks and the A–B loop: the same in every lane.
void paintTimelineGrid(Canvas canvas, Size size, TimelineGeometry g, PracticeController p, ColorScheme scheme, {double top = 0}) {
  // a loop being dragged (Shift+drag) shows where it will be
  final a = p.loopPreview?.$1 ?? p.loopA, b = p.loopPreview?.$2 ?? p.loopB;
  if (a != null) {
    final x1 = g.xOf(a), x2 = b == null ? x1 + 3 : g.xOf(b);
    canvas.drawRect(Rect.fromLTRB(x1, top, x2, size.height), Paint()..color = scheme.tertiary.withValues(alpha: .14));
    final edge = Paint()
      ..color = scheme.tertiary
      ..strokeWidth = 2;
    canvas.drawLine(Offset(x1, top), Offset(x1, size.height), edge);
    if (b != null) canvas.drawLine(Offset(x2, top), Offset(x2, size.height), edge);
  }
  final beats = p.beats;
  if (beats.isEmpty) return;
  final first = max(0, p.beatAt(g.from));
  final bar = Paint()
    ..color = scheme.outlineVariant
    ..strokeWidth = 1.5;
  final tick = Paint()
    ..color = scheme.outlineVariant.withValues(alpha: .55)
    ..strokeWidth = 1;
  for (var i = first; i < beats.length && beats[i] <= g.to; i++) {
    final x = g.xOf(beats[i]);
    if (p.isDownbeat(i)) {
      canvas.drawLine(Offset(x, top), Offset(x, size.height), bar);
    } else {
      // beat ticks at the top and bottom edge
      canvas.drawLine(Offset(x, top), Offset(x, top + 6), tick);
      canvas.drawLine(Offset(x, size.height - 6), Offset(x, size.height), tick);
    }
  }
}

void paintPlayLine(Canvas canvas, Size size, TimelineGeometry g, ColorScheme scheme, {bool head = false}) {
  final x = g.playX;
  canvas.drawLine(
    Offset(x, 0),
    Offset(x, size.height),
    Paint()
      ..color = scheme.onSurface
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round,
  );
  if (head) {
    canvas.drawPath(
      Path()
        ..moveTo(x - 7, 0)
        ..lineTo(x + 7, 0)
        ..lineTo(x, 9)
        ..close(),
      Paint()..color = scheme.onSurface,
    );
  }
}

/// The chords lane: a ruler with the section labels on top, the chord blocks below.
class ChordsLanePainter extends CustomPainter {
  ChordsLanePainter({
    required this.clock,
    required this.seconds,
    required this.names,
    required this.scheme,
    required this.radius,
    required this.scaler,
    required this.nameStyle,
    required this.labelStyle,
    this.leftHanded = false,
    this.fontFamily,
    this.chordMode = 'guitar',
  }) : _texts = _Texts(scaler),
       super(repaint: clock);

  final TimelineClock clock;
  final double seconds;
  final List<String> names;
  final ColorScheme scheme;
  final double radius;
  final TextScaler scaler;
  final TextStyle nameStyle, labelStyle;
  final bool leftHanded;
  final String? fontFamily;
  final String chordMode;
  final _Texts _texts;
  final _diagrams = <(Chord, bool, bool), ChordDiagramPainter?>{};
  final _pianoDiagrams = <(Chord, bool), PianoChordPainter>{};
  final _bassDiagrams = <(Chord, bool, bool), BassChordPainter>{};

  PracticeController get p => clock.p;

  /// The chord highlighted (under the play line), -1 before the first.
  int get current => p.indexAt(clock.highlight);

  /// The chord that pulses: the next one, in the last beat before the change (null: none).
  ({int index, double amount})? get pulse {
    final i = current, n = i + 1;
    if (n >= p.timeline.length || p.timeline[n].chord == null) return null;
    final until = p.timeline[n].start - clock.highlight;
    final beat = p.beatLength;
    if (until <= 0 || until > beat) return null;
    // a steady mark in reduced motion; else two soft pulses in the beat
    if (clock.reduced) return (index: n, amount: 1);
    return (index: n, amount: .5 - .5 * cos(2 * pi * 2 * (1 - until / beat)));
  }

  double rulerHeight() => scaler.scale(labelStyle.fontSize ?? 11) * 1.5 + 6;

  PianoChordPainter _pianoDiagram(Chord c, bool lit) => _pianoDiagrams.putIfAbsent((c, lit), () {
    // When painted over an active primary-colored block, highlight active keys in crisp inverse contrast.
    final effectiveScheme = lit
        ? scheme.copyWith(primary: scheme.onPrimary, onPrimary: scheme.primary)
        : scheme;
    return PianoChordPainter(
      keys: pianoKeysForChord(c),
      rootPitchClass: c.root.pitchClass,
      scheme: effectiveScheme,
      highlight: lit,
    );
  });

  BassChordPainter _bassDiagram(Chord c, bool lit, bool showFingers) => _bassDiagrams.putIfAbsent(
    (c, lit, showFingers),
    () => BassChordPainter(
      shape: bassShapeForChord(c),
      rootPitchClass: c.root.pitchClass,
      scheme: scheme,
      leftHanded: leftHanded,
      showFingers: showFingers,
      highlight: lit,
      inverse: lit,
      fontFamily: fontFamily,
    ),
  );

  ChordDiagramPainter? _diagram(Chord c, bool lit, bool showFingers) => _diagrams.putIfAbsent((c, lit, showFingers), () {
    final shape = GuitarShapes.shapeFor(c);
    if (shape == null) return null;
    final colors = lit
        ? ChordDiagramColors(
            grid: scheme.onPrimary.withValues(alpha: .72),
            dot: scheme.onPrimary,
            onDot: scheme.primary,
            muted: scheme.onPrimary.withValues(alpha: .8),
            label: scheme.onPrimary,
            root: scheme.onPrimary,
          )
        : ChordDiagramColors(
            grid: scheme.onSurface.withValues(alpha: .58),
            dot: scheme.onSurface,
            onDot: scheme.surface,
            muted: scheme.onSurfaceVariant,
            label: scheme.onSurfaceVariant,
            root: scheme.primary,
          );
    return ChordDiagramPainter(shape: shape, colors: colors, root: c.root.pitchClass, leftHanded: leftHanded, showFingers: showFingers, fontFamily: fontFamily);
  });

  @override
  void paint(Canvas canvas, Size size) {
    final g = TimelineGeometry(size.width, seconds, clock.t);
    final all = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.drawRRect(all, Paint()..color = scheme.surfaceContainerLow);
    canvas.save();
    canvas.clipRRect(all);
    final ruler = rulerHeight();
    // section labels (sheet sections, detected solos) on the ruler
    for (final s in p.spans) {
      final x1 = g.xOf(s.start), x2 = g.xOf(s.end);
      if (x2 < 0 || x1 > size.width) continue;
      final band = Rect.fromLTRB(x1, 2, x2, ruler - 2);
      canvas.drawRRect(RRect.fromRectAndRadius(band.deflate(1), Radius.circular(min(radius, 4))), Paint()..color = (s.solo ? scheme.primary : scheme.secondary).withValues(alpha: s.solo ? .22 : .14));
      final tp = _texts.get(s.label, labelStyle.copyWith(color: s.solo ? scheme.primary : scheme.onSurfaceVariant), maxWidth: max(0, band.width - 8));
      // the label stays readable at the left edge while its section runs
      final lx = max(band.left + 4, min(4.0, band.right - tp.width - 4));
      tp.paint(canvas, Offset(lx, band.center.dy - tp.height / 2));
    }
    paintTimelineGrid(canvas, size, g, p, scheme, top: ruler);
    final cur = current;
    final pul = pulse;
    final blockTop = ruler + 4, blockBottom = size.height - 6;
    for (var i = 0; i < p.timeline.length; i++) {
      final c = p.timeline[i];
      final x1 = g.xOf(c.start), x2 = g.xOf(c.end);
      if (x2 < -10 || x1 > size.width + 10) continue;
      final block = Rect.fromLTRB(x1 + 2, blockTop, x2 - 2, blockBottom);
      if (block.width <= 0 || c.chord == null) continue;
      final now = i == cur;
      final past = c.end <= clock.highlight;
      final rr = RRect.fromRectAndRadius(block, Radius.circular(min(radius, 8)));
      canvas.drawRRect(rr, Paint()..color = now ? scheme.primary : (past ? scheme.surfaceContainerHigh.withValues(alpha: .6) : scheme.surfaceContainerHighest));
      if (!now) {
        final pulsing = pul != null && pul.index == i;
        canvas.drawRRect(
          rr,
          Paint()
            ..style = PaintingStyle.stroke
            ..color = pulsing ? Color.lerp(scheme.outlineVariant, scheme.primary, .45 + .55 * pul.amount)! : scheme.outlineVariant
            ..strokeWidth = pulsing ? 1.5 + 1.5 * pul.amount : 1,
        );
      }
      if (block.width < 20) continue;
      final tp = _texts.get(names[i], nameStyle.copyWith(color: now ? scheme.onPrimary : (past ? scheme.onSurfaceVariant : scheme.onSurface)), maxWidth: max(0, block.width - 12));
      final lx = max(block.left + 6, min(6.0, block.right - tp.width - 6));
      final availBelow = block.height - tp.height - 10;
      final isPiano = chordMode == 'piano';
      final isBass = chordMode == 'bass';
      if (availBelow >= 34) {
        // Vertical layout: chord name above a clear guitar, piano, or 4-string bass diagram.
        tp.paint(canvas, Offset(lx, block.top + 4));
        if (isPiano) {
          final dw = min(block.width - 10, min(availBelow * 2.25, 118.0));
          final dh = min(availBelow, dw * 0.48);
          if (dw >= 44 && dh >= 22) {
            final pd = _pianoDiagram(c.chord!, now);
            final dx = max(block.left + 5, min(6.0, block.right - dw - 5));
            canvas.save();
            canvas.translate(dx, block.top + tp.height + 6 + (availBelow - dh) / 2);
            pd.paint(canvas, Size(dw, dh));
            canvas.restore();
          }
        } else if (isBass) {
          final dw = min(min(availBelow / 1.08, 136.0), block.width - 10);
          final dh = min(availBelow, dw * 1.08);
          if (dw >= 22 && dh >= 26) {
            final bd = _bassDiagram(c.chord!, now, dw >= 38);
            final dx = max(block.left + 5, min(6.0, block.right - dw - 5));
            canvas.save();
            canvas.translate(dx, block.top + tp.height + 6 + (availBelow - dh) / 2);
            bd.paint(canvas, Size(dw, dh));
            canvas.restore();
          }
        } else {
          final dw = min(min(availBelow / 1.15, 148.0), block.width - 10);
          final dh = min(availBelow, dw * 1.15);
          if (dw >= 24 && dh >= 28) {
            final d = _diagram(c.chord!, now, dw >= 40);
            if (d != null) {
              final dx = max(block.left + 5, min(6.0, block.right - dw - 5));
              canvas.save();
              canvas.translate(dx, block.top + tp.height + 6 + (availBelow - dh) / 2);
              d.paint(canvas, Size(dw, dh));
              canvas.restore();
            }
          }
        }
      } else {
        // Compact block: chord name on the left and mini guitar, piano, or bass diagram beside it.
        tp.paint(canvas, Offset(lx, block.center.dy - tp.height / 2));
        final dh = block.height - 6;
        final rightRoom = block.right - (lx + tp.width + 6) - 4;
        if (isPiano) {
          final dw = min(rightRoom, dh * 2.2);
          if (dh >= 20 && dw >= 42) {
            final pd = _pianoDiagram(c.chord!, now);
            canvas.save();
            canvas.translate(lx + tp.width + 6, block.top + 3);
            pd.paint(canvas, Size(dw, dh));
            canvas.restore();
          }
        } else if (isBass) {
          final dw = dh / 1.08;
          if (dh >= 22 && rightRoom >= dw && dw >= 18) {
            final bd = _bassDiagram(c.chord!, now, dw >= 38);
            canvas.save();
            canvas.translate(lx + tp.width + 6, block.top + 3);
            bd.paint(canvas, Size(dw, dh));
            canvas.restore();
          }
        } else {
          final dw = dh / 1.15;
          if (dh >= 24 && rightRoom >= dw && dw >= 20) {
            final d = _diagram(c.chord!, now, dw >= 40);
            if (d != null) {
              canvas.save();
              canvas.translate(lx + tp.width + 6, block.top + 3);
              d.paint(canvas, Size(dw, dh));
              canvas.restore();
            }
          }
        }
      }
    }
    canvas.restore();
    paintPlayLine(canvas, size, g, scheme, head: true);
  }

  // made again only when the page rebuilds (play/pause, zoom, options): every frame repaints
  // through [clock] without a new painter
  @override
  bool shouldRepaint(ChordsLanePainter old) => true;
}

/// The solo lane: six strings (high e on top), the melody as fret chips with sustain bars.
class SoloLanePainter extends CustomPainter {
  SoloLanePainter({
    required this.clock,
    required this.seconds,
    required this.scheme,
    required this.radius,
    required this.scaler,
    required this.fretStyle,
    required this.labelStyle,
    required this.talking,
    this.instrument = 'all',
  }) : _texts = _Texts(scaler),
       super(repaint: clock);

  final TimelineClock clock;
  final double seconds;
  final ColorScheme scheme;
  final double radius;
  final TextScaler scaler;
  final TextStyle fretStyle, labelStyle;
  final String talking;
  final String instrument;
  final _Texts _texts;

  PracticeController get p => clock.p;

  /// The note lit (sounding under the play line), -1 when none.
  int get current => instrument == 'all' ? p.noteAt(clock.highlight) : p.tabNoteAt(p.tabFor(instrument), p.inTalkFor(instrument), clock.highlight);

  static const _labels = ['E', 'A', 'D', 'G', 'B', 'e'];

  /// The lane's least height: six strings whose chips have room at the text size.
  static double minHeight(TextScaler scaler) {
    final chip = chipText(scaler);
    return 5 * chip * 1.1 + 2 * (chip / 2 + 4);
  }

  /// A fret chip's height at the text size (labelMedium, about 12 px).
  static double chipText(TextScaler scaler, [double size = 12]) => scaler.scale(size) * 1.45;

  /// The chip's height in a lane of [size].
  double chipHeight(Size size) {
    final pad = _pad(size);
    return min((size.height - 2 * pad) / 5 * .92, chipText(scaler, fretStyle.fontSize ?? 12));
  }

  /// Room above the top and under the bottom string: half a chip and a little more.
  double _pad(Size size) => max(max(AppSpace.sm, size.height * .06), chipText(scaler, fretStyle.fontSize ?? 12) / 2 + 3);
  double stringY(int string, Size size) {
    final pad = _pad(size);
    final gap = (size.height - 2 * pad) / 5;
    return pad + (5 - string) * gap;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final g = TimelineGeometry(size.width, seconds, clock.t);
    final all = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.drawRRect(all, Paint()..color = scheme.surfaceContainerLow);
    canvas.save();
    canvas.clipRRect(all);
    // solo sections shaded, talking marked
    for (final s in p.solos) {
      if (instrument != 'all' && s.instrument != null && s.instrument != instrument) continue;
      final x1 = g.xOf(s.start), x2 = g.xOf(s.end);
      if (x2 < 0 || x1 > size.width) continue;
      canvas.drawRect(Rect.fromLTRB(x1, 0, x2, size.height), Paint()..color = scheme.primary.withValues(alpha: .09));
    }
    final names = [for (var s = 0; s < 6; s++) _texts.get(_labels[s], labelStyle.copyWith(color: scheme.onSurfaceVariant))];
    final gutter = names.map((t) => t.width).reduce(max) + 10;
    for (final s in p.talks) {
      final x1 = g.xOf(s.start), x2 = g.xOf(s.end);
      if (x2 < 0 || x1 > size.width) continue;
      canvas.drawRect(Rect.fromLTRB(x1, 0, x2, size.height), Paint()..color = scheme.onSurfaceVariant.withValues(alpha: .08));
      final tp = _texts.get(
        talking,
        labelStyle.copyWith(color: scheme.onSurfaceVariant, fontStyle: FontStyle.italic),
        maxWidth: max(0, x2 - x1 - 8),
      );
      // readable right of the string names while its section runs
      tp.paint(canvas, Offset(max(x1 + 4, min(gutter + 4, x2 - tp.width - 4)), 2));
    }
    paintTimelineGrid(canvas, size, g, p, scheme);
    // the strings
    final line = Paint()
      ..color = scheme.onSurfaceVariant.withValues(alpha: .45)
      ..strokeWidth = 1;
    for (var s = 0; s < 6; s++) {
      final y = stringY(s, size);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), line..strokeWidth = 1 + (5 - s) * .15);
    }
    final pad = _pad(size);
    final gap = (size.height - 2 * pad) / 5;
    final chipH = min(gap * .92, chipText(scaler, fretStyle.fontSize ?? 12));
    final lit = current;
    final tab = p.tabFor(instrument);
    final talkingFlags = p.inTalkFor(instrument);
    // from the first note that can still reach into view (notes are sorted by start)
    var i = firstNoteFrom(tab, g.from - 30);
    for (; i < tab.length && tab[i].start <= g.to; i++) {
      final n = tab[i];
      if (!n.isPlayable) continue;
      final x1 = g.xOf(n.start), x2 = g.xOf(n.end);
      if (x2 < -40) continue;
      final y = stringY(n.string, size);
      final on = i == lit;
      final past = n.end <= clock.highlight;
      // a note while someone talks: dimmed
      final talk = i < talkingFlags.length && talkingFlags[i];
      // the sustain bar
      if (x2 - x1 > chipH) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTRB(x1, y - chipH * .18, x2, y + chipH * .18), Radius.circular(chipH * .18)),
          Paint()..color = scheme.primary.withValues(alpha: on ? .7 : (talk ? .12 : (past ? .18 : .35))),
        );
      }
      final tp = _texts.get(
        '${n.fret}',
        fretStyle.copyWith(color: on ? scheme.onPrimary : (talk ? scheme.onSurfaceVariant.withValues(alpha: .55) : (past ? scheme.onSurfaceVariant : scheme.onSurface))),
      );
      final w = max(chipH, tp.width + 8);
      final chip = RRect.fromRectAndRadius(Rect.fromLTWH(x1 - w / 2, y - chipH / 2, w, chipH), Radius.circular(min(radius, chipH / 2)));
      canvas.drawRRect(chip, Paint()..color = on ? scheme.primary : (talk ? talkChip(scheme) : (past ? scheme.surfaceContainerHigh : scheme.surfaceContainerHighest)));
      canvas.drawRRect(
        chip,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = on ? scheme.primary : scheme.outline.withValues(alpha: talk ? .25 : (past ? .4 : .8)),
      );
      tp.paint(canvas, Offset(x1 - tp.width / 2, y - tp.height / 2));
    }
    // the string names at the left edge, on the lane's colour
    canvas.drawRect(Rect.fromLTWH(0, 0, gutter, size.height), Paint()..color = scheme.surfaceContainerLow.withValues(alpha: .9));
    for (var s = 0; s < 6; s++) {
      names[s].paint(canvas, Offset(5, stringY(s, size) - names[s].height / 2));
    }
    canvas.restore();
    paintPlayLine(canvas, size, g, scheme);
  }

  /// A chip's fill while someone talks.
  static Color talkChip(ColorScheme scheme) => scheme.surfaceContainerHighest.withValues(alpha: .4);

  @override
  bool shouldRepaint(SoloLanePainter old) => true;
}

/// First index in sorted [tab] with `start >= t`.
int firstNoteFrom(List<TabNote> tab, double t) {
  var lo = 0, hi = tab.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (tab[mid].start < t) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

/// Live guitar chord dock & right-side filter column for Timeline: shows the current chord
/// as a crisp guitar fingering diagram, the next chord inside a live countdown ring, and
/// right-column Instrument, Notation transcript, and Timeline visibility filters (default: All),
/// synced to [clock] without rebuilding the lanes per frame.
class _GuitarChordDock extends StatefulWidget {
  const _GuitarChordDock({
    super.key,
    required this.clock,
    required this.model,
    required this.noteNames,
    required this.leftHanded,
    required this.vertical,
  });

  final TimelineClock clock;
  final ChordsModel model;
  final NoteNaming noteNames;
  final bool leftHanded;
  final bool vertical;

  @override
  State<_GuitarChordDock> createState() => _GuitarChordDockState();
}

class _GuitarChordDockState extends State<_GuitarChordDock> with SingleTickerProviderStateMixin {
  late final AnimationController _flash = AnimationController(vsync: this, duration: const Duration(milliseconds: 380));
  int _curIdx = -2;
  int _nextIdx = -1;
  int _beatsLeft = 0;

  @override
  void initState() {
    super.initState();
    widget.clock.addListener(_onTick);
    _sync(animate: false);
  }

  @override
  void didUpdateWidget(_GuitarChordDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.clock != widget.clock) {
      oldWidget.clock.removeListener(_onTick);
      widget.clock.addListener(_onTick);
      _curIdx = -2;
      _sync(animate: false);
    }
  }

  @override
  void dispose() {
    widget.clock.removeListener(_onTick);
    _flash.dispose();
    super.dispose();
  }

  (int, int, int) _snapshot() {
    final p = widget.clock.p;
    final t = widget.clock.highlight;
    final i = p.indexAt(t);
    final n = i + 1 < p.timeline.length ? i + 1 : -1;
    final beatsLeft = n < 0 ? 0 : (max(0.0, p.timeline[n].start - t) / max(.05, p.beatLength)).ceil();
    return (i, n, beatsLeft);
  }

  void _sync({required bool animate}) {
    final (i, n, beatsLeft) = _snapshot();
    if (i == _curIdx && n == _nextIdx && beatsLeft == _beatsLeft) return;
    final chordChanged = i != _curIdx && _curIdx != -2;
    _curIdx = i;
    _nextIdx = n;
    _beatsLeft = beatsLeft;
    if (animate && chordChanged && !widget.clock.reduced && widget.clock.p.playing) {
      _flash.forward(from: 0);
    }
    if (mounted) setState(() {});
  }

  void _onTick() => _sync(animate: true);

  String _fretReadout(Chord chord) {
    final shape = GuitarShapes.shapeFor(chord);
    if (shape == null) return '';
    final order = widget.leftHanded ? const [5, 4, 3, 2, 1, 0] : const [0, 1, 2, 3, 4, 5];
    return [for (final s in order) shape.frets[s] < 0 ? '×' : '${shape.frets[s]}'].join(' ');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final r = cornerSizes(context).control;
    final p = widget.clock.p;
    final cur = _curIdx >= 0 && _curIdx < p.timeline.length ? p.timeline[_curIdx] : null;
    final next = _nextIdx >= 0 && _nextIdx < p.timeline.length ? p.timeline[_nextIdx] : null;
    final reduced = widget.clock.reduced;

    final isPiano = widget.model.chordDiagramMode == 'piano';
    final isBass = widget.model.chordDiagramMode == 'bass';

    Widget currentDiagram(double width) => AnimatedBuilder(
      animation: _flash,
      builder: (context, child) {
        final glow = reduced ? 0.0 : (1 - Curves.easeOut.transform(_flash.value)) * (_flash.isAnimating ? 1 : 0);
        return Container(
          key: const ValueKey('timeline-guitar-current'),
          padding: const EdgeInsets.symmetric(horizontal: AppSpace.sm, vertical: AppSpace.xs),
          decoration: BoxDecoration(
            color: Color.lerp(scheme.surfaceContainerHigh.withValues(alpha: .45), scheme.primary.withValues(alpha: .22), glow),
            borderRadius: BorderRadius.circular(max(6.0, r - 2)),
            border: Border.all(color: Color.lerp(scheme.outlineVariant, scheme.primary, max(glow, cur?.chord == null ? 0 : .45))!, width: 1.25),
          ),
          child: child,
        );
      },
      child: cur?.chord == null
          ? SizedBox(
              width: width,
              height: isPiano ? width * 0.72 : (isBass ? width * 1.08 : width * 1.15),
              child: Center(
                child: Text(
                  _curIdx < 0 ? tr('Get ready…') : tr('No chord'),
                  textAlign: TextAlign.center,
                  style: text.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            )
          : (isPiano
                ? PianoChordDiagram(
                    chord: cur!.chord!,
                    label: chordName(cur.chord!, widget.noteNames),
                    noteNames: widget.noteNames,
                    width: max(112.0, width * 1.3),
                    highlight: true,
                  )
                : (isBass
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            BassChordDiagram(
                              chord: cur!.chord!,
                              label: chordName(cur.chord!, widget.noteNames),
                              width: width,
                              leftHanded: widget.leftHanded,
                              highlight: true,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              bassShapeForChord(cur.chord!).readout(leftHanded: widget.leftHanded),
                              style: text.labelSmall?.copyWith(
                                fontFamily: monoFont(context),
                                color: scheme.onSurfaceVariant,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ],
                        )
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            ChordDiagram(
                              chord: cur!.chord!,
                              label: chordName(cur.chord!, widget.noteNames),
                              width: width,
                              leftHanded: widget.leftHanded,
                              highlight: true,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              _fretReadout(cur.chord!),
                              style: text.labelSmall?.copyWith(
                                fontFamily: monoFont(context),
                                color: scheme.onSurfaceVariant,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ],
                        ))),
    );

    Widget nextWidget(double ringSize) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(tr('Next'), style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        SizedBox(
          key: const ValueKey('timeline-guitar-next'),
          width: ringSize,
          height: ringSize,
          child: CustomPaint(
            painter: _ClockCountdownRingPainter(
              clock: widget.clock,
              color: scheme.primary,
              track: scheme.outlineVariant,
              urgent: markColors(context).fresh,
            ),
            child: Center(
              child: next?.chord == null
                  ? Text('—', style: text.titleMedium?.copyWith(color: scheme.onSurfaceVariant))
                  : Padding(
                      padding: const EdgeInsets.all(14),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: isPiano
                            ? PianoChordDiagram(
                                chord: next!.chord!,
                                label: chordName(next.chord!, widget.noteNames),
                                noteNames: widget.noteNames,
                                width: ringSize * .85,
                                showNotes: false,
                              )
                            : (isBass
                                  ? BassChordDiagram(
                                      chord: next!.chord!,
                                      label: chordName(next.chord!, widget.noteNames),
                                      width: ringSize * .52,
                                      leftHanded: widget.leftHanded,
                                      showFingers: false,
                                    )
                                  : ChordDiagram(
                                      chord: next!.chord!,
                                      label: chordName(next.chord!, widget.noteNames),
                                      width: ringSize * .52,
                                      leftHanded: widget.leftHanded,
                                    )),
                      ),
                    ),
            ),
          ),
        ),
        const SizedBox(height: 3),
        Text(
          next == null ? tr('Last chord') : (_beatsLeft == 1 ? tr('in 1 beat') : trf('in {0} beats', [_beatsLeft])),
          style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]),
        ),
      ],
    );

    final m = widget.model;
    final insts = p.audioChannels;
    final soloInsts = p.soloInstruments;
    final multiInst = insts.length > 1;
    final activeInsts = m.visibleInstruments(insts);

    Widget sectionLabel(IconData icon, String title) => Row(
      children: [
        Icon(icon, size: 13, color: scheme.primary),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.labelSmall?.copyWith(fontWeight: FontWeight.w700, color: scheme.onSurface),
          ),
        ),
      ],
    );

    Widget filterPill({
      required Key key,
      required String label,
      required bool selected,
      required VoidCallback onTap,
      int? count,
      String? tooltip,
    }) {
      final pill = InkWell(
        key: key,
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: selected ? scheme.primary : scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: selected ? scheme.primary : scheme.outlineVariant),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: text.labelSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: selected ? scheme.onPrimary : scheme.onSurface,
                ),
              ),
              if (count != null && count > 0) ...[
                const SizedBox(width: 4),
                Text(
                  '$count',
                  style: text.labelSmall?.copyWith(
                    fontSize: (text.labelSmall?.fontSize ?? 11) * .88,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: selected ? scheme.onPrimary.withValues(alpha: .82) : scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      );
      return tooltip == null ? pill : Tooltip(message: tooltip, child: pill);
    }

    Widget rightColumnFilters() => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (insts.isNotEmpty) ...[
          Divider(height: AppSpace.sm + 4, color: scheme.outlineVariant),
          KeyedSubtree(
            key: const ValueKey('timeline-instrument-filter'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                sectionLabel(Icons.tune, tr('Instrument')),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    filterPill(
                      key: const ValueKey('filter-inst-all'),
                      label: tr('All'),
                      selected: m.selectedInstruments.isEmpty,
                      onTap: () => m.setSoloInstrument('all'),
                    ),
                    for (final inst in insts)
                      filterPill(
                        key: ValueKey('filter-inst-$inst'),
                        label: instrumentDisplayName(inst),
                        count: multiInst ? p.instrumentCounts[inst] : null,
                        selected: m.isInstrumentSelected(inst),
                        onTap: () => m.toggleSelectedInstrument(inst, available: insts),
                      ),
                  ],
                ),
                    if (m.soloInstrument != 'all' && p.activitySpansFor(m.soloInstrument).isNotEmpty) ...[
                      const SizedBox(height: 6),
                      _InstrumentJumpRow(
                        key: const ValueKey('instrument-jump-row'),
                        clock: widget.clock,
                        instrument: m.soloInstrument,
                        onJump: (t) => unawaited(p.seek(t)),
                      ),
                    ],
                  ],
                ),
              ),
            ],
        if (soloInsts.length > 1) ...[
          const SizedBox(height: 6),
          KeyedSubtree(
            key: const ValueKey('timeline-notation-filter'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                sectionLabel(Icons.queue_music, tr('Notation')),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    filterPill(
                      key: const ValueKey('filter-notation-auto'),
                      label: tr('Auto'),
                      tooltip: tr('Follow solo'),
                      selected: m.notationInstrument == null,
                      onTap: () => m.setNotationInstrument(null),
                    ),
                    filterPill(
                      key: const ValueKey('filter-notation-all'),
                      label: tr('All'),
                      selected: m.notationInstrument == 'all',
                      onTap: () => m.setNotationInstrument('all'),
                    ),
                    for (final inst in soloInsts)
                      filterPill(
                        key: ValueKey('filter-notation-$inst'),
                        label: instrumentDisplayName(inst),
                        selected: m.notationInstrument == inst,
                        onTap: () => m.setNotationInstrument(inst),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
        Divider(height: AppSpace.sm + 4, color: scheme.outlineVariant),
        KeyedSubtree(
          key: const ValueKey('timeline-lane-filters'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              sectionLabel(Icons.view_stream_outlined, tr('Timelines')),
              const SizedBox(height: 4),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  filterPill(
                    key: const ValueKey('dock-lane-chords'),
                    label: tr('Chords'),
                    selected: m.showChordsLane,
                    onTap: () => m.toggleLane('chords'),
                  ),
                  if (!multiInst || activeInsts.any((i) => i != 'bass' && i != 'drums'))
                    filterPill(
                      key: const ValueKey('dock-lane-solo'),
                      label: tr('Solo'),
                      selected: m.showSoloLane,
                      onTap: () => m.toggleLane('solo'),
                    ),
                  filterPill(
                    key: const ValueKey('dock-lane-notation'),
                    label: tr('Notation'),
                    selected: m.showNotationLane,
                    onTap: () => m.toggleLane('notation'),
                  ),
                  filterPill(
                    key: const ValueKey('dock-lane-griffe'),
                    label: tr('Guitar Griffe'),
                    selected: m.showGriffeLane,
                    onTap: () => m.toggleLane('griffe'),
                  ),
                  if (p.bassTab.isNotEmpty && (!multiInst || activeInsts.contains('bass')))
                    filterPill(
                      key: const ValueKey('dock-lane-bass'),
                      label: tr('Bass'),
                      selected: m.showBassLane,
                      onTap: () => m.toggleLane('bass'),
                    ),
                  if (p.drums.isNotEmpty && (!multiInst || activeInsts.contains('drums')))
                    filterPill(
                      key: const ValueKey('dock-lane-drums'),
                      label: tr('Drums'),
                      selected: m.showDrumsLane,
                      onTap: () => m.toggleLane('drums'),
                    ),
                  filterPill(
                    key: const ValueKey('dock-lane-beat'),
                    label: tr('Beat'),
                    selected: m.showBeatLane,
                    onTap: () => m.toggleLane('beat'),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (p.hasAudio && p.audioChannels.isNotEmpty) ...[
          Divider(height: AppSpace.sm + 4, color: scheme.outlineVariant),
          KeyedSubtree(
            key: const ValueKey('timeline-audio-channels'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(Icons.graphic_eq_rounded, size: 13, color: scheme.primary),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        tr('Audio channels'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.labelSmall?.copyWith(fontWeight: FontWeight.w700, color: scheme.onSurface),
                      ),
                    ),
                    if (m.mixBusy)
                      const Padding(
                        padding: EdgeInsets.only(right: 4),
                        child: SizedBox(width: 10, height: 10, child: CircularProgressIndicator(strokeWidth: 1.6)),
                      ),
                    if (m.mutedChannels.isNotEmpty)
                      InkWell(
                        key: const ValueKey('unmute-all-channels'),
                        onTap: () => unawaited(m.unmuteAllChannels()),
                        borderRadius: BorderRadius.circular(4),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                          child: Text(
                            tr('Unmute all'),
                            style: text.labelSmall?.copyWith(color: accentText(context), fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    for (final ch in p.audioChannels)
                      Builder(
                        builder: (_) {
                          final muted = m.isChannelMuted(ch);
                          final name = instrumentDisplayName(ch);
                          final tip = muted ? trf('Unmute {0}', [name]) : trf('Mute {0}', [name]);
                          return Semantics(
                            button: true,
                            toggled: muted,
                            label: tip,
                            child: Tooltip(
                              message: tip,
                              child: InkWell(
                                key: ValueKey('mute-channel-$ch'),
                                onTap: () => unawaited(m.toggleChannelMute(ch)),
                                borderRadius: BorderRadius.circular(999),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: muted ? scheme.errorContainer : scheme.surfaceContainerHigh,
                                    borderRadius: BorderRadius.circular(999),
                                    border: Border.all(
                                      color: muted ? scheme.error.withValues(alpha: .65) : scheme.outlineVariant,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                                        size: 13,
                                        color: muted ? scheme.error : scheme.primary,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: text.labelSmall?.copyWith(
                                          fontWeight: FontWeight.w600,
                                          color: muted ? scheme.onErrorContainer : scheme.onSurface,
                                          decoration: muted ? TextDecoration.lineThrough : null,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ],
    );

    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(r),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(AppSpace.sm),
        child: widget.vertical
            ? LayoutBuilder(
                builder: (context, box) {
                  // 88–150 px, as the height allows (the next chord's ring and the filters below)
                  final diagW = min(box.maxWidth - 40, (box.maxHeight - 190) / 1.15).clamp(88.0, 150.0);
                  final ringSize = (box.maxWidth - 48).clamp(66.0, 82.0);
                  return SingleChildScrollView(
                    primary: false,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Icon(
                              isPiano ? Icons.piano_outlined : (isBass ? Icons.waves : Icons.grid_on_outlined),
                              size: 13,
                              color: scheme.primary,
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                tr('Chords'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: text.labelSmall?.copyWith(fontWeight: FontWeight.w700, color: scheme.onSurface),
                              ),
                            ),
                            _ChordModeMiniToggle(
                              key: const ValueKey('dock-chord-mode'),
                              mode: m.chordDiagramMode,
                              onChanged: m.setChordDiagramMode,
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Center(
                          child: FittedBox(fit: BoxFit.scaleDown, child: currentDiagram(diagW)),
                        ),
                        const SizedBox(height: 6),
                        Center(
                          child: FittedBox(fit: BoxFit.scaleDown, child: nextWidget(ringSize)),
                        ),
                        rightColumnFilters(),
                      ],
                    ),
                  );
                },
              )
            : Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      currentDiagram(72),
                      const SizedBox(width: AppSpace.md),
                      Icon(Icons.arrow_forward, size: 18, color: scheme.onSurfaceVariant),
                      const SizedBox(width: AppSpace.md),
                      nextWidget(78),
                    ],
                  ),
                ),
              ),
      ),
    );
  }
}

/// Compact horizontal instrument filter bar shown below the compact chord dock on narrow windows.
class _CompactInstrumentBar extends StatelessWidget {
  const _CompactInstrumentBar({required this.model, required this.controller});
  final ChordsModel model;
  final PracticeController controller;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    Widget pill(Key key, String label, bool selected, VoidCallback onTap) => InkWell(
      key: key,
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? scheme.primary : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: selected ? scheme.primary : scheme.outlineVariant),
        ),
        child: Text(
          label,
          style: text.labelSmall?.copyWith(fontWeight: FontWeight.w600, color: selected ? scheme.onPrimary : scheme.onSurface),
        ),
      ),
    );
    final allInsts = controller.audioChannels;
    return ListView(
      key: const ValueKey('timeline-instrument-filter'),
      scrollDirection: Axis.horizontal,
      children: [
        Center(
          child: pill(const ValueKey('filter-inst-all'), tr('All'), model.selectedInstruments.isEmpty, () => model.setSoloInstrument('all')),
        ),
        for (final inst in allInsts) ...[
          const SizedBox(width: 6),
          Center(
            child: pill(
              ValueKey('filter-inst-$inst'),
              instrumentDisplayName(inst),
              model.isInstrumentSelected(inst),
              () => model.toggleSelectedInstrument(inst, available: allInsts),
            ),
          ),
        ],
        if (controller.hasAudio && controller.audioChannels.isNotEmpty) ...[
          const SizedBox(width: 10),
          VerticalDivider(width: 1, indent: 6, endIndent: 6, color: scheme.outlineVariant),
          const SizedBox(width: 10),
          for (final ch in controller.audioChannels) ...[
            Center(
              child: Builder(
                builder: (_) {
                  final muted = model.isChannelMuted(ch);
                  final name = instrumentDisplayName(ch);
                  final tip = muted ? trf('Unmute {0}', [name]) : trf('Mute {0}', [name]);
                  return Semantics(
                    button: true,
                    toggled: muted,
                    label: tip,
                    child: Tooltip(
                      message: tip,
                      child: InkWell(
                        key: ValueKey('compact-mute-channel-$ch'),
                        onTap: () => unawaited(model.toggleChannelMute(ch)),
                        borderRadius: BorderRadius.circular(999),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: muted ? scheme.errorContainer : scheme.surfaceContainerHigh,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: muted ? scheme.error.withValues(alpha: .65) : scheme.outlineVariant),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(muted ? Icons.volume_off_rounded : Icons.volume_up_rounded, size: 12, color: muted ? scheme.error : scheme.primary),
                              const SizedBox(width: 4),
                              Text(
                                name,
                                style: text.labelSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  color: muted ? scheme.onErrorContainer : scheme.onSurface,
                                  decoration: muted ? TextDecoration.lineThrough : null,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(width: 6),
          ],
        ],
      ],
    );
  }
}

/// Smooth countdown ring painted directly from [TimelineClock] so no widgets rebuild per frame.
class _ClockCountdownRingPainter extends CustomPainter {
  _ClockCountdownRingPainter({required this.clock, required this.color, required this.track, required this.urgent}) : super(repaint: clock);

  final TimelineClock clock;
  final Color color, track, urgent;

  @override
  void paint(Canvas canvas, Size size) {
    final p = clock.p;
    final t = clock.highlight;
    final i = p.indexAt(t);
    final cur = i >= 0 && i < p.timeline.length ? p.timeline[i] : null;
    final next = i + 1 < p.timeline.length ? p.timeline[i + 1] : null;
    final progress = (cur == null || next == null) ? 0.0 : ((t - cur.start) / max(.001, cur.duration)).clamp(0.0, 1.0);
    final untilNext = next == null ? 0.0 : max(0.0, next.start - t);
    final isUrgent = next != null && untilNext <= p.beatLength;

    final r = min(size.width, size.height) / 2 - 4;
    final center = size.center(Offset.zero);
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..color = track
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4,
    );
    if (progress <= 0) return;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: r),
      -pi / 2,
      2 * pi * progress,
      false,
      Paint()
        ..color = isUrgent ? urgent : color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(_ClockCountdownRingPainter old) => old.clock != clock || old.color != color || old.track != track || old.urgent != urgent;
}

/// Compact `[Guitar | Piano]` icon switch for chord diagram mode.
class _ChordModeMiniToggle extends StatelessWidget {
  const _ChordModeMiniToggle({super.key, required this.mode, required this.onChanged, this.keyPrefix = 'chord-mode'});
  final String mode;
  final ValueChanged<String> onChanged;
  final String keyPrefix;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    Widget btn(String id, IconData icon, String tip) {
      final on = mode == id;
      return Tooltip(
        message: tip,
        child: InkWell(
          key: ValueKey('$keyPrefix-$id'),
          onTap: () => onChanged(id),
          borderRadius: BorderRadius.circular(5),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            decoration: BoxDecoration(
              color: on ? scheme.primary : Colors.transparent,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Icon(icon, size: 13, color: on ? scheme.onPrimary : scheme.onSurfaceVariant),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(1),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          btn('guitar', Icons.grid_on_outlined, tr('Guitar')),
          btn('piano', Icons.piano_outlined, tr('Piano')),
          btn('bass', Icons.waves, tr('Bass')),
        ],
      ),
    );
  }
}

/// Compact inline per-instrument filter shown directly in the Notation lane header
/// (`Auto | All | Guitar 1 | …` pills when room allows, or a compact dropdown chip when tight).
class _NotationInstrumentToggle extends StatelessWidget {
  const _NotationInstrumentToggle({
    super.key,
    required this.instruments,
    required this.selected,
    required this.effective,
    required this.availableWidth,
    required this.onChanged,
  });

  final List<String> instruments;
  final String? selected;
  final String effective;
  final double availableWidth;
  final ValueChanged<String?> onChanged;

  static const _autoSentinel = '__auto__';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final inline = availableWidth >= 560 * scale && instruments.length <= 4;

    if (inline) {
      Widget seg(Key key, String label, bool on, VoidCallback onTap, {String? tip}) {
        final w = InkWell(
          key: key,
          onTap: onTap,
          borderRadius: BorderRadius.circular(5),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: on ? scheme.primary : Colors.transparent,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              label,
              maxLines: 1,
              style: text.labelSmall?.copyWith(
                fontWeight: FontWeight.w600,
                color: on ? scheme.onPrimary : scheme.onSurfaceVariant,
              ),
            ),
          ),
        );
        return tip == null ? w : Tooltip(message: tip, child: w);
      }

      return Container(
        padding: const EdgeInsets.all(1),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            seg(const ValueKey('notation-lane-filter-auto'), tr('Auto'), selected == null, () => onChanged(null), tip: tr('Follow solo')),
            seg(const ValueKey('notation-lane-filter-all'), tr('All'), selected == 'all', () => onChanged('all')),
            for (final inst in instruments)
              seg(
                ValueKey('notation-lane-filter-$inst'),
                instrumentDisplayName(inst),
                selected == inst,
                () => onChanged(inst),
              ),
          ],
        ),
      );
    }

    final currentLabel = selected == null
        ? (effective == 'all' ? tr('Auto') : '${tr('Auto')} · ${instrumentDisplayName(effective)}')
        : (selected == 'all' ? tr('All') : instrumentDisplayName(selected!));

    return PopupMenuButton<String>(
      key: const ValueKey('notation-lane-filter-menu'),
      tooltip: tr('Notation'),
      padding: EdgeInsets.zero,
      initialValue: selected ?? _autoSentinel,
      onSelected: (v) => onChanged(v == _autoSentinel ? null : v),
      itemBuilder: (context) => [
        PopupMenuItem<String>(
          value: _autoSentinel,
          child: Row(
            children: [
              Icon(selected == null ? Icons.check : Icons.auto_awesome_outlined, size: 15, color: selected == null ? scheme.primary : scheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Text('${tr('Auto')} (${tr('Follow solo')})'),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: 'all',
          child: Row(
            children: [
              Icon(selected == 'all' ? Icons.check : Icons.queue_music, size: 15, color: selected == 'all' ? scheme.primary : scheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Text(tr('All')),
            ],
          ),
        ),
        const PopupMenuDivider(),
        for (final inst in instruments)
          PopupMenuItem<String>(
            value: inst,
            child: Row(
              children: [
                Icon(selected == inst ? Icons.check : Icons.music_note_outlined, size: 15, color: selected == inst ? scheme.primary : scheme.onSurfaceVariant),
                const SizedBox(width: 8),
                Text(instrumentDisplayName(inst)),
              ],
            ),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: selected != null ? scheme.primary.withValues(alpha: .16) : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: selected != null ? scheme.primary.withValues(alpha: .55) : scheme.outlineVariant),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              currentLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.labelSmall?.copyWith(
                fontWeight: FontWeight.w600,
                color: selected != null ? scheme.primary : scheme.onSurface,
              ),
            ),
            const SizedBox(width: 2),
            Icon(Icons.arrow_drop_down, size: 15, color: selected != null ? scheme.primary : scheme.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}

/// Compact Prev / Next phrase jump buttons for the active instrument in the right dock.
class _InstrumentJumpRow extends StatelessWidget {
  const _InstrumentJumpRow({super.key, required this.clock, required this.instrument, required this.onJump});
  final TimelineClock clock;
  final String instrument;
  final ValueChanged<double> onJump;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return AnimatedBuilder(
      animation: clock,
      builder: (context, _) {
        final (prev, next) = clock.p.adjacentSpans(instrument, clock.highlight);
        if (prev == null && next == null) return const SizedBox.shrink();
        Widget chip(Key key, String label, double? target, {bool leading = false}) {
          final fg = target == null ? scheme.onSurfaceVariant.withValues(alpha: .45) : scheme.onSecondaryContainer;
          final icon = Icon(leading ? Icons.chevron_left : Icons.chevron_right, size: 14, color: fg);
          final txt = Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.labelSmall?.copyWith(
              color: fg,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          );
          return InkWell(
            key: key,
            onTap: target == null ? null : () => onJump(target),
            borderRadius: BorderRadius.circular(6),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: target == null ? scheme.surfaceContainerLow : scheme.secondaryContainer.withValues(alpha: .7),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: target == null ? scheme.outlineVariant.withValues(alpha: .4) : scheme.outlineVariant),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: leading ? [icon, const SizedBox(width: 1), txt] : [txt, const SizedBox(width: 1), icon],
              ),
            ),
          );
        }
        return Wrap(
          spacing: 4,
          runSpacing: 4,
          children: [
            if (prev != null) chip(const ValueKey('jump-inst-prev'), durationLabel(prev), prev, leading: true),
            if (next != null) chip(const ValueKey('jump-inst-next'), durationLabel(next), next),
          ],
        );
      },
    );
  }
}

/// Ghost pill shown inside a quiet instrument lane when the instrument is silent in the
/// currently visible timeline window, offering live-updating jump chips to its previous/next
/// phrase and a one-click hide symbol button.
class _EmptyWindowJumpOverlay extends StatefulWidget {
  const _EmptyWindowJumpOverlay({
    required this.clock,
    required this.seconds,
    required this.instrument,
    required this.onJump,
    this.onHide,
    this.primaryKey = true,
  });

  final TimelineClock clock;
  final double seconds;
  final String instrument;
  final ValueChanged<double> onJump;
  final VoidCallback? onHide;
  final bool primaryKey;

  @override
  State<_EmptyWindowJumpOverlay> createState() => _EmptyWindowJumpOverlayState();
}

class _EmptyWindowJumpOverlayState extends State<_EmptyWindowJumpOverlay> {
  bool _visible = false;
  double? _prev;
  double? _next;
  int _remainingSec = 0;

  @override
  void initState() {
    super.initState();
    widget.clock.addListener(_onTick);
    widget.clock.p.addListener(_onTick);
    _sync(rebuild: false);
  }

  @override
  void didUpdateWidget(_EmptyWindowJumpOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.clock != widget.clock) {
      oldWidget.clock.removeListener(_onTick);
      oldWidget.clock.p.removeListener(_onTick);
      widget.clock.addListener(_onTick);
      widget.clock.p.addListener(_onTick);
    }
    _sync(rebuild: false);
  }

  @override
  void dispose() {
    widget.clock.removeListener(_onTick);
    widget.clock.p.removeListener(_onTick);
    super.dispose();
  }

  void _onTick() => _sync(rebuild: true);

  void _sync({required bool rebuild}) {
    final clock = widget.clock;
    final from = clock.t - widget.seconds * playLineAt;
    final to = clock.t + widget.seconds * (1 - playLineAt);
    final visible = !clock.p.hasNotesInWindow(widget.instrument, from, to);
    double? prev;
    double? next;
    var rem = 0;
    if (visible) {
      final adj = clock.p.adjacentSpans(widget.instrument, clock.highlight);
      prev = adj.$1;
      next = adj.$2;
      if (next != null) {
        rem = max(0, (next - clock.t).ceil());
      }
    }
    if (visible == _visible && prev == _prev && next == _next && rem == _remainingSec) return;
    _visible = visible;
    _prev = prev;
    _next = next;
    _remainingSec = rem;
    if (rebuild && mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final prev = _prev;
    final next = _next;
    final name = instrumentDisplayName(widget.instrument);
    final primaryKey = widget.primaryKey;
    return Center(
      child: Container(
        key: primaryKey ? const ValueKey('solo-window-jump') : ValueKey('solo-window-jump-${widget.instrument}'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: scheme.surfaceContainer.withValues(alpha: .92),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              trf('{0} not playing here', [name]),
              style: text.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
            if (prev != null)
              ActionChip(
                key: primaryKey ? const ValueKey('solo-jump-prev') : ValueKey('solo-jump-prev-${widget.instrument}'),
                visualDensity: VisualDensity.compact,
                label: Text(
                  '◂ ${durationLabel(prev)}',
                  style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
                ),
                onPressed: () => widget.onJump(prev),
              ),
            if (next != null)
              ActionChip(
                key: primaryKey ? const ValueKey('solo-jump-next') : ValueKey('solo-jump-next-${widget.instrument}'),
                visualDensity: VisualDensity.compact,
                label: Text(
                  trf('Next {0} · {1} (in {2}) ▸', [name, durationLabel(next), durationLabel(_remainingSec.toDouble())]),
                  style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
                ),
                onPressed: () => widget.onJump(next),
              ),
            if (widget.onHide != null)
              Tooltip(
                message: tr('Hide timeline tooltips'),
                child: InkWell(
                  key: primaryKey ? const ValueKey('solo-window-hide') : ValueKey('solo-window-hide-${widget.instrument}'),
                  onTap: widget.onHide,
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(Icons.visibility_off_outlined, size: 16, color: scheme.onSurfaceVariant),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
