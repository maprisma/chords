import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:maprisma_ui/settings.dart';

import 'app_look.dart';
import 'chord_diagram.dart';
import 'core_bridge.dart';
import 'skin.dart';
import 'theme.dart';

/// Settings: the family's Window section (Language, Appearance, Corners, App skin, F12), then
/// chords (left-handed diagrams, note names), practice (default speed), export (paper), AI and
/// About.
class ChordsSettingsPage extends StatelessWidget {
  const ChordsSettingsPage({super.key, required this.settings, required this.onSetting, required this.onBack, this.ai});
  final Map<String, dynamic> settings;
  final void Function(String key, Object? value) onSetting;
  final VoidCallback onBack;
  final ChordsAi? ai;

  @override
  Widget build(BuildContext context) {
    final left = settings['left_handed'] == true;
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
                    value: normalizeSkin(settings[skinKey] as String?),
                    choices: [for (final id in appSkins) (id, skinLabel(id, tr))],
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
                  SettingsChoice<int>(
                    key: const ValueKey('settings-speed'),
                    title: tr('Default speed'),
                    description: tr('Where Practice starts for a song you haven’t practised yet; slower keeps the pitch.'),
                    value: settings['default_speed'] as int? ?? 100,
                    choices: const [(50, '50 %'), (75, '75 %'), (100, '100 %')],
                    onChanged: (v) => onSetting('default_speed', v),
                  ),
                  SettingsToggle(
                    key: const ValueKey('settings-timeline-tooltips'),
                    title: tr('Timeline tooltips'),
                    description: tr('Show “not playing here” hints with quick-jump times on quiet instrument lanes.'),
                    value: settings['timeline_tooltips'] != false,
                    onChanged: (v) => onSetting('timeline_tooltips', v),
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
              ),
              SettingsSection(
                title: tr('About'),
                children: [
                  SettingsItem(title: tr('Maprisma Chords'), description: tr('Turns a song into an easy chord sheet with multi-instrument solos and notation, in the Maprisma family.')),
                  SettingsItem(
                    title: tr('Your data'),
                    description: tr('Songs: ~/.local/share/maprisma-chords/library (only you can read it); settings: ~/.config/maprisma-chords; exports: ~/Documents/Maprisma Chords. What leaves this PC: a YouTube link you paste is fetched from YouTube; with Ask AI, your request goes to the AI helper you chose in Settings › AI.'),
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

/// Interactive AI settings section: lets the user pick any ready AI coding agent or local LLM
/// (Claude Code, Codex, Gemini, Antigravity, pi local models, llama-server, Ollama) or follow
/// Maprisma Settings › AI.
class _AiSettingsSection extends StatefulWidget {
  const _AiSettingsSection({required this.settings, required this.onSetting, this.ai});
  final Map<String, dynamic> settings;
  final void Function(String key, Object? value) onSetting;
  final ChordsAi? ai;

  @override
  State<_AiSettingsSection> createState() => _AiSettingsSectionState();
}

class _AiSettingsSectionState extends State<_AiSettingsSection> {
  List<Map<String, dynamic>>? _helpers;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final ai = widget.ai;
    if (ai == null) {
      if (mounted) setState(() => _helpers = const []);
      return;
    }
    if (mounted) setState(() => _loading = true);
    try {
      final list = await ai.listHelpers();
      if (mounted) setState(() => _helpers = list);
    } on Object {
      if (mounted) setState(() => _helpers = const []);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final saved = (widget.settings['ai_helper'] as String?)?.trim();
    final value = (saved == null || saved.isEmpty) ? 'shared' : saved;
    final list = _helpers ?? const <Map<String, dynamic>>[];
    final ready = [
      for (final h in list)
        if (h['signed_in'] == true && h['id'] is String) h,
    ];
    final sharedId = widget.ai?.sharedHelperId;
    String? sharedName;
    if (sharedId != null && sharedId.isNotEmpty) {
      final match = list.where((h) => h['id'] == sharedId).firstOrNull;
      sharedName = (match?['name'] as String?) ?? sharedId;
    }
    final choices = <(String, String)>[
      (
        'shared',
        sharedName != null ? trf('Follow Maprisma Settings ({0})', [sharedName]) : tr('Follow Maprisma Settings'),
      ),
      for (final h in ready)
        (
          h['id'] as String,
          () {
            final raw = h['name'] as String? ?? h['id'] as String;
            if (h['local'] == true && !raw.startsWith('Local LLM')) {
              return trf('{0} (local LLM)', [raw]);
            }
            return raw;
          }(),
        ),
    ];
    if (!choices.any((c) => c.$1 == value)) {
      choices.add((value, value));
    }
    final readyNames = [for (final h in ready) (h['name'] as String? ?? h['id'] as String)];
    final statusText = _loading
        ? tr('Checking available agents and local LLMs…')
        : (readyNames.isEmpty
              ? tr('No signed-in AI agent or running local LLM found. Sign in to an agent or start a local LLM server.')
              : trf('Ready: {0}', [readyNames.join(', ')]));

    return SettingsSection(
      title: tr('AI'),
      children: [
        SettingsItem(
          key: const ValueKey('settings-ai-helper'),
          title: tr('AI agent & LLM'),
          description: tr('Choose which AI agent or local LLM Ask AI uses for song lookup, chord checks and practice coaching.'),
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
                onChanged: (v) {
                  if (v != null) widget.onSetting('ai_helper', v);
                },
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
            onPressed: _loading ? null : () => unawaited(_refresh()),
            icon: _loading
                ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh, size: 18),
          ),
        ),
      ],
    );
  }
}
