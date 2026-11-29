// Review round 2 of 1.4.0 (agy): the Library keeps its songs in memory and makes the facets,
// search, filters, sort and groups from them, with no disk access per interaction (#1); group
// sorting by translated names only for styles, again after a language change (#5); facet and
// category look-ups by map (#6); category_not_found in words (#7).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/labels.dart';

import 'helpers.dart';

String addSong(ChordsTest w, String title, {String artist = '', String? style, List<String> categories = const []}) {
  final e = w.library.add(title: title, artist: artist, source: SongSource(kind: SourceKind.paste), style: style);
  if (categories.isNotEmpty) w.library.setCategories(e.id, categories);
  return e.id;
}

/// Counts what the library reads from disk while [body] runs.
Future<int> diskReads(Future<void> Function() body) async {
  var reads = 0;
  SongLibrary.debugOnDiskRead = (_) => reads++;
  try {
    await body();
  } finally {
    SongLibrary.debugOnDiskRead = null;
  }
  return reads;
}

void main() {
  tearDown(() => SongLibrary.debugOnDiskRead = null);

  testWidgets('#1 filter, search, sort and Group by read nothing from disk after the first load', (tester) async {
    late String camp;
    final w = await openWindow(tester, before: (w) {
      camp = w.library.addCategory('Campfire').id;
      for (var i = 0; i < 30; i++) {
        addSong(w, 'Song $i', artist: 'Artist ${i % 3}', style: i.isEven ? 'rock' : 'jazz', categories: i % 5 == 0 ? [camp] : const []);
      }
      final fav = addSong(w, 'Wonderwall', artist: 'Oasis', style: 'rock', categories: [camp]);
      w.library.setFavourite(fav, true);
    });
    final model = w.state(tester).model;
    expect(model.entries, hasLength(31));

    final reads = await diskReads(() async {
      model.setQuery('song 1');
      expect([for (final e in model.entries) e.title]..sort(), ['Song 1', 'Song 10', 'Song 11', 'Song 12', 'Song 13', 'Song 14', 'Song 15', 'Song 16', 'Song 17', 'Song 18', 'Song 19']);
      model.setQuery('');
      model.setSort(LibrarySort.titleAsc);
      expect(model.entries.first.title, 'Song 0');
      model.setFilter(favourites: true);
      expect([for (final e in model.entries) e.title], ['Wonderwall']);
      model.setFilter(favourites: false);
      model.setArtistFilter('artist 1');
      expect(model.entries, hasLength(10));
      model.setStyleFilter('jazz');
      expect(model.entries, hasLength(5));
      model.setArtistFilter(null);
      model.setStyleFilter(null);
      model.setCategoryFilter(camp);
      expect(model.entries, hasLength(7));
      model.setCategoryFilter(null);
      for (final by in LibraryGroupBy.values) {
        model.setGroupBy(by);
      }
      expect(model.categorySongCount(camp), 7);
      expect(model.categoryById(camp)?.name, 'Campfire');
      await tester.pump();
      // the drop-downs in the window, too
      await tester.tap(find.byKey(const ValueKey('filter-style')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('filter-style-rock')).last);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('library-search')), 'wonder');
      await tester.pump();
    });
    expect(reads, 0);
    expect([for (final e in model.entries) e.title], ['Wonderwall']);
    expect(find.text('Wonderwall'), findsOneWidget);

    // a change reads the library once (one pass over the folders)
    var scans = 0;
    SongLibrary.debugOnDiskRead = (path) {
      if (path == w.library.rootDir) scans++;
    };
    model.refresh();
    SongLibrary.debugOnDiskRead = null;
    expect(scans, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('#1 the in-memory list follows every change: model edits, Undo, playing, and outside changes on show', (tester) async {
    late String a, b;
    final w = await openWindow(tester, before: (w) {
      a = addSong(w, 'Jolene', artist: 'Dolly Parton', style: 'country');
      b = addSong(w, 'Wonderwall', artist: 'Oasis', style: 'rock');
    });
    final model = w.state(tester).model;
    List<String> styles() => [for (final f in model.styleValues) f.key];

    model.setStyle(a, 'rock');
    expect(styles(), ['rock']);
    model.toggleFavourite(b);
    expect(model.hasFavourites, isTrue);
    model.setTags(a, ['campfire']);
    expect(model.allTags, {'campfire'});
    model.rename(b, 'Champagne Supernova', 'Oasis');
    model.setQuery('champagne');
    expect([for (final e in model.entries) e.id], [b]);
    model.setQuery('');
    final cat = model.addCategory('Wedding')!;
    model.setCategories(a, [cat.id]);
    expect([for (final f in model.categoryValues) f.key], [cat.id]);
    model.deleteCategory(cat.id);
    expect(model.categoryValues, isEmpty);
    model.delete(b);
    expect([for (final e in model.entries) e.id], [a]);
    w.library.undoDelete(b);
    model.refresh();
    expect(model.entries, hasLength(2));

    // Last played: the open song's play time is in the list (no reread)
    model.setSort(LibrarySort.lastPlayedDesc);
    await model.open(b);
    model.openPractice();
    await tester.pump();
    expect(model.entries.first.id, b);
    expect(model.entries.first.lastPlayedAt, isNotNull);
    model.closeSong();

    // changed from outside (the CLI): seen when the window is shown again
    w.library.setStyle(a, 'jazz');
    model.setQuery('');
    expect(styles(), ['rock']);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(styles(), ['jazz', 'rock']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('#5 artist groups sort as written; style groups by the shown name, again after a language change', (tester) async {
    final w = await openWindow(tester, settings: {'language': 'de', 'library_group': 'artist'}, before: (w) {
      for (final (artist, style) in [('rush', 'world'), ('other', 'classical'), ('pink', 'jazz'), ('abba', 'rock')]) {
        addSong(w, 'Song by $artist', artist: artist, style: style);
      }
    });
    final model = w.state(tester).model;
    // "other" is an artist, not the style Other (Sonstiges)
    expect([for (final g in model.groups) g.name], ['abba', 'other', 'pink', 'rush']);
    model.setGroupBy(LibraryGroupBy.style);
    // Jazz, Klassik, Rock, Weltmusik
    expect([for (final g in model.groups) g.key], ['jazz', 'classical', 'rock', 'world']);
    w.state(tester).setSetting('language', 'en');
    await tester.pump();
    // Classical, Jazz, Rock, World
    expect([for (final g in model.groups) g.key], ['classical', 'jazz', 'rock', 'world']);
    expect(tester.takeException(), isNull);
  });

  test('#7 a category that is gone is said in words, in every language', () {
    final e = LibraryError('category_not_found', 'No such category: c-1a2b3c4d5e6f');
    addTearDown(() => configureLanguage('en'));
    final seen = <String>{};
    for (final lang in ['en', 'de', 'fr', 'es', 'it', 'pt', 'nl', 'pl']) {
      configureLanguage(lang);
      final text = errorText(e);
      expect(text, isNot(contains('c-1a2b')), reason: lang);
      seen.add(text);
    }
    expect(seen, hasLength(8));
  });
}
