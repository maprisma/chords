// Review round 3 of 1.4.0 (agy): the in-memory Library follows outside changes (the CLI, the
// Python app) while the window stays visible: a focus that comes back reads the library again
// (at most once a second, never while an import runs), a second start reads it, and a row
// deleted from outside opens, deletes or stars nothing but goes (#1); a deferred Last played
// entry never overwrites a newer one (#2); a failed size or list read keeps the list and the
// remembered filters (#3).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

String addSong(ChordsTest w, String title, {String artist = '', String? style}) =>
    w.library.add(title: title, artist: artist, source: SongSource(kind: SourceKind.paste), style: style).id;

ChordsHomeState home(WidgetTester tester, ChordsTest w) => w.state(tester).home.currentState!;

/// A focus switch to another window and back (the window stays mapped: no hidden).
void focusAwayAndBack(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

/// How often the library's folder is scanned while [body] runs.
int scans(ChordsTest w, void Function() body) {
  var n = 0;
  SongLibrary.debugOnDiskRead = (path) {
    if (path == w.library.rootDir) n++;
  };
  try {
    body();
  } finally {
    SongLibrary.debugOnDiskRead = null;
  }
  return n;
}

Future<void> secondStart(WidgetTester tester, List<String> words) => tester.binding.defaultBinaryMessenger.handlePlatformMessage(
  'maprisma-chords/window',
  const StandardMethodCodec().encodeMethodCall(MethodCall('open', words)),
  (_) {},
);

void main() {
  tearDown(() => SongLibrary.debugOnDiskRead = null);

  testWidgets('#1 a focus switch reads outside changes again, at most once a second, not during an import', (tester) async {
    late String a;
    final w = await openWindow(tester, before: (w) => a = addSong(w, 'Jolene', artist: 'Dolly Parton', style: 'country'));
    final model = w.state(tester).model;
    List<String> styles() => [for (final f in model.styleValues) f.key];

    // the CLI changes the style while the window stays visible
    w.library.setStyle(a, 'jazz');
    expect(styles(), ['country']);
    focusAwayAndBack(tester);
    await tester.pump();
    expect(styles(), ['jazz']);

    // focus that comes and goes at once: one read now, one more when the second is over
    w.library.setStyle(a, 'rock');
    expect(scans(w, () {
      for (var i = 0; i < 5; i++) {
        focusAwayAndBack(tester);
      }
    }), 0);
    expect(styles(), ['jazz']);
    await tester.pump(const Duration(seconds: 1));
    expect(styles(), ['rock']);
    // no change waiting: no further read
    await tester.pump(const Duration(seconds: 2));

    // while an import runs nothing is read (the import reads the library when it ends)
    model.job = ImportJob('import');
    w.library.setStyle(a, 'folk');
    expect(scans(w, () => focusAwayAndBack(tester)), 0);
    expect(styles(), ['rock']);
    model.job = null;
    await tester.pump(const Duration(seconds: 2));
    focusAwayAndBack(tester);
    await tester.pump();
    expect(styles(), ['folk']);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('#1 a second start reads the library: a song the CLI just added opens and is in the list', (tester) async {
    final w = await openWindow(tester, before: (w) => addSong(w, 'Jolene'));
    final model = w.state(tester).model;
    expect(model.entries, hasLength(1));

    // added from outside while the window is visible, then `maprisma-chords --song <id>`
    final fresh = addSong(w, 'Wonderwall', artist: 'Oasis');
    await secondStart(tester, ['--song', fresh]);
    await tester.pumpAndSettle();
    expect(model.currentId, fresh);
    expect(home(tester, w).section, Section.sheet);
    expect([for (final e in model.entries) e.title]..sort(), ['Jolene', 'Wonderwall']);

    // Practice and back: the song is in the list with its play time
    model.setSort(LibrarySort.lastPlayedDesc);
    model.openPractice();
    await tester.pump();
    expect(model.entries.first.id, fresh);
    expect(model.entries.first.lastPlayedAt, isNotNull);

    // a second start without words reads it, too
    addSong(w, 'Hallelujah');
    await secondStart(tester, const []);
    await tester.pump();
    expect(model.entries, hasLength(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('#1 a row deleted from outside opens nothing (not the song open before) and goes', (tester) async {
    late String a, b, c, d;
    final w = await openWindow(tester, before: (w) {
      a = addSong(w, 'Jolene');
      b = addSong(w, 'Wonderwall');
      c = addSong(w, 'Hallelujah');
      d = addSong(w, 'Yesterday');
    });
    final model = w.state(tester).model;
    // a song was open before (the Library shows, the song stays loaded)
    await model.open(a);
    await tester.pump();
    expect(model.hasSong, isTrue);
    expect(home(tester, w).section, Section.library);

    // the CLI deletes Wonderwall; its row is still in the list
    w.library.delete(b);
    expect(find.byKey(ValueKey('song-$b')), findsOneWidget);
    await tester.tap(find.text('Wonderwall'));
    await tester.pumpAndSettle();
    expect(home(tester, w).section, Section.library);
    expect(model.currentId, a);
    expect(find.byKey(ValueKey('song-$b')), findsNothing);

    // Delete and ★ on a row deleted from outside: the row goes
    w.library.delete(c);
    model.delete(c);
    expect([for (final e in model.entries) e.id], unorderedEquals([a, d]));
    w.library.delete(d);
    expect([for (final e in model.entries) e.id], contains(d));
    model.toggleFavourite(d);
    expect([for (final e in model.entries) e.id], [a]);

    // open() takes the entry as it is on disk now (renamed from outside)
    w.library.rename(a, title: 'Jolene (live)');
    await model.open(a);
    expect(model.entries.single.title, 'Jolene (live)');
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('#2 the deferred Last played entry never overwrites a newer one', (tester) async {
    late String a;
    final w = await openWindow(tester, before: (w) => a = addSong(w, 'Jolene', style: 'country'));
    final model = w.state(tester).model;
    await model.open(a);
    model.openPractice();
    // before the deferred entry lands: a newer one (changed from outside, read again)
    w.library.setStyle(a, 'jazz');
    model.refresh();
    await tester.pump();
    final e = model.entries.single;
    expect(e.style, 'jazz');
    expect(e.lastPlayedAt, isNotNull);
    model.closeSong();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('#3 a failed size or list read keeps the list, the disk usage and the remembered filters', (tester) async {
    late String a, b;
    final w = await openWindow(tester, before: (w) {
      a = addSong(w, 'Jolene', style: 'rock');
      b = addSong(w, 'Wonderwall', style: 'jazz');
    });
    final model = w.state(tester).model;
    model.setStyleFilter('rock');
    expect([for (final e in model.entries) e.id], [a]);
    final usage = model.diskUsage;

    // a song folder removed while it is measured
    SongLibrary.debugOnDiskRead = (path) {
      if (path == w.library.entryDir(b)) throw FileSystemException('gone', path);
    };
    model.refresh();
    SongLibrary.debugOnDiskRead = null;
    expect(model.filterStyle, 'rock');
    expect([for (final e in model.entries) e.id], [a]);
    expect(model.diskUsage, usage);
    expect(w.services.settings.read()['library_filter_style'], 'rock');

    // the library folder can't be listed for a moment
    SongLibrary.debugOnDiskRead = (path) {
      if (path == w.library.rootDir) throw FileSystemException('busy', path);
    };
    model.refresh();
    SongLibrary.debugOnDiskRead = null;
    expect(model.filterStyle, 'rock');
    expect([for (final e in model.entries) e.id], [a]);
    expect([for (final f in model.styleValues) f.key]..sort(), ['jazz', 'rock']);
    expect(w.services.settings.read()['library_filter_style'], 'rock');

    // read again: all as before
    model.refresh();
    expect([for (final e in model.entries) e.id], [a]);
    expect(tester.takeException(), isNull);
  });
}
