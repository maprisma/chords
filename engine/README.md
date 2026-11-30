# maprisma-chords-engine

Audio engine of Maprisma Chords. A long-running child process of the window. It speaks
JSON lines on stdin and stdout, decodes audio files, fetches YouTube audio, records what the
desktop plays ("Listen"), finds chords, beats, tempo and key, and plays the song with
slow-down (pitch kept) and an A–B loop. For the tuner it reads the pitch from the
microphone and plays synthesized reference tones (guitar, violin, bass).

No external programs are used. Everything is Rust crates linked into the binary. The
system libraries are `libasound`, `libpipewire-0.3` and `libc`.

| Area | Crate | Notes |
|---|---|---|
| Decoding | `symphonia` 0.6 (`all-codecs`, `all-formats`) | wav, flac, mp3, ogg/vorbis, mp4/m4a AAC (also aiff, caf, mkv, alac) |
| Resampling | `rubato` 5 (`Fft`) | to 22050 Hz mono for analysis; to the device rate if needed |
| FFT | `rustfft` 6 | |
| Playback | `cpal` 0.18 (ALSA) | PipeWire through its ALSA plugin (`pipewire-alsa`), which is the default device |
| Listen (capture) | `pipewire` 0.10 (libpipewire) | monitor of the default sink |
| Tuner | `pipewire` 0.10 (microphone), `rustfft` (YIN), `cpal` (reference tones) | own code: `src/tuner.rs`, `src/tone.rs` |
| YouTube | `reqwest` 0.12 (`rustls`, webpki roots) + `tokio` | our own minimal Innertube client, see *YouTube* |
| JSON | `serde`, `serde_json` | |
| Process | `libc` | `prctl(PR_SET_PDEATHSIG)` |

## Build and test

```sh
cargo build --release          # target/release/maprisma-chords-engine
cargo test                     # no audio device, no network
cargo test -- --ignored        # adds the real YouTube download test (network)
cargo clippy --all-targets
```

Build needs the ALSA and PipeWire headers (`alsa-lib`, `libpipewire`) and clang
(bindgen for the PipeWire bindings). Runtime needs `libasound.so.2` and
`libpipewire-0.3.so.0`.

`maprisma-chords-engine --version` prints the version and exits.

## Process rules

- Exits on stdin EOF, on `quit`, and when the parent dies (`PR_SET_PDEATHSIG` = `SIGTERM`;
  checked again right after setting it). A broken stdout pipe also ends the process.
  On EOF, `quit` and a broken pipe, half-written temporary files are removed first.
  On EOF and `quit` the tuner's microphone stream, the reference-tone output and the
  rhythm output are closed and their threads joined first (`quit` answers after that).
- Job threads (load/analyse) are panic-guarded: a panic answers `internal` and frees the
  job slot. `cancel` and the job's final commit are atomic: once `cancel` answered
  `cancelled: true`, the job answers `cancelled` (also when it fails afterwards, e.g.
  `nothing_captured` or `io`) and never replaces the track.
- A request line may be at most 2 MiB; longer lines are skipped and answered with
  `{"id":null,"ok":false,"error":{"code":"bad_request",…}}`.
- The stdin loop never blocks. `load` and `analyse` run on a job thread (one job at a time),
  playback commands go to the player thread, which owns the audio stream and answers them.
  `play_tone` / `stop_tone` go to the tone thread the same way, the `rhythm_*` commands to
  the rhythm thread. Only `tuner_stop`, `rhythm_start` while the tuner runs (and `quit`)
  wait briefly, until the microphone stream is closed.
- Replies may arrive out of order (a `seek` reply can come before an earlier `load` reply).
  Match them by `id`.

## Protocol

Requests: `{"id":N,"cmd":"…", …params}`. `id` must be a number (a string is also accepted)
and is echoed back unchanged.

Replies: `{"id":N,"ok":true, …fields}` or
`{"id":N,"ok":false,"error":{"code":"…","message":"…"}}`.

Events (no id): `{"event":"…", …fields}`.

### Commands

| cmd | params | reply fields (`ok:true`) |
|---|---|---|
| `hello` | – | `version` (string), `formats` (`["wav","flac","mp3","ogg","oga","m4a","mp4","aac"]`), `youtube` (`true`) |
| `load` | `path` (local file) **or** `url` (YouTube link) + `dest_dir` (absolute path, required with `url`) | `duration` (s), `sample_rate` (original Hz), `channels` (1 or 2), `audio_path` (absolute), `title` (only when known), `genre` (local files only, and only when the file has a genre tag: trimmed, control characters dropped, at most 80 characters; the window maps it to a Library style), `reused` (YouTube only: `true` when `dest_dir/audio.m4a` already existed and nothing was downloaded) |
| `analyse` (also `analyze`) | – (current track) | see *Analysis result*; cached per track, a second call answers at once (but `busy` while a load runs) |
| `melody` | optional `beats` (s[]), `key` (`{root, mode}`) | `notes`, `sections` (see *Melody*): re-runs only the melody step (uses the given `beats`/`key` or the cached ones when `analyse` ran) and updates the cached analysis; progress stage `melody`; `busy` / `no_track` like `analyse` |
| `band` | optional `beats` (s[]), `chords`, `sections`, `tuning_cents` | `is_band`, `instruments`, `bass`, `drums` (see *Band*): re-runs only the band/instrument separation step (uses the given `beats` or the cached ones) and updates the cached analysis; progress stage `band`; `busy` / `no_track` like `analyse` |
| `play` | – | `position` (s). From the end it restarts at 0 (or at loop A). `busy` while a capture runs. Stops a playing reference tone and the rhythm |
| `pause` | – | `position` (s) |
| `seek` | `position` (s, clamped to 0…duration) | `position` (s) |
| `speed` | `factor` 0.4…1.2 (40–120 %) | `factor`. Works without a track (kept for the next one) |
| `loop` | `a`, `b` (s, `b > a`) to set; both missing or `null` to clear | `loop`: `{"a":…, "b":…}` or `null`. Setting a loop jumps to `a` when the position is outside A–B |
| `cancel` | – | `cancelled`: `true` when a load/analyse/melody/band was running, or a `capture_stop` was saving. The cancelled request then answers with error `cancelled` (a cancelled `capture_stop` leaves no `audio.wav`) |
| `capture_start` | `dest_dir` (absolute, required), `max_seconds` (default 1800, max 7200), `stop_on_silence` (bool, default `true`) | `rate`, `channels` of the recording (PipeWire delivers 48000 / 2). Pauses our own playback first (song, tone, rhythm). `busy` while the tuner runs |
| `capture_stop` | – | saves `dest_dir/audio.wav` and loads it as the current track: same fields as `load` (`duration`, `sample_rate`, `channels`, `audio_path`) plus `source: "capture"`. Saving holds the job slot; a `cancel` meanwhile answers it with `cancelled`, and `audio.wav` appears only when the save is committed |
| `capture_cancel` | – | `cancelled: true`; nothing is saved |
| `tuner_start` | optional `a4_hz` (415…466, default 440) | `rate` (48000), `a4_hz`. Pauses the song and stops the rhythm, opens the default microphone, then sends `tuner` events. `busy` while a capture or the tuner runs; `no_audio_device` without PipeWire |
| `tuner_stop` | – | `stopped`: `true` if the tuner ran (the microphone is closed when this answers), `false` otherwise |
| `play_tone` | `hz` (25…2000, required), optional `instrument` (`"guitar"` \| `"violin"` \| `"bass"`, default `"guitar"`), `duration` (s, 0.2…5, default 2.2) | `hz`, `instrument`, `duration`. Works with or without a track and while the tuner runs; replaces a playing tone (10 ms fade). `busy` while a capture runs; `no_audio_device` without an output |
| `stop_tone` | – | `stopped`: `true` if a tone was playing (it fades out in 10 ms), `false` otherwise |
| `rhythm_start` | `bpm` (30…240), `beats_per_bar` (2…12), `subdivision` (steps per beat, 1…4), `steps` (1…192 × `{strum, kick, snare, hat, click, accent?, hat_open?}`), optional `beat_unit` (4 \| 8, default 4), `swing` (0…0.5, default 0), `count_in_bars` (0…2, default 0), `mutes`, `volumes`, `chord_freqs`, `kit`, `ramp` (see *Rhythm trainer*) | `bpm`, `total_steps`. Starts (or restarts) the sequencer at bar 1 after the count-in, then sends `rhythm_tick` events. Pauses the song, stops a reference tone and the tuner. `busy` while a capture runs; `no_audio_device` without an output |
| `rhythm_update` | any subset of the `rhythm_start` fields; `"ramp": null` clears the ramp | `updated`: `true` when the rhythm runs (changed live: the bar, beat and progress of the current step are kept), `false` when it is stopped (also when its output just failed: then `rhythm_stopped` is sent first and the output is not reopened) |
| `rhythm_stop` | – | `stopped`: `true` if the rhythm was running (it fades out in 10 ms), `false` otherwise |
| `rhythm_preview_hit` | `kind` (`kick` \| `snare` \| `hat` \| `hat_open` \| `click_accent` \| `click` \| `click_sub` \| `strum_d` \| `strum_u` \| `strum_x`), optional `velocity` (0…1, default 1), `chord_freqs`, `kit` | `played: true`. One hit on the rhythm output, with or without a running rhythm, in the given (then current) kit. `busy` while a capture runs |
| `quit` | – | `{}`, then the process exits |

The `beats`, `chords` and `sections` lists of `melody` / `band` hold at most 40 000 entries
each (a 120-minute track at 240 BPM has 28 800 beats); more is `bad_request`.

`load` replaces the current track only when it succeeds; playback of the old track stops.
For YouTube the audio is saved as `dest_dir/audio.m4a` and reused offline on the next load
of the same folder (only when it is a regular, non-empty file, never a symlink).
`load` of a local file never copies the file (the Library does that). `path` must be a regular
file (a symlink to one is fine); a FIFO, device or directory is refused at once with `io`
(opened non-blocking, so a named pipe can never block the job thread).

**File safety** (downloads and recordings): `dest_dir` must be a real directory, not a
symlink (created with mode 0700 when missing). Files are written to a fresh temporary file
next to the target (`.<name>.<pid>.<ns>.part`, `O_CREAT|O_EXCL|O_NOFOLLOW`, mode 0600) and
renamed over the target, so a symlink at the target is replaced, never followed. Temporary
files are removed on errors, `cancel`, `quit` and stdin EOF.

### Events

| event | fields | when |
|---|---|---|
| `progress` | `stage` (`download` \| `decode` \| `analyse` \| `melody` \| `band`), `fraction` (0…1, never lower than the stage's previous event) | during `load` / `analyse` / `melody` / `band`: on every 1 % step, and at least every 250 ms while a stage reports |
| `position` | `t` (s, 3 decimals), `playing` (bool) | every ~30 ms while playing, and after `play`, `pause`, `seek` and at the end |
| `ended` | – | playback reached the end (no loop); a `position` with `playing:false` comes first |
| `playback_error` | `error`: `{code:"no_audio_device", message}` | the audio stream failed while playing (device gone); playback stopped |
| `capture` | `seconds` (recorded so far), `level_rms` (0…1), `silent` (bool, RMS < 0.001 = −60 dBFS) | every 200 ms (≈5/s) while recording |
| `capture_stopped` | `reason` (`max_seconds` \| `silence` \| `source_ended`), `seconds` | the recording stopped by itself; send `capture_stop` to save and load it (or `capture_cancel`) |
| `tuner` | `hz` (2 decimals or `null`), `midi` (int or `null`), `cents` (−50…+50, 1 decimal, or `null`), `clarity` (0…1, 3 decimals), `rms` (0…1, 3 decimals) | every 45 ms of microphone audio (≈22/s) while the tuner runs; `hz`/`midi`/`cents` are `null` for silence or an unclear pitch |
| `tuner_stopped` | `reason` (`source_ended` \| `error`) | the microphone stream ended by itself (not after `tuner_stop`); the tuner is free again |
| `rhythm_tick` | `playing` (bool), `counting_in` (bool), `bar` (1-based; 0 while counting in), `beat` (1-based; within the count-in bar while counting in), `step` (0-based step of the whole pattern, `0…total_steps - 1` across all of its bars; while counting in, the step within the count-in bar), `step_progress` (0…1, 3 decimals), `bpm` (1 decimal; follows the ramp) | on every step and at least every 25 ms while the rhythm runs; one last tick with `playing: false` after it stopped |
| `rhythm_stopped` | `reason` (`audio_error`) | the rhythm output failed while playing (device gone); the rhythm stopped. Not sent after `rhythm_stop`, `play`, `tuner_start` or `capture_start` |

### Analysis result

```json
{"id":3,"ok":true,
 "key":{"root":"G","mode":"major","confidence":0.82},
 "tempo_bpm":120.0,
 "tempo_alternatives":[60.0,240.0],
 "time_signature":"4/4",
 "beats":[0.51,1.01,…],
 "downbeats":[0.51,2.51,…],
 "chords":[{"start":0.0,"end":2.01,"label":"G","confidence":0.97},…],
 "tuning_cents":-1.0,
 "melody":{"notes":[{"start":20.31,"end":20.55,"midi":64,"cents":-3.0,"velocity":0.82,"confidence":0.74},…],
           "sections":[{"start":0.0,"end":20.1,"kind":"rhythm"},{"start":20.1,"end":27.4,"kind":"solo"},…]},
 "band":{"is_band":true,"instruments":["chords","solo","bass","drums"],
         "bass":[{"start":0.51,"end":1.01,"midi":40,"velocity":0.8,"confidence":0.75},…],
         "drums":[{"time":0.51,"kind":"kick","velocity":0.88},…]}}
```

- `key` is `null` for silence. `root` is spelled the usual way for the key (`F#`, `Bb`,
  `C#` minor, `Eb` minor …), `mode` is `major` or `minor`, `confidence` 0…1 (Pearson r).
- `label`: root + `""` (major), `m`, `7`, `m7`, `maj7`, `sus2`, `sus4`, or `N` (no chord).
  Roots use flats in flat keys (F, Bb, Eb, Ab, Db major; D, G, C, F, Bb, Eb minor), sharps
  otherwise. Chords cover the whole track from 0 to `duration` without gaps.
- `confidence` of a chord is the mean posterior of its beats (0…1).
- `tempo_alternatives`: half and double tempo (only values within 40…240 BPM). Slow strummed
  songs are often tracked at double tempo (Knockin' on Heaven's Door: 139.8 instead of ~70);
  the window can offer "half time".
- `time_signature`: the detected metre, `"4/4"`, `"3/4"`, `"2/4"`, `"5/4"`, `"6/8"`,
  `"7/8"` (7 beats at ≥ 140 BPM, else `"7/4"`); see *Metre* below. For `x/8` the beats
  are eighth notes.
- `downbeats` is every `beats_per_bar`-th beat of the time signature; the phase is where chord
  changes happen most (weighted by the length of the chord they start and the tonic) plus
  the kick / low-band accent when the track has drums.
- `tuning_cents` is the estimated offset of the recording from A4 = 440 Hz (−50…+50).
- `melody`: see *Melody* below.
- `band`: see *Band & instruments* below.
- All times are seconds with 3 decimals.

### Errors

| code | meaning |
|---|---|
| `unsupported_format` | not audio / codec or container not supported / nothing decodable / sample rate outside 8000…384000 Hz |
| `youtube_unavailable` | video private, deleted, live, no m4a stream, or YouTube cut the download (see below) |
| `network` | connection, timeout, HTTP error |
| `too_long` | longer than `max_seconds` (default 30 minutes, up to 120 minutes), or a YouTube download over 250 MB |
| `no_audio_device` | no output device / stream could not be opened or started (`play`, `play_tone`, `rhythm_start`, `rhythm_preview_hit`); for `capture_start` / `tuner_start`: PipeWire not running or no capture stream |
| `cancelled` | the job was cancelled |
| `bad_request` | invalid JSON, missing/wrong parameter, `http://` or non-YouTube URL, line too long |
| `unknown_cmd` | unknown `cmd` |
| `no_track` | `analyse`, `melody`, `band`, `play`, `pause`, `seek`, `loop` before a successful `load` |
| `busy` | `load`/`analyse`/`melody`/`band` while another job is running (send `cancel` first); `capture_start` while recording or tuning; `play` / `play_tone` / `rhythm_start` / `rhythm_preview_hit` while recording; `tuner_start` while recording or tuning |
| `not_capturing` | `capture_stop` / `capture_cancel` without a running capture |
| `nothing_captured` | `capture_stop` but the desktop played no sound (all silent) |
| `io` | file not found / not readable / cannot write `dest_dir` |
| `internal` | unexpected internal failure |

## YouTube

Accepted links (HTTPS only): `youtube.com/watch?v=ID`, `m.` and `music.youtube.com/watch?v=ID`,
`youtube.com/shorts/ID`, `/embed/ID`, `/live/ID`, `youtu.be/ID`, `youtube-nocookie.com/embed/ID`.

The engine sends its own Innertube `player` request (`https://www.youtube.com/youtubei/v1/player`)
with a client that needs neither YouTube's player JavaScript nor a PO token, the same clients
yt-dlp uses without a JS runtime (state 2026-11-27):

1. `IOS_PRODUCER` (no visitor data needed),
2. `VISIONOS` (with a visitor-data id from `https://music.youtube.com/`).

If a client is refused (not playable, no stream, 403), the next one is tried. The engine takes
the best audio-only `audio/mp4` (AAC) stream with a direct URL, without DRM, on the default
audio track, and downloads it in 1 MiB HTTP ranges. Limits: HTTPS only; hosts only
`youtube.com`, `*.youtube.com`, `*.googlevideo.com` (redirects elsewhere are refused); every
answer is streamed into the temporary file as it arrives (also a whole-file HTTP 200), with
`download` progress per piece;
connect timeout 15 s, 60 s per range, 30 s per API call; API answers at most 8 MB; audio at
most 250 MB (`too_long`); videos over `max_seconds` (default 30 minutes) refused before downloading (`too_long`);
live streams refused. A server that sends the whole file (HTTP 200) in the middle of a ranged
download, a short or empty download, all end with `network` (nothing is saved). A `cancel`
up to the end of the last read also saves nothing (`audio.m4a` is committed only after it).

When YouTube closes these clients, the old wall comes back: other clients get only about the
first minute without a GVS PO token (HTTP 403 after ~1 MiB). The engine then answers
`youtube_unavailable` with each client's reason. Making PO tokens (BotGuard in a linked JS
engine) is not implemented; see the report of 2026-11-27.

## Listen (desktop capture)

`capture_start` opens a PipeWire capture stream with `stream.capture.sink = true` (the monitor
of the default sink, so whatever the desktop plays, e.g. a browser), F32LE, 48000 Hz, stereo.
The node is called `maprisma-chords-listen`. Our own playback is paused first and `play` is
refused while recording, so the engine never records itself. Blocks go from the PipeWire
thread to a session thread through a bounded queue (a block is dropped rather than blocking
PipeWire); the stdin loop never waits.

Recording stops by itself after `max_seconds` or, with `stop_on_silence`, after 10 s of
silence that follows sound (silence before the first sound never stops it). `capture_stop`
trims leading silence (keeping 0.5 s) and trailing silence (keeping 1 s), writes 16-bit WAV
`dest_dir/audio.wav` (see *File safety*), and loads it as the current track. Without PipeWire
`capture_start` answers `no_audio_device` (there is no ALSA/Pulse fallback).

## Tuner (`src/tuner.rs`, `src/tone.rs`)

`tuner_start` opens a PipeWire capture stream **without** `stream.capture.sink`, so it links
to the default source (the microphone): F32LE, 48000 Hz, mono, node
`maprisma-chords-tuner`. The song is paused first. Blocks go through a bounded queue to a
tuner thread (dropped rather than blocking PipeWire), which keeps the last 4096 samples
(85.3 ms) and every 45 ms of audio runs a **YIN** pitch detector (de Cheveigné & Kawahara
2002): the difference function (energy terms from prefix sums, the cross term by FFT), its
cumulative mean normalized difference (CMND), the first dip below 0.15 (else the global
minimum) between the periods of 1400 Hz and 28 Hz (violin E5 and above down to 5-string
bass B0 = 30.87 Hz), and parabolic interpolation of the difference function. Silence
(RMS < 0.002) and unclear pitch (clarity = 1 − CMND minimum < 0.72) give `hz`, `midi`
and `cents` = `null`. `midi_float = 69 + 12·log2(hz / a4_hz)`, `midi` is it rounded,
`cents = (midi_float − midi)·100` clamped to −50…+50. Synthetic sines, Karplus–Strong
strings and the reference tones read within ±2.5 cents from B0 to E5.

`play_tone` synthesizes the note at the output's rate on the tone thread:

- `guitar`: Karplus–Strong plucked string, tuned exactly with a first-order allpass
  fractional delay; a triangle pluck plus noise low-passed relative to the note,
  two-point loop filter (3.5 s decay), 5 ms attack, 30 ms fade-out;
- `violin`: 8 bowed-string harmonics (sawtooth-like weights), 120 ms bow swell, 5.5 Hz
  ±4 cent vibrato easing in after 250 ms, 120 ms release;
- `bass`: Karplus–Strong with a mellow 3-tap loop filter plus a reinforced fundamental and
  2nd harmonic.

Peak −6 dBFS. The tone has its own cpal output (default device, like the player), opened
on the first `play_tone` and closed after 1 s of silence, so it never touches the song's
stream. A new tone or `stop_tone` fades the old one out over 10 ms (no click). `play`
stops the tone; `quit` / EOF close the output and join the thread.

## Rhythm trainer (`src/rhythm.rs`)

A step sequencer for practising strumming and timing, on its own cpal output (default
device, opened on `rhythm_start` / `rhythm_preview_hit`, closed after 1 s of silence) and
thread, like the reference tone.

- **Clock:** sample-accurate inside the audio callback. A step lasts
  `rate · 60 / bpm / subdivision` frames (fractional, carried over: no drift); every hit
  of a step starts on its exact frame, also across callback boundaries. **Swing** (0…0.5)
  lengthens the even step of each pair within the bar by `swing` and shortens the odd one
  as much (0.33 ≈ triplet feel); an unpaired last step of an odd bar stays plain, so bars
  keep their length. `beats_per_bar` 2…12, `beat_unit` 4 or 8, `subdivision` 1…4; the
  `steps` (at most 192) loop independently of the bar (e.g. two bars of eighths = 16 steps).
- **Steps:** `strum` `"-"` (none), `"D"` (down), `"U"` (up), `"X"` (muted chuck);
  `kick`, `snare`, `hat`, `hat_open`, `click` velocities 0…1 (or booleans); `accent`
  (bool) multiplies the step's velocities by 1.25 and uses the accent click. The click is
  `click_accent` on beat 1, `click` on beats (in compound x/8 with 6, 9 or 12 beats: on the
  dotted-quarter pulse), `click_sub` in between.
- **Count-in:** `count_in_bars` (0…2) bars of beat clicks (accent on each count-in bar's
  beat 1, even with the click channel muted) before bar 1, step 0.
- **BPM trainer:** `ramp: {target_bpm, step_bpm, every_bars}` moves the tempo by `step_bpm`
  (0…60] towards `target_bpm` after every `every_bars` (1…64) completed bars, ending
  exactly on the target. `"ramp": null` in `rhythm_update` clears it.
- **Mixer:** `mutes` (`{"strum"|"kick"|"snare"|"hat"|"click": bool}`) and `volumes` (the same
  channels plus `master`, 0…1; master default 0.9) apply to the following hits.
  `chord_freqs` (1…6 frequencies, 25…2000 Hz, low to high) is the strummed chord; the
  default is open E major, later requests without it keep the last chord.
- **Drum kits:** `kit` (`"acoustic"` (default) \| `"cajon"` \| `"latin"` \| `"jazz"` \|
  `"electronic"` \| `"woodblock"` \| `"tabla"` \| `"djembe"` \| `"darbuka"` \| `"taiko"`,
  case-insensitive; `""` = acoustic) selects the sounds of
  the kick, snare, hat and click pads; later requests without it keep the last kit, an
  unknown name is `bad_request`. A new kit re-renders only the drums (the strums are
  shared), a new chord only the strums; the replaced bank stays alive until no voice
  plays it and is freed on the rhythm thread, so switching live (`rhythm_update`) or on
  a preview hit never frees a buffer in the audio callback.
- **Live update:** `rhythm_update` changes any field without a restart: the current step
  keeps its progress (a new tempo rescales the rest of the step), the bar keeps its place
  (a new metre or subdivision maps the position into the new grid).
- **Sounds** (pure Rust, mono, rendered at the output rate on the rhythm thread when the
  output opens; the strums again when `chord_freqs` change, the drums when `kit` changes,
  never under the audio lock). Acoustic kit: `kick` (sine with a 150 → 48 Hz pitch drop, 4 ms click transient, soft-clipped),
  `snare` (190 / 330 Hz shell + band-passed noise), `hat` (40 ms) and `hat_open` (260 ms;
  choked by a closed hat): six 808-style square partials + noise, high-passed;
  `click_accent` (1500 + 2800 Hz), `click` (1000 Hz), `click_sub` (720 Hz): 22 ms woodblock
  bursts; `strum_d` (Karplus–Strong strings of `tone.rs`, low → high 9 ms apart),
  `strum_u` (high → low 7 ms apart, brighter, lighter on the bass strings), `strum_x`
  (heavily damped strings + pick transient). A new strum chokes the ringing one (10 ms
  crossfade). The other kits (kick / snare / hat + hat_open / clicks, accent → sub):
  - `cajon`: 115 → 62 Hz box bass + 220 Hz box resonance / high-passed wire buzz + 340 Hz
    tapa slap / band-passed sand shaker with a smooth shake attack (open: longer swish) /
    claves at 2200, 1750, 1350 Hz;
  - `latin`: 185 → 130 Hz conga tumba / 480 → 340 Hz bongo-timbale slap + metallic rim /
    granular high-passed cabasa rasp / clave at 2550, 2050, 1550 Hz;
  - `jazz`: soft-attack 125 → 58 Hz bass drum / swelling wire-brush noise + 195 Hz shell /
    ride cymbal (620, 1480, 2940, 4820 Hz partials + sizzle; the 1.1 s open ride is choked
    by the closed ping) / cross-stick at 1400, 1080, 820 Hz;
  - `electronic`: 160 → 44 Hz 808 sub boom + click / multi-tap clap + 210 Hz body / six
    high square oscillators, high-passed / digital blips at 2400, 1800, 1200 Hz;
  - `woodblock`: 210 Hz log drum / 820 Hz woodblock / 1650 Hz rim tap (open: a softer
    double tick) / mechanical metronome tick at 1900, 1450, 1050 Hz;
  - `tabla` (tabla & manjira): baya (duggi) bass with a 110 → 155 → 92 Hz wrist-heel bend
    + warm octave overtone / daya (na / tin) 330 Hz + 660, 990 Hz syahi harmonics + finger-edge
    transient / manjira brass hand cymbals (3100, 4720, 6540, 8210 Hz bell partials; closed:
    damped `chik`, open: 0.9 s ring choked by the closed) / ghungroo-dholak rim tap at 2600,
    2100, 1600 Hz;
  - `djembe` (djembe & shekere): 140 → 78 Hz goblet palm bass + 230 Hz woody shell /
    540 → 390 Hz cupped-finger slap + bright skin noise burst / shekere beaded-gourd rattle
    (random bead grains; open: denser, fuller shake) / agogô bell at 1050, 780, 1320 Hz
    with bell overtones;
  - `darbuka` (darbuka & riq): clean 135 → 96 Hz doum / 680 → 510 Hz tek-ka finger-rim snap
    + edge crack / riq jingles (4200, 5850, 7900 Hz zills + high-passed noise; open: sustained
    shimmer choked by the closed) / finger cymbals (zills) at 3400, 2700, 2150 Hz;
  - `taiko` (taiko & hyōshigi): 95 → 48 Hz ōdaiko body + woody bachi impact / 360 → 260 Hz
    shime-daiko skin + hardwood `ka` rim strike / kane-chappa bronze (1850, 2920, 4410 Hz;
    open: 0.8 s ring) / hyōshigi dual-wood clapper crack at 2350, 1880, 1480 Hz.
  Partials at or above 0.45 × the output rate are left out (no aliasing at low rates).
- **Mixing:** a fixed pool of 24 voices (a full pool steals the voice furthest along), a
  soft limiter above 0.8, front left/right only. The audio callback never allocates or
  frees: voices share the bank's sample buffers, a replaced bank is kept alive on the
  rhythm thread until no voice plays its buffers any more, and a stopped or replaced
  pattern (and the steps / chord an update replaces) is freed there too, outside the audio
  lock. `rhythm_stop` ends the sequencer at once and fades the ringing voices out over
  10 ms; a restart (`rhythm_start` while playing) fades the old pattern's voices the same
  way. A preview hit during that fade never restarts the sequencer.
- **Exclusion:** `rhythm_start` pauses the song and stops the tone and the tuner;
  `play`, `tuner_start` and `capture_start` stop the rhythm; `rhythm_start` and
  `rhythm_preview_hit` are `busy` while recording. A failing output stream sends
  `rhythm_stopped` (`audio_error`).

## Chord detection (own code, `src/analysis/`)

0. Decoded samples are sanitised (NaN/Inf → 0, clamped to −1…1); sample rates outside
   8000…384000 Hz are rejected. The analysis entry points check their input again and
   sanitise a copy only when it holds NaN/Inf or values beyond ±4 (direct callers; the
   engine's own signal is used as it is). Melody, band and chroma/beats run on their own
   threads and report their progress, so `progress` events come every 1 % and at least every
   250 ms during `analyse`, `melody` and `band`; a `cancel` at any point (also during the
   melody's recovery passes) ends in `cancelled`, never in a partial result. Every chord list covers 0 … duration (a tiny or silent
   track gives one `N`).
1. Mono 22050 Hz, Hann window 4096, hop 2048 → magnitude spectrum (rustfft).
2. Spectral peaks (local maxima above −60 dB, frequency refined by parabolic interpolation of
   the log magnitude) → **tuning estimate** (weighted circular mean of the peaks' deviation
   from the 440 Hz grid, ±50 cents) → **semitone spectrum** MIDI 33 (A1) … 96 (C7).
   **Harmonic weighting:** each bin loses the part that the 3rd, 5th and 7th harmonic of a
   lower bin explains (+19, +28, +34 semitones; 0.3 / 0.35 / 0.25). Then log compression
   `ln(1 + 100·v / max)` and **spectral whitening** (local mean over ±6 semitones removed).
   Treble chroma from MIDI ≥ 45, bass chroma from MIDI ≤ 57 (lower notes weigh more).
3. **Onset envelope:** STFT 1024 / hop 256 (86 frames/s), log-magnitude spectral flux up to
   8 kHz, local mean (0.5 s) removed, half-wave rectified, unit variance. **Tempo:**
   autocorrelation with metrical support (`r(l) + ½·r(2l) + ½·r(l/2)`, best neighbouring lag
   for 2l and l/2) times a log-Gaussian
   prior (120 BPM, σ = 0.7 octave), parabolic refinement. **Beats:** Ellis (2007) dynamic
   programming (tightness 400); leading/trailing beats in silence are dropped; the reported
   tempo is the least-squares slope of the beat times. Click tracks 60–140 BPM come out within
   ±2 BPM, eighth-note tracks up to 150 BPM too; faster ones may come out at half tempo.
4. **Beat-synchronous chroma:** median per beat (segments 0 → first beat → … → end; a 0.5 s
   grid when there are no beats).
5. **Key first:** Krumhansl–Schmuckler on the beat chroma (step 6) runs before the chords.
   **Templates:** 12 roots × major, minor, 7, m7, maj7, sus2, sus4 (84) + `N`, weighted by
   interval (root 1.0, third 1.2, fifth 0.8, seventh 0.9, 2nd/4th 1.0). Score = cosine
   similarity (treble) + 0.2 × bass chroma at the root − a prior for the richer chords
   (7/m7 0.04, maj7 0.07, sus 0.06) − a **gate** of 0.15 when the defining tone (7th, 2nd,
   4th) is weaker than 0.6 × the third (7ths) or the fifth (sus) + a **key term** (chords of
   the key +0.05 for triads, +0.03 for 7th/sus chords; other chords −0.06; all × key
   confidence, none below confidence 0.5; minor keys also accept the major IV and V).
   `N` scores 0.55, or 1.5 on silent beats. **Viterbi HMM**, two passes: pass 1 (switching
   cost 2.5) gives the chords for the **metre** (step 7) and the bar lines (downbeat phase);
   pass 2 makes changes on a bar line cheap (1.5) and inside a bar dear (5.0). Emissions
   15 × score (weighted by beat length); equal neighbours merged; spans shorter than ¾ beat
   join a neighbour (minimum one beat).
6. **Key:** Krumhansl–Schmuckler (Krumhansl–Kessler profiles, Pearson correlation) on the
   duration-weighted beat chroma (treble + ½ bass).
7. **Metre** (`src/analysis/meter.rs`, no extra FFT): per beat, the beat chroma, the pass-1
   chord changes, the onset envelope and the band extraction's kick, snare, hat, low-band
   and level (maximum within ±50 ms of the beat). For each bar length M = 2…7 a **comb
   contrast** — the mean of a lag curve at the multiples of M (up to lag 16) minus its mean
   at the other lags — of (a) the positive prominence of the chroma self-similarity
   `sim(beat i, beat i+L)` (a repeating progression peaks at its period; a long dwell is a
   smooth ramp with none), (b) the zero-mean normalised autocorrelation of chord changes +
   ½ chroma novelty (an asymmetric 3+2 or 2+2+3 bar still repeats exactly every bar),
   (c) the same autocorrelation of each accent series, weighted by its unevenness (a series
   that is equal on every beat carries no metre). Score = 1.5·(a) + 0.6·(b) (× change count
   / 6, at most 1) + 0.6·(c) + a prior (4: +0.25, 3: +0.08). 2 must beat 4 by 0.35, 6 must
   beat 3 by 0.25, and any metre must beat 4/4 by 0.12; fewer than 16 beats are 4/4. Unit:
   6 → 6/8, 7 → 7/8 from 140 BPM (else 7/4), the rest quarter notes. Synthetic grooves are
   found as 5/4 (Take Five vamp: Ebm 3 + Bbm 2 beats, beat 1 on Ebm), 3/4 (waltz), 6/8
   (ballad, eighths at 132 BPM), 7/8 (2+2+3 at 144 BPM eighths) and 4/4 (rock); the plain
   strummed test songs stay 4/4. The beat tracker counts what it hears as the pulse: x/8
   metres are found when it tracks the eighths (a slow x/8 tracked at the dotted quarter
   comes out as 2/4 or 3/4). The melody's bars (`sections`) use the detected bar length.

## Melody (lead line, `src/analysis/melody.rs`)

Single notes of the lead line (a guitar solo, a sung melody) over the chords, our own code.

- `notes[]`: `start`, `end` (s), `midi` (int, after the tuning correction), `cents` (offset of
  the note's pitch from `midi`, −50…50), `velocity` (0…1, loudness against the song's loud
  parts), `confidence` (0…1, how clearly the note stands out). Notes are ≥ 60 ms; vibrato and
  bends stay one note; notes under confidence 0.2 are dropped. Talking is only labelled
  (a `speech` section); its notes stay in `notes` — a false label must never remove music.
- `sections[]`: `start`, `end`, `kind` = `solo` (a lead line with positive proof of music, see
  step 7), `speech` (talking, ≥ 1 s; notes may lie inside) or `rhythm` (the rest). Sections are
  contiguous and cover 0 … duration; neighbours have different kinds.

How:
1. STFT 2048 / hop 441 (~20 ms) at 22050 Hz → spectral peaks (≤ 30 per frame) → tuning
   estimate → **harmonic-sum salience** over E2–E6 in 10-cent bins, on a grid padded by one
   semitone on both sides so E2 and E6 themselves are found (each peak votes for the f0s it
   can be a harmonic of; weights 1, 0.8, 0.64 … for harmonics 1–8; cos² spread ±50 cents).
   Frames are processed in parallel; the whole step runs on its own thread next to the chord
   analysis.
2. **Voicing:** the best candidate must be loud enough (≥ 0.12 × the song's 95th percentile)
   and prominent: ≥ 1.6 × (stay ≥ 1.25 ×) the best candidate it does not explain — not a
   unison, fifth, octave, twelfth, two octaves, and (above it) not its 5th–8th harmonic or
   anything more than ~3 octaves up. A strummed chord has several equally strong pitches and
   stays unvoiced.
3. **Viterbi** over the 5 best candidates of each voiced run (salience loss + 0.05 per
   semitone jump).
4. **Notes:** split at pitch moves ≥ 70 cents lasting ≥ 80 ms against the median of the last
   400 ms (so vibrato stays one note) and at strong onsets (flux z > 3); the pitch of a note
   is its median (its first half when the two differ by more than 6 semitones); a note that
   only appears when the previous one fades (no new attack, < 75 % of its strength) is dropped.
5. **Speech labelling** per phrase (notes < 0.25 s apart), on the phrase's own cues. It never
   removes notes; it only marks the phrase (a `speech` section, and its notes never form a
   solo). A phrase is labelled speech when:
   - its notes (3+) scatter all over the semitone grid (> 18 cents on average around their
     own mean offset) and a non-guitar cue agrees (swelling notes, or short low notes whose
     smoothed pitch is off the grid); or
   - a vote of 7 cues, all measured per note, includes a moving pitch: notes scattered > 8
     cents (1–2 notes: |cents| > 25), median note < 200 ms, median below G3, moving pitch
     (over notes ≥ 360 ms = two vibrato cycles: drift of the ~180 ms-smoothed pitch > 0.6
     semitone over ±60 ms; or ≥ 2 notes and ≥ 30 % of the phrase on a straight line, R² ≥ 0.6,
     sloping > 4 semitones/s, notes ≥ 300 ms), glides (≥ 30 %, notes ≥ 360 ms), swelling notes
     (≥ 50 %), smoothed pitch < 75 % on the grid. Talking = ≥ 3 cues, ≥ 2 about the pitch, one
     moving (1–2-note phrases: 2 cues, 1 moving).
6. **Octave errors** (after the speech test): a note ≥ 150 ms whose frames mostly (≥ 60 %)
   show the octave above as a ≥ 1.3× stronger peak than its own fundamental, while its odd
   harmonics (3rd, 5th) stay below 0.4× that upper peak, moves up an octave (from A2; a bass
   doubling or a subharmonic had won the harmonic sum — a bright string with a strong 2nd
   harmonic keeps its octave because its odd harmonics are there). A note one or two octaves
   away from both neighbours (≤ 0.6 s away, ≥ 10 semitones from each, within 4 after ±12/±24)
   joins their register — decided on the original pitches, and not when its register (within
   4 semitones) comes back two notes away (an octave riff, also a moving one).
7. **Sections** from the notes and the beats (bar = 4 beats; 2 s without beats). A `solo` needs
   positive proof of music: a run of non-speech notes (not broken by talking) of ≥ 2 bars and
   ≥ 6 notes, median note ≥ E3, ≥ 80 % of its note time on the key's solo tones (the major /
   natural minor scale — the relative key has the same tones — plus the minor pentatonic with
   the blues b5 of the minor tonic; bent notes count by the note where the bend starts), at
   least half of its notes held (a bend or glide ramps; a vibrato oscillates around its centre
   and counts as held, with the centre as its pitch), and the held notes' intonation steady
   (≤ 12 cents mean deviation around the run's own offset). Talking scatters over all 12
   pitch classes and fails this, whatever the voice register or pauses. The key is the
   analysis key (the `melody` command uses the cached one), else found from the notes.
   Speech phrases merge only when no non-speech note lies between them.

Measured (2026-11-28, after review round 7): Lotus Feet lesson (7:57, teacher talks and plays,
E minor): 865 notes E2–C6, 99.7 % in the E-minor scale, 8 solo sections (55 s), no speech
sections (the talking stays unvoiced over the guitar). Stand by Me (2:58): 530 notes (all
kept), 91 % in A major; the loosely sung soul vocal mostly does not pass the steady-intonation
proof, so only 15 s are labelled solo. Synthetic talking (male, tenor, female, clause-paused;
any key): never a solo. Analyse time: 0.31 s for the lesson (chords alone 0.27 s).

## Band & instruments (`src/analysis/band.rs`)

Separates backing-track bass and drums from guitar chords and solos using pure-Rust dual-stream
STFT + Wiener HPSS (no external programs or neural nets), running in parallel with chords and
melody inside `analyse` (or standalone via `cmd: "band"`):

- **Drums** (STFT 1024 / hop 512, 128 compressed bins, Wiener HPSS `L_t=15, L_f=11`):
  detects `kick` (40–140 Hz), `snare` (160–420 Hz + 2–6 kHz crack), and `hat` (5.5–10.5 kHz)
  with percussive-dominance, flatness, and acoustic guards. A track-level gate (`has_drums`)
  requires strong transient ratio, kit diversity, and beat-grid lock so solo acoustic guitar
  strums do not produce false drums.
- **Bass** (8× zero-phase half-band decimation to 2756.25 Hz, STFT 1024 / hop 128,
  kick-suppressing Wiener HPSS `L_t=5, L_f=15`): harmonic salience over E1–G3 (MIDI 28–55) with
  a phantom sub-octave guard, 29-state Viterbi smoothing, re-attack splitting, and a solo-guitar
  guard (`has_bass`).
- `is_band` is `true` when `has_drums` or `has_bass`, or when at least two instruments are active.

Tracks of 12 s and more are also tagged by the EfficientAT `mn10_as` model
(`models/efficientat-mn10-as-mel.onnx`, run with tract), which gates the solo instruments,
bass and drums. The model file is used only when it is a regular file of 1 B…64 MiB whose last
path component is not a symlink (`MAPRISMA_CHORDS_MODEL_DIR`, next to the binary, the
`share/maprisma-chords/models` folder, or `~/.local/share/maprisma-chords/models`); it is read
bounded and non-blocking. Without it the DSP gates alone decide.

## Playback (`src/player.rs`, `src/wsola.rs`)

The player thread opens the default ALSA output on the first `play` of a track, at the
track's own rate when the device offers it (PipeWire does), otherwise at the device's
default rate after resampling the track once with rubato. Formats f32, i16 or i32; mono
tracks go to both channels, extra device channels get silence.
Any speed other than 1.0 (0.4…1.2; 0.999…1.001 counts as 1.0 and plays the source as it is)
uses our own **WSOLA**: ~46 ms Hann frames (2048 at 44.1 kHz), 50 % overlap, ±¼-frame search
for the best waveform match (coarse step 4, then fine), so the pitch stays the same. The
source advances `factor` × half a frame per output hop: 0.4 × to 1.2 × the hop, always less
than a frame, so neighbouring segments still overlap and the frame, hop and search sizes stay
the same for every factor (output for 0.5…1.0 is unchanged from the 0.5…1.0 engine, sample for
sample). Position reports follow the source position. The A–B loop is checked every 256
output frames.

## Layout

```
src/main.rs           stdin loop, PDEATHSIG, exit rules
src/protocol.rs       request parsing, replies, events, error codes, bounded line reader
src/engine.rs         command dispatch, job threads (load/analyse), cancel
src/decode.rs         symphonia decoding, rubato resampling
src/youtube.rs        URL parsing, Innertube player request, ranged download
src/capture.rs        Listen: recorder state machine, PipeWire backend (also the tuner's
                      microphone stream), WAV output, session
src/tuner.rs          tuner: YIN pitch detector, 45 ms readings, microphone session
src/tone.rs           reference tones: guitar/violin/bass synthesis, cpal tone output thread
src/rhythm.rs         rhythm trainer: sound bank, sample-accurate step sequencer, cpal output thread
src/fsutil.rs         safe file writing (no symlinks, O_EXCL temp + rename, cleanup on exit)
src/player.rs         cpal output, play/pause/seek/speed/loop, position events
src/wsola.rs          WSOLA time stretch
src/analysis/         spectrum.rs (STFT, peaks, tuning, chroma), beats.rs, chords.rs (templates,
                      Viterbi, key, downbeat phase), meter.rs (time signature), melody.rs (lead
                      line, sections), band.rs (HPSS band/bass/drums), mod.rs (pipeline),
                      synth.rs (test signals: chords, clicks, grooves, Karplus–Strong, speech-like)
```
