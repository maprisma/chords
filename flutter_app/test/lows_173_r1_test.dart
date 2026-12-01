// 1.7.3, agy release review round 1: notification text is never markup, YouTube is searched
// only on a click, Ask AI mounted fresh keeps a foreign prompt out of the field, and
// user-dirs.dirs is read bounded.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/desktop_dbus.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';
import 'package:maprisma_chords/services.dart';

import 'helpers.dart';

void main() {
  group('notification text', () {
    test('markup, link and control characters from a file name or helper output stay plain', () {
      expect(
        notificationText('<a href="https://evil.example">Click</a> & <b>bold</b>\n\x07\x1b[31m'),
        '&lt;a href="https://evil.example"&gt;Click&lt;/a&gt; &amp; &lt;b&gt;bold&lt;/b&gt;   [31m',
      );
      expect(notificationText('&amp;'), '&amp;amp;', reason: 'an entity in the text is shown, not decoded');
    });

    test('long text is cut (after the escaping cannot be cut in half)', () {
      final out = notificationText('<' * 1000, max: 10);
      expect(out, '${'&lt;' * 10}…');
      expect(notificationText('ä' * 500).runes.length, 401);
    });
  });

  group('YouTube is searched only on a click', () {
    test('an AI song look-up and opening the AI song search nothing on YouTube', () async {
      final w = testServices(
        ai: FakeAnswers(const ['{"key":"Am","sections":[{"name":"Verse","bars":["Am","C"]}]}']),
      );
      final m = ChordsModel(w.services);
      addTearDown(m.dispose);
      await m.refreshAiHelpers();
      await m.askAiForSong('Jolene – Dolly Parton');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final song = w.library.list().single;
      expect(song.source.kind, SourceKind.ai);
      expect(song.hasAudio, isFalse);
      // opened again later (and from the library)
      await m.open(song.id);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(w.engine.calls.where((c) => c.startsWith('youtube_search')), isEmpty);
      expect(m.searchingVideos, isFalse);

      // the card's "Find videos & streams" button
      await m.searchVideosForSong('Jolene Dolly Parton', forSongId: song.id, force: true);
      expect(w.engine.calls.where((c) => c.startsWith('youtube_search')), ['youtube_search Jolene Dolly Parton']);
    });

    testWidgets('the sheet of an AI song offers the search button and searches only on its click', (tester) async {
      final ai = FakeAnswers(const ['{"key":"Am","sections":[{"name":"Verse","bars":["Am","C"]}]}']);
      final w = await openWindow(tester, ai: ai);
      await tester.pumpAndSettle();
      final model = w.state(tester).model;
      await tester.runAsync(() async {
        await model.refreshAiHelpers();
        await model.askAiForSong('Jolene – Dolly Parton');
      });
      await tester.pumpAndSettle();
      w.state(tester).home.currentState!.open(Section.sheet);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('suggested-videos-card')), findsOneWidget);
      expect(w.engine.calls.where((c) => c.startsWith('youtube_search')), isEmpty);
      final button = find.byKey(const ValueKey('retry-suggested-videos'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(w.engine.calls.where((c) => c.startsWith('youtube_search')), hasLength(1));
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('Ask AI mounted while a song look-up runs keeps a chord prompt out of the field', (tester) async {
    final ai = FakeAnswers(const ['{"key":"Am","sections":[{"name":"Verse","bars":["Am","C"]}]}'], delay: const Duration(milliseconds: 400));
    final w = await openWindow(tester, ai: ai);
    await tester.pumpAndSettle();
    final home = w.state(tester).home.currentState!;
    final model = w.state(tester).model;
    home.open(Section.library);
    await tester.pumpAndSettle();
    await tester.runAsync(model.refreshAiHelpers);
    final lookUp = model.askAiForSong('Jolene – Dolly Parton');
    await tester.pump(const Duration(milliseconds: 50));
    expect(model.job?.stage, 'ai');
    // another page asks about a chord: the page opens fresh, on the running look-up
    home.openAskAi(prompt: 'How do I play Am?', category: 'chords');
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byKey(const ValueKey('ask-ai-cancel')), findsOneWidget);
    expect(tester.widget<TextField>(find.byKey(const ValueKey('ask-ai-field'))).controller!.text, isNot('How do I play Am?'));
    await tester.tap(find.byKey(const ValueKey('ask-ai-cancel')));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.runAsync(() => lookUp);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  group('user-dirs.dirs', () {
    late Directory dir;
    late Map<String, String> env;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('chords-userdirs-');
      addTearDown(() => dir.deleteSync(recursive: true));
      env = {'HOME': dir.path, 'XDG_CONFIG_HOME': '${dir.path}/.config'};
      Directory('${dir.path}/.config').createSync();
    });
    String userDirs() => '${dir.path}/.config/user-dirs.dirs';

    test('a regular file is used', () {
      File(userDirs()).writeAsStringSync('XDG_DOCUMENTS_DIR="\$HOME/Docs"\n');
      expect(ChordsServices.defaultExportDir(env), '${dir.path}/Docs/Maprisma Chords');
    });

    test('a symlink is not followed', () {
      final target = File('${dir.path}/elsewhere')..writeAsStringSync('XDG_DOCUMENTS_DIR="/tmp/elsewhere"\n');
      Link(userDirs()).createSync(target.path);
      expect(ChordsServices.defaultExportDir(env), '${dir.path}/Documents/Maprisma Chords');
    });

    test('a FIFO does not block and an oversized file is refused', () async {
      final made = await Process.run('mkfifo', [userDirs()]);
      expect(made.exitCode, 0);
      expect(ChordsServices.defaultExportDir(env), '${dir.path}/Documents/Maprisma Chords');
      File(userDirs()).deleteSync();
      File(userDirs()).writeAsStringSync('XDG_DOCUMENTS_DIR="\$HOME/Docs"\n${'#' * (70 * 1024)}\n');
      expect(ChordsServices.defaultExportDir(env), '${dir.path}/Documents/Maprisma Chords');
    });
  });
}
