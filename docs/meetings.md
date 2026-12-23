# Meetings

Vox turns a meeting recording into a transcript split by speaker, entirely on
this Mac: whisper.cpp for the words (the same engine and model files as
dictation, with token timestamps), a local diarizer for who spoke when, and a
merge that joins the two. Nothing is sent anywhere; nothing is written to
session history, Insights or kept recordings.

## Pipeline

```
audio file ─▶ AudioNormalizer (16 kHz mono)
           ├▶ whisper.cpp: segments + per-word times (TimedTranscript)
           └▶ Diarizer: speaker turns (SpeakerTurn)
                         ─▶ DiarizationMerge ─▶ SpeakerTranscript ─▶ txt / json
```

- `MeetingTranscriber` (VoxKit) runs recognition, then diarization, then the
  merge. A **diarization failure never loses the transcript**: it falls back
  to one speaker and records why in `diarization_error`, the same rule as a
  mode failure in `DictationPipeline`.
- `DiarizationMerge` gives every word to the speaker turn its time overlaps
  most (the nearest turn when it overlaps none), so a whisper segment that
  spans a change of speaker is split at the word. A lone word between two runs
  of one voice is treated as timing jitter. An unfinished sentence of one voice
  joins its continuation when it follows within 1.5 s; a finished sentence
  starts a new line, so every line is readable and seekable. Voices are
  numbered `S1`, `S2`, … in order of first speech and shown as "Speaker N"
  until named.
- `Diarizer` is a protocol (VoxKit). Backends: `FluidAudioDiarizer` (VoxCore,
  the default), `SingleSpeakerDiarizer` (`--speakers 1`), and
  `UnavailableDiarizer` (no models yet, or a build without FluidAudio). Tests
  use a fake. A channel-split diarizer (microphone vs. system audio) is the
  planned phase 2 backend; sherpa-onnx would be the Linux one.

## Speaker detection models

| | |
|---|---|
| Package | [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.18.8 (SwiftPM, Apache-2.0), offline pipeline (`OfflineDiarizerManager`) |
| Weights | [`FluidInference/speaker-diarization-coreml`](https://huggingface.co/FluidInference/speaker-diarization-coreml) at revision `7eab74f3463c736418d0eb10296261ae581146c9` |
| Files | `Segmentation.mlmodelc`, `FBank.mlmodelc`, `Embedding.mlmodelc`, `PldaRho.mlmodelc`, `plda-parameters.json`, plus `LICENSE` and `NOTICE.md`: 23 files, 21.6 MB |
| License | CC-BY-4.0 (see Credits below) |
| Location | `$VOX_HOME/models/diarization/speaker-diarization-coreml/` |

- Vox **never downloads them on its own**. The user asks for them, and the
  size is shown before the download starts.
- Every file is pinned by size and SHA-256 (`DiarizationModels.files`). The
  download goes to a staging folder and is moved into place only once every
  file checks out, so a failed or tampered download leaves nothing behind
  and an existing install untouched.
- `FluidAudioDiarizer` loads the bundles itself with `MLModel(contentsOf:)`.
  It never calls FluidAudio's `prepareModels()` or `OfflineDiarizerModels.load`,
  because those download from Hugging Face whenever a file is missing.
- FluidAudio requires **macOS 14**, so Vox's minimum is macOS 14.
  `VOX_DIARIZER=none swift build` (or `make app VOX_DIARIZER=none`) builds
  without it, still for macOS 14; meetings then have one speaker.
- On macOS 14 itself, speaker detection is skipped: a Core ML (BNNS) bug in
  macOS 14 crashes the pipeline (FluidAudio issue #878, fixed in macOS 15).
  Such a transcript has one speaker and says why.

### Credits

Speaker detection uses pyannote's
[speaker-diarization-community-1](https://huggingface.co/pyannote/speaker-diarization-community-1)
pipeline with WeSpeaker embeddings and PLDA parameters from BUT Speech@FIT,
converted to Core ML by [Fluid Inference](https://huggingface.co/FluidInference).
They are licensed under [CC-BY-4.0](https://creativecommons.org/licenses/by/4.0/).
The files Vox downloads are modified (Core ML) conversions, and their `LICENSE`
and `NOTICE.md` are installed alongside them.

## CLI

```bash
vox meeting transcribe call.m4a                      # labeled text on stdout
vox meeting transcribe call.m4a --speakers 2 --format json --out call.json
vox meeting transcribe call.m4a --label 'Speaker 1=Alex' --label '2=Sam'
vox meeting relabel call.json --label 'Speaker 2=Sam' --out call.json   # rename later, no re-transcription
vox meeting relabel call.json --format txt           # convert
vox meeting notes call.json --save                   # local LLM summary into the JSON
vox meeting models                                   # status: backend, revision, size, folder
vox meeting models download                          # 21.6 MB, checksummed
vox meeting models remove
```

- `transcribe` uses the configured whisper model, or `--model`. The model must
  be installed; it is never downloaded here.
- `--speakers N` tells the diarizer the count. `--speakers 1` skips speaker
  detection.
- Progress and warnings go to stderr. With `--quiet`, only errors do.
  Libraries' own stderr output (whisper.cpp, FluidAudio's `[Profiling]`
  lines) appears only with `-v`. Stdout carries only the transcript.
- `--format` defaults to json when `--out` is a `.json` file, and to txt
  otherwise. An in-place relabel (`--out` is the input) always writes JSON,
  and `--format txt` onto the input is refused, so the only JSON copy can't
  turn into text.
- `transcribe` refuses an `--out` that is the recording itself, including
  through a symlink or hard link (exit 2, before any work).
- `--label` takes `Speaker 1=Alex`, `1=Alex` or `S1=Alex`. An empty name
  (`1=`) clears it. Naming a speaker the transcript doesn't have is an error
  (exit 2), not silently ignored.
- Exit codes follow `vox record`: 2 config or arguments, 5 audio, 6 model,
  7 transcription, 10 output. `--speakers 0` and a malformed `--label` exit
  2 too; only a flag the parser itself rejects (an unknown option, a
  non-number) exits 64, ArgumentParser's usage code.

## The app: Vox window › Meetings

- **Import:** drop a recording anywhere on the pane, or use **Import…**.
  **Speakers: Auto** sets the speaker count for the next import.
- **Storage:** Vox copies the file into `$VOX_HOME/meetings/<id>/` (folder 0700,
  files 0600) next to `meeting.json`, a `MeetingRecord` holding the
  `SpeakerTranscript`. A symlink is followed, so the copy is the audio. The
  copy runs off the main thread, with the progress card and Stop already
  showing. The imported original is never touched.
  - A recording AVAudioPlayer can't open (a container only ffmpeg reads, like
    MKV) also gets a playable `playback.m4a`, made by ffmpeg from the same
    file, for Play and click-to-seek. Finder still shows the original.
  - An import interrupted by a quit is stopped and its folder removed. One
    interrupted by a crash leaves a folder with no `meeting.json`, which the
    next launch removes. A folder with a record, even an unreadable one, is
    never removed.
- **Progress:** a card shows the progress bar and Stop. Transcription has its
  own `WhisperEngine`, as Insights' re-transcription does. It refuses to start
  while you dictate, and it frees the model when it finishes.
  - Dictation still works while a meeting transcribes, by design: the
    dictation path is untouched. While both run there are two whisper
    contexts in memory (about 2 × 1.6 GB with large-v3-turbo), and they share
    the GPU, so dictation is slower until the meeting finishes.
- **Speakers:** each one has a name field and a share of the talk time.
  A rename shows at once and is written half a second after you stop typing
  (or on quit). Names are used in every export.
- **Transcript:** one row per segment. Click a row to play from its start;
  the row playing is highlighted. **Play/Pause** sits in the header.
- **Export:** Copy Transcript (labeled text), Save as Text (.txt)…,
  Save as JSON (.json)…, and Show Recording in Finder.
- **Delete:** removes the meeting's folder (transcript, names, notes and Vox's
  copy of the audio), behind the same Cancel-default alert as every delete.
- **Speaker detection models:** on macOS 14 a card says speaker detection
  needs macOS 15, and offers neither the download nor a speaker count (the
  same `MeetingDiarizers.unsupportedHere` check the backend makes).
  Otherwise, while they're missing, a card explains it,
  shows the size, and offers Download, which asks first in a sheet: what it's
  for, the size, and the models' CC BY 4.0 credits (title, creator, source
  and license links, and that the files are modified). Details holds the
  pinned revision, the SHA-256 check, the models folder (shortened, with
  Show in Finder) and the same links
  as buttons, so the keyboard reaches them. About Vox credits whisper.cpp,
  FluidAudio and the CC-BY-4.0 weights.

Offscreen checks (scratch `VOX_HOME` only):
- `VoxApp --render-insights-snapshots DIR --meetings` renders the pane from
  synthetic meetings in each state, light and dark (`render-insights-snapshots.sh`
  runs it).
- `VoxApp --render-insights-snapshots DIR --check-meetings-import FILE` drives
  the real `MeetingsModel` through import, transcription, rename, both exports
  and delete. It needs the configured whisper model in that `VOX_HOME`.

## Meeting notes

An optional summary (Summary plus Action items) that is kept apart from the
transcript:
- In the pane, the Meeting notes card has **Write Notes**, Copy Notes,
  Rewrite and Delete Notes.
- On the CLI: `vox meeting notes call.json [--save]`.

How notes are written:
- `MeetingNotesWriter` runs the built-in `meeting-notes` mode through
  `ModeRunner`, with the transcript in `<transcript>` tags and the output
  guard off, since a summary is meant to be short.
- A mode named `meeting-notes` in config.json replaces the prompt. It is not
  a dictation mode and never appears in the mode menus.
- **Local only:** the endpoint is resolved once (the global LLM after the
  `meeting-notes` mode's overrides), and every request, part or merge, goes
  to it. Each request is checked before it is sent. If the endpoint isn't on
  this Mac, notes are refused, because a meeting holds other people's words.
  The check is #78's `EndpointLocality` (`LLMConfig.keepsDataOnDevice`), the
  rule for everything private: Ollama and LM Studio on this Mac, or a local
  server listed in `llm.on_device_endpoints`, count as on this Mac. A loopback
  proxy (the default LiteLLM on 127.0.0.1:4000), an Ollama cloud model
  (`…-cloud`, `:cloud`) and a `*.localhost` name don't.
- **Budgets:**
  - A long meeting is summarized in parts of about 2,000 estimated tokens.
    The estimate counts characters as well as words, so text without spaces
    (Chinese, Japanese) is budgeted too. A longer turn is split, each piece
    keeping its time and speaker.
  - The parts' notes are merged in bounded rounds of at most about 2,000
    tokens each, until one set remains. No request outgrows a small model's
    context, which matters because Ollama truncates silently.
- The request timeout is at least 300 s. **Stop** cancels a run and keeps
  the previous notes.
- **A failure never touches the transcript** or the saved JSON.
  `vox meeting notes --save` also refuses to save if the file changed while
  the notes were being written (a relabel, say). The notes are still printed.
- Notes record the speaker names they used. After a rename, the card says
  so and offers Rewrite.
- Notes are stored in `notes` in the JSON. They are never part of the txt
  export.

Phase 2 (Start meeting with microphone plus system audio, then live) is
designed in [meetings-phase2.md](meetings-phase2.md).

## Speaker transcript format (version 1)

### `txt`: labeled text

```
Weekly sync
2026-12-18 14:05

[0:00] Speaker 1: Hey, thanks for calling back.
[0:02] Alex: No problem.
[1:02:08] Speaker 1: Talk soon.
```

- The title line and the date line (`yyyy-MM-dd HH:mm`, local time) are left
  out when unknown, and a blank line follows them.
- Each line is `[m:ss]` or `[h:mm:ss]`, a space, the label, `: `, then the text.
- Newlines inside a name or a segment are folded to spaces, so every
  segment is exactly one line.
- Meeting notes are never part of this format.

### `json`

Snake_case, pretty-printed, keys sorted. All times are milliseconds from the
start of the recording.

```json
{
  "version": 1,
  "title": "Weekly sync",
  "started_at": "2026-12-18T14:05:00Z",
  "duration_ms": 3728000,
  "source_file": "sync.m4a",
  "language": "en",
  "engine": { "transcriber": "whisper.cpp", "model": "large-v3-turbo", "diarizer": "fluidaudio" },
  "speakers": [ { "id": "S1" }, { "id": "S2", "name": "Alex" } ],
  "segments": [
    { "speaker": "S1", "start_ms": 0, "end_ms": 1500, "text": "Hey, thanks for calling back." }
  ],
  "diarization_error": null,
  "notes": null
}
```

| Field | Meaning |
|---|---|
| `version` | Format version. A reader refuses a version it doesn't know. Fields added later are optional, so a version-1 reader can ignore them. |
| `title`, `started_at`, `source_file`, `language` | Optional. `source_file` is a file name, never a path. |
| `engine.diarizer` | `fluidaudio`, or `none` when the transcript is one speaker without detection. |
| `speakers[].id` | `S1`, `S2`, … in order of first speech. `name` is optional, and the label is the name or "Speaker N". |
| `segments[]` | In time order. `speaker` is a `speakers[].id`. |
| `diarization_error` | Set when speaker detection was unavailable or failed and the transcript fell back to one speaker. |
| `notes` | Optional meeting notes (`text`, `mode`, `llm_model`, `created_at`). They are kept apart from the transcript. |
