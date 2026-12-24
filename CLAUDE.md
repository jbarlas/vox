# Vox — agent notes

Project-specific facts and gotchas for working on this repo. User-facing docs
are in `README.md`; this file is for whoever (human or agent) is editing the
code.

## Build/test loop

```bash
make setup    # first time only: builds whisper.cpp + CLI, writes config, downloads default model
make test     # swift test — only VoxKit has an XCTest target (platform-independent core)
make app      # rebuilds dist/Vox.app
make install  # rebuilds + installs vox to $(brew --prefix)/bin
```

CI (`.github/workflows/ci.yml`, check "ci / build-test") runs on every PR
(against the PR merged with current main), every push to main, and on demand:
whisper.cpp, `swift build`, `swift test`, then
`scripts/render-insights-snapshots.sh`, whose `--check-*` passes fail the job
on a layout or window-presence regression; the renders are uploaded as an
artifact. `scripts/build-whisper.sh` pins CMake to `xcrun --sdk macosx`'s SDK
and clang: with Command Line Tools newer than Xcode, CMake otherwise pairs
Xcode's linker with the CLT SDK and fails with `ld: tapi error: malformed
file ... unknown architecture`.

`VoxCore`/`VoxCLI`/`VoxApp` are macOS-only/GUI and have no automated test
coverage — verify changes there by actually running the CLI or the app.
For the Vox window's Insights pane, `scripts/render-insights-snapshots.sh [DIR]`
renders it offscreen from synthetic data in a throwaway `VOX_HOME` (default and
minimum window size, light and dark, every range) without showing a window or
starting the hotkey/microphone. `--recent` renders just Recent sessions in each
state (hover Copy, expanded, original transcript, raw and failed modes, text
not kept, search, keyboard focus ring, and a kept recording: play,
re-transcribing, re-transcribed, failed; a row flagged as wrong, collapsed and
expanded, plus the flag sheet; an ideal saved, and Edit as Ideal open); its demo session history and
recordings (sine tones) are synthetic too. `--privacy` renders Privacy & data
with Keep recordings on, one flagged clip, and a synthetic ideal, scored output and pick.
`VOX_HOME=<scratch> VoxApp --render-evaluation <dir>` seeds synthetic
ideals, outputs and picks into that home (`EvaluationDemo`) and renders the
Evaluation views (the whole pane, the window pinned to Evaluation at default
and minimum size, and blind compare: a pair, revealed, caught up); add
`--empty` for the pane before any ideal is saved.
`--meetings` renders Meetings from synthetic meetings (a sine tone as the
recording), its speaker-detection download sheet, and search (Find in a
meeting, Only Matching Lines, the list's search with snippets); `--check-meetings-scroll`
times scrolling and playback on a synthetic 600-line meeting (keep a long
transcript off glass and shadows, and keep playback state out of the
detail's inputs: both made it stutter), and Find on it: typing must not
publish `MeetingsModel` (Find is its own `MeetingFind`, each row observes
its own marks), and a jump must scroll the match into view; and `--check-meetings-import FILE` drives the real
`MeetingsModel` import offscreen (needs a whisper model in that scratch
`VOX_HOME`; see `docs/meetings.md`).
`VOX_HOME=<scratch> VoxApp --render-app-modes <dir>` renders the window's
Apps pane (per-app profiles) and the menu bar's Mode menu from synthetic rules. Only run a render
after `swift build` succeeds: an older VoxApp binary doesn't know a new flag
and launches as the real menu bar app instead.
`--check-hover-layout` lays the card out with each row hovered, then
expanded, in turn, and exits non-zero if hovering or the keyboard focus ring
moves a row's text, or if Copy isn't in the same slot hovered and expanded (the script runs it).
Offscreen windows don't deliver clicks to SwiftUI gestures, so click routing
in the expanded row isn't covered by it.
It also renders every pane of the Vox window and the popover into `DIR/window`
(`--window`), plus `*-permissions-*` renders with the Accessibility and
Microphone warnings forced on (the render process inherits the terminal's
Accessibility grant, so they'd never draw otherwise). Grant… prompts *and*
opens System Settings: macOS shows the Accessibility prompt only while Vox
has no entry in the list, and a stale entry makes the call a silent no-op. Real Liquid Glass (`glassEffect`, the system sidebar) never
draws offscreen — not with `ImageRenderer`, an unshown window's
`cacheDisplay`, or `CALayer.render`; a glass card renders as an empty rim) —
so the script exports `VOX_NO_GLASS=1` for every render (the macOS 13–15
fallback look). Window renders sit over a synthetic wallpaper standing in for
the blurred desktop (the behind-window material paints flat grey offscreen,
so `VoxTheme.offscreenRender` makes it clear). The sidebar is Vox's own
(`VoxSidebar`), not `NavigationSplitView`, so it renders as is. Check real
glass on screen after installing. Buttons go through `voxButton(_:size:)`
(primary / secondary / destructive), links through `voxLink()`, text inputs
through `voxField()` / `voxEditor()`; a button with no style inside a pane
or card is already a secondary capsule. Drawn controls read
`colorSchemeContrast` through `VoxPalette` (solid edges and fills under
Increase Contrast); offscreen, a high-contrast `NSAppearance` doesn't set
it, so the `*-contrast` window renders force it with
`VoxTheme.forceIncreasedContrast`. Use `Capsule(style: .circular)` for a
stroked capsule: the default style leaves a short straight segment at each
end that a stroke draws as a tick. Text colours and control fills on glass live in `VoxColorSpec` (VoxKit).
`VoxColorSpecTests` checks each text colour at 4.5:1 against every surface
it can sit on, including bounds for real glass and the control's own fill
(capsule, pill track, selected pill, destructive tint). Indigo is for fills
and icons; only links use indigo text (`accentText`). Captions use
`secondaryText`, not the vibrant `.secondary`/`.tertiary`; headers use
`headerText`, warnings `warningText`, errors and destructive buttons
`destructiveText`. `TextColorLintTests` is an allowlist over `Sources/VoxApp`
(all but `VoxTheme.swift`, the palette, and the render harness): any
colour reference fails unless it is a `VoxTheme` colour, `Color.primary`/
`.white`/`.black`/`.clear`, or `palette.…`. Roles are separate: a TEXT argument
(`foregroundStyle`/`foregroundColor`) takes only the tested text colours
and primary (≥ 70% or the quiet alpha), and white only as a ternary branch
opposite a text colour (text on the indigo selection); fill and tint
tokens (`VoxTheme.accent`, `warningTint`, `highlightFill`, `palette.…`) are
rejected there. A `tint`/`accentColor` takes only `VoxTheme.accent`,
primary or nil. It also fails on system
ShapeStyle names, `Color(`/`NSColor`, `foregroundColor`, opacity on a view,
`.buttonStyle(.link/.borderless)`, `Link(`, markdown links, a raw
`.menuStyle` (use `voxMenuText()` / `voxMenuCapsule()`) and a raw
`TextField` (use `VoxTextField`). Fills and glyph tints come from
`VoxTheme` too (`warningTint`, `successTint`, `textWell`…); fills behind
text (`highlightFill`, `addedFill`) are in `VoxColorSpec` and tested with
primary and secondary text on them. Indirection through a variable isn't
caught by the scan (see the follow-up issue). A deliberate
exception needs `// contrast-ok: <reason>` and an entry in the test's
`waivers` list. `VoxWindowController.applyChrome` adds an
empty unified toolbar so macOS lays the traffic lights out on the
sidebar's glass (hidden in full screen, where the lights hide). The renders share that chrome and draw stand-in lights
where the window puts the real ones; `--check-window-presence` fails if
the lights aren't inside the sidebar panel's rounded rect
(`SidebarChrome`) at the default or the minimum size. `VoxWindow.minimumSize` is the whole
content, toolbar band included (`contentMinSize`); `VoxWindowView` sets
no SwiftUI minimum, which would apply below the band. `--check-destructive-alerts` builds each permanent-delete alert
(`DestructiveAlert`, wording in VoxKit's `DestructiveConfirmation`), fails
unless it is critical with Cancel as the default button and the destructive
button not, and renders it. Clear history is never one click: it isn't in the
popover, and the CLI's deletes need `--yes` or a typed yes at a terminal.
`--check-window-presence` drives the
real `VoxWindowController` (window never ordered in) through open/close
cycles with a recording `ActivationHost` and fails on a wrong
activation-policy call or a lost window frame; the rules themselves are
`WindowPresence` in VoxKit, unit-tested. The traffic lights are placed by Vox, not AppKit: `TrafficLightPlacer` (`VoxWindowController.swift`) moves them to `SidebarChrome.lightOrigins`, 12 pt inside the floating sidebar's corner, and re-places them whenever AppKit moves a button back; `--check-window-presence` checks the real buttons sit there and inside their title bar (clickable). Icons are SF Symbols only: `SymbolIconLintTests` fails on an emoji or Unicode pictograph in the UI text of VoxApp, VoxKit and VoxCore (settings paths use `›`). On the last close it never
activates a remembered app (it may be stale or quit); it yields activation
and lets macOS pick. Each window pane lives in `Sources/VoxApp/Panes/` (or
`Insights/` for History, Insights and Privacy & data); `VoxWindowView` is
only the sidebar and the section switch. The accessibility tree of an
offscreen SwiftUI view is empty, so VoiceOver labels can't be checked there.

The Vox pill and its live-text bubble (`Sources/VoxApp/Pill/`) render with
`VOX_HOME=<scratch> VoxApp --render-pill <dir>` (every state, light and dark,
real views and placement geometry on a synthetic desktop; the right-click
NSMenu doesn't draw offscreen). `--check-pill-presence` drives the real
`PillController` and `LiveTextBubbleController`, never ordered in, through
every phase with a recording `PillHost` and fails on an activation, key
window or activation-policy change; the render script also greps the Pill
folder for `NSApp.activate`/`setActivationPolicy`/`makeKey`.
`--check-pill-geometry` drives them to every edge and corner of each
connected display (hovered, recording, vertical, with a long scrolling
bubble) and fails if either leaves the display's usable area
(`PillController.usableArea`: visible frame minus a notch's safe area).
Every `NSHostingView` that hosts a Vox-placed panel must call
`PillController.disableAutomaticResizing`: left alone, it resizes the panel
from its bottom-left corner when the content grows, which pushed a hovered
pill off a right or top edge. With that off, the hosting view's
`fittingSize` is zero: measure with `PillController.contentSize(of:probe:)`,
keeping one probe controller per panel. The pill's 80 pt brightening and a
scrolling live bubble's hover gate need the pointer outside their own
panel, which a tracking area can't see (a click-through window gets no
tracking events). So `PointerWatcher` runs one mouse-moved monitor pair
(position only, never keys or clicks), and only while a client needs it
(`PillProximity.watchesPointer`, `BubbleMouse.watchesPointer`). Live text
stays click-through. A scrolling bubble, and the delivered one (hover,
Copy, ×), take the mouse only with the pointer over the visible card,
never its transparent shadow margin. A window that takes the mouse eats
every click on it, even where `hitTest` returns nil, so the gate is
`ignoresMouseEvents`, re-tested whenever the panel moves. The
check also asserts the pill's style A sizes (36×5 hairline, 64×22 hovered)
through the real hover timers (`PillHoverMachine`, VoxKit). The pill and
bubble must never activate Vox: Open Vox goes through the host to
`VoxWindowController`. The preview's chunking, bubble hand-over and pill
geometry are VoxKit (`LivePreview*.swift`, `LiveTextBubble.swift`,
`PillPlacement.swift`), unit-tested. `scripts/bench-live-preview.sh` is the
phase 0 bench (synthetic `say` speech, scratch VOX_HOME; downloads
tiny/base/small.en into it).

## Things that will bite you

- **"Send dictations to" fails closed, and must stay that way.** A pinned
  terminal (`AppState.sendTarget`, `SendTarget` in VoxKit, written by
  `TerminalSender` in VoxCore) gets the text through tmux or iTerm2's
  AppleScript only. Never add a fallback that activates the terminal and
  sends ⌘V: since macOS 14 a background app's activation request can be
  silently ignored, and the ⌘V then lands in the app in front. A failed send
  goes to `SendFallbackController` (Copy / Send to…), nowhere else.
  `SendPinPolicy.route` holds a dictation whose pin changed mid-transcription
  instead of guessing. Renders stub the sender
  (`TerminalSender(stub:)`) so they never list the real Mac's terminals;
  `--check-send-to-terminal` uses a private tmux socket (`-S`) in `VOX_HOME`,
  never the user's server.

- **The live preview is never awaited and never reaches the result.**
  `DictationPipeline` calls `LivePreviewRunner.stop()` synchronously the
  moment recording ends (it cancels the decode in flight through
  `WhisperEngine.CancelToken` and freezes the snapshot), then transcribes on
  the main engine. The preview has its own `WhisperEngine` (own context and
  queue). Don't make the final pass wait on a preview decode, and don't let
  preview text reach `RecordResult`, modes, history or recordings. Its
  model is never auto-downloaded: a missing one is just no preview.

- **A new `InsightsSource` case is data loss for older builds.** They
  drop a row whose `source` they can't decode, and their next compaction
  rewrites `insights.jsonl` without it. `InsightsRow.source` therefore
  stores `.pill` as `popover` + `via: "pill"`, and keeps an unknown source
  string verbatim. Give any new start origin the same treatment.

- **Dictated text on screen is out of screen captures by default.** The
  pill's text bubbles use `sharingType = .none` unless
  `feedback.show_text_in_screen_capture` is on. AppKit won't take a window
  back out of `.none` (setting `.readOnly` afterwards reads back `.none`),
  so `LiveTextBubbleController` builds a new panel for the opt-in.
  `--check-pill-presence` covers both directions.

- **`make app` and `make install` can drift out of sync.** Both build the
  `vox` CLI, but only `make install` copies it to `$PATH`. If you change
  `VoxConfig`'s shape and only run `make app`, the app picks up the new
  schema while the installed `vox` on `$PATH` doesn't — they'll then fail to
  decode each other's writes to the shared `config.json`. `make app` prints a
  note when the CLI it just built differs from the one on `$PATH`; run
  `make install` when it does.

- **A running `Vox.app` caches `config.json` in memory and can clobber
  external edits.** `AppState.save()` reloads the file fresh immediately
  before applying one change, so a `vox config set` made while the app is
  running now survives the next Settings tweak. It does *not* mean the
  running app's live `state.config` (used for the in-flight hotkey/dictation
  pipeline) picks up an external edit — that still only happens on launch or
  an explicit save. After editing `config.json` via the CLI while testing,
  kill and relaunch the app to be sure it's using what you just wrote:
  ```bash
  pkill -u "$(id -u)" -f '/Vox.app/Contents/MacOS/Vox$'
  while pgrep -u "$(id -u)" -f '/Vox.app/Contents/MacOS/Vox$' >/dev/null; do sleep 0.2; done
  open dist/Vox.app
  ```
  Quitting waits for any active dictation and its output delivery; a returned
  `pkill` does not mean Vox has exited. There's no auto-reload or auto-restart.

- **`dist/Vox.app` never updates itself.** `make app` only rewrites the file
  on disk; a running instance keeps running the old binary. Always kill and
  reopen after rebuilding if you need to see a change take effect.

- **Ad-hoc signing does not preserve app privacy grants across changed
  builds.** Use the same identity for repeated builds: `scripts/sign.sh`
  picks up a keychain identity named "Vox Local Signing"
  (`scripts/create-signing-cert.sh`) automatically, otherwise set
  `CODE_SIGN_IDENTITY` (or `DEVELOPER_ID` for distribution). Test builds must
  use `APP_BUNDLE=<elsewhere>`: `make app` into the default `dist/Vox.app`
  replaces the owner's running app. `vox update` checks both apps'
  designated requirements before installing and requires
  `--allow-permission-reset` for an identity change, including migration
  from ad-hoc signing to a certificate. Regrant Microphone and Accessibility
  permissions after that one-time migration. `APP_BUNDLE` selects the bundle
  for `make app`, `make sign`, and `make notarize` alike.

- **The default macOS volume format (APFS) is case-insensitive.**
  `scripts/bundle-app.sh` names the CLI it embeds `Contents/MacOS/vox-cli`,
  not `vox` — a same-named copy next to `Contents/MacOS/Vox` (the app binary)
  would silently overwrite it. `scripts/sign.sh` signs `vox-cli` at that path
  for the same reason. Don't rename either back to `vox`.

- **Never write over a `config.json` that didn't parse.** App saves go
  through `ConfigStore.updateIfReadable`, which re-reads under the lock and
  throws `UnreadableConfigError` without writing; the window shows
  `configLoadError` until the file is fixed or the user picks Back Up and Use
  Defaults. Don't reintroduce a `(try? load()) ?? inMemoryConfig` fallback in
  a save path: that is how a one-character typo became a reset to defaults.
  `ConfigStore.save` also keeps top-level keys this build doesn't know
  (`VoxConfig.knownJSONKeys`), so an older binary doesn't erase a newer
  field; nested unknown keys are not kept. Builds from before this (pre-#57)
  don't do it, so an old `vox` on `$PATH` or an old Vox.app still deletes
  `app_modes` when it saves: update the CLI and the app together
  (`make install` plus a fresh app) once. A user-edited list (like
  `app_modes`) should decode element by element
  (`AppModeRule.decodeLeniently`) so one bad entry can't fail the file, and
  `save` writes the entries it skipped back unchanged so a typo doesn't cost
  the user the entry.

- **One app's settings live in three places, on purpose.** The Apps pane
  shows `AppProfile` (VoxKit), merged from `app_modes` (mode),
  `app_profiles` (output, restore clipboard) and `insights.excluded_apps`
  (privacy). Don't fold output into `app_modes` entries: an older build
  drops nested unknown fields on save, so the first old `vox` to save would
  erase every app's output. Don't move privacy either: an older build that
  couldn't see the moved rule would keep that app's history.
  `AppOutputRule.carryOver` keeps a newer build's fields in an entry and
  the entries this build can't read.
- **A dictation's app is resolved once (`DictationTarget`) and that one
  app drives its mode, its output and its privacy rules.** `AppState.startDictation`
  passes the same target to `finish`/`fail` (history, recording, stats row)
  that it used for `ModeResolution`. Passing the raw `app` (nil for a
  menu-bar start) gave an excluded app its mode but kept its transcript and
  audio.

- **Adding a field to `SessionEntry`, `VoxConfig`, or any of its nested
  structs must be `Optional`.** Both `config.json` and `sessions.json` are
  long-lived files that predate whatever field you're adding; a
  non-Optional new field with no custom decode logic makes every existing
  file fail to decode (`keyNotFound`). Synthesized `Decodable` treats a
  missing key as `nil` for an `Optional` property, which is what you want.

- **whisper.cpp's Metal shader compile is occasionally very slow (multi-
  second) on a fresh process launch** (`ggml_metal_library_init: loaded in
  N sec` in stderr) — this is macOS's system-wide Metal shader cache being
  cold, not a Vox bug. It's why the CLI (a fresh process every invocation)
  can feel inconsistent while the app (one long-lived `WhisperEngine`,
  loaded once) doesn't pay this cost per-dictation.

- **LLM modes send the transcript wrapped in `<transcript>…</transcript>`**
  (`ModeRunner.run`), not as a bare user message. A raw transcript that
  happens to mention "the LLM" or "this transcript" reads to a small model as
  a live message directed at it otherwise, and it answers instead of editing.
  Any custom mode prompt should assume that shape and say so.

- **Insights analysis must never make Ollama evict a loaded model.**
  Ollama unloads a loaded model under memory pressure whatever its
  `keep_alive`; a 17 GB dictation model pushed out by a 6 GB analysis model
  cost the next dictation a 8–28 s reload (one hit the 60 s timeout). The
  rule is what's resident per `/api/ps`, never a guess from config (app
  modes and menu-bar picks load models the default mode doesn't name):
  `InsightsAnalysisModelGate.choose` runs a loopback pass only on a
  candidate that is already loaded, or when nothing is loaded, and fails
  closed when `/api/ps` doesn't answer. "Same as dictation" offers every LLM
  mode's model (`VoxConfig.insightsAnalysisCandidates`). Everything drains
  through `InsightsAnalysisQueue` (quiet period, memory pressure,
  `NSBackgroundActivityScheduler`); don't call `InsightsAnalyzer.run` around
  it. Its tests use fakes only. Offscreen renders never start the queue
  (`launch(backgroundAnalysis: false)`), `LLMPane` skips its model-list probe
  in a render process (`VoxTheme.isRenderProcess`), and the render script
  points every scratch home at `http://127.0.0.1:9/v1`.

- **`llm.max_output_tokens` defaults to `nil`** (omits `max_tokens` from the
  request). A reasoning-capable local model can burn an arbitrarily small cap
  entirely on chain-of-thought and never reach its actual answer — hit this
  directly with `gemma4:26b`. Don't reintroduce a small default cap.

- **Accidental and empty dictations skip work (`DictationGate`).** A
  microphone recording under `recording.min_duration_seconds` (0.4 s) whose
  loudest 20 ms window never passes `recording.silence_threshold_db`
  (`DictationGate.isAccidental`) returns a `RecordResult` with
  `skipReason: .tooShort` before transcription. It is not a session
  (`recordsSession`): no history entry (it would evict a real one and its
  kept recording, and become "last"), no stats row, no kept audio, and the
  popover keeps the previous last transcript; HUD "Too short". Don't gate on
  duration alone: a brisk "no" is under 0.4 s; a transcript with no letters or
  digits returns `""` with `.noSpeech` in every mode, raw included; an LLM
  mode under `llm.min_transcript_words` (2) delivers `TextCleanup` with
  `.tooFewWords` and `llmModel == nil`. `OutputRouter` never copies or pastes
  an empty transcript (`delivers(_:to:)`). LLM-path tests need two or more words, or they never
  reach the fake client.

- **A mode (LLM) failure never throws past `DictationPipeline.run()`.**
  Whisper has already succeeded by the time a mode runs; a mode failure
  degrades (`ModeRunner.runOrFallBack`) to the deterministic local cleanup
  of the transcript (`TextCleanup`, `RecordResult.fallback == .cleanup`)
  with `RecordResult.modeError` set, rather than losing the
  already-successful transcription. Only if cleanup throws or empties a
  transcript with words in it does `transcript` fall back to
  `rawTranscript` (`fallback == .raw`). History keeps both the failure
  (`success: false`) and `SessionEntry.fallback`; the HUD and Recent
  sessions say "cleaned up without AI". An older Vox that rewrites
  `sessions.json` drops `fallback`, so Recent sessions infers it only from
  clear evidence (`InsightsSessionText.inferredFallback`: text equal to
  `rawTranscript` is raw, text equal to `TextCleanup` of it is cleanup), and
  otherwise — including any re-transcribed row, whose `rawTranscript` was
  replaced — says only "mode failed". Preserve this if you touch that
  code path — don't let a mode/LLM failure bubble up and discard a good
  transcript, and keep the fallback local (no network).

- **Seeding from a folder only scans `.md`/`.txt`. Anything wider needs
  its own gate, not just a bigger extension set.** `CMakeLists.txt` matches
  `.txt` and is pure build syntax; `CorpusVocabularyExtractor.textFiles`
  skips it by name and skips `vendor`/`node_modules`/`Pods`/`DerivedData`
  directories outright so seeding a project root doesn't pull a vendored
  dependency's docs in as "vocabulary." That list is deliberately narrow:
  `build`/`dist`/`target` were tried and dropped, since all three are plausible
  names for a person's own notes folder ("PC build," "Q3 targets"), and a
  wrongly-skipped real folder is worse than an occasional missed build
  directory. If code files (`.swift`, `.py`, ...) are ever added to
  `supportedExtensions`, they need a per-language keyword denylist first.
  `initial_prompt` biasing can't tell "a variable name the user might
  dictate" from "a language keyword that shows up in every file of that
  type" (`if`, `elif`, `STREQUAL`), and the latter will otherwise dominate
  the term list purely on frequency.

- **Every transcript word index is a `WordDiff.words(R)` index.** It is
  the one tokenizer: `TranscriptWords.group` maps whisper.cpp's tokens onto
  it by alignment, `LLMGlossary.match` returns spans in it, and the words
  sidecar (`words/<session-id>.json`: per-word times, p and the exact
  `initial_prompt`, no text) has one entry per word of it, `[-1, -1]` for a
  word the tokens didn't align to. A sidecar whose `n` or `r_hash` doesn't
  match R is ignored. It is written, trimmed, cleared and rewritten only
  inside `SessionHistory`'s lock (`append(_:words:)`, `update(id:words:)`),
  so a clear can't race a write. `PromptBuilder` builds the prompt for both
  dictation and `Retranscriber`, so a re-transcription is prompted like the
  dictation was (corpus terms included). `vox bench-words` (hidden, run by
  `scripts/measure-token-timestamps.sh`) measures what token timestamps cost.

- **FluidAudio downloads models on its own if you let it.** Its
  `OfflineDiarizerManager.prepareModels()` and `OfflineDiarizerModels.load`
  fetch from Hugging Face whenever a file is missing. `FluidAudioDiarizer`
  loads the pinned, checksummed bundles from `DiarizationModels.directory`
  with `MLModel(contentsOf:)` instead; keep it that way, since Vox downloads
  models only when the user asks. FluidAudio is also why the minimum is
  macOS 14 (`VOX_DIARIZER=none` builds without it), and why speaker detection
  is skipped on macOS 14 itself, where a Core ML bug crashes it (#878).
  FluidAudio mirrors its debug logs to stderr unless
  `AppLogger.mirrorsToConsole` is false. Updating its weights means a new
  `DiarizationModels.revision` and new per-file SHA-256s, not just a URL.

- **`initial_prompt` is a soft bias, not a hard constraint.** A seeded
  "Lightswitch" can still come back from whisper.cpp as "light switch",
  because the model's prior for two common words beats the prompt's nudge.
  Only `.llm` modes repair this: `ModeRunner.systemPrompt`'s glossary hint
  tells the model to use sentence context before joining words, which is the
  only way to tell "push back the launch" from "the Pushback doc". `.raw`,
  `.cleanup` and the LLM-failure fallback never rewrite vocabulary. A
  context-free rejoin (`VocabCorrector`) was tried and removed: it turned
  ordinary speech into seeded proper nouns.
