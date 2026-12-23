#!/usr/bin/env bash
# Assembles dist/Vox.app (or $VOX_APP_BUNDLE) around the VoxApp executable built by SwiftPM.
#
# whisper.cpp is linked statically (see build-whisper.sh), so there are no
# dylibs to copy; ffmpeg is optional and intentionally not vendored — the
# microphone path converts audio natively via AVAudioConverter.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIGURATION="${CONFIGURATION:-release}"
EXECUTABLE="$ROOT/.build/$CONFIGURATION/VoxApp"
APP="${VOX_APP_BUNDLE:-$ROOT/dist/Vox.app}"

if [[ ! -x "$EXECUTABLE" ]]; then
  echo "error: $EXECUTABLE not found. Run: make app" >&2
  exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$EXECUTABLE" "$APP/Contents/MacOS/Vox"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# The accent colour (sidebar selection, focus rings, prominent buttons)
# comes from an asset catalog, which needs Xcode's actool. Without it the
# app falls back to the system accent there; Vox's own views use the same
# colour from code either way.
if xcrun --find actool >/dev/null 2>&1; then
  xcrun actool "$ROOT/Resources/Assets.xcassets" --compile "$APP/Contents/Resources" \
    --platform macosx --minimum-deployment-target 14.0 \
    --output-partial-info-plist /dev/null >/dev/null
else
  echo "note: actool not found (install Xcode); using the system accent colour for system controls" >&2
fi

# Ship the CLI inside the bundle when it has been built, so an app-only
# install can still expose `vox` (see README for the symlink step). Named
# distinctly from the app's own "Vox" executable: the default macOS volume
# format (APFS) is case-insensitive, so "vox" and "Vox" are the same path
# and a same-named copy here would silently clobber the app binary above.
if [[ -x "$ROOT/.build/$CONFIGURATION/vox" ]]; then
  cp "$ROOT/.build/$CONFIGURATION/vox" "$APP/Contents/MacOS/vox-cli"
fi

echo "==> Built $APP"
