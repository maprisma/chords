# Changelog

## 1.7.22 (2026-12-09)

- Window handling and app skins now come from the shared Maprisma kit (no visible change).

## 1.7.21 (2026-12-09)

- Shared Maprisma kit 0.5.1: crashes and errors are now written to a private error log (~/.local/state/maprisma-chords/errors.log). The F12 screenshot dialog and the window code now come from the kit (same look, keys and behaviour).

## 1.7.20 (2026-12-09)

- Panel applet now uses the shared Maprisma kit (no visible change): same icon, accent while shown, tooltip and click; a crashed Chords window left behind no longer counts as shown.
- Bar texts fill in their values in one pass; this differs from before only when a filled-in value itself contains `{n}`.

## 1.7.19 (2026-12-09)

- Tray: on the shared maprisma-kit-tray (kit 0.4.0). The tray's title follows a language change right away; same icon, menu, clicks and tooltip as before.

## 1.7.18 (2026-12-08)

- Shared maprisma-kit 0.4.3: llama.cpp only offers models that can load, and shows a clear "no models" note when it has none.

## 1.7.17 (2026-12-08)

- Shared maprisma-kit 0.4.1 (performance fixes for watchers, Hyprland polling and look parsing) and a lighter bar/tray helper.

## 1.7.16 (2026-12-07)

- **maprisma-kit v0.4.0** (`41708f7`): built-in self-update and desktop compatibility hints.
  - Added `Updater` (`id: chords`, `repo: maprisma/chords`, `assetPrefix: Maprisma-Chords`) in `ChordsAppState`.
  - Added `UpdateHeaderButton` to the Library header and `UpdateSettingsSection` to Settings.

## 1.7.15 (2026-12-05)

- **The tuner never says "off" while the microphone may be open** (port of the Chords plugin 1.4.17,
  marketplace review #16363 on `9937d34`): when the engine neither confirms `tuner_stop` nor is
  confirmed gone after the kill, the window used to dispose the engine, synthesize
  `EngineExitedEvent(-9)` and clear the microphone indicator. Now `ChordsModel._endEngineForTuner`
  accepts only `killProcess()` answering true (the process has exited); `EngineClient.killProcess`
  answers false after `dispose()` as well. Anything else keeps the engine, synthesizes nothing and keeps
  `tunerListening` on with the new error "Could not stop the microphone: the engine did not exit. Close
  Maprisma Chords to end it." (`_tunerMicStuck`); meanwhile `startTuner()` and setting restarts send
  nothing, and a failed start whose stop is unconfirmed shows the tuner on too. It clears only on a
  confirmed `tuner_stop` (Stop again), the engine's own `TunerStoppedEvent`, or the real
  `EngineExitedEvent` once the process has exited. New text in all 8 catalogs. Tests:
  `flutter_app/test/review_1715_test.dart`, `packages/maprisma_chords_core/test/review_1715_test.dart`.
- **Closing ends it, and it is never silent** (agy r1 of the plugin port): the error is also a notice
  (seen on every page) and a desktop notification while the window is hidden. While the stop is
  unconfirmed (`ChordsModel.tunerMicStuck`), every close or hide (the close button, also while an import
  runs, Esc, Ctrl+W, the bar's `--toggle`) quits for real: `ChordsAppState._quitForStuckMicrophone` awaits
  `model.endEngine()` (EngineClient.dispose: quit, TERM, KILL) and exits, so "Close Maprisma Chords to end
  it" is true. A reference tone is not sent while stuck and never clears that error.
- **maprisma-kit v0.3.5** (`852cb6d`): the shipped AI helpers catalog gives GitHub Copilot
  `--deny-tool=read` and `--disable-builtin-mcps` (github-mcp-server, githubiq) as well, the same
  argv as the Chords plugin's shared library (plugin_ai d4da9b8), so Copilot is denied the shell,
  file reads and writes, the web, its memory and its built-in GitHub MCP servers. The catalog is
  version 7, so an installed `helpers.json` of Maprisma 2.2.5 or older (version 6, without the two
  flags) is not used in its place.
- New text in all 8 catalogs: "Shell, file reads and writes, web, memory and its GitHub MCP server
  denied." (the Chords plugin's Copilot note, generated from these catalogs by its
  `tools/gen_translations.py`).
- Tests: `packages/maprisma_chords_core/test/kit_035_copilot_test.dart`.

## 1.7.14 (2026-12-05)

Port of the Chords plugin 1.4.16 (marketplace review #16363: a failed tuner stop could leave the
microphone open after the window cleared its state; timed-out DNS work and rhythm IPC callbacks
could accumulate):

- **A tuner stop waits for the engine** (`flutter_app/lib/model.dart` `stopTuner`,
  `_confirmTunerStop`, `_endEngineForTuner`): the tuner stays on and busy (`tunerStopping`) until
  the engine answers `tuner_stop`, which it does only once the microphone is closed. A stop that
  fails or gets no answer within 5 s (`EngineClient.tunerStopTimeout`, `defaultTunerStopTimeout`)
  ends the engine process (`KillableEngine.killProcess`, SIGKILL; the microphone closes with it)
  before the state clears, with the notice "The audio engine stopped." The stop after a failed
  start is confirmed the same way while the start stays busy; a second stop waits for the first;
  a start is refused and readings are ignored while a stop is on its way. Every stop (also the one
  after a failed or overtaken start) is the one shared stop (`_beginTunerStop`), so a later stop
  joins it instead of sending a second `tuner_stop`. A tuner setting changed while a stop is on its
  way (instrument, tuning, A4, string lock, Chromatic) is only stored and never restarts the
  microphone (`_tunerRestartable`); it applies at the next start.
- **Bounded DNS lookups for rhythm downloads** (`packages/maprisma_chords_core/lib/src/rhythm.dart`
  `_boundedLookup`): at most 2 lookups at once in the whole app, across every download, dialog and
  redirect hop (`maxRhythmDnsLookups`); a timed-out lookup keeps its place until the lookup has
  really ended; with no free place the download fails at once (`RhythmError('busy')`) without a
  lookup.
- **Coalesced engine lines and rhythm updates** (`engine.dart` `EngineClient._onStdoutChunk`;
  `model.dart` `_pushRhythmUpdate`): the lines of each stdout chunk are handed on in one drain, in
  order, and a `rhythm_tick` that directly follows another tick replaces it (latest wins). Live
  rhythm edits (tempo, swing, mutes, steps, kit …) keep one `rhythm_update` in flight and one
  pending set of parts, sent from the latest values.
- Tests: `packages/maprisma_chords_core/test/review_1714_test.dart`,
  `flutter_app/test/review_1714_test.dart`.

## 1.7.13 (2026-12-05)

Port of the Chords plugin 1.4.15 (the #16741 marketplace review of the shared plugin library: an
IPv4 listener was advertised while a separate IPv6 listener on the same port could be reached):

- **One endpoint per model server** (`packages/maprisma_chords_core/lib/src/ai/ask_ai.dart`):
  `localHosts` is only `127.0.0.1` (`localHost`; no `localhost`, no `::1`), and every model-server
  socket (`localJson()`, the chat request) connects to `InternetAddress.loopbackIPv4`, the address
  the send notice names (`modelServerAddress()`). Tests: `test/endpoint_1713_test.dart` (an
  IPv6-only listener on the port never receives a request; `::1`, `localhost`, `[::1]` refused).

## 1.7.12 (2026-12-05)

Port of the Chords plugin 1.4.14 (marketplace review #16363, Medium at `0de85ff`: a coach question
attached the open song's title, artist and musical details without saying so):

- **The coach's notice lists the song details that go along** (`flutter_app/lib/model.dart`
  `CoachContext`, `coachContextFields`, `askGuitarCoach(shownContext:)`; `ask_ai_page.dart`;
  `ai_destination.dart` `payload`): the pinned destination notice adds "Sent along from the open
  song: …" with exactly the fields the prompt will carry (same tests as `buildGuitarCoachPrompt`).
  The send takes the song's details at the click and carries only the fields the notice listed in
  that frame; a notice drawn before a song was open sends nothing from it.
- The send is also bound to the song the notice was drawn for (`shownSongId`): when an import or
  another window opened a different song between the frame and the click, nothing from either song
  goes along; a caller that passes no list sends nothing from the song. Detected instrument names are
  cleaned like every other song text (`cleanInstruments`: one line, 32 characters, 8 at most), in the
  prompt and the notice alike. The store description no longer says songs "stay on this computer".
- **Tips and the chord check say what they send** (`sheet_page.dart`, the Ask AI page's song card):
  the song's chords, key and tempo (tips also the capo, the check also when each chord is played),
  never its title or artist.
- 9 new texts in 8 languages; `test/song_context_1712_test.dart`.

## 1.7.11 (2026-12-04)

- **Hybrid YIN + spectral harmonic tuner** (`engine/src/tuner.rs`, `engine/src/engine.rs`): upgraded
  `PitchDetector` with zero-phase bandpass pre-filtering and Hann-windowed spectral harmonic
  arbitration over a 4096-sample rolling window, eliminating octave/harmonic confusions (e.g. guitar
  E2 ↔ E4, G3 ↔ G4) and 50/60 Hz mains hum interference. `tuner_start` now accepts validated
  `min_hz` and `max_hz` range bounds (`28..1400 Hz`, `run_session_with_range`).
- **Tuner stabilization & range-bounded detection**
  (`packages/maprisma_chords_core/lib/src/tuner.dart`, `engine.dart`, `flutter_app/lib/model.dart`,
  `tuner_page.dart`): added `TunerStabilizer` with string-switch hysteresis, harmonic-jump guard,
  brief unvoiced dropout hold for decaying high strings, and median/EMA pitch smoothing that tracks
  fast peg turns immediately; wired active preset/locked-string frequency bounds into live tuning.
- **Tray SNI registration fix** (`bar/src/tray/main.rs`): register StatusNotifierItem with a
  well-known D-Bus name to avoid Quickshell's prefix-unregistration bug.

## 1.7.10 (2026-12-04)

Port of the Chords plugin 1.4.11 (marketplace review #16363, two Mediums at `593f967`):

- **Every send is bound at the click to the helper its notice named on screen**
  (`ask_ai_page.dart`, `library_page.dart`, `sheet_page.dart`, `model.dart`): each page takes the
  helper its destination notice shows in the frame it builds (`ChordsModel.aiHelperShown`, or
  `ChordsModel.noHelperShown` while no notice is shown) and hands exactly that to the send it
  binds: Ask and Enter on the Ask AI page, its song tips / chord-check buttons, the Library's Ask AI
  button and the sheet's Ask AI menu (tips, chord check). `askAiForSong`, `askGuitarCoach`,
  `askTips` and `askCheck` take it as `shown:` and bind it before their first `await`. A helper
  check that finishes between the last frame, the click and the Ask (the window not redrawn yet) no
  longer moves the question to the newly found helper: the core sends nothing (`HelperChanged`,
  "The AI helper changed to … Ask again to use it.") and the window names the new helper.
- **Pinned destination on the Ask AI page: already in 1.7.9** (the notice and the warning sit above
  the scrolling page, outside `ask-ai-scroll`); nothing to port.
- Tests: `bound_helper_1710_test` (Ask, Enter, the song's tips on the Ask AI page, the Library's Ask
  AI and the sheet menu's tips send nothing after an unseen helper change, and use the new helper
  once it is shown).
- **maprisma-kit v0.3.4** (was v0.3.1): every catalog helper gets the question only on stdin, never
  in its arguments (the `promptInArgv` path is gone); Antigravity CLI (`agy`) gets it as one
  stream-json message (`catalogAskStdin(…, helper:)`) and its answer is the final `result` event
  (`catalogAskAnswer`; agy's own error or a missing result is a helper error). Test:
  `kit_034_stdin_test`.

## 1.7.9 (2026-12-04)

Port of the Chords plugin 1.4.10 (marketplace review #16363, new Mediums: an entry point could send
without naming where the question goes, and the window still promised that llama.cpp / LM Studio
questions stay local, although a loopback listener can pass a question on):

- **No locality promise anywhere.** No "(Local)", "Runs on this PC", "never leaves this computer" or
  "local LLM" text is left in the window, the error messages, the helper notes, README or manual.
  `isLocalHelperId` (`llama:` / `lmstudio:`) only sorts helpers into a tier now.
- **Every send names its destination and always warns** (`flutter_app/lib/ai_destination.dart`,
  `ChordsModel.aiSendsTo` / `aiForwardingWarning` / `helperDestination`, core `modelServerAddress`):
  - Ask AI page (song look-ups, coach questions, the quick tips / chord-check buttons): "Your question
    goes to llama.cpp · gemma at 127.0.0.1:8080." plus "… may pass your question on to other services
    (for example a cloud model); Maprisma Chords cannot check this.", shown whenever a helper is ready,
    also with the token hint closed or switched off.
  - Library quick-add: the hint names the destination ("Ask AI sends the title to … at 127.0.0.1:…")
    with the warning below it, whenever the button would send.
  - Sheet page Ask AI menu (tips, chord check): the same two lines at the top of the menu.
  - Ask AI and Settings › AI drop-downs list model servers with their address instead of "(Local)" /
    "(local LLM)".
- **The token hint states cost only:** agents "Uses the tokens of …"; llama.cpp / LM Studio "No API
  tokens with …" ("llama.cpp and LM Studio use no API tokens of an online service."); no card for
  Ollama.
- 1.7.8 Lows (agy round 1): model-server errors name the server ("Ollama returned HTTP 503",
  "invalid JSON reply from LM Studio", …) instead of "local LLM"; Settings › AI speaks of AI agents
  and model servers (llama.cpp, LM Studio, Ollama) instead of "a local LLM on this PC".
- Unchanged: agents first, then llama.cpp / LM Studio, Ollama last (the same pick everywhere); one
  request per question; a chosen helper that is not ready is an error, never replaced; no service is
  started.
- New strings in all 8 languages (the old locality strings removed); README and manual updated.
- Release review round 1 (agy): Enter in the Library quick-add only searches; its notice no longer has
  an "Ask AI" action that sent the title without showing where it goes (the button under the field,
  with the destination and the warning, is the only way to send). The Ask AI page pins the destination
  and warning above the scrolling page, so they never scroll away from the Ask button; "Automatic (…)",
  the "AI: …" label next to Ask, Settings › AI's "Ready: …" and "Follow Maprisma Settings (…)" name a
  model server with its address. The German "lokale LLM" in the Ask label's fallback text is gone.

## 1.7.8 (2026-12-04)

Port of the Chords plugin 1.4.8 (marketplace review #16363, Medium: the window promised that a question
to Ollama stays local, but Ollama's chat request names the model only, so a change after the `/api/show`
check could still send it through cloud forwarding):

- **Ollama is never "local" any more** (`packages/maprisma_chords_core/lib/src/ai/ai_settings.dart` →
  `isLocalHelperId`: `llama:` / `lmstudio:` only; new `isOllamaHelperId`). `helperStates` lists every
  usable Ollama model with `local: false`, kind `ollama` and `ollamaNote` (`ollamaHelperState`), so the
  window never shows it as "Runs on this PC" / "never leaves this computer": the Ask AI token hint says
  "Every question goes to …" with "Ollama can forward a question to a cloud model, so Chords does not
  promise that it stays on this PC…", the Library hint says the title "may be forwarded to a cloud
  model", and the drop-down has no "(Local)" for it. An Ask bound to a helper shown as local that is
  Ollama now stops with `HelperChanged`. The 1.7.7 cloud-model filter (`/api/tags`, `/api/show` right
  before the send) stays as a best-effort extra, not a promise.
- **One order for every pick** (`automaticOrder`, `helperTier`, `readyHelperIds`, `chooseAskHelper`):
  AI agents, then llama-server / LM Studio, Ollama last. `helperStates` lists in it, Automatic picks the
  first ready one in it whatever order the helpers came in, and the window (`ChordsModel.aiReadyHelpers`,
  `_askHelper`, the Ask AI drop-down, Settings › AI) uses the same functions as `ChordsAi._resolveHelper`,
  so the helper shown is the helper asked (tested for every combination and order). Before, LM Studio came
  after Ollama.
- **One request per question:** `AskRunner._runDirectLocalLlm` sends once; any failure (also 503 "still
  loading") is an `AskError`, never a resend or a weaker request. A model server that is down is an error
  ("Ollama is not running", "LM Studio is not running", "llama-server is not running"; a port held by
  another user: "port … is not your model server"); Chords starts no service (`ollama.service` neither).
- New and changed strings in all 8 languages; README and manual updated.

## 1.7.7 (2026-12-04)

Port of the Chords plugin 1.4.7 (marketplace review #16363, Medium: Ollama cloud models were shown as
on-device):

- **An Ollama cloud model is never used and never shown as "on this PC"**
  (`packages/maprisma_chords_core/lib/src/ai/ask_ai.dart`): Ollama's local daemon can forward a prompt to a
  cloud model (`gpt-oss:120b-cloud`, `glm-4.6:cloud`, or a model made from one; `remote_model` /
  `remote_host` in `/api/tags` and `/api/show`).
  - `helperStates` lists such a model (by its name or `remote_*` fields in its `/api/tags` entry or that
    entry's `details`) with
    `signed_in: false`, `local: false`, kind `cloud` and `ollamaCloudNote`, so it is never offered, never
    picked automatically, and a saved choice of it stops with "… is not available".
  - `AskRunner._runDirectLocalLlm` asks `POST /api/show` for exactly that model right before sending
    (`ollamaShowIsLocal`): only an answer with `details`, no `remote_*` field and a name without a `cloud`
    part is sent; anything else (an error, a status ≥ 300, an odd answer) throws `HelperNotLocal` (a
    `HelperUnavailable`) and `/api/chat` is never requested. There is no confirmation path for cloud models.

## 1.7.6 (2026-12-04)

Leftover Low findings of the 1.7.5 release review (agy round 2):

- A chosen local model server that is stopped (so discovery no longer lists it) is named in the Library hint
  and on the Ask AI page as the "… is not available" error names it, e.g. "Ollama · llama3.2" instead of
  `ollama:llama3.2` (`flutter_app/lib/model.dart` → `aiHelperUnavailable`).
- A `mise which` target that disappears or turns into a broken link between the check and its resolution is
  "no binary" (`packages/maprisma_chords_core/lib/src/ai/ask_ai.dart` → `realBinary`), so the Ask ends with an
  `AskError` instead of an unwrapped `FileSystemException`.
- The GTK3 clipboard fallback's limit (whole selection buffered by GTK, no deadline of its own; Dart gives up
  after 400 ms) is documented where it runs (`flutter_app/linux/runner/my_application.cc` → `window_call_cb`);
  an async rewrite waits for a live paste test.

## 1.7.5 (2026-12-03)

Port of the Chords plugin 1.4.5 (marketplace review #16363, both Mediums):

- **A chosen AI helper that is not available is never replaced by another one:** when the helper chosen in
  Settings › AI (or Maprisma Settings' choice that Chords follows) cannot answer, e.g. a local LLM that is not
  running, Ask AI sends nothing and says "<helper> is not available. Start it or choose another helper in
  Settings › AI." instead of asking the first signed-in agent; only automatic picks a helper itself. The
  "explicit local LLM id" shortcut that asked a chosen local LLM discovery did not list is gone too
  (`packages/maprisma_chords_core/lib/src/ai/ai_settings.dart` → `chooseAskHelper`; `ai/prompts.dart` →
  `ChordsAi._resolveHelper`; `ai/ask_ai.dart` → `HelperUnavailable`; `flutter_app/lib/labels.dart` →
  `errorText`). The window says so where Ask AI is pressed: the Library field's hint and the Ask AI page
  (`model.dart` → `aiHelperInUse`, `aiAutoHelper`, `aiHelperUnavailable`; `library_page.dart` → `_aiHint`;
  `ask_ai_page.dart`).
- **A question goes only to the helper the window showed:** every Ask (song look-up, coach, tips, chord check)
  passes the helper the window names (`model.dart` → `aiHelperShown`, `ShownHelper`) and the core sends
  nothing when the helper it finds at the Ask is another one (`HelperChanged`, e.g. an agent signed in while a
  local LLM was shown as "never leaves this computer"); the window checks the helpers again and says "The AI
  helper changed to <helper>. Ask again to use it." (`model.dart` → `aiErrorText`). An Ask waits for the
  first helper check also with Ask AI switched on (`_aiUnknown`), and the Ask AI page checks the helpers each
  time it opens (not while a question runs; `ask_ai_page.dart` → `initState`).
- **YouTube only on a click, said on the button:** (Ask AI and opening an AI song stopped searching YouTube in
  1.7.3.) The videos card's button is now **Search YouTube**; before a search the card, and the button, Retry
  and the refresh icon as tooltip, say "Searches YouTube online: the song’s title and artist go to YouTube."
  (`suggested_videos_card.dart` → `youTubeSearchHint`). Settings › About › Your data, README and manual say
  so; new texts in all 8 languages.

Release review (agy, round 1):

- **AI agents are never local** (one rule, as Maprisma Radio 0.9.5): only llama-server, Ollama and LM Studio,
  which Chords itself talks to over loopback (`llama:` / `ollama:` / `lmstudio:` ids), count as local and get
  "the question never leaves this computer". pi and Hermes stay agents whatever model they are set up with:
  the `pi:<provider>/<model>` helpers, pi's and Hermes' local-model detection, the `--offline --provider
  --model` pinning and the model unloading are gone; their default model shows in their name only, and they
  need their own sign-in (`ask_ai.dart` → `isLocalHelperId`, `piDefaultModel`, `hermesDefaultModel`,
  `helperStates`, `AskRunner.run`; `model.dart` → `helperIsLocal`; `settings_page.dart`).
- **No `systemctl --user start` any more:** `AskRunner.ensureLocalServer` (it started `llama-server.service` /
  `ollama.service` for a pi/Hermes local model) is removed; a local server that is not running is "not
  available". README › Ask AI documents what Ask AI runs (`setsid`, `prlimit`, `bwrap` for Codex, `mise which`,
  loopback HTTP, `sock_diag`).
- **The shown helper is what the window drew:** the helper choices (Chords' `ai_helper`, Maprisma Settings'
  choice) are a snapshot taken only when the window redraws (`refreshAiHelpers`, `aiSettingsChanged`,
  `refreshFromOutside`), not read from disk at the click, so a choice changed in Maprisma Settings after the
  banner showed a local helper makes the Ask stop with "The AI helper changed to …" (`model.dart` →
  `_takeAiChoices`). `ShownHelper` carries `local` too and the core refuses when id or locality differ; the
  shown helper is taken at the click, before the first helper check (`askAiForSong`, `askGuitarCoach`,
  `askTips`, `askCheck`).
- `HelperUnavailable` re-checks the helpers too, and a stopped local server is named as the window names it
  (`prompts.dart` → `askHelperName`). `tools/install-local`: "(no root)".

## 1.7.4 (2026-12-02)

Leftover Low findings of the 1.7.3 release reviews:

- **One Ask AI request at a time, on every page:** a song look-up, a Guitar Coach question, beginner tips and
  the chord check each refuse to start while another of them runs, with a notice ("Another Ask AI request is
  running; wait for it or cancel it.") instead of failing with "another Ask is running" or stopping the running
  one with its Cancel (`flutter_app/lib/model.dart` → `_aiTaken`, `askAiForSong`, `askGuitarCoach`, `askTips`,
  `askCheck`). The Sheet page's Ask AI menu rests *Beginner tips and strumming* and *Check the detected chords*,
  and the Ask AI page's prompt field, dictation, examples and Ask button rest, while any AI request runs
  (`sheet_page.dart` → `_aiMenu`; `ask_ai_page.dart` → `build`, `_send`).
- **Ask AI page** open on a coach category moves to *Songs* when a song look-up starts from outside the page
  (e.g. the Library notice's Ask AI), so its progress and Cancel show (`ask_ai_page.dart` → `_changed`).
- **Find the chords again:** a Cancel (or the window closed) after the audio is loaded but before the analysis
  starts no longer analyses anyway and overwrites `analysis.json`, the entry and the sheet; the library asks
  after the load and after the analysis (`packages/maprisma_chords_core/lib/src/library.dart` →
  `SongLibrary.reanalyse(isCancelled:)`; `model.dart` → `reanalyse`).
- **Engine mixer:** note, bass and drum times from `analysis.json` are used only when finite, not negative,
  start ≤ end and at most 4 hours (a damaged or hand-edited file could panic the mixer thread), frame ranges are
  computed saturating, and the mixer thread answers `set_mix` with an `internal` error if it ever panics instead
  of leaving the request to time out (`engine/src/mixer.rs` → `MixData::from_analysis_json`, `valid_span`,
  `render_mix`; `engine/src/engine.rs` → `handle_set_mix`, `guarded`).
- **Engine stems:** `stems/*.wav` are used only from a real `stems` folder (not a symlink) and opened with
  `O_NOFOLLOW`, so a link there never points the decoder at another file (`mixer.rs` → `available_stems`,
  `try_render_from_stems`; `engine/src/decode.rs` → `open_regular_nofollow`, `decode_file_nofollow`).
- **Engine YouTube search** runs under `catch_unwind` too: a panic answers the request with an `internal` error
  (`engine.rs` → `handle_youtube_search`).

## 1.7.3 (2026-12-01)

Low findings of the agy reviews of 2026-12-01:

- **Window closed during an import:** any running import (a file, a YouTube link, a recording, a reanalysis), not
  only an AI look-up, stops with the window as with Cancel: its later steps return, nothing is analysed or opened,
  the half-made song is removed, and nothing notifies the disposed model any more ("used after being disposed")
  (`flutter_app/lib/model.dart` → `ChordsModel.dispose`, `notifyListeners`).
- **Guitar Coach:** a new question clears the last answer, so cancelling a second question (or switching Ask AI
  off during it) never leaves the earlier answer under the new question (`model.dart` → `askGuitarCoach`).
- **Ask AI page:** while a song look-up or a coach question runs, the other categories rest and the page stays on
  the running request's category (also when another page opens Ask AI with a prompt meanwhile), so its Cancel
  and progress stay on screen and no second kind of request starts beside it (`flutter_app/lib/ask_ai_page.dart`
  → `_requestRuns`, `_settled`; `model.dart` → `coachCategory`).
- **Bar icon (Rust):** `settings.json` is read bounded to 256 KiB (the window's own cap), never through a symlink
  and never waiting on a FIFO; the window's pid file is read the same way (64 bytes)
  (`bar/src/paths.rs` → `read_small_file`, `Paths::language`; `bar/src/state.rs` → `shown`).
Release review (agy, round 1):

- **YouTube is searched only on a click:** an AI song look-up and opening an AI-made song without audio no longer
  search YouTube by themselves (the title and artist went to YouTube even with a local LLM, and on every opening of
  such a song); the sheet's **Videos & streams to import** card searches when you click **Find videos & streams**.
  README, the manual and Settings › About › Your data say so (`model.dart` → `askAiForSong`, `open`).
- **Desktop notifications** (shown while the window is hidden) carry plain text: `&`, `<` and `>` in a file name,
  a helper's output or an engine error are escaped, control characters dropped and the text cut, so a
  notification daemon that reads markup shows no injected link or formatting (`desktop_dbus.dart` →
  `notificationText`).
- **Ask AI** opened from another page while a song look-up runs keeps a prompt meant for another category out of
  the field also when the page is built fresh (`ask_ai_page.dart` → `initState`).
- The export folder's `user-dirs.dirs` is read bounded (64 KiB), never through a symlink and never waiting on a
  FIFO (`services.dart` → `defaultExportDir`).
- README › Ask AI describes Chords' own Settings › AI (helper and local LLM choice, on/off switch).

Release review (agy, round 2; Lows):

- **Ask AI page:** *Beginner tips and strumming* and *Check the detected chords* rest while any AI request runs
  (a song look-up or a coach question too), as the other Ask AI controls do (`ask_ai_page.dart`).
- **YouTube search results:** a duration with a huge hour or minute count is skipped instead of overflowing
  (`engine/src/youtube.rs` → `parse_duration_text`).
- The manual names all eight pages and Ctrl+1 … Ctrl+8, the rhythms folder and the rhythm-pack download.

Shared code:

- **maprisma-kit v0.3.1** (pinned): shared helper ids up to 260 characters (`validSharedHelperId`; Chords saves
  up to 260), and the shared `maprisma-ai/settings.json` is read and written only as this account's file in this
  account's folder (owner, one hard link, not group/other writable, no symlink, no trailing-slash or FIFO tricks;
  lock, read and rename through the pinned folder); lock files never wait on a FIFO.

## 1.7.2 (2026-12-01)

Review fixes ported from the Chords plugin 1.4.2 (agy review):

- **Settings › AI:** a saved `ai_helper` id may now be as long as any id the helper list offers (`pi:<provider>/<model>`
  with two 128-character names = 260 characters; before, ids over 160 characters could not be saved)
  (`flutter_app/lib/settings_store.dart` → `maxAiHelperIdLength`).
- **Settings › AI:** the AI agent & LLM drop-down and the Refresh button are greyed out while a question, a practice
  tip or the AI step of an import runs, as on the Ask AI page; the Ask AI page's Refresh button rests too
  (`flutter_app/lib/settings_page.dart`, `flutter_app/lib/ask_ai_page.dart`).
- **Tuner:** Chromatic and string matching, and the engine's tuner events, ignore readings and A4 values outside
  1 Hz–100 kHz; the cents and MIDI maths uses log differences, so extreme values never overflow
  (`packages/maprisma_chords_core/lib/src/tuner.dart` → `tunerHzInRange`, `matchChromatic`, `matchPresetString`,
  `hzToMidiFloat`, `centsBetween`; `engine.dart` tuner events).

Release review (agy):

- **Settings › AI** opened while a question runs no longer re-checks agents and local LLM ports under it
  (`settings_page.dart` → `_AiSettingsSectionState.initState`, `_refresh`).
- **Ask AI switched off** while a request runs stops it: a late reply adds no song, saves no tips and shows no
  answer under the "Ask AI is off" banner (`model.dart` → `aiSettingsChanged`, `_stopAiRequests`).
- **Settings › AI** lists each helper id once (two `pi` models could map to the same id and break the drop-down),
  and shows "Checking…" while the window's own helper check runs.
- **AI song look-up** stays an AI job while a background engine task (melody, a decode for the open song) reports
  progress, so Cancel, the Ask AI switch and the busy state still reach it (`model.dart` → `_engineEvent`); a reply
  arriving after the window closed is dropped, and closing the window stops a running request (`dispose`).
- **Local LLMs:** a chunked HTTP reply with a huge chunk size is refused instead of throwing (`ask_ai.dart` →
  `unchunk`).
- **Tuner:** notes below C-1 get the right octave (`TunerString.octave`, `formatMidiNote`).

## 1.7.1 (2026-12-01)

- **Ask AI direct Helper / Local LLM selector:** added a compact Helper dropdown (`Automatic (<resolved>)`, ready CLI agents, and ready local LLMs from Ollama, llama.cpp, LM Studio, and pi) plus a Refresh button right at the top of the Ask AI page. Changing it immediately saves `ai_helper` in sync with Settings › AI, updates the token-usage hint live (*"Runs on this PC with …"* vs cloud agent tokens), and disables while an Ask is running.
- **LM Studio local server support:** `helperStates` and `AskRunner` now also discover and query trusted local LM Studio servers (`127.0.0.1:1234`, `lmstudio:<model>`), alongside Ollama (`:11434`) and llama.cpp (`:8080`).

## 1.7.0 (2026-12-01)

Deep-review fixes, WCAG contrast & security hardening, plus four musician improvements:

- **Audible Chord Preview ("Hear this chord"):** tap the speaker button in the Sheet chord preview panel to hear a synthesized strum of the active voicing (respecting Capo, Transpose, Open/Barre toggle, concert pitch `A4`, and Guitar/Piano/Bass mode).
- **Audible Practice Count-In:** Practice's count-in bar now plays a crisp woodblock accent click on beat 1 and regular beats on 2..N before playback begins.
- **Tuner Chromatic Mode & Ukulele presets:** added **Ukulele** (`G4 C4 E4 A4` Standard + `G3 C4 E4 A4` Low-G) with a dedicated 2+2 headstock, plus a **Chromatic** toggle chip that tracks any pitch across 28–1400 Hz without snapping to preset strings, and a Back button in the Tuner header.
- **Hands-Free Sheet Auto-Scroll:** added an **Auto-scroll** toggle and speed selector (`Slow`, `Medium`, `Fast`) to the Sheet toolbar that smoothly scrolls lyrics/chords and stops automatically on manual scroll, mouse wheel, `Esc`, or leaving the page.
- **Rhythm lifecycle & import parity:** hiding, pausing or detaching the window stops active Rhythm playback alongside Practice and Tuner; `.rhythm.json` presets are now accepted consistently via File Chooser (`Ctrl+O`), Paste (`Ctrl+V` / `file://`), Drag & Drop, and CLI arguments (along with `--last` and `file://` URI decoding).
- **Security & WCAG contrast hardening:**
  - Rust mixer reads sibling `analysis.json` with `O_NOFOLLOW | O_NONBLOCK`, regular-file check, and a 64 MiB cap (rejecting symlinks and FIFOs).
  - GTK3 clipboard fallback caps reads at 4 MiB; XDG portal URI opener enforces length ≤ 4096, non-empty authority/host, and rejects ASCII control/whitespace characters.
  - Added exact WCAG `onColor(bg)` contrast selection across `ColorScheme` (`onPrimary`, `onSecondary`, `onTertiary`, `onError`), enforced `3.0:1` minimum contrast on `scheme.primary` against background, and replaced hardcoded white foregrounds on theme-colored surfaces in Tuner and Rhythm.
- **Help, About & README parity:** added the animated Tuner card and Tuner keyboard shortcuts (`1`–`6`, `Space`, `R`) to Help, updated Settings › About › Your data (`rhythms/`, optional web packs, local-only Tuner mic), and updated README.md and all 8 interface languages.

## 1.6.5 (2026-11-30)

The three Lows left by the 1.6.4 review.

- **Song export rollback (`ChordsModel.export`):** when the ChordPro cannot be written, the new PDF is
  removed with `unlinkat` on the pinned export folder, and only while it is still the file just
  written (`PrivateFolder.writeNew` now returns its identity; `PrivateFolder.removeIfSame`). Needs
  maprisma-kit v0.3.0 (additive: `FileIdentity`, `PrivateFolder.identity` / `unlink` /
  `removeIfSame`); the kit pin moves from v0.1.0 (`39c68c8`) to v0.3.0 (`1e78329`, also bringing
  v0.2.0's MicButton level ring).
- **Export folder others can change:** a folder made by hand with umask 0002 (group-writable) or
  not owned by you is still refused, but the song, notes PDF and rhythm exports now say what to do:
  "Nothing was saved: the folder ~/… can be changed by other users or is not yours. Run chmod 700
  '/home/…' (in a terminal) and try again." The folder is shown short, the command has the full
  path single-quoted for any POSIX shell (no `~`, `$` or backtick expansion). The case is recognised
  from the folder itself (not ours, or group/others can write), not from the message text, which
  is translated (8 languages; the kit's "not a private folder of yours" is now translated too).
- **Rhythm-pack download:** a host that sends `Content-Encoding: gzip` anyway works again. The body is
  inflated one bounded block at a time (`RawZLibFilter`): the compressed input and the inflated
  output are each held to the 512 KiB cap, and the download stops as soon as either is exceeded, so a
  gzip bomb never grows past it; a damaged gzip body ends the download at once with `invalid_payload`.
  Any other encoding is still refused; the request still asks for `identity`.

## 1.6.4 (2026-11-30)

The remaining Lows of the 1.6.3 review.

- **Rhythm-pack download (`rhythm.dart` → `fetchRhythmPresetsFromUrl`):** asks for an uncompressed
  body (`Accept-Encoding: identity`, `HttpClient.autoUncompress` off) and refuses an answer with any
  other `Content-Encoding`, so the 512 KiB cap counts what arrives and a gzip bomb is never inflated.
- **Notes PDF export (`notes_pdf.dart` → `saveNotesPdf`):** written through the checked, pinned export
  folder like the song and rhythm exports (refused when the folder is not yours or others can write to
  it); invisible and bidi characters are dropped from its file name.
- **Song export (`ChordsModel.export`):** when the ChordPro cannot be written, the new PDF is removed
  only while it is still the very file just written (same inode, not followed). `PrivateFolder` in the
  shared `maprisma_core_kit` has no `unlink`; it is left unchanged for the other Maprisma apps.
- **Engine test:** `progress_is_fine_grained_and_monotonic` no longer depends on the machine's speed: an
  optimised build analyses a longer song, the report count is checked whenever the run lasts long
  enough, and the gap and order checks hold at any speed (`cargo test --release` passes).

## 1.6.3 (2026-11-30)

Review fixes for the Rhythm and Tuner features (the same review as the Chords plugin for Omarchy 1.3.0).

- **Rhythm-pack download (`packages/maprisma_chords_core/lib/src/rhythm.dart` → `fetchRhythmPresetsFromUrl`):**
  - The connection goes to the address that was checked (`HttpClient.connectionFactory` with the
    looked-up address, TLS with the URL's host name), on the first URL and every redirect: a second
    DNS answer can no longer point it at this computer or the local network.
  - Only global addresses pass: IPv6 must be global unicast `2000::/3`, so NAT64 `64:ff9b::/96`,
    `64:ff9b:1::/48`, IPv4-compatible addresses and the rest are refused, as are 6to4 `2002::/16`,
    Teredo / `2001::/23`, documentation (`2001:db8::/32`, `3fff::/20`, `198.51.100.0/24`,
    `203.0.113.0/24`) and `192.88.99.0/24`.
  - At most 2048 printable ASCII characters for the URL and every redirect target; a non-ASCII host,
    spaces or control characters are refused, and `localhost.` / `*.local.` with a root dot count as
    local names. Any other failure becomes a clear error (no exception escapes). The 15 s deadline
    covers connect, TLS, headers and body; headers stay capped by `dart:io`. A TLS connection whose
    handshake ends after the download gave up is closed at once (a server that stalls the handshake
    itself keeps that one connection until it or the app closes it: `dart:io` cannot close it earlier).
  - A preset's `source_url` (imported or stored on disk) keeps only a clean https URL, and
    `source_song_id` only a library id.
  - One download at a time (Enter pressed twice starts no second one).
- **Exports:** the song's PDF and ChordPro (`ChordsModel.export`) and rhythm presets
  (`saveRhythmExport`) are now written like the notes PDF: new private files (`0600`) in the export
  folder (made `0700`, refused when it is not yours or others can write to it, pinned by its
  descriptor), `name (2)…` when a name is taken; never over an existing file, never through a
  symlink, never opening a FIFO. Rhythm export names keep spaces, lose leading dots and invisible
  characters; a saved preset's name and style are clipped like imported ones.
- **Tuner (`model.dart`):** leaving the page or hiding the window stops the microphone first (no
  longer behind the reference tone's stop); a `tuner_start` that fails or times out still sends
  `tuner_stop`; changing A4 while listening no longer reopens the microphone when it was stopped
  (Stop listening, leaving the page, hiding the window) during the restart; after the engine ended or
  the microphone stopped by itself, nothing is sent to a dead engine.
- **Rhythm:** a start answered after a newer start no longer stops the newer rhythm.
- **Imports off the UI:** dropped, chosen and downloaded rhythm files are saved on a background isolate
  (`RhythmLibrary.importInBackground`, up to 100 presets).
- **Smaller bounds:** the rhythm URL field takes at most 2048 characters; a duplicated preset's name
  stays within 80 characters; an Ask AI rhythm preset reads at most 192 strum steps.
- **README:** the rhythm folder, rhythm exports, the rhythm-pack download and the Tuner's microphone use
  are listed under *Privacy and data*.

## 1.6.2 (2026-11-30)

- **10 selectable percussion instrument sound kits on Rhythm Practice (`engine/src/rhythm.rs`, `packages/maprisma_chords_core/lib/src/rhythm.dart`, `flutter_app/lib/rhythm_page.dart`, `model.dart`):**
  - Synthesized 10 pure-Rust percussion kits (zero external samples): **Acoustic Kit**, **Cajón & Shaker**, **Latin Percussion** (Conga/Bongo/Cabasa/Clave), **Jazz Brushes & Ride**, **Electronic 808**, **Woodblock**, **Tabla & Manjira** (Baya pitch-bend, tuned Daya, Manjira hand cymbals), **Djembe & Shekere** (goblet bass/slap, gourd rattle, Agogô), **Darbuka & Riq** (Doum/Tek, tambourine zills), and **Taiko & Hyōshigi** (Ōdaiko, Shime-daiko rim, Kane, hardwood clappers).
  - Live hot-swapping during playback (`rhythm_update(kit: ...)` with zero audio-thread drops), instant preview hit when stopped, per-preset persistence in `.rhythm.json`, smart defaults across the 14 built-in grooves (e.g. Jazz Brushes for *Take Five* 5/4, Latin for Bossa Nova & Reggae, Cajón for Campfire Folk, Darbuka for 7/8 Balkan, Electronic 808 for Funk 16ths), and full 8-language translations.

## 1.6.1 (2026-11-30)

- **Hideable Practice timeline sidebar (`timeline_view.dart`, `model.dart`, `settings_store.dart`):**
  - Added a sidebar toggle button (`Hide sidebar` / `Show sidebar`) next to the Stack/Split layout toggle in the Practice timeline controls bar so you can collapse the right chord/controls dock to give the timelines full width (persisted in `timeline_sidebar`, default on).
- **Rhythm Practice in Help (`help_page.dart`):**
  - Added an animated Rhythm Practice & Grooves preview card (5/4 Groove Wheel + `D / U / X` strum strip) and the `T` Tap Tempo shortcut to the Help page across all 8 languages.

## 1.6.0 (2026-11-30)

Adds real **time signature detection** (fixing 5/4 songs like *Take Five*, 3/4 waltzes, 6/8 folk, 7/4 & 7/8 grooves), makes the **Beat timeline open and second by default** (right beneath Chords), and introduces a dedicated **Rhythm Practice** page (`Rhythm` / `Rhythmus`, `Ctrl+5`) plus **Rhythm Preset management in Library** and **Ask AI**.

- **Automatic time signature detection & per-song override (`engine/src/analysis/meter.rs`, `chords.rs`, `song.dart`, `beat_lane.dart`, `sheet_page.dart`, `notation_lane.dart`, `notes_pdf.dart`):**
  - Detects `2/4`, `3/4`, `4/4`, `5/4`, `6/8`, `7/4`, and `7/8` using beat-synchronous chroma self-similarity, chord-change periodicity, and drum/onset autocorrelation; aligns Beat 1 across the detected meter (`downbeat_phase`).
  - Clickable time signature selector (`5/4 ▾`) in the Beat lane header and Sheet page lets you override any existing song immediately (persisted in `practice.json`), updating Beat, Practice, Notation, and Notes PDF dynamically.
  - Beat timeline is now **open and second by default** (right beneath Chords).
- **Rhythm Practice page & real-time Rust sequencer (`engine/src/rhythm.rs`, `packages/maprisma_chords_core/lib/src/rhythm.dart`, `flutter_app/lib/rhythm_painter.dart`, `flutter_app/lib/rhythm_page.dart`):**
  - Sample-accurate pure-Rust `cpal` rhythm sequencer with synthesized Kick, Snare, Closed/Open Hi-Hat (with choke), Accent/Beat/Sub Click, and Karplus–Strong Guitar `D` / `U` / `X` strums with live chord voicings, swing, count-in bars, Speed Trainer BPM ramp, click-free fade-out on stop/restart, and hot live updates (`rhythm_update`, `rhythm_preview_hit`).
  - Responsive full-page stage featuring an animated Circular Groove Wheel / Beat Radar and Strumming Hand Pendulum, Tap Tempo (`T`), interactive 5-lane step sequencer, 14 built-in rhythm presets (including *Take Five 5/4*, *Waltz 3/4*, *Folk 6/8*, *Balkan 7/8*, *Reggae*, *Bossa Nova*, *Funk 16ths*, *Blues Shuffle*), Save As, and `.rhythm.json` import/export.
  - **Song rhythm extraction:** extract a playable rhythm preset directly from any imported video/song via the Beat lane header or Library song menu.
  - **Ask AI rhythm presets:** rhythm coaching answers can include a playable preset card with Audition, Save to Library, and Save & Practice.
  - **Web Rhythm Packs & URL import:** 4 curated downloadable rhythm packs plus safe HTTPS URL import (HTTPS-only, loopback/private-IP blocking, 512 KiB streaming cap).
  - **Extended Library (`library_page.dart`):** `Songs` | `Rhythms` segmented switcher with mini groove strip previews, source/favourite filters, play/delete/undo, and export.
  - Note: inserting **Rhythm** after Tuner shifts `Ask AI` → `Ctrl+6`, `Help` → `Ctrl+7`, `Settings` → `Ctrl+8` (updated in Help › Keyboard shortcuts).
- **Full-page responsive Tuner polish (`tuner_page.dart`, `tuner_painter.dart`):** cards and instrument animations expand to fill the page and auto-adjust smoothly on smaller windows.
- **Translations:** 81 new UI strings across all 8 languages (`en`, `de`, `fr`, `es`, `it`, `pt`, `nl`, `pl`).
- **Tests:** engine 234 (0 clippy warnings), core 261 (0 analyzer issues), app 305 (0 analyzer issues).

## 1.5.0 (2026-11-30)

Adds an optional **Beat timeline lane** in Practice (with bar starts, beat numbers, off-beat `&` markers, and a plain-language "What is a beat?" guide) and a new **Tuner** (`Stimmen`) category page with bespoke animated instrument tuning stages for **Guitar**, **Violin**, and **Bass** backed by live PipeWire microphone pitch detection and synthesized reference tones.

- **Optional Beat timeline lane (`beat_lane.dart`, `timeline_view.dart`, `settings_page.dart`, `song.dart`):**
  - New optional `Beat` lane (`timeline_beat`, default off), toggleable from the Practice Timelines dock (`Beat` pill), the lane card header, or **Settings › Beat timeline**.
  - Aligns Beat 1 (bar start) to real detected downbeats via `downbeatPhase`, showing bar numbers, glowing Beat 1 downbeat diamonds/pillars, Beats 2–4 pulse nodes, `&` off-beat midpoint markers, and a play-line beat bloom ring (respecting reduced motion).
  - Includes a compact built-in beginner legend strip (`1 Bar start · 2 3 4 Beat · & Off-beat`), a live BPM badge + 4-dot beat meter in the card header, and a **`?` ("What is a beat?")** info button and dialog.
  - All timeline grids (`paintTimelineGrid`) now align bar lines to real detected downbeats.
- **Animated Tuner category page (`tuner_page.dart`, `tuner_painter.dart`, `home.dart`, `model.dart`, `packages/maprisma_chords_core/lib/src/tuner.dart`):**
  - New top-level sidebar category **Tuner** (`--page tuner`, always enabled without needing a song open). Leaving Tuner or hiding the window stops microphone capture and any reference tone automatically.
  - Note: inserting **Tuner** after Practice shifts `Ctrl+4` to Tuner (`Ask AI` → `Ctrl+5`, `Help` → `Ctrl+6`, `Settings` → `Ctrl+7`; updated in Help › Keyboard shortcuts).
  - Bespoke studio-lit animated `CustomPainter` stages for each instrument:
    - **Guitar**: 3+3 headstock, truss-rod bell, nut/frets, 6 progressive strings, and 6 interactive animated tuning pegs with directional `↑ Tighten` / `↓ Loosen` arcs.
    - **Violin**: carved spiral volute scroll, ebony pegbox, 4 tapered wooden pegs with ivory pips, fretless fingerboard, and a glowing rosined bow-stroke shimmer across the active string.
    - **Bass**: asymmetric 4-in-line (and 4+1 for 5-string `B0–G2`) headstock with chrome cloverleaf tuning keys, coiled heavy strings, and wide-amplitude standing waves.
  - Smooth spring-damped cents arc gauge (`−50¢ .. +50¢`), emerald harmonic lock-in orb & ripple after a 350 ms hold, per-string `Tuned ✓` progress, built-in tuning presets (Standard, Drop D, Half-step down, Open G, DADGAD, Cross A, GDAD, 4- & 5-string Bass), concert pitch `A4` (`430–450 Hz` with `432 / 440 / 442` quick presets), Auto/Manual string lock, Repeat reference tone, keyboard shortcuts (`1`–`6`, `Space`, `R`), and full `C D E` / German `H` / Solfège note naming support.
- **Audio engine (`engine/src/tuner.rs`, `engine/src/tone.rs`, `engine/src/capture.rs`, `engine/src/engine.rs`):**
  - Pure-Rust YIN pitch detector over PipeWire default microphone capture (`tuner_start` / `tuner_stop`, emitting `tuner` events every ~45 ms from Bass `B0` 30.9 Hz up to Violin `E5+`, no external programs).
  - Pure-Rust instrument-authentic reference tone synthesis (`play_tone` / `stop_tone` via `cpal` — Karplus–Strong guitar, 8-harmonic bowed violin with subtle vibrato, warm deep bass) with click-free 10 ms crossfades.
- **Translations:** 51 new UI strings across all 8 languages (`594 keys, 0 problems`).
- **Tests:** engine 200 (0 clippy warnings), bar 15, core 243 (+9 tuner & `downbeatPhase` tests), app 297 (+9 beat lane & tuner widget tests).

## 1.4.1 (2026-11-29)

- **Practice bottom play line (`home.dart`, `practice_page.dart`, `theme.dart`):**
  - Floating notices (`SnackBar`) — including one already open from the Library such as Delete › *Undo* when switching straight to Practice — now live inside the page pane and always sit cleanly above the Practice bottom play line (`Scaffold.bottomNavigationBar`), clearing both single-line and wrapped two-line transport bars without covering the play controls or the left sidebar.
  - Raised the single-line transport width threshold for the 5-preset wide speed range so the seek slider stays spacious alongside all controls.
  - Styled `SnackBarThemeData` with explicit `closeIconColor` (`onSurfaceVariant`), `actionTextColor` and 16 px `insetPadding`, making the close `×` icon clearly visible in dark mode too.
- **KDE Plasma & COSMIC compatibility (`my_application.cc`, `app.dart`, `window.dart`, `open_uri.dart`, `bar/src/applet/main.rs`):**
  - GTK3 header bar now follows live KDE/COSMIC palette changes, Light/Dark toggles and App Skins via a `GtkCssProvider` (`titlebar` sends `{dark, background, foreground, border}`), instead of staying stuck on startup `colors.css`.
  - `window_geometry` checks GTK3's per-edge tiling state flags (`TOP/RIGHT/BOTTOM/LEFT_TILED`) alongside `TILED` for KDE/COSMIC edge tiling.
  - `openUriWithPortal` guards `DBusClient.session()` inside `try` so a missing or malformed session bus address returns `false` cleanly instead of throwing.
  - COSMIC panel applet adapts its tooltip position to the panel anchor (`Top`/`Bottom`/`Left`/`Right`).
- **Tests:** app 288 (+3 regression tests in `practice_test.dart`), core 234.

## 1.4.0 (2026-11-29)

The **Library** can be filtered and grouped by **artist, style and your own categories**, with scrollable group cards for big libraries; and an optional **Practice speed range** (50–100 % stays the default, 40–120 % can be chosen in Settings).

- **Library: filter and group (`library_page.dart`, `library_groups.dart`, `model.dart`, `settings_store.dart`, `labels.dart`, `translations/`):**
  - Three drop-downs next to the search and the chips — **Artist**, **Style**, **Category** — each with *All* and the values the library has, with their song counts. They combine with the search text and the chips and are remembered (`library_filter_artist`, `library_filter_style`, `library_filter_category`; a value no song has any more is cleared).
  - **Group by** None (the flat list, default) / Artist / Style / Category (`library_group`): one **group card** per group with its name (a style translated, a category with its colour dot), the song count and a collapse chevron. Collapsed cards are remembered per kind and name (`library_collapsed_groups`, at most 500). Groups are sorted A–Z (categories in their own order), *No artist / No style / No category* last, empty groups are not shown, the current sort applies inside a card, and a song in several categories is in each of their cards.
  - A card with more than 8 songs **scrolls on its own** (about 8 rows high); the page scrolls between the cards. The list is built from slivers: only the rows and cards in view are built, so a library of 1 000+ songs opens at once.
  - **⋮ › Style…**: the 20 built-in styles (Rock … Other, shown translated), an own style (1–40 characters) or None. **⋮ › Categories…**: a check list of the categories with *New category…* inline (at most 20 per song). Song rows show the style and the categories.
  - **Category › Manage categories…**: add, rename, colour (11 colours or the accent), reorder (up/down) and delete — deleting asks first and says how many songs lose the category.
  - Style from the file: an imported audio file's **genre tag** becomes its style (a known genre maps to a built-in style — "Hard Rock" → Rock, "R&B" → Soul / R&B — anything else short and printable is kept as own text). A song looked up with **Ask AI** keeps the style the AI names.
  - 70 new texts in all 8 languages (544 keys).
- **Library format (`maprisma_chords_core`, shared with *Chords* for Omarchy, see `docs/library-groups.md`):**
  - `entry.json` gets the optional `"style"` (a built-in key or own text) and `"categories"` (category ids, at most 20; unknown ids are ignored when shown and dropped on the entry's next write). Broken values read as none, never as a broken entry.
  - `<library>/categories.json` — `{"version": 1, "categories": [{"id": "c-…", "name": "…", "color": "#rrggbb" | null}]}`, at most 200, unique names in any case, file order = display order — written atomically, 0600, under the library lock; read bounded and never through a symlink. A broken file reads as no categories and is neither pruned against nor overwritten until the categories are changed. Deleting a category takes it off every song in one locked pass.
  - `SongLibrary`: `readCategories`, `addCategory`, `renameCategory`, `setCategoryColor`, `moveCategory`, `deleteCategory`, `setStyle`, `setCategories`, `list(artist:, style:, category:)`; `groupEntries`, `libraryFacets`, `styleFromGenre`, `normalizeStyle` (new `styles.dart`).
  - CLI: `library list --artist A --style S --category <id|name> [--group artist|style|category]`, `library style <id> <style|none>`, `library categories <id> <id|name>…|none`, `library category list|add <name> [--color #rrggbb]|rename|color|delete`.
  - Ask AI song look-up: the prompt's schema has an optional `"style"` from the closed built-in list; a style outside it is dropped, never the whole answer.
- **Engine (`engine/src/decode.rs`, `engine.rs`):** the `load` reply of a local file carries an optional `"genre"` — the file's genre tag (ID3 `TCON`, Vorbis `GENRE`, MP4 `©gen`/`gnre`, …), trimmed, control characters dropped, at most 80 characters, only when there is one (never for YouTube or Listen). Additive; `EngineLoadResult.genre` in the core.
- **Practice speed range (`settings_page.dart`, `settings_store.dart`, `model.dart`, `practice_page.dart`, `app.dart`, `translations/`):**
  - New **Settings › Practice and export › Practice speed range** (`practice_speed_range`): **50–100 % (normal)**, the default, or **40–120 % (wide)** — slower for hard passages, faster to push yourself; the pitch stays the same. Translated in all 8 languages.
  - Practice's 5 % steps, presets (wide: 40/50/75/100/120 %, normal keeps 50/75/100 %), `[` `]` / `−` `+` keys and the BPM label follow the chosen range; **Default speed** offers the range's presets.
  - Back to normal, a speed outside 50–100 % plays clamped into it; `practice.json` keeps the song's own speed (no needless rewrite), so widening the range again brings it back. A saved 40–120 % speed opens clamped the same way.
  - Engine: `speed` accepts `factor` 0.4…1.2 (was 0.5…1.0). Every speed except 1.0 goes through WSOLA with the same frame, hop and search sizes (the source hop is 0.4–1.2 × half a frame, always overlapping). Output for 0.5…1.0 is sample-for-sample identical to 1.3.0 (checked over 12 speeds, mono and stereo, with and without an A–B loop).
  - Core: `PracticeState` keeps speeds 0.4…1.2 (`practiceSpeedMin`/`practiceSpeedMax`); `EngineClient.setSpeed` and `FakeEngine` check `engineSpeedMin`…`engineSpeedMax` (0.4…1.2).
- **Review fixes (Antigravity, round 2):**
  - The Library keeps its songs in memory: search, sort, the chips, the drop-downs and Group by filter, sort and group that list without touching the disk (before, every keystroke and click read every `entry.json` three times). The library is read again — one pass, with the disk usage from the same listing — after a change (add, delete, Undo, rename, tags, style, categories, favourite) and when the window comes back (changes from the CLI or *Chords*, see round 3); playing a song updates its *Last played* in memory. `SongLibrary.queryEntries` is `list()`'s search, filters and sort over entries already read; `totalSizeBytes(ids:)` measures listed entries.
  - `library category list` counts all categories in one pass (`SongLibrary.categorySongCounts`), not one library scan per category.
  - The CLI resolves category names under the library lock that makes the change: `library categories <id> <name>…` (`setCategories(…, byName: true)`) and `library category delete <name>` (`removeCategory`, which returns the category and the song count), so a rename meanwhile can't send the change to another category.
  - Mutators return the entry as written (category ids that are gone pruned), so the CLI's JSON matches `entry.json`; deleting a category reads `categories.json` once, not once per song.
  - Artist groups sort by the artist as written (an artist called "other" no longer sorts as the translated style *Other*); a language change re-sorts style groups at once.
  - Drop-down menus are built when they open; category and facet look-ups use maps.
  - A category deleted elsewhere while a dialog is open is said in words ("This category no longer exists…", all 8 languages) instead of the raw message with its id.
  - `parseCategoriesJson`: an item skipped for a repeated name no longer takes its id from a later valid item. Engine `clean_tag` streams the tag and copies at most 80 characters of a huge one.
- **Review fixes (Antigravity, round 3):**
  - Outside changes (the CLI, *Chords*) are seen while the window stays visible: coming back to the window after the focus was elsewhere reads the library again — at most once a second (a focus that comes and goes reads once more when the second is over), never while an import runs (it reads the library when it ends) — and every second start does (a song the CLI just added opens and is in the list). Before, only a hidden window read it again.
  - A row deleted from outside opens nothing (no longer the song open before), and **Delete**, **★**, **Remove audio** and **Find the chords again** on it read the library again so the row goes. Opening a song takes its entry as it is on disk into the list; a song the list doesn't have yet reads the library again.
  - The deferred *Last played* update is dropped when the list was read or changed since (it already has the play time), so it can't bring back an older entry.
  - A failed disk-usage measure keeps the last value, and a failed listing keeps the list as it was; neither clears the remembered Artist, Style or Category filter any more.
- **Tests:** engine 162, core 234, app 285.

## 1.3.0 (2026-11-29)

**Export notes PDF** for a selected instrument, an **Ask AI** switch with a token hint, Practice speed in 5 % steps with count-in and loop keys, and a review pass over engine, core and app (fixes ported from its Python sibling *Chords* for Omarchy).

- **Export notes PDF (`notes_quantise.dart`, `notes_pdf.dart`, `notes_export.dart`):**
  - New **Export notes PDF…** on the Sheet and in the Library ⋮ menu: pick a detected instrument or the lead line and get printable sheet music — the Practice clef for that instrument, key signature, 4/4, bar lines, chord names, notes quantised to a 16th grid on the song's beats, ties over bar lines, rests, beams and flags, and a tab staff for guitar and bass. Saved as `<title> – <instrument>.pdf` in `~/Documents/Maprisma Chords`, never over an existing file.
- **Ask AI switch and token hint (`ai_settings.dart`, `settings_page.dart`, `ask_ai_page.dart`, `model.dart`):**
  - **Settings › AI › Ask AI** is automatic until you switch it: on while an AI agent (pi, Claude Code, Codex, …) or a local LLM is ready, off when none is. Your own choice is kept. When off, nothing is sent and the Ask AI entries are disabled.
  - The Ask AI page shows what a question costs — an online agent's tokens or plan limits, or "runs on this PC, no tokens" for a local LLM — with ✕ (this run) and **Don't show again** (Settings › AI › Token hint brings it back). Enter in the Library's quick-add field only searches; asking the AI always needs the button.
- **Practice (`practice_page.dart`, `timeline_view.dart`):**
  - Speed from 50 to 100 % in 5 % steps with the 50/75/100 presets and the effective BPM; optional visual **count-in** (Settings › Practice); keys `[` `]` / `−` `+` for speed, **L** to set A, B and clear the loop, Shift+L, Home/R to restart; drag across the Big chord lane or Shift+drag on a Timeline lane to set an A–B loop snapped to whole chords; focused buttons keep Space, Enter and the arrows; tooltips name their keys.
- **App (`home.dart`, `library_page.dart`, `sheet_page.dart`, `pdf_export.dart`, `desktop_dbus.dart`, …):**
  - **Open audio file…** (Ctrl+O, and on the empty Library) through the desktop portal's file chooser; Ctrl+? shows the shortcuts, Ctrl+W hides the window, Ctrl+1…6 switch pages; the sidebar becomes an icon rail below 900 px.
  - Imports are never lost: a failed or timed-out analysis keeps the song with **Find the chords again**; a desktop notification tells you when a song is ready while the window is hidden. **Find the chords again** on an edited sheet asks **Keep my sheet** / **Replace the sheet**; **Remove audio** asks first and says how much space it frees.
  - Light appearance: accent-coloured text now has at least 4.5:1 contrast. Sheet PDF: long lines are split by columns, headings stay with their first block.
- **Engine (`engine/src`):** input samples with NaN, ±Inf or extreme values are cleaned before analysis (one Inf sample no longer wipes out tempo and beats); cancel always wins and also works while saving a Listen recording (nothing is left on disk); `load` refuses FIFOs and devices instead of blocking; YouTube audio is streamed to disk with progress; analysis progress comes at least every 250 ms; beat helpers are O(n log n) for 120-minute tracks; the instrument model must be a regular file of at most 64 MiB. Results for normal input are byte-identical to 1.2.9.
- **Core (`maprisma_chords_core`):** library writes hold a lock and roll back on failure; `audio_file` names are validated; the audio copy streams with a cap that follows **Maximum import length**; engine timeouts count time without progress and send `cancel`; JSON with non-finite numbers is refused; the local-LLM path and Ask cancel are race-free.
- **Tests:** engine 154, core 208, app 257.

## 1.2.9 (2026-11-29)

Configurable **Note capture** level in **Settings › Practice and export** (`Max`, `High`, `Standard` — default `Max`).

- **Note Capture Setting (`settings_page.dart`, `settings_store.dart`, `model.dart`, `app.dart`, `translations/`):**
  - Added a **Note capture** selector under **Settings › Practice and export** with three levels — **`Max`** (default, full-density capture for fast runs and dense mixes), **`High`** (balanced), and **`Standard`** (cleaner conservative lead capture) — translated across all 8 languages (`395` keys).
  - Changing **Note capture** persists immediately, automatically refreshes the open song's notes in the background, and records the active capture level in `analysis.json` (`melody.capture`) so previously analysed songs also stay in sync when opened.
- **Engine Capture Profiles (`melody.rs`, `engine.rs`, `maprisma_chords_core`):**
  - Added `CaptureLevel` (`standard` / `high` / `max`) across the JSON-lines protocol (`analyse` and `melody` commands, plus `Melody.capture` JSON round-trip) scaling ensemble voicing prominence, fast-run pitch splitting, onset/fade gates, and 2nd/3rd-guitar recovery passes.
- **Uniform Practice Card Sizing & Compact Interval Bar (`timeline_view.dart`):**
  - Unified all expanded timeline lane cards (`Chords`, instrument tabs, `Notation`, `Bass`, `Drums`) to the exact same height across both stacked and 2-column split layouts so rows and columns align cleanly without uneven heights.
  - Shrunk the `Live · 2 s · 4 s · 8 s · 16 s` interval bar to match the right sidebar's exact width and aligned it flush above the right sidebar.

## 1.2.8 (2026-11-29)

Full-density note capture on dense multi-instrument mixes (`melody.rs` v11), fixed automatic melody refresh on open, and `8 s` default timeline interval.

- **Full-Density Note Capture (`melody.rs` v11):**
  - Tightened ensemble voicing (`prom_on = 1.16`, `prom_off = 1.04`), fast-run splitting (`40 ms` min note & pitch split), onset sensitivity (`onset_z = 1.8`), and legato fade tolerance (`fade_ratio = 0.40`) plus matching 2nd/3rd-guitar recovery thresholds so fast runs and chord-melody phrases are captured continuously (on *Entre dos aguas*: `782 → 2,724` guitar notes, `82` notes in the `1:00–1:10` window; *Take Five*: Keys `941 → 1,360` notes; *Lotus Feet* duet: `881` notes across Guitar 1 & Guitar 2).
  - Sliced very long continuous guitar runs (`>18` notes) into 12-note sub-phrases inside `split_multiple_guitars` so continuous dual/triple guitar exchanges still separate cleanly.
- **Fixed Auto-Refresh Version Guard (`model.dart`):**
  - Unified `open()` and `_runMelody()` onto a single `ChordsModel.currentMelodyVersion` (`11`) constant, fixing a stale `< 5` check inside `_runMelody()` that previously prevented existing library songs (`v5–v9`) from auto-updating when opened.
- **Default Timeline Interval `8 s` (`settings_store.dart`, `model.dart`, `settings_page.dart`):**
  - Set the default Practice timeline interval to **`8 s`** while keeping **`Live (0 s)` · `2 s` · `4 s` · `8 s` · `16 s`** selectable in Practice and Settings.

## 1.2.7 (2026-11-29)

Dense-mix & fast-run melody note capture (`melody.rs` v10), simultaneous Dual & Triple Guitar (`Guitar 1` / `Guitar 2` / `Guitar 3`) separation and recovery, and `4 s` default Practice timeline interval.

- **Dense-Mix & Fast-Run Note Capture (`melody.rs` v10):**
  - Relaxed voicing prominence, fast-run pitch-split window (`60 ms`), onset flux, and legato fade gates automatically when a band/percussion rhythm section is detected, recovering missed notes in dense recordings (on Paco de Lucía's *Entre dos aguas*: **Guitar 1** `782 → 1,381` notes, **Guitar 2** `152 → 1,083` notes) while keeping solo-guitar chord rejection untouched.
- **Simultaneous Dual & Triple Guitar (`Guitar 1` / `Guitar 2` / `Guitar 3`) (`melody.rs`, `mixer.rs`, Flutter UI):**
  - Added strict 3-cluster stereo-pan + timbre splitting (`Guitar 1`, `Guitar 2`, `Guitar 3`) for 3-guitar trios without falsely splitting solo or dual guitarists.
  - Added harmonic-subtraction recovery passes (`recover_second_guitar` and `recover_third_guitar`) so simultaneously playing 2nd and 3rd guitars stay populated instead of disappearing beneath the lead guitar, plus full `guitar3` mute channel, 6-string tab lane, notation clef, and 8-language translations.
  - Bumped `MELODY_CLASSIFIER_VERSION` to `10` so existing library entries auto-refresh on open.
- **Default Timeline Interval `4 s` (`settings_store.dart`, `model.dart`, `settings_page.dart`):**
  - Changed the default Practice timeline interval to **`4 s`** (while keeping **`Live (0 s)` · `2 s` · `4 s` · `8 s` · `16 s`** selectable in Practice and Settings).

## 1.2.6 (2026-11-29)

Live (`0 s`) and `2 s` Practice timeline zoom intervals, configurable and persisted in Settings (default: `Live (0 s)`).

- **Live (`0 s`) & `2 s` Timeline Intervals (`timeline_view.dart`, `model.dart`, `settings_store.dart`, `settings_page.dart`, `app.dart`):**
  - Expanded the top-right Practice timeline interval switcher to **`Live` (`0 s`) · `2 s` · `4 s` · `8 s` · `16 s`**, with `Live (0 s)` defaulting to an immediate real-time 1 s view.
  - Persisted `timeline_seconds` (default `0`) and added a matching **Timeline interval** choice under **Settings › Practice and export** across all 8 languages.

## 1.2.5 (2026-11-29)

Hand-percussion & acoustic/flamenco Bass detection (e.g. Paco de Lucía's *Entre dos aguas* and Zakir Hussain's tabla on *Lotus Feet*), inline per-instrument Notation filtering, and 4-string Bass chord previews across Practice and Sheet.

- **Percussion / Hand-Drums & Standalone Bass Detection (`tagger.rs`, `band.rs`, `melody.rs` v9):**
  - Expanded neural percussion tagging (`Percussion`, `Drum`, `Tabla`, plus `Drum machine` in `IDX_DRUMS`) so bongos, congas, cajón, and tabla tracks reliably unlock the Drums/Percussion lane (`Entre dos aguas`: `0 → 2,701` hits; *Lotus Feet* trio with Zakir Hussain: `0 → 3,056` hits) while keeping solo/duo acoustic guitar tracks at zero false drums.
  - Separated `allows_drum_kit()` from `allows_drums()` and added `allows_bass_with_dsp(dsp_bass_standalone)` so acoustic/flamenco recordings with real electric bass (`Entre dos aguas`: `0 → 742` bass notes) are detected accurately while percussion-only trios without bass (*Lotus Feet* with Zakir Hussain) never produce fake bass from low tabla strokes.
  - Bumped `MELODY_CLASSIFIER_VERSION` to `9` so existing library songs auto-refresh on open.
- **Inline Per-Instrument Notation Filter (`timeline_view.dart`, `model.dart`):**
  - Added an inline per-instrument selector (`Auto | All | Guitar 1 | …` pills when wide, compact dropdown chip when narrow or >4 instruments) directly in the **Notation** lane header, synced with the right sidebar filter and automatically following a single pitched instrument when grouped with Drums.
- **4-String Bass Chord Preview (`bass_diagram.dart`, `timeline_view.dart`, `practice_page.dart`, `sheet_page.dart`, `settings_store.dart`):**
  - Added a playable 4-string Bass (`E A D G`) chord/arpeggio diagram (`BassChordDiagram` & `BassChordPainter`) with root highlights, finger numbers, base-fret indicators, and left-handed mirroring.
  - Extended the `[Guitar | Piano | Bass]` switch across the Chords timeline lane header, right sidebar dock, Big Chord view, Sheet chord gallery, and Sheet chord preview panel, persisted in `chord_mode`.

## 1.2.4 (2026-11-29)

Live-updating timeline tooltips with remaining-time countdown, inline hide symbol button, and an optional Settings toggle.

- **Live-Updating Timeline Tooltips (`timeline_view.dart`, `model.dart`):**
  - Cached per-instrument activity spans in `PracticeController` (invalidated automatically on retime/reanalysis) and converted `_EmptyWindowJumpOverlay` into a stateful listener subscribed to both `TimelineClock` and `PracticeController` so tooltips always stay in sync across playback, scrubbing, seeking, zoom changes, and reanalysis without 60 fps rebuild thrash.
  - Added a live countdown (`(in m:ss)`) on the next-phrase jump chip (e.g. `Next Saxophone · 3:18 (in 0:36) ▸`) that ticks down every second as the track progresses.
- **Optional Timeline Tooltips in Settings & Inline Hide Symbol (`settings_store.dart`, `settings_page.dart`, `practice_page.dart`, `timeline_view.dart`):**
  - Added the **Timeline tooltips** (`timeline_tooltips`, default `true`) switch in **Settings › Practice and export** across all 8 languages.
  - Added a compact hide icon button (`Icons.visibility_off_outlined`) directly on each timeline tooltip pill so you can dismiss them in one click and re-enable them anytime in Settings.

## 1.2.3 (2026-11-29)

Accurate Bass & Drums detection on 3/4 jazz waltzes and vintage hard-panned stereo recordings (such as John Coltrane's *My Favorite Things*), plus an independently scrollable lane section keeping the right sidebar and bottom play bar pinned.

- **Jazz Waltz Drums & Vintage Stereo Double Bass Detection (`tagger.rs`, `band.rs`, `melody.rs` v8):**
  - Unified `band.rs`'s `neural_drums` gate directly with `tagger.allows_drums()` so 3/4 jazz waltz drums and swing rides (e.g. Elvin Jones on *My Favorite Things*, `p95 = 0.24 / max = 0.37`) pass cleanly instead of being blocked by the 4/4 beat-lock threshold (`0 → 4540` drum hits).
  - Extended `tagger.allows_bass()` for drum-kit ensembles (`allows_drums() && bass.max >= 0.15 && bass.p95 >= 0.05`) so hard-panned 1960s stereo acoustic double bass (`0 → 1188` bass notes, `99 %` coverage on *My Favorite Things*) is detected cleanly while keeping solo guitar and guitar/violin/tabla recordings at zero false Bass or Drums.
  - Bumped `MELODY_CLASSIFIER_VERSION` to `8` so existing library entries auto-refresh on open.
- **Independently Scrollable Timeline Lane Section (`timeline_view.dart`):**
  - Pinned top timeline controls, the right sidebar chord/filter/mute dock (with its own internal scroll if needed), and the fixed bottom play line while wrapping the timeline lanes section itself in an always-available interactive `Scrollbar + SingleChildScrollView` whenever lanes exceed the viewport height.

## 1.2.2 (2026-11-29)

Simultaneous Piano/Keys accompaniment recovery underneath lead solos and symbol-only Play/Pause transport controls.

- **Simultaneous Keys (Piano) Accompaniment Recovery (`melody.rs` v7):**
  - Added `recover_keys_accompaniment`, which subtracts the active lead voice's fundamental and harmonics (`k = 1..=7`) from the pre-computed STFT peaks and tracks the simultaneous mid-register piano comping voice (`C3–E5`) whenever a louder solo instrument (such as Saxophone on *Take Five* or Guitar/Flute on *Stella by Starlight*) plays on top.
  - Verified on *Desmond: Take Five (Live in Belgium, 1964)*: Keys notes increased from `263` → `941` (`0` → `68` notes in the `1:25–1:45` saxophone solo window) so the **Keys (Tasten)** lane stays continuously populated while the piano plays; existing library entries auto-refresh to `v7` on open.
- **Symbol-Only Play / Pause Button (`practice_page.dart`):**
  - Replaced the wide text Play/Pause button on the fixed bottom play line with a compact filled `▶` / `⏸` icon button (with localized Play/Pause/Starting tooltip), giving extra horizontal room to the seek bar and matching the Restart/Prev/Next symbols.
- **Reanalyse Menu Item in Piece Library (`library_page.dart`, `model.dart`, `library.dart`):**
  - Placed a prominent **Reanalyse** action right near the top of every audio/YouTube/file piece's library menu, forwarding your configured maximum import length, running full chord + neural instrument + melody + band reanalysis, and refreshing the library entry immediately.

## 1.2.1 (2026-11-29)

Whole-page timeline scrolling, Drums & Bass lanes open by default, and a unified fixed bottom play bar that notices never obscure.

- **Fixed Bottom Play Bar with Integrated Play Symbols (`practice_page.dart`, `home.dart`):**
  - Placed Play/Pause, Restart, Previous, and Next chord controls directly onto the fixed bottom play line alongside the seek bar, tempo/speed selectors, A–B loop, and view switcher so the playback symbols stay pinned and visible at the bottom at all times.
  - Raised floating `SnackBar` notifications above the fixed bottom bar on Practice so undo/info toasts never cover the playback buttons.
- **Whole Timeline Lane Page Scrollable (`timeline_view.dart`):**
  - Unified the entire Practice timeline page (controls, instrument lanes, and right sidebar dock) inside a single smooth `SingleChildScrollView` with an always-visible interactive scrollbar (eliminating competing nested scroll views and clipped cards).
- **Drums & Bass Lanes Open by Default (`settings_store.dart`, `model.dart`):**
  - Defaulted `timeline_drums` and `timeline_bass` to `true` so detected Drums and Bass timelines appear open immediately alongside Chords and melodic instruments; added `timeline_lane_order` validation to `SettingsStore`.

## 1.2.0 (2026-11-29)

Accurate Piano/Saxophone/Bass/Drums recognition on non-guitar jazz ensembles (such as *Take Five*), Guitar/Piano chord diagram switch directly on the Chords timeline lane, and drag-and-drop lane reordering.

- **Non-guitar Piano & Jazz Drum Kit Recognition (`tagger.rs`, `melody.rs` v6, `band.rs`):**
  - Removed the unconditional Guitar fallback in neural instrument gating and excluded the generic `Bowed string instrument` AudioSet class (`189`, which previously fired on Double Bass) from `Violin`.
  - When a recording has no guitar and ensemble piano evidence is present, `Keys` (Piano) is selected cleanly instead of inventing a false Guitar part; relaxed the 4/4 beat-lock drum gate when the neural tagger strongly confirms a drum kit so 5/4 swing jazz drums and drum solos are detected accurately.
  - Verified 5/5 on real recordings: *Take Five (Dave Brubeck Quartet)* now detects **Saxophone**, **Keys (Piano)**, **Bass**, and **Drums** with zero false Guitar or Violin, while *Lotus Feet (Ponty)*, *Lotus Feet (Paco)*, *Stella by Starlight (Berklee)*, and *LOTUS FEET Guitar Lesson* remain 100 % accurate. Existing library songs automatically refresh to `v6` on open.
- **Guitar / Piano Switch on the First Chords Timeline Lane (`timeline_view.dart`):**
  - Added a compact `[Guitar | Piano]` switch directly in the **Chords** timeline lane header (synced with the right sidebar chord dock and persisted across sessions).
  - `ChordsLanePainter` now renders crisp 2-octave **Piano keyboard chord diagrams** (with lit chord tones and root markers) or **Guitar fretboard diagrams** directly inside every chord block on the timeline.
- **Drag-and-Drop Timeline Lane Reordering (`timeline_view.dart`, `model.dart`):**
  - Every timeline lane card now has a drag handle (`Drag to reorder`) supporting drag-and-drop reordering in both stacked and side-by-side split layouts without interfering with horizontal playback scrubbing, persisted in `timeline_lane_order`.

## 1.1.0 (2026-11-29)

AI song lookups with real importable YouTube videos/streams and scrollable multi-instrument timelines for every selected instrument.

- **AI Song Lookup & Importable Videos/Streams (`youtube.rs`, `engine.rs`, `suggested_videos_card.dart`):**
  - Asking AI for a song (e.g. *Blowin’ in the Wind – Bob Dylan* or *Take Five – Dave Brubeck*) now fetches real, verified YouTube videos/streams via pure-Rust Innertube HTTPS search (zero external binaries, zero hallucinated LLM URLs, automatic filtering of livestreams, Shorts `< 45 s`, duplicates, and videos over your configured max length).
  - Displays a **Videos & streams to import** card directly beneath the chord sheet with title, channel, duration, **Open in browser**, and 1-click **Import** (or **Open** if already in your library, with inline progress indicator, artist metadata preservation, per-query caching, and clear offline error + **Retry** recovery).
  - Free-text coaching questions under Chords, Rhythm, and Practice remain strictly private and never trigger YouTube searches.
- **Scrollable Multi-Instrument Timelines (`timeline_view.dart`, `model.dart`):**
  - The right replay sidebar **Instrument** filter now supports **All** and multi-select toggling across all detected instruments (`Guitar`, `Guitar 1`, `Guitar 2`, `Violin`, `Flute`, `Keys`, `Saxophone`, `Trumpet`, `Bass`, `Drums`).
  - Displays a dedicated, collapsible related timeline lane for every selected instrument (or all instruments when **All** is active) in a smoothly scrollable viewport with a visible scrollbar, comfortable lane heights, pinned narrow-window controls, persistent lane auto-open when focusing Bass/Drums, and safe Notation clef fallback when focusing Drums alone.

## 1.0.0 (2026-11-29)

First stable release of **Maprisma Chords** — featuring pure-Rust offline neural multi-instrument recognition, treble-band duet recovery, accurate per-piece instrument filters, and per-instrument mutable audio channels on the right sidebar.

- **Bundled pure-Rust neural instrument tagger (`EfficientAT mn10_as`, MIT, `tract-onnx`):** runs 100 % offline with zero C++ or Python runtimes on exact 128-bin Kaldi log-mel spectrograms (`32 kHz`, 10 s sliding windows) in 1–5 s on CPU, identifying which instruments are genuinely playing in every piece and when each instrument is active.
- **Accurate multi-instrument timelines & filters (`melody.rs` v5 + `band.rs`):**
  - *Lotus Feet (John McLaughlin & Paco de Lucía):* detects **Guitar 1** & **Guitar 2** only (with stereo pan azimuth + timbre clustering; eliminates false Bass & Drums).
  - *Lotus Feet (John McLaughlin, Jean-Luc Ponty, Zakir Hussain):* detects **Violin** & **Guitar** (eliminates false Bass & Drums); treble-band duet recovery fills simultaneous Violin melodies over Guitar chords (`342` → `1217` Violin notes, including the `1:06–1:14` window) while keeping McLaughlin's acoustic guitar solo (`6:00–7:15`) at `0` false Violin notes.
  - *Stella by Starlight & My Favorite Things (Live at Berklee Valencia):* accurately separates **Guitar**, **Flute**, **Keys (Piano)**, **Bass**, and **Drums** with `0` false Violin notes.
  - *LOTUS FEET Guitar Lesson:* stays 100 % **Guitar** (`0` false Bass, Drums, or Violin).
  - Existing library songs automatically upgrade both melody (`v5`) and band analysis on open.
- **Per-instrument audio channels & mute controls on the right sidebar (`mixer.rs` + `set_mix`):** every detected instrument in the piece (`Guitar`, `Guitar 1`, `Guitar 2`, `Violin`, `Flute`, `Keys`, `Saxophone`, `Trumpet`, `Bass`, `Drums`) gets a mutable **Audio channels** pill in the right sidebar (plus **Unmute all**), backed by seamless zero-drop real-time channel mixing (pure-Rust STFT/HPSS/DUET-pan/harmonic-comb isolation out of the box, automatically upgrading to studio stems if `<song_dir>/stems/*.wav` exist).
- **Long-concert protocol fix:** raised the engine JSON-RPC `MAX_LINE` limit from 64 KiB to 2 MiB so 20–120 minute concerts never truncate `band` / `melody` requests.

## 0.5.1 (2026-11-29)

Continuous Violin solo tracking on duets and configurable maximum import length in Settings (default 30 minutes).

- **Continuous Violin vs. Guitar solo tracking (`melody.rs` v3):** fixed three bugs that caused Violin notes to drop out to Guitar mid-solo on *Lotus Feet* (John McLaughlin & Jean-Luc Ponty):
  1. Measured `sustain_db_s` strictly inside the steady body of notes `>= 240 ms` (excluding note-off release frames that previously faked `-50 dB/s` plucked decay on short bowed notes).
  2. Normalized phrase weights to duration in seconds so phrase Viterbi smoothing stays properly calibrated against switch costs, with low switch cost across octave+ register leaps (`>= 12` semitones) so duet Violin melodies over low Guitar chords are never erased.
  3. Removed the bend penalty against Violin (expressive violin slides/vibrato) while keeping solo guitar lessons 100 % Guitar (`342` Violin notes / `8` Violin solos on *Lotus Feet*; `0` false Violin on the solo guitar lesson). Existing library songs auto-refresh to `v3` on open.
- **Configurable Maximum import length (default 30 minutes):** added **Settings › Maximum import length** (`15 min`, `30 min` default, `60 min`, `120 min`) wired through audio decoding, YouTube downloads (250 MB ceiling), and **Listen** desktop recordings, with localized UI and error messages across all 8 languages.

## 0.5.0 (2026-11-29)

Multi-instrument overhaul — renamed back to **Maprisma Chords** with instrument-neutral solo detection, piano chord diagrams, instrument activity navigation, multi-instrument Ask AI, and rock-solid YouTube paste & drag-and-drop.

- **Instrument-neutral solo DSP (`melody.rs` v2):** fixed phrase-poisoning where stray low accompaniment notes dragged high Violin/Wind phrases into Guitar. Phrase segmentation now splits on both time gaps (`>= 0.45 s`) and register leaps (`> 12` semitones from phrase median), uses clamped soft range penalties, 15 % trimmed-mean phrase scoring, and neutral priors. Verified on *Lotus Feet* (John McLaughlin & Jean-Luc Ponty): Violin detection jumped from 68 → 241 notes (4 Violin solos) while solo guitar lessons stay 100 % Guitar. Existing songs automatically refresh to v2 on open.
- **Instrument activity markers & Prev/Next phrase navigation:** colored activity tick marks under the Practice seek bar show exactly where the selected instrument plays; when the visible window is silent for a chosen instrument, a centered overlay (`"{Instrument} not playing here"`) offers clickable `◂ m:ss` / `Next {Instrument} · m:ss ▸` jump chips alongside `P` / `N` keyboard shortcuts and jump controls in the right dock.
- **2-octave Piano keyboard chord diagrams:** switch cleanly between **Guitar** fretboard diagrams and **Piano** keyboard diagrams (with root markers and spelled note readouts) in the Practice right dock, Big chord stage, Sheet Chord diagrams card, and Sheet Chord preview panel.
- **Multi-instrument Ask AI:** choose any instrument (`All instruments`, `Guitar`, `Piano / Keys`, `Violin`, `Saxophone`, `Trumpet`, `Flute`, `Bass`, `Drums`) in Ask AI with tailored coaching prompts and categories (`Songs`, `Chords & voicings`, `Rhythm & groove`, `Practice coach`).
- **YouTube paste, drag-and-drop, right-click menu & clear import errors:** broadened GTK3 drag-and-drop targets for Linux/Wayland browsers (`text/uri-list`, UTF-8 text targets, `COPY | LINK | MOVE` actions, removing UTF-16 `text/x-moz-url`), added GTK3 clipboard fallback + right-click **Paste** context menu with tooltip on the drop zone, smart YouTube URL extraction/normalization (including `http://`, schemeless URLs, and share text), and explicit messages explaining why any link, file, clipboard, or drop could not be imported.
- **Renamed back to Maprisma Chords:** restored **Maprisma Chords** across window titles, desktop entries, AppStream metainfo, tray/applet, PDF export, AppImage (`Maprisma-Chords-0.5.0-x86_64.AppImage`), `~/Documents/Maprisma Chords`, `~/Pictures/Maprisma Chords`, docs, and all 8 translations.

## 0.4.1 (2026-11-29)

- **Open original video:** saved videos in the Library menu now include an **Open original video** entry that launches the original video URL in your browser via the desktop portal (translated in all 8 languages).

## 0.4.0 (2026-11-29)

Multi-instrument solo timelines, space-saving per-instrument Notation transcript, right-column filters, and selectable AI agent & local LLM in Settings (plus complete rename to **Maprisma Guitar Chords**).

- **Per-instrument solo detection & normal replay:** pure-Rust acoustic timbre classification
  separates solo lines by individual instrument — **Guitar** (and **Guitar 1** / **Guitar 2** when
  two contrasting guitars play), **Violin**, **Saxophone**, **Trumpet**, **Flute**, **Keys**, and
  **Bass** — with phrase-smoothed Viterbi decoding and conservative song-level gates verified on
  real multi-instrument recordings (*Lotus Feet* with John McLaughlin & Jean-Luc Ponty vs. solo
  guitar lessons). Existing library songs automatically backfill per-instrument tags on open.
- **Dedicated per-instrument solo & notation lanes:** switch the Solo lane between 6-string guitar
  tab (`Guitar`, `Guitar 1`, `Guitar 2`), 4-string **Violin** (`E A D G` with spelled pitches and
  hand position shifts), 4-string **Bass** tab, and melodic pitch-ribbon lanes for **Saxophone**,
  **Trumpet**, **Flute** and **Keys**. The single **Notation** lane adapts its clef automatically
  (treble `8vb` for guitar, concert treble for violin/winds/keys, vector **Bass F-clef `8vb`** for
  bass) and can either follow the Solo filter (`Auto`) or show any instrument independently to save
  vertical space.
- **Right-side Instrument & Timeline filters:** the right-hand Guitar Chords column now hosts
  **Instrument** filters (defaulting to **All**, with per-instrument note counts), **Notation**
  instrument selection, and **Timelines** visibility toggles (`Chords`, `Solo`, `Notation`, `Bass`,
  `Drums`), keeping all lanes aligned without crowding the page.
- **Selectable AI agent & local LLMs in Settings › AI:** choose between following Maprisma Settings
  or pinning Ask AI to any signed-in coding agent (Claude Code, Codex, Gemini CLI, Antigravity,
  Hermes, pi…) or local LLM (`pi` local models, direct `llama-server` on `:8080`, or `Ollama` on
  `:11434`), with live status & refresh and a quick **Change** link inside Ask AI.
- **Complete Maprisma Guitar Chords branding:** finished renaming export folder
  (`~/Documents/Maprisma Guitar Chords`), screenshot folder (`~/Pictures/Maprisma Guitar Chords`),
  AppImage filename (`Maprisma-Guitar-Chords-0.4.0-x86_64.AppImage`), manual, README, installer
  messages, and all 8 translation catalogs.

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
