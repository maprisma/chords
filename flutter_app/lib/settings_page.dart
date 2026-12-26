import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:maprisma_ui/settings.dart';
import 'package:maprisma_ui/update.dart';

import 'app_look.dart';
import 'chord_diagram.dart';
import 'core_bridge.dart';
import 'model.dart';
import 'skin.dart';
import 'theme.dart';

/// Settings: the family's Window section (Language, Appearance, Corners, App skin, F12), then
/// chords (left-handed diagrams, note names), practice (speed range, default speed), export (paper), AI and
/// About.
class ChordsSettingsPage extends StatelessWidget {
  const ChordsSettingsPage({super.key, required this.settings, required this.onSetting, required this.onBack, this.ai, this.model, this.updater});
  final Map<String, dynamic> settings;
  final void Function(String key, Object? value) onSetting;
  final VoidCallback onBack;
  final ChordsAi? ai;

  /// The window's model: the shared helper check and Ask AI's automatic state (null: the page
  /// checks the helpers itself and shows Ask AI as automatic).
  final ChordsModel? model;
  final Updater? updater;

  @override
  Widget build(BuildContext context) {
    final left = settings['left_handed'] == true;
    final speedRange = SpeedRange.of(settings['practice_speed_range']);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        WindowHeader(title: tr('Settings'), tr: tr, onBack: onBack, backKey: const ValueKey('settings-back')),
        Expanded(
          child: SettingsPage(
            title: '',
            children: [
              SettingsSection(
                title: tr('Window'),
                children: [
                  SettingsChoice<String>(
                    key: const ValueKey('settings-language'),
                    title: tr('Language'),
                    value: settings['language'] as String? ?? 'auto',
                    choices: [
                      ('auto', trf('System ({0})', [languageNames[systemLanguage(Platform.environment)]])),
                      for (final e in languageNames.entries) (e.key, e.value),
                    ],
                    onChanged: (v) => onSetting('language', v),
                  ),
                  SettingsChoice<String>(
                    key: const ValueKey('settings-appearance'),
                    title: tr('Appearance'),
                    description: tr('Light and Dark keep the desktop’s accent colour and corners.'),
                    value: settings['appearance'] as String? ?? 'desktop',
                    choices: [('desktop', tr('Follow the desktop')), ('light', tr('Light')), ('dark', tr('Dark'))],
                    onChanged: (v) => onSetting('appearance', v),
                  ),
                  SettingsChoice<String>(
                    key: const ValueKey('settings-corners'),
                    title: tr('Corners'),
                    value: settings['corners'] as String? ?? 'desktop',
                    choices: [
                      ('desktop', tr('Like the desktop')),
                      ('slight', trf('Slightly rounded ({0} px)', [slightRadius])),
                      ('rounded', trf('Rounded ({0} px)', [roundedRadius])),
                      ('square', tr('Square')),
                    ],
                    onChanged: (v) => onSetting('corners', v),
                  ),
                  SettingsChoice<String>(
                    key: const ValueKey('settings-skin'),
                    title: tr('App skin'),
                    description: tr('Visual accent for cards and borders; Native keeps your desktop theme untouched.'),
                    value: normalizeAppSkin(settings[skinKey] as String?),
                    choices: [for (final id in perAppSkins) (id, skinLabel(id, tr))],
                    leading: skinSwatchDot,
                    onChanged: (v) => onSetting(skinKey, v),
                  ),
                  SettingsToggle(
                    key: const ValueKey('settings-screenshot-key'),
                    title: tr('F12 saves a screenshot'),
                    description: tr('A picture of this window goes to ~/Pictures/Maprisma Chords; then you can add a note about what is wrong, saved next to it.'),
                    value: settings['screenshot_key'] != false,
                    onChanged: (v) => onSetting('screenshot_key', v),
                  ),
                ],
              ),
              SettingsSection(
                title: tr('Chords'),
                children: [
                  SettingsToggle(
                    key: const ValueKey('settings-left-handed'),
                    title: tr('Left-handed diagrams'),
                    description: tr('The strings mirrored: the low E string on the right.'),
                    value: left,
                    onChanged: (v) => onSetting('left_handed', v),
                  ),
                  SettingsItem(
                    title: tr('Preview'),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final c in const ['C', 'F', 'Bm'])
                          Padding(padding: const EdgeInsets.only(left: AppSpace.md), child: ChordDiagram(key: ValueKey('preview-$c'), chord: Chord.parse(c), width: 52, leftHanded: left)),
                      ],
                    ),
                  ),
                  SettingsChoice<String>(
                    key: const ValueKey('settings-note-names'),
                    title: tr('Note names'),
                    value: settings['note_names'] as String? ?? 'letters',
                    choices: [('letters', tr('C D E F G A B')), ('solfege', tr('Do Re Mi Fa Sol La Si')), ('german', tr('C D E F G A H (German)'))],
                    onChanged: (v) => onSetting('note_names', v),
                  ),
                ],
              ),
              SettingsSection(
                title: tr('Practice and export'),
                children: [
                  SettingsChoice<String>(
                    key: const ValueKey('settings-speed-range'),
                    title: tr('Practice speed range'),
                    description: tr('Wider range: slower for hard passages, faster to push yourself. The pitch stays the same.'),
                    value: speedRange.id,
                    choices: [('normal', tr('50–100 % (normal)')), ('wide', tr('40–120 % (wide)'))],
                    onChanged: (v) => onSetting('practice_speed_range', v),
                  ),
                  SettingsChoice<int>(
                    key: const ValueKey('settings-speed'),
                    title: tr('Default speed'),
                    description: tr('Where Practice starts for a song you haven’t practised yet; slower keeps the pitch.'),
                    // the presets of the chosen range; a default outside it shows (and plays) clamped
                    value: (speedRange.clamp((settings['default_speed'] as int? ?? 100) / 100) * 100).round(),
                    choices: [for (final f in speedRange.presets) ((f * 100).round(), '${(f * 100).round()} %')],
                    onChanged: (v) => onSetting('default_speed', v),
                  ),
                  SettingsToggle(
                    key: const ValueKey('settings-count-in'),
                    title: tr('Count-in'),
                    description: tr('Count one bar in before playing'),
                    value: settings['practice_count_in'] == true,
                    onChanged: (v) => onSetting('practice_count_in', v),
                  ),
                  SettingsToggle(
                    key: const ValueKey('settings-timeline-tooltips'),
                    title: tr('Timeline tooltips'),
                    description: tr('Show “not playing here” hints with quick-jump times on quiet instrument lanes.'),
                    value: settings['timeline_tooltips'] != false,
                    onChanged: (v) => onSetting('timeline_tooltips', v),
                  ),
                  SettingsToggle(
                    key: const ValueKey('settings-timeline-beat'),
                    title: tr('Beat timeline'),
                    description: tr('Show an optional beat lane in Practice with bar starts, beat numbers and off-beat markers.'),
                    value: settings['timeline_beat'] != false,
                    onChanged: (v) => onSetting('timeline_beat', v),
                  ),
                  SettingsToggle(
                    key: const ValueKey('settings-timeline-griffe'),
                    title: tr('Guitar Griffe timeline'),
                    description: tr('Show a synchronized guitar chord fingering diagram lane alongside the notes line in Practice.'),
                    value: settings['timeline_griffe'] != false,
                    onChanged: (v) => onSetting('timeline_griffe', v),
                  ),
                  SettingsChoice<int>(
                    key: const ValueKey('settings-timeline-interval'),
                    title: tr('Timeline interval'),
                    description: tr('Time span shown across the Practice timeline lanes (Live = 0 s).'),
                    value: const {0, 2, 4, 8, 16}.contains(settings['timeline_seconds']) ? settings['timeline_seconds'] as int : 8,
                    choices: [
                      (0, tr('Live (0 s)')),
                      (2, trf('{0} s', [2])),
                      (4, trf('{0} s', [4])),
                      (8, trf('{0} s', [8])),
                      (16, trf('{0} s', [16])),
                    ],
                    onChanged: (v) => onSetting('timeline_seconds', v),
                  ),
                  SettingsChoice<String>(
                    key: const ValueKey('settings-note-capture'),
                    title: tr('Note capture'),
                    description: tr('How densely melody and solo notes are detected. Max catches fast runs and quieter notes in dense mixes.'),
                    value: const {'standard', 'high', 'max'}.contains(settings['note_capture'])
                        ? settings['note_capture'] as String
                        : 'max',
                    choices: [
                      ('max', tr('Max')),
                      ('high', tr('High')),
                      ('standard', tr('Standard')),
                    ],
                    onChanged: (v) => onSetting('note_capture', v),
                  ),
                  SettingsChoice<String>(
                    key: const ValueKey('settings-paper'),
                    title: tr('Paper size'),
                    value: settings['paper'] as String? ?? 'a4',
                    choices: [('a4', 'A4'), ('letter', tr('Letter'))],
                    onChanged: (v) => onSetting('paper', v),
                  ),
                  SettingsChoice<int>(
                    key: const ValueKey('settings-max-import'),
                    title: tr('Maximum import length'),
                    description: tr('Longest audio file, YouTube video or Listen recording to import.'),
                    value: maxImportMinuteChoices.contains(settings['max_import_minutes'])
                        ? settings['max_import_minutes'] as int
                        : defaultMaxImportMinutes,
                    choices: [for (final m in maxImportMinuteChoices) (m, trf('{0} min', [m]))],
                    onChanged: (v) => onSetting('max_import_minutes', v),
                  ),
                  SettingsToggle(
                    key: const ValueKey('settings-keep-audio'),
                    title: tr('Keep a copy of dropped audio'),
                    description: tr('The library keeps the file so Practice and “Find the chords again” work after the original is moved. YouTube audio is always kept.'),
                    value: settings['keep_audio'] != false,
                    onChanged: (v) => onSetting('keep_audio', v),
                  ),
                ],
              ),
              _AiSettingsSection(
                settings: settings,
                onSetting: onSetting,
                ai: ai,
                model: model,
              ),
              WindowsTraySettingsSection(
                language: currentLanguage,
                appTitle: 'Maprisma Chords',
              ),
              if (updater case final u?)
                UpdateSettingsSection(
                  updater: u,
                  language: currentLanguage,
                ),
              SettingsSection(
                title: tr('About'),
                children: [
                  SettingsItem(title: tr('Maprisma Chords'), description: tr('Turns a song into an easy chord sheet with multi-instrument solos and notation, in the Maprisma family.')),
                  SettingsItem(
                    title: tr('Your data'),
                    description: tr('Songs: ~/.local/share/maprisma-chords/library; rhythms: ~/.local/share/maprisma-chords/rhythms (both private to your user); settings: ~/.config/maprisma-chords; exports: ~/Documents/Maprisma Chords. What leaves this PC: a YouTube link you paste is fetched from YouTube; when you click Search YouTube, the song’s title and artist are searched on YouTube; an optional rhythm-pack URL you enter in Rhythm › Web Packs & Import is downloaded over HTTPS from public addresses only; with Ask AI on, your request goes to the AI helper you chose in Settings › AI when you press Ask. The Tuner microphone runs locally in memory and is never recorded or saved.'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Settings › AI: the Ask AI switch (automatic until the user switches it: on while an AI agent
/// or model server is ready), which agent or model server answers (Claude Code, Codex, Gemini,
/// Antigravity, pi, Hermes, llama-server, Ollama, LM Studio, or Maprisma Settings › AI's choice), the
/// helpers found, and the token hint of the Ask AI page.
class _AiSettingsSection extends StatefulWidget {
  const _AiSettingsSection({required this.settings, required this.onSetting, this.ai, this.model});
  final Map<String, dynamic> settings;
  final void Function(String key, Object? value) onSetting;
  final ChordsAi? ai;
  final ChordsModel? model;

  @override
  State<_AiSettingsSection> createState() => _AiSettingsSectionState();
}

class _AiSettingsSectionState extends State<_AiSettingsSection> {
  List<Map<String, dynamic>>? _helpers;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    // what the window already knows: the switch shows it while the check runs again
    _helpers = widget.model?.aiHelpers;
    widget.model?.addListener(_modelChanged);
    // opened while a question runs: no re-probe under it (the known list is shown)
    if (!_busy) unawaited(_refresh());
  }

  @override
  void dispose() {
    widget.model?.removeListener(_modelChanged);
    super.dispose();
  }

  void _modelChanged() {
    final m = widget.model;
    if (!mounted || m == null) return;
    if (m.aiHelpers != null && !identical(m.aiHelpers, _helpers)) {
      setState(() => _helpers = m.aiHelpers);
    } else if (m.aiBusy != _wasBusy || m.aiHelpersLoading != _wasLoading) {
      // a question started or ended, or the window's helper check: the row follows it
      setState(() {});
    }
  }

  /// A question, coach tip or AI step of an import runs: the helper it uses is not switched or
  /// re-probed under it (as on the Ask AI page).
  bool get _busy => widget.model?.aiBusy ?? false;
  bool _wasBusy = false;
  bool _wasLoading = false;

  Future<void> _refresh() async {
    final m = widget.model;
    final ai = widget.ai;
    if (_busy) return; // never re-probe the helpers under a running question
    if (m == null && ai == null) {
      if (mounted) setState(() => _helpers = const []);
      return;
    }
    if (mounted) setState(() => _loading = true);
    try {
      // the window's one shared check (Ask AI's automatic state follows it)
      final list = m != null ? await m.refreshAiHelpers() : await ai!.listHelpers();
      if (mounted) setState(() => _helpers = list);
    } on Object {
      if (mounted) setState(() => _helpers = const []);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    _wasBusy = _busy;
    _wasLoading = widget.model?.aiHelpersLoading ?? false;
    // the window's own check (started before a question) counts as checking here too
    final loading = _loading || _wasLoading;
    final saved = (widget.settings['ai_helper'] as String?)?.trim();
    final value = (saved == null || saved.isEmpty) ? 'shared' : saved;
    // in Automatic's order (AI agents, llama.cpp / LM Studio, Ollama last), as Ask AI picks
    final list = automaticOrder(_helpers ?? const <Map<String, dynamic>>[]);
    // one entry per id (a drop-down item must be unique; 'shared' is the first choice already)
    final seenIds = <String>{'shared'};
    final ready = [
      for (final h in list)
        if (h['signed_in'] == true && h['id'] is String && seenIds.add(h['id'] as String)) h,
    ];
    final waiting = [
      for (final h in list)
        if (h['signed_in'] != true && h['installed'] == true && h['no_models'] != true && h['id'] is String)
          (h['name'] as String? ?? h['id'] as String),
    ];
    // llama.cpp runs but lists only models it cannot load (presets without a GGUF file): not ready
    final noModels = list.where((h) => h['no_models'] == true).firstOrNull;
    final setting = widget.settings['ai_enabled'];
    final auto = setting is! bool;
    final on = setting is bool ? setting : ready.isNotEmpty;
    // automatic and never checked yet: "Checking…", never shown as off (nor tappable as off)
    final checking = auto && _helpers == null;
    final sharedId = widget.ai?.sharedHelperId;
    String? sharedName;
    if (sharedId != null && sharedId.isNotEmpty) {
      final match = list.where((h) => h['id'] == sharedId).firstOrNull;
      // where it goes: a model server with its address
      sharedName = match != null ? ChordsModel.helperDestination(match) : sharedId;
    }
    final choices = <(String, String)>[
      (
        'shared',
        sharedName != null ? trf('Follow Maprisma Settings ({0})', [sharedName]) : tr('Follow Maprisma Settings'),
      ),
      for (final h in ready)
        (
          h['id'] as String,
          // a model server with its address (where a question goes), never a "local" label
          ChordsModel.helperDestination(h),
        ),
    ];
    if (!choices.any((c) => c.$1 == value)) {
      choices.add((value, value));
    }
    final readyNames = [for (final h in ready) ChordsModel.helperDestination(h)];
    var statusText = loading
        ? tr('Checking available agents and model servers…')
        : (readyNames.isEmpty
              ? tr('No signed-in AI agent or running model server found. Sign in to an agent or start a model server (llama.cpp, LM Studio, Ollama).')
              : trf('Ready: {0}', [readyNames.join(', ')]));
    if (waiting.isNotEmpty && !loading) statusText += ' · ${trf('Installed but not ready: {0}', [waiting.join(', ')])}';
    if (noModels != null && !loading) {
      final dir = noModels['models_dir'];
      final folder = dir is String && dir.isNotEmpty ? dir : tr('its model folder');
      statusText += ' · ${trf('llama.cpp is running — no models in {0} yet.', [folder])}';
    }

    return SettingsSection(
      title: tr('AI'),
      children: [
        if (checking)
          SettingsItem(
            key: const ValueKey('settings-ai-enabled'),
            title: tr('Ask AI'),
            description: tr('Checking available agents and model servers…'),
            trailing: const SizedBox.square(key: ValueKey('settings-ai-checking'), dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
          )
        else
          SettingsToggle(
            key: const ValueKey('settings-ai-enabled'),
            title: tr('Ask AI'),
            description: auto
                ? tr('Song look-ups, chord checks, tips and the practice coach through an AI agent or a model server (llama.cpp, LM Studio, Ollama). On by itself as soon as one is ready, until you switch it off. Off: nothing is sent anywhere.')
                : tr('Song look-ups, chord checks, tips and the practice coach through an AI agent or a model server (llama.cpp, LM Studio, Ollama). Off: nothing is sent anywhere.'),
            value: on,
            onChanged: (v) => widget.onSetting('ai_enabled', v),
          ),
        SettingsItem(
          key: const ValueKey('settings-ai-helper'),
          title: tr('AI agent & LLM'),
          description: tr('Choose which AI agent or model server Ask AI uses for song lookup, chord checks and practice coaching.'),
          trailing: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 260),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: value,
                isExpanded: true,
                isDense: true,
                items: [
                  for (final (id, label) in choices)
                    DropdownMenuItem(
                      value: id,
                      child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (on || checking) && !_busy
                    ? (v) {
                        if (v != null) widget.onSetting('ai_helper', v);
                      }
                    : null,
              ),
            ),
          ),
        ),
        SettingsItem(
          key: const ValueKey('settings-ai-status'),
          title: tr('Available agents & LLMs'),
          description: statusText,
          trailing: IconButton(
            key: const ValueKey('settings-ai-refresh'),
            tooltip: tr('Refresh'),
            onPressed: loading || _busy ? null : () => unawaited(_refresh()),
            icon: loading
                ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh, size: 18),
          ),
        ),
        SettingsToggle(
          key: const ValueKey('settings-ai-token-hint'),
          title: tr('Token hint'),
          description: tr('Shows on the Ask AI page what a question costs: an AI agent uses its tokens or plan limits; llama.cpp and LM Studio use no API tokens of an online service. Where a question goes is always shown.'),
          value: widget.settings['ai_token_hint'] != false,
          onChanged: (v) => widget.onSetting('ai_token_hint', v),
        ),
      ],
    );
  }
}
