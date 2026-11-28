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
  const ChordsSettingsPage({super.key, required this.settings, required this.onSetting, required this.onBack});
  final Map<String, dynamic> settings;
  final void Function(String key, Object? value) onSetting;
  final VoidCallback onBack;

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
                    description: tr('A picture of this window goes to ~/Pictures/Maprisma Guitar Chords; then you can add a note about what is wrong, saved next to it.'),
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
                  SettingsChoice<String>(
                    key: const ValueKey('settings-paper'),
                    title: tr('Paper size'),
                    value: settings['paper'] as String? ?? 'a4',
                    choices: [('a4', 'A4'), ('letter', tr('Letter'))],
                    onChanged: (v) => onSetting('paper', v),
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
              SettingsSection(
                title: tr('AI'),
                children: [
                  SettingsItem(
                    title: tr('AI helper'),
                    description: tr('The one chosen in Maprisma Settings › AI, shared by every Maprisma app. Ask AI uses it to look up a song’s chords, check detected chords and give practice tips.'),
                  ),
                ],
              ),
              SettingsSection(
                title: tr('About'),
                children: [
                  SettingsItem(title: tr('Maprisma Guitar Chords'), description: tr('Turns a guitar song into an easy chord sheet for beginners, in the Maprisma family.')),
                  SettingsItem(
                    title: tr('Your data'),
                    description: tr('Songs: ~/.local/share/maprisma-chords/library (only you can read it); settings: ~/.config/maprisma-chords; exports: ~/Documents/Maprisma Guitar Chords. What leaves this PC: a YouTube link you paste is fetched from YouTube; with Ask AI, your request goes to the AI helper you chose in Maprisma Settings.'),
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
