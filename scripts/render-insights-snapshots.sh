#!/usr/bin/env bash
# Renders the Vox window offscreen (no window is shown, the
# hotkey and microphone are never started) from synthetic demo data, at the
# default and minimum window sizes, light and dark, for each range, plus every
# pane of the window and the menu bar popover.
#
#   scripts/render-insights-snapshots.sh [OUT_DIR]
#
# Uses a throwaway VOX_HOME, so your own sessions and stats are never read.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$ROOT/.build/insights-snapshots}"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT

swift build --package-path "$ROOT" --product VoxApp >/dev/null
swift build --package-path "$ROOT" --product vox >/dev/null
BIN="$(swift build --package-path "$ROOT" --show-bin-path)/VoxApp"
VOX="$(swift build --package-path "$ROOT" --show-bin-path)/vox"

mkdir -p "$SCRATCH/demo" "$SCRATCH/upgrade" "$SCRATCH/meetings" "$OUT"
# Point every scratch home's LLM at a port nothing listens on, so no render
# can reach a real endpoint (a local Ollama in particular: a request there
# can evict the owner's loaded model). VoxApp also skips its model-list
# probe in a render process.
for home in demo upgrade meetings; do
  VOX_HOME="$SCRATCH/$home" "$VOX" config set llm.base_url http://127.0.0.1:9/v1 >/dev/null
done

# Real Liquid Glass never draws offscreen (a glass card renders as an empty
# rim), so every render shows the macOS 13–15 fallback look. Check real
# glass on screen after installing.
export VOX_NO_GLASS=1
VOX_HOME="$SCRATCH/demo" "$BIN" --render-insights-snapshots "$OUT" --seed-demo --analysis
for range in today month all; do
  VOX_HOME="$SCRATCH/demo" "$BIN" --render-insights-snapshots "$OUT" --range "$range" --analysis
done
VOX_HOME="$SCRATCH/demo" "$BIN" --render-insights-snapshots "$OUT" --range month --analysis --expand "Coding & tools"
# Recent sessions on its own, in each state (hover Copy, expanded, original
# transcript, raw mode, failed mode, text not kept, search, focus ring, and a
# kept recording: play, re-transcribing, re-transcribed, failed; flagged as
# wrong: collapsed, expanded with its issue, and the flag sheet; an ideal
# output saved, and Edit as Ideal open).
VOX_HOME="$SCRATCH/demo" "$BIN" --render-insights-snapshots "$OUT/recent" --recent
# Privacy & data with Keep recordings on (synthetic tone recordings).
VOX_HOME="$SCRATCH/demo" "$BIN" --render-insights-snapshots "$OUT" --privacy
# Hovering a row or its focus ring must not move or re-wrap its text, and Copy must sit in the
# same slot hovered and expanded (exits non-zero otherwise).
VOX_HOME="$SCRATCH/demo" "$BIN" --render-insights-snapshots "$OUT" --check-hover-layout
# The whole Vox window on each section, and the menu bar popover. Real
# Liquid Glass only draws on screen, so these show the macOS 13–15 fallback
# look (VOX_NO_GLASS=1), over a synthetic wallpaper; plus Increase Contrast.
# Meetings: synthetic meetings (a sine tone as the recording), light and dark,
# plus the speaker-detection download sheet (Details collapsed and open).
VOX_HOME="$SCRATCH/meetings" "$BIN" --render-insights-snapshots "$OUT/meetings" --meetings
# A synthetic 46-minute, five-speaker meeting (600 lines): times scrolling
# and playback, checks the highlight follows playback, and renders the pane
# scrolled partway (the top edge). Prints the timings; fails on a FAIL line.
VOX_HOME="$SCRATCH/meetings" "$BIN" --render-insights-snapshots "$OUT/meetings" --check-meetings-scroll
VOX_HOME="$SCRATCH/demo" "$BIN" --render-insights-snapshots "$OUT/window" --window
# The confirmations before a permanent delete (Clear history, Delete all
# recordings): Cancel is the default button.
VOX_HOME="$SCRATCH/demo" "$BIN" --render-insights-snapshots "$OUT/alerts" --check-destructive-alerts
# The Vox window's Dock/menu-bar switching, driven offscreen with a
# recording host (exits non-zero on a wrong activation-policy call).
VOX_HOME="$SCRATCH/demo" "$BIN" --render-insights-snapshots "$OUT" --check-window-presence
# The window's App modes pane and the menu bar's Mode menu, from synthetic
# rules. Last: it writes those rules into the demo home's config.json.
VOX_HOME="$SCRATCH/demo" VOX_NO_GLASS=1 "$BIN" --render-app-modes "$OUT/app-modes"
# "Send dictations to": popover, held-dictation panel and HUD, with
# synthetic targets. Then real delivery into a private tmux server in the
# scratch home (skipped when tmux isn't installed); exits non-zero on a
# wrong result. Never touches iTerm2 or the user's own tmux server.
VOX_HOME="$SCRATCH/demo" "$BIN" --render-send-to "$OUT/send-to"
VOX_HOME="$SCRATCH/demo" "$BIN" --check-send-to-terminal
# Just upgraded: every session backfilled from history, none with an app.
VOX_HOME="$SCRATCH/upgrade" "$BIN" --render-insights-snapshots "$OUT/upgrade" --seed-legacy
# The Vox pill and its live-text bubble in every state, light and dark, on a
# synthetic desktop (real views and placement geometry; synthetic text).
VOX_HOME="$SCRATCH/demo" "$BIN" --render-pill "$OUT/pill"
# The pill and bubble never activate Vox or take key focus: driven offscreen
# through every phase with a recording host (exits non-zero otherwise).
VOX_HOME="$SCRATCH/demo" "$BIN" --check-pill-presence
# Hovered, recording, vertical, and with its bubble: the pill stays inside
# its display's usable area from every edge and corner of every display.
VOX_HOME="$SCRATCH/demo" "$BIN" --check-pill-geometry
# And no code in them can: activation belongs to VoxWindowController alone.
if grep -nE 'NSApp\.activate|activate\(ignoringOtherApps|setActivationPolicy|makeKeyAndOrderFront|makeKey\(\)' "$ROOT"/Sources/VoxApp/Pill/*.swift; then
  echo "error: the pill or bubble code activates Vox or makes a window key" >&2
  exit 1
fi
