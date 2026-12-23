#!/usr/bin/env bash
# Measures what per-word timestamps (the words sidecar) cost per
# transcription, and how accurate their word start times are, on synthetic
# audio made with macOS `say`. Nothing here touches the owner's Vox data: it
# runs in a throwaway VOX_HOME, and models are downloaded into it (or into
# VOX_HOME if you pass one that already has them).
#
#   scripts/measure-token-timestamps.sh [MODEL...]     (default: base.en small.en)
#
# Prints one JSON report per model (`vox bench-words`).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
vox="${VOX_BIN:-$root/.build/release/vox}"
[ -x "$vox" ] || { echo "build first: swift build -c release --product vox" >&2; exit 1; }
models=("$@")
[ ${#models[@]} -gt 0 ] || models=(base.en small.en)

work="$(mktemp -d -t vox-token-ts)"
trap 'rm -rf "$work"' EXIT
home="${VOX_HOME:-$work/home}"
mkdir -p "$home" "$work/audio" "$work/words"
# bench-words never calls an LLM; a fresh home points at an unreachable one
# anyway, so nothing here can load a model on the owner's Ollama.
[ -n "${VOX_HOME:-}" ] || VOX_HOME="$home" "$vox" config set llm.base_url http://127.0.0.1:9/v1 >/dev/null

voice=(-v Samantha)
say "${voice[@]}" >/dev/null 2>&1 -o /dev/null "" || voice=()

# Natural speech, short and long (synthetic text).
say "${voice[@]}" -o "$work/audio/short.wav" --file-format=WAVE --data-format=LEI16@16000 \
  "Ask Priya to move the Tidewater sync to Thursday, and check the light switch rollout before lunch."
say "${voice[@]}" -o "$work/audio/long.wav" --file-format=WAVE --data-format=LEI16@16000 \
  "This is a synthetic dictation for measuring timestamps. The deploy finished at noon, but the dashboard \
still shows yesterday's numbers. Can you look at the cache settings on the staging cluster, and if nothing \
obvious turns up, open a ticket for the platform team. Also remind me to send the quarterly notes to the \
design group, and book a room for the planning review next Tuesday afternoon. Thanks, that's everything for now."

# Known word onsets: each word said on its own, joined with 250 ms of
# silence; the truth is where each word's energy starts.
sentence="please send the weekly report to the finance team before friday morning"
i=0
for word in $sentence; do
  say "${voice[@]}" -o "$work/words/$(printf %02d $i).wav" --file-format=WAVE --data-format=LEI16@16000 "$word"
  i=$((i + 1))
done
python3 -I - "$work/words" "$work/audio/onsets.wav" "$work/audio/onsets.truth.json" $sentence <<'PY'
import json, struct, sys, wave, pathlib
src, out, truth_path, words = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
rate, gap = 16000, 250
frames, truth, cursor = bytearray(), [], 0
for index, word in enumerate(words):
    with wave.open(str(src / f"{index:02d}.wav")) as w:
        assert w.getframerate() == rate and w.getsampwidth() == 2 and w.getnchannels() == 1
        data = w.readframes(w.getnframes())
    samples = struct.unpack(f"<{len(data) // 2}h", data)
    onset = next((i for i, s in enumerate(samples) if abs(s) > 500), 0)
    truth.append({"word": word, "t0_ms": round((cursor + onset) * 1000 / rate)})
    frames += data
    cursor += len(samples)
    pad = rate * gap // 1000
    frames += b"\0\0" * pad
    cursor += pad
with wave.open(out, "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate); w.writeframes(bytes(frames))
json.dump(truth, open(truth_path, "w"))
PY

for model in "${models[@]}"; do
  if [ ! -f "$home/models/ggml-$model.bin" ]; then
    VOX_HOME="$home" "$vox" models download "$model" >&2
  fi
  VOX_HOME="$home" "$vox" bench-words --model "$model" --runs 15 \
    "$work/audio/short.wav" "$work/audio/long.wav" "$work/audio/onsets.wav"
done
