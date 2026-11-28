import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('YouTube URL extraction', () {
    test('extracts 11-char video ID from all valid YouTube URL forms', () {
      const id = 'dQw4w9WgXcQ';
      const urls = [
        'https://www.youtube.com/watch?v=$id',
        'https://youtube.com/watch?v=$id&t=42s',
        'https://m.youtube.com/watch?list=PL123&v=$id',
        'https://music.youtube.com/watch?v=$id',
        'https://youtu.be/$id',
        'https://youtu.be/$id?si=abcdef',
        'https://www.youtube.com/shorts/$id',
        'https://www.youtube.com/embed/$id',
        'https://www.youtube.com/live/$id',
        'www.youtube.com/watch?v=$id',
        'youtube.com/watch?v=$id',
        'youtu.be/$id',
      ];
      for (final u in urls) {
        expect(extractYouTubeVideoId(u), equals(id), reason: u);
        expect(normalizeYouTubeUrl(u), 'https://www.youtube.com/watch?v=$id');
      }
    });

    test('rejects spoofed hosts and invalid IDs', () {
      for (final bad in [
        'https://evil.com/watch?v=dQw4w9WgXcQ',
        'https://youtube.com.evil.com/watch?v=dQw4w9WgXcQ',
        'https://youtu.be/short',
        'ftp://youtube.com/watch?v=dQw4w9WgXcQ',
        'not a url',
      ]) {
        expect(extractYouTubeVideoId(bad), isNull, reason: bad);
      }
    });

    test('findYouTubeUrl extracts and normalizes URLs from share text and browser drops', () {
      const want = 'https://www.youtube.com/watch?v=dQw4w9WgXcQ';
      expect(findYouTubeUrl('http://www.youtube.com/watch?v=dQw4w9WgXcQ'), want);
      expect(findYouTubeUrl('youtube.com/watch?v=dQw4w9WgXcQ'), want);
      expect(findYouTubeUrl('https://youtu.be/dQw4w9WgXcQ?si=xyz\nLotus Feet - Jean-Luc Ponty'), want);
      expect(findYouTubeUrl('Check this out: <https://youtu.be/dQw4w9WgXcQ>'), want);
      expect(findYouTubeUrl('https://www.youtube.com/playlist?list=PL123'), isNull);
      expect(isYouTubeHostUrl('https://www.youtube.com/playlist?list=PL123'), isTrue);
      expect(isYouTubeHostUrl('https://www.youtube.com/@artist'), isTrue);
      expect(isYouTubeHostUrl('https://example.com/song'), isFalse);
    });
  });

  group('SongLibrary', () {
    late Directory tempDir;
    late SongLibrary library;
    late DateTime now;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('maprisma-chords-lib-test-');
      now = DateTime.utc(2026, 11, 27, 12, 0, 0);
      library = SongLibrary(p.join(tempDir.path, 'library'), clock: () => now);
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('writes private 0700 folders and 0600 files atomically', () {
      final song = ChordPro.parse('{title: Private Song}\n{key: G}\n[G]Hello [C]world');
      final entry = library.add(
        title: 'Private Song',
        artist: 'Tester',
        source: SongSource(kind: SourceKind.paste),
        song: song,
      );

      final dirInfo = fileIdentity(library.entryDir(entry.id));
      expect(dirInfo, isNotNull);
      expect(dirInfo!.mode & 0xfff, 0x1c0); // 0700

      final metaInfo = fileIdentity(p.join(library.entryDir(entry.id), 'entry.json'));
      expect(metaInfo, isNotNull);
      expect(metaInfo!.mode & 0xfff, 0x180); // 0600

      final choInfo = fileIdentity(p.join(library.entryDir(entry.id), 'song.cho'));
      expect(choInfo, isNotNull);
      expect(choInfo!.mode & 0xfff, 0x180); // 0600

      expect(library.readSong(entry.id), equals(song));
    });

    test('deduplicates YouTube imports by video ID regardless of URL form', () {
      final first = library.add(
        title: 'Guitar Lesson',
        source: SongSource(
          kind: SourceKind.youtube,
          url: 'https://www.youtube.com/watch?v=abc123DEF45&t=10s',
        ),
      );

      final second = library.add(
        title: 'Different Title Same Video',
        source: SongSource(
          kind: SourceKind.youtube,
          url: 'https://youtu.be/abc123DEF45?si=xyz',
        ),
      );

      expect(second.id, equals(first.id));
      expect(library.list().length, 1);
      expect(library.findByYouTubeUrl('https://www.youtube.com/shorts/abc123DEF45')?.id, first.id);
    });

    test('search, filter, sort, tags, favourite, rename, notes, and practice state', () {
      final a = library.add(
        title: 'Zebra Song',
        artist: 'Alpha',
        source: SongSource(kind: SourceKind.paste),
        tags: ['campfire', 'easy'],
      );
      now = now.add(const Duration(minutes: 5));
      final b = library.add(
        title: 'Apple Tune',
        artist: 'Beta',
        source: SongSource(kind: SourceKind.ai),
        tags: ['fingerstyle'],
        favourite: true,
        notes: 'Use capo 2 for singing',
      );
      now = now.add(const Duration(minutes: 5));
      library.markPlayed(a.id);

      expect(library.list(sort: LibrarySort.addedDesc).map((e) => e.id), [b.id, a.id]);
      expect(library.list(sort: LibrarySort.addedAsc).map((e) => e.id), [a.id, b.id]);
      expect(library.list(sort: LibrarySort.titleAsc).map((e) => e.id), [b.id, a.id]);
      expect(library.list(sort: LibrarySort.titleDesc).map((e) => e.id), [a.id, b.id]);
      expect(library.list(sort: LibrarySort.lastPlayedDesc).map((e) => e.id), [a.id, b.id]);

      expect(library.list(favouriteOnly: true).map((e) => e.id), [b.id]);
      expect(library.list(tag: 'CAMPFIRE').map((e) => e.id), [a.id]);
      expect(library.list(source: SourceKind.ai).map((e) => e.id), [b.id]);
      expect(library.list(search: 'capo 2').map((e) => e.id), [b.id]);

      final renamed = library.rename(a.id, title: 'Acoustic Zebra', artist: 'Alpha Band');
      expect(renamed.title, 'Acoustic Zebra');
      expect(renamed.artist, 'Alpha Band');

      final tagged = library.addTag(a.id, 'rock');
      expect(tagged.tags, ['campfire', 'easy', 'rock']);
      expect(library.removeTag(a.id, 'EASY').tags, ['campfire', 'rock']);

      expect(library.toggleFavourite(a.id).favourite, isTrue);
      expect(library.setNotes(a.id, 'Practice Em->C').notes, 'Practice Em->C');

      const practice = PracticeState(speed: 0.75, loopStart: 10.0, loopEnd: 25.0, progress: 0.4);
      library.writePractice(a.id, practice);
      expect(library.readPractice(a.id), equals(practice));
    });

    test('soft delete to trash + undoDelete + emptyTrash', () {
      final entry = library.add(
        title: 'Trash Test',
        source: SongSource(kind: SourceKind.paste),
        song: ChordPro.parse('[G]Keep me'),
      );

      library.delete(entry.id);
      expect(library.get(entry.id), isNull);
      expect(library.list(), isEmpty);
      expect(library.listTrash().map((e) => e.id), [entry.id]);

      final restored = library.undoDelete(entry.id);
      expect(restored.id, entry.id);
      expect(library.readSong(entry.id)?.allChords.single, Chord.parse('G'));
      expect(library.listTrash(), isEmpty);

      library.delete(entry.id);
      library.emptyTrash();
      expect(library.listTrash(), isEmpty);
    });

    test('keepAudio, removeAudio keep sheet, size accounting, and export rules', () {
      final fakeAudio = File(p.join(tempDir.path, 'sample.mp3'))
        ..writeAsBytesSync(List<int>.filled(4096, 42));

      final localEntry = library.add(
        title: 'Local Track',
        source: SongSource(kind: SourceKind.file, originalPath: fakeAudio.path),
        song: ChordPro.parse('{title: Local Track}\n[G]La la [D]la'),
        audioSourcePath: fakeAudio.path,
        keepAudio: true,
      );

      expect(localEntry.hasAudio, isTrue);
      expect(library.audioFilePath(localEntry.id), isNotNull);
      final sizeWithAudio = library.entrySizeBytes(localEntry.id);
      expect(sizeWithAudio, greaterThan(4096));

      // Export local entry with audio -> exports both .cho and .mp3
      final exportLocalDir = p.join(tempDir.path, 'export_local');
      final exportedLocal = library.exportEntry(localEntry.id, exportLocalDir, includeAudio: true);
      expect(exportedLocal.chordProPath, isNotNull);
      expect(File(exportedLocal.chordProPath!).existsSync(), isTrue);
      expect(exportedLocal.audioPath, isNotNull);
      expect(File(exportedLocal.audioPath!).existsSync(), isTrue);

      // Remove audio, keep sheet
      final stripped = library.removeAudio(localEntry.id);
      expect(stripped.hasAudio, isFalse);
      expect(library.audioFilePath(localEntry.id), isNull);
      expect(library.readSong(localEntry.id)?.title, 'Local Track');
      expect(library.entrySizeBytes(localEntry.id), lessThan(sizeWithAudio));

      // YouTube entry never exports audio even if includeAudio: true
      final ytEntry = library.add(
        title: 'YT Track',
        source: SongSource(kind: SourceKind.youtube, url: 'https://youtu.be/1234567890a'),
        song: ChordPro.parse('[Am]Song'),
        audioSourcePath: fakeAudio.path,
        keepAudio: true,
      );
      final exportYtDir = p.join(tempDir.path, 'export_yt');
      final exportedYt = library.exportEntry(ytEntry.id, exportYtDir, includeAudio: true);
      expect(exportedYt.chordProPath, isNotNull);
      expect(exportedYt.audioPath, isNull);
    });

    test('reanalyse updates analysis.json and generates chord sheet via FakeEngine', () async {
      final fakeAudio = File(p.join(tempDir.path, 'riff.wav'))
        ..writeAsBytesSync(List<int>.filled(512, 7));

      final entry = library.add(
        title: 'Riff',
        source: SongSource(kind: SourceKind.file, originalPath: fakeAudio.path),
        audioSourcePath: fakeAudio.path,
      );

      final fake = FakeEngine(
        loadResult: EngineLoadResult(
          title: 'Riff',
          duration: 12.0,
          sampleRate: 22050,
          audioPath: library.audioFilePath(entry.id)!,
        ),
        analysisResult: AnalysisResult(
          key: DetectedKey(key: MusicalKey.parse('G'), confidence: 0.94),
          tempoBpm: 120.0,
          beats: const [0.0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5],
          downbeats: const [0.0, 2.0],
          chords: [
            TimedChord(start: 0.0, end: 2.0, label: 'G', confidence: 0.96),
            TimedChord(start: 2.0, end: 4.0, label: 'Em', confidence: 0.91),
          ],
        ),
      );

      final updated = await library.reanalyse(entry.id, fake);
      expect(updated.key, MusicalKey.parse('G'));
      expect(updated.durationSeconds, 12.0);
      expect(library.readAnalysis(entry.id)?.tempoBpm, 120.0);
      expect(library.readSong(entry.id)?.allChords.map((c) => c.toString()), ['G', 'Em']);
    });

    test('rejects path-traversal entry IDs', () {
      expect(() => library.entryDir('../escape'), throwsA(isA<LibraryError>()));
      expect(library.get('../escape'), isNull);
    });

    test('skips corrupt entry.json with wrong field types and returns null for invalid analysis ranges', () {
      final good = library.add(
        title: 'Good Song',
        source: SongSource(kind: SourceKind.paste),
      );
      final badDir = Directory(p.join(library.rootDir, 'bad-capo'))..createSync(recursive: true);
      File(p.join(badDir.path, 'entry.json')).writeAsStringSync(
        '{"id":"bad-capo","title":"Bad","source":{"kind":"paste"},"added_at":"2026-11-27T12:00:00Z","capo":"2"}',
      );

      final listed = library.list();
      expect(listed.map((e) => e.id), [good.id]);
      expect(library.get('bad-capo'), isNull);

      File(p.join(library.entryDir(good.id), 'analysis.json')).writeAsStringSync(
        '{"tempo_bpm":120,"beats":[],"downbeats":[],"chords":[{"start":4.0,"end":1.0,"label":"G"}]}',
      );
      expect(library.readAnalysis(good.id), isNull);
    });

    test('refuses add with existing id, preserves duplicate trash copies, repairs folder id mismatch, and prevents YouTube duplicate on undo', () {
      // 13a: add(id: existing) refuses without overwriting existing song.cho.
      library.add(
        id: 'fixed-id',
        title: 'Original',
        source: SongSource(kind: SourceKind.paste),
        song: ChordPro.parse('[G]Original chords'),
      );
      expect(
        () => library.add(
          id: 'fixed-id',
          title: 'Overwrite',
          source: SongSource(kind: SourceKind.paste),
        ),
        throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'already_exists')),
      );
      expect(library.get('fixed-id')!.title, 'Original');
      expect(library.readSong('fixed-id')!.allChords.single, Chord.parse('G'));

      // 13b: repeated delete of same id preserves both copies in trash.
      library.delete('fixed-id');
      library.add(
        id: 'fixed-id',
        title: 'Second Version',
        source: SongSource(kind: SourceKind.paste),
      );
      library.delete('fixed-id');
      final trashed = library.listTrash();
      expect(trashed.length, 2);
      expect(trashed.map((e) => e.title).toSet(), {'Original', 'Second Version'});

      // 13c: copied folder uses folder name as canonical id (no duplicate ids).
      final srcEntry = library.add(
        id: 'orig-folder',
        title: 'Copied Song',
        source: SongSource(kind: SourceKind.paste),
        song: ChordPro.parse('[C]Hello'),
      );
      final copyDir = Directory(p.join(library.rootDir, 'copied-folder'))..createSync();
      for (final f in Directory(library.entryDir(srcEntry.id)).listSync()) {
        if (f is File) {
          f.copySync(p.join(copyDir.path, p.basename(f.path)));
        }
      }
      final all = library.list();
      expect(all.map((e) => e.id).toSet(), {'orig-folder', 'copied-folder'});
      expect(library.totalSizeBytes(), greaterThan(library.entrySizeBytes('orig-folder')));

      // 13d: YouTube delete -> re-add -> undoDelete refuses duplicate active video.
      final yt1 = library.add(
        title: 'YT 1',
        source: SongSource(kind: SourceKind.youtube, url: 'www.youtube.com/watch?v=dupVid12345'),
      );
      library.delete(yt1.id);
      final yt2 = library.add(
        title: 'YT 2',
        source: SongSource(kind: SourceKind.youtube, url: 'youtu.be/dupVid12345'),
      );
      expect(yt2.id, isNot(equals(yt1.id)));
      expect(
        () => library.undoDelete(yt1.id),
        throwsA(isA<LibraryError>().having((e) => e.code, 'code', 'duplicate_youtube')),
      );
    });

    test('exportEntry preserves Unicode filenames and disambiguates clashes with -2, -3', () {
      final exportDir = p.join(tempDir.path, 'unicode_export');
      final e1 = library.add(
        title: 'Für Elise',
        source: SongSource(kind: SourceKind.paste),
        song: ChordPro.parse('[Am]First'),
      );
      final e2 = library.add(
        title: 'Für Elise',
        source: SongSource(kind: SourceKind.paste),
        song: ChordPro.parse('[Em]Second'),
      );
      final e3 = library.add(
        title: 'Für Elise',
        source: SongSource(kind: SourceKind.paste),
        song: ChordPro.parse('[Dm]Third'),
      );
      final jp = library.add(
        title: 'さくら',
        source: SongSource(kind: SourceKind.paste),
        song: ChordPro.parse('[C]Sakura'),
      );

      final r1 = library.exportEntry(e1.id, exportDir);
      final r2 = library.exportEntry(e2.id, exportDir);
      final r3 = library.exportEntry(e3.id, exportDir);
      final rJp = library.exportEntry(jp.id, exportDir);

      expect(p.basename(r1.chordProPath!), 'Für_Elise.cho');
      expect(p.basename(r2.chordProPath!), 'Für_Elise-2.cho');
      expect(p.basename(r3.chordProPath!), 'Für_Elise-3.cho');
      expect(p.basename(rJp.chordProPath!), 'さくら.cho');
      expect(ChordPro.parse(File(r1.chordProPath!).readAsStringSync()).allChords.single, Chord.parse('Am'));
      expect(ChordPro.parse(File(r2.chordProPath!).readAsStringSync()).allChords.single, Chord.parse('Em'));
      expect(ChordPro.parse(File(r3.chordProPath!).readAsStringSync()).allChords.single, Chord.parse('Dm'));
    });

    test('reanalyse matches audio path inside a symlinked library directory', () async {
      final realParent = Directory(p.join(tempDir.path, 'real_parent'))..createSync();
      final linkParent = p.join(tempDir.path, 'symlink_parent');
      Link(linkParent).createSync(realParent.path);
      final symLib = SongLibrary(p.join(linkParent, 'library'), clock: () => now);

      final sourceAudio = File(p.join(tempDir.path, 'sym.wav'))
        ..writeAsBytesSync(List<int>.filled(256, 3));
      // Add without keeping audio yet so entry.audioFile is null until reanalyse detects it.
      final entry = symLib.add(
        title: 'Symlink Track',
        source: SongSource(kind: SourceKind.file, originalPath: sourceAudio.path),
        keepAudio: false,
      );
      expect(entry.hasAudio, isFalse);

      // Simulate the engine writing audio.m4a into the real resolved entry directory.
      final realEntryDir = Directory(symLib.entryDir(entry.id)).resolveSymbolicLinksSync();
      final realAudioPath = p.join(realEntryDir, 'audio.m4a');
      File(realAudioPath).writeAsBytesSync(List<int>.filled(256, 9));
      // Confirm symlinked entryDir differs lexically from resolved real path.
      expect(p.isWithin(symLib.entryDir(entry.id), realAudioPath), isFalse);

      final fake = FakeEngine(
        loadResult: EngineLoadResult(
          title: 'Symlink Track',
          duration: 10.0,
          sampleRate: 22050,
          audioPath: realAudioPath,
        ),
        analysisResult: AnalysisResult(
          key: DetectedKey(key: MusicalKey.parse('C'), confidence: 0.9),
          tempoBpm: 100.0,
          chords: [TimedChord(start: 0.0, end: 2.0, label: 'C')],
        ),
      );

      final updated = await symLib.reanalyse(entry.id, fake);
      expect(updated.audioFile, 'audio.m4a');
      expect(updated.hasAudio, isTrue);
    });

    test('writeSong syncs sounding key and capo without clearing existing sounding key', () {
      final entry = library.add(
        title: 'Sounding Key Test',
        source: SongSource(kind: SourceKind.paste),
        key: MusicalKey.parse('Bb'),
        song: ChordPro.parse('{key: Bb}\n[Bb]One [Eb]two [F]three [Gm]four'),
      );
      final simplified = Simplifier.simplify(library.readSong(entry.id)!);
      expect(simplified.song.key, MusicalKey.parse('Bb'));
      expect(simplified.song.capo, 3);
      expect(simplified.song.playedKey, MusicalKey.parse('G'));

      library.writeSong(entry.id, simplified.song);
      final refreshed = library.get(entry.id)!;
      expect(refreshed.key, MusicalKey.parse('Bb'));
      expect(refreshed.capo, 3);
      expect(refreshed.playedKey, MusicalKey.parse('G'));

      // Writing a song with key == null preserves existing sounding key in entry.json.
      library.writeSong(entry.id, simplified.song.copyWith(clearKey: true));
      expect(library.get(entry.id)!.key, MusicalKey.parse('Bb'));
    });
  });
}
