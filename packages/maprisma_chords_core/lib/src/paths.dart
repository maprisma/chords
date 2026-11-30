import 'dart:io';

import 'package:maprisma_core_kit/files.dart'
    show chmodPath, makePrivateFolder, userHome, xdgConfigHome, xdgDataHome;
import 'package:path/path.dart' as p;

/// Where Maprisma Chords keeps its files:
///
/// - `~/.config/maprisma-chords/settings.json` (app settings)
/// - `~/.local/share/maprisma-chords/library/` (saved song entries)
/// - `~/.local/share/maprisma-chords/rhythms/` (user rhythm presets)
final class ChordsPaths {
  ChordsPaths({required this.home, required this.config, required this.data});

  /// From the environment (`XDG_*_HOME` when absolute, else defaults under `HOME`).
  factory ChordsPaths.fromEnvironment([Map<String, String>? environment]) {
    final env = environment ?? Platform.environment;
    return ChordsPaths(
      home: userHome(env),
      config: p.join(xdgConfigHome(env), 'maprisma-chords'),
      data: p.join(xdgDataHome(env), 'maprisma-chords'),
    );
  }

  final String home;
  final String config;
  final String data;

  String get settingsFile => p.join(config, 'settings.json');
  String get libraryDir => p.join(data, 'library');
  String get trashDir => p.join(libraryDir, '.trash');
  String get rhythmsDir => p.join(data, 'rhythms');

  /// Creates the config and library folders privately (`0700`) when missing.
  void ensure() {
    for (final dir in [config, data, libraryDir]) {
      makePrivateFolder(dir);
      chmodPath(dir, 0x1c0);
    }
  }
}
