// Maprisma Chords' settings (~/.config/maprisma-chords/settings.json): written atomically,
// unknown keys kept, broken values fall back to their defaults.
import 'dart:convert';
import 'dart:io';

import 'package:maprisma_core_kit/files.dart';
import 'package:path/path.dart' as p;

const settingDefaults = <String, Object?>{
  'language': 'auto',
  'corners': 'desktop',
  'appearance': 'desktop',
  'skin': 'native',
  'screenshot_key': true,
  'sidebar_collapsed': false,
  'left_handed': false,
  // letters (C D E), solfege (Do Re Mi), german (H for B)
  'note_names': 'letters',
  'default_speed': 100,
  'paper': 'a4',
  'keep_audio': true,
  'max_import_minutes': 30,
  'library_sort': 'added',
  'timeline_chords': true,
  'timeline_solo': true,
  'timeline_notation': true,
  'timeline_bass': true,
  'timeline_drums': true,
  'timeline_split': false,
  'timeline_tooltips': true,
  'timeline_seconds': 8,
  'note_capture': 'max',
  'sheet_diagrams': true,
  'sheet_chords': true,
  'sheet_solo': true,
};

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
    for (final key in const ['window_size', 'window_position']) {
      if (out.containsKey(key) && !valid(key, out[key])) out.remove(key);
    }
    return out;
  }

  static bool valid(String key, Object? v) => switch (key) {
    'language' => v is String && const {'auto', 'en', 'de', 'fr', 'es', 'it', 'pt', 'nl', 'pl'}.contains(v),
    'corners' => v is String && const {'desktop', 'slight', 'rounded', 'square'}.contains(v),
    'skin' => v is String && const {'native', 'synthwave', 'cozy', 'terminal', 'disco', 'zen'}.contains(v),
    'appearance' => v is String && const {'desktop', 'light', 'dark'}.contains(v),
    'note_names' => v is String && const {'letters', 'solfege', 'german'}.contains(v),
    'paper' => v is String && const {'a4', 'letter'}.contains(v),
    'library_sort' => v is String && const {'added', 'title', 'lastPlayed'}.contains(v),
    'chord_mode' => v is String && const {'guitar', 'piano', 'bass'}.contains(v),
    'note_capture' => v is String && const {'standard', 'high', 'max'}.contains(v),
    'default_speed' => v is int && const {50, 75, 100}.contains(v),
    'timeline_seconds' => v is int && const {0, 2, 4, 8, 16}.contains(v),
    'screenshot_key' ||
        'sidebar_collapsed' ||
        'left_handed' ||
        'keep_audio' ||
        'timeline_chords' ||
        'timeline_solo' ||
        'timeline_notation' ||
        'timeline_bass' ||
        'timeline_drums' ||
        'timeline_split' ||
        'timeline_tooltips' ||
        'sheet_diagrams' ||
        'sheet_chords' ||
        'sheet_solo' => v is bool,
    'window_size' => v is List && v.length == 2 && v.every((x) => x is int && x > 0 && x <= 20000),
    'window_position' => v is List && v.length == 2 && v.every((x) => x is int && x.abs() <= 100000),
    'timeline_lane_order' => v is List && v.length <= 24 && v.every((x) => x is String && x.isNotEmpty),
    _ => true,
  };

  Map<String, dynamic> _raw() {
    try {
      final f = File(file);
      if (!f.existsSync() || f.lengthSync() > 256 * 1024) return {};
      final v = jsonDecode(f.readAsStringSync());
      return v is Map ? Map<String, dynamic>.from(v) : {};
    } on Object {
      return {};
    }
  }

  /// Sets [key] (refusing a value that is not valid for it) and writes the file.
  void set(String key, Object? value) {
    if (!valid(key, value)) throw ArgumentError.value(value, key);
    atomicPrivateWrite(file, '${const JsonEncoder.withIndent('  ').convert({..._raw(), key: value})}\n');
  }
}
