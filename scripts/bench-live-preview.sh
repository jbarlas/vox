#!/usr/bin/env bash
# Live preview, phase 0 bench (artifacts DESIGN.md §4): preview decode time
# for tiny.en and base.en per chunk length, with and without a trimmed
# audio_ctx, and the stop → final gate against small.en.
#
#   scripts/bench-live-preview.sh [REPS] [MODEL_CACHE_DIR]
#
# Synthetic speech only (`say`), in a throwaway VOX_HOME: your own models,
# config and dictations are never read. The models are downloaded into the
# scratch home (or MODEL_CACHE_DIR, to reuse them across runs) from the same
# public URLs `vox models download` uses. No LLM is called.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPS="${1:-5}"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
HOME_DIR="$SCRATCH/home"
mkdir -p "$HOME_DIR"
if [[ -n "${2:-}" ]]; then
  mkdir -p "$2"
  ln -s "$(cd "$2" && pwd)" "$HOME_DIR/models"
fi

say -o "$SCRATCH/speech.aiff" \
  "Let's move the design review to Thursday afternoon and send the draft to the team before then. \
Remember to book the large meeting room, and ask everyone to read the launch checklist first. \
If the build is still red on Wednesday, we will push the release by one week."

swift build --package-path "$ROOT" -c release --product VoxBench >/dev/null
swift build --package-path "$ROOT" -c release --product vox >/dev/null
BIN="$(swift build --package-path "$ROOT" -c release --show-bin-path)/VoxBench"
# An unreachable LLM endpoint, in case anything ever reads the config: the
# bench must never wake (and evict) a local model.
VOX_HOME="$HOME_DIR" "$(dirname "$BIN")/vox" config set llm.base_url http://127.0.0.1:9/v1 >/dev/null
VOX_HOME="$HOME_DIR" "$BIN" "$SCRATCH/speech.aiff" "$REPS"
