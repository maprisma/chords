// Ask AI page: Maprisma-style interactive prompt composer with multi-instrument support,
// categories, prompt help cards, clickable example suggestions (clicking fills the box;
// only Ask sends), open-song context, dictation, and bounded answers.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:maprisma_ui/voice.dart';

import 'ai_destination.dart';
import 'app_look.dart';
import 'core_bridge.dart';
import 'labels.dart';
import 'model.dart';
import 'rhythm_painter.dart' show RhythmMiniStripPainter;
import 'suggested_videos_card.dart';
import 'theme.dart';

/// Categories of Ask AI in Maprisma Chords (modeled after Maprisma's Ask AI).
const askAiCategories = <(String, IconData, String)>[
  ('songs', Icons.library_music_outlined, 'Songs'),
  ('chords', Icons.grid_on_outlined, 'Chords & voicings'),
  ('rhythm', Icons.music_note_outlined, 'Rhythm & groove'),
  ('practice', Icons.school_outlined, 'Practice coach'),
];

/// Supported instruments for Ask AI coaching context.
const askAiInstruments = <String>[
  'all',
  'guitar',
  'keys',
  'violin',
  'saxophone',
  'trumpet',
  'flute',
  'bass',
  'drums',
];

class AskAiPage extends StatefulWidget {
  const AskAiPage({
    super.key,
    required this.model,
    required this.settings,
    required this.onBack,
    required this.onOpenSheet,
    this.onSetting,
    this.onOpenRhythm,
    this.onOpenSettings,
    this.initialPrompt,
    this.initialCategory,
    this.promptTrigger = 0,
  });

  final ChordsModel model;
  final Map<String, dynamic> settings;
  final VoidCallback onBack;
  final VoidCallback onOpenSheet;
  final void Function(String key, Object? value)? onSetting;
  final VoidCallback? onOpenRhythm;
  final VoidCallback? onOpenSettings;
  final String? initialPrompt;
  final String? initialCategory;
  final int promptTrigger;

  @override
  State<AskAiPage> createState() => _AskAiPageState();
}

class _AskAiPageState extends State<AskAiPage> {
  final _prompt = TextEditingController();
  final _focus = FocusNode(debugLabel: 'ask-ai-prompt');
  late String _category = _settled(_validCategory(widget.initialCategory) ?? (widget.model.hasSong ? 'chords' : 'songs'));
  late String _instrument = _initialInstrument();

  String _initialInstrument() {
    final s = widget.model.soloInstrument;
    if (s == 'guitar1' || s == 'guitar2' || s == 'guitar3') return 'guitar';
    return askAiInstruments.contains(s) ? s : 'all';
  }

  static String? _validCategory(String? c) => askAiCategories.any((e) => e.$1 == c) ? c : null;

  /// A song look-up or a coach question runs (whichever category is shown): the page then
  /// stays on that request's category, so its Cancel and progress stay on screen and no second
  /// kind of request starts beside it.
  static bool _requestRuns(ChordsModel m) => m.job?.stage == 'ai' || m.askingCoach;

  /// [wanted], or the running request's category while one runs.
  String _settled(String wanted) {
    final m = widget.model;
    if (m.job?.stage == 'ai') return 'songs';
    if (m.askingCoach) return _validCategory(m.coachCategory) ?? (wanted == 'songs' ? 'chords' : wanted);
    return wanted;
  }

  @override
  void initState() {
    super.initState();
    // as in didUpdateWidget: a prompt meant for another category than the running request's
    // is not put into the field (it would be sent to the wrong category)
    final cat = _validCategory(widget.initialCategory);
    final kept = cat != null && _settled(cat) != cat;
    if (!kept && widget.initialPrompt != null && widget.initialPrompt!.isNotEmpty) {
      _prompt.text = widget.initialPrompt!;
      _prompt.selection = TextSelection.collapsed(offset: _prompt.text.length);
    }
    widget.model.addListener(_changed);
    // the helpers again (not under a running question): the page names the helper the next
    // question really uses, also when an agent signed in or a model server started since the last check
    if (!widget.model.aiBusy) unawaited(widget.model.refreshAiHelpers());
  }

  @override
  void didUpdateWidget(AskAiPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.promptTrigger != oldWidget.promptTrigger && widget.promptTrigger > 0) {
      final cat = _validCategory(widget.initialCategory);
      // while a request runs the page stays on its category; a prompt meant for another one
      // is not put into the field either (it would be sent to the wrong category)
      final kept = cat != null && _settled(cat) != cat;
      if (cat != null) _category = _settled(cat);
      if (!kept && widget.initialPrompt != null && widget.initialPrompt!.isNotEmpty) {
        _prompt.text = widget.initialPrompt!;
        _prompt.selection = TextSelection.collapsed(offset: _prompt.text.length);
      }
      _focus.requestFocus();
    }
  }

  @override
  void dispose() {
    widget.model.removeListener(_changed);
    _prompt.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _changed() {
    // a request started from outside the page (a song look-up from the Library's notice, a
    // coach question …) moves the page to that request's category, so its progress and Cancel
    // show and the other categories rest
    if (mounted) setState(() => _category = _settled(_category));
  }

  String _about(String cat) => switch (cat) {
    'songs' => tr('Look up chords, song structure and importable videos/streams by title and artist (never lyrics).'),
    'chords' => tr('Ask for easier chord voicings, guitar grips, piano inversions or smooth transitions.'),
    'rhythm' => tr('Get strumming patterns, piano comping, bass lines, drum grooves and timing tips.'),
    _ => tr('Build a short practice routine, improve tone or intonation, or master tricky bars.'),
  };

  String _hint(String cat) => switch (cat) {
    'songs' => tr('Title and artist, e.g. “Knockin’ on Heaven’s Door – Bob Dylan”'),
    'chords' => tr('Ask about chord shapes, piano voicings, fingerings or transitions…'),
    'rhythm' => tr('Ask for a strumming pattern, groove or rhythm feel…'),
    _ => tr('Ask your practice coach…'),
  };

  List<(IconData, String)> _examples(String cat) => switch (cat) {
    'songs' => const [
      (Icons.library_music_outlined, 'Blowin’ in the Wind – Bob Dylan'),
      (Icons.library_music_outlined, 'Take Five – Dave Brubeck'),
      (Icons.library_music_outlined, 'Knockin’ on Heaven’s Door – Bob Dylan'),
      (Icons.library_music_outlined, 'Autumn Leaves – Joseph Kosma'),
    ],
    'chords' => [
      if (_barreChord() case final hard?) (Icons.grid_on_outlined, trf('How do I play {0} without a full barre?', [hard])),
      (Icons.piano_outlined, tr('Easy piano voicings and left-hand bass for this song’s chords')),
      (Icons.swap_horiz, tr('How do I switch smoothly between G, Em, C and D?')),
      (Icons.tune, tr('Best key or capo position to play this song easily')),
    ],
    'rhythm' => [
      (Icons.graphic_eq, tr('Create a 5/4 Take Five jazz groove preset')),
      (Icons.music_note_outlined, tr('Create a playable rhythm preset for this song')),
      (Icons.waves, tr('Reggae off-beat skank strumming preset at 84 BPM')),
      (Icons.timer_outlined, tr('6/8 Irish folk ballad strumming pattern preset')),
    ],
    _ => [
      (Icons.school_outlined, tr('Give me a 10-minute practice plan for this song')),
      (Icons.music_note, tr('Tips for clean violin bowing, intonation and vibrato on solos')),
      (Icons.air, tr('Articulation and breathing tips for saxophone or trumpet solos')),
      (Icons.repeat, tr('How to practise a tricky solo or chord change with an A–B loop')),
    ],
  };

  /// The open song's first barre chord as it is played (none when every chord is open); with
  /// no song, the classic F#m.
  String? _barreChord() {
    final m = widget.model;
    final names = namingOf(widget.settings['note_names'] as String?);
    final s = m.sheet;
    if (!m.hasSong || s == null) return chordName(Chord.parse('F#m'), names);
    for (final c in s.played.distinctChords) {
      if (GuitarShapes.shapeFor(c)?.barre != null) return chordName(c, names);
    }
    return null;
  }

  void _fillExample(String text) {
    _prompt.text = text;
    _prompt.selection = TextSelection.collapsed(offset: text.length);
    _focus.requestFocus();
  }

  /// Ask or Enter: [shown] is the helper the pinned destination notice named in the frame the
  /// click landed on (taken in [build]), never one found after it; [songFields] the song details
  /// that notice listed for the song [songId] (a coach question sends no other).
  Future<void> _send(ShownHelper shown, List<String> songFields, String? songId) async {
    final text = _prompt.text.trim();
    if (text.isEmpty) return;
    final m = widget.model;
    // Ask AI off, or another Ask AI request (tips, a chord check …) runs: nothing is sent (the
    // field and Ask are off too)
    if (!m.aiPossible || m.aiBusy) return;
    if (_category == 'songs') {
      if (m.busy) return;
      await m.askAiForSong(text, shown: shown);
      return;
    }
    final lang = widget.settings['language'] as String?;
    await m.askGuitarCoach(text, category: _category, instrument: _instrument, language: lang, shown: shown, shownContext: songFields, shownSongId: songId);
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.model;
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final r = cornerSizes(context).control;
    final running = _category == 'songs' ? (m.job?.stage == 'ai') : m.askingCoach;
    final anyRunning = _requestRuns(m);
    final off = !m.aiPossible;
    // the composer rests while any Ask AI request runs (also tips or a chord check started on
    // the Sheet page): the helper answers one request at a time
    final resting = off || m.aiBusy;
    final noteNames = namingOf(widget.settings['note_names'] as String?);
    final catEntry = askAiCategories.firstWhere((e) => e.$1 == _category, orElse: () => askAiCategories.first);
    final examples = _examples(_category);
    // the helper the pinned destination notice below names in this frame (none while it is not
    // shown): every send of this page (Ask, Enter, tips, the chord check) is bound to it at the
    // click, so a helper check finishing between this frame, the click and the Ask sends nothing
    // instead of asking a helper the page never named (1.7.10)
    final destination = m.aiPossible && m.aiSendsTo != null;
    final shown = destination ? m.aiHelperShown : ChordsModel.noHelperShown;
    // the song details a coach question of this frame carries, listed in the pinned notice; the
    // send carries only these (1.7.12)
    final songFields = destination && _category != 'songs' ? m.coachContextFields() : const <String>[];
    final songId = songFields.isEmpty ? null : m.currentId;

    return Column(
      key: const ValueKey('ask-ai-page'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        WindowHeader(
          title: tr('Ask AI'),
          subtitle: tr('Multi-instrument coach, song lookup, voicings and rhythm help.'),
          tr: tr,
          backKey: const ValueKey('ask-ai-back'),
          onBack: widget.onBack,
        ),
        if (running) const LinearProgressIndicator(key: ValueKey('ask-ai-loading'), minHeight: 3),
        // where every question of this page goes, with the forwarding warning: pinned above the
        // scrolling page (it never scrolls away from the Ask button) and always shown while a
        // helper is ready (the token hint's switch and ✕ never hide it)
        if (destination)
          Padding(
            padding: const EdgeInsets.fromLTRB(AppSpace.lg, AppSpace.sm, AppSpace.lg, 0),
            child: AiDestination(model: m, keyPrefix: 'ask-ai', payload: songContextNotice(songFields)),
          ),
        Expanded(
          child: ListView(
            key: const ValueKey('ask-ai-scroll'),
            padding: const EdgeInsets.all(AppSpace.lg),
            children: [
              // 0. Direct AI helper selector + what a question costs (or why Ask AI is off)
              _topAiBar(context, m, r),
              const SizedBox(height: AppSpace.sm),
              // 1. Category selector (exact Maprisma Ask AI pattern)
              Wrap(
                key: const ValueKey('ask-categories'),
                spacing: AppSpace.sm,
                runSpacing: AppSpace.sm,
                children: [
                  for (final (id, icon, label) in askAiCategories)
                    ChoiceChip(
                      key: ValueKey('ask-category-$id'),
                      selected: _category == id,
                      avatar: Icon(icon, size: 16),
                      label: Text(tr(label)),
                      // no other category while a request runs (see _requestRuns)
                      onSelected: anyRunning && _category != id
                          ? null
                          : (_) {
                              setState(() => _category = id);
                              _focus.requestFocus();
                            },
                    ),
                ],
              ),
              if (_category != 'songs') ...[
                const SizedBox(height: AppSpace.xs),
                Wrap(
                  key: const ValueKey('ask-instruments'),
                  spacing: AppSpace.xs,
                  runSpacing: AppSpace.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('${tr('Instrument')}:', style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600)),
                    for (final inst in askAiInstruments)
                      ChoiceChip(
                        key: ValueKey('ask-inst-$inst'),
                        visualDensity: VisualDensity.compact,
                        selected: _instrument == inst,
                        label: Text(instrumentDisplayName(inst), style: text.labelSmall),
                        onSelected: (_) => setState(() => _instrument = inst),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: AppSpace.sm),

              // 2. Category prompt help & clickable examples card
              Container(
                key: ValueKey('ask-category-card-$_category'),
                padding: const EdgeInsets.fromLTRB(AppSpace.md, AppSpace.sm, AppSpace.md, AppSpace.md),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(r),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(catEntry.$2, size: 16, color: scheme.primary),
                        const SizedBox(width: AppSpace.sm),
                        Expanded(
                          child: Text(
                            tr(catEntry.$3),
                            style: text.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${_about(_category)} ${tr('Only Ask or Enter sends the question.')}',
                      style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: AppSpace.sm),
                    Wrap(
                      key: ValueKey('ask-presets-$_category'),
                      spacing: AppSpace.xs,
                      runSpacing: AppSpace.xs,
                      children: [
                        for (var i = 0; i < examples.length; i++)
                          ActionChip(
                            key: ValueKey('ask-example-$_category-$i'),
                            avatar: Icon(examples[i].$1, size: 15, color: scheme.primary),
                            label: Text(examples[i].$2, style: text.bodySmall),
                            visualDensity: VisualDensity.compact,
                            onPressed: resting ? null : () => _fillExample(examples[i].$2),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: AppSpace.md),

              // 3. Open song context card (when a song is loaded)
              if (m.hasSong && m.sheet != null) ...[
                _songContextCard(context, m, noteNames, r, shown),
                const SizedBox(height: AppSpace.md),
              ],

              // 4. Prompt composer (with MicButton dictation + Ask / Cancel)
              Container(
                padding: const EdgeInsets.all(AppSpace.md),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(r),
                  border: Border.all(color: running ? scheme.primary.withValues(alpha: .55) : scheme.outlineVariant),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      key: const ValueKey('ask-ai-field'),
                      controller: _prompt,
                      focusNode: _focus,
                      enabled: !resting,
                      minLines: 1,
                      maxLines: 3,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => unawaited(_send(shown, songFields, songId)),
                      decoration: InputDecoration(
                        hintText: _hint(_category),
                        prefixIcon: const Icon(Icons.auto_awesome_outlined, size: 18),
                        suffixIcon: MicButton(
                          appId: 'com.maprisma.Chords',
                          tr: tr,
                          controller: _prompt,
                          focusNode: _focus,
                          enabled: !resting,
                        ),
                      ),
                    ),
                    const SizedBox(height: AppSpace.sm),
                    Row(
                      children: [
                        Expanded(
                          child: Wrap(
                            spacing: AppSpace.sm,
                            runSpacing: 2,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                () {
                                  final use = m.aiHelperInUse;
                                  if (use != null) return trf('AI: {0} · Never returns lyrics.', [ChordsModel.helperDestination(use)]);
                                  // the chosen helper is down: Ask AI stops, it never asks another one
                                  final missing = m.aiHelperUnavailable;
                                  if (missing != null) {
                                    return trf('{0} is not available. Start it or choose another helper in Settings › AI.', [missing]);
                                  }
                                  return tr('Uses the AI agent or LLM chosen in Settings › AI. Never returns lyrics.');
                                }(),
                                style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                              if (widget.onOpenSettings != null)
                                TextButton(
                                  key: const ValueKey('ask-ai-change-helper'),
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(horizontal: 6),
                                    minimumSize: Size.zero,
                                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  onPressed: widget.onOpenSettings,
                                  child: Text(tr('Change'), style: text.labelSmall?.copyWith(color: accentText(context), fontWeight: FontWeight.w600)),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: AppSpace.sm),
                        if (running)
                          OutlinedButton(
                            key: const ValueKey('ask-ai-cancel'),
                            onPressed: () {
                              if (_category == 'songs') {
                                unawaited(m.cancelImport());
                              } else {
                                m.cancelCoach();
                              }
                            },
                            child: Text(tr('Cancel')),
                          ),
                        const SizedBox(width: AppSpace.xs),
                        FilledButton.icon(
                          key: const ValueKey('ask-ai-send'),
                          onPressed: resting ? null : () => unawaited(_send(shown, songFields, songId)),
                          icon: running
                              ? SizedBox.square(
                                  dimension: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2, color: scheme.onPrimary),
                                )
                              : const Icon(Icons.auto_awesome_outlined, size: 18),
                          label: Text(running ? tr('Asking the AI…') : tr('Ask')),
                        ),
                      ],
                    ),
                  ],
                ),
              ),

              // 5. Error or Answer card
              if (m.coachError != null) ...[
                const SizedBox(height: AppSpace.md),
                Container(
                  key: const ValueKey('ask-ai-error'),
                  padding: const EdgeInsets.all(AppSpace.md),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer.withValues(alpha: .35),
                    borderRadius: BorderRadius.circular(r),
                    border: Border.all(color: scheme.error.withValues(alpha: .5)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.error_outline, size: 18, color: scheme.error),
                      const SizedBox(width: AppSpace.sm),
                      Expanded(child: Text(m.coachError!, style: text.bodyMedium)),
                    ],
                  ),
                ),
              ],
              if (m.coachAnswer != null) ...[
                const SizedBox(height: AppSpace.md),
                _answerCard(context, m, r),
              ],
              if (_category == 'songs' && (m.searchingVideos || m.suggestedVideos.isNotEmpty || m.videoSearchError != null)) ...[
                const SizedBox(height: AppSpace.md),
                SuggestedVideosCard(model: m, forSongId: m.suggestedVideosForId),
              ],
            ],
          ),
        ),
      ],
    );
  }

  void _selectHelper(String helperId) {
    final onSetting = widget.onSetting;
    if (onSetting != null) {
      onSetting('ai_helper', helperId);
    } else {
      widget.model.saveSetting('ai_helper', helperId);
      widget.model.aiSettingsChanged('ai_helper');
    }
  }

  /// Top row of Ask AI: direct AI helper selector beside the token hint (or off notice)
  /// on desktop widths, stacking above it on narrow windows so nothing overflows.
  Widget _topAiBar(BuildContext context, ChordsModel m, double r) {
    final selector = _helperSelectorRow(context, m, r);
    final banner = !m.aiPossible ? _offCard(context, m, r) : (m.showTokenHint ? _tokenHint(context, m, r) : null);
    if (banner == null) return selector;
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth >= 720) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: 340, child: selector),
              const SizedBox(width: AppSpace.sm),
              Expanded(child: banner),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            selector,
            const SizedBox(height: AppSpace.sm),
            banner,
          ],
        );
      },
    );
  }

  /// Compact row near the top of Ask AI: direct AI helper selector dropdown + Refresh.
  Widget _helperSelectorRow(BuildContext context, ChordsModel m, double r) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final ready = m.aiReadyHelpers;
    final autoHelper = m.aiAutoHelper;
    final saved = (widget.settings['ai_helper'] as String?)?.trim() ?? '';
    final selected = (saved.isEmpty || saved == 'shared') ? '' : saved;

    final autoLabel = autoHelper != null
        ? trf('Automatic ({0})', [ChordsModel.helperDestination(autoHelper)])
        : tr('Automatic');

    // every ready helper once, in Automatic's order (AI agents, llama.cpp / LM Studio, Ollama last)
    final seenIds = <String>{''};
    final listed = [
      for (final h in ready)
        if (seenIds.add(h['id'] as String)) h,
    ];

    // a model server with its address (where the question goes), never a "local" label
    String itemLabel(Map<String, dynamic> h) => ChordsModel.helperDestination(h);

    final choices = <(String, String)>[
      ('', autoLabel),
      for (final h in listed) (h['id'] as String, itemLabel(h)),
    ];
    if (selected.isNotEmpty && !choices.any((c) => c.$1 == selected)) {
      choices.add((selected, selected));
    }

    final active = m.aiHelperInUse;
    final activeServer = active != null && active['id'] is String && modelServerAddress(active['id'] as String) != null;
    final disabled = m.aiBusy || m.aiSetting == false;

    return Container(
      key: const ValueKey('ask-ai-helper-row'),
      padding: const EdgeInsets.fromLTRB(AppSpace.md, AppSpace.xs, AppSpace.xs, AppSpace.xs),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(r),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Row(
        children: [
          Icon(
            activeServer ? Icons.dns_outlined : Icons.smart_toy_outlined,
            size: 17,
            color: scheme.primary,
          ),
          const SizedBox(width: AppSpace.sm),
          Text(
            '${tr('Helper')}:',
            style: text.labelMedium?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600),
          ),
          const SizedBox(width: AppSpace.sm),
          Expanded(
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                key: const ValueKey('ask-ai-helper-select'),
                value: selected,
                isExpanded: true,
                isDense: true,
                items: [
                  for (final (id, label) in choices)
                    DropdownMenuItem<String>(
                      value: id,
                      child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodyMedium),
                    ),
                ],
                onChanged: disabled
                    ? null
                    : (v) {
                        if (v == null) return;
                        _selectHelper(v);
                      },
              ),
            ),
          ),
          const SizedBox(width: AppSpace.xs),
          IconButton(
            key: const ValueKey('ask-ai-helper-refresh'),
            tooltip: tr('Refresh'),
            visualDensity: VisualDensity.compact,
            // not while a question runs: the helper it uses is not re-probed under it
            onPressed: m.aiHelpersLoading || m.aiBusy
                ? null
                : () {
                    unawaited(m.refreshAiHelpers());
                    if (mounted) setState(() {});
                  },
            icon: m.aiHelpersLoading
                ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh_rounded, size: 18),
          ),
        ],
      ),
    );
  }

  /// What a question costs (only that: where it goes is [AiDestination], always shown): an AI
  /// agent's tokens or plan limits, or no API tokens of an online service with llama-server / LM
  /// Studio (Ollama gets no card, see [ChordsModel.showTokenHint]). Close hides it for this run;
  /// "Don't show again" switches it off (Settings › AI › Token hint).
  Widget _tokenHint(BuildContext context, ChordsModel m, double r) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final helper = m.aiHelperInUse!;
    final server = ChordsModel.helperIsLocal(helper);
    final name = ChordsModel.helperName(helper);
    return Container(
      key: const ValueKey('ask-ai-token-hint'),
      padding: const EdgeInsets.fromLTRB(AppSpace.md, AppSpace.xs, AppSpace.xs, AppSpace.sm),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: .08),
        borderRadius: BorderRadius.circular(r),
        border: Border.all(color: scheme.primary.withValues(alpha: .32)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Icon(Icons.info_outline, size: 18, color: accentText(context)),
          ),
          const SizedBox(width: AppSpace.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        server ? trf('No API tokens with {0}', [name]) : trf('Uses the tokens of {0}', [name]),
                        key: const ValueKey('ask-ai-token-hint-title'),
                        style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('ask-ai-token-hint-never'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () => m.closeTokenHint(forever: true),
                      child: Text(tr("Don't show again"), style: text.labelSmall?.copyWith(color: accentText(context))),
                    ),
                    IconButton(
                      key: const ValueKey('ask-ai-token-hint-close'),
                      tooltip: tr('Close'),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                      icon: const Icon(Icons.close, size: 17),
                      onPressed: m.closeTokenHint,
                    ),
                  ],
                ),
                Text(
                  server
                      ? tr('llama.cpp and LM Studio use no API tokens of an online service.')
                      : tr('Every question to this agent counts against its plan limits or API tokens. llama.cpp and LM Studio use no API tokens of an online service: choose one in Settings › AI.'),
                  style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Ask AI is off (switched off, or automatic with no helper ready): why, and where to turn it on.
  Widget _offCard(BuildContext context, ChordsModel m, double r) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Container(
      key: const ValueKey('ask-ai-off'),
      padding: const EdgeInsets.all(AppSpace.md),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(r),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Row(
        children: [
          Icon(Icons.block, size: 18, color: scheme.onSurfaceVariant),
          const SizedBox(width: AppSpace.sm),
          Expanded(
            child: Text(
              m.aiAuto
                  ? tr('No AI agent or model server is ready. Sign in to an agent or start a model server, then try again.')
                  : tr('Ask AI is off. Turn it on in Settings › AI.'),
              style: text.bodyMedium,
            ),
          ),
          if (widget.onOpenSettings != null)
            TextButton(key: const ValueKey('ask-ai-off-settings'), onPressed: widget.onOpenSettings, child: Text(tr('Open Settings'))),
        ],
      ),
    );
  }

  Widget _songContextCard(BuildContext context, ChordsModel m, NoteNaming noteNames, double r, ShownHelper shown) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final b = m.base!;
    final s = m.sheet!;
    final chords = [for (final c in s.played.distinctChords.take(8)) chordName(c, noteNames)].join(', ');
    final summary = [
      b.title.isNotEmpty ? b.title : (m.current?.title ?? tr('Untitled')),
      if (s.soundingKey != null) trf('Key {0}', [keyName(s.soundingKey, noteNames)]),
      if (s.capo > 0) trf('Capo {0}', [s.capo]),
      if (chords.isNotEmpty) chords,
    ].join(' · ');

    return Container(
      key: const ValueKey('ask-song-context'),
      padding: const EdgeInsets.symmetric(horizontal: AppSpace.md, vertical: AppSpace.sm),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: .08),
        borderRadius: BorderRadius.circular(r),
        border: Border.all(color: scheme.primary.withValues(alpha: .32)),
      ),
      child: Wrap(
        spacing: AppSpace.sm,
        runSpacing: AppSpace.xs,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Icon(Icons.article_outlined, size: 16, color: scheme.primary),
          Text(
            trf('Current song: {0}', [summary]),
            style: text.bodySmall?.copyWith(color: scheme.onSurface, fontWeight: FontWeight.w500),
          ),
          TextButton.icon(
            key: const ValueKey('ask-quick-tips'),
            style: const ButtonStyle(visualDensity: VisualDensity.compact),
            onPressed: m.aiBusy || !m.aiPossible
                ? null
                : () {
                    widget.onOpenSheet();
                    unawaited(m.askTips(shown: shown));
                  },
            icon: const Icon(Icons.tips_and_updates_outlined, size: 15),
            label: Text(tr('Beginner tips and strumming')),
          ),
          if (m.hasDetection)
            TextButton.icon(
              key: const ValueKey('ask-quick-check'),
              style: const ButtonStyle(visualDensity: VisualDensity.compact),
              onPressed: m.aiBusy || !m.aiPossible
                  ? null
                  : () {
                      widget.onOpenSheet();
                      unawaited(m.askCheck(shown: shown));
                    },
              icon: const Icon(Icons.fact_check_outlined, size: 15),
              label: Text(tr('Check the detected chords')),
            ),
          // what these two sends carry from the song (the pinned notice says where they go)
          Text(songSendsText(), key: const ValueKey('ask-song-sends'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
        ],
      ),
    );
  }

  Widget _answerCard(BuildContext context, ChordsModel m, double r) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final res = m.coachAnswer!;
    final copyText = [
      res.answer,
      for (final tip in res.tips) '• $tip',
    ].join('\n');

    return Container(
      key: const ValueKey('ask-ai-answer'),
      padding: const EdgeInsets.all(AppSpace.md),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(r),
        border: Border.all(color: scheme.primary.withValues(alpha: .45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome, size: 16, color: scheme.primary),
              const SizedBox(width: AppSpace.sm),
              Expanded(
                child: Text(
                  m.coachQuestion ?? tr('Ask AI'),
                  style: text.titleSmall?.copyWith(color: accentText(context), fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                key: const ValueKey('ask-ai-copy'),
                tooltip: tr('Copy'),
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.copy_outlined, size: 17),
                onPressed: () {
                  unawaited(Clipboard.setData(ClipboardData(text: copyText)));
                  m.notice(tr('Copied to clipboard.'));
                },
              ),
              IconButton(
                key: const ValueKey('ask-ai-clear'),
                tooltip: tr('Clear'),
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 17),
                onPressed: m.clearCoach,
              ),
            ],
          ),
          const SizedBox(height: AppSpace.sm),
          SelectableText(res.answer, style: text.bodyMedium?.copyWith(height: 1.45)),
          if (res.tips.isNotEmpty) ...[
            const SizedBox(height: AppSpace.md),
            for (final tip in res.tips)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpace.xs),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('• ', style: text.bodyMedium?.copyWith(color: accentText(context), fontWeight: FontWeight.w700)),
                    Expanded(child: SelectableText(tip, style: text.bodySmall?.copyWith(height: 1.4))),
                  ],
                ),
              ),
          ],
          if (res.rhythmPreset case final preset?) ...[
            const SizedBox(height: AppSpace.md),
            Container(
              key: const ValueKey('ask-ai-rhythm-preset'),
              padding: const EdgeInsets.all(AppSpace.md),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh.withValues(alpha: .65),
                borderRadius: BorderRadius.circular(r),
                border: Border.all(color: scheme.primary.withValues(alpha: .35)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.graphic_eq_rounded, size: 18, color: scheme.primary),
                      const SizedBox(width: AppSpace.xs),
                      Expanded(
                        child: Text(
                          preset.name,
                          style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: .15),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '${preset.timeSignatureLabel} · ${preset.bpm.round()} BPM',
                          style: text.labelSmall?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
                        ),
                      ),
                    ],
                  ),
                  if (preset.description.isNotEmpty) ...[
                    const SizedBox(height: AppSpace.xs),
                    Text(preset.description, style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                  ],
                  if (preset.strumSummary.isNotEmpty) ...[
                    const SizedBox(height: AppSpace.xs),
                    Text(
                      preset.strumSummary,
                      style: text.labelMedium?.copyWith(fontFamily: 'monospace', color: scheme.onSurface),
                    ),
                  ],
                  const SizedBox(height: AppSpace.xs),
                  SizedBox(
                    height: 20,
                    width: double.infinity,
                    child: CustomPaint(
                      painter: RhythmMiniStripPainter(preset: preset, scheme: scheme),
                    ),
                  ),
                  const SizedBox(height: AppSpace.sm),
                  Wrap(
                    spacing: AppSpace.sm,
                    runSpacing: AppSpace.xs,
                    children: [
                      OutlinedButton.icon(
                        key: const ValueKey('ask-ai-rhythm-audition'),
                        onPressed: () => unawaited(m.auditionRhythmPreset(preset)),
                        icon: Icon(
                          m.rhythmPlaying && m.activeRhythm.id == preset.id ? Icons.stop_rounded : Icons.play_arrow_rounded,
                          size: 18,
                        ),
                        label: Text(m.rhythmPlaying && m.activeRhythm.id == preset.id ? tr('Stop') : tr('Preview')),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('ask-ai-rhythm-save'),
                        onPressed: () => m.saveAiRhythmPreset(preset, openPage: false),
                        icon: const Icon(Icons.bookmark_add_outlined, size: 18),
                        label: Text(tr('Save to Library')),
                      ),
                      FilledButton.icon(
                        key: const ValueKey('ask-ai-rhythm-practice'),
                        onPressed: () {
                          m.saveAiRhythmPreset(preset, openPage: false);
                          widget.onOpenRhythm?.call();
                        },
                        icon: const Icon(Icons.graphic_eq_rounded, size: 18),
                        label: Text(tr('Save & Practice')),
                      ),
                    ],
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
