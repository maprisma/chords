// Library filter drop-downs, Group by, group cards (collapse remembered, own scroll area, lazy
// rows), Style… / Categories… / Manage categories…, and where a style comes from (genre tag,
// Ask AI) — docs/library-groups.md.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/library_groups.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

String addSong(ChordsTest w, String title, {String artist = '', String? style, List<String> categories = const []}) {
  final e = w.library.add(title: title, artist: artist, source: SongSource(kind: SourceKind.paste), style: style);
  if (categories.isNotEmpty) w.library.setCategories(e.id, categories);
  return e.id;
}

Future<void> choose(WidgetTester tester, String dropDown, String item) async {
  await tester.tap(find.byKey(ValueKey(dropDown)));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(ValueKey(item)).last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Artist, Style and Category drop-downs list the values with counts, combine and are remembered', (tester) async {
    late String camp;
    final w = await openWindow(tester, before: (w) {
      camp = w.library.addCategory('Campfire', color: '#e0a030').id;
      addSong(w, 'Wonderwall', artist: 'Oasis', style: 'rock', categories: [camp]);
      addSong(w, 'Supersonic', artist: 'oasis', style: 'rock');
      addSong(w, 'Jolene', artist: 'Dolly Parton', style: 'country', categories: [camp]);
    });
    expect(find.text('Artist: All'), findsOneWidget);
    expect(find.text('Style: All'), findsOneWidget);
    expect(find.text('Category: All'), findsOneWidget);

    // the Artist menu: All + each artist (first spelling) with its count
    await tester.tap(find.byKey(const ValueKey('filter-artist')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('filter-artist-all')), findsOneWidget);
    final oasis = find.byKey(const ValueKey('filter-artist-oasis'));
    expect(find.descendant(of: oasis, matching: find.text('Oasis')), findsOneWidget);
    expect(find.descendant(of: oasis, matching: find.text('2')), findsOneWidget);
    await tester.tap(oasis);
    await tester.pumpAndSettle();
    expect(find.text('Artist: Oasis'), findsOneWidget);
    expect(find.text('Jolene'), findsNothing);
    expect(find.text('Wonderwall'), findsOneWidget);
    expect(w.services.settings.read()['library_filter_artist'], 'oasis');

    // + Category (AND), + the search text
    await choose(tester, 'filter-category', 'filter-category-$camp');
    expect(find.text('Supersonic'), findsNothing);
    expect(find.text('Wonderwall'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('library-search')), 'super');
    await tester.pump();
    expect(find.byKey(const ValueKey('library-empty')), findsOneWidget);
    expect(find.text('No song matches.'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('library-search')), '');
    await tester.pump();

    await choose(tester, 'filter-artist', 'filter-artist-all');
    await choose(tester, 'filter-style', 'filter-style-country');
    expect(find.text('Style: Country'), findsOneWidget);
    expect(find.text('Jolene'), findsOneWidget);
    expect(find.text('Wonderwall'), findsNothing);
    final saved = w.services.settings.read();
    expect(saved['library_filter_artist'], isNull);
    expect(saved['library_filter_style'], 'country');
    expect(saved['library_filter_category'], camp);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a remembered filter whose value is gone is cleared', (tester) async {
    final w = await openWindow(tester, settings: {'library_filter_artist': 'nobody', 'library_filter_style': 'jazz'}, before: (w) {
      addSong(w, 'Jolene', artist: 'Dolly Parton', style: 'jazz');
    });
    expect(find.text('Jolene'), findsOneWidget);
    expect(find.text('Style: Jazz'), findsOneWidget);
    final s = w.services.settings.read();
    expect(s['library_filter_artist'], isNull);
    expect(s['library_filter_style'], 'jazz');
  });

  testWidgets('Group by: one card per group, A–Z, "No …" last; several categories show in each card', (tester) async {
    late String camp, wed;
    final w = await openWindow(tester, size: const Size(1280, 1600), before: (w) {
      camp = w.library.addCategory('Campfire').id;
      wed = w.library.addCategory('Wedding', color: '#4f86e0').id;
      addSong(w, 'Zebra', artist: 'Zed', style: 'pop', categories: [camp, wed]);
      addSong(w, 'Apple', artist: 'abba', style: 'rock', categories: [wed]);
      addSong(w, 'Nobody', style: 'Bossa');
    });
    await choose(tester, 'library-group', 'group-artist');
    expect(w.services.settings.read()['library_group'], 'artist');
    final cards = find.byType(GroupCard);
    expect(cards, findsNWidgets(3));
    List<String> order() => [for (final c in tester.widgetList<GroupCard>(cards)) groupTitle(c.group)];
    expect(order(), ['abba', 'Zed', 'No artist']);

    await choose(tester, 'library-group', 'group-style');
    expect(order(), ['Bossa', 'Pop', 'Rock']);

    await choose(tester, 'library-group', 'group-category');
    expect(order(), ['Campfire', 'Wedding', 'No category']);
    // Zebra is in both category cards
    expect(find.descendant(of: find.byKey(ValueKey('group-card-category:$camp')), matching: find.text('Zebra')), findsOneWidget);
    expect(find.descendant(of: find.byKey(ValueKey('group-card-category:$wed')), matching: find.text('Zebra')), findsOneWidget);
    expect(find.descendant(of: find.byKey(ValueKey('group-count-category:$wed')), matching: find.text('2')), findsOneWidget);

    await choose(tester, 'library-group', 'group-none');
    expect(find.byType(GroupCard), findsNothing);
    expect(find.text('Zebra'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a group card collapses and stays collapsed after a restart', (tester) async {
    var w = await openWindow(tester, settings: {'library_group': 'artist'}, before: (w) {
      addSong(w, 'Wonderwall', artist: 'Oasis');
      addSong(w, 'Jolene', artist: 'Dolly Parton');
    });
    expect(find.text('Wonderwall'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('group-artist:oasis')));
    await tester.pumpAndSettle();
    expect(find.text('Wonderwall'), findsNothing);
    expect(find.text('Jolene'), findsOneWidget);
    expect(w.services.settings.read()['library_collapsed_groups'], ['artist:oasis']);

    // a new window on the same settings
    final saved = w.services.settings.read();
    w = await openWindow(tester, settings: {'library_group': saved['library_group'], 'library_collapsed_groups': saved['library_collapsed_groups']}, before: (w) {
      addSong(w, 'Wonderwall', artist: 'Oasis');
      addSong(w, 'Jolene', artist: 'Dolly Parton');
    });
    expect(find.text('Wonderwall'), findsNothing);
    expect(find.byKey(const ValueKey('group-card-artist:oasis')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('group-artist:oasis')));
    await tester.pumpAndSettle();
    expect(find.text('Wonderwall'), findsOneWidget);
    expect(w.services.settings.read()['library_collapsed_groups'], isEmpty);
  });

  testWidgets('a group of 30 songs scrolls inside its card, rows built lazily; the page does not move', (tester) async {
    await openWindow(tester, size: const Size(1280, 1400), settings: {'library_group': 'artist', 'library_sort': 'title'}, before: (w) {
      for (var i = 0; i < 30; i++) {
        addSong(w, 'Song ${i.toString().padLeft(2, '0')}', artist: 'Big Band');
      }
      addSong(w, 'Solo', artist: 'Small');
    });
    final inner = find.byKey(const ValueKey('group-scroll-artist:big band'));
    expect(inner, findsOneWidget);
    final box = tester.getSize(inner);
    expect(box.height, lessThanOrEqualTo(GroupCard.visibleRows * GroupCard.rowExtent + 1));
    expect(find.text('Song 00'), findsOneWidget);
    expect(find.text('Song 29'), findsNothing, reason: 'rows below the card’s own scroll area are not built');
    // the small group has no scroll area of its own
    expect(find.byKey(const ValueKey('group-scroll-artist:small')), findsNothing);
    expect(find.text('Solo'), findsOneWidget);

    final page = tester.state<ScrollableState>(find.descendant(of: find.byKey(const ValueKey('library-list')), matching: find.byType(Scrollable)).first);
    final pageBefore = page.position.pixels;
    await tester.drag(inner, const Offset(0, -3000));
    await tester.pumpAndSettle();
    expect(find.text('Song 29'), findsOneWidget);
    expect(find.text('Song 00'), findsNothing);
    expect(page.position.pixels, pageBefore);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a library of 1 000 songs opens fast, flat and grouped (rows are built lazily)', (tester) async {
    final total = Stopwatch()..start();
    var filling = 0;
    final w = await openWindow(tester, settings: {'library_group': 'artist'}, before: (w) {
      final fill = Stopwatch()..start();
      final lib = w.library;
      final cats = [for (var c = 0; c < 5; c++) lib.addCategory('Cat $c').id];
      for (var i = 0; i < 1000; i++) {
        final e = lib.add(title: 'Song $i', artist: 'Artist ${i % 40}', source: SongSource(kind: SourceKind.paste), style: builtInStyles[i % builtInStyles.length]);
        if (i % 3 == 0) lib.setCategories(e.id, [cats[i % 5]]);
      }
      filling = fill.elapsedMilliseconds;
    });
    final grouped = total.elapsedMilliseconds - filling;
    expect(find.byType(GroupCard), findsWidgets);
    expect(find.byType(GroupCard).evaluate().length, lessThan(10), reason: 'only the cards in view are built');
    expect(find.textContaining('Song ').evaluate().length, lessThan(60));

    final model = w.state(tester).model;
    expect(model.entries, hasLength(1000));
    final clock = Stopwatch()..start();
    model.setGroupBy(LibraryGroupBy.none);
    await tester.pump();
    final flat = clock.elapsedMilliseconds;
    expect(find.byType(GroupCard), findsNothing);
    expect(find.textContaining('Song ').evaluate().length, lessThan(40));
    // generous bounds for a slow test machine; the point is no 1 000-row build
    expect(grouped, lessThan(8000));
    expect(flat, lessThan(4000));
  });

  testWidgets('⋮ Style…: a built-in style (translated), an own style, None', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSong(w, 'Jolene', artist: 'Dolly Parton'));
    Future<void> openStyle() async {
      await tester.tap(find.byKey(ValueKey('menu-$id')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('menu-style')));
      await tester.pumpAndSettle();
    }

    await openStyle();
    await tester.tap(find.byKey(const ValueKey('style-singer_songwriter')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('style-ok')));
    await tester.pumpAndSettle();
    expect(w.library.get(id)!.style, 'singer_songwriter');
    expect(find.textContaining('Singer-songwriter'), findsOneWidget);

    await openStyle();
    await tester.enterText(find.byKey(const ValueKey('style-own')), '  Bluegrass waltz ');
    await tester.tap(find.byKey(const ValueKey('style-ok')));
    await tester.pumpAndSettle();
    expect(w.library.get(id)!.style, 'Bluegrass waltz');

    await openStyle();
    expect(tester.widget<TextField>(find.byKey(const ValueKey('style-own'))).controller!.text, 'Bluegrass waltz');
    await tester.tap(find.byKey(const ValueKey('style-none')));
    await tester.tap(find.byKey(const ValueKey('style-ok')));
    await tester.pumpAndSettle();
    expect(w.library.get(id)!.style, isNull);
  });

  testWidgets('⋮ Categories…: check list with New category… inline', (tester) async {
    late String id, camp;
    final w = await openWindow(tester, before: (w) {
      camp = w.library.addCategory('Campfire').id;
      id = addSong(w, 'Jolene');
    });
    await tester.tap(find.byKey(ValueKey('menu-$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-categories')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('category-check-$camp')));
    await tester.enterText(find.byKey(const ValueKey('category-new')), 'To learn');
    await tester.tap(find.byKey(const ValueKey('category-new-add')));
    await tester.pumpAndSettle();
    final learn = w.library.findCategory('to learn')!;
    await tester.tap(find.byKey(const ValueKey('categories-ok')));
    await tester.pumpAndSettle();
    expect(w.library.get(id)!.categories, [camp, learn.id]);
    expect(find.byKey(ValueKey('song-category-$id-$camp')), findsOneWidget);
    expect(find.byKey(ValueKey('song-category-$id-${learn.id}')), findsOneWidget);
  });

  testWidgets('Manage categories…: add, rename, colour, reorder, delete with the song count', (tester) async {
    late String camp, a, b;
    final w = await openWindow(tester, before: (w) {
      camp = w.library.addCategory('Campfire').id;
      a = addSong(w, 'A', categories: [camp]);
      b = addSong(w, 'B', categories: [camp]);
    });
    await choose(tester, 'filter-category', 'manage-categories');
    expect(find.byKey(const ValueKey('manage-categories-dialog')), findsOneWidget);
    expect(find.text('2 songs'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('manage-new')), 'Wedding');
    await tester.tap(find.byKey(const ValueKey('manage-add')));
    await tester.pumpAndSettle();
    final wed = w.library.findCategory('Wedding')!.id;
    expect([for (final c in w.library.categories()) c.name], ['Campfire', 'Wedding']);

    await tester.tap(find.byKey(ValueKey('category-up-$wed')));
    await tester.pumpAndSettle();
    expect([for (final c in w.library.categories()) c.name], ['Wedding', 'Campfire']);
    await tester.tap(find.byKey(ValueKey('category-down-$wed')));
    await tester.pumpAndSettle();
    expect([for (final c in w.library.categories()) c.name], ['Campfire', 'Wedding']);

    await tester.tap(find.byKey(ValueKey('category-color-$camp')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('color-#4fae5f')).last);
    await tester.pumpAndSettle();
    expect(w.library.findCategory(camp)!.color, '#4fae5f');

    await tester.tap(find.byKey(ValueKey('category-rename-$camp')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('text-field')), 'Bonfire');
    await tester.tap(find.byKey(const ValueKey('text-ok')));
    await tester.pumpAndSettle();
    expect(w.library.findCategory(camp)!.name, 'Bonfire');

    // delete asks, says how many songs lose it; Cancel keeps it
    await tester.tap(find.byKey(ValueKey('category-delete-$camp')));
    await tester.pumpAndSettle();
    expect(find.text('Delete the category “Bonfire”?'), findsOneWidget);
    expect(find.text('2 songs lose this category; the songs themselves stay. This cannot be undone.'), findsOneWidget);
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    expect(w.library.findCategory(camp), isNotNull);
    await tester.tap(find.byKey(ValueKey('category-delete-$camp')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('delete-category-ok')));
    await tester.pumpAndSettle();
    expect(w.library.findCategory(camp), isNull);
    expect(w.library.get(a)!.categories, isEmpty);
    expect(w.library.get(b)!.categories, isEmpty);

    await tester.tap(find.byKey(ValueKey('category-delete-$wed')));
    await tester.pumpAndSettle();
    expect(find.text('No song is in it. This cannot be undone.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('delete-category-ok')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('manage-empty')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('manage-done')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('manage-categories-dialog')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an imported file’s genre tag becomes its style', (tester) async {
    final engine = TestEngine()..genre = 'Hard Rock';
    final w = await openWindow(tester, engine: engine);
    final src = File('${w.dir.path}/Tagged.flac')..writeAsBytesSync(List.filled(32, 7));
    final done = w.state(tester).model.importFile(src.path);
    await pumpUntil(tester, find.byKey(const ValueKey('sheet-page')));
    await done;
    expect(w.library.list().single.style, 'rock');
  });

  test('an Ask AI look-up keeps the style the AI gave', () async {
    final w = testServices(ai: FakeAnswers(const ['{"key":"Am","style":"country","sections":[{"name":"Verse","bars":["Am","C","G","Am"]}]}']));
    final m = ChordsModel(w.services);
    addTearDown(m.dispose);
    await m.refreshAiHelpers();
    await m.askAiForSong('Jolene – Dolly Parton');
    final e = w.library.list().single;
    expect(e.source.kind, SourceKind.ai);
    expect(e.style, 'country');
  });

  testWidgets('drop-downs, cards and dialogs fit in German at large text without overflow', (tester) async {
    late String id;
    await openWindow(tester, size: const Size(700, 1600), settings: {'language': 'de', 'library_group': 'category'}, before: (w) {
      final c = w.library.addCategory('Ein ziemlich langer Kategoriename hier').id;
      id = addSong(w, 'Jolene', artist: 'Dolly Parton', style: 'singer_songwriter', categories: [c]);
    });
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    expect(find.text('Gruppieren nach: Kategorie'), findsOneWidget);
    expect(find.textContaining('Liedermacher'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('menu-$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('menu-style')));
    await tester.pumpAndSettle();
    expect(find.text('Stil'), findsWidgets);
    expect(tester.takeException(), isNull);
  });
}

