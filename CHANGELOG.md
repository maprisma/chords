# Changelog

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
