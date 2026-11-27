// The window's state: the library list, a running import, the open song with its sheet options,
// and the practice player. Pages listen to it; the practice clock has its own notifier so the
// 30 ms position ticks only redraw the practice page.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'core_bridge.dart';
import 'i18n.dart';
import 'labels.dart';
import 'services.dart';

/// Audio the engine reads (plan §1 symphonia formats).
const audioExtensions = {'.wav', '.flac', '.mp3', '.ogg', '.oga', '.m4a', '.mp4', '.aac', '.opus'};

/// Chord sheet files opened as text.
const sheetExtensions = {'.cho', '.chopro', '.chordpro', '.crd', '.pro', '.txt'};

class ImportJob {
  ImportJob(this.label, {this.stage = 'decode'});
  final String label;
  String stage;
  double? fraction;
  String? entryId;
  bool cancelled = false;

  /// Listen: seconds recorded, the level (0…1) and whether it is silent now.
  double seconds = 0, level = 0;
  bool silent = false;

  /// Listen started from a YouTube link that couldn't be downloaded.
  String? url;
  bool get listening => stage == 'capture';
}

/// Listen records at most this long (the engine's limit, plan: ≤ 900 s).
const maxCaptureSeconds = 900;

/// A snack bar message, optionally with one action (Undo, Open).
class Notice {
  const Notice(this.text, {this.action, this.onAction});
  final String text;
  final String? action;
  final VoidCallback? onAction;
}

/// How the sheet is shown: transposed, capo, Easy (the simplifier picks the capo), Reduce.
class SheetOptions {
  const SheetOptions({this.transpose = 0, this.capo = 0, this.easy = false, this.reduce = false});
  final int transpose, capo;
  final bool easy, reduce;

  SheetOptions copyWith({int? transpose, int? capo, bool? easy, bool? reduce}) =>
      SheetOptions(transpose: transpose ?? this.transpose, capo: capo ?? this.capo, easy: easy ?? this.easy, reduce: reduce ?? this.reduce);

  Map<String, Object?> toJson() => {'transpose': transpose, 'capo': capo, 'easy': easy, 'reduce': reduce};

  static SheetOptions fromJson(Object? v, {int capo = 0}) {
    if (v is! Map) return SheetOptions(capo: capo);
    int i(Object? x, int lo, int hi, int d) => x is int ? x.clamp(lo, hi) : d;
    return SheetOptions(transpose: i(v['transpose'], -11, 11, 0), capo: i(v['capo'], 0, 9, capo), easy: v['easy'] == true, reduce: v['reduce'] == true);
  }
}

/// The sheet as it is played: the shapes, the capo and the key it sounds in.
class SheetResult {
  const SheetResult({required this.played, required this.capo, required this.soundingKey, required this.map});
  final Song played;
  final int capo;
  final String? soundingKey;

  /// A sounding chord (the recording's) → the shape played.
  final Chord Function(Chord) map;
}

SheetResult computeSheet(Song base, SheetOptions o) {
  // the sounding song: as written, raised by the written capo
  final sounding = base.transposed(base.capo).copyWith(capo: 0);
  var s = sounding.transposed(o.transpose);
  if (o.reduce) s = Simplifier.reduce(s);
  final capo = o.easy ? Simplifier.simplify(s).capo : o.capo;
  final played = Simplifier.playedWithCapo(s, capo);
  Chord map(Chord c) {
    var x = c.transpose(o.transpose);
    if (o.reduce) x = Simplifier.reduceChord(x);
    return capo == 0 ? x : x.transpose(-capo, flats: false);
  }

  return SheetResult(played: played, capo: capo, soundingKey: s.key, map: map);
}

class ChordsModel extends ChangeNotifier {
  ChordsModel(this.services) {
    sort = LibrarySort.values.where((s) => s.name == services.settings.read()['library_sort']).firstOrNull ?? LibrarySort.added;
    services.library.emptyTrash();
    refresh();
  }

  final ChordsServices services;
  Library get library => services.library;

  // --- the list -----------------------------------------------------------------------------
  List<LibraryEntry> entries = [];
  String query = '';
  late LibrarySort sort;
  String? tag;
  SourceKind? source;
  bool favourites = false;
  int diskUsage = 0;
  Set<String> allTags = {};

  void refresh() {
    entries = library.list(query: query, sort: sort, tag: tag, source: source, favourites: favourites);
    allTags = library.tags;
    if (tag != null && !allTags.contains(tag)) tag = null;
    diskUsage = library.totalSize();
    notifyListeners();
  }

  void setQuery(String q) {
    query = q;
    refresh();
  }

  void setSort(LibrarySort s) {
    sort = s;
    try {
      services.settings.set('library_sort', s.name);
    } on Object {
      // shown sorted anyway
    }
    refresh();
  }

  void setFilter({String? tag, SourceKind? source, bool? favourites, bool clearTag = false, bool clearSource = false}) {
    if (clearTag) this.tag = null;
    if (clearSource) this.source = null;
    this.tag = tag ?? this.tag;
    this.source = source ?? this.source;
    this.favourites = favourites ?? this.favourites;
    refresh();
  }

  // --- notices --------------------------------------------------------------------------------
  final _notices = StreamController<Notice>.broadcast();
  Stream<Notice> get notices => _notices.stream;
  void notice(String text, {String? action, VoidCallback? onAction}) {
    if (!_notices.isClosed) _notices.add(Notice(text, action: action, onAction: onAction));
  }

  /// Something asks the window to open a page (after an import: the sheet).
  void Function(String page)? onOpenPage;

  // --- the engine -------------------------------------------------------------------------------
  ChordsEngine? _engine;
  StreamSubscription<EngineEvent>? _engineEvents;

  ChordsEngine get engine {
    final e = _engine;
    if (e != null) return e;
    final made = services.engineFactory();
    _engine = made;
    _engineEvents = made.events.listen(_engineEvent);
    return made;
  }

  /// Which entry's audio the engine holds.
  String? _loaded;

  void _engineEvent(EngineEvent e) {
    switch (e) {
      case EngineProgress(:final stage, :final fraction):
        final j = job;
        if (j != null && !j.cancelled) {
          j.stage = stage;
          j.fraction = fraction;
          notifyListeners();
        }
      case EnginePosition(:final t, :final playing):
        practice?.enginePosition(t, playing);
      case EngineCapture(:final seconds, :final level, :final silent):
        final j = job;
        if (j != null && j.listening && !j.cancelled) {
          j.seconds = seconds;
          j.level = level;
          j.silent = silent;
          notifyListeners();
        }
      case EngineCaptureEnded():
        if (job?.listening == true) unawaited(stopListening());
      case EngineGone():
        _loaded = null;
        practice?.enginePosition(practice!.position.value, false);
    }
  }

  // --- imports ----------------------------------------------------------------------------------
  ImportJob? job;
  bool get busy => job != null;

  bool _startJob(ImportJob j) {
    if (job != null) {
      notice(tr('An import is running; wait for it or cancel it.'));
      return false;
    }
    job = j;
    notifyListeners();
    return true;
  }

  void _endJob() {
    job = null;
    refresh();
  }

  Future<void> cancelImport() async {
    final j = job;
    if (j == null) return;
    j.cancelled = true;
    if (j.stage == 'ai') {
      services.ai.cancel();
    } else if (j.listening) {
      try {
        await engine.captureCancel();
      } on Object {
        // the import ends anyway
      }
    } else {
      try {
        await engine.cancel();
      } on Object {
        // the import ends anyway
      }
    }
    if (j.entryId != null) library.discard(j.entryId!);
    _endJob();
    notice(tr('Import cancelled.'));
  }

  /// A dropped or chosen file: audio is imported, a chord sheet opened as text.
  Future<void> importFile(String path, {bool? keepAudio}) async {
    final ext = p.extension(path).toLowerCase();
    if (sheetExtensions.contains(ext)) {
      String text;
      try {
        final f = File(path);
        if (f.lengthSync() > 1024 * 1024) throw const FileSystemException('too big');
        text = f.readAsStringSync();
      } on Object {
        notice(trf('{0} can’t be read.', [p.basename(path)]));
        return;
      }
      await importText(text, title: p.basenameWithoutExtension(path));
      return;
    }
    if (!audioExtensions.contains(ext)) {
      notice(trf('{0} is no audio file or chord sheet.', [p.basename(path)]));
      return;
    }
    if (!File(path).existsSync()) {
      notice(trf('{0} can’t be read.', [p.basename(path)]));
      return;
    }
    final j = ImportJob(p.basename(path));
    if (!_startJob(j)) return;
    var entry = library.add(title: p.basenameWithoutExtension(path), source: SourceKind.file, originalPath: path);
    j.entryId = entry.id;
    try {
      final keep = keepAudio ?? services.settings.read()['keep_audio'] != false;
      if (keep) entry = library.copyAudio(entry, path);
      final audio = library.audioPath(entry) ?? path;
      final loaded = await engine.load(path: audio, destDir: library.dir(entry.id));
      if (j.cancelled) return;
      _loaded = entry.id;
      entry = entry.copyWith(duration: loaded.duration);
      library.update(entry);
      await _analyse(j, entry);
    } on Object catch (e) {
      if (j.cancelled) return;
      library.discard(entry.id);
      _endJob();
      notice(errorText(e));
    }
  }

  /// A YouTube link: one already in the library opens; else it is downloaded and analysed.
  Future<void> importUrl(String url) async {
    final existing = library.findByUrl(url);
    if (existing != null) {
      await open(existing.id);
      notice(tr('This video is already in your library.'));
      onOpenPage?.call('sheet');
      return;
    }
    final j = ImportJob(url, stage: 'download');
    if (!_startJob(j)) return;
    var entry = library.add(source: SourceKind.youtube, url: url.trim());
    j.entryId = entry.id;
    try {
      final loaded = await engine.load(url: url.trim(), destDir: library.dir(entry.id));
      if (j.cancelled) return;
      _loaded = entry.id;
      entry = library.adoptAudio(entry.copyWith(title: loaded.title ?? tr('YouTube song'), duration: loaded.duration), loaded.audioPath);
      library.update(entry);
      await _analyse(j, entry);
    } on Object catch (e) {
      if (j.cancelled) return;
      library.discard(entry.id);
      _endJob();
      if (e is EngineError && e.code == 'youtube_unavailable') {
        // long videos: play it in the browser and record what the desktop plays
        notice(
          e.message.isEmpty ? errorText(e) : '${errorText(e)} ${e.message}',
          action: tr('Listen instead'),
          onAction: () => unawaited(listenInstead(url.trim())),
        );
      } else {
        notice(errorText(e));
      }
    }
  }

  /// The YouTube link opens in the browser (desktop portal) and Listen starts.
  Future<void> listenInstead(String url) async {
    final opened = await services.openUri(url);
    if (!opened) notice(tr('The browser could not be opened. Start the song yourself.'));
    await startListening(url: url);
  }

  /// Listen: the desktop's sound is recorded until Stop (or silence after the song).
  Future<void> startListening({String? url}) async {
    final j = ImportJob(url ?? tr('Desktop sound'), stage: 'capture')..url = url;
    if (!_startJob(j)) return;
    final entry = library.add(title: url != null ? tr('YouTube song') : trf('Recorded {0}', [_stamp(DateTime.now())]), source: SourceKind.capture, url: url);
    j.entryId = entry.id;
    try {
      await engine.captureStart(destDir: library.dir(entry.id), maxSeconds: maxCaptureSeconds, stopOnSilence: true);
    } on Object catch (e) {
      if (j.cancelled) return;
      library.discard(entry.id);
      _endJob();
      notice(errorText(e));
    }
  }

  bool _stopping = false;

  /// Stop: the recording is saved and analysed like any import.
  Future<void> stopListening() async {
    final j = job;
    if (j == null || !j.listening || _stopping) return;
    _stopping = true;
    j.stage = 'decode';
    j.fraction = null;
    notifyListeners();
    final id = j.entryId!;
    try {
      final loaded = await engine.captureStop();
      if (j.cancelled) return;
      if (loaded.duration < 3) {
        library.discard(id);
        _endJob();
        notice(tr('Hardly anything was recorded. Start the song, then press Listen.'));
        return;
      }
      _loaded = id;
      var entry = library.get(id)!;
      entry = library.adoptAudio(entry.copyWith(duration: loaded.duration), loaded.audioPath);
      library.update(entry);
      await _analyse(j, entry);
    } on Object catch (e) {
      if (j.cancelled) return;
      library.discard(id);
      _endJob();
      notice(errorText(e));
    } finally {
      _stopping = false;
    }
  }

  static String _stamp(DateTime t) => '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  Future<void> _analyse(ImportJob j, LibraryEntry entry) async {
    j.stage = 'analyse';
    j.fraction = null;
    notifyListeners();
    final a = await engine.analyse();
    if (j.cancelled) return;
    library.saveAnalysis(entry.id, a);
    final song = Simplifier.fromTimeline(a.chords, a.beats, title: entry.title, artist: entry.artist, key: a.key, tempo: a.tempo);
    library.saveSong(entry.id, song);
    _endJob();
    await open(entry.id);
    onOpenPage?.call('sheet');
  }

  /// Again from the kept audio (after the engine improved, or to undo corrections).
  Future<void> reanalyse(String id) async {
    final entry = library.get(id);
    final audio = entry == null ? null : library.audioPath(entry);
    if (entry == null || audio == null) {
      notice(tr('There is no audio kept for this song.'));
      return;
    }
    final j = ImportJob(entry.title, stage: 'decode');
    if (!_startJob(j)) return;
    try {
      await engine.load(path: audio, destDir: library.dir(id));
      if (j.cancelled) return;
      _loaded = id;
      j.stage = 'analyse';
      final a = await engine.analyse();
      if (j.cancelled) return;
      library.saveAnalysis(id, a);
      final old = library.readSong(id);
      // a sheet made by the engine is made again; an edited one keeps its words
      if (old == null || !old.hasLyrics) {
        library.saveSong(id, Simplifier.fromTimeline(a.chords, a.beats, title: entry.title, artist: entry.artist, key: a.key, tempo: a.tempo));
      }
      _endJob();
      if (currentId == id) await open(id);
      notice(tr('The chords were found again.'));
    } on Object catch (e) {
      if (j.cancelled) return;
      _endJob();
      notice(errorText(e));
    }
  }

  /// Pasted text: a chord sheet becomes a library entry and opens in the editor.
  Future<bool> importText(String text, {String title = ''}) async {
    final song = parseSheet(text);
    if (song == null) {
      notice(tr('That text has no chords in it.'));
      return false;
    }
    final named = song.title.isEmpty && title.isNotEmpty ? song.copyWith(title: title) : song;
    final entry = library.add(title: named.title.isEmpty ? tr('Pasted song') : named.title, artist: named.artist, source: SourceKind.paste);
    library.saveSong(entry.id, named.title.isEmpty ? named.copyWith(title: entry.title) : named);
    refresh();
    await open(entry.id);
    editing = true;
    onOpenPage?.call('sheet');
    return true;
  }

  /// Ask AI for a song: chords and structure only (no lyrics), as a library entry.
  Future<void> askAiForSong(String request) async {
    final words = request.trim();
    if (words.isEmpty) return;
    final j = ImportJob(words, stage: 'ai');
    if (!_startJob(j)) return;
    try {
      final answer = await services.ai.ask(SongPrompts.lookup(words));
      if (j.cancelled) return;
      final song = SongPrompts.parseLookup(answer);
      if (song == null) {
        _endJob();
        notice(tr('The AI doesn’t know this song.'));
        return;
      }
      final entry = library.add(title: song.title.isEmpty ? words : song.title, artist: song.artist, source: SourceKind.ai);
      library.saveSong(entry.id, song.title.isEmpty ? song.copyWith(title: entry.title) : song);
      _endJob();
      await open(entry.id);
      onOpenPage?.call('sheet');
    } on Object catch (e) {
      if (j.cancelled) return;
      _endJob();
      notice(errorText(e));
    }
  }

  // --- entries ----------------------------------------------------------------------------------
  void rename(String id, String title, String artist) {
    final e = library.get(id);
    if (e == null) return;
    library.update(e.copyWith(title: title.trim(), artist: artist.trim()));
    final s = library.readSong(id);
    if (s != null) library.saveSong(id, s.copyWith(title: title.trim(), artist: artist.trim()));
    if (currentId == id) _reloadCurrent();
    refresh();
  }

  void setTags(String id, List<String> tags) {
    final e = library.get(id);
    if (e == null) return;
    library.update(e.copyWith(tags: {for (final t in tags) if (t.trim().isNotEmpty) t.trim()}.toList()));
    refresh();
  }

  void toggleFavourite(String id) {
    final e = library.get(id);
    if (e == null) return;
    library.update(e.copyWith(favourite: !e.favourite));
    refresh();
  }

  void delete(String id) {
    final e = library.get(id);
    if (e == null) return;
    if (currentId == id) closeSong();
    library.delete(id);
    refresh();
    notice(trf('“{0}” was deleted.', [e.title]), action: tr('Undo'), onAction: () {
      library.restore(id);
      refresh();
    });
  }

  void removeAudio(String id) {
    final e = library.get(id);
    if (e == null) return;
    if (_loaded == id) _loaded = null;
    library.removeAudio(e);
    if (currentId == id) _reloadCurrent();
    refresh();
    notice(tr('The audio was removed; the sheet stays.'));
  }

  // --- the open song ------------------------------------------------------------------------------
  String? currentId;
  LibraryEntry? current;
  Song? base;
  SheetOptions options = const SheetOptions();
  bool editing = false;
  BeginnerTips? tips;
  List<Correction>? corrections;

  bool get hasSong => base != null;
  SheetResult? get sheet => base == null ? null : computeSheet(base!, options);

  Future<void> open(String id) async {
    final e = library.get(id);
    if (e == null) return;
    practice?.dispose();
    practice = null;
    currentId = id;
    current = e;
    base = library.readSong(id) ?? Song(title: e.title, artist: e.artist);
    final prefs = library.readPractice(id);
    options = SheetOptions.fromJson(prefs['view'], capo: base!.capo);
    tips = prefs['strum'] is String ? BeginnerTips(strum: prefs['strum'] as String) : null;
    corrections = null;
    editing = false;
    notifyListeners();
  }

  void _reloadCurrent() {
    final id = currentId;
    if (id == null) return;
    current = library.get(id);
    base = library.readSong(id) ?? base;
    notifyListeners();
  }

  void closeSong() {
    practice?.dispose();
    practice = null;
    currentId = null;
    current = null;
    base = null;
    editing = false;
    notifyListeners();
  }

  void setOptions(SheetOptions o) {
    options = o;
    if (currentId != null) library.savePractice(currentId!, {'view': o.toJson()});
    practice?.retime(this);
    notifyListeners();
  }

  void setEditing(bool on) {
    editing = on;
    notifyListeners();
  }

  /// The ChordPro editor's text saved as the sheet.
  bool saveText(String text) {
    final id = currentId;
    if (id == null) return false;
    final song = ChordPro.parse(text);
    library.saveSong(id, song.copyWith(title: song.title.isEmpty ? current?.title : null));
    _reloadCurrent();
    practice?.retime(this);
    refresh();
    return true;
  }

  // --- AI on the sheet ----------------------------------------------------------------------------
  bool askingAi = false;

  Future<void> askTips() async {
    final s = sheet;
    if (s == null || askingAi) return;
    askingAi = true;
    notifyListeners();
    try {
      tips = SongPrompts.parseTips(await services.ai.ask(SongPrompts.tips(s.played.distinctChords, tempo: base?.tempo)));
      if (currentId != null) library.savePractice(currentId!, {'strum': tips!.strum});
      practice?.strum = tips!.strum;
    } on Object catch (e) {
      notice(errorText(e));
    } finally {
      askingAi = false;
      notifyListeners();
    }
  }

  Future<void> askCheck() async {
    final b = base;
    if (b == null || b.timeline.isEmpty || askingAi) return;
    askingAi = true;
    notifyListeners();
    try {
      corrections = SongPrompts.parseCheck(await services.ai.ask(SongPrompts.check(b.timeline, b.key)));
      if (corrections!.isEmpty) notice(tr('The AI found nothing to correct.'));
    } on Object catch (e) {
      notice(errorText(e));
    } finally {
      askingAi = false;
      notifyListeners();
    }
  }

  /// The AI's corrections put into the analysis (by a click), the sheet made again from it.
  void applyCorrections() {
    final id = currentId, list = corrections;
    final a = id == null ? null : library.readAnalysis(id);
    if (id == null || list == null || a == null) return;
    final chords = [
      for (final t in a.chords)
        if (list.where((c) => (c.start - t.start).abs() < .3).firstOrNull case final c?) TimedChord(start: t.start, end: t.end, chord: c.chord) else t,
    ];
    final fixed = Analysis(keyRoot: a.keyRoot, keyMode: a.keyMode, keyConfidence: a.keyConfidence, tempo: a.tempo, beats: a.beats, downbeats: a.downbeats, chords: chords);
    library.saveAnalysis(id, fixed);
    final old = library.readSong(id);
    if (old == null || !old.hasLyrics) {
      library.saveSong(id, Simplifier.fromTimeline(chords, a.beats, title: current?.title ?? '', artist: current?.artist ?? '', key: a.key, tempo: a.tempo));
    }
    corrections = null;
    _reloadCurrent();
    notice(trf('{0} chords corrected.', [list.length]));
  }

  void dismissCorrections() {
    corrections = null;
    notifyListeners();
  }

  // --- practice -----------------------------------------------------------------------------------
  PracticeController? practice;

  /// The practice player for the open song: the engine with its audio, else a clock at the
  /// song's tempo.
  PracticeController? openPractice() {
    if (base == null || currentId == null) return null;
    final existing = practice;
    if (existing != null) return existing;
    final prefs = library.readPractice(currentId!);
    final speed = switch (prefs['speed']) {
      final num s when s >= .5 && s <= 1 => s.toDouble(),
      _ => (services.settings.read()['default_speed'] as int) / 100,
    };
    final c = PracticeController(model: this, speed: speed, strum: tips?.strum ?? SongPrompts.defaultStrum);
    final loop = prefs['loop'];
    if (loop is List && loop.length == 2 && loop.every((x) => x is num)) {
      c.loopA = (loop[0] as num).toDouble();
      c.loopB = (loop[1] as num).toDouble();
    }
    practice = c;
    c.retime(this);
    final e = current;
    if (e != null) library.update(e.copyWith(lastPlayed: DateTime.now()));
    return c;
  }

  Future<void> _ensureLoaded() async {
    final id = currentId;
    final e = current;
    final audio = e == null ? null : library.audioPath(e);
    if (id == null || audio == null || _loaded == id) return;
    await engine.load(path: audio, destDir: library.dir(id));
    _loaded = id;
  }

  // --- export -------------------------------------------------------------------------------------
  /// [pdf] and the sheet as .cho into the export folder; returns the PDF's path.
  String export(List<int> pdf) {
    final dir = services.exportDir;
    Directory(dir).createSync(recursive: true);
    final name = _safeName(current?.title ?? 'song');
    var base = p.join(dir, name);
    var n = 2;
    while (File('$base.pdf').existsSync() || File('$base.cho').existsSync()) {
      base = p.join(dir, '$name ($n)');
      n++;
    }
    File('$base.pdf').writeAsBytesSync(pdf, flush: true);
    final s = sheet;
    if (s != null) File('$base.cho').writeAsStringSync(ChordPro.write(s.played));
    return '$base.pdf';
  }

  static String _safeName(String s) {
    final t = s.replaceAll(RegExp(r'[/\\\x00-\x1f]'), ' ').trim();
    return t.isEmpty || t.startsWith('.') ? 'song' : (t.length > 80 ? t.substring(0, 80) : t);
  }

  @override
  void dispose() {
    practice?.dispose();
    _engineEvents?.cancel();
    unawaited(_engine?.dispose());
    _notices.close();
    super.dispose();
  }
}

/// The practice player: position, play/pause, speed, A–B loop, the chord timeline as played.
/// With audio the engine plays and reports the position; without, a clock runs at the tempo.
class PracticeController extends ChangeNotifier {
  PracticeController({required this.model, required this.speed, required this.strum});
  final ChordsModel model;

  final position = ValueNotifier<double>(0);
  bool playing = false;
  double speed;
  double? loopA, loopB;
  String strum;
  bool loading = false;
  String? error;

  /// The chords as played, with their times.
  List<TimedChord> timeline = [];
  List<double> beats = [];
  double duration = 0;
  bool hasAudio = false;

  /// Beats per bar (4/4).
  static const beatsPerBar = 4;

  Timer? _clock;
  bool _disposed = false;

  /// Timeline and beats from the sheet options (and the analysis when there is audio).
  void retime(ChordsModel m) {
    final s = m.sheet;
    final e = m.current;
    if (s == null) return;
    hasAudio = e != null && m.library.audioPath(e) != null && m.base!.timeline.isNotEmpty;
    if (hasAudio) {
      timeline = [for (final t in m.base!.timeline) TimedChord(start: t.start, end: t.end, chord: t.chord == null ? null : s.map(t.chord!))];
      beats = m.base!.beats;
      duration = max0(e!.duration ?? (timeline.isEmpty ? 0 : timeline.last.end));
    } else {
      final bpm = (m.base!.tempo ?? 90).clamp(40, 220).toDouble();
      final beat = 60 / bpm;
      final chords = s.played.chordSequence;
      timeline = [
        for (var i = 0; i < chords.length; i++) TimedChord(start: i * beatsPerBar * beat, end: (i + 1) * beatsPerBar * beat, chord: chords[i]),
      ];
      duration = timeline.isEmpty ? 0 : timeline.last.end;
      beats = [for (var t = 0.0; t < duration - 1e-6; t += beat) t];
    }
    if (position.value > duration) position.value = 0;
    notifyListeners();
  }

  static double max0(double v) => v < 0 ? 0 : v;

  /// The chord at [t] (index into the timeline), -1 before the first.
  int indexAt(double t) {
    for (var i = 0; i < timeline.length; i++) {
      if (t < timeline[i].end) return t >= timeline[i].start ? i : i - 1;
    }
    return timeline.length - 1;
  }

  /// The beat at [t] (index into beats), -1 before the first.
  int beatAt(double t) {
    var lo = 0, hi = beats.length - 1, found = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (beats[mid] <= t + 1e-6) {
        found = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return found;
  }

  double get beatLength => beats.length >= 2 ? (beats.last - beats.first) / (beats.length - 1) : .5;

  void enginePosition(double t, bool on) {
    if (!hasAudio || _disposed) return;
    position.value = t;
    if (on != playing) {
      playing = on;
      notifyListeners();
    }
  }

  Future<void> _guard(Future<void> Function() f) async {
    try {
      error = null;
      await f();
    } on Object catch (e) {
      error = errorText(e);
      playing = false;
      model.notice(error!);
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> play() async {
    if (playing || duration <= 0) return;
    if (position.value >= duration - .05) position.value = loopA ?? 0;
    if (!hasAudio) {
      playing = true;
      _startClock();
      notifyListeners();
      return;
    }
    loading = true;
    notifyListeners();
    await _guard(() async {
      await model._ensureLoaded();
      await model.engine.speed(speed);
      await model.engine.loop(loopA, loopB);
      await model.engine.seek(position.value);
      await model.engine.play();
      playing = true;
    });
    loading = false;
    if (!_disposed) notifyListeners();
  }

  Future<void> pause() async {
    if (!playing) return;
    playing = false;
    if (!hasAudio) {
      _stopClock();
      notifyListeners();
      return;
    }
    await _guard(() => model.engine.pause());
  }

  Future<void> toggle() => playing ? pause() : play();

  Future<void> seek(double t) async {
    final to = t.clamp(0, duration).toDouble();
    position.value = to;
    if (!hasAudio) {
      if (playing) _startClock();
      return;
    }
    if (model._loaded == model.currentId) await _guard(() => model.engine.seek(to));
  }

  /// ← / →: one chord back or on (to its start).
  Future<void> step(int by) async {
    if (timeline.isEmpty) return;
    final i = indexAt(position.value);
    var target = (i + by).clamp(0, timeline.length - 1);
    // ← inside a chord goes to its start first
    if (by < 0 && i >= 0 && position.value - timeline[i].start > .6) target = i;
    await seek(timeline[target].start);
  }

  Future<void> restart() => seek(loopA ?? 0);

  Future<void> setSpeed(double f) async {
    speed = f;
    if (model.currentId != null) model.library.savePractice(model.currentId!, {'speed': f});
    if (!hasAudio) {
      if (playing) _startClock();
    } else if (model._loaded == model.currentId) {
      await _guard(() => model.engine.speed(f));
    }
    notifyListeners();
  }

  /// A at the current chord's start, then B at the end of the chord being played; a third press clears.
  Future<void> markLoop() async {
    final i = indexAt(position.value).clamp(0, timeline.isEmpty ? 0 : timeline.length - 1);
    if (timeline.isEmpty) return;
    if (loopA == null || loopB != null) {
      loopA = timeline[i].start;
      loopB = null;
    } else {
      final end = timeline[i].end;
      if (end <= loopA! + .1) return;
      loopB = end;
    }
    await _saveLoop();
  }

  Future<void> clearLoop() async {
    loopA = null;
    loopB = null;
    await _saveLoop();
  }

  Future<void> _saveLoop() async {
    if (model.currentId != null) model.library.savePractice(model.currentId!, {'loop': loopA != null && loopB != null ? [loopA, loopB] : null});
    if (hasAudio && model._loaded == model.currentId) {
      await _guard(() => model.engine.loop(loopB == null ? null : loopA, loopB));
    }
    notifyListeners();
  }

  void _startClock() {
    _clock?.cancel();
    _clock = Timer.periodic(const Duration(milliseconds: 30), (_) => _tickClock(const Duration(milliseconds: 30)));
  }

  void _tickClock(Duration d) {
    var t = position.value + d.inMicroseconds / 1e6 * speed;
    if (loopA != null && loopB != null && t >= loopB!) t = loopA!;
    if (t >= duration) {
      t = duration;
      playing = false;
      _stopClock();
      notifyListeners();
    }
    position.value = t;
  }

  void _stopClock() {
    _clock?.cancel();
    _clock = null;
  }

  /// The window hides: playing stops.
  Future<void> hold() => pause();

  @override
  void dispose() {
    _disposed = true;
    _stopClock();
    if (playing && hasAudio) unawaited(model.engine.pause().catchError((_) {}));
    position.dispose();
    super.dispose();
  }
}
