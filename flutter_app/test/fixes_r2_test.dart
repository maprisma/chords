// Fix round 2 (docs/port/agy-review-r1.md, the Flutter part; docs/port/fixes-r2.md): one
// regression test per finding. Temporary HOME, fake chooser/notifier/AI as in helpers.dart; the
// portal tests run their own in-process D-Bus server (never the session bus).
import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/desktop_dbus.dart';
import 'package:maprisma_chords/help_page.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_chords/notes_export.dart';
import 'package:maprisma_chords/notes_pdf.dart';
import 'package:maprisma_chords/pdf_export.dart';
import 'package:maprisma_chords/settings_store.dart';
import 'package:maprisma_chords/timeline_view.dart';
import 'package:pdf/pdf.dart';

import 'helpers.dart';

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
  }
}

// --- a fake desktop portal on a private bus ------------------------------------------------------

const _portalName = 'org.freedesktop.portal.Desktop';

DBusValue _response(int code, [String? uri]) => DBusDict.stringVariant({if (uri != null) 'uris': DBusArray.string([uri])});

/// The portal's FileChooser: [onOpen] gets the caller, the request path the token gives and the
/// portal's client, and returns the handle OpenFile replies with.
class _FakePortal extends DBusObject {
  _FakePortal(this.onOpen) : super(DBusObjectPath('/org/freedesktop/portal/desktop'));
  final Future<String> Function(String sender, String request) onOpen;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface != 'org.freedesktop.portal.FileChooser' || call.name != 'OpenFile') return DBusMethodErrorResponse.unknownMethod();
    final options = (call.values[2] as DBusDict).children;
    final token = ((options[const DBusString('handle_token')]! as DBusVariant).value as DBusString).value;
    final sender = call.sender ?? '';
    final handle = await onOpen(sender, portalRequestPath(sender, token));
    return DBusMethodSuccessResponse([DBusObjectPath(handle)]);
  }
}

/// A request object: records Close.
class _Request extends DBusObject {
  _Request(String path, this.closed) : super(DBusObjectPath(path));
  final List<String> closed;

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async {
    if (call.interface == 'org.freedesktop.portal.Request' && call.name == 'Close') {
      closed.add(path.value);
      return DBusMethodSuccessResponse();
    }
    return DBusMethodErrorResponse.unknownMethod();
  }
}

/// A bus that starts the portal on demand, like dbus-daemon's service activation.
class _ActivatingServer extends DBusServer {
  Future<void> Function()? onStart;
  final started = <String>[];

  @override
  Future<DBusServerStartServiceResult> startServiceByName(String name) async {
    started.add(name);
    final start = onStart;
    if (name != _portalName || start == null) return DBusServerStartServiceResult.notFound;
    await start();
    return DBusServerStartServiceResult.success;
  }
}

class _Bus {
  _Bus._(this.server, this.address, this.portal);
  final DBusServer server;
  final DBusAddress address;
  final DBusClient portal;
  final clients = <DBusClient>[];
  final closed = <String>[];

  static Future<_Bus> start({bool withPortal = true, bool activatable = false}) async {
    final dir = Directory.systemTemp.createTempSync('chords-bus-');
    final server = activatable ? _ActivatingServer() : DBusServer();
    final address = await server.listenAddress(DBusAddress.unix(dir: dir));
    final portal = DBusClient(address);
    final bus = _Bus._(server, address, portal);
    if (withPortal) await portal.requestName(_portalName);
    addTearDown(() async {
      for (final c in bus.clients) {
        await c.close();
      }
      await portal.close();
      await server.close();
      dir.deleteSync(recursive: true);
    });
    return bus;
  }

  DBusClient client() {
    final c = DBusClient(address);
    clients.add(c);
    return c;
  }

  Future<void> serve(Future<String> Function(String sender, String request) onOpen) => portal.registerObject(_FakePortal(onOpen));

  Future<void> answer(String request, int code, [String? uri, DBusClient? from]) => (from ?? portal).emitSignal(path: DBusObjectPath(request), interface: 'org.freedesktop.portal.Request', name: 'Response', values: [DBusUint32(code), _response(code, uri)]);
}

Future<String?> _choose(_Bus bus, {Duration wait = const Duration(seconds: 5)}) => chooseFileWithPortal(title: 'Open', filters: const [(name: 'Audio', patterns: ['*.mp3'])], bus: () => bus.client(), wait: wait);

// --- an analysis with a lead line and a bass line ----------------------------------------------

AnalysisResult _leadAndBass() => TestEngine.demoAnalysis().copyWith(
  melody: Melody(
    instruments: const ['guitar1', 'lead'],
    notes: [
      for (var i = 0; i < 8; i++) MelodyNote(start: i * .5, end: i * .5 + .4, midi: 64 + i % 5, instrument: 'guitar1'),
      // the engine's catch-all solo class, and a saved file's bass-tagged melody notes
      for (var i = 0; i < 8; i++) MelodyNote(start: 4 + i * .5, end: 4 + i * .5 + .4, midi: 70 + i % 3, instrument: 'lead'),
      for (var i = 0; i < 4; i++) MelodyNote(start: 8 + i * .5, end: 8 + i * .5 + .4, midi: 40 + i, instrument: 'bass'),
    ],
  ),
  band: BandAnalysis(isBand: true, instruments: const ['chords', 'solo', 'bass'], bass: [for (var i = 0; i < 4; i++) BassNote(start: i * 1.0, end: i * 1.0 + .9, midi: 31 + i)]),
);

void main() {
  group('#1 notes PDF instruments', () {
    testWidgets("melody notes tagged 'lead' or 'bass' are offered once each; the dialog opens", (tester) async {
      final w = testServices();
      final m = ChordsModel(w.services);
      addTearDown(m.dispose);
      final id = addAudioSong(w, title: 'Lead Song', analysis: _leadAndBass());
      await tester.runAsync(() => m.open(id));
      final ids = [for (final (i, _) in notesInstruments(m)) i];
      expect(ids, ['guitar1', 'bass', 'lead']);
      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (context) => TextButton(onPressed: () => unawaited(chooseNotesInstrument(context, m, const {})), child: const Text('go'))),
      ));
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('notes-pdf-lead')), findsOneWidget);
      expect(find.byKey(const ValueKey('notes-pdf-bass')), findsOneWidget);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
    });
  });

  group('#2 #14 the portal file chooser', () {
    test('a Response sent before OpenFile replies is not missed', () async {
      final bus = await _Bus.start();
      await bus.serve((sender, request) async {
        // the fastest portal: the answer goes out before the reply
        await bus.answer(request, 0, 'file:///music/fast%20song.mp3');
        return request;
      });
      expect(await _choose(bus), '/music/fast song.mp3');
    });

    test('only the portal answers: a Response from another program is ignored', () async {
      final bus = await _Bus.start();
      final spoofer = bus.client();
      await bus.serve((sender, request) async {
        // unicast to the caller on the right path, from another connection
        await spoofer.emitSignal(destination: sender, path: DBusObjectPath(request), interface: 'org.freedesktop.portal.Request', name: 'Response', values: [const DBusUint32(0), _response(0, 'file:///etc/passwd')]);
        await bus.answer(request, 0, 'file:///etc/passwd', spoofer);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        unawaited(Future<void>.delayed(const Duration(milliseconds: 50), () => bus.answer(request, 0, 'file:///music/real.mp3')));
        return request;
      });
      expect(await _choose(bus), '/music/real.mp3');
    });

    test('no answer: null after the wait, and the dialog is closed', () async {
      final bus = await _Bus.start();
      late String asked;
      await bus.serve((sender, request) async {
        asked = request;
        await bus.portal.registerObject(_Request(request, bus.closed));
        return request;
      });
      expect(await _choose(bus, wait: const Duration(milliseconds: 200)), isNull);
      expect(bus.closed, [asked]);
    });

    test('cancelled (code 1): null; an old portal moving the request is followed', () async {
      final bus = await _Bus.start();
      await bus.serve((sender, request) async {
        unawaited(Future<void>.delayed(const Duration(milliseconds: 30), () => bus.answer(request, 1)));
        return request;
      });
      expect(await _choose(bus), isNull);
      final old = await _Bus.start();
      await old.serve((sender, request) async {
        const moved = '/org/freedesktop/portal/desktop/request/old/chords1';
        unawaited(Future<void>.delayed(const Duration(milliseconds: 30), () => old.answer(moved, 0, 'file:///music/old.mp3')));
        return moved;
      });
      expect(await _choose(old), '/music/old.mp3');
    });

    test('a portal that is not running yet is started on demand (D-Bus activation)', () async {
      final bus = await _Bus.start(withPortal: false, activatable: true);
      final server = bus.server as _ActivatingServer;
      server.onStart = () async {
        await bus.portal.requestName(_portalName);
        await bus.serve((sender, request) async {
          unawaited(Future<void>.delayed(const Duration(milliseconds: 20), () => bus.answer(request, 0, 'file:///music/started.mp3')));
          return request;
        });
      };
      expect(await _choose(bus), '/music/started.mp3');
      expect(server.started, [_portalName]);
    });

    test('the token is random and the request path follows the spec', () {
      final a = portalToken(), b = portalToken();
      expect(a, isNot(b));
      expect(a, matches(RegExp(r'^chords_[0-9a-f]{32}$')));
      expect(portalRequestPath(':1.42', 'tok'), '/org/freedesktop/portal/desktop/request/1_42/tok');
    });

    test('a broken bus address or no portal: FileChooserUnavailable; Notify says false', () async {
      await expectLater(chooseFileWithPortal(title: 'x', filters: const [], bus: () => DBusClient(DBusAddress(''))), throwsA(isA<FileChooserUnavailable>()));
      expect(await notifyWithDbus('a', 'b', bus: () => DBusClient(DBusAddress('nonsense;'))), isFalse);
      final bus = await _Bus.start(withPortal: false);
      await expectLater(_choose(bus), throwsA(isA<FileChooserUnavailable>()));
    });

    test('file:// URIs: only absolute local paths, no NUL, query, fragment, port or user', () {
      for (final f in [localFilePath, ChordsHomeState.filePath]) {
        expect(f('file:///home/u/a%20b.mp3'), '/home/u/a b.mp3');
        expect(f('file://localhost/home/u/x.mp3'), '/home/u/x.mp3');
        expect(f('file:song.mp3'), isNull);
        expect(f('file:///home/u/a%00b.mp3'), isNull);
        expect(f('file:///home/u/x.mp3?y=1'), isNull);
        expect(f('file:///home/u/x.mp3#t'), isNull);
        expect(f('file://localhost:8080/x.mp3'), isNull);
        expect(f('file://me@localhost/x.mp3'), isNull);
        expect(f('file://other/x.mp3'), isNull);
        expect(f('https://example.com/x.mp3'), isNull);
      }
    });
  });

  group('#3 Shift+drag on the Timeline', () {
    testWidgets('the loop is the chords the preview showed, never one more', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w));
      final m = w.state(tester).model;
      await m.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();
      final p = m.practice!;
      expect(p.timeline[0].end, 2.0);
      final lane = find.byKey(const ValueKey('timeline-chords'));
      final box = tester.getRect(lane);
      final perSecond = box.width / m.timelineSeconds;
      double x(double t) => box.left + box.width * playLineAt + perSecond * t;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      final g = await tester.startGesture(Offset(x(.3), box.center.dy));
      for (var i = 1; i <= 10; i++) {
        await g.moveTo(Offset(x(.3 + 1.2 * i / 10), box.center.dy));
        await tester.pump();
      }
      expect(p.loopPreview, (0.0, 2.0));
      await g.up();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect((p.loopA, p.loopB), (0.0, 2.0));
      expect(p.loopPreview, isNull);
    });

    testWidgets('snapping a snapped range gives the same range', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w));
      final m = w.state(tester).model;
      await m.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();
      final p = m.practice!;
      for (final (a, b) in [(.5, 1.5), (2.5, 5.9), (6.0, 0.1)]) {
        final r = p.snapLoop(a, b)!;
        expect(p.snapLoop(r.$1, r.$2), r, reason: '$a–$b');
      }
      await p.setLoopRange(0.0, 2.0);
      expect((p.loopA, p.loopB), (0.0, 2.0));
    });

    testWidgets('leaving the Timeline mid-drag leaves no preview behind', (tester) async {
      late String id;
      final w = await openWindow(tester, before: (w) => id = addAudioSong(w));
      final m = w.state(tester).model;
      await m.open(id);
      w.state(tester).home.currentState!.open(Section.practice);
      await tester.pumpAndSettle();
      final p = m.practice!;
      final box = tester.getRect(find.byKey(const ValueKey('timeline-chords')));
      final perSecond = box.width / m.timelineSeconds;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      final g = await tester.startGesture(Offset(box.left + box.width * playLineAt + perSecond * .3, box.center.dy));
      for (var i = 1; i <= 6; i++) {
        await g.moveBy(Offset(perSecond * .4, 0));
        await tester.pump();
      }
      expect(p.loopPreview, isNotNull);
      m.setPracticeView(PracticeView.big);
      await tester.pump();
      expect(find.byType(TimelineView), findsNothing);
      expect(p.loopPreview, isNull);
      await g.up();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
    });
  });

  group('#4 settings store', () {
    late Directory dir;
    late SettingsStore store;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('chords-settings-');
      addTearDown(() => dir.deleteSync(recursive: true));
      store = SettingsStore('${dir.path}/settings.json');
    });

    test('ai_helper: a number or a NUL is dropped (read) and refused (set)', () {
      File(store.file).writeAsStringSync('{"ai_helper": 123, "language": "de"}');
      final r = store.read();
      expect(r.containsKey('ai_helper'), isFalse);
      expect(r['language'], 'de');
      File(store.file).writeAsStringSync('{"ai_helper": "claude"}');
      expect(store.read()['ai_helper'], 'claude');
      expect(() => store.set('ai_helper', 5), throwsArgumentError);
      expect(() => store.set('ai_helper', 'a\x00b'), throwsArgumentError);
      expect(() => store.set('ai_helper', 'x' * (maxAiHelperIdLength + 1)), throwsArgumentError);
      store.set('ai_helper', 'codex');
      expect(store.read()['ai_helper'], 'codex');
    });

    test('a FIFO or a symlink as settings.json is not read (no hang); set() still writes', () async {
      final fifo = await Process.run('mkfifo', [store.file]);
      expect(fifo.exitCode, 0);
      expect(store.read()['language'], 'auto');
      store.set('language', 'fr');
      expect(store.read()['language'], 'fr');
      File(store.file).deleteSync();
      final other = File('${dir.path}/elsewhere.json')..writeAsStringSync('{"language": "de"}');
      Link(store.file).createSync(other.path);
      expect(store.read()['language'], 'auto');
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a FIFO named .cho is refused, not read (the window never blocks)', () async {
      final w = testServices();
      final m = ChordsModel(w.services);
      addTearDown(m.dispose);
      final path = '${w.dir.path}/song.cho';
      expect((await Process.run('mkfifo', [path])).exitCode, 0);
      final notices = <String>[];
      final sub = m.notices.listen((n) => notices.add(n.text));
      addTearDown(sub.cancel);
      await m.importFile(path);
      await Future<void>.delayed(Duration.zero);
      expect(notices, ['song.cho can’t be read.']);
      expect(m.editing, isFalse);
    }, timeout: const Timeout(Duration(seconds: 20)));
  });

  group('#11 Ask AI while the helpers are still checked', () {
    late ChordsTest w;
    late ChordsModel m;
    late FakeAnswers ai;
    late Completer<void> gate;
    setUp(() {
      ai = FakeAnswers(const ['{"strumming":"D DU","transitions":[],"note":"x"}', '{"answer":"x"}']);
      gate = Completer<void>();
      ai.statesGate = gate;
      w = testServices(ai: ai);
      m = ChordsModel(w.services);
    });

    test("another song opened meanwhile: the first song's question is never asked", () async {
      final a = addSheet(w), b = addSheet(w, text: '{title: Other}\n[C]la [F]la\n');
      await m.open(a);
      final asking = m.askTips();
      expect(m.askingAi, isTrue, reason: 'busy from the click on');
      await m.open(b);
      gate.complete();
      await asking;
      expect(ai.prompts, isEmpty);
      expect(m.tips, isNull);
      expect(m.askingAi, isFalse);
      m.dispose();
    });

    test('Cancel during the check: nothing is asked', () async {
      await m.open(addSheet(w));
      final asking = m.askGuitarCoach('How do I strum?');
      expect(m.askingCoach, isTrue);
      m.cancelCoach();
      gate.complete();
      await asking;
      expect(ai.prompts, isEmpty);
      expect(m.coachQuestion, isNull);
      m.dispose();
    });

    test('closed during the check: no use after dispose, nothing asked', () async {
      final asking = m.askAiForSong('Hello – Band');
      expect(m.busy, isTrue);
      m.dispose();
      gate.complete();
      await asking;
      expect(ai.prompts, isEmpty);
    });
  });

  group('#12 Settings follow the model', () {
    testWidgets("Don't show again: Settings › AI shows the token hint off", (tester) async {
      final w = await openWindow(tester);
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('nav-askAi')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ask-ai-token-hint-never')));
      await tester.pumpAndSettle();
      expect(w.state(tester).settings['ai_token_hint'], isFalse);
      w.state(tester).home.currentState!.open(Section.settings);
      await tester.pumpAndSettle();
      final scroll = find.byType(Scrollable).last;
      await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-token-hint')), 250, scrollable: scroll);
      final hint = tester.widget<Switch>(find.descendant(of: find.byKey(const ValueKey('settings-ai-token-hint')), matching: find.byType(Switch)));
      expect(hint.value, isFalse);
      // the zoom of the Timeline too
      w.state(tester).model.setTimelineSeconds(16);
      await tester.pump();
      expect(w.state(tester).settings['timeline_seconds'], 16);
    });

    testWidgets('while the first helper check runs the automatic switch says checking, never off', (tester) async {
      final ai = FakeAnswers(const []);
      final gate = Completer<void>();
      ai.statesGate = gate;
      final w = await openWindow(tester, ai: ai);
      await _settle(tester);
      w.state(tester).home.currentState!.open(Section.settings);
      await tester.pump(const Duration(milliseconds: 500));
      final scroll = find.byType(Scrollable).last;
      await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-enabled')), 250, scrollable: scroll);
      expect(find.byKey(const ValueKey('settings-ai-checking')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('settings-ai-enabled')), matching: find.byType(Switch)), findsNothing);
      // a tap meanwhile saves nothing
      await tester.ensureVisible(find.byKey(const ValueKey('settings-ai-enabled')));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const ValueKey('settings-ai-enabled')), warnIfMissed: false);
      await tester.pump();
      expect(w.services.settings.read()['ai_enabled'], isNull);
      gate.complete();
      await _settle(tester);
      expect(find.byKey(const ValueKey('settings-ai-checking')), findsNothing);
      final toggle = tester.widget<Switch>(find.descendant(of: find.byKey(const ValueKey('settings-ai-enabled')), matching: find.byType(Switch)));
      expect(toggle.value, isTrue);
    });

    testWidgets('Settings opened again during a refresh keeps showing what is known', (tester) async {
      final ai = FakeAnswers(const []);
      final w = await openWindow(tester, ai: ai);
      await _settle(tester);
      expect(w.state(tester).model.aiHelpers, isNotEmpty);
      ai.statesGate = Completer<void>();
      w.state(tester).home.currentState!.open(Section.settings);
      await tester.pump(const Duration(milliseconds: 500));
      final scroll = find.byType(Scrollable).last;
      await tester.scrollUntilVisible(find.byKey(const ValueKey('settings-ai-enabled')), 250, scrollable: scroll);
      final toggle = tester.widget<Switch>(find.descendant(of: find.byKey(const ValueKey('settings-ai-enabled')), matching: find.byType(Switch)));
      expect(toggle.value, isTrue);
      ai.statesGate!.complete();
      await _settle(tester);
    });
  });

  group('#23 small UI states', () {
    testWidgets('a second Ctrl+? on Help scrolls to the keys again', (tester) async {
      final w = await openWindow(tester);
      final home = w.state(tester).home.currentState!;
      home.showShortcuts();
      await tester.pump(const Duration(milliseconds: 500));
      final first = tester.widget<HelpPage>(find.byType(HelpPage)).showShortcuts;
      home.showShortcuts();
      await tester.pump(const Duration(milliseconds: 500));
      final second = tester.widget<HelpPage>(find.byType(HelpPage)).showShortcuts;
      expect(first, greaterThan(0));
      expect(second, isNot(first));
      expect(second, greaterThan(0));
      // a plain visit does not scroll
      home.open(Section.library);
      home.open(Section.help);
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.widget<HelpPage>(find.byType(HelpPage)).showShortcuts, 0);
    });

    testWidgets('narrow window, sidebar saved collapsed: one click shows it', (tester) async {
      final w = await openWindow(tester, size: const Size(800, 860), settings: {'sidebar_collapsed': true});
      expect(tester.widget<ChordsSidebar>(find.byType(ChordsSidebar)).collapsed, isTrue);
      await tester.tap(find.byKey(const ValueKey('sidebar-toggle')));
      await tester.pumpAndSettle();
      expect(tester.widget<ChordsSidebar>(find.byType(ChordsSidebar)).collapsed, isFalse);
      expect(w.services.settings.read()['sidebar_collapsed'], isFalse);
    });

    test('a failed song look-up while hidden: a sticky notice and the desktop is told', () async {
      final w = testServices(ai: FakeAnswers(const []));
      final m = ChordsModel(w.services);
      addTearDown(m.dispose);
      m.windowHidden = true;
      final notices = <Notice>[];
      final sub = m.notices.listen(notices.add);
      addTearDown(sub.cancel);
      await m.askAiForSong('Hello – Band');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(m.busy, isFalse);
      expect(notices.where((n) => n.sticky), hasLength(1));
      expect(w.notified, hasLength(1));
      expect(w.notified.single.$1, contains('Hello – Band'));
    });

    test('a kept import without an analysis: a sheet with chords counts as edited', () {
      final w = testServices();
      final m = ChordsModel(w.services);
      addTearDown(m.dispose);
      final src = File('${w.dir.path}/kept.wav')..writeAsBytesSync(List.filled(64, 1));
      final edited = w.library.add(title: 'Kept', source: SongSource(kind: SourceKind.file, originalPath: src.path), audioSourcePath: src.path, song: ChordPro.parse('{title: Kept}\n[G]my [C]words\n')).id;
      final empty = w.library.add(title: 'Empty', source: SongSource(kind: SourceKind.file, originalPath: src.path), audioSourcePath: src.path, song: ChordPro.parse('{title: Empty}\n')).id;
      expect(w.library.readAnalysis(edited), isNull);
      expect(m.sheetEdited(edited), isTrue);
      expect(m.sheetEdited(empty), isFalse);
    });
  });

  group('#24 PDFs', () {
    test('continuation lines start at their first word (no stray space)', () {
      final pieces = splitColumns('G', 'Hello my friend how are you doing today', 12);
      expect(pieces.length, greaterThan(1));
      for (final (top, low) in pieces.skip(1)) {
        expect(low.startsWith(' '), isFalse, reason: low);
        expect(top.startsWith(' ') && top.trim().isEmpty, isFalse);
      }
      expect([for (final (_, low) in pieces) low].join(' '), 'Hello my friend how are you doing today');
      // chords on, words ended: the chords keep their columns among themselves
      final chordsOnly = splitColumns('G       C       D       Em      Am', 'la', 12);
      for (final (top, _) in chordsOnly.skip(1)) {
        expect(top.startsWith(' '), isFalse, reason: top);
      }
    });

    test('an A4 line of the columns allowed fits the page in DejaVu Sans Mono (0.602 em)', () {
      for (final f in [PdfPageFormat.a4, PdfPageFormat.letter]) {
        final cols = pdfLineColumns(f);
        expect(cols * 10.5 * 0.60205, lessThanOrEqualTo(f.width - 96), reason: '$f');
        expect(cols, greaterThan(70));
      }
    });

    test('a capo chord over a non-guitar part is spelt in the sounding key', () {
      final src = NotesSource(title: 'T', instrument: 'violin', instrumentName: 'Violin', notes: const [], key: MusicalKey.parse('E'), chordShift: 1);
      expect(notesChordShown(src, Chord.parse('C')).toString(), 'C#');
      final guitar = NotesSource(title: 'T', instrument: 'guitar1', instrumentName: 'Guitar 1', notes: const [], key: MusicalKey.parse('E'));
      expect(notesChordShown(guitar, Chord.parse('C')).toString(), 'C');
    });

    test('an infinite tempo is not printed (no crash)', () {
      final song = ChordPro.parse(sheetText);
      final facts = pdfFacts(SheetResult(played: song, map: (c) => c), song, tempo: double.infinity);
      expect(facts.any((f) => f.contains('BPM')), isFalse);
    });
  });
}
