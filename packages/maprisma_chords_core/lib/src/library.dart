/// Persistent song library stored under `~/.local/share/maprisma-chords/library/<id>/`.
///
/// Every write uses private atomic primitives (`0700`/`0600`, `O_NOFOLLOW`,
/// `O_EXCL` + `fsync` + atomic rename) from `maprisma_core_kit/files.dart`.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:maprisma_core_kit/files.dart'
    show
        StagingFile,
        chmodPath,
        fileIdentity,
        makePrivateFolder,
        readRegularNoFollow,
        requirePrivateFolder,
        withFileLock;
import 'package:path/path.dart' as p;

import 'engine.dart';
import 'formats.dart';
import 'simplifier.dart';
import 'song.dart';
import 'styles.dart';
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

/// The audio copy into a song folder is capped by the import length (Settings › Maximum import
/// length, 1…120 min): 1 MB per second covers stereo PCM up to 32-bit/96 kHz (and 5.1 at
/// 24-bit/48 kHz), never below the earlier fixed 350 MiB. The engine refuses longer tracks anyway.
const audioCopyBytesPerSecond = 1000000;
const minAudioCopyBytes = 350 * 1024 * 1024;
const _defaultImportMinutes = 30;
const _maxImportMinutes = 120;

/// Largest audio file [SongLibrary.add] copies for the maximum import length [maxImportMinutes]
/// (minutes, clamped to 1…120; `null` = the default 30).
int audioCopyLimitBytes([int? maxImportMinutes]) {
  final minutes = (maxImportMinutes ?? _defaultImportMinutes).clamp(1, _maxImportMinutes);
  return max(minAudioCopyBytes, minutes * 60 * audioCopyBytesPerSecond);
}

/// The `max_seconds` to load a song that is already in the library with (Practice, melody/band
/// backfill, Find the chords again): the import limit, or the song's own length when it is longer,
/// at most 2 hours. A song that was imported once is never refused for its length.
int engineMaxSeconds(LibraryEntry entry, int maxImportMinutes) {
  final limit = maxImportMinutes.clamp(1, _maxImportMinutes) * 60;
  final d = entry.durationSeconds;
  final own = d != null && d.isFinite && d > 0 ? d.ceil() : 0;
  return min(max(limit, own), _maxImportMinutes * 60);
}

/// An entry's own audio file: `audio.<supported ext>` with no path parts, at most 64 characters
/// (so a shared or edited `entry.json` can never make remove/export touch `song.cho`, `entry.json` …).
bool validAudioFileName(Object? name) {
  if (name is! String || !name.startsWith('audio.') || name.length > 64) return false;
  if (name.contains('/') || name.contains('\\') || name.contains('\x00') || name.contains('..')) return false;
  return supportedAudioExtensions.contains(p.extension(name).toLowerCase());
}

/// `path` without trailing slashes (`/` stays `/`): `lstat("link/")` follows the link, so every
/// "is it a symlink" check needs the bare name.
String _bare(String path) {
  var end = path.length;
  while (end > 1 && path.codeUnitAt(end - 1) == 0x2f) {
    end--;
  }
  return path.substring(0, end);
}

final _tempRandom = Random.secure();

/// A new exclusive (`O_EXCL|O_NOFOLLOW`, 0600) staging file next to `dir/name`. The name carries
/// 64 random bits besides the pid, so two isolates of one process never pick the same one
/// (`pid` + microseconds did collide); a taken name is retried a few times.
StagingFile _stagingFor(String dir, String name) {
  for (var attempt = 0;; attempt++) {
    final suffix = List.generate(16, (_) => _tempRandom.nextInt(16).toRadixString(16)).join();
    try {
      return StagingFile(p.join(dir, '.$name.$pid.$suffix.tmp'), exclusive: true);
    } on FileSystemException catch (e) {
      if (e.osError?.errorCode != 17 || attempt >= 7) rethrow;
    }
  }
}

/// Atomic private write (temp file, fsync, rename) of [bytes] to [path]; with [privateFolder] the
/// folder must be this account's own 0700 folder.
void _atomicWrite(String path, List<int> bytes, {bool privateFolder = true}) {
  final dir = p.dirname(path);
  if (FileSystemEntity.typeSync(dir, followLinks: false) == FileSystemEntityType.notFound) {
    makePrivateFolder(dir);
  }
  if (privateFolder) requirePrivateFolder(dir);
  final out = _stagingFor(dir, p.basename(path));
  try {
    out.add(bytes);
    out.publish(path);
  } finally {
    out.close();
  }
}

void _atomicWriteText(String path, String text, {bool privateFolder = true}) =>
    _atomicWrite(path, utf8.encode(text), privateFolder: privateFolder);

const _copyChunk = 1024 * 1024;

LibraryError _tooLarge(String path, int limit) =>
    LibraryError('audio_too_large', 'Audio file is larger than ${limit ~/ 1000000} MB: $path');

// open(2) / close(2) for the copy source: the checks run on the opened descriptor, so the file
// cannot be swapped (FIFO, symlink) between the check and the read.
final _libc = DynamicLibrary.open('libc.so.6');
final _open = _libc.lookupFunction<
  Int32 Function(Pointer<Utf8>, Int32, VarArgs<(Uint32,)>),
  int Function(Pointer<Utf8>, int, int)
>('open');
final _close = _libc.lookupFunction<Int32 Function(Int32), int Function(int)>('close');
const _oRdonly = 0, _oNoctty = 0x100, _oNonblock = 0x800, _oNofollow = 0x20000, _oCloexec = 0x80000;

LibraryError _unreadable(String src) => LibraryError('audio_unreadable', 'Could not read audio file: $src');

/// Opens the copy source without blocking (`O_NONBLOCK`, so a FIFO cannot hang the call) and,
/// unless [follow], without following a final symlink (`O_NOFOLLOW`), then checks the opened
/// file: a regular file (no FIFO, device or folder) of at most [limit] bytes. Returns the
/// descriptor (close it with [_closeSource]).
int _openSource(String src, int limit, {required bool follow}) {
  if (src.isEmpty || src.contains('\x00')) throw _unreadable(src);
  final name = src.toNativeUtf8();
  int fd;
  try {
    fd = _open(name, _oRdonly | _oNonblock | _oNoctty | _oCloexec | (follow ? 0 : _oNofollow), 0);
  } finally {
    malloc.free(name);
  }
  if (fd < 0) throw _unreadable(src);
  final id = fileIdentity('', fd: fd);
  if (id == null || id.mode & 0xf000 != 0x8000) {
    _close(fd);
    throw _unreadable(src);
  }
  if (id.size > limit) {
    _close(fd);
    throw _tooLarge(src, limit);
  }
  return fd;
}

void _closeSource(int fd) => _close(fd);

/// The checked source descriptor as a [File]: `/proc/self/fd/<fd>` opens that very file (the
/// inode, not the path again), so a file swapped in after [_openSource] is never read.
File _sourceFile(int fd) => File('/proc/self/fd/$fd');

/// Runs a write to the copy's destination: its errors (disk full, I/O, a folder in the way)
/// are `audio_write_failed`, not the source's `audio_unreadable`.
T _toDest<T>(String dest, T Function() write) {
  try {
    return write();
  } on FileSystemException catch (e) {
    final why = e.osError?.message ?? e.message;
    throw LibraryError('audio_write_failed', 'Could not save the audio file ($why): $dest');
  }
}

/// Streams [src] into a new private file [dest] (1 MiB chunks, bounded memory, atomic): at most
/// [limit] bytes; [isCancelled] stops it with `LibraryError('cancelled')`. Nothing is left on failure.
void _copyFileSync(String src, String dest, int limit,
    {required bool follow, bool privateFolder = true, bool Function()? isCancelled}) {
  final fd = _openSource(src, limit, follow: follow);
  try {
    final dir = p.dirname(dest);
    if (privateFolder) requirePrivateFolder(dir);
    final out = _toDest(dest, () => _stagingFor(dir, p.basename(dest)));
    RandomAccessFile? input;
    try {
      try {
        input = _sourceFile(fd).openSync();
      } on FileSystemException {
        throw _unreadable(src);
      }
      var total = 0;
      while (true) {
        if (isCancelled?.call() == true) throw LibraryError('cancelled', 'Import cancelled');
        List<int> chunk;
        try {
          chunk = input.readSync(_copyChunk);
        } on FileSystemException {
          throw _unreadable(src);
        }
        if (chunk.isEmpty) break;
        total += chunk.length;
        if (total > limit) throw _tooLarge(src, limit);
        _toDest(dest, () => out.add(chunk));
      }
      _toDest(dest, () => out.publish(dest));
    } finally {
      try {
        input?.closeSync();
      } on FileSystemException {
        // read-only: nothing to lose
      }
      out.close();
    }
  } finally {
    _closeSource(fd);
  }
}

/// [_copyFileSync] with asynchronous reads (the event loop keeps running while a big file copies).
Future<void> _copyFileAsync(String src, String dest, int limit,
    {required bool follow, bool privateFolder = true, bool Function()? isCancelled}) async {
  final fd = _openSource(src, limit, follow: follow);
  try {
    final dir = p.dirname(dest);
    if (privateFolder) requirePrivateFolder(dir);
    final out = _toDest(dest, () => _stagingFor(dir, p.basename(dest)));
    try {
      var total = 0;
      try {
        await for (final chunk in _sourceFile(fd).openRead()) {
          if (isCancelled?.call() == true) throw LibraryError('cancelled', 'Import cancelled');
          total += chunk.length;
          if (total > limit) throw _tooLarge(src, limit);
          _toDest(dest, () => out.add(chunk));
        }
      } on FileSystemException {
        // only the source's reads get here: destination errors are LibraryErrors already
        throw _unreadable(src);
      }
      if (isCancelled?.call() == true) throw LibraryError('cancelled', 'Import cancelled');
      _toDest(dest, () => out.publish(dest));
    } finally {
      out.close();
    }
  } finally {
    _closeSource(fd);
  }
}

void _removeTree(String dir) {
  try {
    if (FileSystemEntity.typeSync(dir, followLinks: false) == FileSystemEntityType.directory) {
      Directory(dir).deleteSync(recursive: true);
    }
  } on FileSystemException {
    // best effort
  }
}

/// What [SongLibrary.add] stores (gathered before the folder exists).
typedef _NewSong = ({
  String? id,
  String title,
  String artist,
  SongSource source,
  double? durationSeconds,
  MusicalKey? key,
  int capo,
  List<String> tags,
  bool favourite,
  String notes,
  Song? song,
  AnalysisResult? analysis,
  String? audioExt,
  String? audioSourcePath,
  int limit,
  String? style,
});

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
  // Scan whitespace/newline-separated tokens (strip surrounding punctuation/brackets; by hand:
  // the regex `[>)…]+$` was quadratic on a long run of brackets).
  for (final token in trimmed.split(RegExp(r'\s+'))) {
    final cleaned = _stripEnds(token);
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

const _leadPunctuation = '<("\'[{';
const _trailPunctuation = '>)"\']},;';

String _stripEnds(String token) {
  var start = 0, end = token.length;
  while (start < end && _leadPunctuation.contains(token[start])) {
    start++;
  }
  while (end > start && _trailPunctuation.contains(token[end - 1])) {
    end--;
  }
  return token.substring(start, end);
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

/// The practice speeds a song may keep (40–120 %, the engine's range; Settings › Practice speed
/// range decides which part of it Practice offers).
const practiceSpeedMin = 0.4, practiceSpeedMax = 1.2;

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
    this.timeSignature,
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

  /// Optional user override for the song's time signature (null = use detected/song meter).
  final TimeSignature? timeSignature;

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
    TimeSignature? timeSignature,
    bool clearTimeSignature = false,
    bool? mainChords,
    PracticeView? view,
  }) => PracticeState(
    speed: (speed ?? this.speed).clamp(practiceSpeedMin, practiceSpeedMax),
    loopStart: clearLoop ? null : (loopStart ?? this.loopStart),
    loopEnd: clearLoop ? null : (loopEnd ?? this.loopEnd),
    progress: (progress ?? this.progress).clamp(0.0, 1.0),
    transpose: (transpose ?? this.transpose).clamp(-11, 11),
    capo: clearCapo ? null : (capo ?? this.capo)?.clamp(0, 12),
    easy: easy ?? this.easy,
    reduce: reduce ?? this.reduce,
    strum: clearStrum ? null : (validStrum(strum) ? strum!.toUpperCase() : this.strum),
    tempoFactor: validTempoFactor(tempoFactor) ? tempoFactor! : this.tempoFactor,
    timeSignature: clearTimeSignature ? null : (timeSignature ?? this.timeSignature),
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
    if (timeSignature != null) 'time_signature': timeSignature!.label,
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
    final speed = speedVal.clamp(practiceSpeedMin, practiceSpeedMax);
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
      timeSignature: TimeSignature.tryParse(json['time_signature']),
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
      timeSignature == other.timeSignature &&
      mainChords == other.mainChords &&
      view == other.view;

  @override
  int get hashCode => Object.hash(speed, loopStart, loopEnd, progress, transpose, capo, easy, reduce, strum, tempoFactor, timeSignature, mainChords, view);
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
    this.style,
    List<String> categories = const [],
  }) : tags = List<String>.unmodifiable(tags),
       categories = List<String>.unmodifiable(categories);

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

  /// The song's style: a built-in key ([builtInStyles]) or the user's own text (1–40
  /// characters), `null` when none is set.
  final String? style;

  /// Ids of the library's categories (`categories.json`) this song is in, at most
  /// [maxSongCategories]. Ids no category has (any more) are ignored when shown and dropped on
  /// the entry's next write.
  final List<String> categories;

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
    style: style,
    categories: categories,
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
    String? style,
    bool clearStyle = false,
    List<String>? categories,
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
    style: clearStyle ? null : (style ?? this.style),
    categories: categories ?? this.categories,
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
    if (style != null) 'style': style,
    if (categories.isNotEmpty) 'categories': categories,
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
      // both optional and written by two apps: a broken value reads as none, never as a broken entry
      style: normalizeStyle(json['style']),
      categories: _categoryIdsOf(json['categories']),
    );
  }

  static List<String> _categoryIdsOf(Object? raw) {
    if (raw is! List) return const [];
    final out = <String>[];
    for (final v in raw) {
      if (out.length >= maxSongCategories) break;
      if (v is String && validCategoryId(v) && !out.contains(v)) out.add(v);
    }
    return out;
  }
}

// --- categories (`<library>/categories.json`) ------------------------------------------------------

/// At most this many categories per library.
const maxCategories = 200;

/// At most this many categories per song.
const maxSongCategories = 20;

/// The longest category name.
const maxCategoryNameChars = 40;

final _categoryIdPattern = RegExp(r'^c-[0-9a-f]{12}$');
final _colorPattern = RegExp(r'^#[0-9a-fA-F]{6}$');
final _controlChars = RegExp(r'[\x00-\x1f\x7f-\x9f\u2028\u2029]');
const _maxCategoriesBytes = 256 * 1024;

/// Whether [id] is a category id: `c-` and 12 lower-case hex digits.
bool validCategoryId(String id) => _categoryIdPattern.hasMatch(id);

/// [raw] trimmed when it is a valid category name (1–40 characters, no control characters),
/// else `null`.
String? normalizeCategoryName(Object? raw) {
  if (raw is! String) return null;
  final t = raw.trim();
  if (t.isEmpty || t.runes.length > maxCategoryNameChars || _controlChars.hasMatch(t)) return null;
  return t;
}

/// [raw] as a stored colour: `#rrggbb` in lower case, or `null` (the theme's accent) for `null`.
/// Throws [LibraryError] `invalid_color` for anything else.
String? normalizeCategoryColor(Object? raw) {
  if (raw == null) return null;
  if (raw is! String || !_colorPattern.hasMatch(raw.trim())) {
    throw LibraryError('invalid_color', 'A category colour is #rrggbb or none');
  }
  return raw.trim().toLowerCase();
}

/// One user-defined category of the library.
final class LibraryCategory {
  const LibraryCategory({required this.id, required this.name, this.color});

  final String id;
  final String name;

  /// `#rrggbb`, or `null` for the theme's accent colour.
  final String? color;

  LibraryCategory copyWith({String? name, String? color, bool clearColor = false}) =>
      LibraryCategory(id: id, name: name ?? this.name, color: clearColor ? null : (color ?? this.color));

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'color': color};

  @override
  bool operator ==(Object other) =>
      other is LibraryCategory && other.id == id && other.name == name && other.color == color;

  @override
  int get hashCode => Object.hash(id, name, color);

  @override
  String toString() => 'LibraryCategory($id, $name, $color)';
}

/// The categories of a library as read: [ok] is false when `categories.json` exists but is broken
/// (not JSON, wrong shape, a symlink, too big): it then reads as no categories, and nothing
/// prunes songs' ids or overwrites the file until the user changes the categories.
typedef CategoriesRead = ({List<LibraryCategory> categories, bool ok});

/// Parses a `categories.json` text. Invalid items (bad id, name or colour, a repeated id or
/// name) are skipped; more than [maxCategories] are cut. Throws [FormatException] for a file that
/// is not `{"version": 1, "categories": [...]}`.
List<LibraryCategory> parseCategoriesJson(String text) {
  final data = jsonDecode(text);
  if (data is! Map) throw const FormatException('categories.json is not an object');
  final version = data['version'];
  if (version != null && version != 1) throw FormatException('Unknown categories.json version $version');
  final raw = data['categories'];
  if (raw is! List) throw const FormatException('categories.json has no category list');
  final out = <LibraryCategory>[];
  final ids = <String>{}, names = <String>{};
  for (final item in raw) {
    if (out.length >= maxCategories) break;
    if (item is! Map) continue;
    final id = item['id'], name = normalizeCategoryName(item['name']), color = item['color'];
    if (id is! String || !validCategoryId(id) || name == null) continue;
    if (color != null && (color is! String || !_colorPattern.hasMatch(color))) continue;
    // a repeated id or name skips the item without taking its id or name from a later one
    final low = name.toLowerCase();
    if (ids.contains(id) || names.contains(low)) continue;
    ids.add(id);
    names.add(low);
    out.add(LibraryCategory(id: id, name: name, color: (color as String?)?.toLowerCase()));
  }
  return out;
}

/// The `categories.json` text for [categories] (the file's order is the display order).
String categoriesJsonText(List<LibraryCategory> categories) =>
    '${const JsonEncoder.withIndent('  ').convert({'version': 1, 'categories': [for (final c in categories) c.toJson()]})}\n';

// --- filters and groups ----------------------------------------------------------------------------

/// What the Library groups its songs by.
enum LibraryGroupBy {
  none,
  artist,
  style,
  category;

  /// The setting / CLI value (`none|artist|style|category`); anything else is [none].
  static LibraryGroupBy parse(Object? value) {
    for (final g in values) {
      if (g.name == value) return g;
    }
    return none;
  }
}

/// The artist's grouping key: trimmed, lower case (`''` = no artist).
String artistKey(String artist) => artist.trim().toLowerCase();

/// One group of songs: [key] is the comparison key (artist and style in lower case, a category's
/// id; `''` for the "No artist / style / category" group), [name] what the group shows (the
/// artist and style as most of its songs write them, the category's name; `''` for "No …").
final class LibraryGroup {
  LibraryGroup({required this.by, required this.key, required this.name, this.category, required this.entries});

  final LibraryGroupBy by;
  final String key;
  final String name;

  /// The category of a category group.
  final LibraryCategory? category;
  final List<LibraryEntry> entries;

  /// The "No artist / No style / No category" group.
  bool get isNone => key.isEmpty;

  /// The key under which a collapsed group is remembered (`library_collapsed_groups`):
  /// `<kind>:<key>`, e.g. `artist:the beatles`, `style:rock`, `category:c-1a2b3c4d5e6f`, `style:`.
  String get collapseKey => '${by.name}:$key';

  Map<String, Object?> toJson() => {
    'key': key,
    'name': name,
    'count': entries.length,
    'ids': [for (final e in entries) e.id],
  };
}

/// [entries] in groups (the entries keep their order inside each group). Artist and style groups
/// are sorted by name A–Z ([sortName] turns a style group's name into the shown, translated
/// one), category groups follow the categories' order; the "No …" group is last, empty groups
/// are left out. A song in several categories is in each of its category groups; ids of unknown
/// categories are ignored.
List<LibraryGroup> groupEntries(
  List<LibraryEntry> entries,
  LibraryGroupBy by, {
  List<LibraryCategory> categories = const [],
  String Function(LibraryGroup group)? sortName,
}) {
  if (by == LibraryGroupBy.none) {
    return [LibraryGroup(by: by, key: '', name: '', entries: entries)];
  }
  final buckets = <String, List<LibraryEntry>>{};
  final spellings = <String, Map<String, int>>{};
  final none = <LibraryEntry>[];
  final known = {for (final c in categories) c.id: c};
  for (final e in entries) {
    switch (by) {
      case LibraryGroupBy.artist:
        final k = artistKey(e.artist);
        if (k.isEmpty) {
          none.add(e);
        } else {
          _count(spellings, k, e.artist.trim());
          (buckets[k] ??= []).add(e);
        }
      case LibraryGroupBy.style:
        final st = e.style;
        if (st == null) {
          none.add(e);
        } else {
          final k = styleKey(st);
          _count(spellings, k, st);
          (buckets[k] ??= []).add(e);
        }
      case LibraryGroupBy.category:
        final ids = e.categories.where(known.containsKey).toSet();
        if (ids.isEmpty) none.add(e);
        for (final id in ids) {
          (buckets[id] ??= []).add(e);
        }
      case LibraryGroupBy.none:
        break;
    }
  }
  final groups = <LibraryGroup>[];
  if (by == LibraryGroupBy.category) {
    for (final c in categories) {
      final list = buckets[c.id];
      if (list != null) groups.add(LibraryGroup(by: by, key: c.id, name: c.name, category: c, entries: list));
    }
  } else {
    for (final k in buckets.keys) {
      groups.add(LibraryGroup(by: by, key: k, name: _bestSpelling(spellings[k]!), entries: buckets[k]!));
    }
    String shown(LibraryGroup g) => (sortName?.call(g) ?? g.name).toLowerCase();
    groups.sort((a, b) {
      final c = shown(a).compareTo(shown(b));
      return c != 0 ? c : a.key.compareTo(b.key);
    });
  }
  if (none.isNotEmpty) groups.add(LibraryGroup(by: by, key: '', name: '', entries: none));
  return groups;
}

void _count(Map<String, Map<String, int>> spellings, String key, String spelling) {
  final m = spellings[key] ??= {};
  m[spelling] = (m[spelling] ?? 0) + 1;
}

/// The spelling most songs use (a tie: the one sorting first, so "Oasis" before "oasis"), the
/// same whatever order the songs come in.
String _bestSpelling(Map<String, int> counts) {
  String? best;
  for (final e in counts.entries) {
    final b = best;
    if (b == null || e.value > counts[b]! || (e.value == counts[b]! && e.key.compareTo(b) < 0)) best = e.key;
  }
  return best!;
}

/// One value of a Library drop-down: [key] as in [LibraryGroup.key], [name] as first written,
/// [count] songs with it.
typedef FacetValue = ({String key, String name, int count});

/// The artists, styles and categories present in [entries], with their song counts (artists
/// and styles in the spelling most of their songs use, sorted by key; categories in their order,
/// only those with songs).
({List<FacetValue> artists, List<FacetValue> styles, List<FacetValue> categories}) libraryFacets(
  List<LibraryEntry> entries,
  List<LibraryCategory> categories,
) {
  final artists = <String, Map<String, int>>{}, styles = <String, Map<String, int>>{}, cats = <String, int>{};
  final known = {for (final c in categories) c.id};
  for (final e in entries) {
    final a = artistKey(e.artist);
    if (a.isNotEmpty) _count(artists, a, e.artist.trim());
    final st = e.style;
    if (st != null) _count(styles, styleKey(st), st);
    for (final id in e.categories.toSet()) {
      if (known.contains(id)) cats[id] = (cats[id] ?? 0) + 1;
    }
  }
  List<FacetValue> values(Map<String, Map<String, int>> m) => [
    for (final k in m.keys.toList()..sort())
      (key: k, name: _bestSpelling(m[k]!), count: m[k]!.values.fold(0, (a, b) => a + b)),
  ];
  return (
    artists: values(artists),
    styles: values(styles),
    categories: [
      for (final c in categories)
        if (cats[c.id] case final n?) (key: c.id, name: c.name, count: n),
    ],
  );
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
///
/// Every read-modify-write holds the library's lock ([lock]), so the window and the
/// `maprisma-chords-core` CLI (or two isolates) never lose each other's changes.
final class SongLibrary {
  /// [rootDir] is used without trailing slashes (`"link/"` would make the symlink checks follow
  /// the link). A NUL in it is refused: `dart:io` cuts a path at the NUL and would use another
  /// folder.
  SongLibrary(String rootDir, {DateTime Function()? clock})
    : rootDir = _bare(_noNul(rootDir)),
      _clock = clock ?? DateTime.now;

  static String _noNul(String path) {
    if (path.isEmpty || path.contains('\x00')) throw ArgumentError.value(path, 'rootDir', 'invalid folder');
    return path;
  }

  final String rootDir;
  final DateTime Function() _clock;
  static final _random = Random.secure();

  /// Tests only: caps the audio copy of [add] / [addAsync] instead of [audioCopyLimitBytes].
  static int? debugAudioCopyLimitBytes;

  /// Tests only: called before `entry.json` is written (throw to simulate a failing disk).
  static void Function(String id)? debugBeforeEntryWrite;

  /// Lock depth per library folder in this isolate (the file lock is taken once, by the outermost
  /// [lock]; a second `flock` on another descriptor would wait for ourselves).
  static final _lockDepth = <String, int>{};

  String get trashDir => p.join(rootDir, '.trash');

  /// Runs [body] (synchronous) holding the library's exclusive lock: `flock` on `<root>/.lock`
  /// (an empty 0600 file; dot names are no entries), re-entrant within this isolate. Other
  /// processes and isolates wait. Maprisma Chords and Chords (the Python port) use the same file.
  T lock<T>(T Function() body) {
    _ensureRoot();
    String key;
    try {
      key = Directory(rootDir).resolveSymbolicLinksSync();
    } on FileSystemException {
      key = p.canonicalize(rootDir);
    }
    final depth = _lockDepth[key] ?? 0;
    if (depth > 0) {
      _lockDepth[key] = depth + 1;
      try {
        return body();
      } finally {
        _lockDepth[key] = depth;
      }
    }
    return withFileLock(p.join(rootDir, '.lock'), () {
      _lockDepth[key] = 1;
      try {
        return body();
      } finally {
        _lockDepth.remove(key);
      }
    });
  }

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
    debugOnDiskRead?.call(p.join(dir, 'entry.json'));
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

  /// Writes `entry.json` and returns the entry as written. [knownCategories] are the category
  /// ids that exist (read from `categories.json` when not given).
  LibraryEntry _writeEntry(LibraryEntry entry, {Set<String>? knownCategories}) {
    final dir = prepareEntryDir(entry.id);
    debugBeforeEntryWrite?.call(entry.id);
    // ids of categories that are gone are dropped here (not while a broken categories.json
    // reads as none: the songs keep them until the file is fixed or the user changes categories)
    if (entry.categories.isNotEmpty) {
      Set<String>? known = knownCategories;
      if (known == null) {
        final read = readCategories();
        if (read.ok) known = {for (final c in read.categories) c.id};
      }
      if (known != null) {
        final kept = [for (final id in entry.categories) if (known.contains(id)) id];
        if (kept.length != entry.categories.length) entry = entry.copyWith(categories: kept);
      }
    }
    final jsonText = '${const JsonEncoder.withIndent('  ').convert(entry.toJson())}\n';
    _atomicWriteText(p.join(dir, 'entry.json'), jsonText);
    return entry;
  }

  // --- categories --------------------------------------------------------------------------------

  /// `<library>/categories.json`.
  String get categoriesFile => p.join(rootDir, 'categories.json');

  /// The library's categories in their order, with whether the file could be read (a missing
  /// file is fine: no categories). Bounded, never through a symlink.
  CategoriesRead readCategories() {
    final path = categoriesFile;
    debugOnDiskRead?.call(path);
    if (FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.notFound) {
      return (categories: const <LibraryCategory>[], ok: true);
    }
    final raw = readRegularNoFollow(path, maxBytes: _maxCategoriesBytes);
    if (raw.isEmpty) return (categories: const <LibraryCategory>[], ok: false);
    try {
      return (categories: List<LibraryCategory>.unmodifiable(parseCategoriesJson(raw)), ok: true);
    } on FormatException {
      return (categories: const <LibraryCategory>[], ok: false);
    } on TypeError {
      return (categories: const <LibraryCategory>[], ok: false);
    }
  }

  /// The library's categories in their order (none when `categories.json` is broken).
  List<LibraryCategory> categories() => readCategories().categories;

  void _writeCategories(List<LibraryCategory> categories) {
    _ensureRoot();
    _atomicWriteText(categoriesFile, categoriesJsonText(categories));
  }

  /// The category with id [idOrName], else the one named [idOrName] (any case).
  LibraryCategory? findCategory(String idOrName) {
    final all = categories();
    for (final c in all) {
      if (c.id == idOrName) return c;
    }
    final low = idOrName.trim().toLowerCase();
    for (final c in all) {
      if (c.name.toLowerCase() == low) return c;
    }
    return null;
  }

  LibraryCategory _requireCategory(List<LibraryCategory> all, String idOrName) {
    for (final c in all) {
      if (c.id == idOrName) return c;
    }
    final low = idOrName.trim().toLowerCase();
    for (final c in all) {
      if (c.name.toLowerCase() == low) return c;
    }
    throw LibraryError('category_not_found', 'No such category: $idOrName');
  }

  String _checkedName(List<LibraryCategory> all, String name, {String? exceptId}) {
    final clean = normalizeCategoryName(name);
    if (clean == null) {
      throw LibraryError('invalid_category_name', 'A category name has 1 to $maxCategoryNameChars characters');
    }
    final low = clean.toLowerCase();
    if (all.any((c) => c.id != exceptId && c.name.toLowerCase() == low)) {
      throw LibraryError('category_exists', 'There is a category "$clean" already');
    }
    return clean;
  }

  String _newCategoryId(List<LibraryCategory> all) {
    while (true) {
      final id = 'c-${List.generate(12, (_) => _random.nextInt(16).toRadixString(16)).join()}';
      if (!all.any((c) => c.id == id)) return id;
    }
  }

  /// Adds a category named [name] (1–40 characters, unique in any case) with [color]
  /// (`#rrggbb`, `null` = the theme's accent) at the end.
  LibraryCategory addCategory(String name, {String? color}) => lock(() {
    final all = categories();
    if (all.length >= maxCategories) {
      throw LibraryError('too_many_categories', 'A library has at most $maxCategories categories');
    }
    final category = LibraryCategory(id: _newCategoryId(all), name: _checkedName(all, name), color: normalizeCategoryColor(color));
    _writeCategories([...all, category]);
    return category;
  });

  LibraryCategory renameCategory(String idOrName, String name) => lock(() {
    final all = categories();
    final old = _requireCategory(all, idOrName);
    final renamed = old.copyWith(name: _checkedName(all, name, exceptId: old.id));
    _writeCategories([for (final c in all) c.id == old.id ? renamed : c]);
    return renamed;
  });

  /// Sets the colour of a category: `#rrggbb`, or `null` for the theme's accent.
  LibraryCategory setCategoryColor(String idOrName, String? color) => lock(() {
    final all = categories();
    final old = _requireCategory(all, idOrName);
    final clean = normalizeCategoryColor(color);
    final next = clean == null ? old.copyWith(clearColor: true) : old.copyWith(color: clean);
    _writeCategories([for (final c in all) c.id == old.id ? next : c]);
    return next;
  });

  /// Moves a category [delta] places (−1 up, +1 down), clamped to the list.
  List<LibraryCategory> moveCategory(String idOrName, int delta) => lock(() {
    final all = [...categories()];
    final c = _requireCategory(all, idOrName);
    final from = all.indexWhere((x) => x.id == c.id);
    final to = (from + delta).clamp(0, all.length - 1);
    if (to != from) {
      all.insert(to, all.removeAt(from));
      _writeCategories(all);
    }
    return List.unmodifiable(all);
  });

  /// How many songs are in the category [id].
  int categorySongCount(String id) => _allEntries(rootDir).where((e) => e.categories.contains(id)).length;

  /// How many songs each category id has, from one pass over the library (ids no song has are
  /// missing).
  Map<String, int> categorySongCounts() {
    final counts = <String, int>{};
    for (final e in _allEntries(rootDir)) {
      for (final id in e.categories.toSet()) {
        counts[id] = (counts[id] ?? 0) + 1;
      }
    }
    return counts;
  }

  /// Deletes a category and takes its id off every song, in one locked pass. Returns how many
  /// songs lost it.
  int deleteCategory(String idOrName) => removeCategory(idOrName).songs;

  /// [deleteCategory] that also tells which category went: [idOrName] is resolved under the
  /// same lock that deletes it.
  ({LibraryCategory category, int songs}) removeCategory(String idOrName) => lock(() {
    final all = categories();
    final gone = _requireCategory(all, idOrName);
    final rest = [for (final c in all) if (c.id != gone.id) c];
    _writeCategories(rest);
    final known = {for (final c in rest) c.id};
    var count = 0;
    for (final e in _allEntries(rootDir)) {
      if (!e.categories.contains(gone.id)) continue;
      _writeEntry(e.copyWith(categories: [for (final id in e.categories) if (id != gone.id) id]), knownCategories: known);
      count++;
    }
    return (category: gone, songs: count);
  });

  /// Sets the song's style ([normalizeStyle]; `null` or empty clears it).
  LibraryEntry setStyle(String id, String? style) => lock(() {
    final entry = _require(id);
    final clean = normalizeStyle(style);
    if (clean == null && style != null && style.trim().isNotEmpty) {
      throw LibraryError('invalid_style', 'A style has 1 to $maxStyleChars characters');
    }
    final updated = clean == null ? entry.copyWith(clearStyle: true) : entry.copyWith(style: clean);
    return _writeEntry(updated);
  });

  /// Sets the song's categories (ids of existing categories, at most [maxSongCategories]).
  /// With [byName], each of [categoryIds] may also be a category's name (any case), resolved
  /// under the same lock that writes the song.
  LibraryEntry setCategories(String id, List<String> categoryIds, {bool byName = false}) => lock(() {
    final entry = _require(id);
    final all = categories();
    final known = {for (final c in all) c.id};
    final ids = <String>[];
    for (final raw in categoryIds) {
      final c = byName ? _requireCategory(all, raw).id : raw;
      if (!known.contains(c)) throw LibraryError('category_not_found', 'No such category: $c');
      if (!ids.contains(c)) ids.add(c);
    }
    if (ids.length > maxSongCategories) {
      throw LibraryError('too_many_categories', 'A song is in at most $maxSongCategories categories');
    }
    final updated = entry.copyWith(categories: ids);
    return _writeEntry(updated, knownCategories: known);
  });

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
    String? artist,
    String? style,
    String? category,
  }) {
    return queryEntries(
      _allEntries(rootDir),
      search: search,
      sort: sort,
      tag: tag,
      source: source,
      favouriteOnly: favouriteOnly,
      artist: artist,
      style: style,
      category: category,
    );
  }

  /// [list]'s search, filters and sort over entries already read (no disk access): the window
  /// keeps the library's entries in memory and asks this on every filter or search change.
  static List<LibraryEntry> queryEntries(
    Iterable<LibraryEntry> all, {
    String? search,
    LibrarySort sort = LibrarySort.addedDesc,
    String? tag,
    SourceKind? source,
    bool? favouriteOnly,
    String? artist,
    String? style,
    String? category,
  }) {
    // a growable copy: an empty library answers a constant list, which can't be sorted
    var entries = [...all];
    entries = filterEntries(entries, artist: artist, style: style, category: category);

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

  /// [entries] with the given [artist] (trimmed, any case), [style] (a stored style, any case) and
  /// [category] (an id); `null` or empty filters nothing.
  static List<LibraryEntry> filterEntries(List<LibraryEntry> entries, {String? artist, String? style, String? category}) {
    final a = artist == null ? '' : artistKey(artist);
    final st = style == null ? '' : styleKey(normalizeStyle(style) ?? style);
    final cat = category?.trim() ?? '';
    if (a.isEmpty && st.isEmpty && cat.isEmpty) return entries;
    return [
      for (final e in entries)
        if ((a.isEmpty || artistKey(e.artist) == a) &&
            (st.isEmpty || (e.style != null && styleKey(e.style!) == st)) &&
            (cat.isEmpty || e.categories.contains(cat)))
          e,
    ];
  }

  static int _compareLastPlayed(LibraryEntry a, LibraryEntry b) {
    final ap = a.lastPlayedAt;
    final bp = b.lastPlayedAt;
    if (ap == null && bp == null) return b.addedAt.compareTo(a.addedAt);
    if (ap == null) return 1;
    if (bp == null) return -1;
    return bp.compareTo(ap);
  }

  /// Tests only: called with each path the library reads to list songs or categories (a folder
  /// scanned, an `entry.json`, `categories.json`, a song folder measured).
  static void Function(String path)? debugOnDiskRead;

  List<LibraryEntry> _allEntries(String baseDir) {
    debugOnDiskRead?.call(baseDir);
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
  ///
  /// The audio copy ([audioSourcePath]) streams in 1 MiB chunks and is capped by
  /// [maxImportMinutes] (Settings › Maximum import length, see [audioCopyLimitBytes]): a bigger
  /// file fails with `audio_too_large`. [isCancelled] stops the copy with `cancelled`. The copy can
  /// take seconds for a big file and blocks: the window uses [addAsync]. The library lock is not
  /// held while copying, and on any failure the new song folder is removed again (so a retry with
  /// the same [id] works). `entry.json` is written last: the folder is an entry only when complete.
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
    int? maxImportMinutes,
    bool Function()? isCancelled,
    String? style,
  }) {
    final req = _newSong(id, title, artist, source, durationSeconds, key, capo, tags, favourite, notes, song,
        analysis, audioSourcePath, keepAudio, maxImportMinutes, style);
    final (existing, entryId, dir) = _addBegin(req);
    if (existing != null) return existing;
    try {
      if (req.audioExt != null) {
        _copyFileSync(req.audioSourcePath!, p.join(dir, 'audio${req.audioExt}'), req.limit,
            follow: true, isCancelled: isCancelled);
      }
      return _addFinish(req, entryId, dir);
    } catch (_) {
      _removeTree(dir);
      rethrow;
    }
  }

  /// [add] with an asynchronous audio copy: the event loop (the window) keeps running while a big
  /// file is copied. Same checks, cap, cancel and clean-up as [add].
  Future<LibraryEntry> addAsync({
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
    int? maxImportMinutes,
    bool Function()? isCancelled,
    String? style,
  }) async {
    final req = _newSong(id, title, artist, source, durationSeconds, key, capo, tags, favourite, notes, song,
        analysis, audioSourcePath, keepAudio, maxImportMinutes, style);
    final (existing, entryId, dir) = _addBegin(req);
    if (existing != null) return existing;
    try {
      if (req.audioExt != null) {
        await _copyFileAsync(req.audioSourcePath!, p.join(dir, 'audio${req.audioExt}'), req.limit,
            follow: true, isCancelled: isCancelled);
      }
      if (isCancelled?.call() == true) throw LibraryError('cancelled', 'Import cancelled');
      return _addFinish(req, entryId, dir);
    } catch (_) {
      _removeTree(dir);
      rethrow;
    }
  }

  _NewSong _newSong(
    String? id,
    String title,
    String artist,
    SongSource source,
    double? durationSeconds,
    MusicalKey? key,
    int capo,
    List<String> tags,
    bool favourite,
    String notes,
    Song? song,
    AnalysisResult? analysis,
    String? audioSourcePath,
    bool keepAudio,
    int? maxImportMinutes,
    String? style,
  ) {
    // everything that can be refused is checked before the folder exists
    if (id != null) _validateId(id);
    String? ext;
    if (keepAudio && audioSourcePath != null && audioSourcePath.isNotEmpty) {
      ext = p.extension(audioSourcePath).toLowerCase();
      if (!supportedAudioExtensions.contains(ext)) {
        throw LibraryError('unsupported_audio', 'Unsupported audio extension: $ext');
      }
    }
    return (
      id: id,
      title: title,
      artist: artist,
      source: source,
      durationSeconds: durationSeconds,
      key: key,
      capo: capo,
      tags: tags,
      favourite: favourite,
      notes: notes,
      song: song,
      analysis: analysis,
      audioExt: ext,
      audioSourcePath: audioSourcePath,
      limit: debugAudioCopyLimitBytes ?? audioCopyLimitBytes(maxImportMinutes),
      style: normalizeStyle(style),
    );
  }

  static String? _videoIdOf(SongSource source) {
    // a YouTube video is in the library once, downloaded or recorded with Listen
    if (source.kind != SourceKind.youtube && source.kind != SourceKind.capture) return null;
    return source.videoId ?? (source.url == null ? null : extractYouTubeVideoId(source.url!));
  }

  /// Under the lock: the existing entry of the same video, or a new id and its (empty) folder.
  (LibraryEntry?, String, String) _addBegin(_NewSong req) => lock(() {
    final videoId = _videoIdOf(req.source);
    if (videoId != null) {
      final existing = findByYouTubeId(videoId);
      if (existing != null) return (existing, existing.id, '');
    }
    final entryId = req.id ?? generateId();
    if (FileSystemEntity.typeSync(entryDir(entryId), followLinks: false) != FileSystemEntityType.notFound) {
      throw LibraryError('already_exists', 'Library entry "$entryId" already exists');
    }
    return (null, entryId, prepareEntryDir(entryId));
  });

  LibraryEntry _addFinish(_NewSong req, String entryId, String dir) => lock(() {
    final videoId = _videoIdOf(req.source);
    if (videoId != null) {
      final existing = findByYouTubeId(videoId);
      if (existing != null) {
        // added meanwhile by another writer
        _removeTree(dir);
        return existing;
      }
    }
    final song = req.song;
    final analysis = req.analysis;
    final entry = LibraryEntry(
      id: entryId,
      title: req.title.trim().isEmpty ? 'Untitled' : req.title.trim(),
      artist: req.artist.trim(),
      source: req.source,
      addedAt: _clock().toUtc(),
      durationSeconds: req.durationSeconds,
      key: req.key ?? song?.key ?? analysis?.key?.key,
      capo: req.capo != 0 ? req.capo : (song?.capo ?? 0),
      tags: _normalizeTags(req.tags),
      favourite: req.favourite,
      notes: req.notes,
      audioFile: req.audioExt == null ? null : 'audio${req.audioExt}',
      style: req.style,
    );
    if (song != null) {
      _atomicWriteText(p.join(dir, 'song.cho'), ChordPro.write(song));
    }
    if (analysis != null) {
      _atomicWriteText(p.join(dir, 'analysis.json'), '${const JsonEncoder.withIndent('  ').convert(analysis.toJson())}\n');
    }
    return _writeEntry(entry);
  });

  /// Registers an audio file already written inside [entryDir] (e.g. `audio.m4a`
  /// saved by the engine's `load` command).
  LibraryEntry attachAudioFile(String id, String fileName, {double? durationSeconds}) => lock(() {
    final entry = _require(id);
    if (fileName.contains('/') ||
        fileName.contains('\\') ||
        fileName.contains('\x00') ||
        fileName.contains('..') ||
        !fileName.startsWith('audio.') ||
        fileName.length > 64) {
      final shown = fileName.length > 80 ? '${fileName.substring(0, 80)}…' : fileName;
      throw LibraryError('invalid_audio', 'Invalid audio filename: ${jsonEncode(shown)}');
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
    return _writeEntry(updated);
  });

  LibraryEntry rename(String id, {String? title, String? artist}) => lock(() {
    final entry = _require(id);
    final nextTitle = title == null ? entry.title : title.trim();
    if (nextTitle.isEmpty) {
      throw LibraryError('invalid_title', 'Title cannot be empty');
    }
    final updated = entry.copyWith(
      title: nextTitle,
      artist: artist == null ? entry.artist : artist.trim(),
    );
    return _writeEntry(updated);
  });


  LibraryEntry setNotes(String id, String notes) => lock(() {
    final entry = _require(id);
    final updated = entry.copyWith(notes: notes);
    return _writeEntry(updated);
  });


  LibraryEntry setTags(String id, List<String> tags) => lock(() {
    final entry = _require(id);
    final updated = entry.copyWith(tags: _normalizeTags(tags));
    return _writeEntry(updated);
  });


  LibraryEntry addTag(String id, String tag) => lock(() {
    final entry = _require(id);
    return setTags(id, [...entry.tags, tag]);
  });


  LibraryEntry removeTag(String id, String tag) => lock(() {
    final entry = _require(id);
    final drop = tag.trim().toLowerCase();
    return setTags(
      id,
      entry.tags.where((t) => t.toLowerCase() != drop).toList(),
    );
  });


  LibraryEntry setFavourite(String id, bool favourite) => lock(() {
    final entry = _require(id);
    final updated = entry.copyWith(favourite: favourite);
    return _writeEntry(updated);
  });


  LibraryEntry toggleFavourite(String id) => lock(() {
    final entry = _require(id);
    return setFavourite(id, !entry.favourite);
  });


  LibraryEntry markPlayed(String id) => lock(() {
    final entry = _require(id);
    final updated = entry.copyWith(lastPlayedAt: _clock().toUtc());
    return _writeEntry(updated);
  });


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
  void writeSong(String id, Song song) => lock(() {
    final entry = _require(id);
    final dir = entryDir(id);
    _atomicWriteText(p.join(dir, 'song.cho'), ChordPro.write(song));
    final updated = entry.copyWith(
      key: song.key ?? entry.key,
      capo: song.capo,
    );
    _writeEntry(updated);
  });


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
  void writeAnalysis(String id, AnalysisResult analysis) => lock(() {
    final entry = _require(id);
    final dir = entryDir(id);
    _atomicWriteText(
      p.join(dir, 'analysis.json'),
      '${const JsonEncoder.withIndent('  ').convert(analysis.toJson())}\n',
    );
    if (analysis.key != null && entry.key == null) {
      _writeEntry(entry.copyWith(key: analysis.key!.key));
    }
  });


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
  void writePractice(String id, PracticeState state) => lock(() {
    _require(id);
    final dir = entryDir(id);
    _atomicWriteText(
      p.join(dir, 'practice.json'),
      '${const JsonEncoder.withIndent('  ').convert(state.toJson())}\n',
    );
  });


  /// Full path to the entry's stored audio file, or `null` if none exists.
  String? audioFilePath(String id) {
    final entry = _require(id);
    final name = entry.audioFile;
    if (!validAudioFileName(name)) return null;
    final full = p.join(entryDir(id), name!);
    if (FileSystemEntity.typeSync(full, followLinks: false) != FileSystemEntityType.file) {
      return null;
    }
    return full;
  }

  /// Removes the entry's audio file while keeping the chord sheet, analysis,
  /// metadata, and practice state ("remove audio, keep sheet").
  LibraryEntry removeAudio(String id) => lock(() {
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
    return _writeEntry(updated);
  });


  /// Re-analyses an entry using [engine] (local audio file or YouTube URL),
  /// saving the new `analysis.json` and optionally updating `song.cho`.
  ///
  /// [isCancelled] is asked after the load and after the analysis: once it says yes, a
  /// `LibraryError('cancelled')` is thrown and nothing is analysed or written (a Cancel between
  /// the load and the analysis has no engine job to stop yet).
  Future<LibraryEntry> reanalyse(
    String id,
    EngineBackend engine, {
    bool updateSheet = true,
    int beatsPerBar = 4,
    int? maxSeconds,
    String? capture,
    bool Function()? isCancelled,
  }) async {
    void stopIfCancelled() {
      if (isCancelled?.call() ?? false) throw LibraryError('cancelled', 'The reanalysis of "$id" was cancelled');
    }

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
        // dart:io cuts a path at a NUL: never look up (or load) a shortened path
        !entry.source.originalPath!.contains('\x00') &&
        FileSystemEntity.typeSync(entry.source.originalPath!, followLinks: true) ==
            FileSystemEntityType.file) {
      loaded = await engine.loadFile(entry.source.originalPath!, destDir: dir, maxSeconds: maxSeconds);
    } else {
      throw LibraryError('no_audio', 'Entry "$id" has no audio source to analyse');
    }

    stopIfCancelled();
    final analysis = await engine.analyse(capture: capture);
    stopIfCancelled();
    var updated = lock(() {
      writeAnalysis(id, analysis);
      var next = _require(id).copyWith(
        durationSeconds: loaded.duration,
        // no key found: keep the entry's key as it is now (an edit during the analysis stays),
        // not the one read before the await
        key: analysis.key?.key,
      );
      if (loaded.audioPath.isNotEmpty) {
        final canonicalDir = _canonicalPath(dir);
        final canonicalAudio = _canonicalPath(loaded.audioPath);
        final name = p.basename(canonicalAudio);
        // only the folder's own regular audio.* file is recorded (never song.cho, a subfolder …)
        if (p.dirname(canonicalAudio) == canonicalDir &&
            validAudioFileName(name) &&
            FileSystemEntity.typeSync(canonicalAudio, followLinks: false) == FileSystemEntityType.file) {
          chmodPath(canonicalAudio, 0x180);
          next = next.copyWith(audioFile: name);
        }
      }
      return _writeEntry(next);
    });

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
  void delete(String id) => lock(() {
    _require(id);
    _ensureTrash();
    final src = entryDir(id);
    final dst = _trashEntryDir(id);
    if (FileSystemEntity.typeSync(dst, followLinks: false) != FileSystemEntityType.notFound) {
      final archived = _allocateUniqueTrashDir(id);
      Directory(dst).renameSync(archived);
    }
    Directory(src).renameSync(dst);
  });


  /// Restores a previously deleted entry from `.trash/<id>/`.
  ///
  /// A trashed folder without a readable `entry.json` stays in the trash; when `entry.json`
  /// cannot be written after the move, the folder goes back into the trash.
  LibraryEntry undoDelete(String id) => lock(() {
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
    if (trashed == null) {
      // never move a broken folder into the library
      throw LibraryError('not_found', 'Trashed entry "$id" is unreadable');
    }
    final videoId = _videoIdOf(trashed.source);
    if (videoId != null && findByYouTubeId(videoId) != null) {
      throw LibraryError(
        'duplicate_youtube',
        'An active library entry for YouTube video "$videoId" already exists',
      );
    }
    Directory(src).renameSync(dst);
    try {
      final restored = _require(id);
      // Ensure entry.json id matches folder id if restored from an archived trash slot.
      return _writeEntry(restored);
    } catch (_) {
      // not restored after all: back into the trash, so a later undo can try again
      try {
        if (FileSystemEntity.typeSync(src, followLinks: false) == FileSystemEntityType.notFound) {
          Directory(dst).renameSync(src);
        }
      } on FileSystemException {
        // keep the first error
      }
      rethrow;
    }
  });

  /// Lists entries currently in the trash folder.
  List<LibraryEntry> listTrash() => _allEntries(trashDir);

  /// Permanently removes one entry from the trash folder.
  void purgeFromTrash(String id) => lock(() {
    _validateId(id);
    final target = _trashEntryDir(id);
    if (FileSystemEntity.typeSync(target, followLinks: false) == FileSystemEntityType.directory) {
      Directory(target).deleteSync(recursive: true);
    }
  });


  /// Permanently removes all entries in the trash folder.
  void emptyTrash() => lock(() {
    if (FileSystemEntity.typeSync(trashDir, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    for (final entity in Directory(trashDir).listSync(followLinks: false)) {
      entity.deleteSync(recursive: true);
    }
  });


  /// Exports [id] into [destDir]: writes `<safe-title>.cho` if a sheet exists,
  /// and copies the audio file ONLY when [includeAudio] is `true` and the entry's
  /// source is [SourceKind.file] (never re-exporting YouTube audio).
  ///
  /// Appends `-2`, `-3`, ... when the target filename already exists in [destDir].
  ExportResult exportEntry(String id, String destDir, {bool includeAudio = false}) {
    final entry = _require(id);
    if (destDir.isEmpty || destDir.contains('\x00')) {
      // dart:io cuts a path at a NUL: the files would land in another folder
      throw LibraryError('invalid_path', 'Invalid export folder');
    }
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
      _atomicWriteText(chordProPath, ChordPro.write(song), privateFolder: false);
    }

    String? exportedAudio;
    if (srcAudio != null && audioExt != null) {
      final target = p.join(destDir, '$stem$audioExt');
      try {
        // streamed, up to the longest import (120 min)
        _copyFileSync(srcAudio, target, audioCopyLimitBytes(_maxImportMinutes), follow: false, privateFolder: false);
        exportedAudio = target;
      } on LibraryError {
        // the sheet is exported anyway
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
  /// [ids] are the entries when they were just listed (the library is then not read again).
  int totalSizeBytes({bool includeTrash = false, Iterable<String>? ids}) {
    var total = 0;
    for (final id in ids ?? [for (final e in _allEntries(rootDir)) e.id]) {
      if (!_validEntryId.hasMatch(id)) continue;
      total += _dirSizeBytes(entryDir(id));
    }
    if (includeTrash) {
      for (final e in _allEntries(trashDir)) {
        total += _dirSizeBytes(_trashEntryDir(e.id));
      }
    }
    return total;
  }

  static int _dirSizeBytes(String dir) {
    debugOnDiskRead?.call(dir);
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
    // at most 64 characters and 120 UTF-8 bytes (whole characters): with the extension, the
    // "-2" suffix and the staging name's ".<pid>.<random>.tmp" it stays under NAME_MAX (255 bytes)
    final out = StringBuffer();
    var count = 0, bytes = 0;
    for (final r in cleaned.runes) {
      final size = r < 0x80 ? 1 : r < 0x800 ? 2 : r < 0x10000 ? 3 : 4;
      if (count == 64 || bytes + size > 120) break;
      out.writeCharCode(r);
      count++;
      bytes += size;
    }
    cleaned = out.toString().replaceAll(RegExp(r'[_.\s]+$'), '');
    return cleaned.isEmpty ? 'song' : cleaned;
  }
}
