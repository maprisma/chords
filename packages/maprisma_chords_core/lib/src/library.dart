/// Persistent song library stored under `~/.local/share/maprisma-chords/library/<id>/`.
///
/// Every write uses private atomic primitives (`0700`/`0600`, `O_NOFOLLOW`,
/// `O_EXCL` + `fsync` + atomic rename) from `maprisma_core_kit/files.dart`.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:maprisma_core_kit/files.dart'
    show
        atomicPrivateWrite,
        atomicPrivateWriteBytes,
        chmodPath,
        makePrivateFolder,
        readRegularBytes,
        readRegularNoFollow;
import 'package:path/path.dart' as p;

import 'engine.dart';
import 'formats.dart';
import 'simplifier.dart';
import 'song.dart';
import 'theory.dart';

/// Error thrown by [SongLibrary] operations.
final class LibraryError implements Exception {
  LibraryError(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'LibraryError($code): $message';
}

/// Origin of a library entry.
enum SourceKind {
  youtube,
  file,
  paste,
  ai,

  /// The desktop's sound recorded with Listen (the window's capture import); may keep the
  /// YouTube link it was played from.
  capture;

  static SourceKind parse(String value) {
    for (final k in values) {
      if (k.name == value) return k;
    }
    throw FormatException('Invalid source kind: "$value"');
  }
}

/// Allowed audio file extensions stored in library entries.
const supportedAudioExtensions = {
  '.m4a',
  '.mp3',
  '.wav',
  '.flac',
  '.ogg',
  '.aac',
  '.opus',
};

const _maxMetaBytes = 2 * 1024 * 1024;
const _maxAnalysisBytes = 16 * 1024 * 1024;
const _maxAudioCopyBytes = 350 * 1024 * 1024;

final _validEntryId = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
final _youtubeIdPattern = RegExp(r'^[A-Za-z0-9_-]{11}$');

const _youtubeHosts = {
  'youtube.com',
  'www.youtube.com',
  'm.youtube.com',
  'music.youtube.com',
  'youtu.be',
  'www.youtu.be',
  'www.youtube-nocookie.com',
  'youtube-nocookie.com',
};

/// Extracts the 11-character YouTube video ID from standard watch, short,
/// embed, live, or `youtu.be` URLs (with or without `http(s)://`), or returns
/// `null` if invalid.
String? extractYouTubeVideoId(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) return null;
  final hasScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(trimmed);
  final candidateUrl = hasScheme ? trimmed : 'https://$trimmed';
  final uri = Uri.tryParse(candidateUrl);
  if (uri == null) return null;
  if (uri.scheme != 'https' && uri.scheme != 'http') return null;
  final host = uri.host.toLowerCase();
  if (!_youtubeHosts.contains(host)) return null;

  String? candidate;
  if (host == 'youtu.be' || host == 'www.youtu.be') {
    if (uri.pathSegments.isNotEmpty) {
      candidate = uri.pathSegments.first;
    }
  } else {
    final segs = uri.pathSegments;
    if (segs.isNotEmpty && segs.first == 'watch') {
      candidate = uri.queryParameters['v'];
    } else if (segs.length >= 2 &&
        const {'shorts', 'embed', 'live', 'v'}.contains(segs.first)) {
      candidate = segs[1];
    } else if (segs.isEmpty) {
      candidate = uri.queryParameters['v'];
    }
  }

  if (candidate == null || !_youtubeIdPattern.hasMatch(candidate)) return null;
  return candidate;
}

/// Normalizes a YouTube URL to `https://www.youtube.com/watch?v=<id>`, or `null`.
String? normalizeYouTubeUrl(String rawUrl) {
  final id = extractYouTubeVideoId(rawUrl);
  return id == null ? null : 'https://www.youtube.com/watch?v=$id';
}

/// Finds and normalizes a YouTube video URL anywhere inside [rawText] (e.g. a
/// bare link, `text/x-moz-url` (`url\ntitle`), wrapped in `<...>` or quotes, or
/// copied share text like `"Song title https://youtu.be/..."`).
String? findYouTubeUrl(String rawText) {
  final trimmed = rawText.trim();
  if (trimmed.isEmpty) return null;
  final direct = normalizeYouTubeUrl(trimmed);
  if (direct != null) return direct;
  // Scan whitespace/newline-separated tokens (strip surrounding punctuation/brackets).
  final strip = RegExp(r'''^[<("'\[{\s]+|[>)"'\]}\s,;]+$''');
  for (final token in trimmed.split(RegExp(r'\s+'))) {
    final cleaned = token.replaceAll(strip, '');
    if (cleaned.isEmpty) continue;
    final found = normalizeYouTubeUrl(cleaned);
    if (found != null) return found;
  }
  // Scan explicit URL substrings inside arbitrary text.
  for (final m in RegExp(r'https?://[^\s<>"\)\]]+', caseSensitive: false).allMatches(trimmed)) {
    final found = normalizeYouTubeUrl(m.group(0)!);
    if (found != null) return found;
  }
  return null;
}

/// True when [rawUrl] points to a YouTube host (even if it has no single video
/// ID, such as a playlist, channel, search page, or home URL).
bool isYouTubeHostUrl(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty || trimmed.contains('\n') || trimmed.contains(' ')) return false;
  final hasScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(trimmed);
  final uri = Uri.tryParse(hasScheme ? trimmed : 'https://$trimmed');
  if (uri == null) return false;
  if (uri.scheme != 'https' && uri.scheme != 'http') return false;
  return _youtubeHosts.contains(uri.host.toLowerCase());
}

/// Metadata describing where a library song came from.
final class SongSource {
  factory SongSource({
    required SourceKind kind,
    String? url,
    String? videoId,
    String? originalPath,
  }) {
    String? resolvedUrl = url;
    String? resolvedVideoId = videoId;
    if ((kind == SourceKind.youtube || kind == SourceKind.capture) && url != null) {
      final extracted = extractYouTubeVideoId(url);
      if (extracted != null) {
        resolvedVideoId ??= extracted;
        resolvedUrl = 'https://www.youtube.com/watch?v=$extracted';
      }
    }
    return SongSource._(
      kind: kind,
      url: resolvedUrl,
      videoId: resolvedVideoId,
      originalPath: originalPath,
    );
  }

  const SongSource._({
    required this.kind,
    this.url,
    this.videoId,
    this.originalPath,
  });

  final SourceKind kind;
  final String? url;
  final String? videoId;
  final String? originalPath;

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    if (url != null) 'url': url,
    if (videoId != null) 'video_id': videoId,
    if (originalPath != null) 'original_path': originalPath,
  };

  factory SongSource.fromJson(Map<String, Object?> json) {
    final kindRaw = json['kind'];
    if (kindRaw is! String) throw FormatException('SongSource missing kind');
    final rawUrl = json['url'];
    final rawVideoId = json['video_id'];
    final rawOrig = json['original_path'];
    if ((rawUrl != null && rawUrl is! String) ||
        (rawVideoId != null && rawVideoId is! String) ||
        (rawOrig != null && rawOrig is! String)) {
      throw FormatException('Invalid SongSource JSON: $json');
    }
    return SongSource(
      kind: SourceKind.parse(kindRaw),
      url: rawUrl as String?,
      videoId: rawVideoId as String?,
      originalPath: rawOrig as String?,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SongSource &&
      kind == other.kind &&
      url == other.url &&
      videoId == other.videoId &&
      originalPath == other.originalPath;

  @override
  int get hashCode => Object.hash(kind, url, videoId, originalPath);
}

/// How Practice shows the song: a timeline with a chords lane and a solo lane (the default),
/// or the big chord diagram with the countdown ring.
enum PracticeView {
  timeline,
  big;

  /// `timeline` or `big`; anything else (or nothing) is the default, [timeline].
  static PracticeView parse(Object? value) => value == 'big' ? big : timeline;
}

/// Saved practice state in `practice.json`.
/// A strumming pattern: D, U, X, - and spaces (≤ 32), with at least one D or U stroke.
bool validStrum(Object? v) => v is String && RegExp(r'^[DUXdux\- ]{1,32}$').hasMatch(v) && RegExp('[DUdu]').hasMatch(v);

/// Half time, as detected, double time.
bool validTempoFactor(Object? v) => v is num && (v == 0.5 || v == 1 || v == 2);

final class PracticeState {
  const PracticeState({
    this.speed = 1.0,
    this.loopStart,
    this.loopEnd,
    this.progress = 0.0,
    this.transpose = 0,
    this.capo,
    this.easy = false,
    this.reduce = false,
    this.strum,
    this.tempoFactor = 1.0,
    this.mainChords,
    this.view = PracticeView.timeline,
  });

  final double speed;
  final double? loopStart;
  final double? loopEnd;
  final double progress;

  /// The sheet's view as the window left it: transposed by [transpose] semitones (−11..11),
  /// the capo the user chose ([capo] null: the song's own), [easy] (the simplifier picks the
  /// capo) and [reduce] (Simplifier's reduced chords).
  final int transpose;
  final int? capo;
  final bool easy;
  final bool reduce;

  /// How the beat grid is read: 0.5 half time (every second beat), 2.0 double time, 1.0 as
  /// detected. Any other value counts as 1.0.
  final double tempoFactor;

  /// Main chords only ([Simplifier.cleanTimeline] on detected songs); null: not chosen yet.
  final bool? mainChords;

  /// The strumming pattern for Practice (from Ask AI's beginner tips), e.g. `D DU UDU`.
  final String? strum;

  /// Practice's view of this song (`practice_view`, written only when not the default).
  final PracticeView view;

  PracticeState copyWith({
    double? speed,
    double? loopStart,
    double? loopEnd,
    bool clearLoop = false,
    double? progress,
    int? transpose,
    int? capo,
    bool clearCapo = false,
    bool? easy,
    bool? reduce,
    String? strum,
    bool clearStrum = false,
    double? tempoFactor,
    bool? mainChords,
    PracticeView? view,
  }) => PracticeState(
    speed: (speed ?? this.speed).clamp(0.5, 1.0),
    loopStart: clearLoop ? null : (loopStart ?? this.loopStart),
    loopEnd: clearLoop ? null : (loopEnd ?? this.loopEnd),
    progress: (progress ?? this.progress).clamp(0.0, 1.0),
    transpose: (transpose ?? this.transpose).clamp(-11, 11),
    capo: clearCapo ? null : (capo ?? this.capo)?.clamp(0, 12),
    easy: easy ?? this.easy,
    reduce: reduce ?? this.reduce,
    strum: clearStrum ? null : (validStrum(strum) ? strum!.toUpperCase() : this.strum),
    tempoFactor: validTempoFactor(tempoFactor) ? tempoFactor! : this.tempoFactor,
    mainChords: mainChords ?? this.mainChords,
    view: view ?? this.view,
  );

  Map<String, Object?> toJson() => {
    'speed': speed,
    if (loopStart != null && loopEnd != null)
      'loop': {'a': loopStart, 'b': loopEnd},
    'progress': progress,
    if (transpose != 0 || capo != null || easy || reduce)
      'view': {'transpose': transpose, 'capo': ?capo, 'easy': easy, 'reduce': reduce},
    'strum': ?strum,
    if (tempoFactor != 1.0) 'tempo_factor': tempoFactor,
    'main_chords': ?mainChords,
    if (view != PracticeView.timeline) 'practice_view': view.name,
  };

  factory PracticeState.fromJson(Map<String, Object?> json) {
    final rawSpeed = json['speed'];
    final rawProgress = json['progress'];
    if ((rawSpeed != null && rawSpeed is! num) ||
        (rawProgress != null && rawProgress is! num)) {
      throw FormatException('Invalid PracticeState JSON: $json');
    }
    final speedVal = rawSpeed is num ? rawSpeed.toDouble() : 1.0;
    final progressVal = rawProgress is num ? rawProgress.toDouble() : 0.0;
    if (speedVal.isNaN || speedVal.isInfinite || progressVal.isNaN || progressVal.isInfinite) {
      throw FormatException('Non-finite PracticeState values: $json');
    }
    final speed = speedVal.clamp(0.5, 1.0);
    final progress = progressVal.clamp(0.0, 1.0);
    double? loopStart;
    double? loopEnd;
    final loop = json['loop'];
    if (loop != null) {
      if (loop is! Map) throw FormatException('Invalid PracticeState loop: $json');
      final a = loop['a'];
      final b = loop['b'];
      if ((a != null && a is! num) || (b != null && b is! num)) {
        throw FormatException('Invalid PracticeState loop bounds: $json');
      }
      loopStart = a is num ? a.toDouble() : null;
      loopEnd = b is num ? b.toDouble() : null;
      // a loop must start at 0 or later and end after it starts; else there is none
      if (loopStart == null || loopEnd == null || !loopStart.isFinite || !loopEnd.isFinite || loopStart < 0 || loopEnd <= loopStart) {
        loopStart = null;
        loopEnd = null;
      }
    }
    // the sheet's view and the strum pattern: a broken value falls back to its default
    final view = json['view'] is Map ? json['view'] as Map : const {};
    final rawStrum = json['strum'];
    return PracticeState(
      speed: speed,
      loopStart: loopStart,
      loopEnd: loopEnd,
      progress: progress,
      transpose: view['transpose'] is int ? (view['transpose'] as int).clamp(-11, 11) : 0,
      capo: view['capo'] is int ? (view['capo'] as int).clamp(0, 12) : null,
      easy: view['easy'] == true,
      reduce: view['reduce'] == true,
      strum: validStrum(rawStrum) ? (rawStrum as String).toUpperCase() : null,
      tempoFactor: validTempoFactor(json['tempo_factor']) ? (json['tempo_factor'] as num).toDouble() : 1.0,
      mainChords: json['main_chords'] is bool ? json['main_chords'] as bool : null,
      view: PracticeView.parse(json['practice_view']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PracticeState &&
      speed == other.speed &&
      loopStart == other.loopStart &&
      loopEnd == other.loopEnd &&
      progress == other.progress &&
      transpose == other.transpose &&
      capo == other.capo &&
      easy == other.easy &&
      reduce == other.reduce &&
      strum == other.strum &&
      tempoFactor == other.tempoFactor &&
      mainChords == other.mainChords &&
      view == other.view;

  @override
  int get hashCode => Object.hash(speed, loopStart, loopEnd, progress, transpose, capo, easy, reduce, strum, tempoFactor, mainChords, view);
}

/// Metadata stored in `entry.json` for one song in the library.
final class LibraryEntry {
  LibraryEntry({
    required this.id,
    required this.title,
    this.artist = '',
    required this.source,
    required this.addedAt,
    this.lastPlayedAt,
    this.durationSeconds,
    this.key,
    this.capo = 0,
    List<String> tags = const [],
    this.favourite = false,
    this.notes = '',
    this.audioFile,
  }) : tags = List<String>.unmodifiable(tags);

  final String id;
  final String title;
  final String artist;
  final SongSource source;
  final DateTime addedAt;
  final DateTime? lastPlayedAt;
  final double? durationSeconds;
  /// The sounding (concert) key of the song, independent of [capo].
  final MusicalKey? key;
  final int capo;
  final List<String> tags;
  final bool favourite;
  final String notes;

  /// Relative filename of the stored audio file (e.g. `audio.m4a`), or `null`.
  final String? audioFile;

  /// The played key of the written chord shapes (`key − capo`) for display.
  MusicalKey? get playedKey => key?.transpose(-capo);

  bool get hasAudio => audioFile != null && audioFile!.isNotEmpty;

  LibraryEntry _withId(String nextId) => LibraryEntry(
    id: nextId,
    title: title,
    artist: artist,
    source: source,
    addedAt: addedAt,
    lastPlayedAt: lastPlayedAt,
    durationSeconds: durationSeconds,
    key: key,
    capo: capo,
    tags: tags,
    favourite: favourite,
    notes: notes,
    audioFile: audioFile,
  );

  LibraryEntry copyWith({
    String? title,
    String? artist,
    SongSource? source,
    DateTime? addedAt,
    DateTime? lastPlayedAt,
    double? durationSeconds,
    MusicalKey? key,
    bool clearKey = false,
    int? capo,
    List<String>? tags,
    bool? favourite,
    String? notes,
    String? audioFile,
    bool clearAudioFile = false,
  }) => LibraryEntry(
    id: id,
    title: title ?? this.title,
    artist: artist ?? this.artist,
    source: source ?? this.source,
    addedAt: addedAt ?? this.addedAt,
    lastPlayedAt: lastPlayedAt ?? this.lastPlayedAt,
    durationSeconds: durationSeconds ?? this.durationSeconds,
    key: clearKey ? null : (key ?? this.key),
    capo: capo ?? this.capo,
    tags: tags ?? this.tags,
    favourite: favourite ?? this.favourite,
    notes: notes ?? this.notes,
    audioFile: clearAudioFile ? null : (audioFile ?? this.audioFile),
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'artist': artist,
    'source': source.toJson(),
    'added_at': addedAt.toUtc().toIso8601String(),
    if (lastPlayedAt != null) 'last_played_at': lastPlayedAt!.toUtc().toIso8601String(),
    if (durationSeconds != null) 'duration_seconds': durationSeconds,
    if (key != null) 'key': key!.toJson(),
    'capo': capo,
    'tags': tags,
    'favourite': favourite,
    'notes': notes,
    if (audioFile != null) 'audio_file': audioFile,
  };

  factory LibraryEntry.fromJson(Map<String, Object?> json) {
    final id = json['id'];
    final title = json['title'];
    final sourceRaw = json['source'];
    final addedRaw = json['added_at'];
    if (id is! String || title is! String || sourceRaw is! Map || addedRaw is! String) {
      throw FormatException('Invalid LibraryEntry JSON: $json');
    }
    final addedAt = DateTime.parse(addedRaw).toUtc();

    final lastPlayedRaw = json['last_played_at'];
    if (lastPlayedRaw != null && lastPlayedRaw is! String) {
      throw FormatException('Invalid last_played_at in LibraryEntry: $json');
    }
    final lastPlayedAt =
        lastPlayedRaw == null ? null : DateTime.parse(lastPlayedRaw as String).toUtc();

    final rawArtist = json['artist'];
    if (rawArtist != null && rawArtist is! String) {
      throw FormatException('Invalid artist in LibraryEntry: $json');
    }
    final rawDuration = json['duration_seconds'];
    if (rawDuration != null && rawDuration is! num) {
      throw FormatException('Invalid duration_seconds in LibraryEntry: $json');
    }
    final durationSeconds = rawDuration is num ? rawDuration.toDouble() : null;
    if (durationSeconds != null &&
        (durationSeconds.isNaN || durationSeconds.isInfinite || durationSeconds < 0)) {
      throw FormatException('Invalid duration_seconds value in LibraryEntry: $json');
    }
    final rawCapo = json['capo'];
    if (rawCapo != null && rawCapo is! int) {
      throw FormatException('Invalid capo in LibraryEntry: $json');
    }
    final capo = (rawCapo as int?) ?? 0;
    if (capo < 0 || capo > 12) {
      throw FormatException('Capo out of range in LibraryEntry: $capo');
    }
    final rawFav = json['favourite'];
    if (rawFav != null && rawFav is! bool) {
      throw FormatException('Invalid favourite in LibraryEntry: $json');
    }
    final rawNotes = json['notes'];
    if (rawNotes != null && rawNotes is! String) {
      throw FormatException('Invalid notes in LibraryEntry: $json');
    }
    final rawAudio = json['audio_file'];
    if (rawAudio != null && rawAudio is! String) {
      throw FormatException('Invalid audio_file in LibraryEntry: $json');
    }

    final rawTags = json['tags'];
    if (rawTags != null && rawTags is! List) {
      throw FormatException('Invalid tags in LibraryEntry: $json');
    }
    final tags = <String>[];
    if (rawTags is List) {
      for (final t in rawTags) {
        if (t is! String) {
          throw FormatException('Invalid tag entry in LibraryEntry: $t');
        }
        tags.add(t);
      }
    }

    return LibraryEntry(
      id: id,
      title: title,
      artist: (rawArtist as String?) ?? '',
      source: SongSource.fromJson(Map<String, Object?>.from(sourceRaw)),
      addedAt: addedAt,
      lastPlayedAt: lastPlayedAt,
      durationSeconds: durationSeconds,
      key: json['key'] == null ? null : MusicalKey.fromJson(json['key']),
      capo: capo,
      tags: tags,
      favourite: (rawFav as bool?) ?? false,
      notes: (rawNotes as String?) ?? '',
      audioFile: rawAudio as String?,
    );
  }
}

/// Sort order for [SongLibrary.list].
enum LibrarySort {
  addedDesc,
  addedAsc,
  titleAsc,
  titleDesc,
  lastPlayedDesc,
}

/// Result of exporting a library entry to a folder.
final class ExportResult {
  const ExportResult({this.chordProPath, this.audioPath});

  final String? chordProPath;
  final String? audioPath;

  Map<String, Object?> toJson() => {
    if (chordProPath != null) 'chordpro_path': chordProPath,
    if (audioPath != null) 'audio_path': audioPath,
  };
}

/// File-backed song library under [rootDir] (`~/.local/share/maprisma-chords/library/`).
final class SongLibrary {
  SongLibrary(this.rootDir, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final String rootDir;
  final DateTime Function() _clock;
  static final _random = Random.secure();

  String get trashDir => p.join(rootDir, '.trash');

  void _ensureRoot() {
    makePrivateFolder(rootDir);
    chmodPath(rootDir, 0x1c0);
  }

  void _ensureTrash() {
    _ensureRoot();
    makePrivateFolder(trashDir);
    chmodPath(trashDir, 0x1c0);
  }

  static void _validateId(String id) {
    if (!_validEntryId.hasMatch(id)) {
      throw LibraryError('invalid_id', 'Invalid library entry id: "$id"');
    }
  }

  /// Folder path for entry [id].
  String entryDir(String id) {
    _validateId(id);
    return p.join(rootDir, id);
  }

  String _trashEntryDir(String id) {
    _validateId(id);
    return p.join(trashDir, id);
  }

  /// Ensures the private `0700` folder for [id] exists and returns its path.
  String prepareEntryDir(String id) {
    _ensureRoot();
    final dir = entryDir(id);
    makePrivateFolder(dir);
    chmodPath(dir, 0x1c0);
    return dir;
  }

  /// Generates a unique URL-safe entry id.
  String generateId() {
    _ensureRoot();
    for (var attempt = 0; attempt < 32; attempt++) {
      final ts = _clock().toUtc().millisecondsSinceEpoch.toRadixString(36);
      final rand = List.generate(6, (_) => _random.nextInt(36).toRadixString(36)).join();
      final id = '$ts-$rand';
      if (FileSystemEntity.typeSync(entryDir(id), followLinks: false) ==
              FileSystemEntityType.notFound &&
          FileSystemEntity.typeSync(_trashEntryDir(id), followLinks: false) ==
              FileSystemEntityType.notFound) {
        return id;
      }
    }
    throw LibraryError('id_collision', 'Could not allocate unique entry id');
  }

  /// Reads one entry by [id], or `null` if not found.
  LibraryEntry? get(String id) {
    if (!_validEntryId.hasMatch(id)) return null;
    return _readEntryFromDir(entryDir(id));
  }

  LibraryEntry _require(String id) {
    final entry = get(id);
    if (entry == null) {
      throw LibraryError('not_found', 'Library entry not found: $id');
    }
    return entry;
  }

  LibraryEntry? _readEntryFromDir(String dir, {String? folderId}) {
    final raw = readRegularNoFollow(p.join(dir, 'entry.json'), maxBytes: _maxMetaBytes);
    if (raw.isEmpty) return null;
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return null;
      final parsed = LibraryEntry.fromJson(Map<String, Object?>.from(data));
      // The folder name is the canonical ID; repair mismatches (e.g. manually copied folders).
      final expectedId = folderId ?? p.basename(dir);
      return parsed.id == expectedId ? parsed : parsed._withId(expectedId);
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    } on TypeError {
      return null;
    }
  }

  void _writeEntry(LibraryEntry entry) {
    final dir = prepareEntryDir(entry.id);
    final jsonText = '${const JsonEncoder.withIndent('  ').convert(entry.toJson())}\n';
    atomicPrivateWrite(p.join(dir, 'entry.json'), jsonText, privateFolder: true);
  }

  /// Finds an existing library entry matching a YouTube [videoId].
  LibraryEntry? findByYouTubeId(String videoId) {
    if (!_youtubeIdPattern.hasMatch(videoId)) return null;
    for (final entry in _allEntries(rootDir)) {
      // a Listen recording of a video counts as that video too
      if (entry.source.kind != SourceKind.youtube && entry.source.kind != SourceKind.capture) continue;
      final existingId =
          entry.source.videoId ??
          (entry.source.url == null ? null : extractYouTubeVideoId(entry.source.url!));
      if (existingId == videoId) return entry;
    }
    return null;
  }

  /// Finds an existing library entry matching any YouTube URL pointing to the
  /// same video ID.
  LibraryEntry? findByYouTubeUrl(String url) {
    final id = extractYouTubeVideoId(url);
    return id == null ? null : findByYouTubeId(id);
  }

  /// Lists library entries with optional search, filters, and sort order.
  List<LibraryEntry> list({
    String? search,
    LibrarySort sort = LibrarySort.addedDesc,
    String? tag,
    SourceKind? source,
    bool? favouriteOnly,
  }) {
    // a growable copy: an empty library answers a constant list, which can't be sorted
    var entries = [..._allEntries(rootDir)];

    if (source != null) {
      entries = entries.where((e) => e.source.kind == source).toList();
    }
    if (favouriteOnly == true) {
      entries = entries.where((e) => e.favourite).toList();
    }
    if (tag != null && tag.trim().isNotEmpty) {
      final want = tag.trim().toLowerCase();
      entries = entries
          .where((e) => e.tags.any((t) => t.toLowerCase() == want))
          .toList();
    }
    if (search != null && search.trim().isNotEmpty) {
      final q = search.trim().toLowerCase();
      entries = entries.where((e) {
        return e.title.toLowerCase().contains(q) ||
            e.artist.toLowerCase().contains(q) ||
            e.notes.toLowerCase().contains(q) ||
            e.tags.any((t) => t.toLowerCase().contains(q));
      }).toList();
    }

    entries.sort((a, b) => switch (sort) {
      LibrarySort.addedDesc => b.addedAt.compareTo(a.addedAt),
      LibrarySort.addedAsc => a.addedAt.compareTo(b.addedAt),
      LibrarySort.titleAsc => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
      LibrarySort.titleDesc => b.title.toLowerCase().compareTo(a.title.toLowerCase()),
      LibrarySort.lastPlayedDesc => _compareLastPlayed(a, b),
    });

    return entries;
  }

  static int _compareLastPlayed(LibraryEntry a, LibraryEntry b) {
    final ap = a.lastPlayedAt;
    final bp = b.lastPlayedAt;
    if (ap == null && bp == null) return b.addedAt.compareTo(a.addedAt);
    if (ap == null) return 1;
    if (bp == null) return -1;
    return bp.compareTo(ap);
  }

  List<LibraryEntry> _allEntries(String baseDir) {
    if (FileSystemEntity.typeSync(baseDir, followLinks: false) !=
        FileSystemEntityType.directory) {
      return const [];
    }
    final out = <LibraryEntry>[];
    for (final entity in Directory(baseDir).listSync(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('.') || !_validEntryId.hasMatch(name)) continue;
      final entry = _readEntryFromDir(entity.path, folderId: name);
      if (entry != null) out.add(entry);
    }
    return out;
  }

  /// Adds a new song to the library.
  ///
  /// If [source] is a YouTube URL whose video ID is already in the library,
  /// returns the existing entry without creating a duplicate.
  LibraryEntry add({
    String? id,
    required String title,
    String artist = '',
    required SongSource source,
    double? durationSeconds,
    MusicalKey? key,
    int capo = 0,
    List<String> tags = const [],
    bool favourite = false,
    String notes = '',
    Song? song,
    AnalysisResult? analysis,
    String? audioSourcePath,
    bool keepAudio = true,
  }) {
    // a YouTube video is in the library once, downloaded or recorded with Listen
    if (source.kind == SourceKind.youtube || source.kind == SourceKind.capture) {
      final videoId =
          source.videoId ?? (source.url == null ? null : extractYouTubeVideoId(source.url!));
      if (videoId != null) {
        final existing = findByYouTubeId(videoId);
        if (existing != null) return existing;
      }
    }

    final entryId = id ?? generateId();
    _validateId(entryId);
    if (id != null &&
        FileSystemEntity.typeSync(entryDir(entryId), followLinks: false) !=
            FileSystemEntityType.notFound) {
      throw LibraryError('already_exists', 'Library entry "$entryId" already exists');
    }
    final dir = prepareEntryDir(entryId);

    String? audioFile;
    if (keepAudio && audioSourcePath != null && audioSourcePath.isNotEmpty) {
      final ext = p.extension(audioSourcePath).toLowerCase();
      if (!supportedAudioExtensions.contains(ext)) {
        throw LibraryError('unsupported_audio', 'Unsupported audio extension: $ext');
      }
      final bytes = readRegularBytes(audioSourcePath, maxBytes: _maxAudioCopyBytes, follow: true);
      if (bytes == null) {
        throw LibraryError('audio_unreadable', 'Could not read audio file: $audioSourcePath');
      }
      audioFile = 'audio$ext';
      atomicPrivateWriteBytes(p.join(dir, audioFile), bytes, privateFolder: true);
    }

    final normalizedTags = _normalizeTags(tags);
    final resolvedKey = key ?? song?.key ?? analysis?.key?.key;
    final resolvedCapo = capo != 0 ? capo : (song?.capo ?? 0);

    final entry = LibraryEntry(
      id: entryId,
      title: title.trim().isEmpty ? 'Untitled' : title.trim(),
      artist: artist.trim(),
      source: source,
      addedAt: _clock().toUtc(),
      durationSeconds: durationSeconds,
      key: resolvedKey,
      capo: resolvedCapo,
      tags: normalizedTags,
      favourite: favourite,
      notes: notes,
      audioFile: audioFile,
    );

    _writeEntry(entry);
    if (song != null) {
      atomicPrivateWrite(p.join(dir, 'song.cho'), ChordPro.write(song), privateFolder: true);
    }
    if (analysis != null) {
      atomicPrivateWrite(
        p.join(dir, 'analysis.json'),
        '${const JsonEncoder.withIndent('  ').convert(analysis.toJson())}\n',
        privateFolder: true,
      );
    }

    return entry;
  }

  /// Registers an audio file already written inside [entryDir] (e.g. `audio.m4a`
  /// saved by the engine's `load` command).
  LibraryEntry attachAudioFile(String id, String fileName, {double? durationSeconds}) {
    final entry = _require(id);
    if (fileName.contains('/') || fileName.contains('..') || !fileName.startsWith('audio.')) {
      throw LibraryError('invalid_audio', 'Invalid audio filename: $fileName');
    }
    final ext = p.extension(fileName).toLowerCase();
    if (!supportedAudioExtensions.contains(ext)) {
      throw LibraryError('unsupported_audio', 'Unsupported audio extension: $ext');
    }
    final full = p.join(entryDir(id), fileName);
    if (FileSystemEntity.typeSync(full, followLinks: false) != FileSystemEntityType.file) {
      throw LibraryError('audio_missing', 'Audio file missing: $fileName');
    }
    chmodPath(full, 0x180);
    final updated = entry.copyWith(
      audioFile: fileName,
      durationSeconds: durationSeconds ?? entry.durationSeconds,
    );
    _writeEntry(updated);
    return updated;
  }

  LibraryEntry rename(String id, {String? title, String? artist}) {
    final entry = _require(id);
    final nextTitle = title == null ? entry.title : title.trim();
    if (nextTitle.isEmpty) {
      throw LibraryError('invalid_title', 'Title cannot be empty');
    }
    final updated = entry.copyWith(
      title: nextTitle,
      artist: artist == null ? entry.artist : artist.trim(),
    );
    _writeEntry(updated);
    return updated;
  }

  LibraryEntry setNotes(String id, String notes) {
    final entry = _require(id);
    final updated = entry.copyWith(notes: notes);
    _writeEntry(updated);
    return updated;
  }

  LibraryEntry setTags(String id, List<String> tags) {
    final entry = _require(id);
    final updated = entry.copyWith(tags: _normalizeTags(tags));
    _writeEntry(updated);
    return updated;
  }

  LibraryEntry addTag(String id, String tag) {
    final entry = _require(id);
    return setTags(id, [...entry.tags, tag]);
  }

  LibraryEntry removeTag(String id, String tag) {
    final entry = _require(id);
    final drop = tag.trim().toLowerCase();
    return setTags(
      id,
      entry.tags.where((t) => t.toLowerCase() != drop).toList(),
    );
  }

  LibraryEntry setFavourite(String id, bool favourite) {
    final entry = _require(id);
    final updated = entry.copyWith(favourite: favourite);
    _writeEntry(updated);
    return updated;
  }

  LibraryEntry toggleFavourite(String id) {
    final entry = _require(id);
    return setFavourite(id, !entry.favourite);
  }

  LibraryEntry markPlayed(String id) {
    final entry = _require(id);
    final updated = entry.copyWith(lastPlayedAt: _clock().toUtc());
    _writeEntry(updated);
    return updated;
  }

  /// Reads the entry's saved ChordPro sheet (`song.cho`), or `null` if absent.
  Song? readSong(String id) {
    _require(id);
    final raw = readRegularNoFollow(p.join(entryDir(id), 'song.cho'), maxBytes: _maxMetaBytes);
    if (raw.isEmpty) return null;
    return ChordPro.parse(raw);
  }

  /// Writes [song] to `song.cho` atomically and syncs sounding key/capo in `entry.json`.
  ///
  /// When [song.key] is `null`, the entry's existing sounding key is preserved.
  void writeSong(String id, Song song) {
    final entry = _require(id);
    final dir = entryDir(id);
    atomicPrivateWrite(p.join(dir, 'song.cho'), ChordPro.write(song), privateFolder: true);
    final updated = entry.copyWith(
      key: song.key ?? entry.key,
      capo: song.capo,
    );
    _writeEntry(updated);
  }

  /// Reads the cached engine analysis (`analysis.json`), or `null`.
  AnalysisResult? readAnalysis(String id) {
    _require(id);
    final raw = readRegularNoFollow(
      p.join(entryDir(id), 'analysis.json'),
      maxBytes: _maxAnalysisBytes,
    );
    if (raw.isEmpty) return null;
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return null;
      return AnalysisResult.fromJson(Map<String, Object?>.from(data));
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    } on TypeError {
      return null;
    }
  }

  /// Atomically writes [analysis] to `analysis.json`.
  void writeAnalysis(String id, AnalysisResult analysis) {
    final entry = _require(id);
    final dir = entryDir(id);
    atomicPrivateWrite(
      p.join(dir, 'analysis.json'),
      '${const JsonEncoder.withIndent('  ').convert(analysis.toJson())}\n',
      privateFolder: true,
    );
    if (analysis.key != null && entry.key == null) {
      _writeEntry(entry.copyWith(key: analysis.key!.key));
    }
  }

  /// Reads `practice.json` (defaults to [PracticeState] if missing).
  PracticeState readPractice(String id) {
    _require(id);
    final raw = readRegularNoFollow(
      p.join(entryDir(id), 'practice.json'),
      maxBytes: _maxMetaBytes,
    );
    if (raw.isEmpty) return const PracticeState();
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return const PracticeState();
      return PracticeState.fromJson(Map<String, Object?>.from(data));
    } on FormatException {
      return const PracticeState();
    } on ArgumentError {
      return const PracticeState();
    } on TypeError {
      return const PracticeState();
    }
  }

  /// Atomically writes [state] to `practice.json`.
  void writePractice(String id, PracticeState state) {
    _require(id);
    final dir = entryDir(id);
    atomicPrivateWrite(
      p.join(dir, 'practice.json'),
      '${const JsonEncoder.withIndent('  ').convert(state.toJson())}\n',
      privateFolder: true,
    );
  }

  /// Full path to the entry's stored audio file, or `null` if none exists.
  String? audioFilePath(String id) {
    final entry = _require(id);
    final name = entry.audioFile;
    if (name == null || name.isEmpty || name.contains('/')) return null;
    final full = p.join(entryDir(id), name);
    if (FileSystemEntity.typeSync(full, followLinks: false) != FileSystemEntityType.file) {
      return null;
    }
    return full;
  }

  /// Removes the entry's audio file while keeping the chord sheet, analysis,
  /// metadata, and practice state ("remove audio, keep sheet").
  LibraryEntry removeAudio(String id) {
    final entry = _require(id);
    final audioPath = audioFilePath(id);
    if (audioPath != null) {
      try {
        File(audioPath).deleteSync();
      } on FileSystemException {
        // already gone
      }
    }
    final updated = entry.copyWith(clearAudioFile: true);
    _writeEntry(updated);
    return updated;
  }

  /// Re-analyses an entry using [engine] (local audio file or YouTube URL),
  /// saving the new `analysis.json` and optionally updating `song.cho`.
  Future<LibraryEntry> reanalyse(
    String id,
    EngineBackend engine, {
    bool updateSheet = true,
    int beatsPerBar = 4,
    int? maxSeconds,
    String? capture,
  }) async {
    final entry = _require(id);
    final dir = entryDir(id);
    final localAudio = audioFilePath(id);

    EngineLoadResult loaded;
    if (localAudio != null) {
      loaded = await engine.loadFile(localAudio, destDir: dir, maxSeconds: maxSeconds);
    } else if (entry.source.kind == SourceKind.youtube && entry.source.url != null) {
      loaded = await engine.loadUrl(entry.source.url!, destDir: dir, maxSeconds: maxSeconds);
    } else if (entry.source.kind == SourceKind.file &&
        entry.source.originalPath != null &&
        FileSystemEntity.typeSync(entry.source.originalPath!, followLinks: true) ==
            FileSystemEntityType.file) {
      loaded = await engine.loadFile(entry.source.originalPath!, destDir: dir, maxSeconds: maxSeconds);
    } else {
      throw LibraryError('no_audio', 'Entry "$id" has no audio source to analyse');
    }

    final analysis = await engine.analyse(capture: capture);
    writeAnalysis(id, analysis);

    var updated = _require(id).copyWith(
      durationSeconds: loaded.duration,
      key: analysis.key?.key ?? entry.key,
    );
    if (loaded.audioPath.isNotEmpty) {
      final canonicalDir = _canonicalPath(dir);
      final canonicalAudio = _canonicalPath(loaded.audioPath);
      if (p.isWithin(canonicalDir, canonicalAudio)) {
        chmodPath(canonicalAudio, 0x180);
        updated = updated.copyWith(audioFile: p.basename(canonicalAudio));
      }
    }
    _writeEntry(updated);

    if (updateSheet) {
      final generated = Simplifier.fromTimeline(
        analysis.chords,
        analysis.beats,
        downbeats: analysis.downbeats,
        beatsPerBar: beatsPerBar,
        title: updated.title,
        artist: updated.artist,
        key: updated.key,
        tempo: analysis.tempoBpm > 0 ? analysis.tempoBpm : null,
      );
      writeSong(id, generated);
      updated = _require(id);
    }

    return updated;
  }

  static String _canonicalPath(String path) {
    try {
      return File(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      try {
        final parent = Directory(p.dirname(path)).resolveSymbolicLinksSync();
        return p.join(parent, p.basename(path));
      } on FileSystemException {
        return p.canonicalize(path);
      }
    }
  }

  String _allocateUniqueTrashDir(String id) {
    for (var n = 2; n < 10000; n++) {
      final suffix = '_$n';
      final maxPrefix = 64 - suffix.length;
      final prefix = id.length > maxPrefix ? id.substring(0, maxPrefix) : id;
      final candidateId = '$prefix$suffix';
      final candidatePath = p.join(trashDir, candidateId);
      if (FileSystemEntity.typeSync(candidatePath, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return candidatePath;
      }
    }
    throw LibraryError('trash_collision', 'Could not allocate unique trash folder for "$id"');
  }

  /// Soft-deletes entry [id] by moving its folder to `.trash/<id>/` (supports [undoDelete]).
  ///
  /// If an older trashed copy with the same [id] already exists, the older copy
  /// is preserved under a unique name (`<id>_2`, `<id>_3`, ...) instead of being
  /// permanently deleted.
  void delete(String id) {
    _require(id);
    _ensureTrash();
    final src = entryDir(id);
    final dst = _trashEntryDir(id);
    if (FileSystemEntity.typeSync(dst, followLinks: false) != FileSystemEntityType.notFound) {
      final archived = _allocateUniqueTrashDir(id);
      Directory(dst).renameSync(archived);
    }
    Directory(src).renameSync(dst);
  }

  /// Restores a previously deleted entry from `.trash/<id>/`.
  LibraryEntry undoDelete(String id) {
    _validateId(id);
    final src = _trashEntryDir(id);
    if (FileSystemEntity.typeSync(src, followLinks: false) != FileSystemEntityType.directory) {
      throw LibraryError('not_in_trash', 'Entry "$id" is not in trash');
    }
    final dst = entryDir(id);
    if (FileSystemEntity.typeSync(dst, followLinks: false) != FileSystemEntityType.notFound) {
      throw LibraryError('already_exists', 'Entry "$id" already exists in library');
    }
    final trashed = _readEntryFromDir(src, folderId: id);
    if (trashed != null && (trashed.source.kind == SourceKind.youtube || trashed.source.kind == SourceKind.capture)) {
      final videoId =
          trashed.source.videoId ??
          (trashed.source.url == null ? null : extractYouTubeVideoId(trashed.source.url!));
      if (videoId != null && findByYouTubeId(videoId) != null) {
        throw LibraryError(
          'duplicate_youtube',
          'An active library entry for YouTube video "$videoId" already exists',
        );
      }
    }
    Directory(src).renameSync(dst);
    final restored = _require(id);
    // Ensure entry.json id matches folder id if restored from an archived trash slot.
    _writeEntry(restored);
    return restored;
  }

  /// Lists entries currently in the trash folder.
  List<LibraryEntry> listTrash() => _allEntries(trashDir);

  /// Permanently removes one entry from the trash folder.
  void purgeFromTrash(String id) {
    _validateId(id);
    final target = _trashEntryDir(id);
    if (FileSystemEntity.typeSync(target, followLinks: false) == FileSystemEntityType.directory) {
      Directory(target).deleteSync(recursive: true);
    }
  }

  /// Permanently removes all entries in the trash folder.
  void emptyTrash() {
    if (FileSystemEntity.typeSync(trashDir, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    for (final entity in Directory(trashDir).listSync(followLinks: false)) {
      entity.deleteSync(recursive: true);
    }
  }

  /// Exports [id] into [destDir]: writes `<safe-title>.cho` if a sheet exists,
  /// and copies the audio file ONLY when [includeAudio] is `true` and the entry's
  /// source is [SourceKind.file] (never re-exporting YouTube audio).
  ///
  /// Appends `-2`, `-3`, ... when the target filename already exists in [destDir].
  ExportResult exportEntry(String id, String destDir, {bool includeAudio = false}) {
    final entry = _require(id);
    Directory(destDir).createSync(recursive: true);
    final baseName = _safeFileStem(entry.title);

    final song = readSong(id);
    String? srcAudio;
    String? audioExt;
    if (includeAudio && entry.source.kind == SourceKind.file) {
      srcAudio = audioFilePath(id);
      if (srcAudio != null) {
        audioExt = p.extension(srcAudio);
      }
    }

    final stem = _uniqueExportStem(
      destDir,
      baseName,
      extensions: [
        if (song != null) '.cho',
        ?audioExt,
      ],
    );

    String? chordProPath;
    if (song != null) {
      chordProPath = p.join(destDir, '$stem.cho');
      atomicPrivateWrite(chordProPath, ChordPro.write(song));
    }

    String? exportedAudio;
    if (srcAudio != null && audioExt != null) {
      final bytes = readRegularBytes(srcAudio, maxBytes: _maxAudioCopyBytes, follow: false);
      if (bytes != null) {
        exportedAudio = p.join(destDir, '$stem$audioExt');
        atomicPrivateWriteBytes(exportedAudio, bytes);
      }
    }

    return ExportResult(chordProPath: chordProPath, audioPath: exportedAudio);
  }

  static String _uniqueExportStem(
    String destDir,
    String baseName, {
    required List<String> extensions,
  }) {
    bool clashes(String stem) {
      for (final ext in extensions) {
        final target = p.join(destDir, '$stem$ext');
        if (FileSystemEntity.typeSync(target, followLinks: false) !=
            FileSystemEntityType.notFound) {
          return true;
        }
      }
      return false;
    }

    if (!clashes(baseName)) return baseName;
    for (var n = 2; n < 10000; n++) {
      final candidate = '$baseName-$n';
      if (!clashes(candidate)) return candidate;
    }
    throw LibraryError('export_collision', 'Could not allocate unique export filename for "$baseName"');
  }

  /// Disk usage in bytes for a single entry [id] (regular files only, links not followed).
  int entrySizeBytes(String id) {
    _require(id);
    return _dirSizeBytes(entryDir(id));
  }

  /// Total disk usage in bytes across all active library entries (excludes trash by default).
  int totalSizeBytes({bool includeTrash = false}) {
    var total = 0;
    for (final e in _allEntries(rootDir)) {
      total += _dirSizeBytes(entryDir(e.id));
    }
    if (includeTrash) {
      for (final e in _allEntries(trashDir)) {
        total += _dirSizeBytes(_trashEntryDir(e.id));
      }
    }
    return total;
  }

  static int _dirSizeBytes(String dir) {
    if (FileSystemEntity.typeSync(dir, followLinks: false) != FileSystemEntityType.directory) {
      return 0;
    }
    var total = 0;
    for (final entity in Directory(dir).listSync(followLinks: false)) {
      if (entity is File) {
        try {
          total += entity.lengthSync();
        } on FileSystemException {
          // ignore
        }
      } else if (entity is Directory) {
        total += _dirSizeBytes(entity.path);
      }
    }
    return total;
  }

  static List<String> _normalizeTags(List<String> tags) {
    final seen = <String>{};
    final out = <String>[];
    for (final raw in tags) {
      final t = raw.trim();
      if (t.isEmpty) continue;
      if (seen.add(t.toLowerCase())) out.add(t);
    }
    return out;
  }

  static String _safeFileStem(String title) {
    var cleaned = title
        .trim()
        .replaceAll(RegExp(r'[/\\\x00-\x1f\x7f\u0080-\u009f]+'), '')
        .replaceAll(RegExp(r'\s+'), '_')
        .replaceAll(RegExp(r'^[_.\s]+|[_.\s]+$'), '');
    if (cleaned.isEmpty) return 'song';
    final runes = cleaned.runes.toList();
    if (runes.length > 64) {
      cleaned = String.fromCharCodes(runes.sublist(0, 64));
    }
    return cleaned;
  }
}
