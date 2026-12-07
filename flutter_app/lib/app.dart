import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:maprisma_ui/update.dart';
import 'package:maprisma_ui/window.dart';
import 'package:maprisma_ui/window_style.dart';

import 'appearance.dart';
import 'home.dart';
import 'core_bridge.dart';
import 'model.dart';
import 'services.dart';
import 'skin.dart';
import 'theme.dart';
import 'window.dart';

/// The whole window, dialogs included, for F12's picture (MaterialApp.builder).
final windowShot = GlobalKey(debugLabel: 'window');

/// Maprisma Chords' window in the desktop's colours and corners (re-read while it runs),
/// with the family's Esc, F12, Language, Corners, Appearance and remembered size.
class ChordsApp extends StatefulWidget {
  const ChordsApp({super.key, required this.services, this.look = const {}, this.relook = const Duration(seconds: 5), this.screenshots, this.words = const [], this.updater});
  final ChordsServices services;
  final Updater? updater;

  /// The start's words (`--page settings`, a file or a YouTube link to import); a second
  /// start's come through the runner's "open".
  final List<String> words;
  final Map<String, dynamic> look;

  /// How often the look is read again; null: only on focus and a light/dark change.
  final Duration? relook;

  /// Where F12 saves its pictures (tests); null: ~/Pictures/Maprisma Chords.
  final String? screenshots;
  @override
  State<ChordsApp> createState() => ChordsAppState();
}

class ChordsAppState extends State<ChordsApp> with WidgetsBindingObserver {
  late Map<String, dynamic> settings = widget.services.settings.read();
  late Map<String, dynamic> look = widget.look;
  late final ChordsModel model = ChordsModel(widget.services);
  late final Updater _updater;
  late final bool _ownsUpdater;
  final _navigator = GlobalKey<NavigatorState>();
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  final home = GlobalKey<ChordsHomeState>();
  Timer? _relook, _lookCooling;
  /// Maprisma Settings › App windows: see-through windows for all Maprisma apps (window_style.dart).
  WindowStyleWatcher? _windowStyle;
  bool _busy = false;

  /// The window lost the focus or hid since it last had it (an outside change may be waiting).
  bool _away = false;

  /// Esc that nothing took (rule 5a): leave a field, then Back (a side page to the library),
  /// then hide the window as `--toggle` does.
  late final esc = EscFallback(
    onClose: () {
      home.currentState?.resetForClose();
      model.windowHidden = true;
      unawaited(AppWindow.hide());
    },
    sidePage: () => home.currentState?.hasSidePage ?? false,
    onBack: () => home.currentState?.back(),
  );

  late final _windowSize = WindowSizeKeeper(
    saved: parseWindowSize(settings['window_size']),
    geometry: AppWindow.geometry,
    save: (w, h) async => widget.services.settings.set('window_size', [w, h]),
    // Maprisma Tiling on KDE sizes the window without GTK knowing (window_size.dart)
    tiled: () => tiledByMaprismaTiling('com.maprisma.Chords'),
  );

  /// Hyprland: the window's place, kept and put back each time it shows (window_size.dart).
  late final _windowPlace = WindowPlaceKeeper(
    saved: parseWindowPosition(settings['window_position']),
    save: (x, y) async => widget.services.settings.set('window_position', [x, y]),
  );

  @override
  void initState() {
    super.initState();
    configureLanguage(settings['language'] as String?);
    _ownsUpdater = widget.updater == null;
    _updater = widget.updater ??
        Updater(
          UpdateApp(
            id: 'chords',
            repo: 'maprisma/chords',
            assetPrefix: 'Maprisma-Chords',
            version: '1.7.16',
          ),
          language: currentLanguage,
        );
    if (_ownsUpdater && widget.relook != null && !Platform.environment.containsKey('FLUTTER_TEST')) {
      unawaited(_updater.start());
    }
    WidgetsBinding.instance.addObserver(this);
    esc.attach();
    AppWindow.listen(onOpen: _secondStart, onCloseRequest: () async {
      // a resize right before closing is saved first (the process may end)
      await _windowSize.flush();
      if (model.tunerMicStuck) return _quitForStuckMicrophone();
      home.currentState?.resetForClose();
      // while an import runs the window only hides (the app goes on)
      if (model.busy) model.windowHidden = true;
      await AppWindow.close();
    });
    // the close button asks Dart first (close-request above), so a pending size is saved
    unawaited(AppWindow.guard(true));
    HardwareKeyboard.instance.addHandler(_f12);
    _windowPlace.start();
    model.addListener(_modelChanged);
    model.onSettingSaved = _settingSaved;
    if (widget.relook case final every?) {
      _relook = Timer.periodic(every, (_) => _reloadLook());
      _windowStyle = WindowStyleWatcher();
    }
    if (widget.words.isNotEmpty) WidgetsBinding.instance.addPostFrameCallback((_) => openWords(widget.words));
    _titlebar();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    esc.detach();
    HardwareKeyboard.instance.removeHandler(_f12);
    model.removeListener(_modelChanged);
    model.dispose();
    if (_ownsUpdater) _updater.dispose();
    _windowSize.dispose();
    _windowPlace.dispose();
    _relook?.cancel();
    _windowStyle?.dispose();
    _lookCooling?.cancel();
    super.dispose();
  }

  /// While an import runs the close button hides instead of quitting (rule 6).
  void _modelChanged() {
    if (model.busy != _busy) {
      _busy = model.busy;
      unawaited(AppWindow.busy(_busy));
    }
  }

  bool _quitting = false;

  /// A tuner stop was not confirmed and the engine did not exit ([ChordsModel.tunerMicStuck]):
  /// every close or hide (the close button, also while an import runs, Esc, Ctrl+W, the bar's
  /// --toggle) quits for real, so the engine is ended (quit, TERM, KILL) and the app exits; the
  /// error says "Close Maprisma Chords to end it".
  Future<void> _quitForStuckMicrophone() async {
    if (_quitting) return;
    _quitting = true;
    try {
      await model.endEngine().timeout(const Duration(seconds: 3));
    } on Object {
      // it was sent TERM and KILL; the engine also gets SIGTERM when this process ends (PR_SET_PDEATHSIG)
    }
    exit(0);
  }

  @override
  void didChangeMetrics() => _windowSize.resized();

  @override
  void didChangePlatformBrightness() => _reloadLook();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _windowPlace.lifecycle(AppLifecycleStateName.values.byName(state.name));
    // hidden (Esc, Ctrl+W, the bar's --toggle) or gone: practice, tuner and rhythm stop
    if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      model.windowHidden = true;
      if (model.tunerMicStuck) {
        unawaited(_quitForStuckMicrophone());
        return;
      }
      unawaited(model.practice?.hold());
      unawaited(model.stopTunerSession());
      unawaited(model.stopRhythmSession());
    }
    // away: the focus went elsewhere (a terminal with the CLI, the Python app) or the window hid
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.hidden || state == AppLifecycleState.paused) {
      _away = true;
    }
    // back: notices are seen in the window, and songs changed meanwhile from outside are read
    // again (the Library's filters work from memory)
    if (state == AppLifecycleState.resumed) {
      if (_away) model.refreshFromOutside();
      _away = false;
      model.windowHidden = false;
    }
    if (state == AppLifecycleState.resumed && _lookCooling?.isActive != true) _reloadLook();
  }

  Future<void> _reloadLook() async {
    _lookCooling?.cancel();
    _lookCooling = Timer(const Duration(seconds: 2), () {});
    try {
      final fresh = await widget.services.readLook();
      if (!mounted || jsonEncode(fresh) == jsonEncode(look)) return;
      setState(() => look = fresh);
      _titlebar();
    } on Object {
      // the old look stays
    }
  }

  ThemeData theme(Brightness platform, double radius) => appearanceTheme(
    platform,
    look['colors'] as Map? ?? {},
    radius,
    settings['appearance'] as String? ?? 'desktop',
    fonts: look['fonts'] as Map?,
    skin: settings[skinKey] as String?,
  );

  void _titlebar() {
    final platform = WidgetsBinding.instance.platformDispatcher.platformBrightness;
    final t = theme(platform, 12);
    final s = t.colorScheme;
    AppWindow.titlebar(
      t.brightness == Brightness.dark,
      background: colorToHex(s.surface),
      foreground: colorToHex(s.onSurface),
      border: colorToHex(s.outlineVariant),
    );
  }

  /// A second start's words: `--page <name>`, a file or a link to import.
  void openWords(List<String> words) {
    model.windowHidden = false;
    home.currentState?.openWords(words);
  }

  /// A second start: it shows the window with the library as it is now (a song the CLI or the
  /// Python app just added or changed), then does what its words say.
  void _secondStart(List<String> words) {
    model.refresh();
    openWords(words);
  }

  /// The model saved a setting itself (a Practice toggle, the zoom, "Don't show again"): the
  /// copy the pages show is read again (Settings never shows an old value).
  void _settingSaved(String key) {
    if (!mounted) return;
    void reread() {
      if (mounted) setState(() => settings = widget.services.settings.read());
    }

    // never a setState while a frame is being built
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) => reread());
    } else {
      reread();
    }
  }

  /// Settings › Language, Corners, F12 and the rest: saved, then shown at once.
  void setSetting(String key, Object? value) {
    try {
      widget.services.settings.set(key, value);
    } on Object {
      _toast(tr('Could not save the setting.'));
      return;
    }
    setState(() {
      settings = widget.services.settings.read();
      if (key == 'language') configureLanguage(settings['language'] as String?);
      if (key == 'timeline_seconds' && value is num) {
        model.setTimelineSeconds(value.toDouble(), persist: false);
      }
      if (key == 'timeline_beat' && value is bool) {
        model.setBeatLane(value, persist: false);
      }
      if (key == 'note_capture' && value is String) {
        model.onNoteCaptureChanged(value);
      }
      if (key == 'practice_speed_range') {
        final open = model.practice;
        if (open != null) unawaited(open.setSpeedRange(SpeedRange.of(value)));
      }
    });
    if (key.startsWith('ai_')) model.aiSettingsChanged(key);
    // style groups sort by their translated names
    if (key == 'language') model.languageChanged();
    if (key == 'appearance' || key == skinKey) _titlebar();
  }

  // --- F12 ----------------------------------------------------------------------------------
  bool _shooting = false;

  bool _f12(KeyEvent event) {
    if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.f12) return false;
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isShiftPressed || keys.isAltPressed || keys.isMetaPressed) return false;
    if (settings['screenshot_key'] == false) return false;
    unawaited(takeScreenshot());
    return true;
  }

  void _toast(String text) => _messenger.currentState?.showSnackBar(SnackBar(content: Text(text)));

  static String _why(Object error) => switch (error) {
        FileSystemException(:final osError?) => osError.message,
        FileSystemException(:final message) => message,
        _ => '$error',
      };

  Future<void> takeScreenshot() async {
    if (_shooting) return;
    _shooting = true;
    String path;
    try {
      final boundary = windowShot.currentContext?.findRenderObject();
      if (boundary is! RenderRepaintBoundary || !boundary.hasSize || boundary.size.isEmpty) throw StateError(tr('The window drew nothing.'));
      final image = await boundary.toImage(pixelRatio: View.of(context).devicePixelRatio);
      final ByteData? png;
      try {
        png = await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
      if (png == null) throw StateError(tr('The window drew nothing.'));
      path = saveScreenshot(
        widget.screenshots ?? screenshotFolder(appName: 'Maprisma Chords'),
        png.buffer.asUint8List(),
        filePrefix: 'maprisma-chords',
      );
    } on Object catch (e) {
      _shooting = false;
      if (mounted) _toast(trf('The screenshot could not be saved: {0}', [_why(e)]));
      return;
    }
    try {
      final where = _navigator.currentContext;
      if (where != null && where.mounted) {
        final note = await showDialog<String>(context: where, builder: (_) => ScreenshotNoteDialog(path: path));
        try {
          saveScreenshotNote(path, note ?? '');
        } on Object catch (e) {
          if (mounted) _toast(trf('The note could not be saved: {0}', [_why(e)]));
        }
      }
    } finally {
      _shooting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final radius = cornerRadius(settings['corners'] as String? ?? 'desktop', look['rounding'] as int?);
    final style = _windowStyle;
    if (style == null) return _app(context, radius, 1);
    return ValueListenableBuilder<double>(valueListenable: style, builder: (context, alpha, _) => _app(context, radius, alpha));
  }

  Widget _app(BuildContext context, double radius, double alpha) {
    return MaterialApp(
      title: tr('Maprisma Chords'),
      navigatorKey: _navigator,
      scaffoldMessengerKey: _messenger,
      navigatorObservers: [esc],
      builder: (context, child) => RepaintBoundary(key: windowShot, child: esc.wrap(child!)),
      locale: Locale(currentLanguage),
      supportedLocales: [for (final code in languageNames.keys) Locale(code)],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      debugShowCheckedModeBanner: false,
      theme: withWindowAlpha(theme(MediaQuery.platformBrightnessOf(context), radius), alpha),
      home: ChordsHome(
        key: home,
        model: model,
        settings: settings,
        onSetting: setSetting,
        updater: _updater,
      ),
    );
  }
}

/// "Screenshot saved": where, and a field for what is wrong (Done, Enter, Esc keep the text).
class ScreenshotNoteDialog extends StatefulWidget {
  const ScreenshotNoteDialog({super.key, required this.path});
  final String path;
  @override
  State<ScreenshotNoteDialog> createState() => _ScreenshotNoteDialogState();
}

class _ScreenshotNoteDialogState extends State<ScreenshotNoteDialog> {
  final _note = TextEditingController();

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  void _done() => Navigator.pop(context, _note.text);

  @override
  Widget build(BuildContext context) => PopScope<String>(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _done();
        },
        child: AlertDialog(
          title: Text(tr('Screenshot saved')),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(trf('Saved as {0}', [homeShort(widget.path)])),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('screenshot-note'),
                  controller: _note,
                  autofocus: true,
                  maxLength: screenshotNoteLimit,
                  decoration: InputDecoration(hintText: tr('What is wrong? (optional)'), counterText: ''),
                  onSubmitted: (_) => _done(),
                ),
              ],
            ),
          ),
          actions: [FilledButton(onPressed: _done, child: Text(tr('Done')))],
        ),
      );
}
