<p align="center">
  <img src="assets/cover.png" alt="Vox" width="240">
</p>

# Vox

Local, offline speech-to-text for macOS: a menu bar app you dictate into with a
hotkey, plus a CLI over the same core, built directly on
[whisper.cpp](https://github.com/ggerganov/whisper.cpp).

Audio never leaves the machine. Hold **⌃⌥Space** anywhere, talk, let go, and the
transcript is on your clipboard, optionally cleaned up or rewritten first by a
local LLM.

The CLI is the same pipeline without the GUI, for scripting and for agents that
want a transcript as JSON on stdout; it does not need the app to be running.

## Requirements

- macOS 14 or later (Apple silicon recommended; Metal is enabled by default)
- Xcode command line tools and `cmake` (`brew install cmake`)
- Optional: `ffmpeg`, only for `vox transcribe` on formats AVFoundation cannot decode
- Optional: an OpenAI-compatible `/v1/chat/completions` endpoint, only for LLM
  modes. [LiteLLM](https://github.com/BerriAI/litellm) (the default) or
  something like Ollama directly both work

## Setup

```bash
git clone --recurse-submodules https://github.com/jbarlas/vox.git
cd vox
make setup            # builds whisper.cpp + the CLI, writes a config, downloads the default model
make app              # builds dist/Vox.app
make install          # optional: copies the CLI to your Homebrew prefix's bin/ (e.g. /opt/homebrew/bin/vox on Apple silicon, /usr/local/bin/vox on Intel); pass PREFIX=... to override
vox permissions --request
```

`make setup` is non-interactive. It installs `small.en` (~466 MB), a good
latency/accuracy tradeoff for dictation; swap it any time:

```bash
make setup MODEL=large-v3-turbo-q5_0   # at setup time
vox models list                        # see everything, and what is installed
vox models download large-v3-turbo     # fetch another one
vox models set large-v3-turbo          # and use it (also in the app: General)
```

`make sign` (run by `make app` and `vox update`) chooses a signing identity in
this order: `DEVELOPER_ID` for a distributable build (then `make notarize` to
submit it to Apple), then `CODE_SIGN_IDENTITY`, then a keychain identity named
**Vox Local Signing** if one exists, and otherwise ad-hoc. All three targets
accept `APP_BUNDLE=/path/to/Vox.app`.

#### A local signing identity (recommended)

Ad-hoc signatures change with every build, and macOS ties Microphone and
Accessibility grants to the signature, so each rebuild or update can drop
them. A self-signed certificate gives every build the same identity:

```bash
scripts/create-signing-cert.sh     # creates "Vox Local Signing" in the login keychain
```

The script uses `openssl` to make a self-signed certificate with the
code-signing extended key usage. It imports it with `security import … -T
/usr/bin/codesign`, so `codesign` can use the key without a prompt. Everything
is local. `security find-identity` lists it as `CSSMERR_TP_NOT_TRUSTED`; that's
expected for a self-signed certificate and doesn't stop `codesign` from using
it. From then on `make app` and `vox update` sign with it automatically, with
no environment variable. The first build signed with it changes the app's
identity, so run `vox update --allow-permission-reset` once and grant the
permissions again. Set `VOX_LOCAL_SIGNING_IDENTITY` to use a different name,
or to an empty string to force ad-hoc signing. Set `VOX_LOCAL_SIGNING_SHA1` to
the identity's SHA-1 (from `security find-identity -p codesigning`) to pin it, so
a same-named certificate added later can't be used instead. An expired "Vox
Local Signing" is ignored, and `scripts/create-signing-cert.sh` makes a fresh
one. The private key is imported as non-exportable.

Every non-ad-hoc build is signed with the hardened runtime. Vox links only
system frameworks (whisper.cpp is static), so library validation has nothing to
reject, and `Resources/Vox.entitlements` keeps the `audio-input` entitlement
the hardened runtime requires for the microphone. `vox update
--allow-permission-reset` prints the old and new designated requirements when
the identity changes.
`make brew-formula` writes a build-from-source formula to `dist/vox.rb` for a tap.

The bundle also carries the CLI at `Vox.app/Contents/MacOS/vox-cli`, so an
app-only install (drag `Vox.app` to `/Applications`, no `make install`) can
still expose `vox` on your `PATH`:

```bash
ln -s /Applications/Vox.app/Contents/MacOS/vox-cli /opt/homebrew/bin/vox
```

## Updating

For a source install, run:

```bash
vox update
```

This pulls `origin/main` into a clean `main` checkout, updates submodules,
rebuilds and installs both the CLI and app, and restarts the app if it was
running. It updates the running app's location, or `/Applications/Vox.app`
if installed there; otherwise it uses `dist/Vox.app`. Configuration, models,
and history are kept. If invoked through the app's embedded CLI, it updates
that CLI's own bundle. Before installing, it waits for any active dictation
to finish recording, transcribing, and delivering its output. You can stop
recording with the usual hotkey; Ctrl+C cancels the waiting updater.
Vox still completes its pending quit if the updater is cancelled.
For the first update from an older build without this shutdown support,
finish dictation and quit Vox manually before updating; the updater will
refuse to signal that older running app.

The CLI remembers the source checkout it was built from. If that checkout
moves, use `vox update --repo /path/to/vox`. Use `--app /path/to/Vox.app` to
choose the app installation, `--no-restart` to leave it closed, or `--no-pull`
to reinstall your current local changes instead of pulling.

To bootstrap an older CLI that has no `update` command yet, run
`git pull && bash scripts/update.sh` from the checkout. The script accepts the
same options as `vox update`. If the installed app is signed with a Developer
ID, set `DEVELOPER_ID` to that identity so the update signs with it too.

App permissions depend on code-signing identity. Changed ad-hoc builds can
lose Microphone and Accessibility grants, so the updater refuses to replace
an app unless the old and new signing requirements are compatible. Reuse the
same identity on every update: the "Vox Local Signing" identity from
`scripts/create-signing-cert.sh` (used automatically), `CODE_SIGN_IDENTITY`, or
`DEVELOPER_ID`. To migrate from
ad-hoc signing to a certificate, or intentionally keep using ad-hoc builds,
run `vox update --allow-permission-reset`, then grant Microphone and
Accessibility access again in System Settings → Privacy & Security (remove
and re-add Vox in Accessibility if necessary).

## Menu bar app

`dist/Vox.app` runs as a menu bar item (no Dock icon). The icon reflects idle,
recording, and transcribing; the popover has start/stop, a level meter, the
Mode menu (see [Apps](#apps-per-app-profiles)), today's numbers, the last
transcript, and **Open Vox**, **History…**, **Insights…** and **Settings…**. The Vox window has a sidebar in three groups:
*Activity* (History, Insights), *Writing* (Vocabulary, Modes, Apps, and
Snippets, marked Soon) and *Settings* (General, LLM,
Output, Privacy & data). While the window is open Vox shows in the Dock and
the app switcher, with its own menu bar (⌘, opens Settings, ⌘W closes the
window); closing it goes back to menu bar only and hands focus to the next
app. **⌘Q there quits Vox itself** (hotkey and menu bar item included, after
any dictation in progress finishes), as in any app; use ⌘W to just close
the window. On macOS 26 and later the
window and popover use Liquid Glass (a floating glass sidebar, raised glass
cards and indigo glass buttons over a lightly blurred desktop); on macOS
13–15 they use a translucent fallback of the same layout. To try a
different backdrop material, `defaults write ai.vox.Vox VoxBackdropMaterial
sidebar` (or `menu`, `hudWindow`, `fullScreenUI`, `underWindowBackground`,
`headerView`; delete the key for the default) and reopen the window. Modes
creates, renames, edits, and deletes modes; a new mode starts from a prompt
skeleton that already has the `<transcript>` framing described under [Modes](#modes).

Default hotkey is **⌃⌥Space**. In the default activation, *Hold, or
double-tap to lock*, holding it is push-to-talk (release to transcribe), and
double-tapping it within ~300 ms records hands-free (a lock shows in the HUD)
until the next press; a single quick tap is discarded. General can
switch to plain press-and-hold or toggle (`vox config set hotkey.activation
holdOrDoubleTap|pressAndHold|toggle`); configs written before this mode
existed keep the activation they already had. After upgrading, run
`make install` (or `vox update`) as well as rebuilding the app: a `vox` CLI
older than this mode can't read `holdOrDoubleTap` from the shared config.
General has a "Record new shortcut…" button that
captures the next chord you press (must include at least one modifier); the
same key/modifiers are settable directly with `vox config set hotkey.key_code`
and `vox config set hotkey.modifiers`. It is registered through Carbon's
`RegisterEventHotKey`, so it needs no Accessibility permission.

A click-through HUD floats under the menu bar (on whichever screen the pointer
is on — or at the bottom of the screen if the pointer or text caret is where
it would go) and follows the whole dictation: a live waveform while recording,
"Transcribing…", "Waiting for LLM…" with the mode, model and elapsed time for
LLM modes, then a brief "Copied"/"Pasted" check — or, if the LLM step failed,
what went wrong (unreachable, timed out, empty reply, HTTP error) plus a note
that the transcript was cleaned up without AI and delivered instead. A recording under 0.4 s with
no sound above the silence threshold (a misclick) is discarded without
transcribing and the HUD just says "Too short";
a transcript with no letters or digits (whisper's "." for silence) pastes
nothing, and a one-word transcript skips the LLM and pastes the local cleanup
(see `recording.min_duration_seconds` and `llm.min_transcript_words`). It
respects Reduce Motion.
`VOX_HUD_DEMO=1 dist/Vox.app/Contents/MacOS/Vox` loops it through every phase
without a microphone or LLM. Stock macOS sounds mark four events:
recording started, recording stopped, dictation finished, and failure. The
overlay and each sound are configurable in General (Sounds, On screen), or under
`feedback.*` via `vox config set`.

**The Vox pill** (off by default: General › On screen › Show the Vox pill, or
`vox config set feedback.show_pill on`) is a small, always-visible pill on
every Space and over full-screen apps. Hover it for Start and Hide ×; drag it
anywhere (it snaps to an edge it's dropped near, and turns vertical on a side
edge); right-click it for Hide, Open Vox and Settings. Its spot is remembered
per display. While it's on, it is the HUD, and after each dictation a bubble
by it shows what was pasted for 3 s (longer while hovered). Clicking it never takes focus from
the app you're typing in.

**Live preview** (off by default: General › Live preview, or
`vox config set live_preview.enabled on`) shows a quick draft of your words in
a bubble by the pill (or the HUD) while you speak, from a small second model
(`base.en`, or `tiny.en` on 8 GB Macs; Settings offers the download). When you
stop, the draft freezes, Vox's full transcription replaces it, and in an LLM
mode "Smoothing…" shows until the cleaned text arrives; the bubble then holds
what was pasted for 3 s (longer while hovered). The draft is display only: it
is never pasted, saved or sent anywhere, and the final pass never waits for it.
English only for now; paused in Low Power Mode or when the Mac is hot.
The text bubbles (the preview, and what was just pasted, which the pill also
shows) are left out of screen shares, screenshots and recordings by default;
`feedback.show_text_in_screen_capture on` (General › On screen) shows them. `scripts/bench-live-preview.sh` measures its decode times.

**Insights.** Insights shows words dictated, speaking speed (WPM,
compared with an average typing speed of 40 WPM, or your own: enter it or take
the quick typing test), filler words, your daily streak, a 30-day WPM chart,
and the apps you dictate into; it is read-only. History lists the sessions
behind it. The popover has a compact "Today" card. Stats rows
(`insights.jsonl`) hold counts and the app dictated into only, never transcript
text, and are kept forever unless you pick a retention period. Optional, off by
default: an LLM pass that puts each dictation in a **category** from a short
list (Coding & tools, Email & messages, Planning & tasks, Docs & writing,
Meetings & notes, Research, Property & business, Personal, Other) and keeps a
specific free-form **topic** under it, plus a one-line summary (shown in Recent
sessions and searchable). By default (**Insights analysis model: Same as
dictation**, `insights.analysis_model_source dictation`) it uses whichever of
your modes' models Ollama already has loaded, so analysis never makes Ollama
unload a model your dictations need (modes on a hosted provider other than the
modes' endpoint are not followed). **Custom** uses the endpoint override, and
on a local Ollama runs only once that model is loaded or nothing is. Analysis
waits in a queue (the stats rows not yet analysed, so it survives a restart)
and runs only at a quiet moment: not during a dictation or for 2 minutes after
one, not under memory pressure or with less than 2 GB free, not when the Mac
is hot or in Low Power Mode, with "When idle" only after a minute without
input, and on a local Ollama only on a model it already has loaded (`/api/ps`)
or when it has none loaded; if Ollama doesn't answer, it waits. macOS can
delay it further (Vox schedules it with `NSBackgroundActivityScheduler`).
Insights and Privacy & data show "Waiting for a quiet moment" and why. A
dictation stops a batch at once; it resumes later. When the analysis endpoint is not on this Mac, Privacy & data says so. Top categories expands each category into its topics,
and "Show these sessions" opens History filtered to it. Edit the list with
"Edit…" in Privacy & data, or with `vox config set insights.categories "A, B, C"`
(`default` restores it). "Other" is always kept, and a model's answer outside
the list never creates a category. Sessions analysed before categories existed,
or in a category you removed, are sorted by keyword rules over their stored
topic and summary. "Re-categorise with the LLM" (`vox stats analyze
--recategorize`) asks the model using only that topic and summary, never the
transcript. "Re-analyze listed" (Privacy & data, with LLM analysis on)
reruns the full pass over up to 25 of the sessions History lists for its
range, search, category and app (the card spells that scope out), while
they are still in session history. "Export JSON…" there asks which
range to export.

**History** is a history of what you dictated (narrow it by range, search,
**All categories ⌄** and **All apps ⌄**), read from session
history on this Mac, grouped by day. Each row leads with the text that was
pasted or copied, then the time, app, mode and category. Hover a row for
**Copy**; click it to expand the full text. When a mode changed the text, a
**Pasted text | Original transcript** switch shows what Vox heard before the mode,
each with its own Copy. If the mode failed, the row says "mode failed · cleaned
up without AI": Vox delivered the `cleanup` version of the transcript instead. Search covers both texts as well as summaries, apps and
categories; a match only in the original shows an excerpt of it, and the row
opens on that tab.
Sessions whose text isn't in session history (an app set to "Don't keep in
session history", history turned off, or cleared or past its limit) say
"Text not kept" and the likely reason. The expanded row's **Move to category…** fixes your stats; when the
LLM had chosen the category, `vox stats` counts the move as the model's miss,
next to how often the keyword rules agree with the LLM's category. Privacy &
data holds every control over this data: Export JSON, Re-analyze,
Re-categorise, the category list, session history, collection and LLM
analysis, per-app rules ("Exclude from Insights", "Don't keep in session
history"), the retention setting, and "Delete…", which removes the Insights
files but not session history.

### Send dictations to a terminal

To dictate while looking at one app (say, a page in your browser) and have
the text land in a terminal (say, an agent session in tmux), open the menu
bar popover and pick a target under **Send to**: any tmux pane, or an
iTerm2 session that isn't just showing tmux. While it's pinned:

- Every dictation is typed into that pane or session, whichever app is in
  front, and the app in front keeps focus. Vox never brings the terminal
  forward, never touches the clipboard, and **never presses Return**: you
  read the text and press Return yourself.
- The HUD shows where the text will go (`→ vox · claude`) while you speak,
  then "Sent to vox · claude". The target's app decides the mode and the
  privacy rules (iTerm2's App mode, say), because that's where the text lands.
- tmux gets a bracketed paste when the pane asks for one (Claude Code and
  modern shells do), so a multi-line dictation can't run line by line;
  otherwise, and always for iTerm2 (`write text` is typed input), the lines
  are joined with spaces. Control characters, including ESC, are removed.
- **It fails closed.** If the pane or session has gone, or the write fails,
  the text goes nowhere else. A small panel holds it with **Send to…** and
  **Copy** until you use or dismiss it (it's in History too, unless the app's
  privacy rule keeps none). Another failure queues behind it ("1 more held")
  rather than replacing it. Like the live text bubble, the panel is hidden
  from screen sharing and screenshots unless **Show dictated text in screen
  shares and recordings** is on. A target that's gone is unpinned; if tmux or iTerm2
  doesn't answer, the pin stays and the popover says Vox couldn't check it.
- The pin lives in memory only: **Unpin** in the popover, the target closing,
  or quitting Vox clears it.

iTerm2 delivery uses AppleScript, so macOS asks once whether Vox may control
iTerm2 (System Settings › Privacy & Security › Automation). It asks only when
you pick **iTerm2 sessions…** in the Send to menu, never just because the
popover or menu opened; until then the menu lists tmux panes only. A pin
always wins over the app's own output setting: the text goes to the
terminal, not the clipboard. Vox finds `tmux`
on `PATH` or in Homebrew's prefix and talks to your default tmux server.
Nothing leaves the Mac.

## CLI

| Command | Purpose |
| --- | --- |
| `vox record` | Record from the microphone and transcribe |
| `vox transcribe <file>` | Transcribe an existing audio file |
| `vox config get/set/list` | Read and edit the shared config |
| `vox config vocab` | Manage custom vocabulary |
| `vox vocab list/add/remove/seed/refresh/clear` | Custom vocabulary, hand-added or seeded from your notes |
| `vox models list/download/set/remove` | Manage whisper models |
| `vox modes list/add/remove/set-default/test` | Manage post-processing modes |
| `vox modes app [list/set/remove]` | Per-app profiles: mode, output (see [Apps](#apps-per-app-profiles)) |
| `vox permissions` | Check microphone and Accessibility access |
| `vox devices` | List microphones and which one the next recording uses |
| `vox stats [--range today\|week\|month\|year\|all] [--since DATE] [--app ID] [--json]` | Dictation stats (same numbers as the app's Insights) |
| `vox stats analyze [--limit N] [--reanalyze] [--recategorize] [--dry-run]` | Run the LLM category/topic/summary pass now; `--recategorize` sorts already-analysed sessions from their stored topic and summary only |
| `vox stats forget (--all \| --before DATE \| --app ID) [--summaries-only] [--yes]` | Delete Insights data (never session history); asks first, or pass `--yes` |

Recording options: `--mode`, `--model`, `--language`, `--output`, `--timeout`,
`--save-audio`, `--pretty`, `--quiet`, `--verbose` (adds whisper.cpp's own
native logging, which is otherwise silenced).

Recording stops on trailing silence, on `--timeout`, at
`recording.max_duration_seconds`, or on the first Ctrl+C (a second one aborts).

### Output destinations

`--output` accepts `clipboard` (default), `auto-paste`, `stdout`, `json`, `none`.
Only `auto-paste` needs Accessibility permission. Progress messages always go to
stderr, so stdout carries the transcript or the JSON envelope and nothing else.

### For agents

Run `vox record --output json --timeout <secs>` as a subprocess and parse
stdout. No clipboard, no GUI, no Accessibility permission:

```bash
vox record --output json --timeout 30
```

```json
{
  "schema_version": 1,
  "ok": true,
  "result": {
    "transcript": "check the deploy logs for errors",
    "raw_transcript": "uh check the deploy logs for errors",
    "mode": "cleanup",
    "mode_kind": "cleanup",
    "model": "small.en",
    "language": "en",
    "duration_ms": 2340,
    "audio_duration_ms": 1800,
    "stop_reason": "silence",
    "started_at": "2026-08-31T14:02:11Z",
    "finished_at": "2026-08-31T14:02:13Z",
    "timings": {
      "recording_ms": 1800,
      "normalize_ms": 0,
      "transcribe_ms": 500,
      "mode_ms": 40,
      "total_ms": 2340
    }
  }
}
```

A failure is reported the same way: `ok: false`, a stable `error.code`, and a
nonzero exit code.

| Code | Exit | Meaning |
| --- | --- | --- |
| `config` | 2 | Bad config, unknown mode, or unknown model |
| `microphone` | 3 | No usable input device |
| `permission` | 4 | Microphone or Accessibility access denied |
| `audio` | 5 | Capture, decode, or normalization failure |
| `model` | 6 | Model missing, corrupt, or failed to load |
| `transcription` | 7 | whisper.cpp failed |
| `timeout` | 8 | `--timeout` elapsed |
| `llm` | 9 | LLM mode failed |
| `output` | 10 | Could not deliver the transcript |
| `cancelled` | 11 | Interrupted |
| `internal` | 1 | Anything else |

`schema_version` is bumped only for breaking changes to this envelope.

A dictation that skipped work says why in `result.skip_reason`, still with
`ok: true`: `tooShort` (the recording was under `recording.min_duration_seconds`
and silent; nothing was transcribed, `transcript` is empty, and no history
entry is written), `noSpeech` (no letters or
digits; `transcript` is empty and nothing is copied or pasted), or
`tooFewWords` (an LLM mode skipped the LLM; `transcript` is the local cleanup).
Session history records the same field for `noSpeech` and `tooFewWords`.

A mode failure is the one exception to the table: whisper.cpp has already
succeeded by then, so `result.transcript` falls back to the local `cleanup` of
the transcript (no network) and `result.fallback` is `"cleanup"` (`"raw"`, with
`raw_transcript` as is, only if cleanup couldn't produce text). The envelope
stays `ok: true` with exit 0, and `result.mode_error` describes what did not
run (timeout, HTTP error, unreachable or missing model, a reply the output
guard rejected). Scripts that require the mode's output should check
`result.mode_error` rather than the exit code alone.

## Configuration

One JSON file is shared by the CLI and the app, at
`~/Library/Application Support/Vox/config.json` (override the directory with
`$VOX_HOME`). Edit it with `vox config set <key> <value>`; `vox config list` shows
every key.

If the file can't be read (say, a typo from a hand edit), Vox never writes
over it. The app shows the error at the top of its window and refuses to
save changes until you fix the file and click
**Reload**, or click **Back Up and Use Defaults** (which moves it aside as
`config.invalid-<time>.json`). If the file was unreadable when the app
started, it runs on default settings with session history, Insights and
analysis turned off in the meantime, since it can't know whether you turned
them off. `vox` commands report the error and change nothing. Keys an older Vox or `vox` doesn't know, written by a newer one, are
kept when it saves.

Notable keys: `model`, `default_mode`, `language`, `vocab`, `hotkey.*`,
`recording.max_duration_seconds`, `recording.silence_timeout_seconds`,
`recording.silence_threshold_db`, `recording.min_duration_seconds` (default
`0.4`: a shorter microphone recording that never gets louder than
`recording.silence_threshold_db` is a misclick, discarded without
transcribing, nothing pasted and nothing added to history; a brisk "no" with
speech in it is still transcribed; `0` turns it off), `output.destination` (the popover has a
Paste/Copy switch for it), `output.restore_clipboard_after_paste` (default
`true`: about a second after an auto-paste, the clipboard is put back as it
was, unless something else was copied in the meantime; skipped when the old
contents were a password manager's concealed/transient item, or when pasting
into a remote-desktop/VM viewer, where the transcript is left on the clipboard;
`vox record --output autoPaste` therefore waits that extra second before
exiting while restore is on),
`output.session_history_limit` (`null`/`off` keeps every entry forever),
`output.keep_recordings` (`off` by default; `7d`, `30d` or `forever`, see
[Kept recordings](#kept-recordings)),
`feedback.*`, `llm.provider`, `llm.base_url`, `llm.model`, `llm.api_key_env_var`,
`llm.max_output_tokens` (`null` by default, which omits the cap entirely).

Vox never stores an API key: `llm.api_key_env_var` names the environment variable
to read it from.

`llm.base_url` may only use `http://` for a loopback host (the default
`http://127.0.0.1:4000/v1` qualifies); anything else has to be `https://`, since
the transcript and the API key would otherwise cross the network in cleartext.
For a plain-HTTP LiteLLM on a network you trust,
`vox config set llm.allow_insecure_http true` opts out.

### Microphone

By default Vox records from the system default input. If that input is a
Bluetooth headset that is also playing audio (AirPods, for example), Vox uses
the built-in mic instead. Opening a headset's mic switches it into call mode,
which interrupts playback and lowers its quality until the recording ends. The
built-in mic is skipped while a MacBook's lid is closed.

- `vox devices` lists inputs and marks the one the next recording will use.
- `vox config set recording.input_device_uid <uid>` pins a device, including
  the headset mic. `default` goes back to automatic selection.
- `vox config set recording.prefer_built_in_mic false` always uses the system
  default.

Both are also in the app: General → Microphone.

### Custom vocabulary

```bash
vox config vocab --add "Kubernetes, LiteLLM, GGUF"
vox config vocab --show-prompt
```

Terms are injected as whisper.cpp's initial prompt, so they bias the decode
itself rather than being search-and-replaced afterwards. LLM modes get the same
list appended to their system prompt as spelling guidance.

#### Seeding vocabulary from your notes

Vox's speech models have never seen your project names, contacts, or
jargon. Rather than learning from Vox's own (possibly wrong) transcripts,
`vox vocab seed` mines text you already wrote correctly:

```bash
vox vocab seed ~/Obsidian ~/notes/glossary.txt   # recursive; .md and .txt only
vox vocab list                                    # merged vocabulary with source + weight
vox vocab remove Foobar                           # drop a term (stays excluded on refresh)
vox vocab refresh                                 # re-scan the same paths after you write more
vox vocab clear                                   # forget the seeded terms, keep hand-added ones
```

Extraction is fully offline. Every token in the corpus is scored against a bundled
general-English frequency table:

```
score(w) = log2( (count(w) / N) / p_ref(w) )
```

where `N` is the corpus token count and `p_ref(w)` is the word's share of the
reference corpus (words the reference has never seen get a floor of half its
rarest entry). Terms seen fewer than 2 times, shorter than 3 characters, or
scoring under 2 bits (less than 4x as common as in general English) are
dropped; the top 200 survive, in their most common casing. Tune with
`--max-terms`, `--min-count`, `--min-score`. Fenced code blocks and URLs are
skipped; hidden folders such as `.obsidian` and `.git` are not scanned.

**Where the terms go.** All terms bias Vox's transcription, on this Mac. An
LLM mode's request also carries a short glossary: only terms the dictation
sounds like (a near-spelling, or the term split into words), at most 12 seeded
terms and 400 characters, hand-added terms first. Seeded terms come from your
private notes, so by default they are sent only to a model running on this Mac
(see below). If a mode uses a remote endpoint or a local proxy, it gets your
hand-added terms but not the seeded ones, unless
you turn on "Also send seeded terms to that endpoint" in Settings →
Vocabulary (or `vox config set vocab.send_seeded_to_remote_llm true`). Files
over 5 MB are skipped when seeding, and `vocab/corpus.json` is readable only
by you.

The reference table is the top 50,000 words of
[hackerb9/gwordlist](https://github.com/hackerb9/gwordlist) (derived from
Google Books Ngram counts, CC BY 3.0), compiled in as
`Sources/VoxKit/ReferenceWordFrequencies.swift`; regenerate it with
`scripts/generate-reference-frequencies.sh`.

Results are cached at `~/Library/Application Support/Vox/vocab/corpus.json`
(same directory rules as `config.json`) with the source paths, options, term
scores/counts, and your exclusions. Dictation reads that small file once per
pipeline; extraction never runs on the inference path. Seeded terms carry
weight `0.5`, hand-added ones `1.0`: user terms lead the transcription prompt, are
the last to be truncated from it, and win any case-insensitive collision.

Extraction is linear in corpus size, about 30 MB of text per second in a
release build (400 files / 8 MB / 870k tokens in 0.25 s on a Linux VM), so a
few-thousand-note Obsidian vault seeds in seconds. Debug builds are several
times slower.

### Modes

- `raw`: the transcript, untouched
- `cleanup`: local rule-based filler and stutter removal, no network
- `prompt`, `email`: built-in LLM modes (`prompt` keeps your wording verbatim
  apart from filler)
- `smooth`: LLM mode for thinking out loud. On top of filler removal it
  resolves self-corrections ("Tuesday, no wait, Wednesday", "actually maybe we
  don't need the link, just the paragraphs") to your final intent, and formats
  enumerated steps as a list. It never adds or answers anything. Existing
  configs get it added once; deleting it sticks.
- your own: the app's Modes ("New mode"), or `vox modes add <name> --prompt "..."`

A mode's prompt is the system message; the transcript arrives as the user
message wrapped in `<transcript>…</transcript>`, which keeps a small model from
answering a transcript instead of editing it. Write custom prompts against that
shape, and tell the model not to echo the tags.

LLM modes talk to an OpenAI-compatible `/v1/chat/completions` endpoint, by
default a local LiteLLM at `http://127.0.0.1:4000/v1`.

A mode can carry worked `examples` (`[{"input": …, "output": …}]` in
`config.json`), sent ahead of the transcript as real user/assistant chat turns:
small local models follow an example much more reliably than a rule. `smooth`
ships with four.

Every LLM mode has an output guard. If the reply is under 40% or over 120% of
the raw transcript's word count (`smooth` allows down to 25%, since it deletes
abandoned clauses), or reads like an answer ("Sure, here's…"), Vox delivers the
transcript cleaned up without AI instead and the HUD says "LLM output looked wrong". Dictations
under 8 words skip the ratio check. A custom mode meant to rewrite (translate,
summarize) can turn it off with `vox modes add <name> --no-output-guard …`
(`"output_guard": {"enabled": false}` in `config.json`), or set its own bounds
with `--min-word-ratio`/`--max-word-ratio`. Output in a script written without
spaces (Chinese, Japanese, Korean, Thai) skips the ratio check when the
transcript isn't in one.

To compare prompts and local models on your own dictations:

```bash
vox modes eval --mode smooth --models phi4-mini:3.8b-q8_0,gemma4:26b --last 30
vox modes eval --mode smooth --prompt-file my-prompt.txt --ids <session-id>
```

This re-runs the mode on each dictation's raw transcript and writes a
side-by-side HTML and JSON report. It includes per-model p50/p95 latency, the
word ratio, and guard flags. The report goes under
`~/Library/Application Support/Vox/evals/`. It only runs against a model on
this Mac (see "Which endpoints count as on this Mac" below), because requests
and reports contain your real transcripts. The synthetic suite may use any
endpoint.

To check self-correction handling without your history, run the built-in
synthetic backtracking suite:

```bash
vox modes eval --mode smooth --suite backtracking --models phi4-mini:3.8b-q4_K_M,gemma4:26b
vox modes eval --suite backtracking --category numbers,multiple
```

It has 40 invented dictations: coding commands, messages, numbers and dates,
abandoned ideas, lists with a replaced item, questions, several corrections in
one, and some with nothing to correct (wording such as "X is one option, or maybe
Y" must survive). Each output is scored **correction resolved** (no abandoned
phrase left in) and **content kept** (every phrase that must survive is still
there). The report shows totals per model and a per-category table. None of the
suite's cases are the Smooth mode's own few-shot examples.

### Ideal outputs (the gold corpus)

To score models and prompts on your own dictations, Vox needs to know what a
mode *should* have produced. Expand a dictation in History:

- **Mark as Ideal** saves the pasted text as is, when the mode got it right.
- **Edit as Ideal…** lets you write what it should have produced (for any
  dictation; the ideal is for its LLM mode, or your default LLM mode).

A saved ideal shows a ★ Ideal tag; expand it again to edit or remove it.
Mark as Ideal never replaces an ideal already saved (say, from the command
line), and an edit saves only if nobody changed the ideal since you opened it;
an edit keeps the mode the ideal is for, and takes the dictation's current
original transcript (after Replace Original Transcript). From the command
line (`last` is the latest dictation, even a failed one):

```bash
vox gold list                      # newest first; --json for full text
vox gold add last                  # mark the last dictation's output as ideal
vox gold add <session-id> --text "What it should have said."
vox gold remove <session-id>       # or: vox gold remove all --yes
```

Each ideal keeps a copy of the raw transcript, so it outlasts the history
limit. Ideals live in `evals/gold.json` (0600) with a change log of ids and
revisions; Clear history deletes them, and Privacy & data has a Delete (which
also deletes a `gold.json` this Vox can't read). Forgetting an app's Insights
data drops the app from its ideals. They are only ever sent to a model on this
Mac.

### The evaluation engine

`vox eval` scores each LLM mode's **candidates** against your ideals. A
candidate is a mode, a model and a prompt version; the mode as configured
today is always one. It never changes which model or prompt a mode uses: it
reports and recommends.

```bash
vox eval                                  # scores per candidate + recommendation
vox eval prompt add smooth-v8 --mode smooth --file prompt.txt --label "Lighter edit"
vox eval candidate add --mode smooth --prompt smooth-v8
vox eval candidate add --mode smooth --model qwen3:4b
vox eval run                              # now, on models Ollama already has loaded
vox config set evaluation.schedule while_away   # (default) | manual | off
```

Each output gets a **similarity** to its ideal (1 − word error rate, with
numbers normalized, so "4:30" matches "four thirty"), kept apart from **rule
errors**, which are never blended into one score:

- the output guard failed (too short or too long, or the mode answered
  instead of editing);
- it dropped a run of the ideal's words;
- it kept a phrase you took back (a correction left unresolved);
- it lost or respelled a number, name, path or URL;
- it misspelled a vocabulary term.

Leftover fillers are counted but aren't errors. A recommendation needs at
least 5 ideals for the mode. It also needs a challenger that is 2 points more
similar with no more errors per 10 ideals.

**When it runs.** The Vox app runs candidates only in deep idle: the screen
locked or 20 minutes without input, on power, plus every Insights condition
(no dictation in the last 2 minutes, no memory pressure, ≥2 GB free, not hot,
Low Power Mode off). A batch checks before every request and stops the moment
you come back, start dictating, unplug, or Insights starts an analysis pass
(and Insights waits for a batch to finish).

- A candidate on a model Ollama doesn't have loaded may push your dictation
  model out. So it runs only in deep idle, and at most 2 such models load per
  batch (an empty Ollama takes one model free; a second one counts).
- Afterwards, even when a dictation cut the batch short, the engine unloads
  what it loaded and loads back every model that was resident before (your
  default mode's, or an app mode's), with that mode's keep_alive.
- `vox eval run` never does that swap; it skips such candidates and says why.
  It checks again what Ollama holds before each model change, refuses to
  start during a dictation in the app, and stops if one starts or memory gets
  tight.

A request cut short by a dictation isn't filed as the model's failure; that
ideal is tried again next run. A score counts as current only while the
ideal, the endpoint and generation settings, the glossary, the guard and your
vocabulary are what it was scored with; change any and it is scored again.
A request that times out, can't connect or loses its connection, or gets a
busy-server reply (HTTP 408, 429, 5xx) isn't held against the model: it is
tried again in a later run, 10 and then 40 minutes on, and counts as a
failure only after the third attempt. A model's own error (another HTTP
error, an empty or invalid reply) counts at once.

Everything stays on this Mac. A candidate whose endpoint isn't on this Mac (see
"Which endpoints count as on this Mac") or isn't Ollama is skipped. Outputs
are cached in `evals/outputs.json` (0600) and run summaries (no text) in
`evals/runs.jsonl`; both are deleted with session history, by `vox eval
reset`, and by Delete in the Evaluation pane or in Privacy & data (which also
deletes your blind picks). A batch still running when you delete drops what
it would have written. Removing an ideal deletes its outputs and picks.
Prompt versions live in `evals/prompts.json`.

**Blind A/B.** Numbers miss things only you can judge. `vox eval compare`
shows what you said and two candidates' outputs for it, in random order with
no names. You pick A, B, a tie, or both wrong, then it says which was which.
The Evaluation pane in the Vox window (Settings › Evaluation, under LLM) has
the same card; press A, B, T, X or S. The pane also shows each mode's
recommendation, a candidates table (match, errors per 10 ideals, typical
time, your picks), the match over recent runs, the corpus, the schedule and
Run Now.

Only outputs already scored are shown, and pairs whose text is the same after
normalizing are skipped. Picks rank candidates with Bradley–Terry; `vox eval`
shows each candidate's win rate with a 95% interval, so three picks don't read
as a verdict. Picks hold ids only (`evals/picks.json`, 0600) and are deleted
with session history; `vox eval reset` keeps them.

```bash
vox modes add bullets --prompt "Rewrite the given transcript as terse bullet points. Output only the bullets, no tags or commentary."
vox modes test bullets "so we should probably ship the fix today and tell support"
vox record --mode bullets
```

### Apps (per-app profiles)

The Vox window's **Apps** pane holds one profile per app. Each row sums up
what's different there ("raw · Copy only · no History"); click it to open
the app's settings:

- **Mode**: Raw in Terminal, Email in Mail; Default follows "Any other app".
- **After dictating**: Default, **Paste**, **Copy** (clipboard only, for a
  browser where a paste could land in the wrong field) or **Neither** (kept
  in History and the menu bar's last dictation). If the app also keeps no
  History, a ⚠ says nothing else keeps the text: copy it from the menu bar.
- **Restore clipboard** (only with Paste): Default, On or Off.
- **Keep in History** and **Count in Insights**: the same per-app rules as
  Privacy & data, which links here.

**Reset to default** takes the app off the list. For an app with a privacy
rule it reads **Reset mode and output**: those go back to Default and the
privacy rule stays (turn it off with its own switches). **Add app** lists the
apps you dictate in that have no settings yet, most-dictated first (from the
Insights log, last 30 days), then the apps open now, then **Choose another
app…**. A new app starts with everything on Default. Renaming a mode carries its rules along; deleting a mode
drops its rules, so those apps go back to the default.

Where it's stored: the mode stays in `app_modes` and privacy in
`insights.excluded_apps`, as before, so an existing config needs no
migration and older builds keep reading both. Output settings are a new
top-level `app_profiles` list (`bundle_id`, `output`: `autoPaste`,
`clipboard` or `none`, `restore_clipboard`). An older Vox keeps it on save
but ignores it; a dictation in a CLI (`vox record`) never uses it.

Which mode a dictation uses, in order:

1. A mode picked in the menu bar's Mode menu. It applies to the **next
   dictation only** (hotkey or Start, whichever comes first), **in the app the
   menu showed**, and **within 10 minutes**; then it clears. Switching to
   another app also clears it. While one is pending the menu says "Next
   dictation in <app> only, within 10 min" with a Reset link.
2. The rule for the app the text goes to. For a hotkey dictation, that's the
   frontmost app. For one started from the menu bar, it's the last app you
   were in before Vox (where the text is pasted). With Vox's own window in
   front, a hotkey dictation goes into Vox, so no app's rule applies.
   Whichever app this picks also gets its Privacy & data rules ("Exclude from
   Insights", "Don't keep in session history", and so no kept recording) for
   that dictation. Its mode and its privacy rules always follow the same app.
3. `default_mode`.

A rule naming a mode that no longer exists is skipped (that app gets the
default mode) rather than failing the dictation. Vox itself can't have a rule.

With an app in front, the Mode menu shows "Mode in <app>" and a checkbox,
**Always use <mode> in <app>**, which makes the shown mode that app's rule in
one click (unchecking it removes the rule).

**Changed:** the popover's Mode menu used to set the default mode, and no
longer does. Set the default in the Modes pane, in Apps' "Any other
app" row, or with `vox modes set-default <mode>`.

```bash
vox modes app                              # list rules, then "Any other app"
vox modes app set com.apple.Terminal raw   # bundle id, then mode
vox modes app output com.brave.Browser copy                    # paste, copy, none or default
vox modes app output com.apple.Terminal default --restore-clipboard off
vox modes app remove com.apple.Terminal    # mode and output; privacy rules stay
```

`vox record` and `vox transcribe` don't use app rules. From the CLI the app in
front is the terminal that ran vox, so they keep `--mode` or `default_mode`.
Rules are stored in `config.json` as `app_modes`, a list of
`{"bundle_id", "mode", "app_name"}`. An entry Vox can't read (no mode, say,
or a second rule for the same app) is skipped rather than making the whole
file unreadable: Vox warns on stderr and in the Apps pane, and keeps the
entry in the file unchanged when it saves. (A second rule for an app goes
when that app's rule is removed, so the removal sticks.) A Vox or `vox` from before App
modes doesn't know `app_modes` and deletes it when it saves a setting, so
update the app and the CLI together.

### Local LLM setup

A fully local setup needs two more things running alongside Vox: a local
inference server and a router. Recommended: [LiteLLM](https://github.com/BerriAI/litellm)
for the router, since it uses the same OpenAI-compatible protocol that most
tools already support, and [Ollama](https://ollama.com) for the inference
server, since it's lightweight to install and works with LiteLLM out of the
box. This combination also makes it easy to add a cloud provider later; see
Providers below. Any other OpenAI-compatible local server, such as
llama.cpp's own server, vLLM, or LM Studio, works too.

Recommended model: [`phi4-mini`](https://ollama.com/library/phi4-mini), which
is small, fast, and not a reasoning model. A reasoning model spends its output
budget on chain-of-thought before answering, which surfaces as `LLM response
contained no message content`.

```bash
brew install ollama uv
ollama pull phi4-mini:3.8b-q8_0
uv tool install 'litellm[proxy]'
```

```yaml
# litellm-config.yaml
model_list:
  - model_name: ollama/phi4-mini:3.8b-q8_0
    litellm_params:
      model: ollama/phi4-mini:3.8b-q8_0
      api_base: http://localhost:11434
```

```bash
litellm --config litellm-config.yaml --port 4000 --host 127.0.0.1   # matches Vox's default llm.base_url
vox config set llm.model ollama/phi4-mini:3.8b-q8_0
vox modes test prompt "so like we should probably fix the login bug today"
```

`--host 127.0.0.1` keeps the proxy off the network. Without it, LiteLLM binds
every interface (`0.0.0.0`), so anyone else on the LAN could reach an
unauthenticated proxy in front of your local model. Skipping LiteLLM and
pointing Vox straight at Ollama's own OpenAI-compatible endpoint also works,
at the cost of the routing LiteLLM would otherwise give you (see below).
Ollama expects the model's bare name, not the `ollama/`-prefixed one LiteLLM
routing uses:

```bash
vox config set llm.base_url http://127.0.0.1:11434/v1
vox config set llm.model phi4-mini:3.8b-q8_0
```

#### Speed

Most of the wait after you stop talking is the LLM. Four settings help:

- `llm.warm_on_hotkey` (default on): when a dictation starts in an LLM mode,
  Vox asks Ollama to load the model, so a cold load overlaps with your
  speaking. It only applies to loopback endpoints, and does nothing on a
  non-Ollama server.
- `llm.keep_alive` (e.g. `30m`, or `-1` for always): how long Ollama keeps
  the model loaded. Ollama's OpenAI-compatible endpoint ignores `keep_alive`
  and resets the expiry to its default (5 minutes, or `OLLAMA_KEEP_ALIVE`) on
  every request. Vox therefore re-sends it through Ollama's native API after
  each LLM call. Setting `OLLAMA_KEEP_ALIVE` on the Ollama server does the
  same for every client. A cold first call took 6 s for phi4-mini and
  15–22 s for 26–35B MoE models, against about 3 s warm.
- `llm.disable_thinking`: sends `reasoning_effort: "none"`. It's a global
  setting, so it also goes to a mode's own remote endpoint. If every LLM
  dictation then fails with HTTP 400 in the HUD, that provider rejects the
  parameter; turn this off. Reasoning models
  (gemma4, qwen3.x) otherwise think before cleaning up, which cost 10–50 s
  per dictation in testing.
- `llm.output_token_factor` (default off): caps `max_tokens` relative to the
  input. It only limits a model that runs away; in testing it didn't make
  normal output any faster.
- `llm.min_transcript_words` (default `2`): an LLM mode sends a transcript
  with fewer words to no LLM and pastes the local `cleanup` of it instead, so
  a stray "Okay." doesn't wait seconds for a model. `0` sends any transcript
  with a word in it. Scripts without spaces (Chinese, Japanese, Thai) count
  characters. It applies to every LLM mode, so a translate or reformat mode
  also gets only the cleanup of a single word; set it to `0` if that matters.
  A transcript with no letters or digits never reaches an LLM in any mode and
  pastes nothing.

### Providers

Everything above stays on the machine; going to a hosted API for one mode or
all of them is a config change, not a different setup. A provider is a preset
for the endpoint and key-variable pair, so a hosted API is one choice rather
than a URL to look up. `vox config providers` lists them with their key
variables and whether each is set in the current environment.

```bash
vox config providers
vox config set llm.provider openai
vox config set llm.model gpt-4o-mini
export OPENAI_API_KEY=…
```

Anything not in that list works by setting `llm.base_url` and
`llm.api_key_env_var` directly. The app's LLM pane edits the same fields, and shows
whether the key variable is visible to the app. The menu bar app inherits the
login environment, not your shell's, so a hosted key usually needs
`launchctl setenv OPENAI_API_KEY …` (or a login item) rather than a line in
`.zshrc`.

A single mode can go somewhere else: a cheap local model for `cleanup`-style
rewrites, a hosted one for `email`.

```bash
vox modes add email-pro --prompt "..." --provider openai --model gpt-4o
```

The same fields are per-mode in the app's Modes. A mode's endpoint does not
inherit the global key variable or the `llm.allow_insecure_http` opt-in, both of
which were chosen for the global endpoint: give the mode its own
`--api-key-env`. Modes that override nothing keep using `llm.*`.

### Session history

Every dictation, successful or not, is logged to
`~/Library/Application Support/Vox/sessions.json`, newest first: start/finish
time, mode, model, stop reason, per-stage timings, both the raw whisper.cpp
transcript and the mode output, and on failure the error code/message. It
doubles as a correction/fine-tuning dataset, not just a clipboard safety net.
Unbounded by default; `output.session_history_limit` caps it if you want that.

```bash
vox config set output.keep_session_history false      # turn logging off
vox config set output.session_history_limit 200        # cap it instead of keeping everything
```

In the app, Privacy & data → Session history has the same controls plus "View
session data" (opens the file) and "Clear history now…" (asks first).

### Kept recordings

Off by default. With `output.keep_recordings` set to `7d`, `30d` or `forever`
(the Vox window → Privacy & data → Recordings), each dictation's audio is
saved as `recordings/<session id>.aac` in the support directory: AAC, 16 kHz
mono at 24 kbit/s, about 3 KB per second of speech (6 MB is a little over half
an hour of dictation). Recordings never leave the Mac.

- The folder is owner-only (0700) and every recording 0600, whatever
  `VOX_HOME` points at; files from before that are tightened at the next sweep.
  It is excluded from Time Machine (a local snapshot taken before can still
  hold a copy until macOS removes it). A symlink in place of `recordings/` is
  refused, never followed.
- A recording lives only as long as its session history entry: trimmed past
  `output.session_history_limit` or cleared, its audio goes too. With session
  history off, nothing is recorded, and an app set to "Don't keep in session
  history" never keeps audio. `vox transcribe <file>` keeps none (the file
  already exists).
- 7 and 30 days count from when the dictation was recorded. Expired recordings
  are deleted when the app starts, once a day, and after each `vox record`.
- Off takes effect at once, from the app or `vox config set
  output.keep_recordings off`: existing recordings are deleted right away, and
  a running app re-reads the setting from `config.json` before saving each
  recording (a save still encoding when recordings go off, or when history is
  cleared or recordings deleted, is dropped).
- Fail safe: only a setting this version understands deletes anything.
  - "off" is written out explicitly. A missing key (never set, or dropped by
    an older `vox` rewriting `config.json`) records nothing and deletes
    nothing. It is shown as such, never as Off: `vox config get` prints
    `unset`, and with recordings kept, Privacy & data and `vox recordings
    list` say "Not set" (kept, not expiring, not recording) until you pick a
    period, or Off to delete them. `vox config set output.keep_recordings
    unset` removes the key.
  - A `config.json` that can't be read (a value from a newer Vox, a typo)
    records nothing and deletes nothing; the app never falls back to its
    cached or default config for this.
  - A value written by a newer Vox (say `90d`) is kept as written: this
    version records nothing and deletes nothing until you pick a period.
  - A `sessions.json` that can't be decoded is moved aside as
    `sessions.corrupt-<time>.json` (0600) instead of being overwritten by the
    next dictation, which starts a new history; dictation and recordings carry
    on as usual. History shows a one-time notice, `vox record` says so on
    stderr, and Privacy & data › Session history lists the file with Show in
    Finder and Delete. While it exists, recordings from before aren't treated
    as orphans. Delete, Clear history and "Delete all Insights data" remove
    it.
  - A clock change doesn't block saves: delete-all bumps a counter in
    `recordings.generation` rather than stamping a time. Expiry does follow
    the wall clock, so a clock set far ahead expires 7- and 30-day recordings
    early.
- In History, an expanded row with a recording has Play and
  "Re-transcribe with…" (any installed model). One re-transcription runs at a
  time, and starting a dictation stops it (even before it reaches
  whisper.cpp; a model still loading finishes loading first). The result shows under the text
  with the words that differ marked. "Replace original transcript…" (confirmed)
  makes it the session's original transcript in history and marks the entry
  re-transcribed; the pasted text always stays what was pasted.

```bash
vox config set output.keep_recordings 30d
vox recordings list                                  # sessions with a recording (id prefix, length, model)
vox transcribe --session 3f2a9c1e --model base.en    # re-run one; raw mode to stdout, installed models only; history is untouched
vox recordings eval small.en base.en                 # WER of base.en against small.en + a word diff per session
vox recordings eval small.en base.en --changed-only --limit 50 --json
vox recordings clear --yes                           # delete them all (history stays)
```

`vox recordings eval` transcribes every kept recording with both models (raw,
no mode or LLM; both must already be installed) and reports the word error rate
of B with A as the reference, over all sessions and per session, with diffs in
`[-only in A-]{+only in B+}` form. Neither model is ground truth, so the number
measures how much they disagree; the diffs show where.

### Flagging a dictation as wrong

When Vox gets one wrong, flag it: in History, expand the row and click **Flag**
(or right-click › Flag as Wrong…), or run `vox issues flag`. A flag keeps a
copy of what Vox heard, what was pasted, the mode, model, app and the exact
vocabulary prompt in `issues/issues.json`, and checks right away whether Smooth
dropped four or more words with no "scratch that"-style cue. "What did you
say?" is optional; it is kept as what you meant and never changes your
vocabulary. With a kept recording, the clip is copied to `issues/audio/` and
kept until you unflag it, even after the recordings period; deleting all
recordings, turning recordings off, **Delete flagged clips** (Privacy & data)
and clearing session history delete it. Everything stays on this Mac.

```bash
vox issues flag last --said "what I actually said"   # or a session id prefix
vox issues list                                       # newest first; smooth? / clip / said marks
vox issues show 3f2a9c1e                              # you said / Vox heard / pasted / the check
vox issues unflag 3f2a9c1e                            # removes the flag and its clip
vox issues delete-clips --yes                         # every flagged clip; the flags stay
vox issues export ~/vox-issues                        # manifest.jsonl + audio/, owner-only, in a new folder
```

`vox issues export` refuses a folder inside a git work tree (`--allow-repo`)
and a synced one: iCloud Drive, `~/Library/CloudStorage` (Dropbox, OneDrive,
Google Drive), an older client's `~/Dropbox`, `~/OneDrive…`, `~/Google Drive`,
`~/Sync` (Syncthing) or `~/Resilio Sync`, any folder below a sync root's marker,
or Desktop and Documents while iCloud syncs them (`--allow-synced`). It also
refuses a network volume, such as an SMB, AFP or NFS mount (`--allow-network`).
An erase that lands mid-export removes what it wrote. Each manifest line is `{id, audio, said, heard, pasted,
mode, model, flagged_at, smooth_suspect, note}`.

Insights keeps its own files next to it: `insights.jsonl` (one row of counts
per dictation, no text) and `insights-analysis.jsonl` (LLM categories, topics,
summaries, and the categories you moved by hand). On first run it backfills stats from `sessions.json`
(with no app). The LLM pass reads transcripts from session history, so an
entry already removed from history is skipped. Settings live under
`insights.*` (`vox config list`).

## Meetings

Vox can transcribe a meeting recording with speakers, on this Mac. See
[docs/meetings.md](docs/meetings.md) for the pipeline, the speaker transcript
format and the speaker detection models.

```bash
vox meeting models download                        # once: speaker detection, 21.6 MB
vox meeting transcribe call.m4a --label 'Speaker 1=Alex' > call.txt
vox meeting transcribe call.m4a --format json --out call.json
```

**Credits:** speaker detection uses pyannote's speaker-diarization-community-1
pipeline with WeSpeaker embeddings and BUT Speech@FIT PLDA parameters, converted
to Core ML by Fluid Inference
([FluidInference/speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml)),
under [CC-BY-4.0](https://creativecommons.org/licenses/by/4.0/). The weights are
modified (Core ML) conversions, downloaded only when you ask for them. The
[FluidAudio](https://github.com/FluidInference/FluidAudio) package that runs them
is Apache-2.0.

## Security notes

- **The local signing identity proves less than it looks like.**
  `security import -T /usr/bin/codesign` limits which *program* can use the
  key without a prompt, not which caller runs that program. Any process
  running as your user can run `codesign` with "Vox Local Signing" and
  produce an app macOS treats as Vox, inheriting its Microphone and
  Accessibility grants. It protects against ad-hoc rebuilds losing
  permissions, not against malware already running as you. A Developer ID or
  a separate keychain would raise the bar.
- **Which endpoints count as on this Mac.** A loopback URL isn't enough: a
  LiteLLM proxy on `127.0.0.1:4000` is loopback and can forward to a cloud
  provider. Vox treats an endpoint as keeping your text on this Mac only
  when it's Ollama (port 11434) or LM Studio (port 1234) on a loopback host,
  or a loopback endpoint you list yourself:
  `vox config set llm.on_device_endpoints http://127.0.0.1:8080/v1` (comma
  separated; `none` clears it). Every other loopback port is treated like a
  remote host: seeded vocabulary isn't sent to it, Privacy & data and
  `vox stats` say where Insights text goes, Insights won't follow a mode to
  it, and `vox modes eval` refuses to run your dictations against it.
  An Ollama cloud model (`gpt-oss:120b-cloud`, any `:cloud` or `-cloud` tag)
  runs on ollama.com even though Ollama serves it on 11434, so it counts as
  off this Mac too. So does a host that is only a name for loopback
  (`something.localhost`): only `localhost` and literal loopback addresses
  are trusted. Requests to an LLM never follow a redirect and never go
  through a system proxy when the endpoint is loopback. What Vox can't see
  is a tunnel or forwarder listening on a trusted port (`ssh -L
  11434:gpu-box:11434`, a reverse proxy on 1234): if you run one, your text
  goes wherever it does.
- **`config.json` is trusted.** Anything that can write it can point
  `llm.base_url` (or a mode's endpoint) somewhere else and receive your
  transcripts. Vox rejects cleartext `http://` to non-loopback hosts unless
  `llm.allow_insecure_http` is set, but it can't tell a legitimate HTTPS
  endpoint from a hostile one.
- **Auto-paste and the clipboard.**
  - Before restoring your previous clipboard, Vox checks every pasteboard
    item for password-manager concealed/transient markers. While a restore is
    pending, the transcript itself is marked `org.nspasteboard.TransientType`
    so clipboard managers don't keep it.
  - The restore is skipped if the frontmost app changed before the paste
    settled, or if no other app was in front to receive it.
  - If the target app silently ignores the ⌘V (focus not in a text field),
    the restore still happens and the transcript is no longer on the
    clipboard. Clipboard managers didn't record it either, because it was
    marked transient. It is still in the popover's "Last transcript" and in
    session history (if enabled); turn off `output.restore_clipboard_after_paste`
    if you'd rather it stayed on the clipboard.
  - When the target is a terminal (Terminal, iTerm2, Warp, kitty, Ghostty,
    WezTerm, Alacritty, …), trailing newlines are stripped, so the last line
    of a pasted command doesn't run on its own. Inner newlines still run each
    earlier line in a shell without bracketed paste (most modern shells and
    terminals have it on), so check multi-line pastes.

## Development

```bash
make test    # swift test: the platform-independent core
make lint    # swift-format lint, if installed
make clean   # or: make distclean, which also drops the whisper.cpp build
```

`VoxKit` holds everything portable (config, modes, LLM client, JSON contract) and
is what the test suite covers. `VoxCore` holds the macOS-only pipeline (audio
capture, whisper.cpp bridge, output routing); `VoxCLI` and `VoxApp` are thin
front-ends over it, and neither wraps the other.

Not implemented yet: voice commands and live streaming transcription. Deferred
feature work is tracked as [`feature`-labeled
issues](https://github.com/jbarlas/vox/issues?q=is%3Aissue+is%3Aopen+label%3Afeature).
