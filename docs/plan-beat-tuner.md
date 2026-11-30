# Maprisma Chords: Beat Timeline Lane & Animated Instrument Tuner

## 1. Engine Protocol Additions (`engine/`)

All new commands follow the existing JSON-lines protocol (`{"id":N,"cmd":"..."}`). No external programs; linked crates only (`pipewire`, `cpal`, pure Rust DSP).

### Commands

| cmd | params | reply (`ok: true`) |
|---|---|---|
| `tuner_start` | optional `a4_hz` (number, default `440.0`, valid `415.0..=466.0`, else `bad_request`) | `{"rate": 48000, "a4_hz": 440.0}` |
| `tuner_stop` | – | `{"stopped": true \| false}` |
| `play_tone` | `hz` (number, `25.0..=2000.0`), optional `instrument` (`"guitar"` \| `"violin"` \| `"bass"`, default `"guitar"`), optional `duration` (seconds, default `2.2`, `0.2..=5.0`) | `{"hz": 82.41, "instrument": "guitar", "duration": 2.2}` |
| `stop_tone` | – | `{"stopped": true \| false}` |

### Rules & Edge Cases
- `tuner_start`: pauses song playback first (`PlayerMsg::PauseQuiet`). Returns `busy` if desktop capture (`capture_start`) is running or tuner is already active. Opens the default PipeWire microphone source (mono 48 kHz `F32LE`, **without** `STREAM_CAPTURE_SINK` so it listens to the microphone, not desktop monitor; node name `maprisma-chords-tuner`). Returns `no_audio_device` if PipeWire is unavailable.
- `tuner_stop`: stops mic capture cleanly; idempotent (`stopped: false` if not running).
- `play` / `capture_start`: while tuner is running, `capture_start` returns `busy`; `play` stops any active reference tone (or plays normally). `tuner_start` stops any active song playback.
- `play_tone`: works with or without a loaded track. Synthesizes realistic instrument-specific PCM:
  - `guitar`: Karplus–Strong plucked string (warm low-pass damping, smooth 5 ms attack + natural decay + 30 ms fade-out).
  - `violin`: rich harmonic bowed string (8-harmonic sawtooth-weighted additive synth with gentle 120 ms bow swell, subtle 5.5 Hz ±4 cent vibrato after 250 ms, smooth release).
  - `bass`: deep warm Karplus–Strong / harmonic blend (strong fundamental + 2nd harmonic, mellow damping).
  Calling `play_tone` while another tone is playing replaces it cleanly (no click/overlap). Calling `stop_tone` stops immediately.
- On `quit` or stdin EOF, both tuner capture and tone playback stop cleanly and join their threads.

### Events

| event | fields | when |
|---|---|---|
| `tuner` | `hz` (number or `null`), `midi` (int or `null`), `cents` (number or `null`, `-50..+50`), `clarity` (number `0..1`), `rms` (number `0..1`) | every ~45 ms while tuner is active |
| `tuner_stopped` | `reason` (`"source_ended"` \| `"error"`) | if the microphone stream ends unexpectedly |

### Pitch Detector (`engine/src/tuner.rs`)
- Pure-Rust YIN (de Cheveigné & Kawahara 2002) with cumulative mean normalized difference (CMND) and parabolic interpolation.
- Rolling ring buffer of 4096 mono samples at 48 kHz (~85.3 ms window): supports fundamental frequencies from **28 Hz** (5-string bass B0 = 30.87 Hz) up to **1400 Hz** (violin E5 = 659.25 Hz and higher).
- Silence gate (`rms < 0.002`) and clarity gate (`clarity < 0.72` / CMND min > 0.28) report `hz: null, midi: null, cents: null`.
- `midi` and `cents` computed relative to `a4_hz`: `midi_float = 69.0 + 12.0 * (hz / a4_hz).log2()`, `midi = midi_float.round() as i32`, `cents = ((midi_float - midi as f64) * 100.0).clamp(-50.0, 50.0)` rounded to 1 decimal.

## 2. Dart Core (`packages/maprisma_chords_core/`)

- `lib/src/tuner.dart`:
  - `enum TunerInstrument { guitar, violin, bass }`
  - `class TunerString { final int number; final int midi; final String name; final int octave; }` (string 1 = highest, or lowest-to-highest indexed clearly — store lowest-to-highest in preset with `stringNumber` 6..1 for guitar, 4..1 for violin/bass, 5..1 for 5-string bass).
  - `class TuningPreset { final String id; final TunerInstrument instrument; final String name; final List<int> midiNotes; }`
    - Guitar: `guitar_standard` (E2 A2 D3 G3 B3 E4), `guitar_drop_d` (D2 A2 D3 G3 B3 E4), `guitar_eb` (Eb2 Ab2 Db3 Gb3 Bb3 Eb4), `guitar_open_g` (D2 G2 D3 G3 B3 D4), `guitar_dadgad` (D2 A2 D3 G3 A3 D4).
    - Violin: `violin_standard` (G3 D4 A4 E5), `violin_cross_a` (A3 E4 A4 E5), `violin_gdad` (G3 D4 A4 D5).
    - Bass: `bass_standard_4` (E1 A1 D2 G2), `bass_drop_d_4` (D1 A1 D2 G2), `bass_eb_4` (Eb1 Ab1 Db2 Gb2), `bass_standard_5` (B0 E1 A1 D2 G2).
  - Pure math helpers: `midiToHz(int midi, {double a4Hz = 440.0})`, `hzToMidiFloat(double hz, {double a4Hz = 440.0})`, `centsBetween(double hz, double targetHz)`, `matchPresetString(double hz, TuningPreset preset, {double a4Hz = 440.0})`, `formatMidiNote(int midi, NoteNames names)`.
- `lib/src/engine.dart`:
  - `TunerEvent({this.hz, this.midi, this.cents, required this.clarity, required this.rms})`
  - `TunerStoppedEvent(this.reason)`
  - `EngineBackend` methods: `tunerStart({double a4Hz = 440.0})`, `tunerStop()`, `playTone({required double hz, String instrument = 'guitar', double duration = 2.2})`, `stopTone()`.
  - Implemented in `EngineClient` and `FakeEngine`.
- `lib/src/song.dart`:
  - `downbeatPhase(List<double> beats, List<double> downbeats, {int beatsPerBar = 4})` helper so Beat timeline aligns Beat 1 to real detected downbeats.

## 3. Flutter UI (`flutter_app/`)

### A. Optional Beat Timeline Lane (`beat_lane.dart`, `timeline_view.dart`, `model.dart`, `settings_store.dart`, `settings_page.dart`)
- Setting `timeline_beat` (`bool`, default `false` — optional!).
- Toggleable in Practice Timelines dock (`dock-lane-beat`), lane card header, and Settings › Practice.
- `BeatLanePainter` (`CustomPainter`, `super(repaint: clock)`):
  - Aligns Beat 1 using `downbeatPhase`.
  - Draws bar numbers (`Bar 1`, `Bar 2`, ...), glowing Beat 1 downbeat diamonds/pillars, Beats 2/3/4 circular pulse markers with beat numbers, subtle `&` off-beat midpoint markers, and a play-line beat bloom ring when a beat crosses 30% (disabled under reduced motion).
  - Compact built-in legend at the bottom of the lane explaining what a beat is: `1 Bar start (strong) · 2 3 4 Beat · & Off-beat`.
- Beat card header includes live BPM badge, live beat counter pill (`1 / 4` .. `4 / 4`), and a `?` info button/tooltip explaining in plain beginner-friendly language: `"A beat is the steady pulse you tap your foot to. Beat 1 marks the start of each bar."`

### B. Animated Instrument Tuner Category Page (`tuner_painter.dart`, `tuner_page.dart`, `home.dart`, `model.dart`, `settings_store.dart`)
- New sidebar category `Section.tuner` (`Tuner` / DE `Stimmen`), icon `Icons.tune_outlined` / `Icons.tune`, always enabled (no song required), `--page tuner`.
- Persisted settings: `tuner_instrument` (`'guitar'|'violin'|'bass'`, default `'guitar'`), `tuner_a4_hz` (`int`, default `440`, `430..450`).
- Instrument selector (Guitar / Violin / Bass), tuning preset selector, A4 reference control (`432 / 440 / 442 Hz` + fine `−`/`+`), Listen (Mic) button, Auto/Manual string lock, Play Reference / Repeat toggle, keyboard shortcuts (`1`–`6` strings, `Space` mic toggle, `R` play reference tone).
- Bespoke animated `CustomPainter` stage for each instrument:
  - **Guitar**: 3D-shaded 3+3 headstock, nut, 6 progressive strings, 6 interactive animated pegs that visually turn toward Tighten/Loosen with directional arcs.
  - **Violin**: Carved spiral scroll, curved ebony pegbox, 4 tapered wooden pegs (2+2), fine-tuner tailpiece hint, 4 shimmering bowed strings with bow-contact halo.
  - **Bass**: Asymmetric 4-in-line (or 4+1 for 5-string) headstock with cloverleaf metal keys, thick coiled bass strings with wide-amplitude standing waves.
- Physics-driven vibrating string waves + glowing radial harmonic nodes when locked in tune (`±4 cents`), smooth spring-damped cents arc gauge (`−50¢ .. +50¢`), per-string `Tuned ✓` checkmarks.
- Respects `MediaQuery.disableAnimationsOf(context)` and `FLUTTER_TEST` so animations are accessible and tests never hang.

## 4. Cooperation & Reviews
- **Engine (`engine/`)**: Claude CLI implements & runs `cargo test` + `cargo clippy`; Antigravity reviews.
- **Core (`packages/maprisma_chords_core/`)**: Antigravity implements & runs `dart test`; Claude reviews.
- **Flutter UI & Translations (`flutter_app/`, `translations/`)**: Antigravity + subagent implement & run `flutter test`; Claude reviews.
- Fix all review findings until CLEAN, then run all full suites.
