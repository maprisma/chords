import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:maprisma_ui/update.dart';
import 'package:maprisma_ui/window.dart' show WindowChannelApi;
import 'package:path/path.dart' as p;

import 'app_look.dart';
import 'appearance.dart';
import 'ask_ai_page.dart';
import 'core_bridge.dart';
import 'desktop_dbus.dart' show FileChooserUnavailable, localFilePath;
import 'help_page.dart';
import 'library_page.dart';
import 'model.dart';
import 'practice_page.dart';
import 'rhythm_page.dart';
import 'settings_page.dart';
import 'sheet_page.dart';
import 'theme.dart';
import 'tuner_page.dart';
import 'window.dart';

/// The window's pages, in the sidebar's order.
enum Section { library, sheet, practice, tuner, rhythm, askAi, help, settings }

/// A sidebar (like Maprisma Settings') and the page. The whole window takes dropped files and
/// links; Ctrl+V outside a text field pastes a YouTube link (import) or a chord sheet (editor).
class ChordsHome extends StatefulWidget {
  const ChordsHome({super.key, required this.model, required this.settings, required this.onSetting, this.updater, this.window});
  final ChordsModel model;

  /// The runner's window channel (tests: a FakeWindowChannel); null: [appWindow].
  final WindowChannelApi? window;
  final Map<String, dynamic> settings;
  final void Function(String key, Object? value) onSetting;
  final Updater? updater;
  @override
  State<ChordsHome> createState() => ChordsHomeState();
}

class ChordsHomeState extends State<ChordsHome> {
  Section section = Section.library;
  bool dragging = false;
  StreamSubscription<Notice>? _notices;
  final askField = TextEditingController();
  String? _askPrompt;
  String? _askCategory;
  int _askTrigger = 0;

  ChordsModel get model => widget.model;
  WindowChannelApi get _window => widget.window ?? appWindow;

  /// Help opened by Ctrl+? scrolls to its shortcut list (a new number each time).
  int _helpShortcuts = 0;

  /// The sidebar shown in full by the user while the window is narrow (not saved).
  bool _expandedNarrow = false;

  /// Below this window width the sidebar is the icon rail by itself (not saved as a choice).
  static const autoRailWidth = 900.0;

  /// Esc's side page: anything but the library.
  bool get hasSidePage => section != Section.library;

  /// Esc / Back: the editor closes first, then a chord preview or auto-scroll, then back to the library.
  void back() => setState(() {
    if (section == Section.sheet && model.editing) {
      model.setEditing(false);
      return;
    }
    if (section == Section.sheet && model.previewChord != null) {
      model.setPreviewChord(null);
      return;
    }
    if (section == Section.sheet && model.sheetAutoScrolling) {
      model.setSheetAutoScrolling(false);
      return;
    }
    if (section == Section.practice) unawaited(model.practice?.pause());
    if (section == Section.tuner) unawaited(model.stopTunerSession());
    if (section == Section.rhythm) unawaited(model.stopRhythmSession());
    section = section == Section.practice && model.hasSong ? Section.sheet : Section.library;
  });

  /// The window hides (Esc on the library, the close button): the practice stops.
  void resetForClose() {
    // an open editor saves its text now (the window may end before another frame)
    if (model.editing) model.setEditing(false);
    if (model.sheetAutoScrolling) model.setSheetAutoScrolling(false);
    unawaited(model.practice?.hold());
    unawaited(model.stopTunerSession());
    unawaited(model.stopRhythmSession());
  }

  /// A page; Sheet and Practice only with a song open (`--page sheet` without one stays put).
  void open(Section s) {
    if ((s == Section.sheet || s == Section.practice) && !model.hasSong) return;
    if (s == Section.help) _helpShortcuts = 0;
    setState(() {
      if (section == Section.sheet && s != Section.sheet && model.sheetAutoScrolling) {
        model.setSheetAutoScrolling(false);
      }
      if (section == Section.practice && s != Section.practice) unawaited(model.practice?.pause());
      if (section == Section.tuner && s != Section.tuner) unawaited(model.stopTunerSession());
      if (section == Section.rhythm && s != Section.rhythm) unawaited(model.stopRhythmSession());
      section = s;
    });
  }

  /// Ctrl+1 … Ctrl+8: the pages in the sidebar's order; Sheet and Practice say why they wait.
  void openByKey(Section s) {
    if ((s == Section.sheet || s == Section.practice) && !model.hasSong) {
      model.notice(tr('Open a song from the Library first.'));
      return;
    }
    open(s);
  }

  /// Ctrl+?: Help, scrolled to the keyboard shortcuts.
  void showShortcuts() {
    // a new number each time (open() sets 0 for a plain visit): a second Ctrl+? on Help scrolls too
    final next = _helpShortcuts + 1;
    open(Section.help);
    setState(() => _helpShortcuts = next);
  }

  /// Ctrl+W: the window hides (an import goes on), as Esc on the Library does.
  void hideWindow() {
    resetForClose();
    model.windowHidden = true;
    unawaited(_window.hide());
  }

  bool _choosing = false;

  /// Reads a local `.rhythm.json` (or valid rhythm `.json`) file without following symlinks.
  /// Returns the JSON text when the file contains at least one valid rhythm preset, else `null`.
  String? _readRhythmFile(String path) {
    final low = path.toLowerCase();
    if (!low.endsWith('.rhythm.json') && !low.endsWith('.json')) return null;
    try {
      final raw = readRegularNoFollow(path, maxBytes: 512 * 1024);
      return parseRhythmImportJson(raw).isEmpty ? null : raw;
    } on Object {
      return null;
    }
  }

  /// "Open audio file…" / Ctrl+O: the desktop's file chooser (audio files, chord sheets and
  /// rhythm presets), starting in ~/Music; the file is imported as a dropped one.
  Future<void> chooseAudioFile() async {
    if (model.busy) {
      model.notice(tr('An import is running; wait for it or cancel it.'));
      return;
    }
    if (_choosing) return;
    _choosing = true;
    try {
      final home = model.services.environment['HOME'] ?? Platform.environment['HOME'];
      final music = home == null || home.isEmpty ? null : p.join(home, 'Music');
      List<String> globs(Iterable<String> exts) => [for (final e in exts) ...['*$e', '*${e.toUpperCase()}']];
      final path = await model.services.chooseFile(
        title: tr('Open audio file'),
        acceptLabel: tr('Open'),
        filters: [
          (name: tr('Audio files'), patterns: globs(audioExtensions)),
          (name: tr('Chord sheets'), patterns: globs(sheetExtensions)),
          (name: tr('Rhythm presets'), patterns: const ['*.rhythm.json', '*.RHYTHM.JSON']),
        ],
        folder: music != null && Directory(music).existsSync() ? music : null,
      );
      if (path == null || !mounted) return;
      final rhythmRaw = _readRhythmFile(path);
      if (rhythmRaw != null) {
        await _importDroppedRhythm(rhythmRaw);
        return;
      }
      if (model.busy) {
        model.notice(tr('An import is running; wait for it or cancel it.'));
        return;
      }
      _showProgressPage();
      await model.importFile(path);
    } on FileChooserUnavailable {
      model.notice(tr('The file chooser could not be opened. Drop the file on the window or paste its path.'));
    } finally {
      _choosing = false;
    }
  }

  void openAskAi({String? prompt, String? category}) {
    setState(() {
      if (section == Section.practice) unawaited(model.practice?.pause());
      if (section == Section.tuner) unawaited(model.stopTunerSession());
      if (section == Section.rhythm) unawaited(model.stopRhythmSession());
      _askPrompt = prompt;
      _askCategory = category;
      _askTrigger++;
      section = Section.askAi;
    });
  }

  /// A page asked for on the command line before a song was open.
  Section? pendingPage;
  int _launches = 0;

  /// The words of a start: `--page <name>`, `--song <library id>`, `--last`, a file (audio,
  /// chord sheet, `.rhythm.json`, or `file://` URI) or a YouTube link.
  void openWords(List<String> words) {
    Section? page;
    String? song;
    final imports = <({bool rhythm, Future<void> Function() run})>[];
    for (var i = 0; i < words.length; i++) {
      final w = words[i];
      if (w == '--page' && i + 1 < words.length) {
        page = Section.values.where((s) => s.name == words[i + 1]).firstOrNull ?? page;
        i++;
      } else if (w == '--song' && i + 1 < words.length) {
        // a song of the library (an id it doesn't know does nothing)
        song = model.library.get(words[i + 1]) == null ? song : words[i + 1];
        i++;
      } else if (w == '--last') {
        final recent = model.library.list(sort: LibrarySort.lastPlayedDesc).firstOrNull;
        if (recent != null) song = recent.id;
      } else if (extractYouTubeVideoId(w) != null) {
        imports.add((rhythm: false, run: () => model.importUrl(w)));
      } else {
        final decoded = w.startsWith('file:') ? filePath(w) : (!w.startsWith('-') ? w : null);
        if (decoded != null && File(decoded).existsSync()) {
          final path = File(decoded).absolute.path;
          final rhythmRaw = _readRhythmFile(path);
          if (rhythmRaw != null) {
            imports.add((rhythm: true, run: () => _importDroppedRhythm(rhythmRaw)));
          } else {
            imports.add((rhythm: false, run: () => model.importFile(path)));
          }
        }
      }
    }
    if (imports.isEmpty) {
      if (song != null) {
        // not while an import runs: it opens its own song when it ends
        if (model.busy) {
          model.notice(tr('An import is running; wait for it or cancel it.'));
          return;
        }
        final id = song, to = page ?? Section.sheet;
        unawaited(
          model.open(id).then((_) {
            if (mounted && model.currentId == id) open(to);
          }),
        );
        return;
      }
      if (page != null) open(page);
      return;
    }
    final first = imports.first;
    if (first.rhythm) {
      if (imports.length > 1) model.notice(tr('One file at a time: the first one is imported.'));
      unawaited(first.run());
      return;
    }
    if (page != null && page != Section.sheet && page != Section.practice) open(page);
    // one import at a time (as a drop); another import running refuses it and keeps its page
    if (model.busy) {
      unawaited(first.run());
      return;
    }
    if (imports.length > 1) model.notice(tr('One file at a time: the first one is imported.'));
    // Sheet or Practice is the page for this song once it has opened; when this import ends
    // (also failed or cancelled) its page is no longer waiting, unless a later start set one
    final launch = ++_launches;
    pendingPage = page == Section.sheet || page == Section.practice ? page : null;
    unawaited(
      first.run().whenComplete(() {
        if (_launches == launch) pendingPage = null;
      }),
    );
  }

  @override
  void initState() {
    super.initState();
    model.addListener(_changed);
    model.onOpenPage = (page) {
      // a notice's "Open Settings" is no import's page
      if (page == 'settings') {
        if (mounted) open(Section.settings);
        return;
      }
      final pending = pendingPage;
      pendingPage = null;
      final s = pending ?? Section.values.where((x) => x.name == page).firstOrNull;
      if (s != null && mounted) open(s);
    };
    _notices = model.notices.listen(_showNotice);
    HardwareKeyboard.instance.addHandler(_paste);
  }

  @override
  void dispose() {
    model.removeListener(_changed);
    model.onOpenPage = null;
    _notices?.cancel();
    HardwareKeyboard.instance.removeHandler(_paste);
    askField.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    if (!model.hasSong && (section == Section.sheet || section == Section.practice)) section = Section.library;
    setState(() {});
  }

  void _showNotice(Notice n) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          content: Text(n.text),
          duration: n.sticky ? const Duration(hours: 1) : (n.action == null ? const Duration(seconds: 7) : const Duration(seconds: 12)),
          showCloseIcon: true,
          action: n.action == null ? null : SnackBarAction(label: n.action!, onPressed: n.onAction ?? () {}),
        ),
      );
  }

  static bool _typing() {
    final focus = FocusManager.instance.primaryFocus?.context;
    return focus != null && (focus.widget is EditableText || focus.findAncestorStateOfType<EditableTextState>() != null);
  }

  /// Ctrl+V when no field has the keyboard and no dialog is open.
  bool _paste(KeyEvent event) {
    if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.keyV || !mounted) return false;
    final keys = HardwareKeyboard.instance;
    if (!keys.isControlPressed || keys.isAltPressed || keys.isMetaPressed) return false;
    if (ModalRoute.of(context)?.isCurrent == false || _typing()) return false;
    unawaited(pasteFromClipboard());
    return true;
  }

  Future<void> pasteFromClipboard() async {
    String text = '';
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      text = data?.text?.trim() ?? '';
    } on Object catch (e) {
      final fallback = (await clipboardText(_window))?.trim() ?? '';
      if (fallback.isEmpty) {
        model.notice(trf('Could not read the clipboard: {0}', ['$e']));
        return;
      }
      text = fallback;
    }
    if (text.isEmpty) {
      text = (await clipboardText(_window))?.trim() ?? '';
    }
    if (text.isEmpty) {
      model.notice(tr('Nothing to paste: copy a YouTube link, audio file or chord sheet first.'));
      return;
    }
    await takeText(text);
  }

  /// A link imports, a chord sheet opens in the editor, a path to a file imports it.
  /// The longest text taken as a chord sheet (as a dropped .cho file).
  static const maxSheetChars = 1024 * 1024;

  /// A local path from a `file://` URI (also `file://localhost/…`); null when it is none.
  /// Relative paths, a query/fragment/port/user and NUL bytes give null (`localFilePath`).
  static String? filePath(String text) => localFilePath(text);

  void _showProgressPage() {
    if (mounted && section != Section.library) open(Section.library);
  }

  /// A link imports, a chord sheet opens in the editor, a path (or a file manager's list of
  /// `file://` lines: the first one) imports that file.
  Future<void> takeText(String text) async {
    if (text.length > maxSheetChars) {
      model.notice(tr('That text is too long for a chord sheet.'));
      return;
    }
    final t = text.trim();
    if (t.isEmpty) {
      model.notice(tr('Nothing to paste: copy a YouTube link, audio file or chord sheet first.'));
      return;
    }
    final ytUrl = findYouTubeUrl(t);
    if (ytUrl != null) {
      _showProgressPage();
      return model.importUrl(ytUrl);
    }
    final lines = [
      for (final l in t.split('\n'))
        if (l.trim().isNotEmpty && !l.trim().startsWith('#')) l.trim(),
    ];
    if (lines.isNotEmpty && lines.every((l) => l.startsWith('file:'))) {
      final paths = [for (final l in lines) ?filePath(l)];
      if (paths.isEmpty) {
        model.notice(tr('That file can’t be opened from here.'));
        return;
      }
      if (paths.length > 1) model.notice(tr('One file at a time: the first one is imported.'));
      final rhythmRaw = _readRhythmFile(paths.first);
      if (rhythmRaw != null) return _importDroppedRhythm(rhythmRaw);
      _showProgressPage();
      return model.importFile(paths.first);
    }
    if (lines.length == 1 && (t.startsWith('/') || t.startsWith('~/'))) {
      final home = Platform.environment['HOME'];
      final path = (t.startsWith('~/') && home != null && home.isNotEmpty) ? '$home${t.substring(1)}' : t;
      final rhythmRaw = _readRhythmFile(path);
      if (rhythmRaw != null) return _importDroppedRhythm(rhythmRaw);
      _showProgressPage();
      return model.importFile(path);
    }
    if (isYouTubeHostUrl(t)) {
      model.notice(tr('Could not import this YouTube link: it has no video ID. Copy the link of a single video, not a playlist or channel.'));
      return;
    }
    final uri = lines.length == 1 ? Uri.tryParse(t) : null;
    if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http')) {
      model.notice(tr('Only YouTube video links can be imported directly. Play it in your browser and press Listen instead.'));
      return;
    }
    await model.importText(t);
  }

  /// A dropped rhythm preset file: saved off the UI isolate, then the Rhythm page opens.
  Future<void> _importDroppedRhythm(String raw) async {
    final imported = await model.importRhythmJson(raw);
    if (imported.isNotEmpty && mounted) open(Section.rhythm);
  }

  /// A drop: files import (the first one), links dragged from a browser go the way of a paste.
  @visibleForTesting
  void dropped(DropDoneDetails d) {
    setState(() => dragging = false);
    // desktop_drop puts http(s) URIs of a text/uri-list drop into files too
    final isWeb = RegExp(r'^https?://', caseSensitive: false);
    final web = [
      for (final f in d.files)
        if (isWeb.hasMatch(f.path.trim())) f.path.trim(),
    ];
    final local = [
      for (final f in d.files)
        if (f.path.trim().isNotEmpty && !isWeb.hasMatch(f.path.trim())) f.path.trim(),
    ];
    if (local.isEmpty && web.isNotEmpty) {
      final yt = web.map(findYouTubeUrl).whereType<String>().firstOrNull;
      unawaited(takeText(yt ?? web.first));
      return;
    }
    if (local.isNotEmpty) {
      // Rhythm preset JSON files import directly into the Rhythm Library.
      final rhythmRaw = _readRhythmFile(local.first);
      if (rhythmRaw != null) {
        unawaited(_importDroppedRhythm(rhythmRaw));
        return;
      }
      // the note first, so a refusal (not audio, busy) is the message that stays
      if (local.length > 1) model.notice(tr('One file at a time: the first one is imported.'));
      _showProgressPage();
      unawaited(model.importFile(local.first));
      return;
    }
    final raw = d.rawText?.trim();
    if (raw != null && raw.isNotEmpty) {
      unawaited(takeText(raw));
      return;
    }
    model.notice(tr('Nothing could be imported from that drop. Drop an audio file or YouTube link, or copy the link and press Paste.'));
  }

  Widget _page() => switch (section) {
    Section.library => LibraryPage(
      key: const ValueKey('library-page'),
      model: model,
      settings: widget.settings,
      askField: askField,
      onOpen: (id, s) async {
        await model.open(id);
        // a song deleted from outside opens nothing (not the song open before)
        if (mounted && model.currentId == id) open(s);
      },
      onPaste: pasteFromClipboard,
      onTakeText: takeText,
      onSetting: widget.onSetting,
      onHelp: () => open(Section.help),
      onOpenFile: chooseAudioFile,
      onOpenRhythm: () => open(Section.rhythm),
      onAskAiRhythm: () => openAskAi(category: 'rhythm'),
      updater: widget.updater,
      onOpenSettings: () => open(Section.settings),
    ),
    Section.sheet => SheetPage(
      key: const ValueKey('sheet-page'),
      model: model,
      settings: widget.settings,
      onBack: back,
      onPractice: () => open(Section.practice),
      onAskAi: openAskAi,
    ),
    Section.practice => PracticePage(
      key: const ValueKey('practice-page'),
      model: model,
      settings: widget.settings,
      onSetting: widget.onSetting,
      onBack: back,
      onOpenTuner: () => open(Section.tuner),
    ),
    Section.tuner => TunerPage(
      key: const ValueKey('tuner-page'),
      model: model,
      noteNames: widget.settings['note_names'] as String? ?? 'letters',
      onBack: back,
    ),
    Section.rhythm => RhythmPage(
      key: const ValueKey('rhythm-page'),
      model: model,
      onBack: back,
      onAskAiRhythm: () => openAskAi(category: 'rhythm'),
    ),
    Section.askAi => AskAiPage(
      key: const ValueKey('ask-ai-page-view'),
      model: model,
      settings: widget.settings,
      onSetting: widget.onSetting,
      onBack: back,
      onOpenSheet: () => open(Section.sheet),
      onOpenRhythm: () => open(Section.rhythm),
      onOpenSettings: () => open(Section.settings),
      initialPrompt: _askPrompt,
      initialCategory: _askCategory,
      promptTrigger: _askTrigger,
    ),
    Section.help => HelpPage(onBack: back, onGoLibrary: () => open(Section.library), showShortcuts: _helpShortcuts),
    Section.settings => ChordsSettingsPage(
      key: const ValueKey('settings-page'),
      settings: widget.settings,
      onSetting: widget.onSetting,
      onBack: back,
      ai: model.services.ai,
      model: model,
      updater: widget.updater,
    ),
  };

  /// The window's keys (also listed in Help › Keyboard shortcuts).
  Map<ShortcutActivator, VoidCallback> get shortcuts => {
    const SingleActivator(LogicalKeyboardKey.comma, control: true): () => open(Section.settings),
    const SingleActivator(LogicalKeyboardKey.keyL, control: true): () => open(Section.library),
    const SingleActivator(LogicalKeyboardKey.keyO, control: true): () => unawaited(chooseAudioFile()),
    const SingleActivator(LogicalKeyboardKey.keyW, control: true): hideWindow,
    const SingleActivator(LogicalKeyboardKey.f1): () => open(Section.help),
    const CharacterActivator('?', control: true): showShortcuts,
    const SingleActivator(LogicalKeyboardKey.slash, control: true, shift: true): showShortcuts,
    for (final (i, s) in Section.values.indexed)
      SingleActivator(LogicalKeyboardKey(LogicalKeyboardKey.digit1.keyId + i), control: true): () => openByKey(s),
  };

  @override
  Widget build(BuildContext context) {
    final saved = widget.settings['sidebar_collapsed'] == true;
    final narrow = MediaQuery.sizeOf(context).width < autoRailWidth;
    if (!narrow) _expandedNarrow = false;
    final collapsed = saved || (narrow && !_expandedNarrow);
    final scheme = Theme.of(context).colorScheme;
    return CallbackShortcuts(
      bindings: shortcuts,
      child: Focus(
        autofocus: true,
        child: Material(
          color: Theme.of(context).scaffoldBackgroundColor,
          child: DropTarget(
            onDragEntered: (_) => setState(() => dragging = true),
            onDragExited: (_) => setState(() => dragging = false),
            onDragDone: dropped,
            child: Stack(
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ChordsSidebar(
                      collapsed: collapsed,
                      section: section,
                      hasSong: model.hasSong,
                      songTitle: model.current?.title,
                      busy: model.busy,
                      appearance: widget.settings['appearance'] as String? ?? 'desktop',
                      // narrow: the rail is the window's, not the user's choice (not saved)
                      onCollapse: () {
                        if (narrow && !saved) {
                          setState(() => _expandedNarrow = !_expandedNarrow);
                          return;
                        }
                        // a saved-collapsed sidebar in a narrow window: one click shows it
                        if (narrow && collapsed) _expandedNarrow = true;
                        widget.onSetting('sidebar_collapsed', !collapsed);
                      },
                      onOpen: open,
                      onAppearance: (v) => widget.onSetting('appearance', v),
                    ),
                    // Practice owns its own Scaffold (with the play line in bottomNavigationBar)
                    // so floating SnackBars stay inside the page and always clear the play line.
                    Expanded(
                      child: TweenAnimationBuilder<double>(
                        key: ValueKey(section),
                        tween: Tween(begin: MediaQuery.disableAnimationsOf(context) ? 1.0 : 0.88, end: 1.0),
                        duration: MediaQuery.disableAnimationsOf(context)
                            ? Duration.zero
                            : const Duration(milliseconds: 120),
                        curve: Curves.easeOut,
                        builder: (context, opacity, child) => Opacity(opacity: opacity, child: child),
                        child: section == Section.practice
                            ? _page()
                            : Scaffold(backgroundColor: Colors.transparent, body: _page()),
                      ),
                    ),
                  ],
                ),
                if (dragging)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: Container(
                        key: const ValueKey('drop-overlay'),
                        margin: const EdgeInsets.all(AppSpace.sm),
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: .10),
                          border: Border.all(color: scheme.primary, width: 2),
                          borderRadius: BorderRadius.circular(corners(context)),
                        ),
                        alignment: Alignment.center,
                        child: Text(tr('Drop to import'), style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: accentText(context))),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A small dialog asking for one line of text (tags); null: cancelled.
Future<String?> askText(BuildContext context, {required String title, required String label, String initial = '', String? hint}) => showDialog<String>(
  context: context,
  builder: (_) => TextDialog(title: title, label: label, initial: initial, hint: hint),
);

class TextDialog extends StatefulWidget {
  const TextDialog({super.key, required this.title, required this.label, this.initial = '', this.hint});
  final String title, label, initial;
  final String? hint;
  @override
  State<TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<TextDialog> {
  late final controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 400,
      child: TextField(
        key: const ValueKey('text-field'),
        controller: controller,
        autofocus: true,
        decoration: InputDecoration(labelText: widget.label, helperText: widget.hint),
        onSubmitted: (v) => Navigator.pop(context, v),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
      FilledButton(key: const ValueKey('text-ok'), onPressed: () => Navigator.pop(context, controller.text), child: Text(tr('Save'))),
    ],
  );
}

/// Maprisma Settings' sidebar: a rounded panel of entries; collapsed, an icon rail with the
/// names as tooltips. The pages, then the light/dark button and Settings at the bottom.
class ChordsSidebar extends StatelessWidget {
  const ChordsSidebar({
    super.key,
    required this.collapsed,
    required this.section,
    required this.hasSong,
    required this.busy,
    required this.appearance,
    required this.onCollapse,
    required this.onOpen,
    required this.onAppearance,
    this.songTitle,
  });
  final bool collapsed, hasSong, busy;
  final Section section;
  final String? songTitle;
  final String appearance;
  final VoidCallback onCollapse;
  final void Function(Section s) onOpen;
  final ValueChanged<String> onAppearance;

  static const width = 220.0, railWidth = 56.0, itemHeight = 32.0, gap = 4.0;

  static IconData icon(Section s, {bool on = false}) => switch (s) {
    Section.library => on ? Icons.library_music : Icons.library_music_outlined,
    Section.sheet => on ? Icons.article : Icons.article_outlined,
    Section.practice => on ? Icons.play_circle : Icons.play_circle_outline,
    Section.tuner => on ? Icons.tune : Icons.tune_outlined,
    Section.rhythm => on ? Icons.graphic_eq : Icons.graphic_eq_outlined,
    Section.askAi => on ? Icons.auto_awesome : Icons.auto_awesome_outlined,
    Section.help => on ? Icons.help : Icons.help_outline,
    Section.settings => on ? Icons.settings : Icons.settings_outlined,
  };

  static String name(Section s) => switch (s) {
    Section.library => tr('Library'),
    Section.sheet => tr('Sheet'),
    Section.practice => tr('Practice'),
    Section.tuner => tr('Tuner'),
    Section.rhythm => tr('Rhythm'),
    Section.askAi => tr('Ask AI'),
    Section.help => tr('Help'),
    Section.settings => tr('Settings'),
  };

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final radius = cornerSizes(context);
    final pill = min(radius.radius, 16.0);
    final dark = Theme.of(context).brightness == Brightness.dark;
    Widget entry(String key, IconData icon, String label, bool on, VoidCallback? onTap, {Widget? busy, VoidCallback? onLongPress, String? detail, String? tooltip}) => Padding(
      padding: const EdgeInsets.only(bottom: gap),
      child: SidebarEntry(key: ValueKey(key), icon: icon, label: label, detail: detail, on: on, radius: pill, rail: collapsed, onTap: onTap, busy: busy, onLongPress: onLongPress, tooltip: tooltip),
    );
    Widget nav(Section s, {String? detail, bool enabled = true, Widget? busy}) => entry(
      'nav-${s.name}',
      icon(s, on: section == s),
      name(s),
      section == s,
      enabled ? () => onOpen(s) : null,
      detail: detail,
      busy: busy,
      // the key, or why the page waits
      tooltip: enabled ? trf('{0} (Ctrl+{1})', [name(s), s.index + 1]) : '${name(s)}: ${tr('Open a song from the Library first.')}',
    );
    final divider = Divider(height: AppSpace.md, color: scheme.outlineVariant.withValues(alpha: .6));
    return AnimatedContainer(
      key: const ValueKey('sidebar'),
      duration: const Duration(milliseconds: 160),
      width: collapsed ? railWidth : width,
      margin: const EdgeInsets.fromLTRB(AppSpace.sm, AppSpace.sm, 0, AppSpace.sm),
      padding: EdgeInsets.all(collapsed ? AppSpace.xs : AppSpace.sm),
      decoration: BoxDecoration(color: scheme.surfaceContainer, borderRadius: BorderRadius.circular(radius.control)),
      clipBehavior: Clip.antiAlias,
      child: FocusTraversalGroup(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            entry('sidebar-toggle', collapsed ? Icons.menu : Icons.menu_open, collapsed ? tr('Show the sidebar') : tr('Collapse'), false, onCollapse),
            divider,
            Expanded(
              child: ListView(
                children: [
                  nav(Section.library, busy: busy ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)) : null),
                  nav(Section.sheet, enabled: hasSong, detail: hasSong ? songTitle : null),
                  nav(Section.practice, enabled: hasSong),
                  nav(Section.tuner),
                  nav(Section.rhythm),
                  nav(Section.askAi),
                ],
              ),
            ),
            divider,
            entry(
              'appearance-toggle',
              dark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
              dark ? tr('Light mode') : tr('Dark mode'),
              false,
              () => onAppearance(toggledAppearance(Theme.of(context).brightness)),
              onLongPress: () => onAppearance('desktop'),
              // the long label didn't fit the sidebar: the hold hint is in the tooltip only
              tooltip: appearance == 'desktop' ? (dark ? tr('Light mode') : tr('Dark mode')) : (dark ? tr('Light mode (hold: follow the desktop)') : tr('Dark mode (hold: follow the desktop)')),
            ),
            nav(Section.help),
            nav(Section.settings),
          ],
        ),
      ),
    );
  }
}

class SidebarEntry extends StatelessWidget {
  const SidebarEntry({super.key, required this.icon, required this.label, required this.on, required this.radius, required this.onTap, this.rail = false, this.busy, this.onLongPress, this.detail, this.tooltip});
  final IconData icon;
  final String label;

  /// The tooltip (the key, or why the entry is off); null: the label in the rail only.
  final String? tooltip;

  /// A second, smaller line (the open song's title).
  final String? detail;
  final bool on, rail;
  final double radius;

  /// Null: greyed out (no song open).
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget? busy;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = onTap != null;
    final color = !enabled ? scheme.onSurface.withValues(alpha: .38) : (on ? accentText(context) : scheme.onSurface);
    final text = Theme.of(context).textTheme;
    final entry = LayoutBuilder(builder: (context, box) => _entry(context, rail || box.maxWidth < 120, color, text));
    final tip = tooltip ?? (rail ? label : '');
    return Semantics(
      selected: on,
      button: true,
      enabled: enabled,
      label: label,
      child: Tooltip(message: tip, waitDuration: const Duration(milliseconds: 600), child: entry),
    );
  }

  Widget _entry(BuildContext context, bool rail, Color color, TextTheme text) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: on ? scheme.onSurface.withValues(alpha: .12) : Colors.transparent,
      borderRadius: BorderRadius.circular(radius),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        // Tab reaches every entry; Enter or Space opens it
        focusColor: scheme.onSurface.withValues(alpha: .16),
        hoverColor: scheme.onSurface.withValues(alpha: .08),
        child: SizedBox(
          height: ChordsSidebar.itemHeight,
          child: rail
              ? Center(child: busy ?? Icon(icon, size: 18, color: color))
              : Padding(
                  padding: const EdgeInsets.symmetric(horizontal: AppSpace.md),
                  child: Row(
                    children: [
                      busy ?? Icon(icon, size: 16, color: color),
                      const SizedBox(width: AppSpace.sm),
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: text.bodyMedium?.copyWith(color: color, fontWeight: on ? FontWeight.w600 : FontWeight.w400),
                        ),
                      ),
                      if (detail != null && detail!.isNotEmpty)
                        Flexible(
                          child: Text(
                            detail!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ),
                    ],
                  ),
                ),
        ),
      ),
    );
  }
}
