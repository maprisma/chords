# Changelog

## 0.3.1 (2026-11-28)

Complete the rename to **Maprisma Guitar Chords** everywhere: export folder
(`~/Documents/Maprisma Guitar Chords`), screenshot folder (`~/Pictures/Maprisma Guitar Chords`),
AppImage name (`Maprisma-Guitar-Chords-0.3.1-x86_64.AppImage`), manual, README, installer messages,
and all 7 translation catalogs.

## 0.3.0 (2026-11-28)

Maprisma Guitar Chords: guitar-pictured Timeline, collapsible Sheet with interactive guitar handling previews, Play startup indicator, and Maprisma-style Ask AI guitar coach.

- **Rebranded to Maprisma Guitar Chords (guitar-first focus):** updated window titles, desktop
  entries, AppStream metadata, tray/applet titles, Help, Settings, PDF export and all 8 languages
  while keeping existing library/config paths and binaries compatible; Band Bass & Drums lanes
  start collapsed by default so guitar chords, solo tab and treble notation lead the Practice view.
- **Guitar-pictured Chords Timeline:** added a live **Guitar chords** dock alongside the timeline
  showing the current chord as a large diagram (finger numbers 1–4, barre, root ring, `x`/`o`, fret
  readout) and the next chord inside a live 60 fps countdown ring, plus larger inline guitar chord
  diagrams with finger numbers directly inside the scrolling chord blocks.
- **Collapsible Sheet & Guitar Handling Previews:** Guitar chords, the Chords listing and Solo tabs
  on the Sheet page are now collapsible (persisted in settings); clicking any chord opens a
  non-blocking bottom guitar handling preview with Open/Barre voicing switch, string-by-string
  fret & finger guide, legend and Esc-to-close.
- **Ask AI guitar coach (Maprisma-style):** dedicated **Ask AI** sidebar page with category chips
  (Songs, Chords & fingering, Strumming & rhythm, Practice coach), prompt help cards with clickable
  example prompts that fill the composer before sending, dictation, open-song context, and direct
  Ask AI links from the Sheet chord preview.
- **Play startup indicator:** starting Play in Practice now shows a thin progress bar, `Starting…`
  status, and an active cancellable spinner while audio loads.

## 0.2.0 (2026-11-28)

Timeline, solo transcription, real notation, band separation, cleaner Library and animated Help.

- **Solo transcription & 6-string tab:** pure-Rust lead-line pitch detection with speech labelling
  and dynamic-programming guitar tab mapping; solo tabs also appear on Sheet, PDF and ChordPro.
- **Real treble notation (`8vb`):** synced 5-line musical staff with vector treble clef, key
  signature, noteheads, stems, flags, ledger lines, harmonic-minor leading tones, bar-scoped
  accidentals and `8va`/`8vb` octave brackets.
- **Band per-instrument separation:** pure-Rust dual-stream HPSS detects bass (4-string bass tab)
  and drums (`Hat`, `Snare`, `Kick`) alongside chords and solo when a band plays.
- **Collapsible instrument cards & split layout:** every timeline card (Chords, Solo, Notation,
  Bass, Drums) collapses individually and persists in settings; toggle between stacked rows and a
  2-column side-by-side split view.
- **Automatic backfill:** songs analysed in 0.1 automatically detect solo notes and band
  instruments on open without losing existing chords, AI fixes or sheet edits.
- **Library & animated Help:** cleaner unified Quick-Add bar (YouTube links, Ask AI, Paste,
  Listen, Paste chords) with one-click Practice on song rows, plus an interactive Help page
  (`F1`) with animated feature previews and keyboard shortcuts in all 8 languages.

## 0.1.0 (2026-11-28)

First release.

- **Bring a song in:** drop an audio file (WAV, FLAC, MP3, OGG, M4A), paste a YouTube link,
  **Listen** to what the desktop plays (PipeWire; stops by itself after the song), paste a chord
  sheet (ChordPro or chords above the words), or **Ask AI** for a song by title and artist
  (chords and structure only, never lyrics).
- **Own chord detection** in the Rust engine: tuning, chroma, beat tracking, key first, chord
  templates with a bar-aware Viterbi pass; tempo with half/double-time alternatives. No external
  programs.
- **Sheet:** a diagram for every chord, bar-by-bar chords or chords above the words, Easy (capo
  until only open chords are left), Capo and Transpose, Reduce chords, Main chords only, ½× / 2×
  tempo, ChordPro editor with live preview, Ask AI check of the detected chords and beginner tips.
- **Practice:** scrolling chord lane, big current chord, next chord with a beat countdown, beat
  dots and strumming pattern; speed 50 / 75 / 100 % with the pitch kept, A–B loop, keys.
- **Export** as PDF (A4 or Letter) and ChordPro.
- **Library** of every import with audio, analysis and practice state: search, favourites,
  tags, sort, rename, find the chords again, remove audio but keep the sheet, delete with Undo.
- Maprisma family: desktop colours and corners, light/dark/desktop appearance, app skins, 8
  languages, left-handed diagrams, note names (C D E, Do Re Mi, German H), F12 screenshots,
  remembered window size, bar icon for COSMIC, KDE Plasma and Hyprland.
- Packaging: `tools/install-local` (also `--stage`), `tools/build-release.py` (tarball with
  engine, core CLI, tray and applet, desktop entries, metainfo, icons) and
  `packaging/build-appimage.py`.
