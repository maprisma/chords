# Maprisma Chords: plan (version 0.1)

Turn a guitar song into an easy chord sheet for beginners: drop an audio file or paste a
YouTube link (or paste a chord sheet), the app finds the chords, makes them easy (transpose /
capo until only open chords are left), draws a box diagram for every chord, plays the song
back with a beginner replay animation, and exports a printable PDF.

**Rules (Uwe, 2026-11-27):** no external programs (no ffmpeg, yt-dlp, sonic-annotator,
chordpro …). Everything is our own code plus libraries linked into our own binaries. AI only
through Maprisma's shared helper (Ask AI). Maprisma family rules apply (skills
`maprisma-app` + `maprisma-layout`, libraries `maprisma-kit` / `maprisma-kit-rs`).

## Layout

```
flutter_app/                    the window (Flutter, GTK runner) — UI, replay animation, PDF export
packages/maprisma_chords_core/  pure Dart: chord theory, ChordPro, simplifier, shapes, AI prompts, engine client, CLI
engine/                         Rust binary maprisma-chords-engine: audio in (file / YouTube), decode, chord
                                detection, beats, playback with slow-down; JSON lines on stdin/stdout
bar/                            Rust tray (KDE, Hyprland) + COSMIC applet (later step, copy Price Watch's bar/)
translations/*.json             8 languages (en de fr es it pt nl pl) → core translations_generated.dart
tools/                          gen-translations, i18n-keys, gen-helpers, install-local (copied from Price Watch)
packaging/                      com.maprisma.Chords.desktop, icons
```

App id `com.maprisma.Chords`, binaries `maprisma-chords` (window), `maprisma-chords-engine`,
`maprisma-chords-core` (CLI). Config `~/.config/maprisma-chords/settings.json`, songs library
`~/.local/share/maprisma-chords/library/<id>/` (see Library below),
screenshots `~/Pictures/Maprisma Chords/`.

## 1. Engine (Rust, `engine/`)

One long-running child process of the window; dies with its parent (PR_SET_PDEATHSIG).
Crates (libraries only): `symphonia` (wav, flac, mp3, ogg/vorbis, mp4/m4a AAC), `rubato`
(resample to 22050 Hz mono), `rustfft`, `cpal` (playback via ALSA/PipeWire), a pure-Rust
YouTube client crate (e.g. `rusty_ytdl`; pick the best maintained one, choose an audio-only
**m4a/AAC** format so symphonia can decode it), `serde`/`serde_json`.

### Protocol — JSON lines

Requests on stdin `{"id":N,"cmd":"…",…}`; replies `{"id":N,"ok":true,…}` or
`{"id":N,"ok":false,"error":{"code":"…","message":"…"}}`; events without id `{"event":"…",…}`.

| cmd | params | reply / events |
|---|---|---|
| `hello` | – | `{version, formats:[…], youtube:true}` |
| `load` | `path` (local file) or `url` (YouTube watch/short/youtu.be URL),  `dest_dir` (the library entry folder) | events `progress {stage: download\|decode\|analyse, fraction}`; reply `{title?, duration, sample_rate, audio_path}` (YouTube audio is saved as `audio.m4a` in dest_dir, reused offline) |
| `analyse` | – (current track) | reply `{key:{root:"G", mode:"major", confidence}, tempo_bpm, beats:[s…], downbeats:[s…], chords:[{start,end,label:"Em",confidence}]}` |
| `play` / `pause` / `seek` | `seek {position}` | events `position {t, playing}` every ~30 ms while playing |
| `speed` | `factor` 0.5–1.0 (time-stretch keeping pitch, WSOLA) | ok |
| `loop` | `{a, b}` or `null` | ok |
| `cancel` | – | cancels a running load/analyse |
| `quit` | – | exits |

Errors: `unsupported_format`, `youtube_unavailable`, `network`, `too_long` (> 15 min),
`no_audio_device`, `cancelled`. Bounded: max download 60 MB, timeouts, HTTPS only.

### Chord detection (our own)

1. Mono 22050 Hz, Hann window 4096 / hop 2048 → magnitude spectrum.
2. Log-frequency spectrogram (semitone bins A1–C7), tuning estimate (±50 cents), harmonic
   weighting / spectral whitening → 12-bin chroma (bass chroma from the low register too).
3. Beat tracking: onset-strength envelope → tempo by autocorrelation → dynamic-programming
   beat tracker (Ellis 2007); downbeats by chord-change likelihood.
4. Beat-synchronous chroma (median per beat).
5. Templates for 24 major/minor + 7 / m7 / maj7 / sus2 / sus4 + "N" (no chord), cosine
   similarity, then **Viterbi HMM** with a self-transition bias so chords don't flicker;
   merge equal neighbours; minimum length one beat.
6. Key by Krumhansl–Schmuckler on the summed chroma.

Tests: synthetic signals (sine-sum chords, a click track) must give the right chords, tempo
± 2 BPM, key. No audio device or network in tests.

## 2. Core (Dart, `packages/maprisma_chords_core/`)

Pure Dart (depends on `maprisma_core_kit` for files/ai/i18n/process). Public API (barrel
`maprisma_chords_core.dart`):

- `Chord.parse("F#m7/C#")` → root, quality, extensions, bass; `toString()`; `transpose(n)`
  with sharp/flat spelling by key; `Note` arithmetic.
- `Song` model: title, artist, key, capo, tempo, sections → lines → (chord at offset, lyric
  text) + optional `timeline` (list of `TimedChord {start, end, chord}` from the engine).
  JSON round-trip.
- `ChordPro.parse(text)` / `ChordPro.write(song)`: `{title}`, `{artist}`, `{key}`, `{capo}`,
  `{tempo}`, `{start_of_verse}` / `{sov}` … `{c:}` comments, `[G]inline` chords.
  `ChordsOverLyrics.parse(text)`: the "chords line above lyrics line" format of chord
  websites → Song. `detectFormat(text)`.
- `Simplifier`: for a song find `(transpose, capo)` so the sounding key stays the same and the
  played shapes are the easiest: score every chord by a beginner difficulty table (C G D A E
  Am Em Dm = easy; F, Bm, barre chords = hard; 7ths ok), try capo 0–7, prefer fewer
  distinct shapes. Option **reduce** (Cmaj7→C, Gsus4→G, Em7→Em, slash chords drop the bass,
  9/11/13 → triad/7). Returns `SimplifyResult {capo, shift, song, before, after scores}`.
  `fromTimeline(TimedChord list, beats)` → Song with one bar per line.
- `GuitarShapes`: built-in voicing table for standard tuning (open chords for every common
  chord, E- and A-shape barres as fallback): `shapeFor(chord, {preferOpen})` →
  `Shape {frets:[6 ints, -1 = mute, 0 = open], fingers:[6], baseFret, barre?}`. Every easy
  chord must have a correct open voicing; tests check notes of each shape = chord tones.
- `EngineClient`: spawns `maprisma-chords-engine`, typed requests/events as Dart streams,
  timeouts, kills the child on dispose. A `FakeEngine` for tests.
- AI (`ai/`): through `maprisma_core_kit/ai.dart` (shared helper, `maprisma-ai/settings.json`),
  like Price Watch's `ask_ai.dart`. Prompts (user data fenced as untrusted):
  1. **Song lookup**: "title – artist" → JSON `{key, capo?, tempo?, sections:[{name, bars:[chord…]}]}` —
     chords and structure only, **no lyrics** (copyright); lyrics come only from what the user pastes.
  2. **Check detection**: detected timeline + key → JSON corrections (`[{start, chord}]`) with a reason.
  3. **Beginner tips**: chord list → strumming pattern (`D DU UDU`), transitions to practise.
  Answers are parsed strictly (bounded size, schema checked); the user applies them by a click.
- `Library` (Uwe 2026-11-27: "imported music can be saved and managed later, for reuse"):
  every import is kept. One entry per song in `~/.local/share/maprisma-chords/library/<id>/`:
  `entry.json` (title, artist, source `{kind: youtube|file|paste|ai, url?, original_path?}`,
  added/last played, duration, tags, favourite, notes), `audio.<ext>` (the downloaded YouTube
  audio or a copy of the dropped file — opt-out per import "keep audio"), `analysis.json`
  (engine result, so a reopen is instant and offline), `song.cho` (the edited sheet),
  `practice.json` (last speed, loop A–B, progress). Atomic private writes (0700/0600).
  API: list (search, sort by added/title/last played, filter by tag/source/favourite), add,
  rename, tag, favourite, delete (moves to trash folder, undo), re-analyse, export entry
  (`.cho` + PDF; audio only for local files), total size + "remove audio, keep sheet".
  A YouTube URL already in the library is opened, not downloaded again.
- `cli.dart`: `maprisma-chords-core parse|simplify|shape|songs` JSON in/out for tests and scripts.
- i18n: `tr()`/`trf()` from translations_generated.dart.

## 3. Window (Flutter, `flutter_app/`)

Copy the family shell from Price Watch (`app.dart`, `app_look.dart`, `theme.dart`,
`window.dart`, `settings_page.dart`, linux runner with toggle + desktop_session.h, maprisma_ui
widgets, Esc rule, window size, F12 screenshot, tooltips). Drag & drop through the
`desktop_drop` plugin.

Pages (sidebar):
- **Library** (start page): all saved songs as rows/cards (title, artist, source icon
  YouTube/file/paste/AI, duration, key, capo, tags, ★), search field, sort and filter chips,
  per-entry menu (Open sheet, Practice, Rename, Tags, Favourite, Re-analyse, Remove audio,
  Export, Delete with undo), disk usage in the footer. Plus a big drop zone "Drop an audio file or paste a YouTube link"
  (Ctrl+V of a URL anywhere also works; text that is a chord sheet opens the editor), plus
  "Ask AI for a song" (title field with the shared mic button) and "Paste chords".
  Progress of download / decode / analyse with Cancel.
- **Sheet**: the song with chords above lyrics (or bars when there are no lyrics), a chord
  diagram row on top (every distinct chord once), toolbar: Easy on/off (simplifier), Capo −/+,
  Transpose −/+, Reduce chords, Edit (ChordPro text editor, live preview), Ask AI (check / tips),
  Export PDF, Practice.
- **Practice** (the beginner replay): audio plays through the engine; synced to `position`:
  - a chord lane scrolling right→left with blocks sized by duration, a play line;
  - the current chord as a large diagram with the finger dots popping in, the next chord
    small beside it with a countdown ring (beats until the change), a gentle flash on change;
  - beat dots for the bar (downbeat bigger), strum arrows from the tip pattern;
  - speed 50 / 75 / 100 %, loop a section (A–B), restart; Space = play/pause, ←/→ = seek.
  - Respect reduced motion (desktop setting) → no pop/flash, just highlight.
- **Settings**: Language, Corners, Appearance, F12 screenshot, left-handed diagrams,
  note names (C D E / Do Re Mi / German H), default speed.

PDF export (Dart `pdf` package, our own layout): title, key/capo line, diagram row,
chords-over-lyrics in a monospace-friendly layout, A4 / Letter.

## 4. Steps

1. Core: chord theory, ChordPro + chords-over-lyrics, shapes, simplifier, Song/Library, CLI, tests.
2. Engine: decode + resample, chord detection + beats + key, playback + speed + loop, YouTube, tests.
3. Window: shell + Songs + Sheet + PDF, then Practice animation; drag & drop; translations.
4. AI prompts + mic buttons; bar icon (tray + applet) copied from Price Watch; catalog entry in
   Maprisma Settings with BarIcon; install-local; screenshots; manual.

Who: step 1 → agy (co-worker); step 2 and step 3 → Claude subagents; reviews by whoever did not
write the part (agy reviews Claude's parts, a Claude subagent reviews agy's), until CLEAN.
