// Stand-in for the core's Library (plan §2): one folder per song under
// ~/.local/share/maprisma-chords/library/<id>/ with entry.json, audio.<ext>, analysis.json,
// song.cho and practice.json; private (0700/0600) atomic writes; Delete moves to .trash (undo).
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:maprisma_core_kit/files.dart';
import 'package:path/path.dart' as p;

import 'engine.dart';
import 'song.dart';

/// capture: the desktop's sound recorded with Listen.
enum SourceKind { youtube, file, paste, ai, capture }

enum LibrarySort { added, title, lastPlayed }

/// The video id of a YouTube watch / short / youtu.be / music link; null for anything else.
String? youtubeId(String text) {
  final t = text.trim();
  if (t.contains(RegExp(r'\s'))) return null;
  final u = Uri.tryParse(t);
  if (u == null || !(u.scheme == 'https' || u.scheme == 'http')) return null;
  final host = u.host.toLowerCase().replaceFirst(RegExp(r'^(www|m|music)\.'), '');
  final idPattern = RegExp(r'^[A-Za-z0-9_-]{11}$');
  String? id;
  if (host == 'youtu.be') {
    id = u.pathSegments.firstOrNull;
  } else if (host == 'youtube.com') {
    if (u.path == '/watch') id = u.queryParameters['v'];
    if (u.pathSegments.length >= 2 && const {'shorts', 'live', 'embed'}.contains(u.pathSegments.first)) id = u.pathSegments[1];
  }
  return id != null && idPattern.hasMatch(id) ? id : null;
}

class LibraryEntry {
  const LibraryEntry({
    required this.id,
    this.title = '',
    this.artist = '',
    required this.source,
    this.url,
    this.originalPath,
    required this.added,
    this.lastPlayed,
    this.duration,
    this.tags = const [],
    this.favourite = false,
    this.notes = '',
    this.key,
    this.capo = 0,
    this.audioFile,
  });

  final String id, title, artist, notes;
  final SourceKind source;
  final String? url, originalPath;
  final DateTime added;
  final DateTime? lastPlayed;
  final double? duration;
  final List<String> tags;
  final bool favourite;
  final String? key;
  final int capo;

  /// The audio's file name inside the entry folder ("audio.m4a"), null when none is kept.
  final String? audioFile;

  bool get hasAudio => audioFile != null;

  LibraryEntry copyWith({String? title, String? artist, String? notes, DateTime? lastPlayed, double? duration, List<String>? tags, bool? favourite, String? key, int? capo, String? audioFile, bool clearAudio = false}) => LibraryEntry(
    id: id,
    title: title ?? this.title,
    artist: artist ?? this.artist,
    source: source,
    url: url,
    originalPath: originalPath,
    added: added,
    lastPlayed: lastPlayed ?? this.lastPlayed,
    duration: duration ?? this.duration,
    tags: tags ?? this.tags,
    favourite: favourite ?? this.favourite,
    notes: notes ?? this.notes,
    key: key ?? this.key,
    capo: capo ?? this.capo,
    audioFile: clearAudio ? null : audioFile ?? this.audioFile,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'artist': artist,
    'source': {'kind': source.name, 'url': ?url, 'original_path': ?originalPath},
    'added': added.toUtc().toIso8601String(),
    'last_played': lastPlayed?.toUtc().toIso8601String(),
    'duration': duration,
    'tags': tags,
    'favourite': favourite,
    'notes': notes,
    'key': key,
    'capo': capo,
    'audio': audioFile,
  };

  static LibraryEntry? fromJson(Object? v) {
    if (v is! Map || v['id'] is! String) return null;
    final s = v['source'] is Map ? v['source'] as Map : const {};
    String? str(Object? x) => x is String && x.isNotEmpty ? x : null;
    return LibraryEntry(
      id: v['id'] as String,
      title: str(v['title']) ?? '',
      artist: str(v['artist']) ?? '',
      source: SourceKind.values.where((k) => k.name == s['kind']).firstOrNull ?? SourceKind.paste,
      url: str(s['url']),
      originalPath: str(s['original_path']),
      added: DateTime.tryParse('${v['added']}')?.toLocal() ?? DateTime.fromMillisecondsSinceEpoch(0),
      lastPlayed: DateTime.tryParse('${v['last_played']}')?.toLocal(),
      duration: v['duration'] is num ? (v['duration'] as num).toDouble() : null,
      tags: [for (final t in (v['tags'] as List? ?? const [])) if (t is String && t.trim().isNotEmpty) t.trim()],
      favourite: v['favourite'] == true,
      notes: str(v['notes']) ?? '',
      key: str(v['key']),
      capo: v['capo'] is int ? v['capo'] as int : 0,
      audioFile: str(v['audio']) != null && !('${v['audio']}'.contains('/')) ? v['audio'] as String : null,
    );
  }
}

class Library {
  Library(this.root);

  /// ~/.local/share/maprisma-chords/library
  final String root;

  static String defaultRoot([Map<String, String>? env]) => p.join(xdgDataHome(env), 'maprisma-chords', 'library');

  String dir(String id) => p.join(root, id);
  String get _trash => p.join(root, '.trash');

  static final _idPattern = RegExp(r'^[a-z0-9-]{6,64}$');

  static String newId() {
    final r = Random.secure();
    final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(RegExp(r'[^0-9]'), '').substring(0, 14);
    return '$stamp-${List.generate(6, (_) => r.nextInt(16).toRadixString(16)).join()}';
  }

  void _write(String path, String text) => atomicPrivateWrite(path, text);

  String? _read(String path, {int max = 4 * 1024 * 1024}) {
    try {
      final f = File(path);
      if (!f.existsSync() || f.lengthSync() > max) return null;
      return f.readAsStringSync();
    } on Object {
      return null;
    }
  }

  List<LibraryEntry> all() {
    final d = Directory(root);
    if (!d.existsSync()) return [];
    final out = <LibraryEntry>[];
    for (final e in d.listSync(followLinks: false).whereType<Directory>()) {
      final id = p.basename(e.path);
      if (!_idPattern.hasMatch(id)) continue;
      final text = _read(p.join(e.path, 'entry.json'), max: 256 * 1024);
      if (text == null) continue;
      try {
        final entry = LibraryEntry.fromJson(jsonDecode(text));
        if (entry != null && entry.id == id) out.add(entry);
      } on FormatException {
        continue;
      }
    }
    return out;
  }

  /// Search (title, artist, tags, notes), filters and sort.
  List<LibraryEntry> list({String query = '', LibrarySort sort = LibrarySort.added, String? tag, SourceKind? source, bool favourites = false}) {
    final q = query.trim().toLowerCase();
    final out = all().where((e) {
      if (favourites && !e.favourite) return false;
      if (source != null && e.source != source) return false;
      if (tag != null && !e.tags.contains(tag)) return false;
      if (q.isEmpty) return true;
      return '${e.title}\n${e.artist}\n${e.tags.join(' ')}\n${e.notes}'.toLowerCase().contains(q);
    }).toList();
    switch (sort) {
      case LibrarySort.added:
        out.sort((a, b) => b.added.compareTo(a.added));
      case LibrarySort.title:
        out.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
      case LibrarySort.lastPlayed:
        out.sort((a, b) => (b.lastPlayed ?? DateTime(0)).compareTo(a.lastPlayed ?? DateTime(0)));
    }
    return out;
  }

  Set<String> get tags => {for (final e in all()) ...e.tags};

  LibraryEntry? get(String id) {
    if (!_idPattern.hasMatch(id)) return null;
    final text = _read(p.join(dir(id), 'entry.json'), max: 256 * 1024);
    if (text == null) return null;
    try {
      return LibraryEntry.fromJson(jsonDecode(text));
    } on FormatException {
      return null;
    }
  }

  LibraryEntry add({String title = '', String artist = '', required SourceKind source, String? url, String? originalPath}) {
    makePrivateFolder(root);
    final id = newId();
    makePrivateFolder(dir(id));
    final e = LibraryEntry(id: id, title: title, artist: artist, source: source, url: url, originalPath: originalPath, added: DateTime.now());
    update(e);
    return e;
  }

  void update(LibraryEntry e) => _write(p.join(dir(e.id), 'entry.json'), '${const JsonEncoder.withIndent('  ').convert(e.toJson())}\n');

  /// A copy of the dropped file as `audio.<ext>` (private), recorded in entry.json.
  LibraryEntry copyAudio(LibraryEntry e, String path) {
    final ext = p.extension(path).toLowerCase().replaceAll(RegExp(r'[^a-z0-9.]'), '');
    final name = 'audio${ext.isEmpty ? '' : ext}';
    final target = p.join(dir(e.id), name);
    final tmp = '$target.part';
    File(path).copySync(tmp);
    chmodPath(tmp, 0x180);
    File(tmp).renameSync(target);
    final next = e.copyWith(audioFile: name);
    update(next);
    return next;
  }

  String? audioPath(LibraryEntry e) {
    final f = e.audioFile;
    if (f == null) return null;
    final path = p.join(dir(e.id), f);
    return File(path).existsSync() ? path : null;
  }

  /// The engine saved the YouTube audio into the folder: record it.
  LibraryEntry adoptAudio(LibraryEntry e, String path) {
    if (p.dirname(path) != dir(e.id) || !File(path).existsSync()) return e;
    final next = e.copyWith(audioFile: p.basename(path));
    update(next);
    return next;
  }

  void saveAnalysis(String id, Analysis a) => _write(p.join(dir(id), 'analysis.json'), jsonEncode(a.toJson()));

  Analysis? readAnalysis(String id) {
    final t = _read(p.join(dir(id), 'analysis.json'));
    if (t == null) return null;
    try {
      return Analysis.fromJson(jsonDecode(t));
    } on FormatException {
      return null;
    }
  }

  /// The sheet as ChordPro; key and capo also go into entry.json for the list.
  void saveSong(String id, Song song) {
    _write(p.join(dir(id), 'song.cho'), ChordPro.write(song));
    final e = get(id);
    if (e != null) {
      update(e.copyWith(title: song.title.isEmpty ? null : song.title, artist: song.artist.isEmpty ? null : song.artist, key: song.key, capo: song.capo));
    }
  }

  String? readSongText(String id) => _read(p.join(dir(id), 'song.cho'));

  /// The sheet with the engine's timeline and beats (when there is an analysis).
  Song? readSong(String id) {
    final text = readSongText(id);
    final a = readAnalysis(id);
    if (text == null && a == null) return null;
    var song = text == null ? null : ChordPro.parse(text);
    if (a != null) {
      song ??= Song(key: a.key, tempo: a.tempo);
      song = song.copyWith(timeline: a.chords, beats: a.beats, tempo: song.tempo ?? a.tempo, key: song.key ?? a.key);
    }
    return song;
  }

  Map<String, Object?> readPractice(String id) {
    final t = _read(p.join(dir(id), 'practice.json'), max: 64 * 1024);
    if (t == null) return {};
    try {
      final v = jsonDecode(t);
      return v is Map ? Map<String, Object?>.from(v) : {};
    } on FormatException {
      return {};
    }
  }

  void savePractice(String id, Map<String, Object?> data) {
    if (!Directory(dir(id)).existsSync()) return;
    _write(p.join(dir(id), 'practice.json'), jsonEncode({...readPractice(id), ...data}));
  }

  /// Moved to .trash (undo with [restore]); the trash is emptied by [emptyTrash].
  void delete(String id) {
    if (!_idPattern.hasMatch(id) || !Directory(dir(id)).existsSync()) return;
    makePrivateFolder(_trash);
    final to = p.join(_trash, id);
    if (Directory(to).existsSync()) Directory(to).deleteSync(recursive: true);
    Directory(dir(id)).renameSync(to);
  }

  bool restore(String id) {
    final from = p.join(_trash, id);
    if (!_idPattern.hasMatch(id) || !Directory(from).existsSync() || Directory(dir(id)).existsSync()) return false;
    Directory(from).renameSync(dir(id));
    return true;
  }

  void emptyTrash() {
    final t = Directory(_trash);
    if (t.existsSync()) t.deleteSync(recursive: true);
  }

  /// Removes the folder for good (an import that was cancelled).
  void discard(String id) {
    if (!_idPattern.hasMatch(id)) return;
    final d = Directory(dir(id));
    if (d.existsSync()) d.deleteSync(recursive: true);
  }

  LibraryEntry removeAudio(LibraryEntry e) {
    final path = audioPath(e);
    if (path != null) File(path).deleteSync();
    final next = e.copyWith(clearAudio: true);
    update(next);
    return next;
  }

  int sizeOf(String id) => _size(Directory(dir(id)));

  int totalSize() => _size(Directory(root), skipTrash: true);

  int _size(Directory d, {bool skipTrash = false}) {
    if (!d.existsSync()) return 0;
    var n = 0;
    for (final f in d.listSync(recursive: true, followLinks: false)) {
      if (skipTrash && p.split(p.relative(f.path, from: root)).first == '.trash') continue;
      if (f is File) n += f.lengthSync();
    }
    return n;
  }

  /// The entry that already holds this YouTube video.
  LibraryEntry? findByUrl(String url) {
    final id = youtubeId(url);
    if (id == null) return null;
    return all().where((e) => e.url != null && youtubeId(e.url!) == id).firstOrNull;
  }
}
