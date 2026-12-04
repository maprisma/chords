# Maprisma Chords

Turn any song into a synced multi-instrument chord, solo and notation sheet, and practise along with it.

- **Bring a song in** any way you like: drop an audio file (WAV, FLAC, MP3, OGG, M4A), a
  `.rhythm.json` preset or a YouTube link onto the window, press **Ctrl+O**, right-click to
  **Paste** (or press **Ctrl+V**), press **Listen** and play the song anywhere on your desktop
  (e.g. in the browser), paste a chord sheet (ChordPro or chords above the words, as on chord
  websites), or **Ask AI** for a song by title and artist.
- **Chords for guitar, piano & bass:** box diagrams for guitar, 2-octave keyboard diagrams for
  piano and 4-string bass diagrams (switchable live on both Sheet and Practice), with **Hear this
  chord** audible chord strum previews respecting capo, transpose, Open/Barre voicing and concert
  pitch, plus hands-free **Sheet Auto-scroll** (Slow / Medium / Fast). **Main chords only** folds
  away brief passing chords, **Easy** picks a capo so that only open chords are left (the song
  still sounds the same), **Capo** and **Transpose** by hand, **Reduce chords** plays Cmaj7 as C,
  Gsus4 as G, slash chords without the bass. ½× / 2× fixes a tempo heard at half or double speed,
  and per-song **Time Signatures** (`4/4`, `3/4`, `5/4`, `6/8`, `7/8`, …) keep bars aligned.
- **Multi-instrument Practice:** the recording plays with scrolling chord, beat, solo, notation,
  bass and drums lanes. Acoustic timbre detection separates solo lines by instrument (**Guitar**,
  **Guitar 1 / 2**, **Violin**, **Saxophone**, **Trumpet**, **Flute**, **Keys**, **Bass**), with
  instrument activity markers on the scrub bar, Prev/Next phrase jumps (`P` / `N`), and adaptive
  clef notation. Speed 50–100 % (or **40–120 %** in wide range, pitch kept), audible **Count-in**
  bar clicks, A–B loop, Space = play/pause, ← / → = chord back / on.
- **Instrument Tuner:** tune **Guitar**, **Violin**, **Bass** and **Ukulele** (Standard High-G and
  Low-G) — or any note across 28–1400 Hz in **Chromatic** mode — with an animated headstock,
  precision cents arc gauge, adjustable concert pitch (`A4 = 430–450 Hz`), live PipeWire
  microphone pitch detection, and plucked/bowed reference tones (`1`–`6`, `Space`, `R`).
- **Rhythm Practice & Sequencer:** practise grooves across 3/4, 4/4, 5/4, 6/8 and 7/8 with a
  circular Groove Wheel, strumming pendulum, 5-lane step sequencer (Strum, Kick, Snare, Hi-Hat,
  Click), 10 synthesized drum/percussion kits, Tap Tempo (`T`), Speed Trainer ramp, built-in &
  optional HTTPS web rhythm packs, song groove extraction, and `.rhythm.json` import/export.
- **Export** a printable PDF (A4 or Letter), instrument notes PDF, ChordPro file, and `.rhythm.json` presets.
- **Library:** every import is kept, with its audio and analysis, so a song opens again at once
  and offline. Search, favourites, tags, sort, rename, find the chords again, remove the audio
  but keep the sheet, delete with Undo. Filter and group by **artist, style and your own
  categories** (coloured, reorderable); each group is a card that folds away and scrolls on its
  own, so a big library stays easy to get through.

Settings: language (8), appearance (desktop / light / dark), corners, app skin, left-handed
diagrams, note names (C D E, Do Re Mi, German H), default practice speed, paper size, F12
screenshots. It is a [Maprisma](https://github.com/maprisma) app for COSMIC, KDE Plasma and
Hyprland, with a bar icon that opens and closes the window.

![Maprisma Chords: the sheet](docs/manual/images/dark-sheet.png)

The [user manual](docs/manual/manual.md) shows every page.

## No external programs

Maprisma Chords never runs ffmpeg, yt-dlp or any other program to do its work. Decoding,
resampling, chord and beat detection, the YouTube download, the desktop recording and the
slowed-down playback are its own code and Rust libraries linked into one binary,
`maprisma-chords-engine` (see [engine/README.md](engine/README.md) for its JSON-lines protocol).
The only system libraries it needs are ALSA (`libasound`) and PipeWire (`libpipewire-0.3`).
Ask AI is the one exception, and only on your click: it runs the AI agent you chose (see
[Ask AI](#ask-ai)).

## How the chords are found

The engine mixes the song to mono, makes a spectrum (FFT), estimates the tuning, and turns the
notes it hears into a 12-step "chroma" profile (treble and bass separately). A beat tracker
finds the tempo and the beats; the profile is averaged per beat. The key is found first
(Krumhansl–Schmuckler), then every beat is compared with chord templates (major, minor, 7, m7,
maj7, sus2, sus4, no chord), and a Viterbi pass picks the most likely chord sequence, with
changes preferred on bar lines so the chords don't flicker. On real recordings this gets most
chords right, not all of them: **Ask AI › Check the detected chords** can suggest corrections,
and the sheet can be edited by hand.

## YouTube

A pasted YouTube link is downloaded as audio (AAC, default limit 30 minutes — configurable up to
120 minutes in Settings) into the song's library folder and kept, so it works offline afterwards. This is meant for **personal practice**
with songs you are allowed to listen to; respect the rights of the people who made them.
YouTube changes how it hands out audio from time to time, and the download may then stop working
until Maprisma Chords is updated. **Listen** always works as a fallback: start the video in your
browser and Maprisma Chords records what the desktop plays (PipeWire), stopping by itself when
the song is over.

## Ask AI

Ask AI follows the AI helper chosen for all Maprisma apps in Maprisma Settings › AI until you
pick another one in Chords' own **Settings › AI** (an AI agent, or a model server: llama.cpp,
LM Studio or Ollama); the same page switches Ask AI on or off. Chords talks to the model servers
itself over loopback HTTP (127.0.0.1 ports 8080, 1234 and 11434, and only when every listener on
the port belongs to you or a system service), with exactly one request per question: an error
(also "503, still loading") ends the question, it is never sent again. **Chords makes no promise
about where a question ends up:** a listener on a loopback port can still pass it on (a proxy, or
Ollama forwarding to a cloud model), and an AI agent talks to its own provider. So every place
that sends a question (the Ask AI page, the Library's Ask AI button, the sheet's Ask AI menu)
names where it goes before you send it, e.g. "Your question goes to llama.cpp · gemma at
127.0.0.1:8080.", with a warning that is always shown (closing the token hint or switching it off
does not hide it): "… may pass your question on to other services (for example a cloud model);
Maprisma Chords cannot check this." The token hint only states what a question costs: an agent
uses its tokens or plan limits; llama.cpp and LM Studio use no API tokens of an online service.
What goes along from the open song is named as well (since 1.7.12): a coach question on the Ask
AI page lists the song details it carries ("Sent along from the open song: title, artist, key,
tempo, chords."), and only the listed fields of the song it was drawn for are sent (another song
opened meanwhile: nothing from either); Beginner tips and the chord check say that
they send the song's chords, key and tempo, never its title or artist.
On top of that, best effort and no promise, an Ollama **cloud model** (for example
`gpt-oss:120b-cloud`) is not used: it is listed as not ready, and right before every question to
an Ollama model Chords checks with Ollama (`/api/show`) that it describes a model of its own;
otherwise nothing is sent. pi and Hermes show their default model in their name only.
**Automatic** (and the order of every helper list) is the same everywhere: AI agents first, then
llama.cpp / LM Studio, Ollama last, so the helper the window shows is the one a
question goes to. A chosen helper (in Chords or
in Maprisma Settings) that is not available is never replaced by another one: Ask AI then says
"… is not available. Start it or choose another helper in Settings › AI." and sends nothing; only
automatic picks a helper by itself. A question goes only to the helper the window shows: when the
helpers changed since (an agent signed in, a model server stopped), nothing is sent and the window
says "The AI helper changed to …. Ask again to use it." It can look up a song by title and artist, check the detected chords, and give
beginner tips and a strumming pattern. **It returns chords and the song's structure only, never
lyrics.** If you want the words on your sheet, paste them yourself. Its answers are suggestions:
nothing changes until you apply them.

What Ask AI runs, only when you press Ask: the chosen agent's own command-line program (found on
`PATH`, or through `mise which` for a mise shim), started under `setsid` and `prlimit` (util-linux:
its own process group, so Cancel stops all of it, and a cap on the files it writes) in a fresh
private folder, with a minimal environment that holds only its own API key, no tools, and the
answer size and time bounded. Codex runs inside `bwrap` (bubblewrap), read-only, without shell or
web. A model server is asked directly over HTTP; Chords never starts or stops a server or a
service (also not `ollama.service`): one that is not running is "not available", or "Ollama is not
running". Looking for helpers reads
`PATH`, the agents' sign-in files and the loopback ports' owners (`sock_diag`), nothing else.

## Privacy and data

Chords keeps its files in these folders, readable by your user only (folders 0700, files 0600):

| What | Where |
|---|---|
| Settings | `~/.config/maprisma-chords/settings.json` |
| Song library (audio, analysis, sheet, practice state per song; deleted songs in `.trash`) | `~/.local/share/maprisma-chords/library/` |
| Rhythm presets you save, extract or import (`<id>.json`, deleted ones in `.trash`) | `~/.local/share/maprisma-chords/rhythms/` |
| PDF, ChordPro, notes PDF and rhythm (`.rhythm.json`) exports, each a new file (`name (2)…` when the name is taken) | `~/Documents/Maprisma Chords/` |
| F12 screenshots and notes | `~/Pictures/Maprisma Chords/` |

What leaves the computer: a YouTube link you paste is fetched from YouTube; when you click **Search
YouTube** (or Retry / refresh) on the sheet of a song without audio, its title and artist are
searched on YouTube (never by themselves: neither Ask AI nor opening a saved song searches
YouTube); a rhythm-pack link you
type into Rhythm › Web Packs & Import is downloaded (HTTPS only, public addresses only, 15 s and
512 KiB at most; the four starter packs are built in); and with Ask AI your request (title and
artist, the detected chords, or with a coach question the song details its notice lists) goes to
the AI helper you chose, shown with its address and the
forwarding warning before you send. Nothing else; no telemetry.

The Tuner uses the microphone only after you press **Listen (Mic)** (or Space) on the Tuner page,
and stops when you press **Stop listening**, leave the page or hide the window. The pitch is worked
out in memory; nothing is recorded or saved.

## Install

With [Maprisma Settings](https://github.com/maprisma/settings): **Install** on Maprisma Chords
(it also places the bar icon).

From the source, for your user only (no root):

```sh
tools/install-local            # FLUTTER=/path/to/flutter/bin if flutter is not in /mnt/Data/flutter
```

It builds the Flutter window, the core CLI, the engine and the bar icon, and installs
`~/.local/lib/maprisma-chords` (the bundle with `bin/maprisma-chords-engine` and
`bin/maprisma-chords-core`), links in `~/.local/bin` (`maprisma-chords`, `maprisma-chords-core`,
`maprisma-chords-tray`, `maprisma-chords-applet`), the desktop entry and icons, the COSMIC applet
entry and the tray's autostart (KDE Plasma, Hyprland).

Build needs: Flutter (with Dart), Rust (cargo), clang (bindgen for PipeWire), and the ALSA and
PipeWire headers (`alsa-lib`, `pipewire` / `libpipewire`), plus the GTK 3 development files
Flutter's Linux build uses. At run time: `libasound.so.2`, `libpipewire-0.3.so.0`, and PipeWire
with its ALSA plugin (`pipewire-alsa`) for playback.

`maprisma-chords [--page library|sheet|practice|tuner|rhythm|askAi|help|settings] [--song <id> | --last] [audio file, .rhythm.json or YouTube link]` opens the
window (a second start toggles it, opens the requested page/song, or imports what it was given).

### Release packages

`tools/build-release.py` builds `dist/maprisma-chords-<version>-x86_64.tar.gz` (+ `.sha256`) from
a clean copy of the committed files: the bundle with the engine, core CLI, tray and applet,
desktop entries, autostart entry, AppStream metainfo and icons.
`packaging/build-appimage.py` makes `dist/Maprisma-Chords-<version>-x86_64.AppImage` from it with
the pinned appimagetool 1.9.1 and runtime 20251108 in `~/Applications` (checked by SHA-256). The
AppImage is the window only; the bar icon comes with the installed version.

## Building and testing

```sh
(cd packages/maprisma_chords_core && dart test)
(cd flutter_app && flutter test)
(cd engine && cargo test)      # no audio device or network needed
(cd bar && cargo test)
tools/gen-translations         # translations/*.json → the core's catalogs
```

Layout: `flutter_app/` the window, `packages/maprisma_chords_core/` chord theory, ChordPro,
simplifier, guitar shapes, library, engine client, AI prompts and the CLI (pure Dart),
`engine/` the Rust audio engine, `bar/` the tray and COSMIC applet, `translations/` the 8
languages, `docs/plan.md` the plan.

## License

MIT, see [LICENSE](LICENSE). © 2026 Uwe Bruckhaus.
