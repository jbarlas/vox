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
