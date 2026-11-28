# Maprisma Chords: timeline with a chords lane and a solo lane (0.2)

Uwe, 2026-11-28: "it would be good to see the chords in a horizontal timeline animation, one
[lane] for chords and one for solo. Take the stored Lotus Feet video as example."
Example song: the library entry "LOTUS FEET Guitar Lesson – John McLaughlin"
(YouTube c75nJXuiDCo, 7:57, key E minor, detection Em ↔ C, Bsus4), in
`~/.local/share/maprisma-chords/library/mx0hxd0o-e3oysy/` (copy it for tests, never modify it).

Same rules as 0.1: no external programs, own code + linked libraries, family rules, 8 languages,
reviews by whoever did not write the part until CLEAN.

## 1. Engine: melody / solo notes (Rust, `engine/src/analysis/melody.rs`)

Our own transcription of the lead line (single notes over the chords):
1. Predominant pitch per frame (hop ~10 ms at 22050 Hz): harmonic-sum salience over a
   log-frequency spectrum (E2–E6, 10-cent bins), pick the most salient f0 per frame with a
   Viterbi path over pitch (continuity), voicing decision (salience vs. accompaniment level,
   hysteresis). pYIN-like confidence.
2. Note segmentation: onsets (spectral flux + pitch jumps ≥ ~70 cents) and stable pitch → notes
   `{start, end, midi (int), cents (float offset), velocity 0–1, confidence}`; minimum length
   ~60 ms; bends/vibrato stay one note; ghost notes dropped by confidence.
3. Sections: where a voiced lead line dominates for ≥ 2 bars → `{start, end, kind: "solo"}`;
   the rest `"rhythm"`. Speech (a teacher talking) must not become solo notes: reject frames
   with speech-like spectra (formant/flat harmonic patterns, low periodicity at guitar range).
4. `analyse` reply gets `melody: {notes: […], sections: […]}` (additive). A new command
   `melody` re-runs only this step on the current track (for a later "find solo again").
Tests: synthetic plucked-string melodies (Karplus–Strong) over synthetic chords → notes
within ±1 semitone / ±40 ms; silence/noise/speech-like signals → no notes; vibrato → one note.
Measure on the Lotus Feet lesson audio and report (no ground truth: report counts, ranges,
sections, and listen-free plausibility checks such as notes in the E-minor scale).

## 2. Core: tab positions (Dart)

- `TabMapper.map(notes, {tuning = standard, capo = 0, maxFret = 15, beginner = true})` →
  `List<TabNote {start, end, string 0–5, fret, midi, confidence}>`: dynamic programming over
  playable positions minimising hand movement (fret span ≤ 4 within a phrase, prefer open
  strings and low positions in beginner mode, penalise string jumps); notes outside the range
  are dropped/flagged.
- Beginner simplification option: keep only notes ≥ an eighth at the song tempo, merge
  repeats, transpose with the sheet's transpose/capo (sounding pitch stays).
- `Melody` model in `AnalysisResult` (JSON round-trip, strict parsing, bounded counts).
- `ChordPro` export of solo tab as `{start_of_tab}…{end_of_tab}` blocks per solo section.

## 3. Window: the timeline (Flutter)

Practice gets a **Timeline** view (default) next to the current **Big chord** view:
- A horizontal timeline scrolling right→left under a fixed play line (30 % from the left),
  beat ticks and bar lines across both lanes, section labels (Intro / Verse / Solo …).
- **Chords lane:** blocks sized by duration, chord name + small diagram inside the block,
  the current block highlighted, the next one gently pulsing just before the change.
- **Solo lane:** six string lines (high e on top; left-handed setting mirrors nothing here
  but keeps the order), notes as rounded fret-number chips at their time, length bars for
  sustained notes, the note under the play line lights up; "No solo detected" when empty;
  solo sections shaded.
- Zoom (seconds visible: 4 / 8 / 16), follow-the-play-line, drag to scrub (seeks), A–B loop
  shown on both lanes, speed and ½×/2× apply.
- Reduced motion: no pulsing, scroll in steps per beat.
- Sheet page: the solo tab printed under the chord rows for solo sections; PDF too.

## 4. Steps and owners

1. Engine melody (Claude engine subagent) ‖ core TabMapper + Melody model (agy).
2. Window timeline (fresh Claude subagent) once the core API exists.
3. Reviews: agy reviews engine + window, a Claude subagent reviews agy's core; until CLEAN.
4. Off-screen screenshots with the Lotus Feet copy; install via Settings; push to the private repo.
