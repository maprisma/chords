// Tuner category page ("Stimmung / Tone Tuning") for Guitar, Violin, and Bass:
// interactive animated instrument headstock + vibrating standing-wave strings, precision
// cents arc gauge, live microphone pitch detection, and instrument-authentic reference tones.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'app_look.dart';
import 'core_bridge.dart';
import 'model.dart';
import 'theme.dart';
import 'tuner_painter.dart';

class TunerPage extends StatefulWidget {
  const TunerPage({super.key, required this.model, required this.noteNames, this.onBack});

  final ChordsModel model;
  final String noteNames;
  final VoidCallback? onBack;

  @override
  State<TunerPage> createState() => _TunerPageState();
}

class _TunerPageState extends State<TunerPage> with SingleTickerProviderStateMixin {
  final _anim = TunerAnimState();
  final _focus = FocusNode(debugLabel: 'tuner-page');
  Ticker? _ticker;
  Timer? _reducedHoldTimer;
  int? _reducedHoldIdx;
  Duration _lastTick = Duration.zero;
  double _targetCents = 0.0;
  double _inTuneHoldSec = 0.0;
  int? _inTuneStringIdx;
  int? _lastLockedTunedIdx;
  bool _reducedMotion = false;
  static final bool _isTest = Platform.environment['FLUTTER_TEST'] == 'true';

  ChordsModel get m => widget.model;
  NoteNaming get _naming => namingOf(widget.noteNames);

  @override
  void initState() {
    super.initState();
    m.addListener(_syncFromModel);
    _ticker = createTicker(_onTick);
    _syncFromModel();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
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
    m.removeListener(_syncFromModel);
    _reducedHoldTimer?.cancel();
    _ticker?.dispose();
    _focus.dispose();
    _anim.dispose();
    super.dispose();
  }

  TunerMatch? _currentMatch() => m.tunerMatch;

  void _cancelReducedHold() {
    _reducedHoldTimer?.cancel();
    _reducedHoldTimer = null;
    _reducedHoldIdx = null;
  }

  void _syncFromModel() {
    final match = _currentMatch();
    final playing = m.tunerPlayingString;

    if (match != null) {
      final nextIdx = match.isChromatic ? null : match.string.index;
      if (_inTuneStringIdx != nextIdx) {
        _inTuneStringIdx = nextIdx;
        _inTuneHoldSec = 0.0;
        _lastLockedTunedIdx = null;
      }
      _anim.voiced = true;
      _anim.activeString = nextIdx;
      _anim.direction = match.direction;
      _targetCents = match.gaugeCents;
      if (_reducedMotion || _isTest) {
        _anim.needleCents = _targetCents;
        _anim.lockGlow = match.inTune ? 1.0 : 0.0;
        _anim.amplitude = 0.7;
        if (match.inTune && !match.isChromatic) {
          final idx = match.string.index;
          if (_reducedHoldIdx != idx) {
            _cancelReducedHold();
            _reducedHoldIdx = idx;
            _reducedHoldTimer = Timer(const Duration(milliseconds: 350), () {
              if (!mounted) return;
              final cur = _currentMatch();
              if (cur != null && cur.inTune && !cur.isChromatic && cur.string.index == idx) {
                m.markTunerStringTuned(idx);
              }
            });
          }
        } else {
          _cancelReducedHold();
        }
      } else {
        _cancelReducedHold();
        if (!m.tunerHoldingDropout) {
          final rmsBoost = ((m.tunerEvent?.rms ?? 0.1) * 5.0).clamp(0.35, 1.0);
          if (_anim.amplitude < rmsBoost) _anim.amplitude = rmsBoost;
        }
      }
    } else if (playing != null) {
      _cancelReducedHold();
      _anim.voiced = false;
      _anim.activeString = playing;
      _anim.direction = null;
      _targetCents = 0.0;
      _inTuneHoldSec = 0.0;
      _inTuneStringIdx = null;
      _anim.amplitude = math.max(_anim.amplitude, 0.92);
      if (_reducedMotion || _isTest) {
        _anim.needleCents = 0.0;
        _anim.lockGlow = 0.0;
      }
    } else {
      _cancelReducedHold();
      _anim.voiced = false;
      _anim.direction = null;
      _anim.activeString = m.tunerLockedString;
      _targetCents = 0.0;
      _inTuneHoldSec = 0.0;
      _inTuneStringIdx = null;
      if (_reducedMotion || _isTest) {
        _anim.needleCents = 0.0;
        _anim.amplitude = 0.0;
        _anim.lockGlow = 0.0;
      }
    }
    _anim.notify();
    _updateTicker();
    if (mounted) setState(() {});
  }

  bool get _shouldAnimate {
    if (_reducedMotion || _isTest) return false;
    return m.tunerListening ||
        m.tunerPlayingString != null ||
        _anim.amplitude > 0.02 ||
        _anim.lockGlow > 0.02 ||
        _anim.ripple > 0.01 ||
        (_anim.needleCents - _targetCents).abs() > 0.15;
  }

  void _updateTicker() {
    final t = _ticker;
    if (t == null) return;
    if (_shouldAnimate) {
      if (!t.isActive) {
        _lastTick = Duration.zero;
        t.start();
      }
    } else if (t.isActive) {
      t.stop();
    }
  }

  void _onTick(Duration elapsed) {
    final dt = _lastTick == Duration.zero ? 0.016 : ((elapsed - _lastTick).inMicroseconds / 1e6).clamp(0.001, 0.05);
    _lastTick = elapsed;

    // Instrument-authentic vibration speed (bass slower/deeper, violin faster/shimmering).
    final waveSpeed = switch (m.tunerInstrument) {
      TunerInstrument.bass => 20.0,
      TunerInstrument.guitar => 28.0,
      TunerInstrument.ukulele => 32.0,
      TunerInstrument.violin => 36.0,
    };
    _anim.phase = (_anim.phase + dt * waveSpeed) % (math.pi * 200);
    _anim.bowProgress = (_anim.bowProgress + dt * 0.55) % 1.0;

    // Smooth spring-damped needle toward target cents.
    _anim.needleCents += (_targetCents - _anim.needleCents) * (1.0 - math.exp(-dt * 12.0));

    // Peg turn oscillation when flat/sharp.
    if (_anim.voiced && (_anim.direction == TunerDirection.flat || _anim.direction == TunerDirection.sharp)) {
      final dirSign = _anim.direction == TunerDirection.flat ? 1.0 : -1.0;
      _anim.pegAngle = dirSign * (0.45 + 0.55 * math.sin(elapsed.inMilliseconds / 180.0));
    } else {
      _anim.pegAngle *= math.exp(-dt * 8.0);
    }

    // String vibration sustain / natural decay.
    if (m.tunerPlayingString != null) {
      final floor = m.tunerInstrument == TunerInstrument.violin ? 0.78 : 0.35;
      _anim.amplitude = math.max(floor, _anim.amplitude * math.exp(-dt * 0.7));
    } else if (_anim.voiced && !m.tunerHoldingDropout) {
      final rmsLevel = ((m.tunerEvent?.rms ?? 0.08) * 5.0).clamp(0.30, 1.0);
      _anim.amplitude += (rmsLevel - _anim.amplitude) * (1.0 - math.exp(-dt * 8.0));
    } else if (_anim.voiced && m.tunerHoldingDropout) {
      // Gently decay amplitude while bridging a brief dropout on a fading string (e.g. high E4).
      _anim.amplitude = math.max(0.22, _anim.amplitude * math.exp(-dt * 1.8));
    } else {
      _anim.amplitude *= math.exp(-dt * 3.8);
      if (_anim.amplitude < 0.01) _anim.amplitude = 0.0;
    }

    // In-tune emerald lock-in glow & celebratory ripple after holding ±4 cents for 350 ms.
    final inTuneNow = _anim.voiced && _anim.direction == TunerDirection.inTune;
    if (inTuneNow) {
      _anim.lockGlow = (_anim.lockGlow + dt * 4.5).clamp(0.0, 1.0);
      // Pause (rather than reset) the hold accumulator during a brief dropout frame so a
      // fast-decaying high E4 string can still lock cleanly.
      if (!m.tunerHoldingDropout) {
        _inTuneHoldSec += dt;
      }
      final idx = _anim.activeString;
      if (_inTuneHoldSec >= 0.35 && idx != null && _lastLockedTunedIdx != idx) {
        _lastLockedTunedIdx = idx;
        _anim.ripple = 0.02;
        m.markTunerStringTuned(idx);
      }
    } else {
      _inTuneHoldSec = 0.0;
      _lastLockedTunedIdx = null;
      _anim.lockGlow = (_anim.lockGlow - dt * 3.0).clamp(0.0, 1.0);
    }

    if (_anim.ripple > 0.0) {
      _anim.ripple += dt * 1.45;
      if (_anim.ripple >= 1.0) _anim.ripple = 0.0;
    }

    _anim.notify();
    if (!_shouldAnimate) _ticker?.stop();
  }

  void _pluckString(int index, {bool lock = false}) {
    if (index < 0 || index >= m.tunerPreset.strings.length) return;
    if (lock) {
      m.setTunerLockedString(m.tunerLockedString == index ? null : index);
    }
    _anim.activeString = index;
    _anim.amplitude = 1.0;
    _anim.notify();
    _updateTicker();
    unawaited(m.playTunerString(index));
  }

  String _instrumentLabel(TunerInstrument inst) => switch (inst) {
    TunerInstrument.guitar => tr('Guitar'),
    TunerInstrument.violin => tr('Violin'),
    TunerInstrument.bass => tr('Bass'),
    TunerInstrument.ukulele => tr('Ukulele'),
  };

  String _presetLabel(TuningPreset preset) => switch (preset.id) {
    'guitar_standard' || 'violin_standard' || 'ukulele_standard' => tr('Standard'),
    'guitar_drop_d' => tr('Drop D'),
    'guitar_eb' => tr('Half-step down (Eb)'),
    'guitar_open_g' => tr('Open G'),
    'guitar_dadgad' => tr('DADGAD'),
    'violin_cross_a' => tr('Cross A (AEAE)'),
    'violin_gdad' => tr('GDAD'),
    'bass_standard_4' => tr('Standard (4-string)'),
    'bass_drop_d_4' => tr('Drop D (4-string)'),
    'bass_eb_4' => tr('Half-step down (4-string)'),
    'bass_standard_5' => tr('Standard (5-string)'),
    'ukulele_low_g' => tr('Low-G'),
    _ => preset.name,
  };

  IconData _instrumentIcon(TunerInstrument inst) => switch (inst) {
    TunerInstrument.guitar => Icons.music_note_rounded,
    TunerInstrument.violin => Icons.audiotrack_rounded,
    TunerInstrument.bass => Icons.waves_rounded,
    TunerInstrument.ukulele => Icons.queue_music_rounded,
  };

  String _instrumentHint(TunerInstrument inst) => switch (inst) {
    TunerInstrument.guitar => tr('Pluck an open string or tap any tuning peg to hear its reference tone.'),
    TunerInstrument.violin => tr('Bow an open string steadily or tap any wooden peg to hear its reference tone.'),
    TunerInstrument.bass => tr('Pluck a bass string cleanly near the neck or tap any cloverleaf key for its tone.'),
    TunerInstrument.ukulele => tr('Pluck an open ukulele string or tap any tuning peg to hear its reference tone.'),
  };

  KeyEventResult _handleKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isAltPressed || keys.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    // A focused button, chip, segment or dropdown keeps Space so keyboard activation works.
    final primary = FocusManager.instance.primaryFocus;
    final onControl = primary != null && primary != node;
    if (e.logicalKey == LogicalKeyboardKey.space) {
      if (onControl) return KeyEventResult.ignored;
      unawaited(m.toggleTuner());
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.keyR) {
      final idx = m.tunerLockedString ?? m.tunerPlayingString ?? 0;
      _pluckString(idx);
      return KeyEventResult.handled;
    }
    final preset = m.tunerPreset;
    for (var i = 0; i < preset.strings.length && i < 6; i++) {
      if (e.logicalKey.keyId == LogicalKeyboardKey.digit1.keyId + i) {
        // Keys 1..6 follow musician string number (1 = highest string, 6 = lowest string).
        final idx = preset.strings.length - 1 - i;
        if (idx >= 0 && idx < preset.strings.length) {
          _pluckString(idx);
          return KeyEventResult.handled;
        }
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final tunedColor = markColors(context).running;
    final preset = m.tunerPreset;
    final presets = presetsForInstrument(m.tunerInstrument);
    final match = _currentMatch();
    final radius = corners(context);

    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _handleKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
            WindowHeader(
              title: tr('Tuner'),
              subtitle: m.tunerChromatic
                  ? '${tr('Chromatic')} · ${trf('A4 = {0} Hz', [m.tunerA4Hz])}'
                  : '${_instrumentLabel(m.tunerInstrument)} · ${_presetLabel(preset)} (${preset.summary(naming: _naming)})',
              tr: tr,
              backKey: const ValueKey('tuner-back'),
              onBack: widget.onBack,
              actions: [
                if (m.tunerTunedStrings.isNotEmpty)
                  TextButton.icon(
                    key: const ValueKey('tuner-reset-progress'),
                    onPressed: m.resetTunerProgress,
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: Text(tr('Reset')),
                  ),
                FilledButton.icon(
                  key: const ValueKey('tuner-listen-btn'),
                  onPressed: m.tunerBusy ? null : () => unawaited(m.toggleTuner()),
                  style: m.tunerListening
                      ? FilledButton.styleFrom(backgroundColor: tunedColor, foregroundColor: onColor(tunedColor))
                      : null,
                  icon: m.tunerBusy
                      ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : Icon(m.tunerListening ? Icons.mic_off_rounded : Icons.mic_rounded, size: 18),
                  label: Text(m.tunerListening ? tr('Stop listening') : tr('Listen (Mic)')),
                ),
              ],
            ),
            const Divider(height: 1),
            Expanded(
              child: LayoutBuilder(
                builder: (context, box) {
                  final wide = box.maxWidth >= 840;
                  final fillPage = wide && box.maxHeight >= 600;
                  final instrumentBar = _buildInstrumentAndControlsBar(context, scheme, text, presets, radius, box.maxWidth - AppSpace.lg * 2);
                  final errorBanner = m.tunerError == null
                      ? null
                      : Container(
                          key: const ValueKey('tuner-error'),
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
                                  m.tunerError!,
                                  style: text.bodySmall?.copyWith(color: scheme.onErrorContainer),
                                ),
                              ),
                            ],
                          ),
                        );

                  if (fillPage) {
                    final stageCard = _buildAnimatedStageCard(context, scheme, text, tunedColor, radius, fillHeight: true);
                    final meterPanel = _buildMeterAndStringsPanel(context, scheme, text, tunedColor, match, radius, fillHeight: true);
                    return Padding(
                      padding: const EdgeInsets.all(AppSpace.lg),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          instrumentBar,
                          const SizedBox(height: AppSpace.md),
                          ?errorBanner,
                          Expanded(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(flex: 11, child: stageCard),
                                const SizedBox(width: AppSpace.md),
                                Expanded(flex: 10, child: meterPanel),
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  }

                  final compactStageH = (box.maxHeight * 0.48).clamp(240.0, 360.0);
                  final compactGaugeH = (box.maxHeight * 0.24).clamp(115.0, 160.0);
                  final stageCard = _buildAnimatedStageCard(
                    context,
                    scheme,
                    text,
                    tunedColor,
                    radius,
                    fillHeight: false,
                    fixedStageHeight: compactStageH,
                  );
                  final meterPanel = _buildMeterAndStringsPanel(
                    context,
                    scheme,
                    text,
                    tunedColor,
                    match,
                    radius,
                    fillHeight: false,
                    fixedGaugeHeight: compactGaugeH,
                  );

                  return SingleChildScrollView(
                    padding: const EdgeInsets.all(AppSpace.lg),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        instrumentBar,
                        const SizedBox(height: AppSpace.md),
                        ?errorBanner,
                        if (wide)
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(flex: 11, child: stageCard),
                              const SizedBox(width: AppSpace.md),
                              Expanded(flex: 10, child: meterPanel),
                            ],
                          )
                        else ...[
                          stageCard,
                          const SizedBox(height: AppSpace.md),
                          meterPanel,
                        ],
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

  Widget _buildInstrumentAndControlsBar(
    BuildContext context,
    ColorScheme scheme,
    TextTheme text,
    List<TuningPreset> presets,
    double radius,
    double availW,
  ) {
    const barHeight = 38.0;
    final dropMaxW = math.max(160.0, math.min(340.0, availW));
    return Wrap(
      spacing: AppSpace.sm,
      runSpacing: AppSpace.sm,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        // Instrument selector (Guitar, Violin, Bass).
        SizedBox(
          height: barHeight,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: SegmentedButton<TunerInstrument>(
              key: const ValueKey('tuner-instrument-selector'),
              showSelectedIcon: false,
              style: SegmentedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              segments: [
                for (final inst in TunerInstrument.values)
                  ButtonSegment<TunerInstrument>(
                    value: inst,
                    icon: Icon(_instrumentIcon(inst), size: 17),
                    label: Text(_instrumentLabel(inst)),
                  ),
              ],
              selected: {m.tunerInstrument},
              onSelectionChanged: (sel) => m.setTunerInstrument(sel.first),
            ),
          ),
        ),
        // Tuning preset selector.
        Container(
          height: barHeight,
          width: dropMaxW,
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: const ValueKey('tuner-preset-dropdown'),
              value: m.tunerPreset.id,
              isDense: true,
              isExpanded: true,
              borderRadius: BorderRadius.circular(radius),
              items: [
                for (final p in presets)
                  DropdownMenuItem<String>(
                    value: p.id,
                    child: Text(
                      '${_presetLabel(p)}  (${p.summary(naming: _naming)})',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodyMedium,
                    ),
                  ),
              ],
              onChanged: (id) {
                if (id != null) m.setTunerPreset(presetById(id, fallbackInstrument: m.tunerInstrument));
              },
            ),
          ),
        ),
        // Concert pitch A4 control (430–450 Hz).
        Container(
          key: const ValueKey('tuner-a4-control'),
          height: barHeight,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Text(
                trf('A4 = {0} Hz', [m.tunerA4Hz]),
                style: text.labelMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                key: const ValueKey('tuner-a4-minus'),
                tooltip: tr('Lower concert pitch'),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 26, height: 26),
                icon: const Icon(Icons.remove, size: 16),
                onPressed: m.tunerA4Hz > 430 ? () => m.setTunerA4Hz(m.tunerA4Hz - 1) : null,
              ),
              IconButton(
                key: const ValueKey('tuner-a4-plus'),
                tooltip: tr('Raise concert pitch'),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 26, height: 26),
                icon: const Icon(Icons.add, size: 16),
                onPressed: m.tunerA4Hz < 450 ? () => m.setTunerA4Hz(m.tunerA4Hz + 1) : null,
              ),
              const SizedBox(width: 2),
              for (final presetHz in const [432, 440, 442])
                Padding(
                  padding: const EdgeInsets.only(left: 2),
                  child: InkWell(
                    key: ValueKey('tuner-a4-$presetHz'),
                    onTap: () => m.setTunerA4Hz(presetHz),
                    borderRadius: BorderRadius.circular(999),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: m.tunerA4Hz == presetHz ? scheme.primary : scheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '$presetHz',
                        style: text.labelSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: m.tunerA4Hz == presetHz ? scheme.onPrimary : scheme.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildAnimatedStageCard(
    BuildContext context,
    ColorScheme scheme,
    TextTheme text,
    Color tunedColor,
    double radius, {
    bool fillHeight = false,
    double fixedStageHeight = 320.0,
  }) {
    final preset = m.tunerPreset;
    final tunedCount = m.tunerTunedStrings.length;
    final allTuned = tunedCount >= preset.strings.length && preset.strings.isNotEmpty;

    final stageCanvas = LayoutBuilder(
      builder: (context, stageBox) {
        final h = stageBox.hasBoundedHeight && stageBox.maxHeight.isFinite
            ? math.max(160.0, stageBox.maxHeight)
            : fixedStageHeight;
        final stageSize = Size(stageBox.maxWidth, h);
        return MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) {
              _focus.requestFocus();
              final g = InstrumentStageGeometry(
                size: stageSize,
                instrument: m.tunerInstrument,
                stringCount: preset.strings.length,
              );
              final hit = g.hitTest(details.localPosition);
              if (hit != null) {
                _pluckString(hit);
              }
            },
            child: CustomPaint(
              key: ValueKey('tuner-stage-${m.tunerInstrument.id}'),
              size: stageSize,
              painter: InstrumentTunerPainter(
                anim: _anim,
                instrument: m.tunerInstrument,
                preset: preset,
                naming: _naming,
                scheme: scheme,
                tunedColor: tunedColor,
                tunedStrings: Set<int>.unmodifiable(m.tunerTunedStrings),
                lockedString: m.tunerLockedString,
                playingString: m.tunerPlayingString,
                labelStyle: text.labelSmall!,
                tightenLabel: tr('Tighten'),
                loosenLabel: tr('Loosen'),
                reducedMotion: _reducedMotion || _isTest,
              ),
            ),
          ),
        );
      },
    );

    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(color: allTuned ? tunedColor.withValues(alpha: 0.65) : scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(AppSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(_instrumentIcon(m.tunerInstrument), size: 18, color: scheme.primary),
                const SizedBox(width: AppSpace.xs),
                Expanded(
                  child: Text(
                    _instrumentLabel(m.tunerInstrument),
                    style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                Container(
                  key: const ValueKey('tuner-progress-pill'),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                  decoration: BoxDecoration(
                    color: allTuned ? tunedColor.withValues(alpha: 0.18) : scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: allTuned ? tunedColor : scheme.outlineVariant),
                  ),
                  child: Text(
                    allTuned
                        ? tr('All strings in tune!')
                        : trf('{0}/{1} tuned', [tunedCount, preset.strings.length]),
                    style: text.labelSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: allTuned ? tunedColor : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpace.sm),
            if (fillHeight) Expanded(child: stageCanvas) else SizedBox(height: fixedStageHeight, child: stageCanvas),
            const SizedBox(height: AppSpace.xs),
            Text(
              _instrumentHint(m.tunerInstrument),
              textAlign: TextAlign.center,
              style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMeterAndStringsPanel(
    BuildContext context,
    ColorScheme scheme,
    TextTheme text,
    Color tunedColor,
    TunerMatch? match,
    double radius, {
    bool fillHeight = false,
    double fixedGaugeHeight = 150.0,
  }) {
    final preset = m.tunerPreset;
    final matchedIdx = (match != null && !match.isChromatic) ? match.string.index : null;
    final activeIdx = matchedIdx ?? m.tunerPlayingString ?? m.tunerLockedString;
    final activeString = activeIdx != null && activeIdx >= 0 && activeIdx < preset.strings.length ? preset.strings[activeIdx] : null;
    final targetHz = match?.targetHz ?? activeString?.hz(a4Hz: m.tunerA4Hz.toDouble());

    final Color statusColor;
    final String statusText;
    if (match != null) {
      switch (match.direction) {
        case TunerDirection.inTune:
          statusColor = tunedColor;
          statusText = tr('In tune!');
        case TunerDirection.flat:
          statusColor = const Color(0xFF3B82F6);
          statusText = tr('Too low — tighten');
        case TunerDirection.sharp:
          statusColor = const Color(0xFFEF6C2E);
          statusText = tr('Too high — loosen');
      }
    } else if (m.tunerPlayingString != null && activeString != null) {
      statusColor = scheme.primary;
      statusText = trf('Playing reference {0}', [activeString.label(naming: _naming)]);
    } else if (m.tunerListening) {
      statusColor = scheme.onSurfaceVariant;
      statusText = m.tunerChromatic
          ? tr('Listening (Chromatic) — play any note…')
          : tr('Listening — play an open string…');
    } else {
      statusColor = scheme.onSurfaceVariant;
      statusText = tr('Tap a string to hear it, or press Listen (Mic).');
    }

    final noteBig = (match != null && match.isChromatic)
        ? formatMidiNote(match.detectedMidi, naming: _naming)
        : (activeString != null
            ? activeString.label(naming: _naming)
            : (match != null ? formatMidiNote(match.detectedMidi, naming: _naming) : '—'));
    final hzLine = match != null
        ? '${match.hz.toStringAsFixed(1)} Hz  /  ${match.targetHz.toStringAsFixed(1)} Hz'
        : (targetHz != null ? '${targetHz.toStringAsFixed(1)} Hz' : trf('A4 = {0} Hz', [m.tunerA4Hz]));
    final centsLine = match != null
        ? '${match.cents >= 0 ? '+' : ''}${match.cents.toStringAsFixed(1)} ¢'
        : (m.tunerListening ? '0.0 ¢' : '');

    final rms = m.tunerListening ? (m.tunerEvent?.rms ?? 0.0) : 0.0;

    final gaugeCanvas = CustomPaint(
      key: const ValueKey('tuner-cents-gauge'),
      size: Size.infinite,
      painter: TunerGaugePainter(
        anim: _anim,
        scheme: scheme,
        tunedColor: tunedColor,
        labelStyle: text.labelSmall!,
        reducedMotion: _reducedMotion || _isTest,
      ),
    );

    final gaugeCard = Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(color: match?.inTune == true ? tunedColor.withValues(alpha: 0.7) : scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (fillHeight) Expanded(child: gaugeCanvas) else SizedBox(height: fixedGaugeHeight, child: gaugeCanvas),
            const SizedBox(height: AppSpace.xs),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text(
                      noteBig,
                      key: const ValueKey('tuner-note-readout'),
                      style: text.displaySmall?.copyWith(
                        fontWeight: FontWeight.w800,
                        color: match != null ? statusColor : scheme.onSurface,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    if (centsLine.isNotEmpty) ...[
                      const SizedBox(width: AppSpace.sm),
                      Text(
                        centsLine,
                        key: const ValueKey('tuner-cents-readout'),
                        style: text.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: statusColor,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  hzLine,
                  textAlign: TextAlign.center,
                  style: text.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: AppSpace.sm),
                Center(
                  child: Container(
                    key: const ValueKey('tuner-status-pill'),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                    decoration: BoxDecoration(
                      color: statusColor.withValues(alpha: match != null ? 0.16 : 0.08),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: statusColor.withValues(alpha: match != null ? 0.55 : 0.22)),
                    ),
                    child: Text(
                      statusText,
                      style: text.labelMedium?.copyWith(color: statusColor, fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
                if (m.tunerListening) ...[
                  const SizedBox(height: AppSpace.sm),
                  Row(
                    children: [
                      Icon(Icons.graphic_eq_rounded, size: 14, color: scheme.onSurfaceVariant),
                      const SizedBox(width: 6),
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(999),
                          child: LinearProgressIndicator(
                            key: const ValueKey('tuner-mic-level'),
                            value: (rms * 5.0).clamp(0.0, 1.0),
                            minHeight: 5,
                            backgroundColor: scheme.surfaceContainerHighest,
                            color: match?.inTune == true ? tunedColor : scheme.primary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
          ],
        ),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (fillHeight) Expanded(child: gaugeCard) else gaugeCard,
        const SizedBox(height: AppSpace.md),

        // Open strings & Reference tone controls card.
        Material(
          color: scheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
            side: BorderSide(color: scheme.outlineVariant),
          ),
          child: Padding(
            padding: const EdgeInsets.all(AppSpace.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(tr('Strings'), style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        ChoiceChip(
                          key: const ValueKey('tuner-auto-chip'),
                          label: Text(tr('Auto')),
                          selected: !m.tunerChromatic && m.tunerLockedString == null,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => m.setTunerLockedString(null),
                        ),
                        ChoiceChip(
                          key: const ValueKey('tuner-chromatic-chip'),
                          label: Text(tr('Chromatic')),
                          selected: m.tunerChromatic,
                          visualDensity: VisualDensity.compact,
                          onSelected: (v) => m.setTunerChromatic(v),
                        ),
                        FilterChip(
                          key: const ValueKey('tuner-repeat-chip'),
                          avatar: const Icon(Icons.repeat_rounded, size: 15),
                          label: Text(tr('Repeat tone')),
                          selected: m.tunerRepeatTone,
                          visualDensity: VisualDensity.compact,
                          onSelected: m.setTunerRepeatTone,
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: AppSpace.sm),
                LayoutBuilder(
                  builder: (context, sBox) {
                    final n = preset.strings.length;
                    final canFitRow = sBox.maxWidth >= n * 64.0 + (n - 1) * AppSpace.xs;
                    if (canFitRow) {
                      return Row(
                        children: [
                          for (var i = 0; i < n; i++) ...[
                            if (i > 0) const SizedBox(width: AppSpace.xs),
                            Expanded(
                              child: _StringButton(
                                key: ValueKey('tuner-string-${preset.strings[i].index}'),
                                string: preset.strings[i],
                                naming: _naming,
                                hz: preset.strings[i].hz(a4Hz: m.tunerA4Hz.toDouble()),
                                selected: m.tunerLockedString == preset.strings[i].index,
                                playing: m.tunerPlayingString == preset.strings[i].index,
                                active: activeIdx == preset.strings[i].index,
                                tuned: m.tunerTunedStrings.contains(preset.strings[i].index),
                                tunedColor: tunedColor,
                                onTap: () {
                                  m.setTunerLockedString(preset.strings[i].index);
                                  _pluckString(preset.strings[i].index);
                                },
                              ),
                            ),
                          ],
                        ],
                      );
                    }
                    return Wrap(
                      spacing: AppSpace.xs,
                      runSpacing: AppSpace.xs,
                      alignment: WrapAlignment.center,
                      children: [
                        for (final s in preset.strings)
                          _StringButton(
                            key: ValueKey('tuner-string-${s.index}'),
                            string: s,
                            naming: _naming,
                            hz: s.hz(a4Hz: m.tunerA4Hz.toDouble()),
                            selected: m.tunerLockedString == s.index,
                            playing: m.tunerPlayingString == s.index,
                            active: activeIdx == s.index,
                            tuned: m.tunerTunedStrings.contains(s.index),
                            tunedColor: tunedColor,
                            onTap: () {
                              m.setTunerLockedString(s.index);
                              _pluckString(s.index);
                            },
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: AppSpace.sm),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        key: const ValueKey('tuner-play-ref-btn'),
                        onPressed: () {
                          if (m.tunerPlayingString != null) {
                            unawaited(m.stopTunerTone());
                          } else {
                            _pluckString(m.tunerLockedString ?? 0);
                          }
                        },
                        icon: Icon(m.tunerPlayingString != null ? Icons.stop_rounded : Icons.volume_up_rounded, size: 18),
                        label: Text(m.tunerPlayingString != null ? tr('Stop tone') : tr('Play reference tone')),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _StringButton extends StatelessWidget {
  const _StringButton({
    super.key,
    required this.string,
    required this.naming,
    required this.hz,
    required this.selected,
    required this.playing,
    required this.active,
    required this.tuned,
    required this.tunedColor,
    required this.onTap,
  });

  final TunerString string;
  final NoteNaming naming;
  final double hz;
  final bool selected, playing, active, tuned;
  final Color tunedColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final bg = playing || selected
        ? scheme.primaryContainer
        : (tuned ? tunedColor.withValues(alpha: 0.14) : scheme.surfaceContainerHigh);
    final border = playing || selected
        ? scheme.primary
        : (tuned ? tunedColor : (active ? scheme.primary.withValues(alpha: 0.55) : scheme.outlineVariant));
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(corners(context)),
      child: Container(
        constraints: const BoxConstraints(minWidth: 56),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(corners(context)),
          border: Border.all(color: border, width: selected || playing ? 1.8 : 1.0),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  string.label(naming: naming),
                  style: text.titleSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: playing || selected ? scheme.onPrimaryContainer : scheme.onSurface,
                  ),
                ),
                if (tuned) ...[
                  const SizedBox(width: 3),
                  Icon(Icons.check_circle_rounded, size: 14, color: tunedColor),
                ] else if (playing) ...[
                  const SizedBox(width: 3),
                  Icon(Icons.volume_up_rounded, size: 14, color: scheme.primary),
                ] else if (selected) ...[
                  const SizedBox(width: 3),
                  Icon(Icons.lock_rounded, size: 12, color: scheme.onPrimaryContainer),
                ],
              ],
            ),
            const SizedBox(height: 1),
            Text(
              '${hz.toStringAsFixed(1)} Hz',
              style: text.labelSmall?.copyWith(
                fontSize: 10,
                color: scheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
