/// `maprisma-chords-core`: pure-Dart CLI, JSON on stdout.
///
/// ```text
///   parse [<file>] [--text <sheet>] [--format auto|chordpro|chords-over-lyrics]
///   simplify [<file>] [--text <sheet>] [--reduce] [--max-capo N] [--keep-key on|off]
///   shape <chord> [--open on|off]
///   library list [--search Q] [--sort added|added_asc|title|title_desc|last_played]
///                [--tag T] [--source youtube|file|paste|ai] [--favourite]
///                [--artist A] [--style S] [--category <id|name>]
///                [--group artist|style|category]
///   library show <id>
///   library add --title T [--artist A] [--source paste|file|youtube|ai] [--url U]
///               [--file F] [--text <sheet>] [--audio <path>] [--no-keep-audio]
///               [--tag T]... [--favourite] [--notes N]
///   library rename <id> [--title T] [--artist A]
///   library tag <id> [--add T] [--remove T] [--set T1,T2]
///   library favourite <id> [on|off]
///   library style <id> <style|none>
///   library categories <id> <category id|name>... (none clears)
///   library category list
///   library category add <name> [--color #rrggbb]
///   library category rename <id|name> <new name>
///   library category color <id|name> <#rrggbb|none>
///   library category delete <id|name>
///   library delete <id>
///   library undo <id>
///   library trash
///   library remove-audio <id>
///   library size [<id>]
/// ```
/// (`songs` is accepted as an alias for `library`.)
///
/// Success: `{"ok": true, ...}`, exit 0.
/// Failure: `{"ok": false, "error": code, "message": ...}`, exit 1 (2 for usage errors).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:maprisma_core_kit/files.dart' show readRegularBytes, readRegularNoFollow;

import 'formats.dart';
import 'library.dart';
import 'paths.dart';
import 'shapes.dart';
import 'simplifier.dart';
import 'song.dart';
import 'theory.dart';

final class UsageError implements Exception {
  UsageError(this.message);
  final String message;
}

const _booleanFlags = {
  'help',
  'reduce',
  'favourite',
  'no-keep-audio',
};

/// Simple flag parser (`--name value`, `--name=value`, boolean flags).
final class CliArgs {
  CliArgs(List<String> argv) {
    for (var i = 0; i < argv.length; i++) {
      final a = argv[i];
      if (a.startsWith('--') && a.length > 2) {
        final eq = a.indexOf('=');
        String key;
        String value;
        if (eq > 0) {
          key = a.substring(2, eq);
          value = a.substring(eq + 1);
        } else {
          key = a.substring(2);
          if (!_booleanFlags.contains(key) &&
              i + 1 < argv.length &&
              !argv[i + 1].startsWith('--')) {
            value = argv[++i];
          } else {
            value = 'on';
          }
        }
        (flags[key] ??= []).add(value);
      } else {
        words.add(a);
      }
    }
  }

  final words = <String>[];
  final flags = <String, List<String>>{};

  String? one(String key) => flags[key]?.last;
  List<String> all(String key) => flags[key] ?? const [];
  bool has(String key) => flags.containsKey(key);
}

bool _parseOnOff(String value, String name) => switch (value.toLowerCase()) {
  'on' || 'true' || 'yes' || '1' => true,
  'off' || 'false' || 'no' || '0' => false,
  _ => throw UsageError('$name must be on or off'),
};

int _parseInt(String? value, String name) {
  final n = int.tryParse(value ?? '');
  if (n == null) throw UsageError('$name must be an integer');
  return n;
}

/// Executes one CLI command and writes a JSON response to [out] (defaults to `stdout`).
Future<int> runCli(
  List<String> argv, {
  ChordsPaths? paths,
  StringSink? out,
  String? stdinText,
  Stream<List<int>>? stdinBytes,
  DateTime Function()? clock,
  Map<String, String>? environment,
}) async {
  final sink = out ?? stdout;
  void write(Map<String, Object?> json) =>
      sink.writeln(const JsonEncoder.withIndent('  ').convert(json));

  final args = CliArgs(argv);
  if (args.words.isEmpty || args.has('help')) {
    write({
      'ok': true,
      'usage': 'parse|simplify|shape|library (alias: songs)',
    });
    return args.words.isEmpty && !args.has('help') ? 2 : 0;
  }

  final where = paths ?? ChordsPaths.fromEnvironment(environment);

  try {
    final result = await _dispatch(args, where, stdinText: stdinText, stdinBytes: stdinBytes, clock: clock);
    write({'ok': true, ...result});
    return 0;
  } on UsageError catch (e) {
    write({'ok': false, 'error': 'usage', 'message': e.message});
    return 2;
  } on LibraryError catch (e) {
    write({'ok': false, 'error': e.code, 'message': e.message});
    return 1;
  } on FormatException catch (e) {
    write({'ok': false, 'error': 'invalid', 'message': e.message});
    return 1;
  } on RangeError catch (e) {
    write({'ok': false, 'error': 'invalid', 'message': '$e'});
    return 1;
  } on ArgumentError catch (e) {
    write({'ok': false, 'error': 'invalid', 'message': '${e.message}'});
    return 1;
  } on FileSystemException catch (e) {
    write({'ok': false, 'error': 'io', 'message': '${e.message}: ${e.path ?? ''}'});
    return 1;
  }
}

const _maxSheetBytes = 4 * 1024 * 1024;

/// stdin as bytes, at most [_maxSheetBytes] (like a sheet file), malformed UTF-8 replaced.
Future<String> _readStdin(Stream<List<int>> input) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in input) {
    if (bytes.length + chunk.length > _maxSheetBytes) {
      throw UsageError('The sheet on stdin is too long');
    }
    bytes.add(chunk);
  }
  return utf8.decode(bytes.takeBytes(), allowMalformed: true);
}

Future<String> _readSheetInput(
  CliArgs args,
  int fileWordIndex, {
  String? stdinText,
  Stream<List<int>>? stdinBytes,
}) async {
  if (args.has('text')) return args.one('text')!;
  if (args.words.length > fileWordIndex) {
    final filePath = args.words[fileWordIndex];
    final bytes = readRegularBytes(filePath, maxBytes: _maxSheetBytes, follow: true);
    if (bytes == null) {
      throw FileSystemException('Could not read file', filePath);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }
  if (stdinText != null) return stdinText;
  final raw = await _readStdin(stdinBytes ?? stdin);
  if (raw.isEmpty) {
    throw UsageError('Provide a file path, --text <sheet>, or pipe input on stdin');
  }
  return raw;
}

Song _parseInputText(String text, String? formatFlag) {
  final fmt = switch (formatFlag?.toLowerCase() ?? 'auto') {
    'auto' => detectFormat(text),
    'chordpro' => SheetFormat.chordPro,
    'chords-over-lyrics' || 'chordsoverlyrics' || 'text' => SheetFormat.chordsOverLyrics,
    _ => throw UsageError('--format must be auto, chordpro, or chords-over-lyrics'),
  };
  return switch (fmt) {
    SheetFormat.chordPro => ChordPro.parse(text),
    SheetFormat.chordsOverLyrics || SheetFormat.plainText => ChordsOverLyrics.parse(text),
  };
}

Future<Map<String, Object?>> _dispatch(
  CliArgs args,
  ChordsPaths paths, {
  String? stdinText,
  Stream<List<int>>? stdinBytes,
  DateTime Function()? clock,
}) async {
  final cmd = args.words.first;
  switch (cmd) {
    case 'parse':
      final text = await _readSheetInput(args, 1, stdinText: stdinText, stdinBytes: stdinBytes);
      final detected = detectFormat(text);
      final song = _parseInputText(text, args.one('format'));
      return {
        'format': detected.name,
        'song': song.toJson(),
        'chordpro': ChordPro.write(song),
      };

    case 'simplify':
      final text = await _readSheetInput(args, 1, stdinText: stdinText, stdinBytes: stdinBytes);
      final song = _parseInputText(text, args.one('format'));
      final maxCapo = args.has('max-capo') ? _parseInt(args.one('max-capo'), '--max-capo') : 7;
      final reduce = args.has('reduce') && _parseOnOff(args.one('reduce')!, '--reduce');
      final keepKey = args.has('keep-key') ? _parseOnOff(args.one('keep-key')!, '--keep-key') : true;
      final result = Simplifier.simplify(
        song,
        maxCapo: maxCapo,
        reduce: reduce,
        keepSoundingKey: keepKey,
      );
      return {
        ...result.toJson(),
        'chordpro': ChordPro.write(result.song),
      };

    case 'shape':
      if (args.words.length < 2) {
        throw UsageError('shape <chord> [--open on|off]');
      }
      final chord = Chord.parse(args.words[1]);
      final preferOpen = args.has('open') ? _parseOnOff(args.one('open')!, '--open') : true;
      final shape = GuitarShapes.shapeFor(chord, preferOpen: preferOpen);
      return {
        'chord': chord.toString(),
        'pitch_classes': chord.pitchClasses.toList()..sort(),
        'shape': shape?.toJson(),
      };

    case 'library' || 'songs':
      final libDir = args.one('library-dir') ?? paths.libraryDir;
      final library = SongLibrary(libDir, clock: clock);
      return _libraryCommand(args, library, paths);

    default:
      throw UsageError('Unknown command "$cmd" (expected parse|simplify|shape|library)');
  }
}

/// Settings › Maximum import length (1…120 minutes, else the default 30): caps the audio copy of
/// `library add --audio` like the window's import.
int _maxImportMinutes(ChordsPaths paths) {
  try {
    final data = jsonDecode(readRegularNoFollow(paths.settingsFile, maxBytes: 256 * 1024));
    final v = data is Map ? data['max_import_minutes'] : null;
    return v is int && v >= 1 && v <= 120 ? v : 30;
  } on FormatException {
    return 30;
  }
}

Map<String, Object?> _libraryCommand(CliArgs args, SongLibrary library, ChordsPaths paths) {
  final sub = args.words.length > 1 ? args.words[1] : 'list';
  String requireId([int index = 2]) {
    if (args.words.length <= index) throw UsageError('missing entry id');
    return args.words[index];
  }

  switch (sub) {
    case 'list':
      final sort = switch (args.one('sort')?.toLowerCase() ?? 'added') {
        'added' || 'added_desc' => LibrarySort.addedDesc,
        'added_asc' => LibrarySort.addedAsc,
        'title' || 'title_asc' => LibrarySort.titleAsc,
        'title_desc' => LibrarySort.titleDesc,
        'last_played' || 'last-played' => LibrarySort.lastPlayedDesc,
        final other => throw UsageError('Unknown --sort "$other"'),
      };
      final source = args.has('source') ? SourceKind.parse(args.one('source')!) : null;
      final favOnly = args.has('favourite')
          ? _parseOnOff(args.one('favourite')!, '--favourite')
          : null;
      String? category;
      if (args.has('category')) {
        final raw = args.one('category')!;
        category = (library.findCategory(raw) ?? (throw LibraryError('category_not_found', 'No such category: $raw'))).id;
      }
      final entries = library.list(
        search: args.one('search'),
        sort: sort,
        tag: args.one('tag'),
        source: source,
        favouriteOnly: favOnly,
        artist: args.one('artist'),
        style: args.one('style'),
        category: category,
      );
      final group = args.one('group');
      if (group == null) {
        return {
          'entries': [for (final e in entries) e.toJson()],
        };
      }
      final by = LibraryGroupBy.parse(group.toLowerCase());
      if (by == LibraryGroupBy.none) throw UsageError('--group must be artist, style or category');
      return {
        'entries': [for (final e in entries) e.toJson()],
        'group': by.name,
        'groups': [
          for (final g in groupEntries(entries, by, categories: library.categories())) g.toJson(),
        ],
      };

    case 'show':
      final id = requireId();
      final entry = library.get(id);
      if (entry == null) throw LibraryError('not_found', 'Library entry not found: $id');
      final song = library.readSong(id);
      final analysis = library.readAnalysis(id);
      final practice = library.readPractice(id);
      return {
        'entry': entry.toJson(),
        if (song != null) 'song': song.toJson(),
        if (analysis != null) 'analysis': analysis.toJson(),
        'practice': practice.toJson(),
        'size_bytes': library.entrySizeBytes(id),
      };

    case 'add':
      final title = args.one('title') ?? '';
      if (title.trim().isEmpty) throw UsageError('library add requires --title <title>');
      final kind = SourceKind.parse(args.one('source') ?? 'paste');
      final url = args.one('url');
      final file = args.one('file');
      final source = SongSource(kind: kind, url: url, originalPath: file);
      Song? song;
      if (args.has('text')) {
        song = parseSheet(args.one('text')!);
      } else if (file != null &&
          !supportedAudioExtensions.contains(
            file.contains('.') ? file.substring(file.lastIndexOf('.')).toLowerCase() : '',
          )) {
        final bytes = readRegularBytes(file, maxBytes: 4 * 1024 * 1024, follow: true);
        if (bytes == null) throw FileSystemException('Could not read file', file);
        song = parseSheet(utf8.decode(bytes, allowMalformed: true));
      }
      final tags = [
        for (final raw in args.all('tag')) ...raw.split(','),
      ];
      final entry = library.add(
        title: title,
        artist: args.one('artist') ?? '',
        source: source,
        tags: tags,
        favourite: args.has('favourite') && _parseOnOff(args.one('favourite')!, '--favourite'),
        notes: args.one('notes') ?? '',
        song: song,
        audioSourcePath: args.one('audio'),
        keepAudio: !args.has('no-keep-audio'),
        maxImportMinutes: args.one('audio') == null ? null : _maxImportMinutes(paths),
      );
      return {'entry': entry.toJson()};

    case 'rename':
      final id = requireId();
      if (!args.has('title') && !args.has('artist')) {
        throw UsageError('library rename <id> requires --title and/or --artist');
      }
      final updated = library.rename(
        id,
        title: args.one('title'),
        artist: args.one('artist'),
      );
      return {'entry': updated.toJson()};

    case 'tag':
      final id = requireId();
      LibraryEntry updated;
      if (args.has('set')) {
        updated = library.setTags(
          id,
          [for (final raw in args.all('set')) ...raw.split(',')],
        );
      } else if (args.has('add')) {
        updated = library.addTag(id, args.one('add')!);
      } else if (args.has('remove')) {
        updated = library.removeTag(id, args.one('remove')!);
      } else {
        throw UsageError('library tag <id> requires --add, --remove, or --set');
      }
      return {'entry': updated.toJson()};

    case 'favourite':
      final id = requireId();
      final updated = args.words.length > 3
          ? library.setFavourite(id, _parseOnOff(args.words[3], 'favourite'))
          : library.toggleFavourite(id);
      return {'entry': updated.toJson()};

    case 'style':
      final id = requireId();
      if (args.words.length < 4) throw UsageError('library style <id> <style|none>');
      final raw = args.words.sublist(3).join(' ');
      final updated = library.setStyle(id, raw.trim().toLowerCase() == 'none' ? null : raw);
      return {'entry': updated.toJson()};

    case 'categories':
      final id = requireId();
      if (args.words.length < 4) throw UsageError('library categories <id> <category id|name>... (none clears)');
      final names = args.words.sublist(3);
      final clear = names.length == 1 && names.first.trim().toLowerCase() == 'none';
      // names are resolved under the lock that writes the song (a rename meanwhile can't mix in)
      final updated = library.setCategories(id, clear ? const <String>[] : names, byName: true);
      return {'entry': updated.toJson()};

    case 'category':
      return _categoryCommand(args, library);

    case 'delete':
      final id = requireId();
      library.delete(id);
      return {'deleted': id};

    case 'undo':
      final id = requireId();
      final restored = library.undoDelete(id);
      return {'entry': restored.toJson()};

    case 'trash':
      return {
        'trash': [for (final e in library.listTrash()) e.toJson()],
      };

    case 'remove-audio':
      final id = requireId();
      final updated = library.removeAudio(id);
      return {'entry': updated.toJson()};

    case 'size':
      if (args.words.length > 2) {
        final id = args.words[2];
        return {'id': id, 'size_bytes': library.entrySizeBytes(id)};
      }
      return {'total_size_bytes': library.totalSizeBytes()};

    default:
      throw UsageError('Unknown library subcommand "$sub"');
  }
}

Map<String, Object?> _categoryCommand(CliArgs args, SongLibrary library) {
  final sub = args.words.length > 2 ? args.words[2] : 'list';
  String word(int index, String usage) {
    if (args.words.length <= index) throw UsageError(usage);
    return args.words[index];
  }

  Map<String, Object?> listing() {
    final read = library.readCategories();
    // one pass over the library counts every category
    final counts = read.categories.isEmpty ? const <String, int>{} : library.categorySongCounts();
    return {
      'categories': [
        for (final c in read.categories) {...c.toJson(), 'songs': counts[c.id] ?? 0},
      ],
      if (!read.ok) 'broken': true,
    };
  }

  switch (sub) {
    case 'list':
      return listing();
    case 'add':
      final name = args.words.length > 3 ? args.words.sublist(3).join(' ') : '';
      if (name.trim().isEmpty) throw UsageError('library category add <name> [--color #rrggbb]');
      final color = args.one('color');
      final c = library.addCategory(name, color: color == null || color.toLowerCase() == 'none' ? null : color);
      return {'category': c.toJson()};
    case 'rename':
      const usage = 'library category rename <id|name> <new name>';
      final which = word(3, usage);
      final name = args.words.length > 4 ? args.words.sublist(4).join(' ') : '';
      if (name.trim().isEmpty) throw UsageError(usage);
      return {'category': library.renameCategory(which, name).toJson()};
    case 'color' || 'colour':
      const usage = 'library category color <id|name> <#rrggbb|none>';
      final which = word(3, usage);
      final color = word(4, usage);
      return {'category': library.setCategoryColor(which, color.toLowerCase() == 'none' ? null : color).toJson()};
    case 'delete':
      final which = word(3, 'library category delete <id|name>');
      // resolved under the lock that deletes it (never a category renamed meanwhile)
      final gone = library.removeCategory(which);
      return {'deleted': gone.category.id, 'songs': gone.songs};
    default:
      throw UsageError('Unknown library category subcommand "$sub" (expected list|add|rename|color|delete)');
  }
}
