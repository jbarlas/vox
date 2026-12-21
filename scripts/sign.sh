#!/usr/bin/env bash
# Signs dist/Vox.app (or $VOX_APP_BUNDLE) (and the CLI, if built).
#
# Identity, in order: DEVELOPER_ID (distributable, notarizable),
# CODE_SIGN_IDENTITY, the "Vox Local Signing" identity if it is in the
# keychain (scripts/create-signing-cert.sh), otherwise ad-hoc. Changed ad-hoc
# builds can lose privacy grants.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${VOX_APP_BUNDLE:-$ROOT/dist/Vox.app}"
ENTITLEMENTS="$ROOT/Resources/Vox.entitlements"
# The self-signed identity scripts/create-signing-cert.sh makes. Overridable
# (e.g. set to an empty string to force ad-hoc signing).
LOCAL_IDENTITY="${VOX_LOCAL_SIGNING_IDENTITY-Vox Local Signing}"

# Without DEVELOPER_ID or CODE_SIGN_IDENTITY, prefer the local signing
# identity when the keychain has one: a stable identity keeps Microphone and
# Accessibility grants across rebuilds and `vox update`, where ad-hoc
# signing loses them. `find-identity` without -v, because a self-signed
# certificate is listed as untrusted yet codesign can still use it.
has_identity() {
  [[ -n "$1" ]] && security find-identity -p codesigning 2>/dev/null | grep -Fq "\"$1\""
}

if [[ -n "${DEVELOPER_ID:-}" ]]; then
  IDENTITY="$DEVELOPER_ID"
elif [[ -n "${CODE_SIGN_IDENTITY:-}" ]]; then
  IDENTITY="$CODE_SIGN_IDENTITY"
elif has_identity "$LOCAL_IDENTITY"; then
  IDENTITY="$LOCAL_IDENTITY"
else
  IDENTITY="-"
fi

if [[ ! -d "$APP" ]]; then
  echo "error: $APP not found. Run: make app" >&2
  exit 1
fi

EXTRA_FLAGS=()
if [[ -n "${DEVELOPER_ID:-}" && "$IDENTITY" != "-" ]]; then
  # The hardened runtime and a secure timestamp are required for notarization,
  # and rejected for ad-hoc signatures.
  EXTRA_FLAGS+=(--options runtime --timestamp)
fi

if [[ -x "$APP/Contents/MacOS/vox-cli" ]]; then
  codesign --force --sign "$IDENTITY" "${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"}" \
    --entitlements "$ENTITLEMENTS" "$APP/Contents/MacOS/vox-cli"
fi

codesign --force --sign "$IDENTITY" "${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"}" \
  --entitlements "$ENTITLEMENTS" "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"
echo "==> Signed $APP with identity: $IDENTITY"
