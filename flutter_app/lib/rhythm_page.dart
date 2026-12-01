// Rhythm Practice page: studio-lit circular groove wheel & animated strumming hand
// pendulum, BPM/swing/count-in/speed-trainer controls, interactive 5-lane step sequencer,
// song rhythm extraction, Save As & JSON export, and the Web Rhythm Packs & Import dialog.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'app_look.dart';
import 'core_bridge.dart';
import 'labels.dart';
import 'model.dart';
import 'rhythm_painter.dart';
import 'theme.dart';

class RhythmPage extends StatefulWidget {
  const RhythmPage({
    super.key,
    required this.model,
    required this.onBack,
    required this.onAskAiRhythm,
    this.now,
  });

  final ChordsModel model;
  final VoidCallback? onBack;
  final VoidCallback onAskAiRhythm;

  /// Optional clock override for deterministic Tap Tempo tests (defaults to [DateTime.now]).
  final DateTime Function()? now;

  @override
  State<RhythmPage> createState() => _RhythmPageState();
}

class _RhythmPageState extends State<RhythmPage> with SingleTickerProviderStateMixin {
  final _anim = RhythmStageAnimState();
  final _focus = FocusNode(debugLabel: 'rhythm-page');
  final _tapTimes = <DateTime>[];
  Ticker? _ticker;
  Duration _lastFrame = Duration.zero;
  bool _reducedMotion = false;
  static final bool _isTest = Platform.environment['FLUTTER_TEST'] == 'true';

  ChordsModel get m => widget.model;

  @override
  void initState() {
    super.initState();
    m.addListener(_onModelChanged);
    m.rhythmTick.addListener(_onRhythmTick);
    _ticker = createTicker(_onFrame);
    _onRhythmTick();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void didUpdateWidget(covariant RhythmPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.model != widget.model) {
      oldWidget.model.removeListener(_onModelChanged);
      oldWidget.model.rhythmTick.removeListener(_onRhythmTick);
      widget.model.addListener(_onModelChanged);
      widget.model.rhythmTick.addListener(_onRhythmTick);
      _onRhythmTick();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (next != _reducedMotion) {
      _reducedMotion = next;
      _updateTicker();
    }
  }

  @override
  void dispose() {
    m.removeListener(_onModelChanged);
    m.rhythmTick.removeListener(_onRhythmTick);
    _ticker?.dispose();
    _focus.dispose();
    _anim.dispose();
    super.dispose();
  }

  void _onModelChanged() {
    if (!m.rhythmPlaying) {
      _anim.reset();
    }
    _updateTicker();
    if (mounted) setState(() {});
  }

  void _onRhythmTick() {
    final ev = m.rhythmTick.value;
    if (ev == null || !m.rhythmPlaying) {
      _anim.reset();
      _updateTicker();
      return;
    }

    final preset = m.activeRhythm;
    final perBar = math.max(1, preset.stepsPerBar);
    final sub = math.max(1, preset.subdivision);

    final transitioned = ev.step != _anim.lastStep || ev.bar != _anim.lastBar || ev.beat != _anim.lastBeat;
    if (transitioned) {
      _anim.lastStep = ev.step;
      _anim.lastBar = ev.bar;
      _anim.lastBeat = ev.beat;

      if (ev.countingIn) {
        _anim.bloom = 0.85;
        if (ev.beat == 1) _anim.beat1Pulse = 1.0;
      } else {
        final step = preset.steps[rhythmAbsoluteStep(preset, ev)];
        final strumMuted = m.rhythmMutes['strum'] ?? false;
        final kickMuted = m.rhythmMutes['kick'] ?? false;
        final snareMuted = m.rhythmMutes['snare'] ?? false;
        final hatMuted = m.rhythmMutes['hat'] ?? false;
        final clickMuted = m.rhythmMutes['click'] ?? false;

        final hit = (!strumMuted && step.strum.isAudible) ||
            (!kickMuted && step.kick > 0.05) ||
            (!snareMuted && step.snare > 0.05) ||
            (!hatMuted && step.hat > 0.05) ||
            (!clickMuted && step.click > 0.05);
        if (hit) {
          _anim.bloom = 1.0;
        }
        if ((ev.step % perBar) == 0) {
          _anim.beat1Pulse = 1.0;
        }
        if (!strumMuted && step.strum.isAudible) {
          _anim.activeStroke = step.strum;
          _anim.strumGlow = 1.0;
        }
      }
    }

    // Smooth oscillating pendulum swinging down on beats and up on `&` off-beats.
    if (ev.countingIn) {
      _anim.pendulumPos = 0.0;
    } else if (_reducedMotion || _isTest) {
      final step = preset.steps[rhythmAbsoluteStep(preset, ev)];
      _anim.pendulumPos = switch (step.strum) {
        StrumStroke.down => 0.65,
        StrumStroke.up => -0.65,
        StrumStroke.mute => 0.15,
        StrumStroke.rest => 0.0,
      };
    } else {
      final beatPhase = (((ev.step % sub) + ev.stepProgress.clamp(0.0, 1.0)) / sub).clamp(0.0, 1.0);
      _anim.pendulumPos = -math.cos(beatPhase * math.pi * 2);
    }

    _anim.notify();
    _updateTicker();
  }

  bool get _shouldAnimate {
    if (_reducedMotion || _isTest) return false;
    return m.rhythmPlaying || _anim.bloom > 0.02 || _anim.strumGlow > 0.02 || _anim.beat1Pulse > 0.02;
  }

  void _updateTicker() {
    final t = _ticker;
    if (t == null) return;
    if (_shouldAnimate) {
      if (!t.isActive) {
        _lastFrame = Duration.zero;
        t.start();
      }
    } else if (t.isActive) {
      t.stop();
    }
  }

  void _onFrame(Duration elapsed) {
    final dt = _lastFrame == Duration.zero
        ? 0.016
        : ((elapsed - _lastFrame).inMicroseconds / 1e6).clamp(0.001, 0.05);
    _lastFrame = elapsed;

    _anim.bloom *= math.exp(-dt * 5.2);
    if (_anim.bloom < 0.01) _anim.bloom = 0.0;

    _anim.beat1Pulse *= math.exp(-dt * 4.2);
    if (_anim.beat1Pulse < 0.01) _anim.beat1Pulse = 0.0;

    _anim.strumGlow *= math.exp(-dt * 4.8);
    if (_anim.strumGlow < 0.01) _anim.strumGlow = 0.0;

    _anim.notify();
    if (!_shouldAnimate) _ticker?.stop();
  }

  void _handleTapTempo() {
    final now = (widget.now ?? DateTime.now)();
    if (_tapTimes.isNotEmpty && now.difference(_tapTimes.last).inMilliseconds > 2500) {
      _tapTimes.clear();
    }
    _tapTimes.add(now);
    while (_tapTimes.length > 5) {
      _tapTimes.removeAt(0);
    }
    if (_tapTimes.length < 2) return;

    var totalMs = 0.0;
    var count = 0;
    for (var i = 1; i < _tapTimes.length; i++) {
      final delta = _tapTimes[i].difference(_tapTimes[i - 1]).inMilliseconds;
      if (delta >= 150 && delta <= 2500) {
        totalMs += delta;
        count++;
      }
    }
    if (count == 0) return;
    final avgMs = totalMs / count;
    final bpm = (60000.0 / avgMs).roundToDouble().clamp(rhythmBpmMin, rhythmBpmMax);
    m.setRhythmBpm(bpm);
  }

  bool _isTextInputFocused(FocusNode? primary) {
    final ctx = primary?.context;
    if (ctx == null) return false;
    if (ctx.widget is EditableText) return true;
    return ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isAltPressed || keys.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final primary = FocusManager.instance.primaryFocus;
    if (_isTextInputFocused(primary)) return KeyEventResult.ignored;

    final onControl = primary != null && primary != node;
    if (e.logicalKey == LogicalKeyboardKey.space) {
      if (onControl) return KeyEventResult.ignored;
      unawaited(m.toggleRhythm());
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.keyT) {
      _handleTapTempo();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _onSavePressed() async {
    final preset = m.activeRhythm;
    if (!preset.isBuiltIn && m.rhythmDirty) {
      m.saveActiveRhythm();
      return;
    }
    await _showSaveAsDialog();
  }

  Future<void> _showSaveAsDialog() async {
    final preset = m.activeRhythm;
    final suggested = preset.isBuiltIn ? '${preset.name} (Custom)' : '${preset.name} Copy';
    final chosenName = await showDialog<String>(
      context: context,
      builder: (ctx) => _SaveRhythmDialog(initialName: suggested),
    );
    if (chosenName != null && chosenName.isNotEmpty && mounted) {
      m.saveActiveRhythm(name: chosenName, asNew: true);
    }
  }

  void _cycleStepLane(int stepIndex, String lane) {
    final preset = m.activeRhythm;
    if (stepIndex < 0 || stepIndex >= preset.steps.length) return;
    final cur = preset.steps[stepIndex];

    switch (lane) {
      case 'strum':
        final (nextStroke, preview) = switch (cur.strum) {
          StrumStroke.rest => (StrumStroke.down, 'strum_d'),
          StrumStroke.down => (StrumStroke.up, 'strum_u'),
          StrumStroke.up => (StrumStroke.mute, 'strum_x'),
          StrumStroke.mute => (StrumStroke.rest, null),
        };
        m.updateRhythmStep(stepIndex, cur.copyWith(strum: nextStroke), previewKind: preview);

      case 'kick':
        final next = cur.kick < 0.1 ? 0.85 : (cur.kick < 0.95 ? 1.0 : 0.0);
        m.updateRhythmStep(stepIndex, cur.copyWith(kick: next), previewKind: next > 0 ? 'kick' : null);

      case 'snare':
        final next = cur.snare < 0.1 ? 0.85 : (cur.snare < 0.95 ? 1.0 : 0.0);
        m.updateRhythmStep(stepIndex, cur.copyWith(snare: next), previewKind: next > 0 ? 'snare' : null);

      case 'hat':
        final next = cur.hat < 0.1 ? 0.55 : (cur.hat < 0.80 ? 0.90 : 0.0);
        m.updateRhythmStep(stepIndex, cur.copyWith(hat: next), previewKind: next > 0 ? 'hat' : null);

      case 'click':
        final next = cur.click < 0.1 ? 0.65 : (cur.click < 0.90 ? 1.0 : 0.0);
        m.updateRhythmStep(stepIndex, cur.copyWith(click: next), previewKind: next > 0 ? 'click' : null);
    }
  }

  String _stepHeaderLabel(int index, RhythmPreset preset) {
    final inBar = index % preset.stepsPerBar;
    final beat = (inBar ~/ preset.subdivision) + 1;
    final subIdx = inBar % preset.subdivision;
    return switch (preset.subdivision) {
      1 => '$beat',
      2 => subIdx == 0 ? '$beat' : '&',
      3 => subIdx == 0 ? '$beat' : (subIdx == 1 ? '&' : 'a'),
      _ => subIdx == 0 ? '$beat' : (subIdx == 1 ? 'e' : (subIdx == 2 ? '&' : 'a')),
    };
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final marks = markColors(context);
    final radius = corners(context);
    final preset = m.activeRhythm;

    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _handleKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          WindowHeader(
            title: tr('Rhythm'),
            subtitle: '${preset.name} · ${preset.timeSignatureLabel} · ${preset.bpm.round()} BPM',
            tr: tr,
            onBack: widget.onBack,
            wrapBelow: 740,
            actions: [
              OutlinedButton.icon(
                key: const ValueKey('rhythm-save-btn'),
                onPressed: _onSavePressed,
                icon: Icon(
                  (!preset.isBuiltIn && m.rhythmDirty) ? Icons.save_rounded : Icons.save_as_outlined,
                  size: 17,
                ),
                label: Text((!preset.isBuiltIn && m.rhythmDirty) ? tr('Save') : tr('Save As')),
              ),
              OutlinedButton.icon(
                key: const ValueKey('rhythm-export-btn'),
                onPressed: () => m.exportRhythmPreset(preset),
                icon: const Icon(Icons.file_download_outlined, size: 17),
                label: Text(tr('Export')),
              ),
              FilledButton.icon(
                key: const ValueKey('rhythm-play-btn'),
                onPressed: m.rhythmBusy ? null : () => unawaited(m.toggleRhythm()),
                style: m.rhythmPlaying
                    ? FilledButton.styleFrom(backgroundColor: marks.running, foregroundColor: onColor(marks.running))
                    : null,
                icon: m.rhythmBusy
                    ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(m.rhythmPlaying ? Icons.stop_rounded : Icons.play_arrow_rounded, size: 18),
                label: Text(m.rhythmPlaying ? tr('Stop') : tr('Play')),
              ),
            ],
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, box) {
                final wide = box.maxWidth >= 860;
                final fillPage = wide && box.maxHeight >= 600;
                final availW = math.max(200.0, box.maxWidth - AppSpace.lg * 2);

                final controlsBar = _buildControlsBar(context, scheme, text, preset, radius, availW);
                final errorBanner = m.rhythmError == null
                    ? null
                    : Container(
                        key: const ValueKey('rhythm-error'),
                        margin: const EdgeInsets.only(bottom: AppSpace.sm),
                        padding: const EdgeInsets.symmetric(horizontal: AppSpace.md, vertical: AppSpace.sm),
                        decoration: BoxDecoration(
                          color: scheme.errorContainer,
                          borderRadius: BorderRadius.circular(radius),
                          border: Border.all(color: scheme.error.withValues(alpha: 0.45)),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.info_outline_rounded, size: 18, color: scheme.onErrorContainer),
                            const SizedBox(width: AppSpace.sm),
                            Expanded(
                              child: Text(
                                m.rhythmError!,
                                style: text.bodySmall?.copyWith(color: scheme.onErrorContainer),
                              ),
                            ),
                          ],
                        ),
                      );

                final sequencerCard = _buildSequencerCard(context, scheme, text, marks, preset, radius);

                if (fillPage) {
                  final stageCard = _buildStageCard(context, scheme, text, marks, preset, radius, fillHeight: true);
                  final transportCard =
                      _buildTransportCard(context, scheme, text, marks, preset, radius, fillHeight: true);
                  return Padding(
                    padding: const EdgeInsets.all(AppSpace.lg),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        controlsBar,
                        const SizedBox(height: AppSpace.md),
                        ?errorBanner,
                        Expanded(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(flex: 6, child: stageCard),
                              const SizedBox(width: AppSpace.md),
                              Expanded(flex: 5, child: transportCard),
                            ],
                          ),
                        ),
                        const SizedBox(height: AppSpace.md),
                        sequencerCard,
                      ],
                    ),
                  );
                }

                final stageH = wide ? 280.0 : (box.maxHeight * 0.45).clamp(210.0, 290.0);
                final stageCard = _buildStageCard(
                  context,
                  scheme,
                  text,
                  marks,
                  preset,
                  radius,
                  fillHeight: false,
                  fixedHeight: stageH,
                );
                final transportCard =
                    _buildTransportCard(context, scheme, text, marks, preset, radius, fillHeight: false);

                return SingleChildScrollView(
                  padding: const EdgeInsets.all(AppSpace.lg),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      controlsBar,
                      const SizedBox(height: AppSpace.md),
                      ?errorBanner,
                      if (wide)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(flex: 6, child: stageCard),
                            const SizedBox(width: AppSpace.md),
                            Expanded(flex: 5, child: transportCard),
                          ],
                        )
                      else ...[
                        stageCard,
                        const SizedBox(height: AppSpace.md),
                        transportCard,
                      ],
                      const SizedBox(height: AppSpace.md),
                      sequencerCard,
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildControlsBar(
    BuildContext context,
    ColorScheme scheme,
    TextTheme text,
    RhythmPreset preset,
    double radius,
    double availW,
  ) {
    const barHeight = 38.0;

    // Ensure DropdownButton value always exists in items (e.g. unsaved auditioned AI groove).
    final presetOptions = [
      if (!m.allRhythmPresets.any((p) => p.id == preset.id)) preset,
      ...m.allRhythmPresets,
    ];
    final currentTs = TimeSignature(preset.beatsPerBar, preset.beatUnit);
    final meterOptions = [
      if (!TimeSignature.presets.contains(currentTs)) currentTs,
      ...TimeSignature.presets,
    ];
    final chordOptions = [
      if (!ChordsModel.rhythmChordChoices.contains(m.rhythmChordName)) m.rhythmChordName,
      ...ChordsModel.rhythmChordChoices,
    ];

    final presetW = math.min(280.0, availW);
    final meterW = math.min(110.0, availW);
    final chordW = math.min(112.0, availW);
    final kitW = math.min(196.0, availW);

    return Wrap(
      spacing: AppSpace.sm,
      runSpacing: AppSpace.sm,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        // Preset selector.
        Container(
          height: barHeight,
          width: presetW,
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: const ValueKey('rhythm-preset-dropdown'),
              value: preset.id,
              isDense: true,
              isExpanded: true,
              borderRadius: BorderRadius.circular(radius),
              items: [
                for (final p in presetOptions)
                  DropdownMenuItem<String>(
                    value: p.id,
                    child: Text(
                      '${p.name} (${p.timeSignatureLabel})',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodyMedium,
                    ),
                  ),
              ],
              onChanged: (id) {
                if (id == null) return;
                final found = presetOptions.where((p) => p.id == id).firstOrNull;
                if (found != null) m.selectRhythm(found);
              },
            ),
          ),
        ),
        // Time signature selector.
        Container(
          height: barHeight,
          width: meterW,
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<TimeSignature>(
              key: const ValueKey('rhythm-meter-dropdown'),
              value: currentTs,
              isDense: true,
              isExpanded: true,
              borderRadius: BorderRadius.circular(radius),
              items: [
                for (final ts in meterOptions)
                  DropdownMenuItem<TimeSignature>(
                    value: ts,
                    child: Text(
                      ts.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
              ],
              onChanged: (ts) {
                if (ts != null) m.setRhythmTimeSignature(ts);
              },
            ),
          ),
        ),
        // Subdivision selector (1×, 2×, 3×, 4×).
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: availW),
          child: SizedBox(
            height: barHeight,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: SegmentedButton<int>(
                key: const ValueKey('rhythm-subdivision-control'),
                showSelectedIcon: false,
                style: SegmentedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                segments: const [
                  ButtonSegment<int>(value: 1, label: Text('1×')),
                  ButtonSegment<int>(value: 2, label: Text('2×')),
                  ButtonSegment<int>(value: 3, label: Text('3×')),
                  ButtonSegment<int>(value: 4, label: Text('4×')),
                ],
                selected: {preset.subdivision},
                onSelectionChanged: (sel) => m.setRhythmSubdivision(sel.first),
              ),
            ),
          ),
        ),
        // Practice chord selector for guitar strums.
        Container(
          height: barHeight,
          width: chordW,
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: const ValueKey('rhythm-chord-dropdown'),
              value: m.rhythmChordName,
              isDense: true,
              isExpanded: true,
              borderRadius: BorderRadius.circular(radius),
              items: [
                for (final chord in chordOptions)
                  DropdownMenuItem<String>(
                    value: chord,
                    child: Text(
                      chord,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
              ],
              onChanged: (c) {
                if (c != null) m.setRhythmChord(c);
              },
            ),
          ),
        ),
        // Percussion kit selector.
        Tooltip(
          message: tr('Percussion'),
          child: Semantics(
            label: tr('Percussion'),
            child: Container(
              height: barHeight,
              width: kitW,
              alignment: Alignment.centerLeft,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(radius),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Row(
                children: [
                  Icon(Icons.audiotrack_rounded, size: 15, color: scheme.onSurfaceVariant),
                  const SizedBox(width: 6),
                  Expanded(
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<RhythmKit>(
                        key: const ValueKey('rhythm-kit-dropdown'),
                        value: RhythmKit.parse(m.rhythmKit),
                        isDense: true,
                        isExpanded: true,
                        borderRadius: BorderRadius.circular(radius),
                        items: [
                          for (final k in RhythmKit.values)
                            DropdownMenuItem<RhythmKit>(
                              value: k,
                              child: Text(
                                tr(k.label),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: text.bodyMedium,
                              ),
                            ),
                        ],
                        onChanged: (k) {
                          if (k != null) m.setRhythmKit(k.id);
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildStageCard(
    BuildContext context,
    ColorScheme scheme,
    TextTheme text,
    MarkColors marks,
    RhythmPreset preset,
    double radius, {
    required bool fillHeight,
    double fixedHeight = 270.0,
  }) {
    final canvasWidget = ClipRRect(
      borderRadius: BorderRadius.circular(math.max(4.0, radius - 4)),
      child: CustomPaint(
        key: const ValueKey('rhythm-stage'),
        size: Size.infinite,
        painter: RhythmStagePainter(
          anim: _anim,
          tickListenable: m.rhythmTick,
          preset: preset,
          playing: m.rhythmPlaying,
          chordName: m.rhythmChordName,
          mutes: Map<String, bool>.unmodifiable(m.rhythmMutes),
          scheme: scheme,
          runningColor: marks.running,
          warmAccent: marks.update,
          labelStyle: text.labelSmall!,
          countInLabel: tr('Count-in'),
          reducedMotion: _reducedMotion || _isTest,
        ),
      ),
    );

    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(
          color: m.rhythmPlaying ? marks.running.withValues(alpha: 0.6) : scheme.outlineVariant,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(AppSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.radar_rounded, size: 17, color: scheme.primary),
                const SizedBox(width: AppSpace.xs),
                Expanded(
                  child: Text(
                    preset.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                if (m.rhythmDirty)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    margin: const EdgeInsets.only(right: AppSpace.xs),
                    decoration: BoxDecoration(
                      color: marks.update.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      tr('Edited'),
                      style: text.labelSmall?.copyWith(color: marks.update, fontWeight: FontWeight.w700),
                    ),
                  ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: scheme.outlineVariant),
                  ),
                  child: Text(
                    styleLabel(preset.style),
                    style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpace.sm),
            if (fillHeight) Expanded(child: canvasWidget) else SizedBox(height: fixedHeight, child: canvasWidget),
            if (preset.description.isNotEmpty) ...[
              const SizedBox(height: AppSpace.xs),
              Text(
                preset.description,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTransportCard(
    BuildContext context,
    ColorScheme scheme,
    TextTheme text,
    MarkColors marks,
    RhythmPreset preset,
    double radius, {
    required bool fillHeight,
  }) {
    final canExtract = m.hasSong && m.analysis != null;
    final swingPct = (preset.swing * 100).round();

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Tempo header + big tabular BPM + +/- + Tap Tempo.
        Wrap(
          spacing: AppSpace.sm,
          runSpacing: AppSpace.xs,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  '${preset.bpm.round()}',
                  key: const ValueKey('rhythm-bpm-display'),
                  style: text.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w900,
                    color: m.rhythmPlaying ? marks.running : scheme.onSurface,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  'BPM',
                  style: text.labelMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  key: const ValueKey('rhythm-bpm-minus'),
                  tooltip: tr('Slower'),
                  visualDensity: VisualDensity.compact,
                  onPressed: preset.bpm > rhythmBpmMin ? () => m.setRhythmBpm(preset.bpm - 1) : null,
                  icon: const Icon(Icons.remove_rounded, size: 18),
                ),
                IconButton(
                  key: const ValueKey('rhythm-bpm-plus'),
                  tooltip: tr('Faster'),
                  visualDensity: VisualDensity.compact,
                  onPressed: preset.bpm < rhythmBpmMax ? () => m.setRhythmBpm(preset.bpm + 1) : null,
                  icon: const Icon(Icons.add_rounded, size: 18),
                ),
                const SizedBox(width: AppSpace.xs),
                FilledButton.tonalIcon(
                  key: const ValueKey('rhythm-tap-tempo'),
                  onPressed: _handleTapTempo,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  ),
                  icon: const Icon(Icons.touch_app_rounded, size: 16),
                  label: Text(tr('Tap')),
                ),
              ],
            ),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(overlayShape: const RoundSliderOverlayShape(overlayRadius: 12)),
          child: Slider(
            key: const ValueKey('rhythm-bpm-slider'),
            min: rhythmBpmMin,
            max: rhythmBpmMax,
            value: preset.bpm.clamp(rhythmBpmMin, rhythmBpmMax),
            onChanged: (v) => m.setRhythmBpm(v.roundToDouble()),
          ),
        ),
        // Swing row + slider.
        Row(
          children: [
            Text(tr('Swing'), style: text.labelMedium?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(width: AppSpace.sm),
            Text(
              '$swingPct%',
              key: const ValueKey('rhythm-swing-value'),
              style: text.labelMedium?.copyWith(
                color: scheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(overlayShape: const RoundSliderOverlayShape(overlayRadius: 10)),
                child: Slider(
                  key: const ValueKey('rhythm-swing-slider'),
                  min: 0.0,
                  max: 0.5,
                  divisions: 25,
                  value: preset.swing.clamp(0.0, 0.5),
                  onChanged: m.setRhythmSwing,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.xs),
        // Count-in & Speed Trainer toggles.
        Wrap(
          spacing: AppSpace.sm,
          runSpacing: AppSpace.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            FilterChip(
              key: const ValueKey('rhythm-count-in'),
              visualDensity: VisualDensity.compact,
              avatar: Icon(Icons.timer_outlined, size: 16, color: m.rhythmCountInBars > 0 ? scheme.primary : null),
              label: Text(m.rhythmCountInBars > 0 ? tr('Count-in: 1 bar') : tr('Count-in: Off')),
              selected: m.rhythmCountInBars > 0,
              onSelected: (v) => m.setRhythmCountIn(v ? 1 : 0),
            ),
            FilterChip(
              key: const ValueKey('rhythm-ramp-toggle'),
              visualDensity: VisualDensity.compact,
              avatar: Icon(Icons.trending_up_rounded, size: 16, color: m.rhythmRampEnabled ? scheme.primary : null),
              label: Text(tr('Speed Trainer')),
              selected: m.rhythmRampEnabled,
              onSelected: (v) => m.setRhythmRamp(enabled: v),
            ),
          ],
        ),
        if (m.rhythmRampEnabled) ...[
          const SizedBox(height: AppSpace.sm),
          Container(
            key: const ValueKey('rhythm-ramp-controls'),
            padding: const EdgeInsets.symmetric(horizontal: AppSpace.sm, vertical: 6),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(math.min(radius, 8)),
              border: Border.all(color: scheme.outlineVariant),
            ),
            child: Wrap(
              spacing: AppSpace.sm,
              runSpacing: AppSpace.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  label: Text('+${m.rhythmRampStepBpm.round()} BPM'),
                  onPressed: () {
                    const steps = [2.0, 5.0, 10.0];
                    final idx = steps.indexWhere((s) => (s - m.rhythmRampStepBpm).abs() < 0.5);
                    m.setRhythmRamp(stepBpm: steps[(idx + 1) % steps.length]);
                  },
                ),
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  label: Text(trf('/ {0} bars', [m.rhythmRampEveryBars])),
                  onPressed: () {
                    const barsList = [2, 4, 8];
                    final idx = barsList.indexOf(m.rhythmRampEveryBars);
                    m.setRhythmRamp(everyBars: barsList[(idx + 1) % barsList.length]);
                  },
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '→ ${m.rhythmRampTargetBpm.round()} BPM',
                      style: text.labelMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(width: 26, height: 26),
                      icon: const Icon(Icons.remove, size: 15),
                      onPressed: m.rhythmRampTargetBpm > rhythmBpmMin
                          ? () => m.setRhythmRamp(targetBpm: m.rhythmRampTargetBpm - 5)
                          : null,
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(width: 26, height: 26),
                      icon: const Icon(Icons.add, size: 15),
                      onPressed: m.rhythmRampTargetBpm < rhythmBpmMax
                          ? () => m.setRhythmRamp(targetBpm: m.rhythmRampTargetBpm + 5)
                          : null,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: AppSpace.md),
        const Divider(height: 1),
        const SizedBox(height: AppSpace.sm),
        Text(
          tr('Create & Import'),
          style: text.labelSmall?.copyWith(
            color: scheme.onSurfaceVariant,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.4,
          ),
        ),
        const SizedBox(height: AppSpace.xs),
        Wrap(
          spacing: AppSpace.xs,
          runSpacing: AppSpace.xs,
          children: [
            OutlinedButton.icon(
              key: const ValueKey('rhythm-extract-song'),
              onPressed: canExtract ? () => m.extractRhythmFromCurrentSong(openRhythmPage: false) : null,
              style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
              icon: const Icon(Icons.graphic_eq_rounded, size: 16),
              label: Text(tr('Extract from song')),
            ),
            OutlinedButton.icon(
              key: const ValueKey('rhythm-ask-ai'),
              onPressed: widget.onAskAiRhythm,
              style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
              icon: const Icon(Icons.auto_awesome_outlined, size: 16),
              label: Text(tr('Create with Ask AI')),
            ),
            OutlinedButton.icon(
              key: const ValueKey('rhythm-web-packs'),
              onPressed: () => unawaited(showWebRhythmPacksDialog(context, m)),
              style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
              icon: const Icon(Icons.cloud_download_outlined, size: 16),
              label: Text(tr('Web Packs & Import')),
            ),
          ],
        ),
      ],
    );

    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(AppSpace.md),
        child: fillHeight ? SingleChildScrollView(child: body) : body,
      ),
    );
  }

  Widget _buildSequencerCard(
    BuildContext context,
    ColorScheme scheme,
    TextTheme text,
    MarkColors marks,
    RhythmPreset preset,
    double radius,
  ) {
    final lanes = [
      (id: 'strum', label: tr('Strum'), color: scheme.primary),
      (id: 'kick', label: tr('Kick'), color: scheme.primary),
      (id: 'snare', label: tr('Snare'), color: marks.update),
      (id: 'hat', label: tr('Hi-Hat'), color: scheme.onSurfaceVariant),
      (id: 'click', label: tr('Click'), color: marks.fresh),
    ];

    const labelColW = 94.0;
    const headerH = 24.0;
    const rowH = 30.0;
    const rowGap = 4.0;

    return Material(
      key: const ValueKey('rhythm-sequencer'),
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(AppSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.grid_on_rounded, size: 16, color: scheme.primary),
                const SizedBox(width: AppSpace.xs),
                Text(
                  tr('Step Sequencer'),
                  style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(width: AppSpace.sm),
                Expanded(
                  child: Text(
                    '${preset.bars} ${preset.bars == 1 ? tr('bar') : tr('bars')} · ${preset.strumSummary}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFamily: monoFont(context),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpace.sm),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Fixed left lane labels & mute buttons.
                SizedBox(
                  width: labelColW,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        height: headerH,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            tr('Beat'),
                            style: text.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: rowGap),
                      for (var r = 0; r < lanes.length; r++) ...[
                        if (r > 0) const SizedBox(height: rowGap),
                        _buildLaneLabelCell(scheme, text, lanes[r].id, lanes[r].label, rowH),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: AppSpace.xs),
                // Right interactive steps grid (evenly expanded <= 16 when space allows, else scrollable).
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, gridBox) {
                      final total = preset.totalSteps;
                      final evenly = total <= 16 && (gridBox.maxWidth / math.max(1, total)) >= 28.0;
                      const fixedColW = 34.0;

                      Widget buildGridContent() => Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // Beat header row driven by ValueListenableBuilder<RhythmTickEvent?>.
                              ValueListenableBuilder<RhythmTickEvent?>(
                                valueListenable: m.rhythmTick,
                                builder: (context, tick, _) {
                                  final activeIdx =
                                      (m.rhythmPlaying && tick != null && !tick.countingIn) ? rhythmAbsoluteStep(preset, tick) : -1;
                                  return SizedBox(
                                    height: headerH,
                                    child: Row(
                                      children: [
                                        for (var i = 0; i < total; i++)
                                          _wrapStepCell(
                                            evenly: evenly,
                                            width: fixedColW,
                                            child: _buildBeatHeaderCell(
                                              scheme,
                                              text,
                                              marks,
                                              preset,
                                              i,
                                              isActive: i == activeIdx,
                                            ),
                                          ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                              const SizedBox(height: rowGap),
                              for (var r = 0; r < lanes.length; r++) ...[
                                if (r > 0) const SizedBox(height: rowGap),
                                SizedBox(
                                  height: rowH,
                                  child: Row(
                                    children: [
                                      for (var i = 0; i < total; i++)
                                        _wrapStepCell(
                                          evenly: evenly,
                                          width: fixedColW,
                                          child: _buildStepPad(
                                            scheme,
                                            text,
                                            marks,
                                            preset,
                                            i,
                                            lanes[r].id,
                                            lanes[r].color,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          );

                      if (evenly) return buildGridContent();
                      return SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: SizedBox(width: total * fixedColW, child: buildGridContent()),
                      );
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _wrapStepCell({required bool evenly, required double width, required Widget child}) {
    if (evenly) return Expanded(child: child);
    return SizedBox(width: width, child: child);
  }

  Widget _buildLaneLabelCell(
    ColorScheme scheme,
    TextTheme text,
    String laneId,
    String label,
    double height,
  ) {
    final muted = m.rhythmMutes[laneId] ?? false;
    return SizedBox(
      height: height,
      child: Row(
        children: [
          IconButton(
            key: ValueKey('rhythm-mute-$laneId'),
            tooltip: muted ? tr('Unmute') : tr('Mute'),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 26, height: 26),
            iconSize: 16,
            color: muted ? scheme.error : scheme.onSurfaceVariant,
            icon: Icon(muted ? Icons.volume_off_rounded : Icons.volume_up_rounded),
            onPressed: () => m.toggleRhythmMute(laneId),
          ),
          const SizedBox(width: 2),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
                color: muted ? scheme.onSurfaceVariant.withValues(alpha: 0.45) : scheme.onSurface,
                decoration: muted ? TextDecoration.lineThrough : null,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBeatHeaderCell(
    ColorScheme scheme,
    TextTheme text,
    MarkColors marks,
    RhythmPreset preset,
    int index, {
    required bool isActive,
  }) {
    final inBar = index % preset.stepsPerBar;
    final isDownbeat = inBar == 0;
    final isBeat = inBar % preset.subdivision == 0;
    final label = _stepHeaderLabel(index, preset);

    final activeBg = isDownbeat ? marks.update : marks.running;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 1.5),
      decoration: BoxDecoration(
        color: isActive
            ? activeBg
            : (isDownbeat ? scheme.primary.withValues(alpha: 0.14) : Colors.transparent),
        borderRadius: BorderRadius.circular(5),
      ),
      alignment: Alignment.center,
      child: Text(
        label,
        style: text.labelSmall?.copyWith(
          fontWeight: isActive || isBeat ? FontWeight.w800 : FontWeight.w500,
          color: isActive
              ? onColor(activeBg)
              : (isDownbeat ? scheme.primary : (isBeat ? scheme.onSurface : scheme.onSurfaceVariant)),
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }

  Widget _buildStepPad(
    ColorScheme scheme,
    TextTheme text,
    MarkColors marks,
    RhythmPreset preset,
    int index,
    String laneId,
    Color laneColor,
  ) {
    final step = preset.steps[index];
    final muted = m.rhythmMutes[laneId] ?? false;
    final isBarBoundary = index > 0 && (index % preset.stepsPerBar == 0);
    final isBeat = (index % preset.stepsPerBar) % preset.subdivision == 0;

    bool active = false;
    double strength = 0.0;
    String padText = '';
    Color activeColor = laneColor;

    switch (laneId) {
      case 'strum':
        active = step.strum.isAudible;
        strength = active ? 1.0 : 0.0;
        padText = active ? step.strum.wire : '';
        activeColor = switch (step.strum) {
          StrumStroke.down => scheme.primary,
          StrumStroke.up => marks.running,
          StrumStroke.mute => marks.update,
          StrumStroke.rest => scheme.outlineVariant,
        };
      case 'kick':
        strength = step.kick;
        active = strength > 0.05;
        padText = strength >= 0.95 ? '●' : (active ? '•' : '');
      case 'snare':
        strength = step.snare;
        active = strength > 0.05;
        padText = strength >= 0.95 ? '●' : (active ? '•' : '');
      case 'hat':
        strength = step.hat;
        active = strength > 0.05;
        padText = strength >= 0.80 ? '×' : (active ? '·' : '');
      case 'click':
        strength = step.click;
        active = strength > 0.05;
        padText = strength >= 0.90 ? '!' : (active ? '·' : '');
    }

    final fill = active
        ? activeColor.withValues(alpha: muted ? 0.22 : (0.35 + strength * 0.60).clamp(0.35, 0.95))
        : (isBeat ? scheme.surfaceContainerHigh : scheme.surfaceContainer);

    return Padding(
      padding: EdgeInsets.only(left: isBarBoundary ? 4.0 : 1.5, right: 1.5),
      child: Material(
        color: fill,
        borderRadius: BorderRadius.circular(5),
        child: InkWell(
          key: ValueKey('rhythm-pad-$laneId-$index'),
          borderRadius: BorderRadius.circular(5),
          onTap: () => _cycleStepLane(index, laneId),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(5),
              border: Border.all(
                color: active
                    ? activeColor.withValues(alpha: muted ? 0.35 : 0.95)
                    : scheme.outlineVariant.withValues(alpha: 0.55),
                width: active ? 1.2 : 0.8,
              ),
            ),
            alignment: Alignment.center,
            child: padText.isEmpty
                ? null
                : Text(
                    padText,
                    style: text.labelSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: active
                          ? onColor(Color.alphaBlend(fill, scheme.surfaceContainerLow)).withValues(alpha: muted ? 0.65 : 1.0)
                          : scheme.onSurfaceVariant,
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

/// Opens the Web Rhythm Packs & URL/JSON Import dialog (shared by `RhythmPage` and `LibraryPage`).
Future<void> showWebRhythmPacksDialog(BuildContext context, ChordsModel model) => showDialog<void>(
      context: context,
      builder: (ctx) => _WebRhythmPacksDialog(model: model),
    );

class _SaveRhythmDialog extends StatefulWidget {
  const _SaveRhythmDialog({required this.initialName});

  final String initialName;

  @override
  State<_SaveRhythmDialog> createState() => _SaveRhythmDialogState();
}

class _SaveRhythmDialogState extends State<_SaveRhythmDialog> {
  late final TextEditingController _ctrl = TextEditingController(text: widget.initialName);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _ctrl.text.trim();
    if (name.isNotEmpty) Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(tr('Save Rhythm Preset')),
        content: SizedBox(
          width: 360,
          child: TextField(
            key: const ValueKey('rhythm-save-name-field'),
            controller: _ctrl,
            autofocus: true,
            maxLength: maxRhythmNameChars,
            decoration: InputDecoration(
              labelText: tr('Preset name'),
              hintText: tr('My groove'),
            ),
            onSubmitted: (_) => _submit(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(tr('Cancel')),
          ),
          FilledButton(
            key: const ValueKey('rhythm-save-confirm'),
            onPressed: _submit,
            child: Text(tr('Save')),
          ),
        ],
      );
}

class _WebRhythmPacksDialog extends StatefulWidget {
  const _WebRhythmPacksDialog({required this.model});

  final ChordsModel model;

  @override
  State<_WebRhythmPacksDialog> createState() => _WebRhythmPacksDialogState();
}

class _WebRhythmPacksDialogState extends State<_WebRhythmPacksDialog> {
  final _urlCtrl = TextEditingController();
  final _installedPackIds = <String>{};

  ChordsModel get m => widget.model;

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  Future<void> _importFromFile() async {
    String? path;
    try {
      path = await m.services.chooseFile(
        title: tr('Import rhythm preset'),
        filters: [
          (name: tr('Rhythm presets (*.json)'), patterns: const ['*.rhythm.json', '*.json']),
        ],
      );
    } on Object {
      if (mounted) m.notice(tr('Could not open the file chooser.'));
      return;
    }
    if (path == null || !mounted) return;
    try {
      final raw = readRegularNoFollow(path, maxBytes: maxRhythmDownloadBytes);
      if (raw.isEmpty) {
        if (mounted) m.notice(tr('Could not read the selected file.'));
        return;
      }
      if (!mounted) return;
      await m.importRhythmJson(raw);
    } on FileSystemException catch (e) {
      if (mounted) {
        m.notice(
          e.message.toLowerCase().contains('large') || e.message.toLowerCase().contains('limit')
              ? tr('That rhythm file is too large.')
              : tr('Could not read the selected file.'),
        );
      }
    } on Object {
      if (mounted) m.notice(tr('Could not read the selected file.'));
    }
  }

  Future<void> _importFromUrl() async {
    final raw = _urlCtrl.text.trim();
    if (raw.isEmpty) return;
    final imported = await m.importRhythmFromUrl(raw);
    if (imported.isNotEmpty && mounted) {
      _urlCtrl.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final marks = markColors(context);
    final radius = corners(context);

    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680, maxHeight: 620),
        child: ListenableBuilder(
          listenable: m,
          builder: (context, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(AppSpace.lg, AppSpace.md, AppSpace.sm, AppSpace.md),
                child: Row(
                  children: [
                    Icon(Icons.cloud_download_outlined, color: scheme.primary),
                    const SizedBox(width: AppSpace.sm),
                    Expanded(
                      child: Text(
                        tr('Web Rhythm Packs & Import'),
                        style: text.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    IconButton(
                      tooltip: tr('Close'),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(AppSpace.lg),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        tr('Curated Starter Packs'),
                        style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: AppSpace.sm),
                      for (final pack in curatedWebRhythmPacks) ...[
                        _buildPackCard(context, scheme, text, marks, radius, pack),
                        const SizedBox(height: AppSpace.md),
                      ],
                      const Divider(height: AppSpace.lg),
                      Text(
                        tr('Import from HTTPS URL'),
                        style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: AppSpace.xs),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const ValueKey('web-pack-url-field'),
                              controller: _urlCtrl,
                              // a pasted text longer than a URL may be is cut, never kept
                              maxLength: maxRhythmUrlChars,
                              maxLengthEnforcement: MaxLengthEnforcement.enforced,
                              decoration: const InputDecoration(
                                hintText: 'https://maprisma.com/chords/rhythms/pack.json',
                                counterText: '',
                              ),
                              onSubmitted: (_) {
                                if (!m.rhythmImportingWeb) unawaited(_importFromUrl());
                              },
                            ),
                          ),
                          const SizedBox(width: AppSpace.sm),
                          FilledButton.tonalIcon(
                            key: const ValueKey('web-pack-url-download'),
                            onPressed: m.rhythmImportingWeb ? null : () => unawaited(_importFromUrl()),
                            icon: m.rhythmImportingWeb
                                ? const SizedBox.square(
                                    dimension: 15,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.download_rounded, size: 17),
                            label: Text(tr('Download')),
                          ),
                        ],
                      ),
                      const SizedBox(height: AppSpace.md),
                      Row(
                        children: [
                          OutlinedButton.icon(
                            key: const ValueKey('web-pack-import-file'),
                            onPressed: () => unawaited(_importFromFile()),
                            icon: const Icon(Icons.folder_open_rounded, size: 17),
                            label: Text(tr('Import .rhythm.json file')),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpace.lg, vertical: AppSpace.sm),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(tr('Done')),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPackCard(
    BuildContext context,
    ColorScheme scheme,
    TextTheme text,
    MarkColors marks,
    double radius,
    WebRhythmPack pack,
  ) {
    final installed = _installedPackIds.contains(pack.id);
    return Container(
      padding: const EdgeInsets.all(AppSpace.md),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: AppSpace.sm,
            runSpacing: AppSpace.xs,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      pack.name,
                      style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  const SizedBox(width: AppSpace.xs),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      trf('{0} presets', [pack.previewPresets.length]),
                      style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
              FilledButton.tonalIcon(
                key: ValueKey('web-pack-install-${pack.id}'),
                onPressed: () {
                  final installedNow = m.installWebRhythmPack(pack);
                  if (installedNow.isNotEmpty) {
                    setState(() => _installedPackIds.add(pack.id));
                  }
                },
                style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                icon: Icon(installed ? Icons.check_rounded : Icons.library_add_outlined, size: 16),
                label: Text(installed ? tr('Added') : tr('Add Pack to Library')),
              ),
            ],
          ),
          const SizedBox(height: AppSpace.xs),
          Text(
            pack.description,
            style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: AppSpace.sm),
          for (final p in pack.previewPresets) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpace.xs),
              child: Row(
                children: [
                  IconButton(
                    key: ValueKey('web-pack-audition-${p.id}'),
                    tooltip: tr('Audition'),
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      (m.rhythmPlaying && m.activeRhythm.id == p.id)
                          ? Icons.stop_circle_rounded
                          : Icons.play_circle_outline_rounded,
                      size: 20,
                      color: (m.rhythmPlaying && m.activeRhythm.id == p.id) ? marks.running : scheme.primary,
                    ),
                    onPressed: () => unawaited(m.auditionRhythmPreset(p)),
                  ),
                  const SizedBox(width: AppSpace.xs),
                  Expanded(
                    flex: 4,
                    child: Text(
                      '${p.name} · ${p.timeSignatureLabel} · ${p.bpm.round()} BPM',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                  const SizedBox(width: AppSpace.sm),
                  SizedBox(
                    width: 112,
                    height: 24,
                    child: CustomPaint(
                      painter: RhythmMiniStripPainter(
                        preset: p,
                        scheme: scheme,
                        accentColor: scheme.primary,
                        warmColor: marks.update,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
