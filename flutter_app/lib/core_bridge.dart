// The one place the window meets the Dart core (packages/maprisma_chords_core, plan §2).
//
// While that package is being written, the window runs on lib/core_fallback/, a small
// stand-in with the plan's names: Note, Chord, Song (SongSection, SongLine, ChordAt,
// TimedChord), ChordPro, ChordsOverLyrics, detectFormat, parseSheet, GuitarShapes/Shape/Barre,
// Simplifier/SimplifyResult, Library/LibraryEntry/SourceKind/LibrarySort/youtubeId,
// ChordsEngine/EngineClient/FakeEngine (+ EngineEvent, LoadResult, Analysis, EngineError),
// SongPrompts/AiAsker/SharedAi/FakeAi (+ BeginnerTips, Correction, AiError).
//
// To switch to the real core: add `maprisma_chords_core: {path: ../packages/maprisma_chords_core}`
// to pubspec.yaml, replace the exports below with
//   export 'package:maprisma_chords_core/maprisma_chords_core.dart';
// plus small adapters here for any name or signature that differs, then delete core_fallback/.
// The window imports only this file.
export 'core_fallback/ai.dart';
export 'core_fallback/engine.dart';
export 'core_fallback/library.dart';
export 'core_fallback/shapes.dart';
export 'core_fallback/song.dart';
export 'core_fallback/theory.dart';
