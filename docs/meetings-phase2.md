# Meetings phase 2: "Start meeting" (design only, not built)

Goal: start a meeting from the pill or the menu bar, the way a dictation
starts. Vox records the microphone and the system audio together, and when you
stop, the same pipeline as an imported file turns it into a Meetings entry.
Live captions during the meeting come later, built on the same pieces.

## What phase 1 already provides

| Piece | Phase 1 | Reused as |
|---|---|---|
| `MeetingTranscriber` (VoxKit) | file → `SpeakerTranscript` | unchanged; runs on the finished capture |
| `Diarizer` protocol | FluidAudio, single, unavailable | plus a new `ChannelDiarizer` |
| `DiarizationMerge`, renderers, labels | done | unchanged |
| `MeetingStore`, `MeetingsModel`, pane | import flow | a capture lands as one more `MeetingRecord` |
| `MeetingNotesWriter` | local notes | unchanged |
| `WhisperEngine` progress | opt-in callback | unchanged |

## Capture

- **Two sources, two channels, one file.**
  - Channel 1 is the microphone, through the existing `AudioCapture` device
    selection (`InputDeviceSelection`).
  - Channel 2 is system audio:
    - Core Audio **process taps** (`AudioHardwareCreateProcessTap`, macOS 14.2+).
      They can tap every process except Vox, with no screen-recording
      permission prompt.
    - Fallback: ScreenCaptureKit audio (`SCStream` with `capturesAudio`).
      It needs Screen Recording permission.
  - The minimum is already macOS 14 (FluidAudio). On 14.0–14.1 there is no tap,
    so it is the fallback or microphone only, with a note.
- **Streamed to disk, never held in memory.** The capture writes a 2-channel
  CAF (Float32, 48 kHz) to `meetings/<id>/capture.caf` as it goes, so
  `maxDurationSeconds` doesn't apply, and a crash keeps everything recorded up
  to it. On stop it is converted to AAC (`RecordingEncoder`) for the stored
  copy.
- **A recording indicator is always visible.** The pill gets a meeting state:
  red dot, elapsed time, Stop. The menu bar icon shows the same. Unlike
  dictation, no live text appears by default.
- **Consent reminder:** the first time, Vox says that recording other people
  may need their consent, with a "Don't show again" option. Vox doesn't decide
  what the law is.
- **Privacy rules:** an app excluded from dictation (`AppExclusion`) can't be
  the target that starts a capture. Meetings follow Keep recordings and the
  text-retention settings. Nothing leaves the Mac.

## Speakers from channels: `ChannelDiarizer`

- The microphone channel is "Me": its turns come from voice activity on
  channel 1 (energy, or FluidAudio's segmentation model on that channel
  alone).
- The system channel is "the others":
  - With **one voice** (most 1:1 calls), it is one speaker, which is nearly
    perfect at no cost.
  - With **more than one voice**, the system channel alone goes through
    `FluidAudioDiarizer`, and its voices become Speaker 2, 3, ….
- Turns from both channels feed the existing `DiarizationMerge`. Whisper runs
  on a mono mixdown (or on each channel, then merged by time, if crosstalk
  hurts accuracy; measure first).
- `SpeakerTranscript` gains an optional `channels` field (still version 1,
  since the field is additive) so the pane can label speaker 1 "Me" by default.

## Entry points

- **Menu bar:** a Start Meeting item (⌥⌘M), and the same in the Meetings pane
  in place of Import while a meeting runs.
- **Pill:** a long-press or menu item, "Start meeting". The dictation hotkey
  and the Smooth and dictation paths stay as they are. A meeting is its own
  state in `DictationLifecycle`, and dictation is refused while a meeting is
  capturing (both want the microphone), with a clear message.
- **CLI:** `vox meeting record [--speakers N] [--out]` records until Ctrl+C
  (the same `InterruptHandler`), then prints the transcript like
  `vox meeting transcribe`.

## After stop

1. Close the CAF and encode the stored AAC.
2. `MeetingFileTranscriber` with the `ChannelDiarizer`, with the same progress
   card as an import.
3. Save the `MeetingRecord` and select it. Notes stay optional, as today.

## Later: live

`LivePreviewRunner` already transcribes rolling chunks for the dictation
preview. For a meeting:
- Run it on the mixdown every few seconds, for live captions in the pane.
- Run diarization over windows (FluidAudio's LS-EEND or Sortformer streaming
  models) to label them as they come.
- Replace the live text with the final pass on stop, so accuracy is never
  traded for liveness.

## Open questions for the owner

- Should the default for 1:1 calls be the system audio taken as one voice
  (no model), or always diarized?
- Should the consent reminder be shown every time, or once?
- Should the pill entry point be a long-press, a menu, or menu bar only at
  first?
