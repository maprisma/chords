import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('Enums & RhythmStep', () {
    test('RhythmSource and StrumStroke parse wire values safely', () {
      for (final s in RhythmSource.values) {
        expect(RhythmSource.tryParse(s.id), s);
        expect(RhythmSource.tryParse(s.id.toUpperCase()), s);
      }
      expect(RhythmSource.tryParse('unknown'), isNull);
      expect(RhythmSource.tryParse(123), isNull);

      expect(StrumStroke.rest.wire, '-');
      expect(StrumStroke.down.wire, 'D');
      expect(StrumStroke.up.wire, 'U');
      expect(StrumStroke.mute.wire, 'X');

      for (final st in StrumStroke.values) {
        expect(StrumStroke.tryParse(st.wire), st);
      }
      expect(StrumStroke.tryParse('d'), StrumStroke.down);
      expect(StrumStroke.tryParse('up'), StrumStroke.up);
      expect(StrumStroke.tryParse('x'), StrumStroke.mute);
      expect(StrumStroke.tryParse('-'), StrumStroke.rest);
      expect(StrumStroke.tryParse(''), isNull);
      expect(StrumStroke.tryParse('Z'), isNull);
    });

    test('RhythmKit parses all 10 kits and defaults safely to acoustic', () {
      expect(RhythmKit.values.length, 10);
      expect(
        RhythmKit.values.map((k) => (k.id, k.label)).toList(),
        [
          ('acoustic', 'Acoustic Kit'),
          ('cajon', 'Cajón & Shaker'),
          ('latin', 'Latin Percussion'),
          ('jazz', 'Jazz Brushes'),
          ('electronic', 'Electronic 808'),
          ('woodblock', 'Woodblock'),
          ('tabla', 'Tabla & Manjira'),
          ('djembe', 'Djembe & Shekere'),
          ('darbuka', 'Darbuka & Riq'),
          ('taiko', 'Taiko & Hyōshigi'),
        ],
      );

      for (final kit in RhythmKit.values) {
        expect(RhythmKit.tryParse(kit.id), kit);
        expect(RhythmKit.tryParse(' ${kit.id.toUpperCase()} '), kit);
        expect(RhythmKit.tryParse(kit), kit);
        expect(RhythmKit.parse(kit.id), kit);
      }
      expect(RhythmKit.tryParse('unknown'), isNull);
      expect(RhythmKit.tryParse(null), isNull);
      expect(RhythmKit.tryParse(42), isNull);
      expect(RhythmKit.parse('unknown'), RhythmKit.acoustic);
      expect(RhythmKit.parse(null), RhythmKit.acoustic);
      expect(RhythmKit.parse(42), RhythmKit.acoustic);
    });

    test('RhythmStep clamps velocities in Dart constructor and validates strictly in fromJson', () {
      final clamped = RhythmStep(
        strum: StrumStroke.down,
        kick: 1.5,
        snare: -0.4,
        hat: double.nan,
        click: 0.75,
        accent: true,
      );
      expect(clamped.kick, 1.0);
      expect(clamped.snare, 0.0);
      expect(clamped.hat, 0.0);
      expect(clamped.click, 0.75);
      expect(clamped.accent, isTrue);

      final roundTripped = RhythmStep.fromJson(clamped.toJson());
      expect(roundTripped, clamped);
      expect(roundTripped.hashCode, clamped.hashCode);

      final updated = clamped.copyWith(strum: StrumStroke.up, snare: 0.9, accent: false);
      expect(updated.strum, StrumStroke.up);
      expect(updated.snare, 0.9);
      expect(updated.accent, isFalse);

      expect(() => RhythmStep.fromJson({'strum': 'Q'}), throwsFormatException);
      expect(() => RhythmStep.fromJson({'kick': 1.2}), throwsFormatException);
      expect(() => RhythmStep.fromJson({'snare': -0.1}), throwsFormatException);
      expect(() => RhythmStep.fromJson({'hat': double.infinity}), throwsFormatException);
      expect(() => RhythmStep.fromJson({'click': 'loud'}), throwsFormatException);
      expect(() => RhythmStep.fromJson({'accent': 'yes'}), throwsFormatException);
    });
  });

  group('Built-in rhythm presets & curated packs', () {
    test('all 14 built-in presets exist and satisfy strict invariants', () {
      expect(builtInRhythmPresets.length, 14);
      final ids = builtInRhythmPresets.map((p) => p.id).toSet();
      expect(ids.length, 14);

      const expectedIds = {
        'builtin_basic_rock',
        'builtin_campfire_folk',
        'builtin_pop_ballad',
        'builtin_blues_shuffle',
        'builtin_take_five_5_4',
        'builtin_jazz_swing',
        'builtin_waltz_3_4',
        'builtin_irish_6_8',
        'builtin_reggae_skank',
        'builtin_bossa_nova',
        'builtin_funk_16th',
        'builtin_country_boom_chick',
        'builtin_balkan_7_8',
        'builtin_acoustic_arpeggio',
      };
      expect(ids, expectedIds);

      for (final preset in builtInRhythmPresets) {
        expect(preset.source, RhythmSource.builtin);
        expect(preset.isBuiltIn, isTrue);
        expect(preset.bpm, inInclusiveRange(minRhythmBpm, maxRhythmBpm));
        expect(preset.beatsPerBar, inInclusiveRange(minBeatsPerBar, maxBeatsPerBar));
        expect(preset.beatUnit, anyOf(4, 8));
        expect(preset.subdivision, inInclusiveRange(minSubdivision, maxSubdivision));
        expect(preset.swing, inInclusiveRange(minRhythmSwing, maxRhythmSwing));
        expect(preset.bars, inInclusiveRange(minRhythmBars, maxRhythmBars));
        expect(preset.steps.length, preset.beatsPerBar * preset.subdivision * preset.bars);
        expect(preset.stepsPerBar, preset.beatsPerBar * preset.subdivision);
        expect(preset.steps.any((s) => s.strum.isAudible), isTrue, reason: preset.id);
        expect(preset.steps.any((s) => s.click > 0), isTrue, reason: preset.id);
        expect(preset.toEngineStepsJson().length, preset.steps.length);

        // Lossless JSON round-trip
        final decoded = RhythmPreset.fromJson(preset.toJson());
        expect(decoded, preset, reason: 'JSON round-trip failed for ${preset.id}');
      }
    });

    test('musical signatures of key built-in presets match specification', () {
      RhythmPreset byId(String id) => builtInRhythmPresets.firstWhere((p) => p.id == id);

      final campfire = byId('builtin_campfire_folk');
      expect(campfire.timeSignatureLabel, '4/4');
      expect(campfire.bpm, 100);
      expect(campfire.strumSummary, 'D - D U - U D U');

      final takeFive = byId('builtin_take_five_5_4');
      expect(takeFive.timeSignatureLabel, '5/4');
      expect(takeFive.beatsPerBar, 5);
      expect(takeFive.beatUnit, 4);
      expect(takeFive.bpm, 170);
      expect(takeFive.swing, closeTo(0.30, 0.001));
      expect(takeFive.steps.length, 10);
      // 3+2 grouping: accents on beat 1 (step 0) and beat 4 (step 6)
      expect(takeFive.steps[0].accent, isTrue);
      expect(takeFive.steps[6].accent, isTrue);

      final waltz = byId('builtin_waltz_3_4');
      expect(waltz.timeSignatureLabel, '3/4');
      expect(waltz.beatsPerBar, 3);
      expect(waltz.bpm, 108);

      final irish = byId('builtin_irish_6_8');
      expect(irish.timeSignatureLabel, '6/8');
      expect(irish.beatsPerBar, 6);
      expect(irish.beatUnit, 8);
      expect(irish.bpm, 138);
      expect(irish.steps[0].accent, isTrue);
      expect(irish.steps[3].accent, isTrue);

      final balkan = byId('builtin_balkan_7_8');
      expect(balkan.timeSignatureLabel, '7/8');
      expect(balkan.beatsPerBar, 7);
      expect(balkan.beatUnit, 8);
      expect(balkan.bpm, 156);
      // 2+2+3 grouping: accents on steps 0, 2, 4
      expect(balkan.steps[0].accent, isTrue);
      expect(balkan.steps[2].accent, isTrue);
      expect(balkan.steps[4].accent, isTrue);

      final reggae = byId('builtin_reggae_skank');
      expect(reggae.strumSummary, '- U - U - U - U');
      // One-drop on beat 3 (step 4)
      expect(reggae.steps[0].kick, 0.0);
      expect(reggae.steps[4].kick, greaterThan(0.8));
      expect(reggae.steps[4].snare, greaterThan(0.8));

      final funk = byId('builtin_funk_16th');
      expect(funk.subdivision, 4);
      expect(funk.steps.length, 16);
      expect(funk.steps.any((s) => s.strum == StrumStroke.mute), isTrue);

      final bossa = byId('builtin_bossa_nova');
      expect(bossa.bars, 2);
      expect(bossa.steps.length, 16);
      expect(bossa.strumSummary.contains(' | '), isTrue);

      // Verify smart default percussion kits on all 14 built-in presets.
      const expectedKits = {
        'builtin_basic_rock': 'acoustic',
        'builtin_campfire_folk': 'cajon',
        'builtin_pop_ballad': 'acoustic',
        'builtin_blues_shuffle': 'acoustic',
        'builtin_take_five_5_4': 'jazz',
        'builtin_jazz_swing': 'jazz',
        'builtin_waltz_3_4': 'acoustic',
        'builtin_irish_6_8': 'acoustic',
        'builtin_reggae_skank': 'latin',
        'builtin_bossa_nova': 'latin',
        'builtin_funk_16th': 'electronic',
        'builtin_country_boom_chick': 'cajon',
        'builtin_balkan_7_8': 'darbuka',
        'builtin_acoustic_arpeggio': 'cajon',
      };
      for (final entry in expectedKits.entries) {
        expect(byId(entry.key).kit, entry.value, reason: entry.key);
      }
    });

    test('curated web packs contain valid presets and HTTPS URLs', () {
      expect(curatedWebRhythmPacks.length, greaterThanOrEqualTo(4));
      for (final pack in curatedWebRhythmPacks) {
        expect(pack.url.startsWith('https://'), isTrue);
        expect(pack.previewPresets, isNotEmpty);
        for (final preset in pack.previewPresets) {
          expect(preset.steps.length, preset.beatsPerBar * preset.subdivision * preset.bars);
          expect(RhythmPreset.fromJson(preset.toJson()), preset);
        }
      }
    });
  });

  group('RhythmPreset JSON validation', () {
    Map<String, Object?> validJson() => builtInRhythmPresets.first.toJson();

    test('rejects invalid versions, bounds, step counts, and types', () {
      expect(() => RhythmPreset.fromJson({...validJson(), 'version': 2}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'id': ''}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'name': '   '}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'source': 'mars'}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'bpm': 29}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'bpm': 241}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'bpm': double.nan}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'beats_per_bar': 1}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'beats_per_bar': 13}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'beat_unit': 2}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'beat_unit': 16}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'subdivision': 0}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'subdivision': 5}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'swing': -0.05}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'swing': 0.55}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'bars': 0}), throwsFormatException);
      expect(() => RhythmPreset.fromJson({...validJson(), 'bars': 5}), throwsFormatException);
      expect(
        () => RhythmPreset.fromJson({...validJson(), 'steps': <Object?>[]}),
        throwsFormatException,
      );
      expect(
        () => RhythmPreset.fromJson({...validJson(), 'kit': 99}),
        throwsFormatException,
      );
    });

    test('RhythmPreset.kit round-trips all 10 kits in JSON, normalizes values, and defaults when omitted', () {
      final base = builtInRhythmPresets.first;
      for (final kit in RhythmKit.values) {
        final withKit = base.copyWith(kit: kit.id.toUpperCase());
        expect(withKit.kit, kit.id, reason: 'Normalized kit id for ${kit.name}');
        final json = withKit.toJson();
        expect(json['kit'], kit.id);
        final decoded = RhythmPreset.fromJson(json);
        expect(decoded.kit, kit.id);
        expect(decoded, withKit);
      }

      final withWoodblock = base.copyWith(kit: 'WOODBLOCK');
      expect(withWoodblock.kit, 'woodblock');
      expect(withWoodblock, isNot(base));
      expect(withWoodblock.hashCode, isNot(base.hashCode));

      final json = withWoodblock.toJson();
      // Backward compatibility: legacy JSON without `kit` defaults to 'acoustic'.
      final legacy = Map<String, Object?>.of(json)..remove('kit');
      final fromLegacy = RhythmPreset.fromJson(legacy);
      expect(fromLegacy.kit, 'acoustic');

      // Unknown string kit falls back safely to 'acoustic'.
      final fromUnknown = RhythmPreset.fromJson({...json, 'kit': 'future_kit'});
      expect(fromUnknown.kit, 'acoustic');
    });
  });

  group('FakeEngine rhythm kit forwarding', () {
    test('records kit on rhythmStart, rhythmUpdate, and rhythmPreviewHit', () async {
      final engine = FakeEngine();
      final steps = builtInRhythmPresets.first.toEngineStepsJson();

      await engine.rhythmPreviewHit(kind: 'snare', kit: 'cajon');
      expect(engine.lastRhythmKit, 'cajon');
      expect(engine.commands.last['cmd'], 'rhythm_preview_hit');
      expect(engine.commands.last['kit'], 'cajon');

      await engine.rhythmStart(
        bpm: 120,
        beatsPerBar: 4,
        steps: steps,
        kit: 'jazz',
      );
      expect(engine.rhythmPlaying, isTrue);
      expect(engine.lastRhythmKit, 'jazz');
      expect(engine.commands.last['cmd'], 'rhythm_start');
      expect(engine.commands.last['kit'], 'jazz');

      final updated = await engine.rhythmUpdate(kit: 'electronic');
      expect(updated, isTrue);
      expect(engine.lastRhythmKit, 'electronic');
      expect(engine.commands.last['cmd'], 'rhythm_update');
      expect(engine.commands.last['kit'], 'electronic');

      await engine.dispose();
    });
  });

  group('RhythmLibrary & ChordsPaths.rhythmsDir', () {
    late Directory tmpDir;
    late ChordsPaths paths;
    late DateTime now;
    late RhythmLibrary lib;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('maprisma_rhythm_test_');
      paths = ChordsPaths(
        home: tmpDir.path,
        config: p.join(tmpDir.path, 'config'),
        data: p.join(tmpDir.path, 'data'),
      );
      now = DateTime.utc(2026, 11, 30, 12, 0, 0);
      lib = RhythmLibrary(paths.rhythmsDir, clock: () => now);
    });

    tearDown(() {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    RhythmPreset makeCustom({
      String id = 'custom_groove_1',
      String name = 'My Custom Groove',
      String style = 'rock',
      RhythmSource source = RhythmSource.custom,
    }) =>
        builtInRhythmPresets.first.copyWith(
          id: id,
          name: name,
          style: style,
          source: source,
        );

    test('paths.rhythmsDir points to <data>/rhythms and library lists all 14 built-ins', () {
      expect(paths.rhythmsDir, p.join(paths.data, 'rhythms'));
      final all = lib.list();
      expect(all.length, 14);
      expect(lib.get('builtin_take_five_5_4')?.beatsPerBar, 5);
    });

    test('CRUD, atomic persistence, permissions, soft-delete, and restore', () {
      final saved = lib.save(makeCustom());
      expect(saved.id, 'custom_groove_1');
      expect(saved.addedAt, now);

      final file = File(p.join(paths.rhythmsDir, 'custom_groove_1.json'));
      expect(file.existsSync(), isTrue);
      // Verify 0700 folder and 0600 file permissions on Linux.
      expect(Directory(paths.rhythmsDir).statSync().mode & 0x1ff, 0x1c0);
      expect(file.statSync().mode & 0x1ff, 0x180);

      // Re-open with a fresh library instance to verify disk persistence.
      final lib2 = RhythmLibrary(paths.rhythmsDir, clock: () => now);
      expect(lib2.get('custom_groove_1'), saved);
      expect(lib2.list().length, 15);
      expect(lib2.list(includeBuiltIns: false).length, 1);

      // Cannot overwrite or delete built-in presets.
      expect(
        () => lib.save(builtInRhythmPresets.first),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'builtin_readonly')),
      );
      expect(
        () => lib.delete('builtin_basic_rock'),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'builtin_readonly')),
      );

      // Soft-delete -> moves to .trash/
      lib.delete('custom_groove_1');
      expect(lib.get('custom_groove_1'), isNull);
      expect(lib.listTrash().map((p) => p.id), ['custom_groove_1']);

      // Restore -> brings it back intact
      final restored = lib.restore('custom_groove_1');
      expect(restored, saved);
      expect(lib.get('custom_groove_1'), saved);
      expect(lib.listTrash(), isEmpty);
    });

    test('built-in & user favourites and lastPlayedAt persist cleanly', () {
      final custom = lib.save(makeCustom(id: 'my_jazz', name: 'Club Swing', style: 'jazz'));

      // Toggle built-in favourite (stored in _favourites.json)
      final favBuiltIn = lib.toggleFavourite('builtin_take_five_5_4');
      expect(favBuiltIn.favourite, isTrue);
      expect(File(lib.favouritesFile).existsSync(), isTrue);

      // Toggle user favourite
      final favUser = lib.toggleFavourite(custom.id);
      expect(favUser.favourite, isTrue);

      // Touch played on both
      now = now.add(const Duration(minutes: 5));
      final playedBuiltIn = lib.touchPlayed('builtin_take_five_5_4');
      final playedUser = lib.touchPlayed(custom.id);
      expect(playedBuiltIn.lastPlayedAt, now);
      expect(playedUser.lastPlayedAt, now);

      // Reload from disk and check both favourites + lastPlayedAt survived
      final reloaded = RhythmLibrary(paths.rhythmsDir);
      final favs = reloaded.list(favouriteOnly: true);
      expect(favs.map((p) => p.id).toSet(), {'builtin_take_five_5_4', custom.id});
      expect(reloaded.get('builtin_take_five_5_4')?.lastPlayedAt, now);
      expect(reloaded.get(custom.id)?.lastPlayedAt, now);

      // Un-favourite built-in
      final unfav = reloaded.toggleFavourite('builtin_take_five_5_4');
      expect(unfav.favourite, isFalse);
      expect(reloaded.list(favouriteOnly: true).map((p) => p.id), [custom.id]);
    });

    test('list() filters by search, style, source, favouriteOnly, and beatsPerBar', () {
      lib.save(makeCustom(id: 'song_extract_1', name: 'Wonder Groove', style: 'rock', source: RhythmSource.song));
      lib.toggleFavourite('builtin_balkan_7_8');

      expect(lib.list(search: 'take five').map((p) => p.id), ['builtin_take_five_5_4']);
      expect(lib.list(search: '7/8').map((p) => p.id), ['builtin_balkan_7_8']);
      expect(lib.list(style: 'jazz').map((p) => p.id).toSet(), {
        'builtin_take_five_5_4',
        'builtin_jazz_swing',
      });
      expect(lib.list(source: RhythmSource.song).map((p) => p.id), ['song_extract_1']);
      expect(lib.list(beatsPerBar: 5).map((p) => p.id), ['builtin_take_five_5_4']);
      expect(lib.list(favouriteOnly: true).map((p) => p.id), ['builtin_balkan_7_8']);
    });
  });

  group('extractRhythmPreset (pure-Dart extraction)', () {
    test('extracts 5/4 Take Five vamp + swung drums accurately', () {
      const bpm = 170.0;
      const beatPeriod = 60.0 / bpm;
      const bars = 12;
      final beats = List<double>.generate(bars * 5 + 1, (i) => i * beatPeriod);
      // Intentional: omit downbeats (or leave empty) to prove meter detection works from chords + drums!
      final chords = <TimedChord>[];
      final drums = <DrumHit>[];
      for (var bar = 0; bar < bars; bar++) {
        final b0 = bar * 5;
        // Take Five vamp: Ebm (3 beats), Bbm7 (2 beats)
        chords.add(TimedChord(start: beats[b0], end: beats[b0 + 3], label: 'Ebm'));
        chords.add(TimedChord(start: beats[b0 + 3], end: beats[b0 + 5], label: 'Bbm7'));

        // Kick on 1 & 4
        drums.add(DrumHit(time: beats[b0], kind: DrumKind.kick, velocity: 0.92));
        drums.add(DrumHit(time: beats[b0 + 3], kind: DrumKind.kick, velocity: 0.85));
        // Snare on 2 & 5
        drums.add(DrumHit(time: beats[b0 + 1], kind: DrumKind.snare, velocity: 0.80));
        drums.add(DrumHit(time: beats[b0 + 4], kind: DrumKind.snare, velocity: 0.84));
        // Swung ride cymbal (off-beats at 0.66 of a beat -> triplet swing ~0.32)
        drums.add(DrumHit(time: beats[b0], kind: DrumKind.hat, velocity: 0.88));
        drums.add(DrumHit(time: beats[b0 + 1], kind: DrumKind.hat, velocity: 0.82));
        drums.add(DrumHit(time: beats[b0 + 1] + beatPeriod * 0.66, kind: DrumKind.hat, velocity: 0.65));
        drums.add(DrumHit(time: beats[b0 + 2], kind: DrumKind.hat, velocity: 0.78));
        drums.add(DrumHit(time: beats[b0 + 3], kind: DrumKind.hat, velocity: 0.86));
        drums.add(DrumHit(time: beats[b0 + 3] + beatPeriod * 0.66, kind: DrumKind.hat, velocity: 0.66));
        drums.add(DrumHit(time: beats[b0 + 4], kind: DrumKind.hat, velocity: 0.76));
      }

      final analysis = AnalysisResult(
        tempoBpm: bpm,
        beats: beats,
        chords: chords,
        band: BandAnalysis(isBand: true, instruments: const ['drums', 'piano'], drums: drums),
      );

      final preset = extractRhythmPreset(
        title: 'Take Five',
        analysis: analysis,
        songId: 'take-five-id',
        style: 'jazz',
      );

      expect(preset.source, RhythmSource.song);
      expect(preset.sourceSongId, 'take-five-id');
      expect(preset.beatsPerBar, 5);
      expect(preset.beatUnit, 4);
      expect(preset.timeSignatureLabel, '5/4');
      expect(preset.bpm, closeTo(170.0, 1.0));
      expect(preset.swing, inInclusiveRange(0.24, 0.38));
      expect(preset.steps.length, 10);
      // Kick folded onto beat 1 (step 0) and beat 4 (step 6)
      expect(preset.steps[0].kick, greaterThan(0.6));
      expect(preset.steps[6].kick, greaterThan(0.5));
      // Snare folded onto beat 2 (step 2) and beat 5 (step 8)
      expect(preset.steps[2].snare, greaterThan(0.5));
      expect(preset.steps[8].snare, greaterThan(0.5));
      // 3+2 accents
      expect(preset.steps[0].accent, isTrue);
      expect(preset.steps[6].accent, isTrue);
    });

    test('extracts 3/4 waltz meter and boom-chick-chick drums accurately', () {
      const bpm = 108.0;
      const beatPeriod = 60.0 / bpm;
      const bars = 12;
      final beats = List<double>.generate(bars * 3 + 1, (i) => i * beatPeriod);
      final progression = ['G', 'D', 'Em', 'C'];
      final chords = <TimedChord>[];
      final drums = <DrumHit>[];
      for (var bar = 0; bar < bars; bar++) {
        final b0 = bar * 3;
        chords.add(TimedChord(
          start: beats[b0],
          end: beats[b0 + 3],
          label: progression[bar % progression.length],
        ));
        drums.add(DrumHit(time: beats[b0], kind: DrumKind.kick, velocity: 0.95));
        drums.add(DrumHit(time: beats[b0 + 1], kind: DrumKind.snare, velocity: 0.70));
        drums.add(DrumHit(time: beats[b0 + 2], kind: DrumKind.snare, velocity: 0.65));
        drums.add(DrumHit(time: beats[b0], kind: DrumKind.hat, velocity: 0.70));
        drums.add(DrumHit(time: beats[b0 + 1], kind: DrumKind.hat, velocity: 0.55));
        drums.add(DrumHit(time: beats[b0 + 2], kind: DrumKind.hat, velocity: 0.55));
      }

      final analysis = AnalysisResult(
        tempoBpm: bpm,
        beats: beats,
        chords: chords,
        band: BandAnalysis(isBand: true, drums: drums),
      );

      final preset = extractRhythmPreset(title: 'Morning Waltz', analysis: analysis, style: 'folk');
      expect(preset.beatsPerBar, 3);
      expect(preset.beatUnit, 4);
      expect(preset.timeSignatureLabel, '3/4');
      expect(preset.swing, 0.0);
      expect(preset.steps.length, 6);
      expect(preset.steps[0].kick, greaterThan(0.7));
      expect(preset.steps[2].snare, greaterThan(0.4));
      expect(preset.steps[4].snare, greaterThan(0.4));
    });

    test('extracts 4/4 straight rock groove with kick 1&3 and snare 2&4', () {
      const bpm = 120.0;
      const beatPeriod = 60.0 / bpm;
      const bars = 10;
      final beats = List<double>.generate(bars * 4 + 1, (i) => i * beatPeriod);
      final prog = ['E', 'A', 'B', 'A'];
      final chords = <TimedChord>[];
      final drums = <DrumHit>[];
      for (var bar = 0; bar < bars; bar++) {
        final b0 = bar * 4;
        chords.add(TimedChord(start: beats[b0], end: beats[b0 + 4], label: prog[bar % prog.length]));
        drums.add(DrumHit(time: beats[b0], kind: DrumKind.kick, velocity: 1.0));
        drums.add(DrumHit(time: beats[b0 + 2], kind: DrumKind.kick, velocity: 0.9));
        drums.add(DrumHit(time: beats[b0 + 1], kind: DrumKind.snare, velocity: 0.95));
        drums.add(DrumHit(time: beats[b0 + 3], kind: DrumKind.snare, velocity: 1.0));
        for (var i = 0; i < 4; i++) {
          drums.add(DrumHit(time: beats[b0 + i], kind: DrumKind.hat, velocity: 0.8));
          drums.add(DrumHit(time: beats[b0 + i] + beatPeriod * 0.5, kind: DrumKind.hat, velocity: 0.55));
        }
      }

      final preset = extractRhythmPreset(
        title: 'Classic Rock Anthem',
        analysis: AnalysisResult(
          tempoBpm: bpm,
          beats: beats,
          chords: chords,
          band: BandAnalysis(isBand: true, drums: drums),
        ),
      );
      expect(preset.timeSignatureLabel, '4/4');
      expect(preset.swing, 0.0);
      expect(preset.steps.length, 8);
      expect(preset.steps[0].kick, greaterThan(0.7));
      expect(preset.steps[4].kick, greaterThan(0.6));
      expect(preset.steps[2].snare, greaterThan(0.7));
      expect(preset.steps[6].snare, greaterThan(0.7));
      expect(preset.steps.where((s) => s.strum.isAudible).length, greaterThanOrEqualTo(3));
    });

    test('extracts drumless acoustic song and honors existingStrum & meter overrides', () {
      const bpm = 96.0;
      const beatPeriod = 60.0 / bpm;
      const bars = 8;
      final beats = List<double>.generate(bars * 4 + 1, (i) => i * beatPeriod);
      final prog = ['C', 'G', 'Am', 'F'];
      final chords = [
        for (var bar = 0; bar < bars; bar++)
          TimedChord(start: beats[bar * 4], end: beats[(bar + 1) * 4], label: prog[bar % 4]),
      ];

      final analysis = AnalysisResult(tempoBpm: bpm, beats: beats, chords: chords);

      final preset = extractRhythmPreset(
        title: 'Acoustic Ballad',
        analysis: analysis,
        existingStrum: 'D - D U - U D U',
      );
      expect(preset.timeSignatureLabel, '4/4');
      expect(preset.bpm, closeTo(96.0, 0.5));
      expect(preset.strumSummary, 'D - D U - U D U');
      expect(preset.steps[0].kick, greaterThan(0.5));
      expect(preset.steps[2].snare, greaterThan(0.4));
      expect(preset.tags, contains('acoustic'));

      final overridden = extractRhythmPreset(
        title: 'Forced 6/8',
        analysis: analysis,
        overrideBeatsPerBar: 6,
        overrideBeatUnit: 8,
        tempoFactor: 0.5,
      );
      expect(overridden.timeSignatureLabel, '6/8');
      expect(overridden.bpm, closeTo(48.0, 0.5));
      expect(overridden.steps.length, 6);
    });
  });

  group('Import / Export JSON', () {
    test('round-trips single preset and named pack with fresh IDs and sanitized source', () {
      final rock = builtInRhythmPresets.first;
      final singleRaw = exportPresetJson(rock);
      final importedSingle = parseRhythmImportJson(singleRaw, defaultSource: RhythmSource.file);
      expect(importedSingle.length, 1);
      expect(importedSingle.first.id, isNot(rock.id));
      expect(importedSingle.first.source, RhythmSource.file);
      expect(importedSingle.first.name, rock.name);
      expect(importedSingle.first.steps, rock.steps);

      final packRaw = exportPackJson('Starter Duo', builtInRhythmPresets.take(2).toList());
      final importedPack = parseRhythmImportJson(
        packRaw,
        defaultSource: RhythmSource.web,
        sourceUrl: 'https://maprisma.com/chords/rhythms/demo.json',
      );
      expect(importedPack.length, 2);
      expect(importedPack.map((p) => p.id).toSet().length, 2);
      for (final p in importedPack) {
        expect(p.source, RhythmSource.web);
        expect(p.sourceUrl, 'https://maprisma.com/chords/rhythms/demo.json');
        expect(p.id.startsWith('builtin_'), isFalse);
      }
    });

    test('caps packs at 100 presets and rejects oversized or malformed payloads', () {
      // Compact 105-preset pack fits under 512 KiB and must be capped at 100.
      final tinyStep = {'strum': 'D', 'kick': 1, 'snare': 0, 'hat': 0, 'click': 1, 'accent': true};
      final tinyPreset = {
        'id': 'x',
        'name': 'Tiny',
        'bpm': 100,
        'beats_per_bar': 2,
        'beat_unit': 4,
        'subdivision': 1,
        'bars': 1,
        'steps': [tinyStep, tinyStep],
      };
      final bigPack = jsonEncode({
        'version': 1,
        'pack': '105 Grooves',
        'presets': List.filled(105, tinyPreset),
      });
      final imported = parseRhythmImportJson(bigPack);
      expect(imported.length, maxRhythmImportPresets);
      expect(imported.map((p) => p.id).toSet().length, maxRhythmImportPresets);

      // Oversized payload (> 512 KiB) rejected
      final oversized = '{"name":"x","pad":"${'a' * (maxRhythmDownloadBytes + 100)}"}';
      expect(() => parseRhythmImportJson(oversized), throwsFormatException);

      // Malformed shapes rejected
      expect(() => parseRhythmImportJson(''), throwsFormatException);
      expect(() => parseRhythmImportJson('[]'), throwsFormatException);
      expect(() => parseRhythmImportJson('{"version": 2, "presets": []}'), throwsFormatException);
      expect(() => parseRhythmImportJson('{"version": 1, "presets": []}'), throwsFormatException);
      expect(
        () => parseRhythmImportJson('{"name":"Bad","bpm":999,"beats_per_bar":4,"subdivision":2,"steps":[]}'),
        throwsFormatException,
      );
    });
  });

  group('fetchRhythmPresetsFromUrl security & HTTP handling', () {
    test('rejects non-HTTPS schemes, userinfo, and private/loopback/link-local hosts', () async {
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('http://example.com/pack.json')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'invalid_url')),
      );
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('file:///etc/passwd')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'invalid_url')),
      );
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('https://user:pass@example.com/pack.json')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'invalid_url')),
      );
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('https://127.0.0.1/pack.json')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'blocked_host')),
      );
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('https://localhost/pack.json')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'blocked_host')),
      );
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('https://10.0.0.5/pack.json')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'blocked_host')),
      );
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('https://192.168.1.10/pack.json')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'blocked_host')),
      );
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('https://169.254.169.254/latest/meta-data')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'blocked_host')),
      );
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('https://[::1]/pack.json')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'blocked_host')),
      );
    });

    test('downloads valid pack, follows limited redirects, and enforces streaming byte cap', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final validPack = exportPackJson('Local Pack', builtInRhythmPresets.take(2).toList());
      final validSingle = exportPresetJson(builtInRhythmPresets[4]); // Take Five 5/4

      server.listen((req) async {
        switch (req.uri.path) {
          case '/pack.json':
            req.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(validPack);
            await req.response.close();
          case '/single.json':
            req.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.json
              ..write(validSingle);
            await req.response.close();
          case '/redirect-ok':
            req.response
              ..statusCode = HttpStatus.found
              ..headers.set(HttpHeaders.locationHeader, '/single.json');
            await req.response.close();
          case '/redirect-loop':
            req.response
              ..statusCode = HttpStatus.found
              ..headers.set(HttpHeaders.locationHeader, '/redirect-loop');
            await req.response.close();
          case '/huge-stream':
            req.response.statusCode = HttpStatus.ok;
            // Stream chunks without Content-Length exceeding maxBytes
            req.response.headers.chunkedTransferEncoding = true;
            final chunk = List<int>.filled(4096, 0x20);
            for (var i = 0; i < 40; i++) {
              req.response.add(chunk);
              await req.response.flush();
            }
            await req.response.close();
          case '/bad-json':
            req.response
              ..statusCode = HttpStatus.ok
              ..write('{not valid json');
            await req.response.close();
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      });

      final base = 'http://${server.address.address}:${server.port}';

      // Still blocked when allowLoopbackForTest is false!
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('$base/pack.json')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'invalid_url')),
      );

      // Valid pack download
      final pack = await fetchRhythmPresetsFromUrl(
        Uri.parse('$base/pack.json'),
        allowLoopbackForTest: true,
      );
      expect(pack.length, 2);
      expect(pack.first.source, RhythmSource.web);

      // Valid redirect download
      final redirected = await fetchRhythmPresetsFromUrl(
        Uri.parse('$base/redirect-ok'),
        allowLoopbackForTest: true,
      );
      expect(redirected.length, 1);
      expect(redirected.first.timeSignatureLabel, '5/4');

      // Redirect loop rejected
      await expectLater(
        fetchRhythmPresetsFromUrl(
          Uri.parse('$base/redirect-loop'),
          allowLoopbackForTest: true,
          maxRedirects: 2,
        ),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'too_many_redirects')),
      );

      // Streaming byte cap aborts oversized response
      await expectLater(
        fetchRhythmPresetsFromUrl(
          Uri.parse('$base/huge-stream'),
          allowLoopbackForTest: true,
          maxBytes: 8192,
        ),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'response_too_large')),
      );

      // Malformed JSON rejected
      await expectLater(
        fetchRhythmPresetsFromUrl(
          Uri.parse('$base/bad-json'),
          allowLoopbackForTest: true,
        ),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'invalid_payload')),
      );

      // HTTP 404 rejected
      await expectLater(
        fetchRhythmPresetsFromUrl(
          Uri.parse('$base/missing'),
          allowLoopbackForTest: true,
        ),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'http_error')),
      );
    });
  });

  group('1.6.4 lows', () {
    test('a gzip filter that throws ends the download with invalid_payload at once', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.autoCompress = false;
      server.listen((req) async {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.set(HttpHeaders.contentEncodingHeader, 'gzip')
          ..add(gzip.encode(utf8.encode('{}')));
        await req.response.close();
      });
      debugRhythmGzipFilter = _ThrowingFilter.new;
      addTearDown(() => debugRhythmGzipFilter = null);
      final sw = Stopwatch()..start();
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('http://127.0.0.1:${server.port}/x'), allowLoopbackForTest: true),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'invalid_payload')),
      );
      expect(sw.elapsed, lessThan(const Duration(seconds: 3))); // not the 15 s deadline
    });

    test('gzip from a host is inflated with a cap; a gzip bomb stops at the cap; other encodings refused', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      String? askedEncoding;
      final pack = utf8.encode(exportPackJson('Zip', builtInRhythmPresets.take(1).toList()));
      // 256 MiB of spaces, compressed in a streaming way (about 250 KiB, under the input cap)
      final bombOut = BytesBuilder(copy: false);
      final enc = gzip.encoder.startChunkedConversion(
        ByteConversionSink.withCallback((bytes) => bombOut.add(bytes)),
      );
      final mib = List<int>.filled(1024 * 1024, 0x20);
      for (var i = 0; i < 256; i++) {
        enc.add(mib);
      }
      enc.close();
      final bomb = bombOut.takeBytes();
      expect(bomb.length, lessThan(maxRhythmDownloadBytes));
      server.autoCompress = false;
      server.listen((req) async {
        askedEncoding = req.headers.value(HttpHeaders.acceptEncodingHeader);
        final res = req.response..statusCode = HttpStatus.ok;
        switch (req.uri.path) {
          case '/bomb':
            res.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
            res.add(bomb);
          case '/gzip':
            res.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
            res.add(gzip.encode(pack));
          case '/broken':
            res.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
            res.add([0x1f, 0x8b, 8, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
          case '/br':
            res.headers.set(HttpHeaders.contentEncodingHeader, 'br');
            res.add(pack);
          default:
            res.add(pack);
        }
        await res.close();
      });
      final base = 'http://${server.address.address}:${server.port}';
      final rssBefore = ProcessInfo.currentRss;
      final sw = Stopwatch()..start();
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('$base/bomb'), allowLoopbackForTest: true),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'response_too_large')),
      );
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
      // stopped at 512 KiB of output: far from the 256 MiB the bomb would inflate to
      expect(ProcessInfo.currentRss - rssBefore, lessThan(64 * 1024 * 1024));
      expect(askedEncoding, 'identity');
      final zipped = await fetchRhythmPresetsFromUrl(Uri.parse('$base/gzip'), allowLoopbackForTest: true);
      expect(zipped.single.name, builtInRhythmPresets.first.name);
      final plain = await fetchRhythmPresetsFromUrl(Uri.parse('$base/plain'), allowLoopbackForTest: true);
      expect(plain.single.name, builtInRhythmPresets.first.name);
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('$base/br'), allowLoopbackForTest: true),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'invalid_payload')),
      );
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('$base/broken'), allowLoopbackForTest: true),
        throwsA(isA<RhythmError>()),
      );
    });
  });

  group('review 1.6.3 round 2', () {
    test('local names with a root dot are refused before any lookup', () async {
      for (final u in ['https://localhost./a.json', 'https://foo.localhost./a.json', 'https://printer.local./a.json', 'https://meta.internal./a.json']) {
        await expectLater(
          fetchRhythmPresetsFromUrl(Uri.parse(u)),
          throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'blocked_host')),
          reason: u,
        );
      }
    });

    test('a stored preset file keeps only a clean https source_url and a library-id source_song_id', () {
      final base = builtInRhythmPresets.first.copyWith(id: 'user_1').toJson();
      for (final bad in ['javascript:alert(1)', 'https://a.example/x y', 'https://a.example/\u0007', 'file:///etc/passwd', 'https://${'a' * 2100}.example/']) {
        final p = RhythmPreset.fromJson({...base, 'source_url': bad});
        expect(p.sourceUrl, isNull, reason: bad);
      }
      for (final bad in ['../../etc', 'A B', '\u202eevil', 'x' * 80]) {
        final p = RhythmPreset.fromJson({...base, 'source_song_id': bad});
        expect(p.sourceSongId, isNull, reason: bad);
      }
      final ok = RhythmPreset.fromJson({...base, 'source_song_id': 'mx3qt663-ywww2p', 'source_url': 'https://maprisma.com/chords/rhythms/funk-soul.json'});
      expect(ok.sourceSongId, 'mx3qt663-ywww2p');
      expect(ok.sourceUrl, 'https://maprisma.com/chords/rhythms/funk-soul.json');
    });

    test('a server that stalls the TLS handshake cannot stretch the deadline', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = <Socket>[];
      addTearDown(() async {
        for (final s in accepted) {
          s.destroy();
        }
        await server.close();
      });
      server.listen((sock) {
        // accept TCP, never answer the ClientHello
        accepted.add(sock);
        sock.listen((_) {}, onError: (_) {});
        sock.done.catchError((_) {}).ignore();
      });
      final sw = Stopwatch()..start();
      await expectLater(
        fetchRhythmPresetsFromUrl(
          Uri.parse('https://127.0.0.1:${server.port}/pack.json'),
          allowLoopbackForTest: true,
          timeout: const Duration(seconds: 1),
        ),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'timeout')),
      );
      expect(sw.elapsed, lessThan(const Duration(milliseconds: 2500)));
    });

    test('exports refuse a folder others can write to and drop invisible characters from the name', () {
      final dir = Directory.systemTemp.createTempSync('rhythm-export2');
      addTearDown(() => dir.deleteSync(recursive: true));
      final shared = Directory(p.join(dir.path, 'shared'))..createSync();
      Process.runSync('chmod', ['0777', shared.path]);
      expect(() => saveRhythmExport(shared.path, builtInRhythmPresets.first), throwsA(isA<FileSystemException>()));
      expect(rhythmExportStem('Groove\u202e\u200bnosj.exe'), 'Groovenosj.exe');
    });

    test('importInBackground drops a dirty source URL', () async {
      final dir = Directory.systemTemp.createTempSync('rhythm-import2');
      addTearDown(() => dir.deleteSync(recursive: true));
      final lib = RhythmLibrary(p.join(dir.path, 'rhythms'));
      final saved = await lib.importInBackground([builtInRhythmPresets.first], source: RhythmSource.web, sourceUrl: 'https://a.example/\u0007');
      expect(saved.single.sourceUrl, isNull);
    });
  });

  group('review 1.6.3 hostile inputs', () {
    test('only global addresses pass: NAT64, 6to4, Teredo, documentation, ULA, mapped private are blocked', () {
      bool blocked(String a) => debugIsBlockedRhythmAddress(InternetAddress(a));
      for (final a in [
        '64:ff9b::7f00:1', '64:ff9b::a9fe:a9fe', '64:ff9b:1::1', '2001::1', '2001:0:4136:e378::1',
        '2002:7f00:1::1', '2001:db8::1', '3fff::1', '::7f00:1', '::', '::1', 'fc00::1', 'fe80::1',
        'ff02::1', '100::1', '::ffff:127.0.0.1', '::ffff:10.0.0.1', '198.51.100.7', '203.0.113.9',
        '192.88.99.1', '192.0.2.1', '240.0.0.1', '0.1.2.3',
        // the whole 2001::/23 special block, not only 2001::/31
        '2001:2::1', '2001:3::1', '2001:10::1', '2001:20::1', '2001:1ff::1',
      ]) {
        expect(blocked(a), isTrue, reason: a);
      }
      for (final a in ['8.8.8.8', '1.1.1.1', '2606:4700:4700::1111', '2a00:1450:4001::1', '::ffff:8.8.8.8', '2001:200::1']) {
        expect(blocked(a), isFalse, reason: a);
      }
    });

    test('NAT64, over-long and non-ASCII URLs are refused before any connection', () async {
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('https://[64:ff9b::7f00:1]/pack.json')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'blocked_host')),
      );
      final long = 'https://example.com/${'a' * 2100}.json';
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse(long)),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'invalid_url')),
      );
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('https://bücher.example/pack.json')),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'invalid_url')),
      );
    });

    test('a slow-drip server cannot stretch the overall deadline; huge redirects are refused', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final timers = <Timer>[];
      addTearDown(() {
        for (final t in timers) {
          t.cancel();
        }
      });
      server.listen((sock) {
        // the client closes the connection when it gives up: the server's late writes fail
        sock.done.catchError((_) {}).ignore();
        sock.listen((data) {
          final req = utf8.decode(data, allowMalformed: true);
          if (req.contains('GET /long-redirect')) {
            sock.write('HTTP/1.1 302 Found\r\nLocation: /${'x' * 3000}\r\nContent-Length: 0\r\n\r\n');
            return;
          }
          // one header byte every 200 ms: every read makes progress, the request never ends
          sock.write('HTTP/1.1 200 OK\r\n');
          var n = 0;
          timers.add(Timer.periodic(const Duration(milliseconds: 200), (_) {
            try {
              sock.write((n++).isEven ? 'X' : '-');
            } on Object {
              // client gone
            }
          }));
        }, onError: (_) {});
      });
      final base = 'http://${server.address.address}:${server.port}';
      final sw = Stopwatch()..start();
      await expectLater(
        fetchRhythmPresetsFromUrl(
          Uri.parse('$base/drip'),
          allowLoopbackForTest: true,
          timeout: const Duration(seconds: 1),
        ),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'timeout')),
      );
      expect(sw.elapsed, lessThan(const Duration(seconds: 3)));
      await expectLater(
        fetchRhythmPresetsFromUrl(Uri.parse('$base/long-redirect'), allowLoopbackForTest: true),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'invalid_url')),
      );
    });

    test('source_url with control characters or spaces is dropped', () {
      for (final bad in ['https://example.com/a\u0007b.json', 'https://example.com/a b.json', 'https://example.com/\u0085x']) {
        final raw = jsonEncode({...builtInRhythmPresets.first.toJson(), 'source_url': bad});
        final parsed = parseRhythmImportJson(raw);
        expect(parsed.single.sourceUrl, isNull, reason: bad);
      }
      final ok = jsonEncode({...builtInRhythmPresets.first.toJson(), 'source_url': 'https://maprisma.com/chords/rhythms/funk-soul.json'});
      expect(parseRhythmImportJson(ok).single.sourceUrl, 'https://maprisma.com/chords/rhythms/funk-soul.json');
    });

    test('rhythm exports never overwrite, never follow links, are private and drop leading dots', () {
      final dir = Directory.systemTemp.createTempSync('rhythm-export');
      addTearDown(() => dir.deleteSync(recursive: true));
      final folder = p.join(dir.path, 'Exports');
      final preset = builtInRhythmPresets.first.copyWith(name: '../..hidden/Groove');
      final first = saveRhythmExport(folder, preset);
      expect(p.dirname(first), folder);
      expect(p.basename(first), isNot(startsWith('.')));
      expect(File(first).statSync().mode & 0x1ff, 0x180);
      expect(Directory(folder).statSync().mode & 0x1ff, 0x1c0);
      final before = File(first).readAsStringSync();
      // the same name again: a new file, the first one untouched
      final second = saveRhythmExport(folder, preset);
      expect(second, isNot(first));
      expect(second, endsWith(' (2).rhythm.json'));
      expect(File(first).readAsStringSync(), before);
      // a symlink and a FIFO at the next names are skipped, never written through
      final victim = File(p.join(dir.path, 'victim.txt'))..writeAsStringSync('keep');
      final stem = second.substring(0, second.length - ' (2).rhythm.json'.length);
      Link('$stem (3).rhythm.json').createSync(victim.path);
      Process.runSync('mkfifo', ['$stem (4).rhythm.json']);
      final third = saveRhythmExport(folder, preset);
      expect(third, '$stem (5).rhythm.json');
      expect(victim.readAsStringSync(), 'keep');
      expect(rhythmExportStem('...'), 'rhythm');
      expect(rhythmExportStem('a\u0000b\nc'), 'a b c');
    });

    test('importInBackground saves fresh private presets on another isolate', () async {
      final dir = Directory.systemTemp.createTempSync('rhythm-import');
      addTearDown(() => dir.deleteSync(recursive: true));
      final lib = RhythmLibrary(p.join(dir.path, 'rhythms'));
      final many = List.generate(120, (i) => builtInRhythmPresets[i % builtInRhythmPresets.length]);
      final saved = await lib.importInBackground(many, source: RhythmSource.web, sourceUrl: 'https://maprisma.com/chords/rhythms/x.json');
      expect(saved.length, maxRhythmImportPresets);
      expect(saved.map((e) => e.id).toSet().length, saved.length);
      expect(saved.every((e) => e.source == RhythmSource.web && !e.isBuiltIn), isTrue);
      expect(saved.first.sourceUrl, 'https://maprisma.com/chords/rhythms/x.json');
      expect(lib.list().where((e) => !e.isBuiltIn).length, maxRhythmImportPresets);
    });

    test('an AI rhythm preset with an endless strum string stays within 4 bars', () {
      final answer = jsonEncode({
        'answer': 'Try this.',
        'tips': <String>[],
        'preset': {
          'name': 'Long',
          'bpm': 100,
          'beats_per_bar': 4,
          'subdivision': 2,
          'strum': List.filled(15000, 'D').join(' '),
        },
      });
      final r = parseGuitarCoachAnswer(answer);
      expect(r.rhythmPreset, isNotNull);
      expect(r.rhythmPreset!.steps.length, lessThanOrEqualTo(192));
    });
  });
}

/// A gzip filter whose input step fails (as a damaged stream or a bad chunk can make zlib do).
class _ThrowingFilter implements RawZLibFilter {
  @override
  void process(List<int> data, int start, int end) => throw StateError('bad chunk');

  @override
  List<int>? processed({bool flush = true, bool end = false}) => null;
}
