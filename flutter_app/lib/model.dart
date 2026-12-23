// The window's state: the library list, a running import, the open song with its sheet options,
// and the practice player. Pages listen to it; the practice clock has its own notifier so the
// 30 ms position ticks only redraw the practice page.
import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:math' show max, min, pow;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'core_bridge.dart';
import 'labels.dart';
import 'services.dart';
import 'settings_store.dart' show maxCollapsedGroups;

/// Audio the engine reads (the library's supported extensions).
const audioExtensions = supportedAudioExtensions;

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

  /// Listen started from a YouTube link.
  String? url;

  /// Listen: the engine is recording (capture_start answered).
  bool started = false;
  bool get listening => stage == 'capture';
}

/// A snack bar message, optionally with one action (Undo, Listen instead).
class Notice {
  const Notice(this.text, {this.action, this.onAction, this.sticky = false});
  final String text;
  final String? action;
  final VoidCallback? onAction;

  /// Stays until it is closed (an import that failed).
  final bool sticky;
}

/// How the sheet is shown: transposed (the sound moves), a capo ([capo] null: the song's own),
/// Easy (the simplifier picks the capo), Reduce. Kept in the song's practice.json.
class SheetOptions {
  const SheetOptions({this.transpose = 0, this.capo, this.easy = false, this.reduce = false});
  final int transpose;
  final int? capo;
  final bool easy, reduce;

  SheetOptions copyWith({int? transpose, int? capo, bool? easy, bool? reduce}) =>
      SheetOptions(transpose: transpose ?? this.transpose, capo: capo ?? this.capo, easy: easy ?? this.easy, reduce: reduce ?? this.reduce);

  static SheetOptions of(PracticeState s) => SheetOptions(transpose: s.transpose, capo: s.capo, easy: s.easy, reduce: s.reduce);

  PracticeState into(PracticeState s) => s.copyWith(transpose: transpose, capo: capo, clearCapo: capo == null, easy: easy, reduce: reduce);
}

/// The sheet as it is played: the shapes (with their capo) and the key it sounds in.
class SheetResult {
  const SheetResult({required this.played, required this.map});
  final Song played;
  int get capo => played.capo;

  /// The sounding key (the recording's, moved by Transpose).
  MusicalKey? get soundingKey => played.key;

  /// A sounding chord (the recording's timeline) → the shape played.
  final Chord Function(Chord) map;
}

/// [s] played with the capo at [capo]: the shapes move by `s.capo − capo`, the sound stays.
Song withCapo(Song s, int capo) {
  final shift = s.capo - capo;
  if (shift == 0) return s;
  final playedKey = s.key?.transpose(-capo);
  return Song(
    title: s.title,
    artist: s.artist,
    key: s.key,
    capo: capo,
    tempo: s.tempo,
    sections: [for (final x in s.sections) x.transpose(shift, key: playedKey)],
  );
}

/// One solo section as guitar tab for the sheet and the PDF: its time and the tab's lines
/// (high e on top; staves separated by an empty line).
class SoloTab {
  const SoloTab({required this.start, required this.end, required this.lines});
  final double start, end;
  final List<String> lines;
}

/// The melody's solo sections as tab, played the way the sheet is: with its capo and transpose
/// (the sound moves with Transpose like the chords), simplified for beginners when Easy is on.
/// [width] is the longest line in characters.
List<SoloTab> soloTabs(Melody? melody, {required int capo, int transpose = 0, double? easyTempo, List<double> barStarts = const [], int width = 72}) {
  if (melody == null) return const [];
  final out = <SoloTab>[];
  for (final section in melody.soloSections) {
    var notes = melody.notesIn(section);
    if (easyTempo != null && easyTempo > 0) notes = TabMapper.simplify(notes, tempoBpm: easyTempo);
    if (notes.isEmpty) continue;
    final tab = TabMapper.map(notes, capo: capo.clamp(0, 12), transpose: transpose.clamp(-24, 24), dropOutOfRange: true);
    if (tab.isEmpty) continue;
    final lines = ChordPro.tabSection(tab, barStarts: barStarts, maxLineWidth: width.clamp(16, 400)).lines;
    if (lines.isEmpty) continue;
    out.add(SoloTab(start: section.start, end: section.end, lines: [for (final l in lines) l.lyrics]));
  }
  return out;
}

/// A labelled stretch of the timeline: a sheet section ([name]), or detected solo [number] of
/// [solos] (its label is made when it is shown, in the language of the moment).
class TimelineSpan {
  const TimelineSpan(this.start, this.end, this.name, {this.solo = false, this.number = 0, this.solos = 0, this.instrument});
  final double start, end;
  final String name;
  final bool solo;
  final int number, solos;
  final String? instrument;

  String get label {
    if (number == 0) return name;
    final base = solos == 1 ? tr('Solo') : trf('Solo {0}', [number]);
    final inst = instrument;
    if (inst == null || inst.isEmpty) return base;
    return '${instrumentDisplayName(inst)} · $base';
  }
}

/// Human-readable translated name of a timeline instrument id
/// (`all`, `guitar`, `guitar1`, `guitar2`, `guitar3`, `violin`, `saxophone`, `trumpet`, `flute`, `keys`, `bass`, `lead`).
String instrumentDisplayName(String id) => switch (id) {
  'all' => tr('All'),
  'guitar' => tr('Guitar'),
  'guitar1' => tr('Guitar 1'),
  'guitar2' => tr('Guitar 2'),
  'guitar3' => tr('Guitar 3'),
  'violin' => tr('Violin'),
  'saxophone' => tr('Saxophone'),
  'trumpet' => tr('Trumpet'),
  'flute' => tr('Flute'),
  'keys' => tr('Keys'),
  'bass' => tr('Bass'),
  'drums' => tr('Drums'),
  _ => tr('Lead'),
};

/// Whether a timeline instrument id is a 6-string guitar voice (`guitar`, `guitar1`, `guitar2`, `guitar3`).
bool isGuitarInstrument(String id) => id == 'guitar' || id == 'guitar1' || id == 'guitar2' || id == 'guitar3';

SheetResult computeSheet(Song base, SheetOptions o) {
  // the sheet without the recording's timeline (that one sounds; it is mapped below)
  var s = base.copyWith(clearTimeline: true).transpose(o.transpose);
  if (o.reduce) s = s.mapChords((c) => c.reduce());
  final played = o.easy ? Simplifier.simplify(s).song : withCapo(s, (o.capo ?? base.capo).clamp(0, 12));
  final playedKey = played.playedKey;
  Chord map(Chord c) {
    var x = c.transpose(o.transpose);
    if (o.reduce) x = x.reduce();
    return played.capo == 0 ? x : x.transpose(-played.capo, key: playedKey);
  }

  return SheetResult(played: played, map: map);
}

class ChordsModel extends ChangeNotifier {
  ChordsModel(this.services) {
    final s = services.settings.read();
    sort = switch (s['library_sort']) {
      'title' => LibrarySort.titleAsc,
      'lastPlayed' => LibrarySort.lastPlayedDesc,
      _ => LibrarySort.addedDesc,
    };
    filterArtist = s['library_filter_artist'] as String?;
    filterStyle = s['library_filter_style'] as String?;
    filterCategory = s['library_filter_category'] as String?;
    groupBy = LibraryGroupBy.parse(s['library_group']);
    collapsedGroups = [for (final x in s['library_collapsed_groups'] as List) x as String];
    showChordsLane = s['timeline_chords'] != false;
    showSoloLane = s['timeline_solo'] != false;
    showNotationLane = s['timeline_notation'] != false;
    showGriffeLane = s['timeline_griffe'] != false;
    showBassLane = s['timeline_bass'] != false;
    showDrumsLane = s['timeline_drums'] != false;
    showBeatLane = s['timeline_beat'] != false;
    tunerInstrument = TunerInstrument.parse(s['tuner_instrument'] as String?);
    final savedPreset = presetById(s['tuner_preset'] as String?, fallbackInstrument: tunerInstrument);
    tunerPreset = savedPreset.instrument == tunerInstrument ? savedPreset : defaultPresetFor(tunerInstrument);
    final rawA4 = s['tuner_a4_hz'];
    tunerA4Hz = rawA4 is int && rawA4 >= 430 && rawA4 <= 450 ? rawA4 : 440;
    timelineSplit = s['timeline_split'] == true;
    timelineSidebar = s['timeline_sidebar'] != false;
    final rawZoom = (s['timeline_seconds'] as num?)?.toDouble() ?? 8.0;
    timelineSeconds = timelineZooms.contains(rawZoom) ? rawZoom : 8.0;
    final rawOrder = s['timeline_lane_order'];
    if (rawOrder is List) {
      laneOrder = [for (final x in rawOrder) if (x is String && x.isNotEmpty) x];
    }
    showSheetDiagrams = s['sheet_diagrams'] != false;
    showSheetChords = s['sheet_chords'] != false;
    showSheetSolo = s['sheet_solo'] != false;
    chordDiagramMode = switch (s['chord_mode']) {
      'piano' => 'piano',
      'bass' => 'bass',
      _ => 'guitar',
    };
    try {
      library.emptyTrash();
    } on Object {
      // the trash stays until next time
    }
    try {
      rhythms.emptyTrash();
    } on Object {
      // ignore
    }
    _takeAiChoices();
    refresh();
    refreshRhythms();
    // Ask AI's automatic state needs to know whether a helper is ready
    unawaited(refreshAiHelpers());
  }

  final ChordsServices services;
  SongLibrary get library => services.library;
  RhythmLibrary get rhythms => services.rhythms;

  /// Settings › Note names, for parsing pasted sheets and spelling chords.
  NoteNaming get naming => namingOf(services.settings.read()['note_names'] as String?);

  /// Settings › Maximum import length (minutes, default 30, clamped to 15..120).
  int get maxImportMinutes {
    final v = services.settings.read()['max_import_minutes'];
    if (v is int && v >= 1 && v <= 120) return v;
    return defaultMaxImportMinutes;
  }

  /// Settings › Note capture level (`'standard'`, `'high'`, `'max'`, default `'max'`).
  String get noteCapture {
    final v = services.settings.read()['note_capture'];
    if (v is String && noteCaptureLevels.contains(v)) return v;
    return 'max';
  }

  /// Settings › Maximum import length in seconds.
  int get maxImportSeconds => maxImportMinutes * 60;

  // --- the list -----------------------------------------------------------------------------
  List<LibraryEntry> entries = [];
  String query = '';
  late LibrarySort sort;
  String? tag;
  SourceKind? source;
  bool favourites = false;
  int diskUsage = 0;
  Set<String> allTags = {};

  /// The kinds of song in the library (its filter chips show only these).
  Set<SourceKind> allKinds = {};
  bool hasFavourites = false;

  /// The Library's drop-downs (null = All): an artist and a style in lower case, a category id.
  String? filterArtist, filterStyle, filterCategory;

  /// Library › Group by.
  LibraryGroupBy groupBy = LibraryGroupBy.none;

  /// Collapsed group cards ([LibraryGroup.collapseKey]), oldest first, at most [maxCollapsedGroups].
  List<String> collapsedGroups = [];

  /// The library's categories in their order (`categories.json`).
  List<LibraryCategory> categories = const [];

  /// The values the drop-downs offer (whole library, with song counts).
  List<FacetValue> artistValues = const [], styleValues = const [], categoryValues = const [];

  /// [entries] in [groupBy] groups (one group of all when not grouped).
  List<LibraryGroup> groups = const [];

  /// [categories] by id.
  Map<String, LibraryCategory> _categoryIndex = const {};

  /// A category by id, or null.
  LibraryCategory? categoryById(String id) => _categoryIndex[id];

  /// [artistValues] and [styleValues] by key.
  Map<String, FacetValue> _artistIndex = const {}, _styleIndex = const {};

  /// The Artist drop-down's value with [key], or null.
  FacetValue? artistFacet(String key) => _artistIndex[key];

  /// The Style drop-down's value with [key], or null.
  FacetValue? styleFacet(String key) => _styleIndex[key];

  /// Every song of the library as last read ([refresh]); the search, filters, sort and groups
  /// are made from it in memory ([_applyView]), without reading the disk again.
  List<LibraryEntry> _all = const [];

  /// Reads the library again (after a change to it, or one from outside: the CLI, the Python
  /// app): one pass over the song folders, then the view in memory.
  void refresh() {
    _listEpoch++;
    try {
      final all = library.list();
      final cats = library.categories();
      _all = all;
      categories = cats;
      _categoryIndex = {for (final c in cats) c.id: c};
    } on Object {
      // a failed read (a folder removed meanwhile …) keeps the list as it was, and with it the
      // remembered filters; the next refresh reads it again
    }
    try {
      diskUsage = library.totalSizeBytes(ids: [for (final e in _all) e.id]);
    } on Object {
      // the last disk usage stays
    }
    _applyView();
  }

  /// Counts the changes to [_all] (a read or a cached entry): a deferred [_cacheEntry] of an
  /// older snapshot is dropped when the list changed since.
  int _listEpoch = 0;

  /// The song [e] changed on disk (its entry as written): the in-memory list takes it without
  /// reading the library again. A song the list doesn't have means the list is old (added from
  /// outside): the library is read again.
  void _cacheEntry(LibraryEntry? e) {
    if (e == null) return;
    final i = _all.indexWhere((x) => x.id == e.id);
    if (i < 0) {
      refresh();
      return;
    }
    _listEpoch++;
    _all = [..._all]..[i] = e;
    _applyView();
  }

  /// How long after a read from outside ([refreshFromOutside]) the next waits.
  @visibleForTesting
  static Duration outsideRefreshGap = const Duration(seconds: 1);
  Timer? _outsideCooling;
  bool _outsidePending = false;

  /// The window came back (focus, shown again): songs changed meanwhile from outside (the CLI,
  /// the Python app) are read again. At most once per [outsideRefreshGap] (a focus that comes
  /// and goes reads once more at the end), and not while an import runs (it reads the library
  /// when it ends).
  void refreshFromOutside() {
    if (_disposed) return;
    if (_outsideCooling?.isActive == true) {
      _outsidePending = true;
      return;
    }
    _outsidePending = false;
    if (!busy) {
      // a choice changed in Maprisma Settings meanwhile shows now
      _takeAiChoices();
      refresh();
    }
    _outsideCooling = Timer(outsideRefreshGap, () {
      if (_outsidePending) refreshFromOutside();
    });
  }

  /// The view from [_all]: the facets, the search, filters, sort and groups (no disk access).
  void _applyView() {
    try {
      final all = _all;
      // a tag nobody has any more stops filtering first
      allTags = {for (final e in all) ...e.tags};
      allKinds = {for (final e in all) e.source.kind};
      hasFavourites = all.any((e) => e.favourite);
      if (tag != null && !allTags.contains(tag)) tag = null;
      final facets = libraryFacets(all, categories);
      artistValues = facets.artists;
      styleValues = facets.styles;
      categoryValues = facets.categories;
      _artistIndex = {for (final f in artistValues) f.key: f};
      _styleIndex = {for (final f in styleValues) f.key: f};
      // a drop-down value no song has any more is cleared (and forgotten)
      if (filterArtist != null && !_artistIndex.containsKey(filterArtist)) _setFilterValue('library_filter_artist', null);
      if (filterStyle != null && !_styleIndex.containsKey(filterStyle)) _setFilterValue('library_filter_style', null);
      if (filterCategory != null && !categoryValues.any((f) => f.key == filterCategory)) _setFilterValue('library_filter_category', null);
      final importing = job?.entryId;
      entries = [
        for (final e in SongLibrary.queryEntries(
          all,
          search: query,
          sort: sort,
          tag: tag,
          source: source,
          favouriteOnly: favourites,
          artist: filterArtist,
          style: filterStyle,
          category: filterCategory,
        ))
          if (e.id != importing) e,
      ];
      _group();
    } on Object {
      entries = [];
      groups = const [];
      allKinds = {};
      hasFavourites = false;
    }
    notifyListeners();
  }

  /// [entries] in groups: style groups sort by their shown (translated) name, artist groups by
  /// the artist as written.
  void _group() {
    groups = groupEntries(
      entries,
      groupBy,
      categories: categories,
      sortName: groupBy == LibraryGroupBy.style ? (g) => styleLabel(g.name) : null,
    );
  }

  /// The interface language changed: style groups take their new A–Z order.
  void languageChanged() {
    if (groupBy != LibraryGroupBy.style) return;
    _group();
    notifyListeners();
  }

  void _setFilterValue(String key, String? value) {
    switch (key) {
      case 'library_filter_artist':
        filterArtist = value;
      case 'library_filter_style':
        filterStyle = value;
      case 'library_filter_category':
        filterCategory = value;
    }
    _save(key, value);
  }

  /// The Artist drop-down: an artist key ([artistKey]) or null for All.
  void setArtistFilter(String? key) {
    _setFilterValue('library_filter_artist', key);
    _applyView();
  }

  /// The Style drop-down: a style key ([styleKey]) or null for All.
  void setStyleFilter(String? key) {
    _setFilterValue('library_filter_style', key);
    _applyView();
  }

  /// The Category drop-down: a category id or null for All.
  void setCategoryFilter(String? id) {
    _setFilterValue('library_filter_category', id);
    _applyView();
  }

  void setGroupBy(LibraryGroupBy by) {
    groupBy = by;
    _save('library_group', by.name);
    _applyView();
  }

  bool isCollapsed(LibraryGroup g) => collapsedGroups.contains(g.collapseKey);

  /// Collapses or opens a group card; remembered per group kind and name (the oldest are
  /// forgotten beyond [maxCollapsedGroups]).
  void toggleGroup(LibraryGroup g) {
    final key = g.collapseKey;
    final next = [...collapsedGroups];
    if (!next.remove(key)) next.add(key);
    while (next.length > maxCollapsedGroups) {
      next.removeAt(0);
    }
    collapsedGroups = next;
    // a very long artist or style is folded for this session only (the setting keeps 300 characters)
    _save('library_collapsed_groups', [for (final k in next) if (k.length <= 300) k]);
    notifyListeners();
  }

  void setQuery(String q) {
    query = q;
    _applyView();
  }

  void setSort(LibrarySort s) {
    sort = s;
    _save('library_sort', switch (s) {
      LibrarySort.titleAsc || LibrarySort.titleDesc => 'title',
      LibrarySort.lastPlayedDesc => 'lastPlayed',
      _ => 'added',
    });
    _applyView();
  }

  void setFilter({String? tag, SourceKind? source, bool? favourites, bool clearTag = false, bool clearSource = false}) {
    if (clearTag) this.tag = null;
    if (clearSource) this.source = null;
    this.tag = tag ?? this.tag;
    this.source = source ?? this.source;
    this.favourites = favourites ?? this.favourites;
    _applyView();
  }

  // --- notices --------------------------------------------------------------------------------
  final _notices = StreamController<Notice>.broadcast();
  Stream<Notice> get notices => _notices.stream;
  /// A setting the model saved itself (Practice and Sheet toggles, the zoom, the token hint's
  /// "Don't show again"): the window reads its settings again, so Settings shows what is saved.
  void Function(String key)? onSettingSaved;

  /// Saves [key]; false when it cannot be saved (the value then holds for this session).
  bool _save(String key, Object? value) {
    try {
      services.settings.set(key, value);
    } on Object {
      return false;
    }
    onSettingSaved?.call(key);
    return true;
  }

  /// [key] saved (also from a page without the model's setters, the Timeline's tooltips).
  bool saveSetting(String key, Object? value) => _save(key, value);

  void notice(String text, {String? action, VoidCallback? onAction, bool sticky = false}) {
    if (!_notices.isClosed) _notices.add(Notice(text, action: action, onAction: onAction, sticky: sticky));
  }

  /// The window is hidden (Esc, Ctrl+W, the close button while an import runs, the bar's
  /// toggle): an import that ends tells the desktop, as nobody sees the in-window notice.
  bool windowHidden = false;

  void _tellHidden(String summary, String body) {
    if (!windowHidden || _disposed) return;
    unawaited(services.notify(summary, body).catchError((Object _) => false));
  }

  /// An import that failed: the notice stays until closed, and the desktop hears of it while
  /// the window is hidden.
  void _importFailed(String label, Object e) {
    final why = errorText(e);
    // too long: the way out is Settings › Maximum import length
    final long = _tooLong(e);
    notice(why, action: long ? tr('Open Settings') : null, onAction: long ? () => onOpenPage?.call('settings') : null, sticky: true);
    _tellHidden(trf('“{0}” could not be imported', [label]), why);
  }

  /// Something asks the window to open a page (after an import: the sheet).
  void Function(String page)? onOpenPage;

  // --- the engine -------------------------------------------------------------------------------
  EngineBackend? _engine;
  StreamSubscription<EngineEvent>? _engineEvents;

  EngineBackend get engine {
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
      case ProgressEvent(:final stage, :final fraction):
        final j = job;
        // an AI song look-up is no engine job: a background engine task's progress (melody, a
        // decode for the open song) never turns it into one (its Cancel, Ask AI's switch and the
        // busy state all key on stage 'ai')
        if (j != null && !j.cancelled && !j.listening && j.stage != 'ai') {
          j.stage = stage.name;
          j.fraction = fraction;
          notifyListeners();
        }
      case PositionEvent(:final t, :final playing):
        // only for the song the engine holds (a report of the song before may still arrive)
        if (_loaded == currentId) practice?.enginePosition(t, playing);
      case CaptureEvent(:final seconds, :final level, :final silent):
        final j = job;
        if (j != null && j.listening && !j.cancelled) {
          j.seconds = seconds;
          j.level = level;
          j.silent = silent;
          notifyListeners();
        }
      case CaptureStoppedEvent():
        if (job?.listening == true) unawaited(stopListening());
      case TunerEvent():
        if (tunerListening && !tunerStopping) {
          tunerEvent = e;
          if (tunerSuppressMic) {
            _tunerStabilizer.reset();
          } else {
            _tunerStabilizer.update(
              hz: e.voiced ? e.hz : null,
              rms: e.rms,
              clarity: e.clarity,
              preset: tunerPreset,
              a4Hz: tunerA4Hz.toDouble(),
              chromatic: tunerChromatic,
              lockedIndex: tunerLockedString,
            );
          }
          notifyListeners();
        }
      case TunerStoppedEvent():
        // the engine closed the microphone by itself: nothing left to stop
        _tunerMayRun = false;
        _tunerMicConfirmedClosed();
        if (tunerListening) {
          tunerListening = false;
          tunerEvent = null;
          _tunerStabilizer.reset();
          tunerError = tr('Microphone stopped responding.');
          notifyListeners();
        }
      case RhythmTickEvent():
        _onRhythmTick(e);
      case RhythmStoppedEvent():
        _onRhythmStopped(e);
      case EngineExitedEvent():
        // nothing to tell the engine: it is gone (a request would start a new one); sent only by
        // EngineClient once the process has exited (its exit code is known), never synthesized here
        _loaded = null;
        practice?.enginePosition(practice!.position.value, false);
        // the microphone went with the engine: a later stop must not start a new engine
        _tunerMayRun = false;
        _tunerMicConfirmedClosed();
        if (tunerListening || tunerBusy || tunerPlayingString != null) {
          _tunerSessionSeq++;
          tunerListening = false;
          // a stop still on its way clears the rest itself (and keeps a new start out until then)
          tunerBusy = tunerStopping;
          tunerEvent = null;
          _tunerStabilizer.reset();
          tunerPlayingString = null;
          _tunerToneTimer?.cancel();
          _tunerToneTimer = null;
          notifyListeners();
        }
        if (rhythmPlaying || rhythmBusy) {
          rhythmPlaying = false;
          rhythmBusy = false;
          rhythmTick.value = null;
          notifyListeners();
        }
        final j = job;
        if (j != null && j.listening && !j.cancelled) {
          j.cancelled = true;
          _discard(j.entryId);
          _endJob();
          notice(tr('The audio engine stopped.'));
        }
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

  /// An entry that was being imported, gone for good (not into the trash).
  void _discard(String? id) {
    if (id == null) return;
    try {
      library.delete(id);
      library.purgeFromTrash(id);
    } on Object {
      // nothing there
    }
  }

  Future<void> cancelImport() async {
    final j = job;
    if (j == null || j.cancelled) return;
    j.cancelled = true;
    if (j.stage == 'ai') {
      services.ai.cancel();
    } else {
      try {
        await (j.listening ? engine.captureCancel() : engine.cancel());
      } on Object {
        // the import ends anyway
      }
    }
    _discard(j.entryId);
    _endJob();
    notice(tr('Import cancelled.'));
  }

  /// A dropped or chosen file: audio is imported, a chord sheet opened as text.
  Future<void> importFile(String path, {bool? keepAudio}) async {
    // dart:io cuts a path at a NUL: such a path is refused, never opened shortened
    if (path.contains('\x00')) {
      notice(tr('That file can’t be opened from here.'));
      return;
    }
    final ext = p.extension(path).toLowerCase();
    if (sheetExtensions.contains(ext)) {
      String text;
      try {
        // a regular file (a FIFO never blocks the window), 1 MiB at most
        final bytes = readRegularBytes(path, maxBytes: 1024 * 1024, follow: true);
        if (bytes == null) throw const FileSystemException('not a readable chord sheet');
        text = utf8.decode(bytes);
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
    try {
      await _stopMelody();
      if (j.cancelled) return;
      final keep = keepAudio ?? services.settings.read()['keep_audio'] != false;
      // a big file's copy streams on (the window keeps painting) and stops at Cancel; a small one
      // is copied at once. A failed copy leaves no song folder behind (the core removes it)
      final source = SongSource(kind: SourceKind.file, originalPath: path);
      var entry = keep && _bigFile(path)
          ? await library.addAsync(
              title: p.basenameWithoutExtension(path),
              source: source,
              audioSourcePath: path,
              keepAudio: keep,
              maxImportMinutes: maxImportMinutes,
              isCancelled: () => j.cancelled,
            )
          : library.add(
              title: p.basenameWithoutExtension(path),
              source: source,
              audioSourcePath: keep ? path : null,
              keepAudio: keep,
              maxImportMinutes: maxImportMinutes,
            );
      if (j.cancelled) {
        _discard(entry.id);
        return;
      }
      j.entryId = entry.id;
      final audio = library.audioFilePath(entry.id) ?? path;
      final loaded = await engine.loadFile(audio, destDir: library.entryDir(entry.id), maxSeconds: maxImportSeconds);
      if (j.cancelled) return;
      _loaded = entry.id;
      if (entry.hasAudio) entry = library.attachAudioFile(entry.id, entry.audioFile!, durationSeconds: loaded.duration);
      // the file's genre tag as the song's style (a known genre as a built-in style)
      final style = styleFromGenre(loaded.genre);
      if (style != null && entry.style == null) {
        try {
          entry = library.setStyle(entry.id, style);
        } on LibraryError {
          // no style then
        }
      }
      await _analyse(j, entry);
    } on Object catch (e) {
      if (j.cancelled) return;
      _discard(j.entryId);
      _endJob();
      _importFailed(j.label, e);
    }
  }

  /// Larger than this, the audio copy runs asynchronously (a few MB copy in a blink).
  static const asyncCopyBytes = 16 * 1024 * 1024;

  static bool _bigFile(String path) {
    try {
      return File(path).lengthSync() > asyncCopyBytes;
    } on Object {
      return false;
    }
  }

  /// Audio the engine wrote into the entry's folder, recorded in entry.json.
  LibraryEntry _adopt(LibraryEntry entry, EngineLoadResult loaded) {
    final dir = library.entryDir(entry.id);
    if (loaded.audioPath.isEmpty || p.dirname(loaded.audioPath) != dir || !File(loaded.audioPath).existsSync()) return entry;
    try {
      return library.attachAudioFile(entry.id, p.basename(loaded.audioPath), durationSeconds: loaded.duration);
    } on LibraryError {
      return entry;
    }
  }

  /// A YouTube link: one already in the library opens; else it is downloaded and analysed.
  Future<void> importUrl(String url, {String? fallbackTitle, String? fallbackArtist}) async {
    final normalized = normalizeYouTubeUrl(url);
    if (normalized == null) {
      notice(tr('Could not import this YouTube link: it has no valid video ID. Copy the link of a single video.'));
      return;
    }
    final existing = library.findByYouTubeUrl(normalized);
    if (existing != null) {
      await open(existing.id);
      notice(tr('This video is already in your library.'));
      onOpenPage?.call('sheet');
      return;
    }
    final j = ImportJob(normalized, stage: 'download');
    if (!_startJob(j)) return;
    try {
      await _stopMelody();
      if (j.cancelled) return;
      final cleanArtist = (fallbackArtist ?? '').trim();
      final initialTitle = (fallbackTitle ?? '').trim().isNotEmpty ? fallbackTitle!.trim() : tr('YouTube song');
      var entry = library.add(
        title: initialTitle,
        artist: cleanArtist,
        source: SongSource(kind: SourceKind.youtube, url: normalized),
      );
      j.entryId = entry.id;
      final loaded = await engine.loadUrl(normalized, destDir: library.entryDir(entry.id), maxSeconds: maxImportSeconds);
      if (j.cancelled) return;
      _loaded = entry.id;
      final title = loaded.title;
      if (title != null && title.trim().isNotEmpty) {
        entry = library.rename(entry.id, title: title.trim(), artist: cleanArtist.isNotEmpty ? cleanArtist : null);
      }
      entry = _adopt(entry, loaded);
      await _analyse(j, entry);
    } on Object catch (e) {
      if (j.cancelled) return;
      _discard(j.entryId);
      _endJob();
      if (e is EngineError && e.code == 'youtube_unavailable') {
        // play it in the browser and record what the desktop plays
        notice(e.message.isEmpty ? errorText(e) : '${errorText(e)} ${e.message}', action: tr('Listen instead'), onAction: () => unawaited(listenInstead(normalized)), sticky: true);
        _tellHidden(trf('“{0}” could not be imported', [normalized]), errorText(e));
      } else {
        _importFailed(normalized, e);
      }
    }
  }

  /// The YouTube link opens in the browser (desktop portal) and Listen starts.
  Future<void> listenInstead(String url) async {
    if (busy) {
      notice(tr('An import is running; wait for it or cancel it.'));
      return;
    }
    final opened = await services.openUri(url);
    if (!opened) notice(tr('The browser could not be opened. Start the song yourself.'));
    await startListening(url: url);
  }

  /// Listen: the desktop's sound is recorded until Stop (or silence after the song).
  Future<void> startListening({String? url}) async {
    // a video already in the library (downloaded or recorded) opens instead
    final existing = url == null ? null : library.findByYouTubeUrl(url);
    if (existing != null) {
      await open(existing.id);
      notice(tr('This video is already in your library.'));
      onOpenPage?.call('sheet');
      return;
    }
    final j = ImportJob(url ?? tr('Desktop sound'), stage: 'capture')..url = url;
    if (!_startJob(j)) return;
    try {
      final entry = library.add(
        title: url != null ? tr('YouTube song') : trf('Recorded {0}', [_stamp(DateTime.now())]),
        source: SongSource(kind: SourceKind.capture, url: url),
      );
      j.entryId = entry.id;
      final p = practice, wasPlaying = p?.playing ?? false;
      await p?.pause();
      // cancelled, or the engine gone, while the practice paused: nothing to start
      if (j.cancelled) return;
      if (wasPlaying && p?.error != null) {
        // the pause failed (the engine died; that was already said): don't record on it
        j.cancelled = true;
        _discard(j.entryId);
        _endJob();
        return;
      }
      await engine.captureStart(destDir: library.entryDir(entry.id), maxSeconds: maxImportSeconds, stopOnSilence: true);
      if (j.cancelled) {
        // Cancel came while the recording was starting: make sure it stops
        await engine.captureCancel().catchError((_) {});
        return;
      }
      j.started = true;
      notifyListeners();
    } on Object catch (e) {
      if (j.cancelled) return;
      _discard(j.entryId);
      _endJob();
      notice(errorText(e));
    }
  }

  bool _stopping = false;

  /// Stop: the recording is saved and analysed like any import.
  Future<void> stopListening() async {
    final j = job;
    // Stop before the recording has started does nothing (the button waits for it too)
    if (j == null || !j.listening || !j.started || _stopping || j.entryId == null) return;
    _stopping = true;
    j.stage = 'decode';
    j.fraction = null;
    notifyListeners();
    final id = j.entryId!;
    try {
      await _stopMelody();
      if (j.cancelled) return;
      final loaded = await engine.captureStop();
      if (j.cancelled) return;
      _loaded = id;
      final now = library.get(id);
      if (now == null) throw LibraryError('gone', tr('The recording’s library entry is gone.'));
      final entry = _adopt(now, loaded);
      await _analyse(j, entry);
    } on Object catch (e) {
      if (j.cancelled) return;
      // the stop timed out (or the engine ended) after the recording was written: it stays
      if (e is EngineError && (e.code == 'timeout' || e.code == 'process_exited') && _keepRecording(id)) {
        _endJob();
        final why = '${errorText(e)} ${tr('The song stays in your library without chords.')}';
        notice(why, action: tr('Find the chords again'), onAction: () => unawaited(reanalyse(id)), sticky: true);
        _tellHidden(trf('“{0}” could not be imported', [j.label]), why);
        return;
      }
      _discard(id);
      _endJob();
      _importFailed(j.label, e);
    } finally {
      _stopping = false;
    }
  }

  /// The engine's recording (`audio.wav` in the song's folder) is there: the entry keeps it.
  bool _keepRecording(String id) {
    try {
      final f = p.join(library.entryDir(id), 'audio.wav');
      if (FileSystemEntity.typeSync(f, followLinks: false) != FileSystemEntityType.file || File(f).lengthSync() == 0) return false;
      library.attachAudioFile(id, 'audio.wav');
      return true;
    } on Object {
      return false;
    }
  }

  static String _stamp(DateTime t) => '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  /// The audio is in the library: the chords are found. A failed or timed-out analysis keeps the
  /// song (without chords) with "Find the chords again" instead of deleting the import.
  Future<void> _analyse(ImportJob j, LibraryEntry entry) async {
    j.stage = 'analyse';
    j.fraction = null;
    notifyListeners();
    final AnalysisResult a;
    try {
      a = await engine.analyse(capture: noteCapture);
    } on Object catch (e) {
      if (j.cancelled) return;
      _endJob();
      final id = entry.id;
      final why = '${errorText(e)} ${tr('The song stays in your library without chords.')}';
      notice(why, action: tr('Find the chords again'), onAction: () => unawaited(reanalyse(id)), sticky: true);
      _tellHidden(trf('“{0}” could not be imported', [entry.title]), why);
      return;
    }
    if (j.cancelled) return;
    library.writeAnalysis(entry.id, a);
    final now = library.get(entry.id) ?? entry;
    library.writeSong(entry.id, _fromAnalysis(a, now));
    _endJob();
    await open(entry.id);
    onOpenPage?.call('sheet');
    _tellHidden(trf('“{0}” is ready', [now.title]), tr('The chords are found. Open Maprisma Chords to practise.'));
  }

  /// The song is longer than Settings › Maximum import length (the engine's code).
  static bool _tooLong(Object e) => e is EngineError && e.code == 'too_long';

  static Song _fromAnalysis(AnalysisResult a, LibraryEntry e) =>
      Simplifier.fromTimeline(
        a.chords,
        a.beats,
        downbeats: a.downbeats,
        beatsPerBar: a.effectiveTimeSignature.beatsPerBar,
        title: e.title,
        artist: e.artist,
        key: a.key?.key ?? e.key,
        tempo: a.tempoBpm > 0 ? a.tempoBpm : null,
      ).copyWith(timeSignature: a.timeSignature);

  /// The song's sheet was changed by hand since the detection made it (words, or other chords):
  /// "Find the chords again" asks before it replaces it.
  bool sheetEdited(String id) {
    try {
      final saved = library.readSong(id);
      if (saved == null) return false;
      final a = library.readAnalysis(id);
      // a kept import whose analysis failed has no detection to compare with: any chord, word
      // or comment on its sheet was put there by hand
      if (a == null) {
        return saved.allChords.isNotEmpty ||
            saved.sections.any((x) => x.lines.any((l) => l.lyrics.trim().isNotEmpty || (l.comment?.trim().isNotEmpty ?? false)));
      }
      return !_untouched(saved, a) && !_untouchedMain(saved, a);
    } on Object {
      return false;
    }
  }

  /// [saved] is the sheet made from the main chords only (Main chords only on).
  static bool _untouchedMain(Song saved, AnalysisResult a) {
    if (songHasLyrics(saved)) return false;
    final tempo = a.tempoBpm > 0 ? a.tempoBpm : null;
    final main = Simplifier.cleanTimeline(a.chords, barSeconds: Simplifier.barSeconds(a.beats, tempo: a.tempoBpm), key: a.key?.key);
    return listEquals(saved.allChords, Simplifier.fromTimeline(main, a.beats, downbeats: a.downbeats, tempo: tempo).allChords);
  }

  /// The kept audio's size (Remove audio frees it).
  int audioBytes(String id) {
    try {
      final path = library.audioFilePath(id);
      return path == null ? 0 : File(path).lengthSync();
    } on Object {
      return 0;
    }
  }

  /// Again from the kept audio (or the YouTube link). [replaceSheet] null: a sheet with words
  /// keeps them; true: a new sheet from the detection; false: the sheet stays as it is (only the
  /// timing, key and solos are new).
  Future<void> reanalyse(String id, {bool? replaceSheet}) async {
    final entry = library.get(id);
    if (entry == null) {
      refresh();
      return;
    }
    final j = ImportJob(entry.title);
    if (!_startJob(j)) return;
    try {
      await _stopMelody();
      if (j.cancelled) return;
      _melodyTried.remove(id);
      final old = library.readSong(id);
      await library.reanalyse(
        id,
        engine,
        updateSheet: replaceSheet ?? (old == null || !songHasLyrics(old)),
        // a song already in the library: its own length, also beyond today's import limit
        maxSeconds: engineMaxSeconds(entry, maxImportMinutes),
        capture: noteCapture,
        // a Cancel (or the window closed) between the load and the analysis: nothing is analysed
        // or written (the engine has no job to stop yet)
        isCancelled: () => j.cancelled || _disposed,
      );
      if (j.cancelled) return;
      _loaded = id;
      _endJob();
      refresh();
      if (currentId == id) await open(id);
      notice(tr('Song reanalysed.'));
      _tellHidden(trf('“{0}” is ready', [entry.title]), tr('The chords are found. Open Maprisma Chords to practise.'));
    } on Object catch (e) {
      if (j.cancelled) return;
      _endJob();
      final why = e is LibraryError && e.code == 'no_audio' ? tr('There is no audio kept for this song.') : errorText(e);
      notice(why, sticky: true);
      _tellHidden(trf('“{0}” could not be imported', [entry.title]), why);
    }
  }

  /// Pasted text: a chord sheet becomes a library entry and opens in the editor. Chord names
  /// are read in Settings › Note names (German: B = B flat, H = B).
  Future<bool> importText(String text, {String title = ''}) async {
    if (text.length > 1024 * 1024) {
      notice(tr('That text is too long for a chord sheet.'));
      return false;
    }
    final song = parseSheet(text, naming: naming);
    if (song.distinctChords.isEmpty) {
      notice(tr('That text has no chords in it.'));
      return false;
    }
    final name = song.title.isNotEmpty ? song.title : (title.isNotEmpty ? title : tr('Pasted song'));
    final entry = library.add(
      title: name,
      artist: song.artist,
      source: SongSource(kind: SourceKind.paste),
      song: song.copyWith(title: name),
    );
    refresh();
    await open(entry.id);
    // through setEditing, so an open Sheet page starts its editor for this song
    setEditing(true);
    onOpenPage?.call('sheet');
    return true;
  }

  /// "Title – Artist" (or "Title - Artist") in two.
  static (String, String) splitRequest(String request) {
    final m = RegExp(r'^(.*?)\s+[–—-]\s+(.*)$').firstMatch(request.trim());
    return m == null ? (request.trim(), '') : (m[1]!.trim(), m[2]!.trim());
  }

  /// Ask AI for a song: chords and structure only (no lyrics), as a library entry. YouTube is
  /// not searched here (only on the sheet card's "Search YouTube" click).
  /// [shown]: the helper the clicked page's destination notice rendered ([aiHelperShown] taken
  /// in that page's build); without it, the model's current one.
  Future<void> askAiForSong(String request, {ShownHelper? shown}) async {
    final words = request.trim();
    if (words.isEmpty || busy) {
      if (busy) notice(tr('An import is running; wait for it or cancel it.'));
      return;
    }
    if (_aiTaken()) return;
    // the helper the window showed at the click, bound before the first await: a question goes
    // only to it (a helper check finishing between the page's last frame, the click and the
    // Ask sends nothing: [HelperChanged]; also while the first check is still running)
    final bound = shown ?? aiHelperShown;
    // the job runs from the click on: Cancel reaches the helper check too, a second click waits
    final j = ImportJob(words, stage: 'ai');
    if (!_startJob(j)) return;
    if (_aiUnknown) await _aiCheck();
    // closed or cancelled meanwhile (cancelImport ended the job)
    if (_disposed || j.cancelled || !identical(job, j)) return;
    if (_aiOff()) {
      _endJob();
      return;
    }
    final (title, artist) = splitRequest(words);
    // YouTube is searched only on a click on "Search YouTube" (the sheet's card), never
    // by itself: the request goes to the helper the user chose, not to YouTube too.
    try {
      final result = await services.ai.lookupSong(title: title, artist: artist, shown: bound);
      if (_disposed || j.cancelled || !identical(job, j)) return;
      final song = result.toSong(title: title, artist: artist);
      final entry = library.add(
        title: title,
        artist: artist,
        source: SongSource(kind: SourceKind.ai),
        song: song,
        style: result.style,
      );
      _endJob();
      _tellHidden(trf('“{0}” is ready', [entry.title]), tr('The chords are found. Open Maprisma Chords to practise.'));
      await open(entry.id);
      onOpenPage?.call('sheet');
    } on Object catch (e) {
      if (j.cancelled || _disposed) return;
      _endJob();
      // the helpers changed since the window's check: nothing was sent, the banner follows
      if (e is HelperChanged || e is HelperUnavailable) unawaited(refreshAiHelpers());
      // as a failed import: the notice stays, the desktop hears of it while hidden
      _importFailed(words, e);
    }
  }

  // --- suggested videos / streams to import for AI song lookups ---------------------------------
  List<YouTubeVideo> suggestedVideos = const [];
  String? suggestedVideosQuery;
  String? suggestedVideosForId;
  String? videoSearchError;
  String? importingVideoId;
  bool searchingVideos = false;
  int _videoSearchSeq = 0;
  final Map<String, List<YouTubeVideo>> _videoCache = {};

  void _resetVideoSearch() {
    _videoSearchSeq++;
    suggestedVideos = const [];
    suggestedVideosQuery = null;
    suggestedVideosForId = null;
    videoSearchError = null;
    searchingVideos = false;
  }

  /// Searches YouTube via the pure-Rust engine for real videos/streams matching [query].
  Future<void> searchVideosForSong(String query, {String? forSongId, bool force = false}) async {
    final q = query.trim();
    if (q.isEmpty) return;
    final seq = ++_videoSearchSeq;
    final cacheKey = q.toLowerCase();
    suggestedVideosQuery = q;
    suggestedVideosForId = forSongId;
    videoSearchError = null;
    if (!force && _videoCache.containsKey(cacheKey)) {
      suggestedVideos = _videoCache[cacheKey]!;
      searchingVideos = false;
      notifyListeners();
      return;
    }
    suggestedVideos = const [];
    searchingVideos = true;
    notifyListeners();
    try {
      final videos = await engine.searchYouTube(q, limit: 6, maxSeconds: maxImportSeconds);
      if (_disposed || seq != _videoSearchSeq) return;
      _videoCache[cacheKey] = videos;
      suggestedVideos = videos;
    } on Object {
      if (_disposed || seq != _videoSearchSeq) return;
      suggestedVideos = const [];
      videoSearchError = tr('Couldn’t reach YouTube. Check your connection and try again.');
    } finally {
      if (!_disposed && seq == _videoSearchSeq) {
        searchingVideos = false;
        notifyListeners();
      }
    }
  }

  /// Imports (or opens if already in the library) a suggested YouTube video/stream.
  Future<void> importSuggestedVideo(YouTubeVideo video) async {
    final existing = library.findByYouTubeUrl(video.url);
    if (existing != null) {
      await open(existing.id);
      onOpenPage?.call('sheet');
      return;
    }
    if (busy) return;
    importingVideoId = video.id;
    notifyListeners();
    try {
      await importUrl(video.url, fallbackTitle: video.title, fallbackArtist: video.channel);
    } finally {
      if (!_disposed) {
        importingVideoId = null;
        notifyListeners();
      }
    }
  }

  // --- entries ----------------------------------------------------------------------------------
  void rename(String id, String title, String artist) {
    try {
      library.rename(id, title: title.trim(), artist: artist.trim());
      final s = library.readSong(id);
      if (s != null) library.writeSong(id, s.copyWith(title: title.trim(), artist: artist.trim()));
    } on Object catch (e) {
      notice(errorText(e));
    }
    if (currentId == id) _reloadCurrent();
    refresh();
  }

  void setTags(String id, List<String> tags) {
    try {
      library.setTags(id, [
        for (final t in tags)
          if (t.trim().isNotEmpty) t.trim(),
      ]);
    } on Object catch (e) {
      notice(errorText(e));
    }
    refresh();
  }

  void toggleFavourite(String id) {
    try {
      library.toggleFavourite(id);
    } on Object {
      // gone from outside: the list shows it
    }
    refresh();
  }

  /// Style…: a built-in key, an own text, or null for none.
  void setStyle(String id, String? style) {
    try {
      library.setStyle(id, style);
    } on Object catch (e) {
      notice(errorText(e));
    }
    if (currentId == id) _reloadCurrent();
    refresh();
  }

  /// Categories…: the song's category ids.
  void setCategories(String id, List<String> ids) {
    try {
      library.setCategories(id, ids);
    } on Object catch (e) {
      notice(errorText(e));
    }
    if (currentId == id) _reloadCurrent();
    refresh();
  }

  /// A new category, or null (with a notice) when it can't be made.
  LibraryCategory? addCategory(String name, {String? color}) {
    try {
      final c = library.addCategory(name, color: color);
      refresh();
      return c;
    } on Object catch (e) {
      notice(errorText(e));
      return null;
    }
  }

  bool renameCategory(String id, String name) => _categoryChange(() => library.renameCategory(id, name));

  bool setCategoryColor(String id, String? color) => _categoryChange(() => library.setCategoryColor(id, color));

  bool moveCategory(String id, int delta) => _categoryChange(() => library.moveCategory(id, delta));

  /// Deletes a category (off every song); returns how many songs lost it, or null.
  int? deleteCategory(String id) {
    int? count;
    _categoryChange(() => count = library.deleteCategory(id));
    if (currentId != null) _reloadCurrent();
    return count;
  }

  /// How many songs are in the category [id] (from the list in memory).
  int categorySongCount(String id) => _all.where((e) => e.categories.contains(id)).length;

  bool _categoryChange(void Function() change) {
    try {
      change();
    } on Object catch (e) {
      notice(errorText(e));
      refresh();
      return false;
    }
    refresh();
    return true;
  }

  void delete(String id) {
    final e = library.get(id);
    if (e == null) {
      // deleted from outside meanwhile: the row goes
      refresh();
      return;
    }
    if (_melodyFor == id) unawaited(_stopMelody());
    _melodyTried.remove(id);
    if (currentId == id) closeSong();
    library.delete(id);
    refresh();
    notice(
      trf('“{0}” was deleted.', [e.title]),
      action: tr('Undo'),
      onAction: () {
        try {
          library.undoDelete(id);
        } on Object catch (x) {
          notice(errorText(x));
        }
        refresh();
      },
    );
  }

  void removeAudio(String id) {
    if (_melodyFor == id) unawaited(_stopMelody());
    if (_loaded == id) _loaded = null;
    try {
      library.removeAudio(id);
    } on Object catch (e) {
      notice(errorText(e));
      refresh();
      return;
    }
    if (currentId == id) _reloadCurrent();
    refresh();
    notice(tr('The audio was removed; the sheet stays.'));
  }

  // --- the open song ------------------------------------------------------------------------------
  String? currentId;
  LibraryEntry? current;

  /// The song as saved, with the recording's timeline when there is an analysis.
  Song? base;
  AnalysisResult? analysis;
  PracticeState practiceState = const PracticeState();
  SheetOptions options = const SheetOptions();
  bool editing = false;
  Chord? previewChord;
  bool sheetAutoScrolling = false;
  BeginnerTipsResult? tips;
  CheckDetectionResult? corrections;

  bool get hasSong => base != null;
  SheetResult? get sheet => base == null ? null : computeSheet(base!, options);
  List<double> get beats => analysis?.beats ?? const [];

  /// Opens the song [id]; one deleted from outside meanwhile opens nothing (the list is read
  /// again, [currentId] stays).
  Future<void> open(String id) async {
    if (library.get(id) == null) {
      refresh();
      return;
    }
    practice?.dispose();
    practice = null;
    if (currentId != id) _dropSongAi();
    currentId = id;
    practiceState = library.readPractice(id);
    _load(id);
    // the list shows the entry as read now (changed from outside meanwhile)
    _cacheEntry(current);
    options = SheetOptions.of(practiceState);
    tips = null;
    corrections = null;
    editing = false;
    previewChord = null;
    sheetAutoScrolling = false;
    soloInstrument = 'all';
    selectedInstruments = <String>{};
    notationInstrument = null;
    mutedChannels = <String>{};
    mixBusy = false;
    _mixSynced = true;
    if (suggestedVideosForId != id) {
      _resetVideoSearch();
    }
    notifyListeners();
    // An AI-created sheet without audio shows the "Videos & streams to import" card; YouTube is
    // searched only when its "Search YouTube" button is clicked (opening a song stays offline).
    // Songs analysed before the latest melody/band/neural-instrument classifier version
    // get refreshed automatically without touching the chords or sheet.
    final needsMelody = _needsMelodyRefresh(analysis);
    final needsBand = analysis != null && (analysis!.band == null || needsMelody);
    if (!busy && (needsMelody || needsBand) && library.audioFilePath(id) != null && _melodyTried.add(id)) {
      unawaited(findMelody(silent: true));
    }
  }

  void _load(String id) {
    final e = library.get(id)!;
    current = e;
    analysis = library.readAnalysis(id);
    final saved = library.readSong(id);
    var song = saved ?? Song(title: e.title, artist: e.artist, key: e.key);
    final a = analysis;
    if (a != null) {
      final tempo = song.tempo ?? (a.tempoBpm > 0 ? a.tempoBpm : null);
      final key = song.key ?? a.key?.key;
      var timeline = a.chords;
      if (mainChordsOnly) {
        timeline = Simplifier.cleanTimeline(
          timeline,
          barSeconds: Simplifier.barSeconds(a.beats, tempo: a.tempoBpm),
          key: a.key?.key,
        );
        // a sheet made from the detection and not edited since is made again from the main chords
        if (saved == null || _untouched(saved, a)) {
          final made = Simplifier.fromTimeline(timeline, a.beats, downbeats: a.downbeats, title: song.title.isEmpty ? e.title : song.title, artist: song.artist, key: key, tempo: tempo);
          song = made.copyWith(capo: song.capo);
        }
      }
      song = song.copyWith(timeline: timeline, key: key, tempo: tempo);
    }
    base = song;
  }

  /// [saved] is the sheet the detection made (no words, the same chords in the same order).
  static bool _untouched(Song saved, AnalysisResult a) {
    if (songHasLyrics(saved)) return false;
    final made = Simplifier.fromTimeline(a.chords, a.beats, downbeats: a.downbeats, tempo: a.tempoBpm > 0 ? a.tempoBpm : null);
    return listEquals(saved.allChords, made.allChords);
  }

  /// Main chords only: stray detected chords folded into the song's main chords. Chosen per
  /// song; until then on for detected songs (audio file, YouTube, Listen).
  bool get mainChordsOnly => practiceState.mainChords ?? const {SourceKind.file, SourceKind.youtube, SourceKind.capture}.contains(current?.source.kind);

  /// Whether the toggle means anything: the song has a detection.
  bool get hasDetection => analysis != null && analysis!.chords.isNotEmpty;

  void setMainChordsOnly(bool on) {
    _savePractice(practiceState.copyWith(mainChords: on));
    _reloadCurrent();
  }

  void _reloadCurrent() {
    final id = currentId;
    if (id == null || library.get(id) == null) return;
    _load(id);
    // the list shows what was just saved (its title, key, style …)
    _cacheEntry(current);
    practice?.retime(this);
    notifyListeners();
  }

  void closeSong() {
    practice?.dispose();
    practice = null;
    _dropSongAi();
    tips = null;
    corrections = null;
    currentId = null;
    current = null;
    base = null;
    analysis = null;
    editing = false;
    previewChord = null;
    sheetAutoScrolling = false;
    if (suggestedVideosForId != null) _resetVideoSearch();
    notifyListeners();
  }

  void _savePractice(PracticeState s) {
    practiceState = s;
    final id = currentId;
    if (id == null) return;
    try {
      library.writePractice(id, s);
    } on Object {
      // kept for this session
    }
  }

  void setOptions(SheetOptions o) {
    options = o;
    _savePractice(o.into(practiceState));
    practice?.retime(this);
    notifyListeners();
  }

  /// Half time (0.5), as detected (1) or double time (2): the beat grid of Practice and the
  /// tempo shown. Slow songs are often detected at double tempo.
  double get tempoFactor => practiceState.tempoFactor;

  /// The song's tempo as shown (with the factor), null when unknown.
  /// The tempo as practised; null without one (also for a sheet's broken `{tempo: Infinity}`).
  double? get shownTempo {
    final t = base?.tempo;
    if (t == null || !t.isFinite || t <= 0) return null;
    final shown = t * tempoFactor;
    return shown.isFinite && shown > 0 ? shown : null;
  }

  void setTempoFactor(double f) {
    _savePractice(practiceState.copyWith(tempoFactor: f));
    practice?.retime(this);
    notifyListeners();
  }

  /// Auto-detected (or sheet-declared) time signature for the open song, defaulting to 4/4.
  TimeSignature get detectedTimeSignature =>
      analysis?.effectiveTimeSignature ?? base?.timeSignature ?? TimeSignature.common;

  /// Active time signature for the open song (user per-song override if set, else detected).
  TimeSignature get effectiveTimeSignature =>
      practiceState.timeSignature ?? detectedTimeSignature;

  /// Sets a per-song time signature override (`null` reverts to Auto / detected).
  void setTimeSignature(TimeSignature? ts) {
    if (ts == practiceState.timeSignature) return;
    _savePractice(
      ts == null
          ? practiceState.copyWith(clearTimeSignature: true)
          : practiceState.copyWith(timeSignature: ts),
    );
    practice?.retime(this);
    notifyListeners();
  }

  /// Computes effective downbeat timestamps for [scaledBeats] honoring [effectiveTimeSignature].
  List<double> effectiveDownbeats(List<double> scaledBeats) {
    if (scaledBeats.isEmpty) return const [];
    final ts = effectiveTimeSignature;
    final bpb = ts.beatsPerBar;
    final det = analysis?.effectiveTimeSignature ?? TimeSignature.common;
    final rawDownbeats = analysis?.downbeats ?? const <double>[];
    final phase = (rawDownbeats.isNotEmpty && bpb == det.beatsPerBar)
        ? downbeatPhase(scaledBeats, rawDownbeats, beatsPerBar: bpb)
        : downbeatPhaseFromChords(
            scaledBeats,
            base?.timeline ?? analysis?.chords ?? const [],
            beatsPerBar: bpb,
            key: sheet?.soundingKey ?? analysis?.key?.key,
          );
    return [for (var i = phase; i < scaledBeats.length; i += bpb) scaledBeats[i]];
  }

  /// Practice's view of the open song (Timeline or Big chord), kept per song.
  PracticeView get practiceView => practiceState.view;

  void setPracticeView(PracticeView v) {
    if (v == practiceState.view) return;
    // the open player's speed goes with it (a first practice.json keeps the default speed)
    _savePractice(practiceState.copyWith(view: v, speed: practice?.savedSpeed));
    notifyListeners();
  }

  /// Current melody classifier version matching `MELODY_CLASSIFIER_VERSION` in `engine/src/analysis/melody.rs`.
  static const int currentMelodyVersion = 11;

  bool _needsMelodyRefresh(AnalysisResult? a) {
    if (a == null) return false;
    final m = a.melody;
    if (m == null) return true;
    if (m.notes.length >= 20 && (m.instruments.isEmpty || m.version < currentMelodyVersion)) return true;
    if (m.notes.isNotEmpty && (m.capture ?? 'max') != noteCapture) return true;
    return false;
  }

  /// Called when Settings › Note capture changes; clears cached retries and refreshes the open song.
  void onNoteCaptureChanged(String level) {
    if (!noteCaptureLevels.contains(level)) return;
    _melodyTried.clear();
    final id = currentId;
    if (!_disposed && id != null && !busy && analysis != null && library.audioFilePath(id) != null) {
      unawaited(findMelody(silent: true, force: true));
    }
  }

  /// The timeline's zoom: seconds visible (`0` = Live real-time 1 s view, or 2, 4, 8, 16 s; persisted, default 8 s).
  static const timelineZooms = [0.0, 2.0, 4.0, 8.0, 16.0];
  static const double liveWindowSeconds = 1.0;
  double timelineSeconds = 8.0;
  double get effectiveTimelineSeconds => timelineSeconds <= 0 ? liveWindowSeconds : timelineSeconds;

  /// Which timeline instrument cards are expanded, and whether cards split side-by-side (persisted).
  late bool showChordsLane,
      showSoloLane,
      showNotationLane,
      showGriffeLane,
      showBassLane,
      showDrumsLane,
      showBeatLane,
      timelineSplit,
      timelineSidebar;
  bool griffePreferOpen = true;

  void toggleGriffePreferOpen() {
    griffePreferOpen = !griffePreferOpen;
    notifyListeners();
  }

  /// Which collapsible Sheet sections are expanded (persisted).
  late bool showSheetDiagrams, showSheetChords, showSheetSolo;

  /// Chord diagram display mode across Practice & Sheet: `'guitar'`, `'piano'`, or `'bass'` (persisted).
  late String chordDiagramMode;

  void setChordDiagramMode(String mode) {
    final next = switch (mode) {
      'piano' => 'piano',
      'bass' => 'bass',
      _ => 'guitar',
    };
    if (chordDiagramMode == next) return;
    chordDiagramMode = next;
    _save('chord_mode', next);
    notifyListeners();
  }

  void toggleSheetSection(String section) {
    final bool next;
    switch (section) {
      case 'diagrams':
        next = showSheetDiagrams = !showSheetDiagrams;
      case 'chords':
        next = showSheetChords = !showSheetChords;
      case 'solo':
        next = showSheetSolo = !showSheetSolo;
      default:
        return;
    }
    _save('sheet_$section', next);
    notifyListeners();
  }

  void setPreviewChord(Chord? chord) {
    if (previewChord == chord) return;
    previewChord = chord;
    notifyListeners();
  }

  void setSheetAutoScrolling(bool on) {
    if (sheetAutoScrolling == on) return;
    sheetAutoScrolling = on;
    notifyListeners();
  }

  void toggleLane(String lane) {
    final bool next = switch (lane) {
      'chords' => !showChordsLane,
      'solo' => !showSoloLane,
      'notation' => !showNotationLane,
      'griffe' => !showGriffeLane,
      'bass' => !showBassLane,
      'drums' => !showDrumsLane,
      'beat' => !showBeatLane,
      _ => false,
    };
    if (!_setLane(lane, next)) return;
    notifyListeners();
  }

  /// Sets the optional Beat timeline visibility (called from Settings › Practice too).
  void setBeatLane(bool value, {bool persist = true}) {
    if (showBeatLane == value) return;
    showBeatLane = value;
    if (persist) _save('timeline_beat', value);
    notifyListeners();
  }

  /// Sets the synchronized Guitar Griffe timeline visibility.
  void setGriffeLane(bool value, {bool persist = true}) {
    if (showGriffeLane == value) return;
    showGriffeLane = value;
    if (persist) _save('timeline_griffe', value);
    notifyListeners();
  }

  bool _setLane(String lane, bool value) {
    switch (lane) {
      case 'chords':
        if (showChordsLane == value) return false;
        showChordsLane = value;
      case 'solo':
        if (showSoloLane == value) return false;
        showSoloLane = value;
      case 'notation':
        if (showNotationLane == value) return false;
        showNotationLane = value;
      case 'griffe':
        if (showGriffeLane == value) return false;
        showGriffeLane = value;
      case 'bass':
        if (showBassLane == value) return false;
        showBassLane = value;
      case 'drums':
        if (showDrumsLane == value) return false;
        showDrumsLane = value;
      case 'beat':
        if (showBeatLane == value) return false;
        showBeatLane = value;
      default:
        return false;
    }
    _save('timeline_$lane', value);
    return true;
  }

  void setTimelineSplit(bool split) {
    if (split == timelineSplit) return;
    timelineSplit = split;
    _save('timeline_split', split);
    notifyListeners();
  }

  void setTimelineSidebar(bool show) {
    if (show == timelineSidebar) return;
    timelineSidebar = show;
    _save('timeline_sidebar', show);
    notifyListeners();
  }

  void toggleTimelineSidebar() => setTimelineSidebar(!timelineSidebar);

  /// User-defined drag-and-drop order of timeline lane card IDs (e.g. `'chords'`, `'inst-keys'`, `'notation'`, `'bass'`, `'drums'`).
  List<String> laneOrder = const [];

  /// Moves [fromId] to [toId]'s position among [visibleIds] and persists the updated lane order.
  void reorderLanes(String fromId, String toId, List<String> visibleIds) {
    if (fromId == toId) return;
    final merged = <String>[
      for (final id in visibleIds) id,
      for (final id in laneOrder) if (!visibleIds.contains(id)) id,
    ];
    final fromIdx = merged.indexOf(fromId);
    final toIdx = merged.indexOf(toId);
    if (fromIdx < 0 || toIdx < 0 || fromIdx == toIdx) return;
    merged.removeAt(fromIdx);
    merged.insert(toIdx, fromId);
    laneOrder = List.unmodifiable(merged);
    _save('timeline_lane_order', laneOrder);
    notifyListeners();
  }

  /// Selected instrument filter on the Practice Timeline (`'all'` when all or multiple instruments are active).
  String soloInstrument = 'all';

  /// Multi-select set of active instruments in the right sidebar (`empty` = All detected instruments).
  Set<String> selectedInstruments = <String>{};

  /// Optional independent instrument filter for the Notation transcript (`null` = follows [soloInstrument]).
  String? notationInstrument;

  /// Effective instrument rendered by the Notation transcript lane.
  /// Drums has no pitched staff, so focusing Drums alone keeps Notation on `'all'`,
  /// while focusing one pitched instrument plus Drums (e.g. Bass + Drums) follows that pitched instrument.
  String get effectiveNotationInstrument {
    final n = notationInstrument;
    if (n != null) return n;
    if (soloInstrument != 'all') {
      return soloInstrument == 'drums' ? 'all' : soloInstrument;
    }
    final pitched = [for (final i in selectedInstruments) if (i != 'drums') i];
    return pitched.length == 1 ? pitched.first : 'all';
  }

  bool isInstrumentSelected(String instrument) => selectedInstruments.contains(instrument);

  /// Active instruments to display as dedicated timeline lanes given all detected [available] instruments.
  List<String> visibleInstruments(List<String> available) {
    if (selectedInstruments.isEmpty) return available;
    final picked = [for (final i in available) if (selectedInstruments.contains(i)) i];
    return picked.isEmpty ? available : picked;
  }

  void setSoloInstrument(String instrument) {
    if (instrument == 'all') {
      if (soloInstrument == 'all' && selectedInstruments.isEmpty) return;
      soloInstrument = 'all';
      selectedInstruments = <String>{};
      notifyListeners();
      return;
    }
    if (soloInstrument == instrument && selectedInstruments.length == 1 && selectedInstruments.contains(instrument)) return;
    soloInstrument = instrument;
    selectedInstruments = {instrument};
    _ensureLaneOpenForInstrument(instrument);
    notifyListeners();
  }

  /// Toggles [instrument] in the multi-select instrument timeline filter.
  /// When empty (All), clicking an instrument focuses on it; clicking more adds their timelines;
  /// unchecking the last selected instrument or selecting every available instrument returns to All.
  void toggleSelectedInstrument(String instrument, {List<String> available = const []}) {
    final next = Set<String>.from(selectedInstruments);
    final added = !next.remove(instrument);
    if (added) {
      next.add(instrument);
      _ensureLaneOpenForInstrument(instrument);
    }
    if (available.length > 1 && available.every(next.contains)) {
      next.clear();
    }
    selectedInstruments = next;
    soloInstrument = next.length == 1 ? next.first : 'all';
    notifyListeners();
  }

  void _ensureLaneOpenForInstrument(String instrument) {
    if (instrument == 'bass') {
      _setLane('bass', true);
    } else if (instrument == 'drums') {
      _setLane('drums', true);
    } else {
      _setLane('solo', true);
    }
  }

  void setNotationInstrument(String? instrument) {
    if (instrument == notationInstrument) return;
    notationInstrument = instrument;
    notifyListeners();
  }

  /// Muted per-instrument audio channels for the current song (e.g. `'violin'`, `'guitar1'`, `'bass'`, `'drums'`).
  Set<String> mutedChannels = <String>{};
  bool mixBusy = false;
  bool _mixSynced = true;
  int _mixSeq = 0;

  bool isChannelMuted(String channel) => mutedChannels.contains(channel);

  Future<void> toggleChannelMute(String channel) async {
    final next = Set<String>.from(mutedChannels);
    if (!next.remove(channel)) next.add(channel);
    await _applyMutedChannels(next);
  }

  Future<void> unmuteAllChannels() async {
    if (mutedChannels.isEmpty) return;
    await _applyMutedChannels(<String>{});
  }

  Future<void> _applyMutedChannels(Set<String> next) async {
    final id = currentId;
    if (id == null) return;
    final prev = Set<String>.from(mutedChannels);
    mutedChannels = next;
    _mixSynced = false;
    final seq = ++_mixSeq;
    if (library.audioFilePath(id) == null) {
      _mixSynced = true;
      notifyListeners();
      return;
    }
    mixBusy = true;
    notifyListeners();
    try {
      await _ensureLoaded(id);
      if (_disposed || currentId != id || seq != _mixSeq) return;
      await engine.setMix(next.toList()..sort());
      if (!_disposed && currentId == id && seq == _mixSeq) {
        _mixSynced = true;
      }
    } on Object {
      if (!_disposed && currentId == id && seq == _mixSeq) {
        mutedChannels = prev;
        _mixSynced = false;
        notice(tr('Could not update audio channels.'));
      }
    } finally {
      if (!_disposed && seq == _mixSeq) {
        mixBusy = false;
        notifyListeners();
      }
    }
  }

  void setTimelineSeconds(double s, {bool persist = true}) {
    if (!timelineZooms.contains(s) || s == timelineSeconds) return;
    timelineSeconds = s;
    // kept for this session when it cannot be saved
    if (persist) _save('timeline_seconds', s.round());
    notifyListeners();
  }

  // --- melody backfill (pre-0.2 songs whose analysis.json has no melody yet) --------------------
  String? _melodyFor;
  Future<void>? _melodyTask;
  bool _melodyCancelled = false;
  final _melodyTried = <String>{};

  /// True while melody/solo detection is running in the background for the open song.
  bool get findingMelody => _melodyFor != null && _melodyFor == currentId;

  /// True when the open song has kept audio and an analysis missing melody yet (for the
  /// manual "Find the solo" button; automatic backfill on open also fills missing band data).
  bool get canFindMelody =>
      currentId != null &&
      library.audioFilePath(currentId!) != null &&
      analysis != null &&
      analysis!.melody == null;

  /// Runs melody-only detection on the open song and merges it into `analysis.json`, leaving
  /// chords, AI corrections, and the sheet untouched.
  Future<void> findMelody({bool silent = false, bool force = false}) async {
    final id = currentId;
    final a = analysis;
    if (id == null || a == null || busy || _disposed) return;
    if (library.audioFilePath(id) == null) return;
    if (_melodyFor == id) {
      if (!force) return;
      await _stopMelody();
      if (_disposed || currentId != id || busy) return;
    }
    if (_melodyTask != null) {
      await _stopMelody();
      if (_disposed || currentId != id || busy) return;
    }
    _melodyFor = id;
    _melodyCancelled = false;
    notifyListeners();
    final task = _runMelody(id, a, silent: silent, force: force);
    _melodyTask = task;
    await task;
  }

  Future<void> _runMelody(String id, AnalysisResult initial, {required bool silent, bool force = false}) async {
    try {
      await _ensureLoaded(id);
      if (_disposed || _melodyCancelled || currentId != id || busy) return;
      final needsMelody = force || _needsMelodyRefresh(initial);
      final Melody? m = needsMelody
          ? await engine.melody(beats: initial.beats, key: initial.key?.key, capture: noteCapture)
          : null;
      if (_disposed || _melodyCancelled) return;
      BandAnalysis? b;
      if (initial.band == null || needsMelody) {
        try {
          b = await engine.band(
            beats: initial.beats,
            chords: initial.chords,
            sections: (m ?? initial.melody)?.sections,
          );
        } on Object {
          // Optional enhancement: keep melody even if an older engine lacks `band`.
        }
      }
      if (_disposed || _melodyCancelled) return;
      if (library.get(id) == null) return;
      // Re-read from disk so any AI chord corrections applied meanwhile are kept.
      final latest = library.readAnalysis(id);
      if (latest == null) return;
      final useMelody = m != null && (latest.melody == null || latest.melody!.notes.isEmpty || m.notes.isNotEmpty) ? m : latest.melody;
      final updated = latest.copyWith(melody: useMelody, band: b ?? latest.band);
      library.writeAnalysis(id, updated);
      if (!_disposed && currentId == id) {
        analysis = updated;
        practice?.retime(this);
        notifyListeners();
        if (mutedChannels.isNotEmpty) {
          unawaited(_applyMutedChannels(Set<String>.from(mutedChannels)));
        }
      }
    } on Object catch (e) {
      if (!silent && !_disposed && !_melodyCancelled && currentId == id) {
        notice(errorText(e));
      }
    } finally {
      if (_melodyCancelled) {
        // Cancelled by song switch, Play, or import — allow automatic retry later in this session.
        _melodyTried.remove(id);
      }
      if (_melodyFor == id) {
        _melodyFor = null;
        _melodyTask = null;
        if (!_disposed) notifyListeners();
      }
    }
  }

  /// Stops any background melody job so an import, capture, or another song's load never gets `busy`.
  Future<void> _stopMelody() async {
    final task = _melodyTask;
    if (task == null) return;
    _melodyCancelled = true;
    if (_engine != null) {
      try {
        await _engine!.cancel();
      } on Object {
        // already finished
      }
    }
    try {
      await task;
    } on Object {
      // handled inside _runMelody
    }
  }

  /// The tempo Easy simplifies the solo for (null: Easy off or no tempo).
  double? get _easyTempo => options.easy ? shownTempo : null;

  /// The open song's solos as tab, as the sheet is played.
  List<SoloTab> soloTabsFor({int width = 72}) {
    final s = sheet;
    if (s == null) return const [];
    return soloTabs(analysis?.melody, capo: s.capo, transpose: options.transpose, easyTempo: _easyTempo, barStarts: analysis?.downbeats ?? const [], width: width);
  }

  void setEditing(bool on) {
    editing = on;
    if (on) {
      previewChord = null;
      sheetAutoScrolling = false;
    }
    notifyListeners();
  }

  /// The ChordPro editor's text saved as the sheet (chord names as ChordPro writes them).
  bool saveText(String text, {String? id}) {
    id ??= currentId;
    if (id == null || library.get(id) == null) return false;
    final song = ChordPro.parse(text);
    try {
      library.writeSong(id, song.title.isEmpty ? song.copyWith(title: library.get(id)?.title) : song);
    } on Object catch (e) {
      if (!_disposed) notice(errorText(e));
      return false;
    }
    // the window may be closing: the draft is on disk, nothing more to show
    if (_disposed) return true;
    if (id == currentId) _reloadCurrent();
    refresh();
    return true;
  }

  // --- Ask AI: on, off or automatic (Settings › AI) ------------------------------------------------
  /// The AI agents and model servers found (null: not checked yet).
  List<Map<String, dynamic>>? aiHelpers;
  bool aiHelpersLoading = false;
  Future<List<Map<String, dynamic>>>? _aiHelpersTask;

  /// The token-use card on the Ask AI page was closed for this run.
  bool tokenHintClosed = false;

  /// The helpers that can answer now (signed in, or a model server that runs), in Automatic's
  /// order ([automaticOrder]: AI agents, then llama-server / LM Studio, Ollama last).
  List<Map<String, dynamic>> get aiReadyHelpers => [
    for (final h in automaticOrder(aiHelpers ?? const <Map<String, dynamic>>[]))
      if (h['signed_in'] == true) h,
  ];

  /// Settings › AI › Ask AI: null = automatic (the default, until the user switches it).
  bool? get aiSetting {
    final v = services.settings.read()['ai_enabled'];
    return v is bool ? v : null;
  }

  bool get aiAuto => aiSetting == null;

  /// Ask AI is on: switched on, or automatic while at least one helper is ready. Off: every Ask
  /// AI entry point is hidden or disabled and nothing is sent anywhere.
  bool get aiEnabled => aiEffective(services.settings.read()['ai_enabled'], readyHelperIds(aiHelpers ?? const []));

  /// Automatic and not checked yet: it may turn out on (entry points stay usable meanwhile).
  bool get aiPossible => aiEnabled || (aiAuto && aiHelpers == null);

  /// The helper choices the window shows (Chords' `ai_helper` and Maprisma Settings' choice): a
  /// snapshot taken only when the window is told to redraw ([refreshAiHelpers],
  /// [aiSettingsChanged], [refreshFromOutside]), never re-read at a click. A choice changed on
  /// disk since then makes the core refuse the Ask ([HelperChanged]) instead of sending it to a
  /// helper the window never named.
  String? _appChoiceShown;
  String _sharedChoiceShown = '';

  void _takeAiChoices() {
    try {
      _appChoiceShown = services.settings.read()['ai_helper'] as String?;
    } on Object {
      _appChoiceShown = null;
    }
    try {
      _sharedChoiceShown = services.ai.sharedHelperId ?? '';
    } on Object {
      _sharedChoiceShown = '';
    }
  }

  /// [chooseAskHelper] over the helpers found and the choices shown, as the core decides at an
  /// Ask ([automatic]: Chords' own choice left out, i.e. Maprisma Settings' choice).
  ({String? use, String? missing}) _askHelper({bool automatic = false}) => chooseAskHelper(
    appChoice: automatic ? null : _appChoiceShown,
    sharedChoice: _sharedChoiceShown,
    // the same ids, in the same order, as ChordsAi's choice at the Ask ([readyHelperIds])
    ready: readyHelperIds(aiHelpers ?? const []),
  );

  Map<String, dynamic>? _readyHelper(String? id) => id == null ? null : aiReadyHelpers.where((h) => h['id'] == id).firstOrNull;

  /// The helper Automatic would pick: Maprisma Settings' choice while it is ready (none while it
  /// is not: no switch to another helper), with Maprisma Settings on automatic the first ready.
  Map<String, dynamic>? get aiAutoHelper => _readyHelper(_askHelper(automatic: true).use);

  /// The helper a question would go to: the one chosen in Settings › AI (or the Ask AI page)
  /// while it is ready, none while it is not (Ask AI then says "… is not available", it never
  /// switches to another helper), else Automatic ([aiAutoHelper]).
  Map<String, dynamic>? get aiHelperInUse => _readyHelper(_askHelper().use);

  /// The name of the chosen helper (Settings › AI, or Maprisma Settings' choice followed) while it
  /// can not answer, else null. Null too while the helpers are not checked yet.
  String? get aiHelperUnavailable {
    if (aiHelpers == null) return null;
    final missing = _askHelper().missing;
    if (missing == null) return null;
    // a stopped local server is not listed: its name from the id, as in the error ([askHelperName])
    final h = aiHelpers!.where((h) => h['id'] == missing).firstOrNull;
    return helperName(h ?? {'id': missing});
  }

  /// The helper the window shows for Ask AI (its banner and hints, from the snapshot above).
  /// Every Ask passes it on: the core sends nothing when the helper it finds then is another one,
  /// or not as local ([HelperChanged]).
  ShownHelper get aiHelperShown {
    final h = aiHelperInUse;
    return ShownHelper(h?['id'] as String?, local: h != null && helperIsLocal(h));
  }

  /// No destination notice rendered: an Ask bound to it sends nothing ([HelperChanged]).
  static const noHelperShown = ShownHelper(null, local: false);

  /// [errorText] for an Ask AI error; when nothing was sent because the helpers changed since the
  /// window's last check ([HelperChanged], [HelperUnavailable]), the window checks again so its
  /// banner names the helper the next question uses.
  String aiErrorText(Object e) {
    if ((e is HelperChanged || e is HelperUnavailable) && !_disposed) unawaited(refreshAiHelpers());
    return errorText(e);
  }

  /// [h] is llama-server or LM Studio (`llama:` / `lmstudio:`): the model-server tier before
  /// Ollama, and no API tokens of an online service. A tier only: no text promises that a
  /// question stays on this computer (a proxy on the port can pass it on).
  static bool helperIsLocal(Map<String, dynamic> h) => h['id'] is String && isLocalHelperId(h['id'] as String);

  /// [h] is an Ollama model (its own tier, after llama-server and LM Studio).
  static bool helperIsOllama(Map<String, dynamic> h) => h['id'] is String && isOllamaHelperId(h['id'] as String);

  /// Where a question to [h] goes: its name, and for a model server its address too
  /// ("llama.cpp · gemma at 127.0.0.1:8080").
  static String helperDestination(Map<String, dynamic> h) {
    final name = helperName(h);
    final address = h['id'] is String ? modelServerAddress(h['id'] as String) : null;
    return address == null ? name : trf('{0} at {1}', [name, address]);
  }

  /// The warning shown with every send, whatever the helper (Chords cannot see past it).
  static String forwardingWarning(Map<String, dynamic> h) => trf(
    '{0} may pass your question on to other services (for example a cloud model); Maprisma Chords cannot check this.',
    [helperName(h)],
  );

  /// The destination line of every Ask AI entry point (Ask AI page, Library, the sheet's Ask AI
  /// menu): the helper a question goes to now, with a model server's address; null while no
  /// helper is ready (the entry point says why instead). Never hidden by the token hint setting.
  String? get aiSendsTo {
    final h = aiHelperInUse;
    return h == null ? null : trf('Your question goes to {0}.', [helperDestination(h)]);
  }

  /// [forwardingWarning] for the helper in use (null while none is ready).
  String? get aiForwardingWarning {
    final h = aiHelperInUse;
    return h == null ? null : forwardingWarning(h);
  }

  static String helperName(Map<String, dynamic> h) {
    final raw = (h['name'] as String?)?.trim();
    final id = '${h['id'] ?? ''}';
    if (raw != null && raw.isNotEmpty) {
      if (id.startsWith('llama:') && raw.startsWith('Local LLM · ')) {
        return 'llama.cpp · ${raw.substring('Local LLM · '.length)}';
      }
      return raw;
    }
    if (id.startsWith('ollama:')) return 'Ollama · ${id.substring(7)}';
    if (id.startsWith('llama:')) return 'llama.cpp · ${id.substring(6)}';
    if (id.startsWith('lmstudio:')) return 'LM Studio · ${id.substring(9)}';
    return id;
  }

  /// The token hint card on the Ask AI page (what a question costs): not closed, not switched off,
  /// an AI agent or llama-server / LM Studio in use (for Ollama, whose cloud models may count
  /// against its own account, there is no cost to state). Where a question goes is shown anyway.
  bool get showTokenHint {
    final h = aiHelperInUse;
    return !tokenHintClosed && services.settings.read()['ai_token_hint'] != false && aiEnabled && h != null && !helperIsOllama(h);
  }

  /// Close (this run) or "Don't show again" ([forever]: setting ai_token_hint off).
  void closeTokenHint({bool forever = false}) {
    tokenHintClosed = true;
    // closed for this run anyway when it cannot be saved
    if (forever) _save('ai_token_hint', false);
    notifyListeners();
  }

  /// Settings › AI changed (the switch, the helper, the hint): the pages follow.
  void aiSettingsChanged(String key) {
    if (key == 'ai_token_hint' && services.settings.read()['ai_token_hint'] != false) tokenHintClosed = false;
    if (key == 'ai_enabled' && services.settings.read()['ai_enabled'] == false) _stopAiRequests();
    _takeAiChoices();
    notifyListeners();
  }

  /// Ask AI was switched off: every running request stops and a late reply is dropped (no song
  /// added, no tips saved, no answer under the "Ask AI is off" banner).
  void _stopAiRequests() {
    if (job?.stage == 'ai') unawaited(cancelImport());
    if (askingAi || askingCoach) {
      services.ai.cancel();
      _aiSeq++;
      _coachSeq++;
      askingAi = false;
      askingCoach = false;
    }
  }

  /// One helper check at a time; a second caller joins the running one.
  Future<List<Map<String, dynamic>>> refreshAiHelpers() {
    final running = _aiHelpersTask;
    if (running != null) return running;
    aiHelpersLoading = true;
    final task = () async {
      List<Map<String, dynamic>> found;
      try {
        found = await services.ai.listHelpers();
      } on Object {
        found = const [];
      }
      return found;
    }();
    _aiHelpersTask = task;
    return task.then((found) {
      if (identical(_aiHelpersTask, task)) {
        _aiHelpersTask = null;
        aiHelpersLoading = false;
      }
      aiHelpers = found;
      if (!_disposed) {
        _takeAiChoices();
        notifyListeners();
      }
      return found;
    });
  }

  /// The helpers are not checked yet (and Ask AI is not switched off): an Ask waits for the check,
  /// so the window knows which helper it shows (and automatic whether Ask AI is on).
  bool get _aiUnknown => aiHelpers == null && aiSetting != false;

  /// While automatic and not checked yet, the check is waited for (never sends anything by
  /// itself). Only then: the Ask call follows [_aiOff] without another await, so a Cancel
  /// right after the click reaches it (the core opens its session synchronously).
  Future<void> _aiCheck() async {
    try {
      await refreshAiHelpers().timeout(const Duration(seconds: 15));
    } on Object {
      // decided on what is known
    }
  }

  /// True (and a notice) when Ask AI is off.
  bool _aiOff() {
    if (aiEnabled) return false;
    notice(aiAuto ? tr('No AI agent or model server is ready. Sign in to an agent or start a model server, then try again.') : tr('Ask AI is off. Turn it on in Settings › AI.'), action: tr('Open Settings'), onAction: () => onOpenPage?.call('settings'));
    return true;
  }

  // --- AI on the sheet & interactive Guitar Coach -------------------------------------------------
  bool askingAi = false;
  bool askingCoach = false;

  /// Whether any Ask AI request (song lookup, coach, tips or chord check) is currently running.
  bool get aiBusy => askingAi || askingCoach || job?.stage == 'ai';

  /// True (and a notice) while another Ask AI request runs: the helper answers one request at a
  /// time, so a second one (from another page) would fail with "another Ask is running", and a
  /// Cancel of either would stop both.
  bool _aiTaken() {
    if (!aiBusy) return false;
    notice(tr('Another Ask AI request is running; wait for it or cancel it.'));
    return true;
  }
  String? coachQuestion;

  /// The Ask AI category the last coach question was asked in (the page stays on it while the
  /// question runs).
  String? coachCategory;
  GuitarCoachResult? coachAnswer;
  String? coachError;

  /// Answers belong to the song and the question they were asked for: another song opened (or a
  /// Cancel) meanwhile and they are dropped.
  int _aiSeq = 0, _coachSeq = 0;

  /// Another song opens or the song closes: answers on their way for the old one are dropped.
  void _dropSongAi() {
    if (askingAi || askingCoach) {
      // the old song's question stops (a song look-up of the Library is its own job)
      if (job?.stage != 'ai') services.ai.cancel();
    }
    _aiSeq++;
    _coachSeq++;
    askingAi = false;
    askingCoach = false;
    coachQuestion = null;
    coachAnswer = null;
    coachError = null;
  }

  /// The open song's details for a coach question (the `guitarCoach` arguments), as they are now.
  CoachContext _coachContext() {
    final s = sheet;
    final b = base;
    return CoachContext(
      detectedInstruments: List.of(practice?.soloInstruments ?? const <String>[]),
      songTitle: b?.title,
      artist: b?.artist,
      chords: List.of(s?.played.distinctChords ?? const <Chord>[]),
      key: s?.soundingKey,
      capo: s?.capo ?? 0,
      tempoBpm: shownTempo,
    );
  }

  /// The song details the next coach question would carry (1.7.12, #16363 review): the Ask AI page
  /// lists them in its pinned notice, and [askGuitarCoach] sends only the fields that notice listed.
  List<String> coachContextFields() => _coachContext().fields;

  /// [shown]: as in [askAiForSong]. [shownContext]: the song fields the page's notice listed in the
  /// frame of the click ([coachContextFields]); [shownSongId]: the song that notice was drawn for.
  /// The song's details are taken now, at the click, and only those fields are sent; none when
  /// another song is open by now, and none unless a caller passes what its notice showed.
  Future<void> askGuitarCoach(String question,
      {String category = 'chords',
      String? instrument,
      String? language,
      ShownHelper? shown,
      List<String> shownContext = const [],
      String? shownSongId}) async {
    final q = question.trim();
    if (q.isEmpty || _aiTaken()) return;
    // the helper the window showed at the click, bound before the first await ([askAiForSong])
    final bound = shown ?? aiHelperShown;
    // the song's details at the click, cut to the fields the notice listed for this very song
    final sameSong = shownSongId != null && shownSongId == currentId;
    final ctx = _coachContext().limitedTo(sameSong ? shownContext : const <String>[]);
    // the song and the question are taken at the click, before the helper check: a Cancel, a
    // song opened or the window closed meanwhile and nothing is asked
    askingCoach = true;
    coachCategory = category;
    final seq = ++_coachSeq, id = currentId;
    bool current() => !_disposed && seq == _coachSeq && currentId == id;
    if (_aiUnknown) {
      notifyListeners();
      await _aiCheck();
      if (!current()) return;
    }
    if (_aiOff()) {
      askingCoach = false;
      notifyListeners();
      return;
    }
    // the answer shown belongs to its question: a new question clears the last answer, so a
    // Cancel (or Ask AI switched off) never leaves the earlier answer under the new question
    coachQuestion = q;
    coachAnswer = null;
    coachError = null;
    notifyListeners();
    try {
      final res = await services.ai.guitarCoach(
        question: q,
        category: category,
        instrument: instrument,
        detectedInstruments: ctx.detectedInstruments,
        songTitle: ctx.songTitle,
        artist: ctx.artist,
        chords: ctx.chords,
        key: ctx.key,
        capo: ctx.capo,
        tempoBpm: ctx.tempoBpm,
        language: language,
        shown: bound,
      );
      if (!current()) return;
      coachAnswer = res;
    } on Object catch (e) {
      if (!current()) return;
      coachError = aiErrorText(e);
    } finally {
      if (current()) {
        askingCoach = false;
        notifyListeners();
      }
    }
  }

  void cancelCoach() {
    if (!askingCoach) return;
    services.ai.cancel();
    _coachSeq++;
    askingCoach = false;
    notifyListeners();
  }

  void clearCoach() {
    coachQuestion = null;
    coachAnswer = null;
    coachError = null;
    notifyListeners();
  }

  String get strum => practiceState.strum ?? tips?.strumming ?? defaultStrum;
  static const defaultStrum = 'D DU UDU';

  /// [shown]: as in [askAiForSong].
  Future<void> askTips({ShownHelper? shown}) async {
    if (sheet == null || _aiTaken()) return;
    // the helper the window showed at the click, bound before the first await ([askAiForSong])
    final bound = shown ?? aiHelperShown;
    askingAi = true;
    final seq = ++_aiSeq, id = currentId;
    bool current() => !_disposed && seq == _aiSeq && currentId == id;
    notifyListeners();
    if (_aiUnknown) {
      await _aiCheck();
      if (!current()) return;
    }
    final s = sheet;
    if (s == null || _aiOff()) {
      askingAi = false;
      notifyListeners();
      return;
    }
    try {
      final t = await services.ai.beginnerTips(chords: s.played.distinctChords, key: s.soundingKey, tempoBpm: base?.tempo, capo: s.capo, shown: bound);
      if (!current()) return;
      tips = t;
      _savePractice(practiceState.copyWith(strum: t.strumming));
    } on Object catch (e) {
      if (current()) notice(aiErrorText(e));
    } finally {
      if (current()) {
        askingAi = false;
        notifyListeners();
      }
    }
  }

  /// [shown]: as in [askAiForSong].
  Future<void> askCheck({ShownHelper? shown}) async {
    final a = analysis;
    if (a == null || a.chords.isEmpty || _aiTaken()) return;
    // the helper the window showed at the click, bound before the first await ([askAiForSong])
    final bound = shown ?? aiHelperShown;
    askingAi = true;
    final seq = ++_aiSeq, id = currentId;
    bool current() => !_disposed && seq == _aiSeq && currentId == id && identical(analysis, a);
    notifyListeners();
    if (_aiUnknown) {
      await _aiCheck();
      if (!current()) {
        if (seq == _aiSeq && !_disposed) {
          askingAi = false;
          notifyListeners();
        }
        return;
      }
    }
    if (_aiOff()) {
      askingAi = false;
      notifyListeners();
      return;
    }
    try {
      final r = await services.ai.checkDetection(timeline: a.chords, key: a.key?.key, tempoBpm: a.tempoBpm > 0 ? a.tempoBpm : null, shown: bound);
      if (!current()) return;
      corrections = r;
      if (r.corrections.isEmpty) notice(tr('The AI found nothing to correct.'));
    } on Object catch (e) {
      if (current()) notice(aiErrorText(e));
    } finally {
      if (seq == _aiSeq && !_disposed) {
        askingAi = false;
        notifyListeners();
      }
    }
  }

  /// The AI's corrections put into the analysis (only by a click); a sheet without words is
  /// made again from it.
  void applyCorrections() {
    final id = currentId, r = corrections, a = analysis;
    if (id == null || r == null || a == null) return;
    // only the chords change: the melody, beats and key stay
    final fixed = a.copyWith(chords: r.applyTo(a.chords));
    library.writeAnalysis(id, fixed);
    final old = library.readSong(id);
    if (old == null || !songHasLyrics(old)) library.writeSong(id, _fromAnalysis(fixed, library.get(id)!));
    corrections = null;
    _reloadCurrent();
    notice(trf('{0} chords corrected.', [r.corrections.length]));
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
    final st = practiceState;
    final settings = services.settings.read();
    final speed = File(p.join(library.entryDir(currentId!), 'practice.json')).existsSync() ? st.speed : (settings['default_speed'] as int) / 100;
    // a saved speed outside Settings › Practice speed range plays clamped; the file keeps it
    final c = PracticeController(model: this, speed: speed, strum: strum, range: SpeedRange.of(settings['practice_speed_range']));
    if (st.loopStart != null && st.loopEnd != null) {
      c.loopA = st.loopStart;
      c.loopB = st.loopEnd;
    }
    practice = c;
    c.retime(this);
    // a song with a saved loop starts at its A
    final a = c.loopA;
    if (a != null && a < c.duration) c.position.value = a;
    try {
      final played = current = library.markPlayed(currentId!);
      // Last played sorts by it (after this build: the Practice page asks during its initState);
      // a list read or changed meanwhile already has it (markPlayed wrote it) and stays
      final epoch = _listEpoch;
      scheduleMicrotask(() {
        if (!_disposed && epoch == _listEpoch) _cacheEntry(played);
      });
    } on Object {
      // not remembered
    }
    return c;
  }

  String? _loadingId;
  Future<void>? _loadingTask;

  Future<void> _ensureLoaded([String? forId]) async {
    final id = forId ?? currentId;
    final audio = id == null ? null : library.audioFilePath(id);
    if (id == null || audio == null || _loaded == id) return;
    // Wait for a concurrent load of the same song (e.g. Play pressed while melody backfill loads).
    if (_loadingTask != null && _loadingId == id) return _loadingTask!;
    // A background melody job for a different song would occupy the engine's single job slot.
    if (_melodyTask != null && _melodyFor != id) await _stopMelody();
    if (_loadingTask != null) {
      try {
        await _loadingTask;
      } on Object {
        // previous load failed; proceed to load this song
      }
      if (_loaded == id) return;
    }
    _loadingId = id;
    final entry = library.get(id);
    final load = () async {
      await engine.loadFile(audio, destDir: library.entryDir(id), maxSeconds: entry == null ? maxImportSeconds : engineMaxSeconds(entry, maxImportMinutes));
      _loaded = id;
      if (mutedChannels.isNotEmpty) _mixSynced = false;
    }();
    _loadingTask = load;
    try {
      await load;
    } finally {
      if (identical(_loadingTask, load)) {
        _loadingTask = null;
        _loadingId = null;
      }
    }
  }

  void _savePracticeTiming({double? speed, double? loopA, double? loopB, bool clearLoop = false}) =>
      _savePractice(practiceState.copyWith(speed: speed, loopStart: loopA, loopEnd: loopB, clearLoop: clearLoop));

  // --- export -------------------------------------------------------------------------------------
  /// [pdf] and the sheet as played (.cho) into the export folder; returns the PDF's path.
  ///
  /// Both are new private files (`0600`) in the private export folder (pinned by its
  /// descriptor): `<title>.pdf`, else `<title> (2).pdf` …, never over a file, never through
  /// a symlink and never opening a FIFO.
  String export(List<int> pdf) {
    final folder = PrivateFolder.open(services.exportDir);
    try {
      final name = _safeName(current?.title ?? 'song');
      final cho = _exportChordPro();
      for (var n = 1; n < 1000; n++) {
        final stem = n == 1 ? name : '$name ($n)';
        if (folder.taken('$stem.pdf') || (cho != null && folder.taken('$stem.cho'))) continue;
        final FileIdentity? made;
        try {
          made = folder.writeNew('$stem.pdf', pdf);
        } on FileSystemException catch (e) {
          if (e.osError?.errorCode == 17) continue; // made meanwhile: the next number
          rethrow;
        }
        if (cho != null) {
          try {
            folder.writeNew('$stem.cho', utf8.encode(cho));
          } on FileSystemException catch (e) {
            // our own new PDF goes again (unlinkat in the pinned folder, and only while it is
            // still the file just written), so no half pair is left
            folder.removeIfSame('$stem.pdf', made);
            if (e.osError?.errorCode == 17) continue;
            rethrow;
          }
        }
        return p.join(folder.path, '$stem.pdf');
      }
      throw FileSystemException('too many files with this name', p.join(folder.path, '$name.pdf'));
    } finally {
      folder.close();
    }
  }

  /// The sheet as played, as ChordPro (with the solos as tab blocks), or null without a sheet.
  String? _exportChordPro() {
    final s = sheet;
    if (s != null) {
      // the solos as tab blocks after the chords, played as the sheet is (the core's export)
      final melody = analysis?.melody;
      final cho = ChordPro.write(
        s.played,
        melody: melody,
        melodyTranspose: melody == null ? null : options.transpose,
        capo: s.capo,
        simplifyTempoBpm: _easyTempo,
        barStarts: analysis?.downbeats ?? const [],
      );
      return cho;
    }
    return null;
  }

  static String _safeName(String s) {
    final t = dropInvisible(s).replaceAll(RegExp(r'[/\\\x00-\x1f\x7f-\x9f]'), ' ').trim();
    return t.isEmpty || t.startsWith('.') ? 'song' : (t.length > 80 ? t.substring(0, 80).trimRight() : t);
  }

  // --- tuner (Stimmung / Tone Tuning) -----------------------------------------------------------
  late TunerInstrument tunerInstrument;
  late TuningPreset tunerPreset;
  late int tunerA4Hz;
  bool tunerListening = false;
  bool tunerBusy = false;

  /// A `tuner_stop` waits for the engine's confirmation (the tuner still shows as on and busy).
  bool tunerStopping = false;
  Future<void>? _tunerStopTask;
  TunerEvent? tunerEvent;
  final TunerStabilizer _tunerStabilizer = TunerStabilizer();
  String? tunerError;
  int? tunerLockedString;
  bool tunerChromatic = false;
  final Set<int> tunerTunedStrings = {};
  int? tunerPlayingString;
  bool tunerRepeatTone = false;
  Timer? _tunerToneTimer;
  Timer? _tunerTailTimer;
  bool _tunerMicTail = false;
  int _tunerToneSeq = 0;
  int _tunerSessionSeq = 0;

  /// True while a reference tone is playing or within a short acoustic tail afterwards,
  /// preventing speaker feedback from falsely marking a string as tuned via the microphone.
  bool get tunerSuppressMic => tunerPlayingString != null || _tunerMicTail;

  /// Current stabilized pitch match from the live microphone, or `null` when idle/suppressed.
  TunerMatch? get tunerMatch => (tunerListening && !tunerSuppressMic) ? _tunerStabilizer.currentMatch : null;

  /// True when bridging a brief unvoiced frame dropout on a decaying string (e.g. high E4).
  bool get tunerHoldingDropout => tunerListening && !tunerSuppressMic && _tunerStabilizer.isHoldingDropout;

  void _startTunerMicTail() {
    _tunerTailTimer?.cancel();
    _tunerMicTail = true;
    _tunerStabilizer.reset();
    _tunerTailTimer = Timer(const Duration(milliseconds: 350), () {
      _tunerMicTail = false;
      _tunerTailTimer = null;
      if (!_disposed) notifyListeners();
    });
  }

  void setTunerInstrument(TunerInstrument inst) {
    if (tunerInstrument == inst) return;
    tunerInstrument = inst;
    tunerPreset = defaultPresetFor(inst);
    tunerLockedString = null;
    tunerTunedStrings.clear();
    _tunerStabilizer.reset();
    unawaited(stopTunerTone());
    _save('tuner_instrument', inst.id);
    _save('tuner_preset', tunerPreset.id);
    notifyListeners();
    if (_tunerRestartable) {
      unawaited(_restartTuner());
    }
  }

  void setTunerPreset(TuningPreset preset) {
    if (tunerPreset.id == preset.id) return;
    tunerInstrument = preset.instrument;
    tunerPreset = preset;
    if (tunerLockedString != null && tunerLockedString! >= preset.strings.length) {
      tunerLockedString = null;
    }
    tunerTunedStrings.clear();
    _tunerStabilizer.reset();
    unawaited(stopTunerTone());
    _save('tuner_instrument', preset.instrument.id);
    _save('tuner_preset', preset.id);
    notifyListeners();
    if (_tunerRestartable) {
      unawaited(_restartTuner());
    }
  }

  void setTunerA4Hz(int hz) {
    final clamped = hz.clamp(430, 450);
    if (tunerA4Hz == clamped) return;
    tunerA4Hz = clamped;
    _tunerStabilizer.reset();
    _save('tuner_a4_hz', clamped);
    notifyListeners();
    if (_tunerRestartable) {
      // restart live tuner with the new concert pitch
      unawaited(_restartTuner());
    }
  }

  /// A setting change restarts the tuner only while it listens and no stop is on its way: a
  /// value changed while a stop waits for the engine is only stored (it applies at the next
  /// start), so the microphone never reopens after Stop. During a restart's own stop the
  /// restart already on its way starts with the newest values.
  bool get _tunerRestartable => tunerListening && !tunerStopping && !_tunerMicStuck;

  Future<void> _restartTuner() async {
    if (!_tunerRestartable) return;
    // stopTuner() moves the session on by one: any other stop (Stop listening, leaving the
    // page, hiding the window) moves it further, and then the microphone stays closed
    final expected = _tunerSessionSeq + 1;
    await stopTuner();
    if (_disposed || windowHidden || _tunerSessionSeq != expected) return;
    await startTuner();
  }

  void setTunerLockedString(int? index) {
    final next = (index != null && index >= 0 && index < tunerPreset.strings.length) ? index : null;
    final wasChromatic = tunerChromatic;
    final changed = tunerLockedString != next || (tunerChromatic && (next != null || index == null));
    if (!changed) return;
    tunerLockedString = next;
    tunerChromatic = false;
    _tunerStabilizer.reset();
    notifyListeners();
    if (wasChromatic && _tunerRestartable) {
      unawaited(_restartTuner());
    }
  }

  void setTunerChromatic(bool enabled) {
    if (tunerChromatic == enabled) return;
    tunerChromatic = enabled;
    if (enabled) tunerLockedString = null;
    _tunerStabilizer.reset();
    notifyListeners();
    if (_tunerRestartable) {
      unawaited(_restartTuner());
    }
  }

  void setTunerRepeatTone(bool repeat) {
    if (tunerRepeatTone == repeat) return;
    tunerRepeatTone = repeat;
    // Keep any active _tunerToneTimer running so it still clears tunerPlayingString when the
    // current tone ends; it checks tunerRepeatTone when it fires.
    notifyListeners();
  }

  void markTunerStringTuned(int index) {
    if (index < 0 || index >= tunerPreset.strings.length) return;
    if (tunerTunedStrings.add(index)) notifyListeners();
  }

  void resetTunerProgress() {
    if (tunerTunedStrings.isEmpty) return;
    tunerTunedStrings.clear();
    notifyListeners();
  }

  Future<void> startTuner() async {
    if (tunerListening || tunerBusy || tunerStopping || _tunerMicStuck || _disposed) return;
    final seq = ++_tunerSessionSeq;
    tunerBusy = true;
    tunerError = null;
    notifyListeners();
    try {
      await practice?.pause();
      if (_disposed || seq != _tunerSessionSeq) return;
      // From here the engine may open the microphone, even when this request fails or times
      // out on our side: stopTuner() then still sends tuner_stop.
      _tunerMayRun = true;
      final range = tunerDetectionRange(
        tunerPreset,
        a4Hz: tunerA4Hz.toDouble(),
        chromatic: tunerChromatic,
      );
      await engine.tunerStart(
        a4Hz: tunerA4Hz.toDouble(),
        minHz: range.minHz,
        maxHz: range.maxHz,
      );
      if (_disposed || seq != _tunerSessionSeq) {
        // Only send a fallback stop if no newer tuner session is active/starting; otherwise
        // stopTuner() already ordered its stop before the newer start in the engine's FIFO queue.
        if (!tunerListening && !tunerBusy) unawaited(_beginTunerStop());
        return;
      }
      tunerListening = true;
      tunerEvent = null;
      _tunerStabilizer.reset();
    } on EngineError catch (e) {
      if (_disposed || seq != _tunerSessionSeq) return;
      // a timeout (or any other failure) may leave the microphone opening in the engine:
      // the engine handles requests in order, so this stop closes it once the start is done;
      // the start stays busy until the engine confirmed it (or was ended)
      await _stopAfterFailedStart();
      if (_disposed || seq != _tunerSessionSeq || _tunerMicStuck) return;
      tunerListening = false;
      tunerError = switch (e.code) {
        'no_audio_device' => tr('No microphone was found (PipeWire is needed). You can still tune by ear with the reference tones.'),
        'busy' => tr('Another audio recording is running right now.'),
        _ => e.message.isNotEmpty ? e.message : tr('Could not start the microphone tuner.'),
      };
    } on Object {
      if (_disposed || seq != _tunerSessionSeq) return;
      await _stopAfterFailedStart();
      if (_disposed || seq != _tunerSessionSeq || _tunerMicStuck) return;
      tunerListening = false;
      tunerError = tr('Could not start the microphone tuner.');
    } finally {
      if (seq == _tunerSessionSeq) tunerBusy = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// True from sending tuner_start until a tuner_stop was sent: the microphone may be open.
  bool _tunerMayRun = false;

  /// A `tuner_stop` was not confirmed and the engine process was not confirmed gone: the microphone
  /// may still be open, so the tuner stays on (with its error) and no start or restart
  /// goes out until a stop is confirmed, the engine closes it, or the process exits.
  bool _tunerMicStuck = false;

  /// The stop after a start of the current session that failed: the shared stop
  /// ([_beginTunerStop]), so a stopTuner() meanwhile joins it instead of sending a second
  /// `tuner_stop`; the start counts as busy until the engine confirmed it (or was ended).
  Future<void> _stopAfterFailedStart() => _beginTunerStop();

  /// `tuner_stop` until the engine confirms the microphone is closed (it answers only then). A
  /// stop that fails or is not answered in time ([defaultTunerStopTimeout]) never leaves the
  /// microphone open: the engine process is ended, and the microphone closes with it. Any answer
  /// counts, also `stopped: false`: the engine reads its commands one after the other and joins
  /// the microphone thread inside `tuner_stop` (engine/src/engine.rs `stop_tuner`), so no answer
  /// comes while the microphone is still open.
  Future<void> _confirmTunerStop(EngineBackend eng) async {
    try {
      await eng.tunerStop();
    } on Object {
      await _endEngineForTuner(eng);
      return;
    }
    _tunerMicConfirmedClosed(); // the engine confirmed: the microphone is closed
  }

  /// Ends [eng]'s process at once ([KillableEngine.killProcess]). Only a kill that answers true
  /// (the process has exited, its exit code is known) counts: the microphone closed with it, and
  /// [EngineClient] sends the real [EngineExitedEvent]. Anything else (false, an error, an engine
  /// without it) is no confirmation: no exit is synthesized, the engine is kept, and the tuner stays
  /// on with an error ([_tunerMicStuck]), so the window never says "off" while the
  /// microphone may be open, and no new start goes out.
  Future<void> _endEngineForTuner(EngineBackend eng) async {
    var killed = false;
    if (eng is KillableEngine) {
      try {
        killed = await (eng as KillableEngine).killProcess();
      } on Object {
        // not confirmed
      }
    }
    if (_disposed) return;
    if (killed) {
      _tunerMicConfirmedClosed();
      notice(tr('The audio engine stopped.'));
    } else {
      _tunerMicStuck = true;
      // a notice on every page, and a desktop notification while the window is hidden
      final text = tr('Could not stop the microphone: the engine did not exit. Close Maprisma Chords to end it.');
      notice(text);
      _tellHidden(tr('Maprisma Chords'), text);
    }
  }

  /// A tuner stop was not confirmed and the engine not confirmed gone ([_endEngineForTuner]):
  /// closing or hiding the window then quits the app (app.dart `_quitForStuckMicrophone`).
  bool get tunerMicStuck => _tunerMicStuck;

  /// Ends the engine (quit, TERM, then KILL: [EngineClient.dispose]) before the app quits while
  /// [tunerMicStuck].
  Future<void> endEngine() async {
    final eng = _engine;
    if (eng != null) await eng.dispose();
  }

  /// A confirmed stop, the engine's own [TunerStoppedEvent], or a real engine exit: the microphone
  /// is closed, an unconfirmed stop ([_tunerMicStuck]) and its error are over.
  void _tunerMicConfirmedClosed() {
    if (!_tunerMicStuck) return;
    _tunerMicStuck = false;
    if (tunerError == tr('Could not stop the microphone: the engine did not exit. Close Maprisma Chords to end it.')) {
      tunerError = null;
    }
  }

  /// Stops the microphone tuner. The tuner stays on ([tunerListening]) and busy ([tunerStopping])
  /// until the engine confirmed the stop — or, when it does not, until the engine process was
  /// ended: the window never says "off" while the microphone may be open. A second stop while one
  /// is on its way waits for that one.
  Future<void> stopTuner() async {
    final wasActive = tunerListening || tunerBusy || _tunerMayRun;
    _tunerSessionSeq++;
    if (!wasActive) return;
    await _beginTunerStop();
  }

  /// The one stop on its way ([_tunerStopTask]): every stop (Stop, leaving the page, hiding the
  /// window, a restart, the stop after a failed or stale start) starts it or joins it. Until it
  /// ends the tuner is busy and stopping: no start, no readings, no restart.
  Future<void> _beginTunerStop() {
    var task = _tunerStopTask;
    if (task == null) {
      _tunerMayRun = false;
      tunerStopping = true;
      tunerBusy = true;
      tunerEvent = null;
      _tunerStabilizer.reset();
      if (!_disposed) notifyListeners();
      final done = Completer<void>();
      _tunerStopTask = task = done.future;
      unawaited(_runTunerStop(_engine, done));
    }
    return task;
  }

  Future<void> _runTunerStop(EngineBackend? eng, Completer<void> done) async {
    try {
      if (eng != null) await _confirmTunerStop(eng);
    } on Object {
      // _confirmTunerStop ended the engine already; the state clears below
    } finally {
      _tunerStopTask = null;
      tunerStopping = false;
      if (_tunerMicStuck) {
        // not confirmed (_endEngineForTuner): the microphone may be open, the tuner stays on
        tunerListening = true;
        tunerError = tr('Could not stop the microphone: the engine did not exit. Close Maprisma Chords to end it.');
      } else {
        tunerListening = false;
      }
      tunerBusy = false;
      tunerEvent = null;
      _tunerStabilizer.reset();
      if (!_disposed) notifyListeners();
      done.complete();
    }
  }

  Future<void> toggleTuner() => tunerListening ? stopTuner() : startTuner();

  Future<void> playTunerString(int index, {double duration = 2.2}) async {
    // not while a tuner stop is unconfirmed: that engine does not answer, and its error stays
    if (_disposed || _tunerMicStuck || index < 0 || index >= tunerPreset.strings.length) return;
    final string = tunerPreset.strings[index];
    final hz = string.hz(a4Hz: tunerA4Hz.toDouble());
    final seq = ++_tunerToneSeq;
    _tunerToneTimer?.cancel();
    _tunerToneTimer = null;
    tunerPlayingString = index;
    _tunerStabilizer.reset();
    tunerError = null;
    notifyListeners();
    try {
      await engine.playTone(hz: hz, instrument: tunerInstrument.toneInstrument, duration: duration);
      if (_disposed || seq != _tunerToneSeq) return;
      _tunerToneTimer = Timer(Duration(milliseconds: (duration * 1000).round() + 120), () {
        if (_disposed || seq != _tunerToneSeq) return;
        if (tunerRepeatTone && tunerPlayingString == index) {
          unawaited(playTunerString(index, duration: duration));
        } else {
          tunerPlayingString = null;
          _startTunerMicTail();
          notifyListeners();
        }
      });
    } on EngineError catch (e) {
      if (_disposed || seq != _tunerToneSeq) return;
      tunerPlayingString = null;
      tunerError = e.code == 'no_audio_device' ? tr('No audio output device is available.') : (e.message.isNotEmpty ? e.message : tr('Could not play the reference tone.'));
      notifyListeners();
    } on Object {
      if (_disposed || seq != _tunerToneSeq) return;
      tunerPlayingString = null;
      notifyListeners();
    }
  }

  Future<void> stopTunerTone() async {
    _tunerToneSeq++;
    _tunerToneTimer?.cancel();
    _tunerToneTimer = null;
    final wasPlaying = tunerPlayingString != null;
    tunerPlayingString = null;
    if (wasPlaying) {
      _startTunerMicTail();
    }
    if (wasPlaying && !_disposed) notifyListeners();
    try {
      await _engine?.stopTone();
    } on Object {
      // ignore if engine isn't started yet
    }
  }

  /// Stops microphone capture and any reference tone (e.g. when leaving the Tuner page or hiding the window).
  Future<void> stopTunerSession() async {
    // the microphone first: stopTuner() ends the session and queues tuner_stop at once,
    // not behind the tone's stop request
    final mic = stopTuner();
    final tone = stopTunerTone();
    await Future.wait([mic, tone]);
  }

  // --- Rhythm Practice & Rhythm Presets Library --------------------------------------------------

  /// All available rhythm presets (built-in examples + user/extracted/AI/web presets).
  List<RhythmPreset> allRhythmPresets = List<RhythmPreset>.unmodifiable(builtInRhythmPresets);

  /// Active rhythm preset loaded in the Rhythm Practice page (may carry unsaved live edits).
  RhythmPreset activeRhythm = builtInRhythmPresets.first;

  /// Whether [activeRhythm] has been modified since selecting/saving.
  bool rhythmDirty = false;

  /// High-frequency sequencer tick notifier (~40 Hz) consumed ONLY by the Rhythm stage painter
  /// so the rest of the app never rebuilds while a groove plays.
  final ValueNotifier<RhythmTickEvent?> rhythmTick = ValueNotifier<RhythmTickEvent?>(null);

  bool rhythmPlaying = false;
  bool rhythmBusy = false;
  String? rhythmError;
  int rhythmCountInBars = 0;
  bool rhythmRampEnabled = false;
  double rhythmRampTargetBpm = 140.0;
  double rhythmRampStepBpm = 5.0;
  int rhythmRampEveryBars = 4;
  String rhythmChordName = 'Em';
  final Map<String, bool> rhythmMutes = {
    'strum': false,
    'kick': false,
    'snare': false,
    'hat': false,
    'click': false,
  };
  final Map<String, double> rhythmVolumes = {
    'strum': 0.85,
    'kick': 0.90,
    'snare': 0.85,
    'hat': 0.65,
    'click': 0.55,
  };
  int _rhythmSeq = 0;
  bool rhythmImportingWeb = false;

  /// Active percussion sound kit identifier (`'acoustic'`, `'cajon'`, `'latin'`, `'jazz'`, `'electronic'`, `'woodblock'`, `'tabla'`, `'djembe'`, `'darbuka'`, `'taiko'`).
  String get rhythmKit => activeRhythm.kit;

  /// Practice chord options for guitar strumming synthesis on the Rhythm page.
  static const rhythmChordChoices = <String>['Em', 'G', 'Am', 'C', 'D', 'A', 'E', 'Dm', 'Ebm'];

  /// Standard guitar open-string MIDI pitches (E2 A2 D3 G3 B3 E4) mapped to Hz for [rhythmChordName].
  List<double> get rhythmChordFreqs {
    const openMidi = [40, 45, 50, 55, 59, 64];
    final chord = Chord.tryParse(rhythmChordName);
    final shape = chord == null ? null : GuitarShapes.shapeFor(chord);
    if (shape == null) {
      return const [82.41, 123.47, 164.81, 196.0, 246.94, 329.63]; // open Em
    }
    final freqs = <double>[];
    for (var i = 0; i < 6 && i < shape.frets.length; i++) {
      final fret = shape.frets[i];
      if (fret < 0) continue;
      final midi = openMidi[i] + fret;
      freqs.add(440.0 * pow(2.0, (midi - 69) / 12.0));
    }
    return freqs.isEmpty ? const [82.41, 123.47, 164.81, 196.0, 246.94, 329.63] : freqs;
  }

  Map<String, Object?>? get _rhythmRampPayload {
    if (!rhythmRampEnabled) return null;
    if ((rhythmRampTargetBpm - activeRhythm.bpm).abs() < 1.0) return null;
    return {
      'target_bpm': rhythmRampTargetBpm.clamp(rhythmBpmMin, rhythmBpmMax),
      'step_bpm': rhythmRampStepBpm.clamp(1.0, 40.0),
      'every_bars': rhythmRampEveryBars.clamp(1, 16),
    };
  }

  /// Refreshes [allRhythmPresets] from disk + built-in examples.
  void refreshRhythms() {
    try {
      allRhythmPresets = List<RhythmPreset>.unmodifiable(rhythms.list());
    } on Object {
      allRhythmPresets = List<RhythmPreset>.unmodifiable(builtInRhythmPresets);
    }
    // Keep activeRhythm in sync with library favourite flag if unmodified.
    if (!rhythmDirty) {
      final match = allRhythmPresets.where((p) => p.id == activeRhythm.id).firstOrNull;
      if (match != null) activeRhythm = match;
    }
    notifyListeners();
  }

  /// Filters [allRhythmPresets] using query, source, style, and favourites (used by Library).
  List<RhythmPreset> filteredRhythmPresets({
    String query = '',
    RhythmSource? source,
    String? style,
    bool favouritesOnly = false,
  }) {
    final q = query.trim().toLowerCase();
    final st = style?.trim().toLowerCase();
    return [
      for (final p in allRhythmPresets)
        if ((!favouritesOnly || p.favourite) &&
            (source == null || p.source == source) &&
            (st == null || st.isEmpty || p.style.toLowerCase() == st) &&
            (q.isEmpty ||
                p.name.toLowerCase().contains(q) ||
                p.description.toLowerCase().contains(q) ||
                p.style.toLowerCase().contains(q) ||
                p.timeSignatureLabel.contains(q) ||
                p.tags.any((t) => t.toLowerCase().contains(q))))
          p,
    ];
  }

  void selectRhythm(RhythmPreset preset, {bool openPage = false}) {
    activeRhythm = preset;
    rhythmDirty = false;
    rhythmError = null;
    if (rhythmRampTargetBpm < preset.bpm) {
      rhythmRampTargetBpm = (preset.bpm + 20).clamp(rhythmBpmMin, rhythmBpmMax);
    }
    try {
      rhythms.touchPlayed(preset.id);
    } on Object {
      // ignore
    }
    if (rhythmPlaying) {
      unawaited(_pushRhythmUpdate(full: true));
    }
    notifyListeners();
    if (openPage) onOpenPage?.call('rhythm');
  }

  void _onRhythmTick(RhythmTickEvent e) {
    if (!e.playing) {
      if (rhythmPlaying && !rhythmBusy) {
        rhythmPlaying = false;
        rhythmTick.value = null;
        notifyListeners();
      }
      return;
    }
    if (!rhythmPlaying) return;
    rhythmTick.value = e;
    // If BPM ramped on the engine, reflect the new BPM in the active UI state cleanly.
    if ((e.bpm - activeRhythm.bpm).abs() >= 0.4 && e.bpm >= rhythmBpmMin && e.bpm <= rhythmBpmMax) {
      activeRhythm = activeRhythm.copyWith(bpm: e.bpm);
      notifyListeners();
    }
  }

  void _onRhythmStopped(RhythmStoppedEvent e) {
    if (!rhythmPlaying) return;
    rhythmPlaying = false;
    rhythmTick.value = null;
    rhythmError = tr('Audio output stopped responding.');
    notifyListeners();
  }

  Future<void> startRhythm() async {
    if (rhythmPlaying || rhythmBusy || _disposed) return;
    final seq = ++_rhythmSeq;
    rhythmBusy = true;
    rhythmError = null;
    notifyListeners();
    try {
      if (practice?.playing == true) await practice!.pause();
      if (tunerListening || tunerPlayingString != null) await stopTunerSession();
      if (_disposed || seq != _rhythmSeq) return;
      final p = activeRhythm;
      await engine.rhythmStart(
        bpm: p.bpm,
        beatsPerBar: p.beatsPerBar,
        beatUnit: p.beatUnit,
        subdivision: p.subdivision,
        swing: p.swing,
        countInBars: rhythmCountInBars,
        steps: p.toEngineStepsJson(),
        mutes: Map<String, bool>.of(rhythmMutes),
        volumes: Map<String, double>.of(rhythmVolumes),
        chordFreqs: rhythmChordFreqs,
        ramp: _rhythmRampPayload,
        kit: p.kit,
      );
      if (_disposed || seq != _rhythmSeq) {
        // a newer start is running or starting: its rhythm must not be stopped by this one
        if (!rhythmPlaying && !rhythmBusy) unawaited(_engine?.rhythmStop().catchError((_) {}));
        return;
      }
      rhythmPlaying = true;
      rhythmTick.value = RhythmTickEvent(
        playing: true,
        countingIn: rhythmCountInBars > 0,
        bar: rhythmCountInBars > 0 ? 0 : 1,
        beat: 1,
        step: 0,
        stepProgress: 0.0,
        bpm: p.bpm,
      );
    } on EngineError catch (e) {
      if (_disposed || seq != _rhythmSeq) return;
      rhythmPlaying = false;
      rhythmError = switch (e.code) {
        'no_audio_device' => tr('No audio output device is available.'),
        'busy' => tr('Another audio recording is running right now.'),
        _ => e.message.isNotEmpty ? e.message : tr('Could not start rhythm playback.'),
      };
    } on Object {
      if (_disposed || seq != _rhythmSeq) return;
      rhythmPlaying = false;
      rhythmError = tr('Could not start rhythm playback.');
    } finally {
      if (seq == _rhythmSeq) rhythmBusy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> stopRhythm() async {
    final wasActive = rhythmPlaying || rhythmBusy;
    _rhythmSeq++;
    rhythmPlaying = false;
    rhythmBusy = false;
    rhythmTick.value = null;
    if (wasActive && !_disposed) notifyListeners();
    try {
      await _engine?.rhythmStop();
    } on Object {
      // engine may not be started yet
    }
  }

  Future<void> toggleRhythm() => rhythmPlaying ? stopRhythm() : startRhythm();

  Future<void> stopRhythmSession() => stopRhythm();

  /// Coalesced live updates ([_pushRhythmUpdate]): the parts still to send, and whether the one
  /// runner that sends them is at work.
  final Set<_RhythmPart> _rhythmPushPending = {};
  bool _rhythmPushRunning = false;

  /// Coalesced `rhythm_update`: the asked parts join one pending set, and a single runner sends
  /// them one request at a time, each built from the state at send time (latest values win). A
  /// slider dragged while the engine is slow leaves at most one request in flight and one pending
  /// set, never a pile of requests. A call while the runner is busy returns at once (the runner
  /// sends its parts next).
  Future<void> _pushRhythmUpdate({
    bool full = false,
    bool includeBpm = false,
    bool includeSwing = false,
    bool includeSteps = false,
    bool includeMutes = false,
    bool includeChord = false,
    bool includeRamp = false,
    bool includeKit = false,
  }) async {
    for (final (part, on) in [
      (_RhythmPart.full, full),
      (_RhythmPart.bpm, includeBpm),
      (_RhythmPart.swing, includeSwing),
      (_RhythmPart.steps, includeSteps),
      (_RhythmPart.mutes, includeMutes),
      (_RhythmPart.chord, includeChord),
      (_RhythmPart.ramp, includeRamp),
      (_RhythmPart.kit, includeKit),
    ]) {
      if (on) _rhythmPushPending.add(part);
    }
    if (_rhythmPushRunning) return;
    _rhythmPushRunning = true;
    try {
      while (_rhythmPushPending.isNotEmpty && !_disposed) {
        final parts = Set<_RhythmPart>.of(_rhythmPushPending);
        _rhythmPushPending.clear();
        await _sendRhythmUpdate(parts);
      }
    } finally {
      _rhythmPushRunning = false;
    }
  }

  Future<void> _sendRhythmUpdate(Set<_RhythmPart> parts) async {
    if (!rhythmPlaying || _disposed) return;
    final p = activeRhythm;
    final full = parts.contains(_RhythmPart.full);
    final includeBpm = parts.contains(_RhythmPart.bpm);
    final includeSwing = parts.contains(_RhythmPart.swing);
    final includeSteps = parts.contains(_RhythmPart.steps);
    final includeMutes = parts.contains(_RhythmPart.mutes);
    final includeChord = parts.contains(_RhythmPart.chord);
    final includeRamp = parts.contains(_RhythmPart.ramp);
    final includeKit = parts.contains(_RhythmPart.kit);
    try {
      final rampPayload = _rhythmRampPayload;
      final ok = await engine.rhythmUpdate(
        bpm: (full || includeBpm) ? p.bpm : null,
        beatsPerBar: full ? p.beatsPerBar : null,
        beatUnit: full ? p.beatUnit : null,
        subdivision: full ? p.subdivision : null,
        swing: (full || includeSwing) ? p.swing : null,
        steps: (full || includeSteps) ? p.toEngineStepsJson() : null,
        mutes: (full || includeMutes) ? Map<String, bool>.of(rhythmMutes) : null,
        volumes: full ? Map<String, double>.of(rhythmVolumes) : null,
        chordFreqs: (full || includeChord) ? rhythmChordFreqs : null,
        ramp: (full || includeRamp) ? rampPayload : null,
        clearRamp: (full || includeRamp) && rampPayload == null,
        kit: (full || includeKit) ? p.kit : null,
      );
      if (!ok && rhythmPlaying && !rhythmBusy && !_disposed) {
        rhythmPlaying = false;
        rhythmTick.value = null;
        notifyListeners();
      }
    } on Object {
      // ignore transient update failure
    }
  }

  void setRhythmBpm(double bpm) {
    final clamped = bpm.clamp(rhythmBpmMin, rhythmBpmMax);
    if ((activeRhythm.bpm - clamped).abs() < 0.05) return;
    activeRhythm = activeRhythm.copyWith(bpm: clamped);
    rhythmDirty = true;
    notifyListeners();
    if (rhythmPlaying) unawaited(_pushRhythmUpdate(includeBpm: true));
  }

  void setRhythmSwing(double swing) {
    final clamped = swing.clamp(0.0, 0.5);
    if ((activeRhythm.swing - clamped).abs() < 0.005) return;
    activeRhythm = activeRhythm.copyWith(swing: clamped);
    rhythmDirty = true;
    notifyListeners();
    if (rhythmPlaying) unawaited(_pushRhythmUpdate(includeSwing: true));
  }

  void setRhythmCountIn(int bars) {
    final c = bars.clamp(0, 2);
    if (rhythmCountInBars == c) return;
    rhythmCountInBars = c;
    notifyListeners();
  }

  void setRhythmRamp({bool? enabled, double? targetBpm, double? stepBpm, int? everyBars}) {
    if (enabled != null) rhythmRampEnabled = enabled;
    if (targetBpm != null) rhythmRampTargetBpm = targetBpm.clamp(rhythmBpmMin, rhythmBpmMax);
    if (stepBpm != null) rhythmRampStepBpm = stepBpm.clamp(1.0, 40.0);
    if (everyBars != null) rhythmRampEveryBars = everyBars.clamp(1, 16);
    notifyListeners();
    if (rhythmPlaying) unawaited(_pushRhythmUpdate(includeRamp: true));
  }

  void setRhythmChord(String chordName) {
    if (rhythmChordName == chordName) return;
    rhythmChordName = chordName;
    notifyListeners();
    if (rhythmPlaying) unawaited(_pushRhythmUpdate(includeChord: true));
  }

  void setRhythmKit(String kit) {
    final nextKit = RhythmKit.parse(kit).id;
    if (activeRhythm.kit == nextKit) return;
    activeRhythm = activeRhythm.copyWith(kit: nextKit);
    rhythmDirty = true;
    notifyListeners();
    if (rhythmPlaying) {
      unawaited(_pushRhythmUpdate(includeKit: true));
    } else {
      unawaited(previewRhythmHit('snare', kit: nextKit));
    }
  }

  void toggleRhythmMute(String lane) {
    if (!rhythmMutes.containsKey(lane)) return;
    rhythmMutes[lane] = !(rhythmMutes[lane] ?? false);
    notifyListeners();
    if (rhythmPlaying) unawaited(_pushRhythmUpdate(includeMutes: true));
  }

  void setRhythmTimeSignature(TimeSignature ts) {
    if (activeRhythm.beatsPerBar == ts.beatsPerBar && activeRhythm.beatUnit == ts.beatUnit) return;
    final sub = ts.beatUnit == 8
        ? 1
        : (activeRhythm.beatUnit == 8 ? 2 : activeRhythm.subdivision);
    final oldPerBar = activeRhythm.stepsPerBar;
    final newPerBar = ts.beatsPerBar * sub;
    final old = activeRhythm.steps;
    final nextSteps = <RhythmStep>[];
    for (var bar = 0; bar < activeRhythm.bars; bar++) {
      for (var inBar = 0; inBar < newPerBar; inBar++) {
        final isDownbeat = inBar == 0;
        final isBeat = inBar % sub == 0;
        final srcIdx = bar * oldPerBar + inBar;
        if (inBar < oldPerBar && srcIdx < old.length) {
          nextSteps.add(old[srcIdx]);
        } else {
          final isSecondary = isBeat && (inBar ~/ sub) + 1 == ts.secondaryAccentBeat;
          nextSteps.add(
            RhythmStep(
              strum: isDownbeat ? StrumStroke.down : StrumStroke.rest,
              kick: isDownbeat ? 0.9 : 0.0,
              hat: isBeat ? 0.6 : 0.0,
              click: isDownbeat ? 1.0 : (isBeat ? (isSecondary ? 0.8 : 0.65) : 0.0),
              accent: isDownbeat || isSecondary,
            ),
          );
        }
      }
    }
    activeRhythm = activeRhythm.copyWith(
      beatsPerBar: ts.beatsPerBar,
      beatUnit: ts.beatUnit,
      subdivision: sub,
      steps: nextSteps,
    );
    rhythmDirty = true;
    notifyListeners();
    if (rhythmPlaying) unawaited(_pushRhythmUpdate(full: true));
  }

  void setRhythmSubdivision(int sub) {
    final c = sub.clamp(1, 4);
    if (activeRhythm.subdivision == c) return;
    final newPerBar = activeRhythm.beatsPerBar * c;
    final oldSub = activeRhythm.subdivision;
    final oldPerBar = activeRhythm.stepsPerBar;
    final oldSteps = activeRhythm.steps;
    final nextSteps = <RhythmStep>[];
    for (var bar = 0; bar < activeRhythm.bars; bar++) {
      for (var inBar = 0; inBar < newPerBar; inBar++) {
        final beatIdx = inBar ~/ c;
        final subIdx = inBar % c;
        if ((subIdx * oldSub) % c == 0) {
          final srcSub = (subIdx * oldSub) ~/ c;
          final mappedOld = bar * oldPerBar + beatIdx * oldSub + srcSub;
          if (mappedOld < oldSteps.length) {
            nextSteps.add(oldSteps[mappedOld]);
            continue;
          }
        }
        nextSteps.add(RhythmStep(click: 0.0));
      }
    }
    activeRhythm = activeRhythm.copyWith(subdivision: c, steps: nextSteps);
    rhythmDirty = true;
    notifyListeners();
    if (rhythmPlaying) unawaited(_pushRhythmUpdate(full: true));
  }

  void updateRhythmStep(int index, RhythmStep step, {String? previewKind}) {
    if (index < 0 || index >= activeRhythm.steps.length) return;
    final list = List<RhythmStep>.of(activeRhythm.steps);
    list[index] = step;
    activeRhythm = activeRhythm.copyWith(steps: list);
    rhythmDirty = true;
    notifyListeners();
    if (rhythmPlaying) {
      unawaited(_pushRhythmUpdate(includeSteps: true));
    } else if (previewKind != null) {
      unawaited(previewRhythmHit(previewKind));
    }
  }

  Future<void> previewRhythmHit(String kind, {double velocity = 0.85, String? kit}) async {
    if (_disposed || !rhythmPreviewKinds.contains(kind)) return;
    try {
      await engine.rhythmPreviewHit(
        kind: kind,
        velocity: velocity,
        chordFreqs: rhythmChordFreqs,
        kit: kit ?? activeRhythm.kit,
      );
    } on Object {
      // ignore if audio unavailable
    }
  }

  /// Auditions a strummed chord at the given string/note frequencies (Hz) via the engine's
  /// Karplus–Strong strum preview (`strum_d`).
  Future<void> previewChordFreqs(List<double> freqs, {double velocity = 0.88}) async {
    if (_disposed) return;
    final valid = [
      for (final f in freqs)
        if (f.isFinite && f >= 25.0 && f <= 2000.0) f,
    ].take(6).toList();
    if (valid.isEmpty) return;
    try {
      await engine.rhythmPreviewHit(
        kind: 'strum_d',
        velocity: velocity,
        chordFreqs: valid,
      );
    } on Object {
      // ignore if audio unavailable
    }
  }

  /// Plays a woodblock count-in click (`click_accent` on beat 1, `click` on beats 2..N).
  Future<void> previewCountInBeat(int beat) async {
    if (_disposed) return;
    final kind = beat <= 1 ? 'click_accent' : 'click';
    try {
      await engine.rhythmPreviewHit(
        kind: kind,
        velocity: beat <= 1 ? 0.92 : 0.75,
        kit: 'woodblock',
      );
    } on Object {
      // ignore if engine or audio is unavailable
    }
  }

  /// Saves [activeRhythm] to [RhythmLibrary] (creating a new user copy when saving over a built-in
  /// or when [asNew] is true).
  RhythmPreset? saveActiveRhythm({String? name, String? style, bool asNew = false}) {
    final makeNew = asNew || activeRhythm.isBuiltIn;
    final next = activeRhythm.copyWith(
      id: makeNew ? rhythms.generateId() : activeRhythm.id,
      name: (name != null && clipLine(name, maxRhythmNameChars).isNotEmpty)
          ? clipLine(name, maxRhythmNameChars)
          : activeRhythm.name,
      style: (style != null && clipLine(style, 32).isNotEmpty) ? clipLine(style, 32) : activeRhythm.style,
      source: makeNew && activeRhythm.isBuiltIn ? RhythmSource.custom : activeRhythm.source,
      addedAt: makeNew ? DateTime.now().toUtc() : activeRhythm.addedAt,
    );
    try {
      final saved = rhythms.save(next);
      activeRhythm = saved;
      rhythmDirty = false;
      refreshRhythms();
      notice(trf('Saved rhythm preset “{0}”.', [saved.name]));
      return saved;
    } on Object {
      notice(tr('Could not save the setting.'));
      return null;
    }
  }

  RhythmPreset? saveRhythmPreset(RhythmPreset preset, {bool openPage = false}) {
    final next = preset.isBuiltIn
        ? preset.copyWith(id: rhythms.generateId(), source: RhythmSource.custom, addedAt: DateTime.now().toUtc())
        : preset;
    try {
      final saved = rhythms.save(next);
      activeRhythm = saved;
      rhythmDirty = false;
      refreshRhythms();
      if (openPage) onOpenPage?.call('rhythm');
      return saved;
    } on Object {
      notice(tr('Could not save the setting.'));
      return null;
    }
  }

  void deleteRhythmPreset(String id) {
    final target = allRhythmPresets.where((p) => p.id == id).firstOrNull;
    if (target == null || target.isBuiltIn) return;
    rhythms.delete(id);
    if (activeRhythm.id == id) {
      activeRhythm = builtInRhythmPresets.first;
      rhythmDirty = false;
    }
    refreshRhythms();
    notice(
      trf('Removed “{0}”.', [target.name]),
      action: tr('Undo'),
      onAction: () {
        try {
          rhythms.restore(id);
          refreshRhythms();
        } on Object {
          // ignore if already purged
        }
      },
    );
  }

  void toggleRhythmFavourite(String id) {
    rhythms.toggleFavourite(id);
    refreshRhythms();
  }

  /// Extracts a playable Rhythm Preset from song [songId]'s analysis and saves it to Library.
  RhythmPreset? extractRhythmFromSong(String songId, {bool openRhythmPage = true}) {
    final entry = library.get(songId);
    final a = library.readAnalysis(songId);
    if (entry == null || a == null) {
      notice(tr('No beat analysis is available for this song yet.'));
      return null;
    }
    final ps = library.readPractice(songId);
    final ts = ps.timeSignature ?? a.timeSignature;
    final extracted = extractRhythmPreset(
      title: entry.title,
      analysis: a,
      songId: entry.id,
      style: entry.style,
      existingStrum: ps.strum,
      tempoFactor: ps.tempoFactor,
      overrideBeatsPerBar: ts?.beatsPerBar,
      overrideBeatUnit: ts?.beatUnit,
    );
    final saved = rhythms.save(extracted.copyWith(id: rhythms.generateId()));
    activeRhythm = saved;
    rhythmDirty = false;
    refreshRhythms();
    notice(trf('Extracted rhythm “{0}” ({1}, {2} BPM).', [saved.name, saved.timeSignatureLabel, saved.bpm.round()]));
    if (openRhythmPage) onOpenPage?.call('rhythm');
    return saved;
  }

  RhythmPreset? extractRhythmFromCurrentSong({bool openRhythmPage = true}) {
    final id = currentId;
    if (id == null) return null;
    return extractRhythmFromSong(id, openRhythmPage: openRhythmPage);
  }

  /// Installs all presets from a curated [WebRhythmPack] into the user's Library.
  List<RhythmPreset> installWebRhythmPack(WebRhythmPack pack) {
    final installed = <RhythmPreset>[];
    try {
      for (final p in pack.previewPresets) {
        final saved = rhythms.save(
          p.copyWith(
            id: rhythms.generateId(),
            source: RhythmSource.web,
            sourceUrl: pack.url,
            addedAt: DateTime.now().toUtc(),
          ),
        );
        installed.add(saved);
      }
    } on Object {
      notice(tr('Could not save the setting.'));
    }
    if (installed.isNotEmpty) {
      activeRhythm = installed.first;
      rhythmDirty = false;
      refreshRhythms();
      notice(trf('Added {0} rhythm presets from “{1}”.', [installed.length, pack.name]));
    }
    return installed;
  }

  /// Safely downloads and imports rhythm preset(s) from an HTTPS JSON URL.
  Future<List<RhythmPreset>> importRhythmFromUrl(String rawUrl) async {
    if (rhythmImportingWeb) return const []; // one download at a time (Enter pressed twice)
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null) {
      notice(tr('Enter a valid https:// rhythm preset URL.'));
      return const [];
    }
    rhythmImportingWeb = true;
    notifyListeners();
    try {
      final fetched = await fetchRhythmPresetsFromUrl(uri);
      if (_disposed) return const [];
      final saved = await rhythms.importInBackground(fetched, source: RhythmSource.web, sourceUrl: uri.toString());
      if (_disposed) return saved;
      if (saved.isNotEmpty) {
        activeRhythm = saved.first;
        rhythmDirty = false;
        refreshRhythms();
        notice(trf('Imported {0} rhythm preset(s) from web.', [saved.length]));
      }
      return saved;
    } on RhythmError catch (e) {
      notice(e.message);
      return const [];
    } on Object {
      notice(tr('Could not download rhythm presets from that URL.'));
      return const [];
    } finally {
      rhythmImportingWeb = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Imports one or more rhythm presets from a JSON string (file drop / file picker / paste);
  /// the presets are written on a background isolate.
  Future<List<RhythmPreset>> importRhythmJson(String rawJson, {RhythmSource source = RhythmSource.file}) async {
    try {
      final parsed = parseRhythmImportJson(rawJson, defaultSource: source);
      final saved = await rhythms.importInBackground(parsed, source: source);
      if (_disposed) return saved;
      if (saved.isNotEmpty) {
        activeRhythm = saved.first;
        rhythmDirty = false;
        refreshRhythms();
        notice(trf('Imported {0} rhythm preset(s).', [saved.length]));
      }
      return saved;
    } on Object {
      notice(tr('That file is not a valid rhythm preset JSON.'));
      return const [];
    }
  }

  /// Exports a rhythm preset to `~/Documents/Maprisma Chords/<name>.rhythm.json` (a new
  /// private file, `<name> (2).rhythm.json` … when the name is taken; never over a file).
  String? exportRhythmPreset(RhythmPreset preset) {
    try {
      final file = saveRhythmExport(services.exportDir, preset);
      notice(trf('Exported rhythm to {0}', [file]));
      return file;
    } on Object catch (e) {
      notice(exportFolderProblem(e, services.exportDir) ?? tr('Could not export the rhythm preset.'));
      return null;
    }
  }

  /// Auditions an Ask AI-generated rhythm preset directly without saving yet.
  Future<void> auditionRhythmPreset(RhythmPreset preset) async {
    if (rhythmPlaying && activeRhythm.id == preset.id) {
      await stopRhythm();
      return;
    }
    activeRhythm = preset;
    rhythmDirty = true;
    notifyListeners();
    if (rhythmPlaying) {
      await _pushRhythmUpdate(full: true);
    } else {
      await startRhythm();
    }
  }

  /// Saves an Ask AI-generated rhythm preset to Library and optionally opens Rhythm Practice.
  RhythmPreset saveAiRhythmPreset(RhythmPreset preset, {bool openPage = true}) {
    final saved = rhythms.save(
      preset.copyWith(
        id: rhythms.generateId(),
        source: RhythmSource.ai,
        addedAt: DateTime.now().toUtc(),
      ),
    );
    activeRhythm = saved;
    rhythmDirty = false;
    refreshRhythms();
    notice(trf('Saved rhythm preset “{0}”.', [saved.name]));
    if (openPage) onOpenPage?.call('rhythm');
    return saved;
  }

  bool _disposed = false;

  /// Nothing is told once the window is gone: an import, a look-up or a helper check that ends
  /// after [dispose] never reaches the listeners (no "used after being disposed" error).
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    // any running import stops with the window, as with Cancel: its later steps return on
    // `cancelled` (nothing is analysed, opened or announced) and its half-made song is removed
    // (the engine itself is disposed below)
    final j = job;
    if (j != null && !j.cancelled) {
      j.cancelled = true;
      if (j.stage != 'ai') _discard(j.entryId);
    }
    // a running AI request stops with the window (its late reply is dropped by _disposed)
    if (aiBusy) {
      try {
        services.ai.cancel();
      } on Object {
        // nothing running
      }
    }
    _outsideCooling?.cancel();
    _tunerToneTimer?.cancel();
    _tunerTailTimer?.cancel();
    rhythmTick.dispose();
    practice?.dispose();
    _engineEvents?.cancel();
    unawaited(_engine?.dispose());
    _notices.close();
    super.dispose();
  }
}

/// [beats] read at another tempo: half time keeps every second beat, double time puts a beat
/// between each two.
List<double> scaleBeats(List<double> beats, double factor) {
  if (factor == .5) return [for (var i = 0; i < beats.length; i += 2) beats[i]];
  if (factor == 2) {
    return [
      for (var i = 0; i < beats.length; i++) ...[beats[i], if (i + 1 < beats.length) (beats[i] + beats[i + 1]) / 2],
    ];
  }
  return beats;
}

/// Settings › Practice speed range: the speeds Practice offers (`practice_speed_range`), within
/// the engine's 40–120 %. Normal (the default) is 50–100 %, wide 40–120 %.
final class SpeedRange {
  const SpeedRange._(this.id, this.minPercent, this.maxPercent, this.presets);
  final String id;
  final int minPercent, maxPercent;

  /// The preset buttons.
  final List<double> presets;

  static const normal = SpeedRange._('normal', 50, 100, [.5, .75, 1.0]);
  static const wide = SpeedRange._('wide', 40, 120, [.4, .5, .75, 1.0, 1.2]);

  /// The setting's value as a range (anything else: normal).
  static SpeedRange of(Object? id) => id == 'wide' ? wide : normal;

  double get min => minPercent / 100;
  double get max => maxPercent / 100;

  bool contains(double f) => f >= min && f <= max;

  /// [f] within the range (a speed inside stays as it is).
  double clamp(double f) => f.isFinite ? f.clamp(min, max).toDouble() : 1.0;

  /// [f] on the 5 % grid within the range.
  double onGrid(double f) => (((f.isFinite ? f : 1.0) * 20).round() * 5).clamp(minPercent, maxPercent) / 100;
}

/// The practice player: position, play/pause, speed, A–B loop, the chord timeline as played.
/// With audio the engine plays and reports the position; without, a clock runs at the tempo.
class PracticeController extends ChangeNotifier {
  PracticeController({required this.model, required double speed, required this.strum, this.range = SpeedRange.normal})
    : speed = range.clamp(speed),
      _kept = range.contains(speed) || !speed.isFinite ? null : speed;
  final ChordsModel model;

  final position = ValueNotifier<double>(0);
  bool playing = false;

  /// The speed played, always within [range].
  double speed;

  /// Settings › Practice speed range.
  SpeedRange range;

  /// The song's saved speed while it lies outside [range]: played clamped, the file keeps it
  /// (until the speed is changed here).
  double? _kept;

  /// The speed practice.json keeps for this song.
  double get savedSpeed => _kept ?? speed;
  double? loopA, loopB;
  String strum;
  bool loading = false;
  String? error;

  /// The chords as played, with their times.
  List<TimedChord> timeline = [];

  /// The solo lane: the detected melody as tab (sorted by start, played as the sheet is) and the
  /// solo sections.
  List<TabNote> tab = const [];

  /// Per note of [tab]: it starts while someone talks (dimmed, never lit).
  List<bool> inTalk = const [];
  List<MelodySection> solos = const [];

  /// Where someone talks (a teacher in a lesson): shaded, no notes.
  List<MelodySection> talks = const [];

  /// Labels over the timeline: the sheet's sections (clock) or the detected solos (audio).
  List<TimelineSpan> spans = const [];
  List<double> beats = [];
  double duration = 0;
  bool hasAudio = false;

  /// Sounding key of the open song (for the notation lane's key signature).
  MusicalKey? soundingKey;

  /// Band instrument parts detected on audio songs (empty on solo/sheet songs).
  bool isBand = false;
  List<BassTabNote> bassTab = const [];
  List<DrumHit> drums = const [];

  /// Per-instrument solo timelines (e.g. `guitar`, `violin`, `keys`, `bass`) and note counts.
  List<String> soloInstruments = const [];
  Map<String, int> instrumentCounts = const {};
  Map<String, List<TabNote>> tabByInstrument = const {};
  Map<String, List<bool>> inTalkByInstrument = const {};
  Map<String, List<MelodyNote>> melodyByInstrument = const {};
  List<ViolinNote> violinNotes = const [];
  List<bool> violinInTalk = const [];
  final Map<String, List<(double, double)>> _activitySpansCache = {};

  /// Active time signature of the open song (e.g. 4/4, 3/4, 5/4, 6/8, 7/8).
  TimeSignature timeSignature = TimeSignature.common;

  /// Beats per bar for the open song (dynamic: 2..12).
  int get beatsPerBar => timeSignature.beatsPerBar;

  /// Beat unit denominator (4 or 8).
  int get beatUnit => timeSignature.beatUnit;

  /// Beat-index offset (`0 .. beatsPerBar - 1`) of beat 1 (bar start), aligned to detected downbeats.
  int beatPhase = 0;

  /// 1-based beat position inside the bar (`1..beatsPerBar`) for beat index [i].
  int beatInBar(int i) => ((i - beatPhase) % beatsPerBar + beatsPerBar) % beatsPerBar + 1;

  /// 1-based bar number for beat index [i].
  int barNumber(int i) {
    final shifted = i - beatPhase;
    return (shifted < 0 ? 0 : shifted ~/ beatsPerBar) + 1;
  }

  /// Whether beat index [i] is beat 1 (the start of a bar).
  bool isDownbeat(int i) => beatInBar(i) == 1;

  Timer? _clock;
  bool _disposed = false;

  /// Timeline and beats from the sheet options (and the analysis when there is audio).
  void retime(ChordsModel m) {
    final s = m.sheet;
    final id = m.currentId;
    if (s == null || id == null) return;
    timeSignature = m.effectiveTimeSignature;
    // the detection as shown (main chords only when chosen)
    final recorded = m.analysis == null ? const <TimedChord>[] : (m.base!.timeline ?? const <TimedChord>[]);
    hasAudio = m.library.audioFilePath(id) != null && recorded.isNotEmpty;
    strum = m.strum;
    soundingKey = s.soundingKey;
    if (hasAudio) {
      timeline = [for (final t in recorded) TimedChord(start: t.start, end: t.end, chord: t.chord == null ? null : s.map(t.chord!))];
      beats = m.beats;
      final d = m.current?.durationSeconds ?? 0;
      duration = d > 0 ? d : (timeline.isEmpty ? 0 : timeline.last.end);
    } else {
      // the clock plays at the tempo shown (half or double time included)
      final bpm = ((m.base!.tempo ?? 90) * m.tempoFactor).clamp(20, 440).toDouble();
      final beat = 60 / bpm;
      final chords = s.played.allChords;
      timeline = [for (var i = 0; i < chords.length; i++) TimedChord(start: i * beatsPerBar * beat, end: (i + 1) * beatsPerBar * beat, chord: chords[i])];
      duration = timeline.isEmpty ? 0 : timeline.last.end;
      beats = [for (var t = 0.0; t < duration - 1e-6; t += beat) t];
    }
    // the recording's beats read at half or double time (the clock's are already)
    if (hasAudio) beats = scaleBeats(beats, m.tempoFactor);
    if (hasAudio) {
      final rawDownbeats = m.analysis?.downbeats ?? const <double>[];
      final detBpb = (m.analysis?.effectiveTimeSignature ?? TimeSignature.common).beatsPerBar;
      beatPhase = (rawDownbeats.isNotEmpty && beatsPerBar == detBpb)
          ? downbeatPhase(beats, rawDownbeats, beatsPerBar: beatsPerBar)
          : downbeatPhaseFromChords(beats, recorded, beatsPerBar: beatsPerBar, key: s.soundingKey);
    } else {
      beatPhase = 0;
    }
    _retimeSolo(m, s);
    if (position.value > duration) position.value = 0;
    // a loop saved for a longer version of the song is dropped
    final a = loopA, b = loopB;
    if (a != null && (a < 0 || a >= duration || (b != null && (b <= a || b > duration + .01)))) {
      loopA = null;
      loopB = null;
      m._savePracticeTiming(clearLoop: true);
    }
    notifyListeners();
  }

  void _retimeSolo(ChordsModel m, SheetResult s) {
    final melody = hasAudio ? m.analysis?.melody : null;
    final speech = [
      for (final x in melody?.sections ?? const <MelodySection>[])
        if (x.kind == MelodySectionKind.speech) x,
    ];
    final band = hasAudio ? m.analysis?.band : null;
    if (band == null) {
      isBand = false;
      bassTab = const [];
      drums = const [];
    } else {
      isBand = band.isBand;
      bassTab = mapBassTab(band.bass, transpose: m.options.transpose.clamp(-24, 24));
      drums = band.drums;
    }

    final counts = <String, int>{};
    final tabsMap = <String, List<TabNote>>{};
    final talksMap = <String, List<bool>>{};
    final melMap = <String, List<MelodyNote>>{};
    final instOrder = <String>[];

    if (melody == null || melody.notes.isEmpty) {
      tab = const [];
      inTalk = const [];
      solos = const [];
      talks = speech;
      violinNotes = const [];
      violinInTalk = const [];
    } else {
      var notes = melody.notes;
      final easy = m._easyTempo;
      if (easy != null && easy > 0) notes = TabMapper.simplify(notes, tempoBpm: easy);
      final capo = s.capo.clamp(0, 12);
      final trShift = m.options.transpose.clamp(-24, 24);
      tab = TabMapper.map(notes, capo: capo, transpose: trShift, dropOutOfRange: true);
      // notes while someone talks stay, shown dimmed and never lit
      inTalk = [for (final n in tab) speech.any((x) => x.containsTime(n.start))];
      solos = melody.soloSections;
      talks = speech;

      // Determine available solo instruments from melody metadata or note tags.
      final found = <String>[];
      for (final inst in melody.instruments) {
        if (!found.contains(inst)) found.add(inst);
      }
      for (final n in notes) {
        final inst = n.instrument;
        if (inst != null && !found.contains(inst)) found.add(inst);
      }
      if (found.isEmpty && tab.isNotEmpty) found.add('guitar');

      for (final inst in found) {
        final filtered = [
          for (final n in notes)
            if (n.instrument == inst || (n.instrument == null && inst == 'guitar')) n,
        ];
        if (filtered.isEmpty) continue;
        final transposedMel = [
          for (final n in filtered)
            if (n.midi + trShift >= 0 && n.midi + trShift <= 127) n.transpose(trShift),
        ];
        melMap[inst] = transposedMel;
        counts[inst] = filtered.length;
        instOrder.add(inst);
        if (inst == 'violin') {
          violinNotes = mapViolinNotes(
            [for (final n in filtered) (start: n.start, end: n.end, midi: n.midi, velocity: n.velocity)],
            transpose: trShift,
          );
          violinInTalk = [for (final n in violinNotes) speech.any((x) => x.containsTime(n.start))];
        } else if (isGuitarInstrument(inst)) {
          final tInst = TabMapper.map(filtered, capo: capo, transpose: trShift, dropOutOfRange: true);
          tabsMap[inst] = tInst;
          talksMap[inst] = [for (final n in tInst) speech.any((x) => x.containsTime(n.start))];
        }
      }
      if (!found.contains('violin')) {
        violinNotes = const [];
        violinInTalk = const [];
      }
    }
    if (bassTab.isNotEmpty) {
      counts['bass'] = bassTab.length;
      if (!instOrder.contains('bass')) instOrder.add('bass');
    }
    if (drums.isNotEmpty) {
      counts['drums'] = drums.length;
    }

    soloInstruments = instOrder;
    instrumentCounts = counts;
    tabByInstrument = tabsMap;
    inTalkByInstrument = talksMap;
    melodyByInstrument = melMap;
    _activitySpansCache.clear();

    // Reset filter if the previously selected instrument is no longer available.
    final validChannels = audioChannels.toSet();
    if (m.selectedInstruments.isNotEmpty) {
      m.selectedInstruments = m.selectedInstruments.where(validChannels.contains).toSet();
      m.soloInstrument = m.selectedInstruments.length == 1 ? m.selectedInstruments.first : 'all';
    } else if (m.soloInstrument != 'all' && !validChannels.contains(m.soloInstrument)) {
      m.soloInstrument = 'all';
    }
    if (m.notationInstrument != null && m.notationInstrument != 'all' && !soloInstruments.contains(m.notationInstrument)) {
      m.notationInstrument = null;
    }

    if (hasAudio) {
      final multiSolo = {for (final x in solos) ?x.instrument}.length > 1;
      spans = [
        for (var i = 0; i < solos.length; i++)
          TimelineSpan(
            solos[i].start,
            solos[i].end,
            '',
            solo: true,
            number: i + 1,
            solos: solos.length,
            instrument: multiSolo ? solos[i].instrument : null,
          ),
      ];
    } else {
      // the clock plays the sheet's chords one bar each: a section spans its chords
      final bar = timeline.isEmpty ? 0.0 : timeline.first.duration;
      final out = <TimelineSpan>[];
      var at = 0;
      for (final x in s.played.sections) {
        final n = x.lines.fold<int>(0, (a, l) => a + l.chords.length);
        if (n > 0 && x.name.trim().isNotEmpty) out.add(TimelineSpan(at * bar, (at + n) * bar, x.name.trim(), solo: x.kind == SectionKind.solo));
        at += n;
      }
      spans = out;
    }
  }

  /// All detected audio channels for this song (solo instruments + Bass + Drums) that can be muted.
  List<String> get audioChannels => [
    ...soloInstruments,
    if (drums.isNotEmpty && !soloInstruments.contains('drums')) 'drums',
  ];

  /// Tab notes for [instrument] (`'all'` returns the full [tab]).
  List<TabNote> tabFor(String instrument) => instrument == 'all' ? tab : (tabByInstrument[instrument] ?? const []);

  /// Per-note talking flags matching [tabFor].
  List<bool> inTalkFor(String instrument) => instrument == 'all' ? inTalk : (inTalkByInstrument[instrument] ?? const []);

  /// Melodic notes for [instrument] (for Violin / Winds / Keys / Notation transcript).
  List<MelodyNote> melodyFor(String instrument) => melodyByInstrument[instrument] ?? const [];

  /// Merged contiguous active time spans `(start, end)` where [instrument] plays (gap <= 2.2 s).
  List<(double, double)> activitySpansFor(String instrument) {
    final cached = _activitySpansCache[instrument];
    if (cached != null) return cached;
    final raw = <(double, double)>[];
    if (instrument == 'all') {
      for (final n in tab) {
        raw.add((n.start, n.end));
      }
    } else if (instrument == 'violin') {
      for (final n in violinNotes) {
        raw.add((n.start, n.end));
      }
    } else if (instrument == 'bass') {
      for (final n in bassTab) {
        raw.add((n.start, n.end));
      }
    } else if (instrument == 'drums') {
      for (final h in drums) {
        raw.add((h.time, h.time + 0.2));
      }
    } else if (isGuitarInstrument(instrument)) {
      for (final n in tabFor(instrument)) {
        raw.add((n.start, n.end));
      }
    } else {
      for (final n in melodyFor(instrument)) {
        raw.add((n.start, n.end));
      }
    }
    if (raw.isEmpty) {
      _activitySpansCache[instrument] = const [];
      return const [];
    }
    raw.sort((a, b) => a.$1.compareTo(b.$1));
    final out = <(double, double)>[raw.first];
    for (var i = 1; i < raw.length; i++) {
      final (s, e) = raw[i];
      final last = out.last;
      if (s <= last.$2 + 2.2) {
        out[out.length - 1] = (last.$1, e > last.$2 ? e : last.$2);
      } else {
        out.add((s, e));
      }
    }
    _activitySpansCache[instrument] = out;
    return out;
  }

  /// Whether [instrument] has at least one note overlapping `[from, to]`.
  bool hasNotesInWindow(String instrument, double from, double to) {
    for (final (s, e) in activitySpansFor(instrument)) {
      if (s > to) break;
      if (e >= from) return true;
    }
    return false;
  }

  /// Returns `(prevStart, nextStart)` of active spans for [instrument] around playhead [t].
  (double?, double?) adjacentSpans(String instrument, double t) {
    final spans = activitySpansFor(instrument);
    double? prev;
    double? next;
    for (final (s, _) in spans) {
      if (s < t - 1.2) {
        prev = s;
      } else if (s > t + 0.6) {
        next = s;
        break;
      }
    }
    return (prev, next);
  }

  /// Active note index in [list] at time [t] (ignoring talking notes).
  int tabNoteAt(List<TabNote> list, List<bool> talkingFlags, double t) {
    var lo = 0, hi = list.length - 1, found = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid].start <= t + 1e-6) {
        found = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    for (var i = found; i >= 0 && i > found - 4; i--) {
      if (t < list[i].end && !(i < talkingFlags.length && talkingFlags[i])) return i;
    }
    return -1;
  }

  /// Active violin note index in [violinNotes] at [t], or -1.
  int violinNoteAt(double t) {
    var lo = 0, hi = violinNotes.length - 1, found = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (violinNotes[mid].start <= t + 1e-6) {
        found = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    for (var i = found; i >= 0 && i > found - 4; i--) {
      if (t < violinNotes[i].end && !(i < violinInTalk.length && violinInTalk[i])) return i;
    }
    return -1;
  }

  /// Active melody note index in [list] at [t], or -1.
  int melodyNoteAt(List<MelodyNote> list, double t) {
    var lo = 0, hi = list.length - 1, found = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid].start <= t + 1e-6) {
        found = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    for (var i = found; i >= 0 && i > found - 4; i--) {
      if (t < list[i].end) return i;
    }
    return -1;
  }

  /// The tab note sounding at [t] (index into [tab]), -1 when none; notes while someone
  /// talks are never the one.
  int noteAt(double t) {
    // the last note starting at or before t
    var lo = 0, hi = tab.length - 1, found = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (tab[mid].start <= t + 1e-6) {
        found = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    // overlapping notes: the latest one still sounding
    for (var i = found; i >= 0 && i > found - 4; i--) {
      if (t < tab[i].end && !(i < inTalk.length && inTalk[i])) return i;
    }
    return -1;
  }

  /// The bass tab note sounding at [t] (index into [bassTab]), -1 when none.
  int bassNoteAt(double t) {
    var lo = 0, hi = bassTab.length - 1, found = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (bassTab[mid].start <= t + 1e-6) {
        found = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return found >= 0 && t < bassTab[found].end ? found : -1;
  }

  /// Nearest drum hit within [window] seconds of [t] (index into [drums]), -1 when none.
  int drumHitAt(double t, {double window = 0.085}) {
    if (drums.isEmpty) return -1;
    var lo = 0, hi = drums.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (drums[mid].time < t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    var best = -1;
    var bestDist = window + 1e-6;
    for (final idx in [lo - 1, lo]) {
      if (idx >= 0 && idx < drums.length) {
        final d = (drums[idx].time - t).abs();
        if (d < bestDist) {
          bestDist = d;
          best = idx;
        }
      }
    }
    return best;
  }

  /// The chord at [t] (index into the timeline), -1 before the first.
  int indexAt(double t) {
    if (timeline.isEmpty || t < timeline.first.start) {
      return -1;
    }
    var lo = 0, hi = timeline.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final c = timeline[mid];
      if (t < c.start) {
        hi = mid - 1;
      } else if (t >= c.end) {
        lo = mid + 1;
      } else {
        return mid;
      }
    }
    // Gap between chords: return the preceding chord index (matching prior semantics).
    return hi;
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

  bool get _engineHolds => model._loaded == model.currentId;

  /// Pause or hide while Play is still loading: it doesn't start afterwards.
  bool _playCancelled = false;

  Future<void> play() async {
    // a player of a song no longer open does nothing
    if (_disposed) return;
    if (playing || loading || duration <= 0) return;
    if (position.value >= duration - .05) position.value = loopA ?? 0;
    if (!hasAudio) {
      playing = true;
      _startClock();
      notifyListeners();
      return;
    }
    loading = true;
    _playCancelled = false;
    notifyListeners();
    bool stop() => _disposed || _playCancelled;
    await _guard(() async {
      await model._ensureLoaded();
      if (stop()) return;
      if (model.mutedChannels.isNotEmpty && !model._mixSynced) {
        try {
          await model.engine.setMix(model.mutedChannels.toList()..sort());
          model._mixSynced = true;
        } on Object {
          // ignore on older engines
        }
        if (stop()) return;
      }
      await model.engine.setSpeed(speed);
      await model.engine.setLoop(loopB == null ? null : loopA, loopB);
      await model.engine.seek(position.value);
      if (stop()) return;
      await model.engine.play();
      if (stop()) {
        // too late to keep it from starting: stop it again
        playing = false;
        await model.engine.pause();
        // a "playing" report that was on its way meanwhile doesn't count
        playing = false;
        return;
      }
      playing = true;
    });
    loading = false;
    if (!_disposed) notifyListeners();
  }

  Future<void> pause() async {
    // a player of a song no longer open does nothing
    if (_disposed) return;
    if (loading) {
      _playCancelled = true;
      return;
    }
    if (!playing) return;
    playing = false;
    if (!hasAudio) {
      _stopClock();
      notifyListeners();
      return;
    }
    await _guard(() => model.engine.pause());
  }

  Future<void> toggle() => playing || loading ? pause() : play();

  Future<void> seek(double t) async {
    // a player of a song no longer open does nothing
    if (_disposed) return;
    final to = t.clamp(0, duration).toDouble();
    position.value = to;
    if (!hasAudio) {
      if (playing) _startClock();
      return;
    }
    if (_engineHolds) await _guard(() => model.engine.seek(to));
  }

  /// ← / →: one chord back or on (to its start).
  Future<void> step(int by) async {
    // a player of a song no longer open does nothing
    if (_disposed) return;
    if (timeline.isEmpty) return;
    final i = indexAt(position.value);
    var target = (i + by).clamp(0, timeline.length - 1);
    // ← inside a chord goes to its start first
    if (by < 0 && i >= 0 && position.value - timeline[i].start > .6) target = i;
    await seek(timeline[target].start);
  }

  Future<void> restart() => seek(loopA ?? 0);

  /// The step of [ / ] (also − / +).
  static const speedStep = .05;

  /// The lowest and highest speed of [range] (time-stretch without changing the pitch).
  double get speedMin => range.min;
  double get speedMax => range.max;

  /// [f] on the 5 % grid within [range].
  double speedOnGrid(double f) => range.onGrid(f);

  /// [ / ] (also − / +): 5 % slower or faster.
  Future<void> stepSpeed(int by) {
    final next = speedOnGrid(speedOnGrid(speed) + by * speedStep);
    return next == speed ? Future.value() : setSpeed(next);
  }

  /// Settings › Practice speed range changed: a speed outside the new range is clamped into it
  /// (played, not saved); a song's saved speed that fits again comes back.
  Future<void> setSpeedRange(SpeedRange r) async {
    if (_disposed) return;
    range = r;
    final want = _kept ?? speed;
    final next = r.clamp(want);
    _kept = next == want ? null : want;
    if (next != speed) {
      speed = next;
      if (!hasAudio) {
        if (playing) _startClock();
      } else if (_engineHolds) {
        await _guard(() => model.engine.setSpeed(next));
      }
    }
    if (!_disposed) notifyListeners();
  }

  /// The tempo heard at this speed (null: the song's tempo is unknown).
  double? get effectiveBpm => model.shownTempo == null ? null : model.shownTempo! * speed;

  Future<void> setSpeed(double f) async {
    // a player of a song no longer open does nothing
    if (_disposed) return;
    f = speedOnGrid(f);
    speed = f;
    _kept = null;
    model._savePracticeTiming(speed: f);
    if (!hasAudio) {
      if (playing) _startClock();
    } else if (_engineHolds) {
      await _guard(() => model.engine.setSpeed(f));
    }
    if (!_disposed) notifyListeners();
  }

  /// A at the current chord's start, then B at the end of the chord being played; again: a new A.
  Future<void> markLoop() async {
    // a player of a song no longer open does nothing
    if (_disposed) return;
    if (timeline.isEmpty) return;
    final i = indexAt(position.value).clamp(0, timeline.length - 1);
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

  /// L: A, then B, then the loop is cleared.
  Future<void> cycleLoop() => loopA != null && loopB != null ? clearLoop() : markLoop();

  /// A loop dragged across the chords (live while the drag runs; not saved).
  (double, double)? loopPreview;

  /// The whole chords between [from] and [to] (in either order): A at the first one's start, B
  /// at the last one's end.
  (double, double)? snapLoop(double from, double to) {
    if (timeline.isEmpty) return null;
    final lo = min(from, to).clamp(0.0, duration), hi = max(from, to).clamp(0.0, duration);
    final i = indexAt(lo).clamp(0, timeline.length - 1);
    var j = indexAt(hi).clamp(0, timeline.length - 1);
    // a drag ending right on a chord's start ends with the chord before (snapping a snapped
    // range again gives the same range, never one chord more)
    if (j > i && hi <= timeline[j].start) j--;
    final a = timeline[i].start, b = timeline[max(i, j)].end;
    return b <= a + .1 ? null : (a, b);
  }

  /// A drag across the chords ended: the loop is set (snapped to whole chords) and saved.
  Future<void> setLoopRange(double from, double to) async {
    if (_disposed) return;
    loopPreview = null;
    final r = snapLoop(from, to);
    if (r == null) {
      notifyListeners();
      return;
    }
    loopA = r.$1;
    loopB = r.$2;
    await _saveLoop();
  }

  Future<void> clearLoop() async {
    // a player of a song no longer open does nothing
    if (_disposed) return;
    loopA = null;
    loopB = null;
    await _saveLoop();
  }

  Future<void> _saveLoop() async {
    if (loopA != null && loopB != null) {
      model._savePracticeTiming(loopA: loopA, loopB: loopB);
    } else {
      model._savePracticeTiming(clearLoop: true);
    }
    if (hasAudio && _engineHolds) {
      await _guard(() => model.engine.setLoop(loopB == null ? null : loopA, loopB));
    }
    if (!_disposed) notifyListeners();
  }

  Stopwatch? _clockWatch;
  Duration _clockLast = Duration.zero;

  void _startClock() {
    _clock?.cancel();
    _clockWatch = Stopwatch()..start();
    _clockLast = Duration.zero;
    _clock = Timer.periodic(const Duration(milliseconds: 30), (_) {
      final watch = _clockWatch;
      if (watch == null) return;
      final now = watch.elapsed;
      var delta = now - _clockLast;
      _clockLast = now;
      // Under FakeAsync widget tests, Stopwatch advances only a few real microseconds
      // per simulated 30ms timer fire; fall back to the 30ms nominal tick there.
      if (delta < const Duration(milliseconds: 5)) {
        delta = const Duration(milliseconds: 30);
      } else if (delta > const Duration(milliseconds: 250)) {
        delta = const Duration(milliseconds: 250);
      }
      _tickClock(delta);
    });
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
    _clockWatch?.stop();
    _clockWatch = null;
  }

  /// The window hides: playing stops.
  Future<void> hold() => pause();

  @override
  void dispose() {
    _disposed = true;
    _playCancelled = true;
    _stopClock();
    if (playing && hasAudio) {
      final eng = model._engine;
      if (eng != null) unawaited(eng.pause().catchError((_) {}));
    }
    position.dispose();
    super.dispose();
  }
}

/// The notice for an export refused because the export folder is not a private folder of this
/// user (someone else can change it, e.g. made by hand with umask 0002, or it is not ours):
/// what to do about it, with a command that can be pasted into any POSIX shell. Null for any
/// other failure.
///
/// The condition is recognised from the folder itself (a directory that is not ours or that
/// group/others can write to, after a permission error), not from the kit's message text,
/// which is translated.
String? exportFolderProblem(Object e, String folder) {
  if (e is! FileSystemException || e.osError?.errorCode != 13) return null;
  final info = fileIdentity(folder);
  final notPrivate = info != null && info.mode & 0xf000 == 0x4000 && (info.uid != fileOwnerUid || info.mode & 0x12 != 0);
  final saysSo = e.message == tr('not a private folder of yours') || e.message.contains('not a private folder');
  if (!notPrivate && !saysSo) return null;
  return trf(
    'Nothing was saved: the folder {0} can be changed by other users or is not yours. Run chmod 700 {1} (in a terminal) and try again.',
    [homeShort(folder), shellQuote(folder)],
  );
}

/// [s] as one POSIX shell word: single-quoted, a `'` inside written as `'\''`, so nothing in
/// it (`~`, `$`, backticks, spaces) is expanded by sh, bash, zsh or dash.
String shellQuote(String s) => "'${s.replaceAll("'", r"'\''")}'";


/// What a coach question carries from the open song (1.7.12, #16363 review). [fields] uses the same
/// tests as `buildGuitarCoachPrompt`, so the Ask AI page's notice lists exactly what the prompt gets.
@immutable
class CoachContext {
  const CoachContext({
    this.detectedInstruments = const [],
    this.songTitle,
    this.artist,
    this.chords = const [],
    this.key,
    this.capo = 0,
    this.tempoBpm,
  });

  /// In the order the notice lists them.
  static const fieldNames = ['title', 'artist', 'instruments', 'key', 'capo', 'tempo', 'chords'];

  final List<String> detectedInstruments;
  final String? songTitle;
  final String? artist;
  final List<Chord> chords;
  final MusicalKey? key;
  final int capo;
  final double? tempoBpm;

  List<String> get fields {
    final t = tempoBpm;
    final present = <String, bool>{
      'title': songTitle != null && clipLine(songTitle!, 120).isNotEmpty,
      'artist': artist != null && clipLine(artist!, 120).isNotEmpty,
      'instruments': cleanInstruments(detectedInstruments).isNotEmpty,
      'key': key != null,
      'capo': capo > 0,
      'tempo': t != null && t.isFinite && t > 0,
      'chords': chords.isNotEmpty,
    };
    return [for (final f in fieldNames) if (present[f]!) f];
  }

  /// Without every field not in [allowed] (the fields the notice showed).
  CoachContext limitedTo(Iterable<String> allowed) {
    final a = allowed.toSet();
    return CoachContext(
      detectedInstruments: a.contains('instruments') ? detectedInstruments : const [],
      songTitle: a.contains('title') ? songTitle : null,
      artist: a.contains('artist') ? artist : null,
      chords: a.contains('chords') ? chords : const [],
      key: a.contains('key') ? key : null,
      capo: a.contains('capo') ? capo : 0,
      tempoBpm: a.contains('tempo') ? tempoBpm : null,
    );
  }
}

/// The parts of a live `rhythm_update` ([ChordsModel._pushRhythmUpdate]).
enum _RhythmPart { full, bpm, swing, steps, mutes, chord, ramp, kit }
