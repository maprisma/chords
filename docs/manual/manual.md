# Maprisma Chords: user manual

Maprisma Chords turns any song into a synced multi-instrument chord, solo and notation sheet and
lets you practise along with the recording. This manual walks through its pages: **Library**,
**Sheet**, **Practice**, **Tuner**, **Rhythm**, **Ask AI**, **Help** and **Settings**. The pictures show the dark look; the
[light look](#light-look) is at the end.

## Opening and closing

Start Maprisma Chords from the app menu or click its bar icon (COSMIC panel, KDE tray, Maprisma
Shell on Hyprland). The bar icon opens the window and closes it again. **Esc** closes the
innermost thing first (a menu, a dialog, the editor), goes back from a side page, and on the
Library closes the window. The window remembers its size.

The sidebar on the left switches pages; **Collapse** makes it narrow (a window narrower than
900 px shows the narrow rail by itself). **Tab** reaches every entry; Sheet and Practice wait
until a song is open, and their tooltip says so. Below it, **Light mode** / **Dark mode**
switches the look for this app (hold the button to follow the desktop again).

Keys (**Ctrl+?** shows them all in Help):

| Key | What it does |
|---|---|
| **Ctrl+1 … Ctrl+8** | Library, Sheet, Practice, Tuner, Rhythm, Ask AI, Help, Settings |
| **Ctrl+L**, **Ctrl+,**, **F1** | Library, Settings, Help |
| **Ctrl+O** | open an audio file or chord sheet |
| **Ctrl+V** | paste a YouTube link, an audio file's path or a chord sheet anywhere |
| **Ctrl+W** | hide the window (an import goes on) |
| **F12** | save a screenshot |

When an import ends while the window is hidden, a desktop notification says that the song is
ready, or why it failed.

## Library

![The Library with one song](images/dark-library.png)

Every song you bring in is kept here, ready to practise again. At the top are the ways in:

- **Open audio file…** (or **Ctrl+O**; *Choose a file* on an empty library) opens the
  desktop's file chooser, or **drop an audio file** on the window: WAV, FLAC, MP3, OGG or M4A.
  The audio is decoded and the chords, beats, tempo and key are found; then the Sheet opens.
  With **Keep a copy of dropped audio** on (Settings), the library keeps the file, so Practice
  and *Find the chords again* still work after you move or delete the original. If finding the
  chords fails or takes too long, the song stays in the library without chords, with **Find the
  chords again** right in the message.
- **Paste** (or Ctrl+V) a **YouTube link**: the audio is downloaded into the library and
  analysed. A link that is already in the library just opens. YouTube downloads are for
  personal practice and may stop working when YouTube changes something; then use Listen.
- **Listen** records what your desktop plays: press it, then start the song anywhere (for
  example in your browser). Silence before the song is ignored, and the recording stops by
  itself when the song is over (or press **Stop and find the chords**).
- **Paste chords…** opens the editor for a chord sheet you copied: ChordPro (`[G]` inside the
  words) or chords on their own line above the words, as on chord websites.
- **Ask AI for a song**: type title and artist (or dictate with the microphone button) and press
  **Ask AI**. The AI helper chosen in Settings › AI gives the chords and the song's structure,
  **never the lyrics**. Paste the words yourself if you want them on the sheet. The line under
  the field says where the title goes and whether it uses tokens. A chosen helper that is not
  available is never replaced by another one: the line says so and Ask AI sends nothing (only
  automatic picks a helper itself). **Enter** in this field only
  searches your library; it never sends anything to an AI. With Ask AI off, the field only
  imports links.

While a song is being downloaded, recorded or analysed, its progress shows with a **Cancel**
button.

**Your songs** lists everything in the library with its length, key, capo, style, categories and
whether the audio is kept. Search by title, artist or tag; the chips filter by favourites or by
where a song came from (YouTube, audio file, pasted, Ask AI, recorded); the sort button orders by
newest, title or last practised. Click a song to open its sheet. The star marks a favourite; the
**⋮** menu has Open sheet, Practice, Find the chords again, Open original video, Rename, Tags,
**Style…**, **Categories…**, Export PDF and ChordPro, **Export notes PDF…**, Remove audio, keep
sheet, and Delete (with **Undo** right after). The filter chips show only what your library
has. *Find the chords again* on a sheet you edited asks first: **Keep my sheet** (only the
timing, key and solos are new) or **Replace the sheet**. *Remove audio* cannot be undone, so it
asks first and says how much space it frees. The footer shows how many songs there are and how
much disk space they use.

**Artist, style and categories.** Three drop-downs above the list narrow it down: **Artist**,
**Style** and **Category**, each with *All* and the values your songs have, with how many songs
have each. They work together with the search and the chips, and Maprisma Chords remembers them
(a value no song has any more goes back to *All*).

- A **style** is one of the built-in ones (Rock, Pop, Jazz, Blues, Folk, Country, Latin,
  Classical, Metal, Reggae, Soul / R&B, Funk, Flamenco, Singer-songwriter, Gospel, Electronic,
  Hip-hop, World, Children’s songs, Other) or your own word, up to 40 characters. An audio file
  that has a genre tag gets its style when you import it ("Hard Rock" becomes Rock, "R&B" Soul /
  R&B, an unknown genre is kept as it is), and a song looked up with **Ask AI** gets the style
  the AI names. Change it any time with **⋮ › Style…** (or choose *None*).
- **Categories** are your own: campfire, wedding, to learn… A song can be in up to 20 of them.
  Tick them in **⋮ › Categories…**, where *New category…* makes a new one on the spot.
  **Category › Manage categories…** adds, renames, colours, reorders (up and down) and deletes
  them; deleting asks first and says how many songs lose the category (the songs stay).

**Group by** (None, Artist, Style or Category) puts the songs into cards, one per artist, style
or category, sorted by name (categories in your order) with *No artist / No style / No category*
last. A song in several categories is in each of their cards. Click a card's header to fold it
away; folded cards stay folded next time. A card with more than eight songs scrolls on its own,
so a big library stays easy to get through.

The styles and categories are stored in the library folder (each song's `entry.json`, and
`categories.json` for the category names and colours), in the same format as the Chords plugin
for Omarchy, so a library copied between the two keeps them.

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
  paste the words in. **Done** or **Esc** saves it; **Cancel** closes the editor without the
  changes; **Ctrl+Z** undoes typing.
- **Ask AI** › **Check the detected chords** suggests corrections with a reason; nothing changes
  until you press **Apply**. **Beginner tips and strumming** gives a strumming pattern and the
  chord changes worth practising.
- **Export PDF** saves a printable sheet (A4 or Letter, see Settings) and a ChordPro `.cho` file
  next to it in `~/Documents/Maprisma Chords`.
- **Export notes PDF…** (songs with detected notes) saves the notes of one instrument as sheet
  music: pick a detected instrument (Guitar, Guitar 1–3, Violin, Saxophone, Trumpet, Flute, Keys,
  Bass) or the **Lead line**. The staff has the clef of the Practice notation lane, the key
  signature, 4/4, bar lines and numbers, the chord names, the notes quantised to a 16th grid
  with ties, rests, beams, flags and accidentals per bar, and a tab staff under it for guitar and
  bass. Transpose and capo are applied as played (the header says so). The file is called
  `<title> – <instrument>.pdf` in `~/Documents/Maprisma Chords`; an existing file is never
  overwritten (the new one gets " (2)").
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
**Play / Pause**, **Chord on**, the half/double time choice, the **speed** and **Loop A–B**:

- **Speed**: **−** / **+** in 5 % steps from 50 % to 100 %, or the presets 50 %, 75 % and
  100 %; the pitch stays the same. The label shows the tempo you hear, for example
  "75 % · 72 BPM". With **Settings › Practice speed range** set to *40–120 % (wide)* the steps
  go from 40 % to 120 % and the presets are 40 %, 50 %, 75 %, 100 % and 120 %: slower for
  hard passages, faster to push yourself. Back on *50–100 % (normal)*, a faster or slower
  speed plays at the nearest end of the range; the song keeps its own speed for when you
  widen the range again.
- **Count-in** (the clock button, or Settings › Count-in; off by default): one bar is counted
  in big numbers before playing starts. Space or Play during the count stops it.
- **Loop A–B**: press it at the start of the part you want to repeat, **Set B** at its end;
  **Clear the loop** ends it. Or drag across the chords: in the Big chord view drag across the
  chord lane, in the Timeline hold **Shift** and drag across a lane. The loop snaps to whole
  chords.

Keys (a focused button or slider keeps Space and the arrows for itself):

| Key | What it does |
|---|---|
| **Space** | play / pause (stops a count-in) |
| **← / →** | chord back / on |
| **P / N** | previous / next phrase of the instrument shown |
| **[ / ]** (or **− / +**) | 5 % slower / faster |
| **L** | set A, then B, then clear the loop |
| **Shift+L** | clear the loop |
| **Home** or **R** | restart (from A when a loop is set) |

The tooltips of the transport buttons name their keys too.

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
| **Practice speed range** | 50–100 % (normal, the default) or 40–120 % (wide): the speeds Practice offers; the pitch stays the same |
| **Default speed** | where Practice starts for a song you haven't practised yet (the presets of the range) |
| **Count-in** | count one bar in before Practice plays (off by default) |
| **Paper size** | A4 or Letter for the PDF |
| **Maximum import length** | longest audio file, YouTube video or Listen recording to import (15, 30, 60 or 120 min; default 30 min) |
| **Keep a copy of dropped audio** | the library keeps dropped files; YouTube audio is always kept |

Further down, **AI**:

- **Ask AI** switches song look-ups, chord checks, tips and the practice coach on or off. Until
  you switch it yourself it is automatic: on as soon as an AI agent (Claude Code, Codex, Gemini,
  pi, …) is signed in or a model server (llama.cpp, LM Studio, Ollama) is running, off while
  none is. Off: every Ask AI button is greyed out and nothing is sent anywhere. While the first
  check after the start runs, the switch shows a spinner and *Checking available agents and model
  servers…* instead (an Ask clicked meanwhile waits for it and can be cancelled).
- **AI agent & LLM** picks which one answers (or follows Maprisma Settings › AI, shared by every
  Maprisma app); **Available agents & LLMs** lists what was found, with **Refresh**; a model
  server is listed with its address, e.g. *llama.cpp · gemma at 127.0.0.1:8080*. Automatic
  takes the first one ready in this order: AI agents, then llama.cpp / LM Studio, Ollama last.
- **Token hint**: the card at the top of the Ask AI page that says what a question costs. With
  an AI agent: *Uses the tokens of …*, every question counts against its plan limits or API
  tokens. With llama.cpp or LM Studio: *No API tokens with …*, as they use no API tokens of an
  online service. With Ollama there is no card. Close it with ✕ for this run, or press **Don't
  show again**; this switch brings it back.

Where a question goes is always shown, whatever the token hint says: pinned at the top of the
Ask AI page (it does not scroll away), under
the Library's Ask AI field and at the top of the sheet's **Ask AI** menu, *Your question goes to
…* names the helper (a model server with its address), followed by *… may pass your question on
to other services (for example a cloud model); Maprisma Chords cannot check this.* Chords makes
no promise that a question stays on this computer, whichever helper answers.

Nothing is ever sent to an AI without your click on **Ask** / **Ask AI** (or Enter in the Ask AI
page's question field).

**Your data** says where everything is kept:

- songs: `~/.local/share/maprisma-chords/library` (only you can read it);
- rhythms: `~/.local/share/maprisma-chords/rhythms` (only you can read it);
- settings: `~/.config/maprisma-chords`;
- exports: `~/Documents/Maprisma Chords`.

What Chords sends: a YouTube link you paste is fetched from YouTube; when you click **Search
YouTube** (or Retry / refresh) on the sheet of a song without audio, its title and artist are
searched on YouTube (Ask AI never does it by itself); a rhythm-pack link you type into Rhythm › Web Packs & Import is downloaded (HTTPS only,
public addresses only); with Ask AI on, your request goes to the AI helper you chose (named
with its address and the forwarding warning), and only when you press Ask. Nothing else.

## When something goes wrong

| Message | What to do |
|---|---|
| This audio format can't be read | convert it to WAV, FLAC, MP3, OGG or M4A, or use Listen |
| YouTube doesn't give out this video's audio | start the video in the browser and use **Listen** |
| The song is longer than your maximum import length | press **Open Settings** in the message and increase **Maximum import length** (up to 120 minutes) |
| The audio engine did not answer in time … the song stays in your library | press **Find the chords again** in the message (or in the song's ⋮ menu) |
| Ask AI is off | turn it on in Settings › AI, or sign in to an AI agent / start a model server |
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
