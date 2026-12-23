// Maprisma Chords' settings (~/.config/maprisma-chords/settings.json): written atomically,
// unknown keys kept, broken values fall back to their defaults.
import 'dart:convert';
import 'dart:io';

import 'package:maprisma_core_kit/files.dart';
import 'package:maprisma_core_kit/skin.dart' show followSkin, perAppSkins;
import 'package:path/path.dart' as p;

const settingDefaults = <String, Object?>{
  'language': 'auto',
  'corners': 'desktop',
  'appearance': 'desktop',
  'skin': followSkin,
  'screenshot_key': true,
  'sidebar_collapsed': false,
  'left_handed': false,
  // letters (C D E), solfege (Do Re Mi), german (H for B)
  'note_names': 'letters',
  'default_speed': 100,
  // Practice's speeds: normal 50–100 %, wide 40–120 % (the pitch stays the same)
  'practice_speed_range': 'normal',
  'paper': 'a4',
  'keep_audio': true,
  'max_import_minutes': 30,
  'library_sort': 'added',
  // Library › Group by: none | artist | style | category
  'library_group': 'none',
  // collapsed group cards, "<kind>:<key>" (e.g. "artist:the beatles", "category:c-1a2b3c4d5e6f",
  // "style:" for No style), at most 500
  'library_collapsed_groups': <String>[],
  'timeline_chords': true,
  'timeline_solo': true,
  'timeline_notation': true,
  'timeline_griffe': true,
  'timeline_bass': true,
  'timeline_drums': true,
  'timeline_beat': true,
  'timeline_split': false,
  'timeline_sidebar': true,
  'timeline_tooltips': true,
  'timeline_seconds': 8,
  // Tuner defaults: Guitar, A4 = 440 Hz
  'tuner_instrument': 'guitar',
  'tuner_a4_hz': 440,
  'note_capture': 'max',
  'sheet_diagrams': true,
  'sheet_chords': true,
  'sheet_solo': true,
  // Ask AI: null = automatic (on while an AI agent or model server is ready), true/false = the
  // user's choice (Settings › AI)
  'ai_enabled': null,
  // the Ask AI page's token-use card (Don't show again sets it false; Settings › AI brings it back)
  'ai_token_hint': true,
  // Practice: one bar counted in before playing
  'practice_count_in': false,
};

/// The most collapsed Library group cards remembered.
const maxCollapsedGroups = 500;

/// Longest saved `ai_helper` id: `pi:` + 128 + `/` + 128 (see `_name` in the core's ask_ai.dart).
const maxAiHelperIdLength = 260;

final class SettingsStore {
  SettingsStore(this.file);
  final String file;

  static String defaultFile([Map<String, String>? env]) => p.join(xdgConfigHome(env), 'maprisma-chords', 'settings.json');

  Map<String, dynamic> read() {
    final raw = _raw();
    final out = <String, dynamic>{...raw};
    settingDefaults.forEach((key, fallback) {
      final v = raw[key];
      out[key] = valid(key, v) ? v : fallback;
    });
    // optional keys: a broken value on disk is dropped (the window uses its own default)
    // (the Library drop-downs, library_filter_artist / _style / _category: null or missing = All;
    // an artist and a style in lower case, a category's id; cleared when no song has it any more)
    for (final key in const ['window_size', 'window_position', 'chord_mode', 'timeline_lane_order', 'tuner_preset', 'ai_helper', 'library_filter_artist', 'library_filter_style', 'library_filter_category']) {
      if (out.containsKey(key) && !valid(key, out[key])) out.remove(key);
    }
    return out;
  }

  static bool valid(String key, Object? v) => switch (key) {
    'language' => v is String && const {'auto', 'en', 'de', 'fr', 'es', 'it', 'pt', 'nl', 'pl'}.contains(v),
    'corners' => v is String && const {'desktop', 'slight', 'rounded', 'square'}.contains(v),
    'skin' => v is String && perAppSkins.contains(v),
    'appearance' => v is String && const {'desktop', 'light', 'dark'}.contains(v),
    'note_names' => v is String && const {'letters', 'solfege', 'german'}.contains(v),
    'paper' => v is String && const {'a4', 'letter'}.contains(v),
    'library_sort' => v is String && const {'added', 'title', 'lastPlayed'}.contains(v),
    'library_filter_artist' || 'library_filter_style' || 'library_filter_category' =>
      v == null || (v is String && v.isNotEmpty && v.length <= 200 && !v.contains('\x00')),
    'library_group' => v is String && const {'none', 'artist', 'style', 'category'}.contains(v),
    'library_collapsed_groups' => v is List && v.length <= maxCollapsedGroups && v.every((x) => x is String && x.length <= 300),
    'chord_mode' => v is String && const {'guitar', 'piano', 'bass'}.contains(v),
    'tuner_instrument' => v is String && const {'guitar', 'violin', 'bass', 'ukulele'}.contains(v),
    'tuner_a4_hz' => v is int && v >= 430 && v <= 450,
    'tuner_preset' => v is String && v.isNotEmpty && v.length <= 40 && !v.contains('\x00'),
    'note_capture' => v is String && const {'standard', 'high', 'max'}.contains(v),
    // the presets of the wide range; Practice clamps a default outside the normal one
    'default_speed' => v is int && const {40, 50, 75, 100, 120}.contains(v),
    'practice_speed_range' => v is String && const {'normal', 'wide'}.contains(v),
    'max_import_minutes' => v is int && v >= 1 && v <= 120,
    'timeline_seconds' => v is int && const {0, 2, 4, 8, 16}.contains(v),
    'screenshot_key' ||
        'sidebar_collapsed' ||
        'left_handed' ||
        'keep_audio' ||
        'timeline_chords' ||
        'timeline_solo' ||
        'timeline_notation' ||
        'timeline_griffe' ||
        'timeline_bass' ||
        'timeline_drums' ||
        'timeline_beat' ||
        'timeline_split' ||
        'timeline_sidebar' ||
        'timeline_tooltips' ||
        'sheet_diagrams' ||
        'sheet_chords' ||
        'sheet_solo' ||
        'ai_token_hint' ||
        'practice_count_in' => v is bool,
    'ai_enabled' => v == null || v is bool,
    // the chosen AI helper's id (Settings › AI); a number or a NUL in it is dropped, not a crash.
    // Long enough for every id the helper list offers (`lmstudio:<model>` with a 128-character
    // name, the `_name` check in ask_ai.dart); 260 characters, as when ids were `pi:<p>/<m>`.
    'ai_helper' => v == null || (v is String && v.length <= maxAiHelperIdLength && !v.contains('\x00')),
    'window_size' => v is List && v.length == 2 && v.every((x) => x is int && x > 0 && x <= 20000),
    'window_position' => v is List && v.length == 2 && v.every((x) => x is int && x.abs() <= 100000),
    'timeline_lane_order' => v is List && v.length <= 24 && v.every((x) => x is String && x.isNotEmpty),
    _ => true,
  };

  /// The largest settings file read.
  static const maxBytes = 256 * 1024;

  Map<String, dynamic> _raw() {
    try {
      // a regular file only, never through a symlink, bounded; a FIFO cannot block the window
      final text = readRegularNoFollow(file, maxBytes: maxBytes);
      if (text.isEmpty) return {};
      final v = jsonDecode(text);
      return v is Map ? Map<String, dynamic>.from(v) : {};
    } on Object {
      return {};
    }
  }

  /// Sets [key] (refusing a value that is not valid for it) and writes the file, under a lock
  /// (another window or process may write the same file between the read and the write).
  void set(String key, Object? value) {
    final removeSkin = key == 'skin' && (value == null || value == followSkin);
    if (!removeSkin && !valid(key, value)) throw ArgumentError.value(value, key);
    final dir = p.dirname(file);
    // a new folder is made private; an existing one (0755 from older versions) keeps working
    if (!Directory(dir).existsSync()) makePrivateFolder(dir);
    withFileLock(p.join(dir, '.settings.json.lock'), () {
      final next = {..._raw()};
      if (removeSkin) {
        next.remove('skin');
      } else {
        next[key] = value;
      }
      atomicPrivateWrite(file, '${const JsonEncoder.withIndent('  ').convert(next)}\n');
    });
  }
}
