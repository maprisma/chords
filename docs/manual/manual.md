# Maprisma Chords: user manual

Maprisma Chords turns any song into a synced multi-instrument chord, solo and notation sheet and
lets you practise along with the recording. This manual walks through its four pages: **Library**,
**Sheet**, **Practice** and **Settings**. The pictures show the dark look; the
[light look](#light-look) is at the end.

## Opening and closing

Start Maprisma Chords from the app menu or click its bar icon (COSMIC panel, KDE tray, Maprisma
Shell on Hyprland). The bar icon opens the window and closes it again. **Esc** closes the
innermost thing first (a menu, a dialog, the editor), goes back from a side page, and on the
Library closes the window. The window remembers its size.

The sidebar on the left switches pages; **Collapse** makes it narrow. Below it, **Light mode** /
**Dark mode** switches the look for this app (hold the button to follow the desktop again).
Keys: **Ctrl+L** Library, **Ctrl+,** Settings, **Ctrl+V** pastes a YouTube link or a chord sheet
anywhere, **F12** saves a screenshot.

## Library

![The Library with one song](images/dark-library.png)

Every song you bring in is kept here, ready to practise again. At the top are the ways in:

- **Drop an audio file** on the window: WAV, FLAC, MP3, OGG or M4A. The audio is decoded and
  the chords, beats, tempo and key are found; then the Sheet opens. With **Keep a copy of
  dropped audio in the library** on, the library keeps the file, so Practice and *Find the
  chords again* still work after you move or delete the original.
- **Paste** (or Ctrl+V) a **YouTube link**: the audio is downloaded into the library and
  analysed. A link that is already in the library just opens. YouTube downloads are for
  personal practice and may stop working when YouTube changes something; then use Listen.
- **Listen** records what your desktop plays: press it, then start the song anywhere (for
  example in your browser). Silence before the song is ignored, and the recording stops by
  itself when the song is over (or press **Stop and find the chords**).
- **Paste chords…** opens the editor for a chord sheet you copied: ChordPro (`[G]` inside the
  words) or chords on their own line above the words, as on chord websites.
- **Ask AI for a song**: type title and artist (or dictate with the microphone button). The AI
  helper chosen in Maprisma Settings › AI gives the chords and the song's structure, **never
  the lyrics**. Paste the words yourself if you want them on the sheet.

While a song is being downloaded, recorded or analysed, its progress shows with a **Cancel**
button.

**Your songs** lists everything in the library with its length, key, capo and whether the audio
is kept. Search by title, artist or tag; the chips filter by favourites or by where a song came
from (YouTube, audio file, pasted, Ask AI, recorded); the sort button orders by newest, title or
last practised. Click a song to open its sheet. The star marks a favourite; the **⋮** menu has
Open sheet, Practice, Open in the editor, Rename, Tags, Find the chords again, Export PDF and
ChordPro, Remove audio, keep sheet, and Delete (with **Undo** right after). The footer shows how
many songs there are and how much disk space they use.

## Sheet

![The sheet of a song](images/dark-sheet.png)

The Sheet shows the song the easy way: a diagram for every chord in the song (finger numbers in
the dots, ✕ = don't play the string, ○ = open string, a bar for a barre), then the chords bar by
bar, or above the words when the sheet has lyrics. The line under the title shows the key and
the tempo.

The toolbar changes how the sheet is played, not the recording:

| Control | What it does |
|---|---|
| **Easy** | picks the capo so that only easy open chords are left; the song sounds the same |
| **Capo − / +** | capo on a fret: the shapes go down, the song sounds the same |
| **Transpose − / +** | moves the whole song up or down: it sounds higher or lower |
| **Reduce chords** | plays Cmaj7 as C, Gsus4 as G, Em7 as Em, and drops the bass of slash chords |
| **Main chords only** | leaves out chords the detection heard only briefly; they fold into the song's main chords |
| **½× · 1× · 2×** | half time / as detected / double time, when the beat was heard at the wrong speed |

Above the toolbar:

- **Edit** opens the song as ChordPro text with a live preview (`{title: …}`, `[G]` chords in
  the words, `{start_of_chorus}` … `{end_of_chorus}`). Fix a chord the detection got wrong, or
  paste the words in. **Done** saves it.
- **Ask AI** › **Check the detected chords** suggests corrections with a reason; nothing changes
  until you press **Apply**. **Beginner tips and strumming** gives a strumming pattern and the
  chord changes worth practising.
- **Export PDF** saves a printable sheet (A4 or Letter, see Settings) and a ChordPro `.cho` file
  next to it in `~/Documents/Maprisma Chords`.
- **Practice** goes to the Practice page.

## Practice

![Practice: the current chord, the next one and the beat](images/dark-practice.png)

Practice plays the recording and shows what to play:

- the **chord lane** at the top scrolls past the play line, each block as long as the chord;
- the **current chord** as a big diagram in the middle;
- **Next**: the coming chord, with how many beats are left until the change;
- the **beat dots** of the bar (the first beat is the big one) and the **strumming pattern**
  (↓ down, ↑ up, – miss) under it.

At the bottom are the time line (click or drag to jump), **Restart**, **Chord back**,
**Play / Pause**, **Chord on**, the half/double time choice, the **speed** (50 %, 75 %, 100 %;
slower keeps the pitch) and **Loop A–B**: press it at the start of the part you want to repeat,
**Set B** at its end; **Clear the loop** ends it. Keys: **Space** play/pause, **← / →** chord
back / on.

A song without audio (pasted or from Ask AI) plays its chords to a clock at the song's tempo.
When the sheet is transposed, the recording still sounds in its own key, and Practice says so.

## Settings

![Settings](images/dark-settings.png)

| Setting | Choices |
|---|---|
| **Language** | the system's, or English, Deutsch, Français, Español, Italiano, Português, Nederlands, Polski |
| **Appearance** | follow the desktop, light or dark; light and dark keep the desktop's accent colour and corners |
| **Corners** | like the desktop, slightly rounded, rounded or square |
| **App skin** | a visual accent for cards and borders; *Native* keeps your desktop theme untouched |
| **F12 saves a screenshot** | a picture of the window goes to `~/Pictures/Maprisma Chords`, with an optional note about what is wrong |
| **Left-handed diagrams** | the strings mirrored, the low E string on the right (the preview shows C, F and Bm) |
| **Note names** | C D E F G A B, Do Re Mi Fa Sol La Si, or C D E F G A H (German) |
| **Default speed** | where Practice starts for a song you haven't practised yet |
| **Paper size** | A4 or Letter for the PDF |
| **Maximum import length** | longest audio file, YouTube video or Listen recording to import (15, 30, 60 or 120 min; default 30 min) |
| **Keep a copy of dropped audio** | the library keeps dropped files; YouTube audio is always kept |

Further down, **AI** shows the AI helper chosen in Maprisma Settings › AI (shared by every
Maprisma app), and **Your data** says where everything is kept:

- songs: `~/.local/share/maprisma-chords/library` (only you can read it);
- settings: `~/.config/maprisma-chords`;
- exports: `~/Documents/Maprisma Chords`.

What leaves this PC: a YouTube link you paste is fetched from YouTube; with Ask AI, your request
goes to the AI helper you chose in Maprisma Settings. Nothing else.

## When something goes wrong

| Message | What to do |
|---|---|
| This audio format can't be read | convert it to WAV, FLAC, MP3, OGG or M4A, or use Listen |
| YouTube doesn't give out this video's audio | start the video in the browser and use **Listen** |
| The song is longer than your maximum import length | increase **Maximum import length** in Settings (up to 120 minutes) |
| No sound device was found | check that PipeWire (with `pipewire-alsa`) is running |
| Hardly anything was recorded | start the song first, then press Listen, and check the volume |
| The audio engine is not installed | reinstall Maprisma Chords in Maprisma Settings |

The detection gets most chords of a clear guitar or band recording right, not all. Use
**Main chords only**, **Ask AI › Check the detected chords**, or **Edit** to fix the rest.

## Light look

The same pages with **Appearance: Light**.

![Library, light](images/light-library.png)

![Sheet, light](images/light-sheet.png)

![Practice, light](images/light-practice.png)

![Settings, light](images/light-settings.png)
