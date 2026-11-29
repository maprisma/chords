// Library filter and groups (docs/library-groups.md): the shared on-disk format, validation,
// pruning, filters, grouping, genre and AI style, and the CLI commands.
import 'dart:convert';
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The exact categories.json of the spec (both apps read and write this).
const specCategoriesJson = '{"version": 1, "categories": [{"id": "c-1a2b3c4d5e6f", "name": "Campfire", "color": "#e0a030"}]}';

void main() {
  late Directory tmp;
  late SongLibrary lib;
  var tick = 0;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('mc-groups-');
    tick = 0;
    lib = SongLibrary(p.join(tmp.path, 'library'), clock: () => DateTime.utc(2026, 11, 29, 12).add(Duration(seconds: tick++)));
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  LibraryEntry song(String title, {String artist = '', String? style}) =>
      lib.add(title: title, artist: artist, source: SongSource(kind: SourceKind.paste), style: style);

  group('format', () {
    test('the spec fixture round-trips: categories.json and entry.json written by the other app', () {
      lib.lock(() {}); // makes the folder
      File(lib.categoriesFile).writeAsStringSync(specCategoriesJson);
      final dir = lib.prepareEntryDir('other-app-song');
      File(p.join(dir, 'entry.json')).writeAsStringSync(jsonEncode({
        'id': 'other-app-song',
        'title': 'Wagon Wheel',
        'artist': 'Old Crow Medicine Show',
        'source': {'kind': 'paste'},
        'added_at': '2026-11-29T10:00:00.000Z',
        'capo': 0,
        'tags': [],
        'favourite': false,
        'notes': '',
        'style': 'country',
        'categories': ['c-1a2b3c4d5e6f'],
        'some_future_key': 1,
      }));
      final cats = lib.categories();
      expect(cats, [const LibraryCategory(id: 'c-1a2b3c4d5e6f', name: 'Campfire', color: '#e0a030')]);
      final e = lib.get('other-app-song')!;
      expect(e.style, 'country');
      expect(e.categories, ['c-1a2b3c4d5e6f']);

      // written back: the same keys and values
      lib.setFavourite(e.id, true);
      final raw = jsonDecode(File(p.join(dir, 'entry.json')).readAsStringSync()) as Map;
      expect(raw['style'], 'country');
      expect(raw['categories'], ['c-1a2b3c4d5e6f']);
      lib.renameCategory('Campfire', 'Campfire');
      expect(jsonDecode(File(lib.categoriesFile).readAsStringSync()), jsonDecode(specCategoriesJson));
      expect(parseCategoriesJson(categoriesJsonText(cats)), cats);
    });

    test('written files are private (0600) and atomic; a colour of null is the accent', () {
      final c = lib.addCategory('  To learn  ');
      expect(c.name, 'To learn');
      expect(c.color, isNull);
      expect(validCategoryId(c.id), isTrue);
      expect(File(lib.categoriesFile).statSync().mode & 0x1ff, 0x180);
      final data = jsonDecode(File(lib.categoriesFile).readAsStringSync()) as Map;
      expect(data['version'], 1);
      expect((data['categories'] as List).single, {'id': c.id, 'name': 'To learn', 'color': null});
      expect(tmp.listSync(recursive: true).where((f) => f.path.endsWith('.tmp')), isEmpty);
    });

    test('no style and no categories write no keys; broken values read as none', () {
      final e = song('Plain');
      final file = File(p.join(lib.entryDir(e.id), 'entry.json'));
      final raw = jsonDecode(file.readAsStringSync()) as Map;
      expect(raw.containsKey('style'), isFalse);
      expect(raw.containsKey('categories'), isFalse);
      for (final (style, cats) in [
        (42, 'x'),
        ('', [1, 2]),
        ('x' * 41, ['C-1A2B3C4D5E6F', 'c-123']),
        ('bad\nstyle', null),
      ]) {
        file.writeAsStringSync(jsonEncode({...raw, 'style': style, 'categories': cats}));
        final back = lib.get(e.id)!;
        expect(back.style, isNull, reason: '$style');
        expect(back.categories, isEmpty, reason: '$cats');
      }
      // more than 20 ids: the first 20 (repeats once)
      final ids = [for (var i = 0; i < 25; i++) 'c-${i.toRadixString(16).padLeft(12, '0')}'];
      file.writeAsStringSync(jsonEncode({...raw, 'categories': [ids.first, ...ids]}));
      expect(lib.get(e.id)!.categories, ids.take(20).toList());
    });
  });

  group('validation', () {
    test('styles: built-in keys and English names, own text 1–40 characters', () {
      expect(normalizeStyle('Rock'), 'rock');
      expect(normalizeStyle(' singer-songwriter '), 'singer_songwriter');
      expect(normalizeStyle('Soul / R&B'), 'soul');
      expect(normalizeStyle('  Bossa  '), 'Bossa');
      expect(normalizeStyle('ä' * 40), 'ä' * 40);
      expect(normalizeStyle('ä' * 41), isNull);
      expect(normalizeStyle('   '), isNull);
      expect(normalizeStyle('tab\there'), isNull);
      expect(normalizeStyle(null), isNull);
      final e = song('S');
      expect(lib.setStyle(e.id, 'Gypsy swing').style, 'Gypsy swing');
      expect(lib.setStyle(e.id, null).style, isNull);
      expect(() => lib.setStyle(e.id, 'x' * 41), throwsA(isA<LibraryError>().having((x) => x.code, 'code', 'invalid_style')));
    });

    test('category names, uniqueness, colours and the 200 limit', () {
      final a = lib.addCategory('Campfire', color: '#E0A030');
      expect(a.color, '#e0a030');
      Matcher code(String c) => throwsA(isA<LibraryError>().having((x) => x.code, 'code', c));
      expect(() => lib.addCategory('campfire'), code('category_exists'));
      expect(() => lib.addCategory(''), code('invalid_category_name'));
      expect(() => lib.addCategory('x' * 41), code('invalid_category_name'));
      expect(() => lib.addCategory('new\nline'), code('invalid_category_name'));
      expect(() => lib.addCategory('Red', color: 'red'), code('invalid_color'));
      expect(() => lib.addCategory('Red', color: '#12345'), code('invalid_color'));
      final b = lib.addCategory('Wedding');
      expect(() => lib.renameCategory(b.id, 'CAMPFIRE'), code('category_exists'));
      expect(lib.renameCategory(a.id, 'CAMPFIRE').name, 'CAMPFIRE'); // its own name in another case
      expect(lib.setCategoryColor('wedding', '#00aa00').color, '#00aa00');
      expect(lib.setCategoryColor('wedding', null).color, isNull);
      expect(() => lib.renameCategory('nope', 'x'), code('category_not_found'));

      // 200 at most
      final many = [for (var i = 0; i < maxCategories; i++) LibraryCategory(id: 'c-${i.toRadixString(16).padLeft(12, '0')}', name: 'Cat $i')];
      File(lib.categoriesFile).writeAsStringSync(categoriesJsonText(many));
      expect(lib.categories(), hasLength(200));
      expect(() => lib.addCategory('One more'), code('too_many_categories'));
      File(lib.categoriesFile).writeAsStringSync(categoriesJsonText([...many, const LibraryCategory(id: 'c-ffffffffffff', name: 'Extra')]));
      expect(lib.categories(), hasLength(200));
    });

    test('invalid items are skipped; a broken file reads as none and is kept until a change', () {
      lib.lock(() {});
      File(lib.categoriesFile).writeAsStringSync(jsonEncode({
        'version': 1,
        'categories': [
          {'id': 'c-000000000001', 'name': 'Good', 'color': '#abcdef'},
          {'id': 'c-000000000001', 'name': 'Same id'},
          {'id': 'c-000000000002', 'name': 'good'},
          {'id': 'x-000000000003', 'name': 'Bad id'},
          {'id': 'c-000000000004', 'name': ''},
          {'id': 'c-000000000005', 'name': 'Bad colour', 'color': 'blue'},
          'not an object',
          {'id': 'c-000000000006', 'name': 'Fine'},
        ],
      }));
      expect([for (final c in lib.categories()) c.name], ['Good', 'Fine']);

      for (final broken in ['{not json', '[]', '{"version": 2, "categories": []}', '{"version": 1}', '']) {
        File(lib.categoriesFile).writeAsStringSync(broken);
        final read = lib.readCategories();
        expect(read.ok, isFalse, reason: broken);
        expect(read.categories, isEmpty);
      }
      // a song keeps its ids while the file is broken (no pruning), and the file is not rewritten
      File(lib.categoriesFile).writeAsStringSync(specCategoriesJson);
      final e = song('Kept');
      lib.setCategories(e.id, ['c-1a2b3c4d5e6f']);
      File(lib.categoriesFile).writeAsStringSync('{broken');
      lib.setFavourite(e.id, true);
      expect(lib.get(e.id)!.categories, ['c-1a2b3c4d5e6f']);
      expect(File(lib.categoriesFile).readAsStringSync(), '{broken');
      // the user's change starts a new file
      lib.addCategory('Fresh');
      expect([for (final c in lib.categories()) c.name], ['Fresh']);
    });

    test('a symlinked or oversized categories.json is not read', () {
      lib.lock(() {});
      final real = File(p.join(tmp.path, 'elsewhere.json'))..writeAsStringSync(specCategoriesJson);
      Link(lib.categoriesFile).createSync(real.path);
      expect(lib.readCategories().ok, isFalse);
      expect(lib.categories(), isEmpty);
      // a change replaces the link, never writes through it
      lib.addCategory('Mine');
      expect(FileSystemEntity.isLinkSync(lib.categoriesFile), isFalse);
      expect(real.readAsStringSync(), specCategoriesJson);

      File(lib.categoriesFile).writeAsStringSync('{"version":1,"categories":[],"pad":"${'x' * (300 * 1024)}"}');
      expect(lib.readCategories().ok, isFalse);
    });

    test('a song takes only existing categories, 20 at most', () {
      final e = song('Many');
      final ids = [for (var i = 0; i < 21; i++) lib.addCategory('C$i').id];
      expect(() => lib.setCategories(e.id, ['c-000000000000']), throwsA(isA<LibraryError>()));
      expect(() => lib.setCategories(e.id, ids), throwsA(isA<LibraryError>().having((x) => x.code, 'code', 'too_many_categories')));
      expect(lib.setCategories(e.id, [ids[1], ids[0], ids[1]]).categories, [ids[1], ids[0]]);
      expect(lib.setCategories(e.id, const []).categories, isEmpty);
    });
  });

  group('delete and pruning', () {
    test('deleting a category takes it off every song and says how many', () {
      final camp = lib.addCategory('Campfire');
      final wed = lib.addCategory('Wedding');
      final a = song('A'), b = song('B'), c = song('C');
      lib.setCategories(a.id, [camp.id, wed.id]);
      lib.setCategories(b.id, [camp.id]);
      lib.setCategories(c.id, [wed.id]);
      expect(lib.categorySongCount(camp.id), 2);
      expect(lib.deleteCategory('campfire'), 2);
      expect([for (final x in lib.categories()) x.id], [wed.id]);
      expect(lib.get(a.id)!.categories, [wed.id]);
      expect(lib.get(b.id)!.categories, isEmpty);
      expect(jsonDecode(File(p.join(lib.entryDir(b.id), 'entry.json')).readAsStringSync()).containsKey('categories'), isFalse);
      expect(lib.get(c.id)!.categories, [wed.id]);
    });

    test('unknown ids are ignored when shown and dropped on the next write', () {
      final camp = lib.addCategory('Campfire');
      final e = song('A');
      final file = File(p.join(lib.entryDir(e.id), 'entry.json'));
      final raw = jsonDecode(file.readAsStringSync()) as Map;
      file.writeAsStringSync(jsonEncode({...raw, 'categories': ['c-999999999999', camp.id]}));
      final read = lib.get(e.id)!;
      expect(read.categories, ['c-999999999999', camp.id]);
      final groups = groupEntries([read], LibraryGroupBy.category, categories: lib.categories());
      expect([for (final g in groups) g.key], [camp.id]);
      lib.markPlayed(e.id);
      expect(lib.get(e.id)!.categories, [camp.id]);
    });

    test('moving categories changes their order', () {
      final a = lib.addCategory('A'), b = lib.addCategory('B'), c = lib.addCategory('C');
      lib.moveCategory(c.id, -1);
      expect([for (final x in lib.categories()) x.name], ['A', 'C', 'B']);
      lib.moveCategory(a.id, -1); // already first
      lib.moveCategory(a.id, 5);
      expect([for (final x in lib.categories()) x.name], ['C', 'B', 'A']);
      expect(b.name, 'B');
    });
  });

  group('filters and groups', () {
    test('artist, style and category combine with search, tag, source and favourites', () {
      final camp = lib.addCategory('Campfire');
      final a = song('Wonderwall', artist: 'Oasis', style: 'rock');
      final b = song('Champagne Supernova', artist: ' oasis ', style: 'Rock');
      final c = song('Jolene', artist: 'Dolly Parton', style: 'country');
      lib.setCategories(a.id, [camp.id]);
      lib.setCategories(c.id, [camp.id]);
      lib.setFavourite(b.id, true);
      lib.setTags(a.id, ['easy']);
      Set<String> ids(List<LibraryEntry> l) => {for (final e in l) e.title};
      expect(ids(lib.list(artist: 'OASIS')), {'Wonderwall', 'Champagne Supernova'});
      expect(ids(lib.list(style: 'ROCK')), {'Wonderwall', 'Champagne Supernova'});
      expect(ids(lib.list(category: camp.id)), {'Wonderwall', 'Jolene'});
      expect(ids(lib.list(artist: 'oasis', category: camp.id)), {'Wonderwall'});
      expect(ids(lib.list(artist: 'oasis', favouriteOnly: true)), {'Champagne Supernova'});
      expect(ids(lib.list(style: 'rock', search: 'super')), {'Champagne Supernova'});
      expect(ids(lib.list(category: camp.id, tag: 'easy')), {'Wonderwall'});
      expect(ids(lib.list(category: camp.id, source: SourceKind.youtube)), isEmpty);
      expect(ids(lib.list(artist: '')), hasLength(3));
    });

    test('groups sorted A–Z, "No …" last, several categories, the current sort inside', () {
      final camp = lib.addCategory('Campfire');
      final wed = lib.addCategory('Wedding');
      final a = song('Zebra', artist: 'beatles', style: 'pop');
      song('Apple', artist: 'The Beatles');
      final c = song('Mango', artist: 'Beatles', style: 'Pop');
      final d = song('Kiwi', artist: 'ABBA', style: 'Bossa');
      lib.setCategories(a.id, [wed.id, camp.id]);
      lib.setCategories(c.id, [camp.id]);
      final all = lib.list(sort: LibrarySort.titleAsc);

      final byArtist = groupEntries(all, LibraryGroupBy.artist);
      expect([for (final g in byArtist) g.name], ['ABBA', 'Beatles', 'The Beatles']);
      expect([for (final e in byArtist[1].entries) e.title], ['Mango', 'Zebra']);

      final byStyle = groupEntries(all, LibraryGroupBy.style, sortName: (g) => g.name == 'pop' ? 'Pop' : g.name);
      expect([for (final g in byStyle) g.key], ['bossa', 'pop', '']);
      expect(byStyle.last.isNone, isTrue);
      expect([for (final e in byStyle.last.entries) e.title], ['Apple']);

      final byCat = groupEntries(all, LibraryGroupBy.category, categories: lib.categories());
      expect([for (final g in byCat) g.name], ['Campfire', 'Wedding', '']);
      expect([for (final e in byCat[0].entries) e.title], ['Mango', 'Zebra']);
      expect([for (final e in byCat[1].entries) e.title], ['Zebra']);
      expect([for (final e in byCat[2].entries) e.title], ['Apple', 'Kiwi']);
      expect(byCat[0].collapseKey, 'category:${camp.id}');
      expect(byCat[2].collapseKey, 'category:');
      expect(byArtist[1].collapseKey, 'artist:beatles');

      expect(groupEntries(all, LibraryGroupBy.none).single.entries, hasLength(4));
      expect(d.style, 'Bossa');

      final facets = libraryFacets(all, lib.categories());
      expect([for (final f in facets.artists) (f.name, f.count)], [('ABBA', 1), ('Beatles', 2), ('The Beatles', 1)]);
      expect([for (final f in facets.styles) (f.key, f.count)], [('bossa', 1), ('pop', 2)]);
      expect([for (final f in facets.categories) (f.name, f.count)], [('Campfire', 2), ('Wedding', 1)]);
    });
  });

  group('where style comes from', () {
    test('genre tags map to built-in styles, else short printable own text', () {
      expect(styleFromGenre('Rock'), 'rock');
      expect(styleFromGenre('Hard Rock'), 'rock');
      expect(styleFromGenre('R&B'), 'soul');
      expect(styleFromGenre('Soul'), 'soul');
      expect(styleFromGenre('Rhythm & Blues'), 'soul');
      expect(styleFromGenre('Hip-Hop'), 'hiphop');
      expect(styleFromGenre('Singer/Songwriter'), 'singer_songwriter');
      expect(styleFromGenre('Bossa Nova'), 'latin');
      expect(styleFromGenre('Melodic Death Metal'), 'metal');
      expect(styleFromGenre('Unknown Thing; Jazz'), 'jazz');
      expect(styleFromGenre('Polka'), 'Polka');
      expect(styleFromGenre('(255)'), isNull);
      expect(styleFromGenre('   '), isNull);
      expect(styleFromGenre(null), isNull);
      expect(styleFromGenre('x' * 60), isNull);
    });

    test('the engine reply carries an optional genre (cut to 80 characters)', () {
      const base = {'duration': 3.0, 'sample_rate': 44100, 'audio_path': '/a/audio.flac'};
      expect(EngineLoadResult.fromJson(base).genre, isNull);
      expect(EngineLoadResult.fromJson({...base, 'genre': 'Hard Rock'}).genre, 'Hard Rock');
      expect(EngineLoadResult.fromJson({...base, 'genre': 7}).genre, isNull);
      expect(EngineLoadResult.fromJson({...base, 'genre': '  '}).genre, isNull);
      expect(EngineLoadResult.fromJson({...base, 'genre': 'g' * 100}).genre, 'g' * 80);
      expect(EngineLoadResult.fromJson({...base, 'genre': 'Folk'}).toJson()['genre'], 'Folk');
    });

    test('Ask AI: the look-up asks for an optional style from the closed list', () {
      final prompt = buildSongLookupPrompt(title: 'Jolene', artist: 'Dolly Parton');
      expect(prompt, contains('"style"'));
      expect(prompt, contains(builtInStyles.join(', ')));
      const sections = '"sections":[{"name":"Verse","bars":["Am C G Am"]}]';
      expect(parseSongLookupAnswer('{"key":"Am",$sections,"style":"Country"}').style, 'country');
      expect(parseSongLookupAnswer('{"key":"Am",$sections,"style":"polka"}').style, isNull);
      expect(parseSongLookupAnswer('{"key":"Am",$sections,"style":null}').style, isNull);
      expect(parseSongLookupAnswer('{"key":"Am",$sections}').style, isNull);
      expect(parseSongLookupAnswer('{"key":"Am",$sections,"style":"folk"}').toJson()['style'], 'folk');
      expect(() => parseSongLookupAnswer('{"key":"Am",$sections,"lyrics":"no"}'), throwsFormatException);
    });
  });

  group('review round 2', () {
    tearDown(() => SongLibrary.debugOnDiskRead = null);

    test('#2 categorySongCounts counts every category in one pass over the library', () {
      final camp = lib.addCategory('Campfire'), wed = lib.addCategory('Wedding'), empty = lib.addCategory('Empty');
      final a = song('A'), b = song('B');
      song('C');
      lib.setCategories(a.id, [camp.id, wed.id]);
      lib.setCategories(b.id, [camp.id]);
      var scans = 0;
      SongLibrary.debugOnDiskRead = (path) {
        if (path == lib.rootDir) scans++;
      };
      final counts = lib.categorySongCounts();
      expect(scans, 1);
      expect(counts, {camp.id: 2, wed.id: 1});
      expect(counts[empty.id], isNull);
    });

    test('#3 setCategories(byName) and removeCategory resolve names under the lock', () {
      final camp = lib.addCategory('Campfire');
      final wed = lib.addCategory('Wedding');
      final a = song('A');
      expect(lib.setCategories(a.id, ['campfire', wed.id], byName: true).categories, [camp.id, wed.id]);
      expect(
        () => lib.setCategories(a.id, ['Nope'], byName: true),
        throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'category_not_found')),
      );
      // without byName a name is not an id
      expect(() => lib.setCategories(a.id, ['Campfire']), throwsA(isA<LibraryError>()));
      final gone = lib.removeCategory('CAMPFIRE');
      expect((gone.category.id, gone.songs), (camp.id, 1));
      expect(lib.get(a.id)!.categories, [wed.id]);
      expect(() => lib.removeCategory('Campfire'), throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'category_not_found')));
    });

    test('#3 removeCategory resolves the name as it is when it runs (a rename before it is seen)', () {
      final camp = lib.addCategory('Campfire');
      final a = song('A');
      lib.setCategories(a.id, [camp.id]);
      // what another process does between an unlocked look-up and the locked delete
      lib.renameCategory(camp.id, 'Bonfire');
      final fresh = lib.addCategory('Campfire');
      final gone = lib.removeCategory('Campfire');
      expect(gone.category.id, fresh.id);
      expect(gone.songs, 0);
      expect([for (final c in lib.categories()) c.name], ['Bonfire']);
      expect(lib.get(a.id)!.categories, [camp.id]);
    });

    test('#4 mutators return the entry as written (unknown category ids pruned)', () {
      final camp = lib.addCategory('Campfire');
      final e = song('A');
      final file = File(p.join(lib.entryDir(e.id), 'entry.json'));
      void plant() {
        final raw = jsonDecode(file.readAsStringSync()) as Map;
        file.writeAsStringSync(jsonEncode({...raw, 'categories': ['c-999999999999', camp.id]}));
      }

      for (final change in <LibraryEntry Function()>[
        () => lib.markPlayed(e.id),
        () => lib.setStyle(e.id, 'rock'),
        () => lib.setFavourite(e.id, true),
        () => lib.toggleFavourite(e.id),
        () => lib.rename(e.id, title: 'B'),
        () => lib.setNotes(e.id, 'x'),
        () => lib.setTags(e.id, ['t']),
        () => lib.addTag(e.id, 'u'),
        () => lib.removeTag(e.id, 'u'),
        () => lib.removeAudio(e.id),
      ]) {
        plant();
        final returned = change();
        expect(returned.categories, [camp.id]);
        expect(lib.get(e.id)!.categories, [camp.id]);
      }
      plant();
      lib.delete(e.id);
      expect(lib.undoDelete(e.id).categories, [camp.id]);
    });

    test('#6 deleteCategory reads categories.json once, not once per song', () {
      final camp = lib.addCategory('Campfire'), wed = lib.addCategory('Wedding');
      for (var i = 0; i < 5; i++) {
        lib.setCategories(song('S$i').id, [camp.id, wed.id]);
      }
      var reads = 0;
      SongLibrary.debugOnDiskRead = (path) {
        if (path == lib.categoriesFile) reads++;
      };
      expect(lib.deleteCategory(camp.id), 5);
      expect(reads, 1);
      expect({for (final e in lib.list()) ...e.categories}, {wed.id});
    });

    test('#1 queryEntries filters, searches and sorts entries in memory like list()', () {
      final camp = lib.addCategory('Campfire');
      final a = song('Wonderwall', artist: 'Oasis', style: 'rock');
      song('Jolene', artist: 'Dolly Parton', style: 'country');
      lib.setCategories(a.id, [camp.id]);
      lib.setFavourite(a.id, true);
      final all = lib.list();
      var reads = 0;
      SongLibrary.debugOnDiskRead = (_) => reads++;
      for (final sort in LibrarySort.values) {
        expect([for (final e in SongLibrary.queryEntries(all, sort: sort)) e.id], [for (final e in lib.list(sort: sort)) e.id]);
      }
      reads = 0;
      expect([for (final e in SongLibrary.queryEntries(all, search: 'won', category: camp.id, style: 'Rock', artist: ' oasis', favouriteOnly: true)) e.id], [a.id]);
      expect(SongLibrary.queryEntries(all, artist: 'nobody'), isEmpty);
      expect(reads, 0);
      expect(lib.totalSizeBytes(ids: [for (final e in all) e.id]), lib.totalSizeBytes());
    });

    test('#8 a repeated name does not take the id from a later valid item', () {
      final cats = parseCategoriesJson(jsonEncode({
        'version': 1,
        'categories': [
          {'id': 'c-111111111111', 'name': 'Campfire'},
          {'id': 'c-222222222222', 'name': 'campfire'},
          {'id': 'c-222222222222', 'name': 'Wedding'},
          {'id': 'c-111111111111', 'name': 'Other'},
        ],
      }));
      expect([for (final c in cats) (c.id, c.name)], [('c-111111111111', 'Campfire'), ('c-222222222222', 'Wedding')]);
    });
  });

  group('CLI', () {
    Future<(int, Map<String, dynamic>)> exec(List<String> args) async {
      final buf = StringBuffer();
      final code = await runCli(args, out: buf, paths: ChordsPaths(home: tmp.path, config: p.join(tmp.path, 'config'), data: p.join(tmp.path, 'data')));
      return (code, jsonDecode(buf.toString()) as Map<String, dynamic>);
    }

    test('category list/add/rename/color/delete, style, categories, list filters and groups', () async {
      var (code, j) = await exec(['library', 'category', 'add', 'Camp', 'fire', '--color', '#E0A030']);
      expect(code, 0, reason: '$j');
      final campId = (j['category'] as Map)['id'] as String;
      expect(j['category'], {'id': campId, 'name': 'Camp fire', 'color': '#e0a030'});
      (code, j) = await exec(['library', 'category', 'add', 'Wedding']);
      final wedId = (j['category'] as Map)['id'] as String;
      (code, j) = await exec(['library', 'category', 'add', 'wedding']);
      expect((code, j['error']), (1, 'category_exists'));

      (code, j) = await exec(['library', 'category', 'rename', 'camp fire', 'Campfire']);
      expect((j['category'] as Map)['name'], 'Campfire');
      (code, j) = await exec(['library', 'category', 'color', 'Campfire', 'none']);
      expect((j['category'] as Map)['color'], isNull);
      (code, j) = await exec(['library', 'category', 'color', 'Campfire', 'orange']);
      expect((code, j['error']), (1, 'invalid_color'));

      (code, j) = await exec(['library', 'add', '--title', 'Jolene', '--artist', 'Dolly Parton']);
      final jolene = (j['entry'] as Map)['id'] as String;
      (code, j) = await exec(['library', 'add', '--title', 'Wonderwall', '--artist', 'Oasis']);
      final wonder = (j['entry'] as Map)['id'] as String;

      (code, j) = await exec(['library', 'style', jolene, 'Country']);
      expect((j['entry'] as Map)['style'], 'country');
      (code, j) = await exec(['library', 'style', wonder, 'Brit', 'rock', 'anthems']);
      expect((j['entry'] as Map)['style'], 'Brit rock anthems');
      (code, j) = await exec(['library', 'style', wonder, 'none']);
      expect((j['entry'] as Map).containsKey('style'), isFalse);
      (code, j) = await exec(['library', 'style', wonder]);
      expect(code, 2);

      (code, j) = await exec(['library', 'categories', jolene, 'campfire', wedId]);
      expect((j['entry'] as Map)['categories'], [campId, wedId]);
      (code, j) = await exec(['library', 'categories', wonder, 'Campfire']);
      (code, j) = await exec(['library', 'categories', wonder, 'Nope']);
      expect((code, j['error']), (1, 'category_not_found'));

      (code, j) = await exec(['library', 'list', '--category', 'Campfire', '--artist', 'dolly parton']);
      expect([for (final e in j['entries'] as List) e['title']], ['Jolene']);
      (code, j) = await exec(['library', 'list', '--style', 'country']);
      expect([for (final e in j['entries'] as List) e['title']], ['Jolene']);
      (code, j) = await exec(['library', 'list', '--group', 'category']);
      expect(j['group'], 'category');
      expect([for (final g in j['groups'] as List) (g['name'], g['count'])], [('Campfire', 2), ('Wedding', 1)]);
      (code, j) = await exec(['library', 'list', '--group', 'artist', '--sort', 'title']);
      expect([for (final g in j['groups'] as List) g['name']], ['Dolly Parton', 'Oasis']);
      (code, j) = await exec(['library', 'list', '--group', 'style']);
      expect([for (final g in j['groups'] as List) g['key']], ['country', '']);
      (code, j) = await exec(['library', 'list', '--group', 'colour']);
      expect(code, 2);

      (code, j) = await exec(['library', 'category', 'list']);
      expect([for (final c in j['categories'] as List) (c['name'], c['songs'])], [('Campfire', 2), ('Wedding', 1)]);
      (code, j) = await exec(['library', 'category', 'delete', 'Campfire']);
      expect(j, {'ok': true, 'deleted': campId, 'songs': 2});
      (code, j) = await exec(['library', 'categories', jolene, 'none']);
      expect((j['entry'] as Map).containsKey('categories'), isFalse);
      (code, j) = await exec(['library', 'category', 'frobnicate']);
      expect(code, 2);
    });

    test('category list counts in one pass; delete of an unknown name fails clearly', () async {
      var (code, j) = await exec(['library', 'category', 'add', 'Campfire']);
      final campId = (j['category'] as Map)['id'] as String;
      for (final n in ['Wedding', 'Empty']) {
        await exec(['library', 'category', 'add', n]);
      }
      (code, j) = await exec(['library', 'add', '--title', 'Jolene']);
      final jolene = (j['entry'] as Map)['id'] as String;
      await exec(['library', 'categories', jolene, 'Campfire', 'wedding']);
      final root = p.join(tmp.path, 'data', 'library');
      var scans = 0;
      SongLibrary.debugOnDiskRead = (path) {
        if (path == root) scans++;
      };
      try {
        (code, j) = await exec(['library', 'category', 'list']);
      } finally {
        SongLibrary.debugOnDiskRead = null;
      }
      expect(code, 0, reason: '$j');
      expect([for (final c in j['categories'] as List) (c['name'], c['songs'])], [('Campfire', 1), ('Wedding', 1), ('Empty', 0)]);
      expect(scans, 1);
      // #3: the name → id look-up and the change read one categories.json snapshot (under the lock)
      final catsFile = p.join(root, 'categories.json');
      var catReads = 0;
      SongLibrary.debugOnDiskRead = (path) {
        if (path == catsFile) catReads++;
      };
      try {
        (code, j) = await exec(['library', 'categories', jolene, 'campfire', 'Wedding', 'empty']);
        expect(code, 0, reason: '$j');
        expect(catReads, 1);
        catReads = 0;
        (code, j) = await exec(['library', 'category', 'delete', 'Empty']);
        expect(code, 0, reason: '$j');
        expect(catReads, 1);
      } finally {
        SongLibrary.debugOnDiskRead = null;
      }
      (code, j) = await exec(['library', 'category', 'delete', 'Nope']);
      expect((code, j['error']), (1, 'category_not_found'));
      (code, j) = await exec(['library', 'category', 'delete', 'campfire']);
      expect(j, {'ok': true, 'deleted': campId, 'songs': 1});
    });
  });
}
