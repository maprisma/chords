import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:maprisma_core_kit/process.dart' as kit show ProcessRunner;
import 'package:maprisma_ui/screenshot.dart';
import 'package:maprisma_ui/settings.dart' show TrayStrings, WindowsTrayClient;
import 'package:maprisma_ui/update.dart';
import 'package:maprisma_ui/window.dart';
import 'package:maprisma_ui/window_style.dart' show withWindowAlpha;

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
  const ChordsApp({super.key, required this.services, this.look = const {}, this.relook = const Duration(seconds: 5), this.screenshots, this.words = const [], this.updater, this.startUpdater = false, this.window, this.windowEnvironment, this.windowProcessRunner});
  final ChordsServices services;
  final Updater? updater;

  /// Whether the app's own updater checks for updates (main: true; tests: false).
  final bool startUpdater;

  /// The runner's window channel (tests: a FakeWindowChannel); null: [appWindow].
  final WindowChannelApi? window;

  /// The desktop the window's size and place follow (Maprisma Tiling's kwinrc, Hyprland) and
  /// how hyprctl runs; null: this process's environment and the real hyprctl (tests: a
  /// private home and a fake).
  final Map<String, String>? windowEnvironment;
  final kit.ProcessRunner? windowProcessRunner;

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
  late final WindowChannelApi window = widget.window ?? appWindow;
  late Map<String, dynamic> settings = widget.services.settings.read();
  late final ChordsModel model = ChordsModel(widget.services);
  late final UpdaterStarter _updates;
  late final AppWindowEvents _events;
  final _navigator = GlobalKey<NavigatorState>();
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  final home = GlobalKey<ChordsHomeState>();
  bool _busy = false;

  /// The desktop's look (colours, fonts, corners), read again while the app runs, and
  /// Maprisma Settings › App windows (see-through windows for all Maprisma apps).
  late final _looks = LookRefresher(
    read: widget.services.readLook,
    initial: widget.look,
    every: widget.relook,
    onChanged: (_) {
      if (!mounted) return;
      setState(() {});
      _titlebar();
    },
  );
  Map<String, dynamic> get look => _looks.look;
  GlobalSkinWatcher? _globalSkin;

  /// The window lost the focus or hid since it last had it (an outside change may be waiting).
  bool _away = false;

  /// Esc that nothing took (rule 5a): leave a field, then Back (a side page to the library),
  /// then hide the window as `--toggle` does.
  late final esc = EscFallback(
    onClose: () {
      home.currentState?.resetForClose();
      model.windowHidden = true;
      unawaited(window.hide());
    },
    sidePage: () => home.currentState?.hasSidePage ?? false,
    onBack: () => home.currentState?.back(),
  );

  /// The window's size (rule 5a) in settings.json's window_size; Maprisma Tiling on KDE sizes
  /// the window without GTK knowing.
  late final _windowSize = WindowSizeController(
    window: window,
    read: (key) => settings[key],
    write: widget.services.settings.set,
    tilingAppId: 'com.maprisma.Chords',
    environment: widget.windowEnvironment,
    processRunner: widget.windowProcessRunner,
  );

  /// Hyprland: the window's place (window_position), kept and put back each time it shows.
  late final _windowPlace = WindowPlaceController(
    read: (key) => settings[key],
    write: widget.services.settings.set,
    environment: widget.windowEnvironment,
    processRunner: widget.windowProcessRunner,
  );

  /// The title bar follows the palette (dark or light, plus the GTK header bar colours).
  late final _titlebarSync = TitlebarSync(window: window, theme: (platform) => theme(platform, 12), colors: true);

  static String _installedAppVersion() {
    if (Platform.isLinux) return readInstalledAppVersion(fallback: '0.0.0-dev');
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final vf = File('$exeDir/data/flutter_assets/version.json');
      if (vf.existsSync()) {
        final raw = jsonDecode(vf.readAsStringSync());
        if (raw is Map && raw['version'] is String) {
          final v = (raw['version'] as String).split('+').first.trim();
          if (v.isNotEmpty) return v;
        }
      }
    } catch (_) {}
    return '1.8.1';
  }

  @override
  void initState() {
    super.initState();
    configureLanguage(settings['language'] as String?);
    if (Platform.isWindows) {
      final ts = TrayStrings(currentLanguage);
      unawaited(
        WindowsTrayClient.defaultClient.setLabels(
          open: '${ts.tr('Open')} – Maprisma Chords',
          quit: ts.tr('Quit'),
        ),
      );
    }
    _updates = UpdaterStarter(
      given: widget.updater,
      create: () => Updater(
        UpdateApp(
          id: 'chords',
          repo: 'maprisma/chords',
          assetPrefix: 'Maprisma-Chords',
          version: _installedAppVersion(),
        ),
        language: currentLanguage,
      ),
      startUpdater: widget.startUpdater,
    )..start();
    WidgetsBinding.instance.addObserver(this);
    esc.attach();
    _events = AppWindowEvents(window, onCloseRequest: () async {
      // a resize right before closing is saved first (the process may end)
      await _windowSize.flush();
      if (model.tunerMicStuck) return _quitForStuckMicrophone();
      home.currentState?.resetForClose();
      // while an import runs the window only hides (the app goes on)
      if (model.busy) model.windowHidden = true;
      await window.close();
    });
    _events.open.listen(_secondStart);
    // the close button asks Dart first (close-request above), so a pending size is saved
    unawaited(window.guard(true));
    _shots.attach();
    _windowPlace.start();
    _windowSize.start();
    model.addListener(_modelChanged);
    model.onSettingSaved = _settingSaved;
    _looks.start();
    if (widget.relook != null) {
      _globalSkin = GlobalSkinWatcher()..addListener(_titlebar);
    }
    if (widget.words.isNotEmpty) WidgetsBinding.instance.addPostFrameCallback((_) => openWords(widget.words));
    _titlebar();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    esc.detach();
    _shots.detach();
    model.removeListener(_modelChanged);
    model.dispose();
    _updates.dispose();
    _windowSize.dispose();
    _windowPlace.dispose();
    _looks.dispose();
    _globalSkin?.removeListener(_titlebar);
    _globalSkin?.dispose();
    _events.dispose();
    super.dispose();
  }

  /// While an import runs the close button hides instead of quitting (rule 6).
  void _modelChanged() {
    if (model.busy != _busy) {
      _busy = model.busy;
      unawaited(window.busy(_busy));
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

  // The window's size, place and look follow metrics, lifecycle and brightness themselves
  // (WindowSizeController, WindowPlaceController, LookRefresher).
  @override
  void didChangePlatformBrightness() {
    if (!mounted) return;
    setState(() {});
    if ((look['colors'] as Map?)?.isEmpty ?? true) _titlebar();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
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
  }

  String get _effectiveSkin => resolveAppSkin(settings[skinKey] as String?, globalSkin: _globalSkin?.value);

  ThemeData theme(Brightness platform, double radius) => appearanceTheme(
    platform,
    look['colors'] as Map? ?? {},
    radius,
    settings['appearance'] as String? ?? 'desktop',
    fonts: look['fonts'] as Map?,
    skin: _effectiveSkin,
  );

  void _titlebar() => unawaited(_titlebarSync.sync());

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
      if (key == 'timeline_griffe' && value is bool) {
        model.setGriffeLane(value, persist: false);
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
  late final _shots = F12Screenshots(
    windowShot: windowShot,
    navigator: _navigator,
    messenger: _messenger,
    appName: 'Maprisma Chords',
    filePrefix: 'maprisma-chords',
    folder: () => widget.screenshots,
    enabled: () => settings['screenshot_key'] != false,
    language: () => currentLanguage,
  );

  /// F12's picture of the whole window with the note dialog (the kit's [F12Screenshots]).
  Future<void> takeScreenshot() => _shots.take();

  void _toast(String text) => _messenger.currentState?.showSnackBar(SnackBar(content: Text(text)));

  @override
  Widget build(BuildContext context) {
    final radius = cornerRadius(settings['corners'] as String? ?? 'desktop', look['rounding'] as int?);
    final listenables = <Listenable>[?_looks.windowStyle, ?_globalSkin];
    if (listenables.isEmpty) return _app(context, radius, 1);
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) => _app(context, radius, _looks.windowStyle?.value ?? 1),
    );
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
        updater: _updates.updater,
        window: window,
      ),
    );
  }
}
