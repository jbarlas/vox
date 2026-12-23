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
# Optional: pin the local identity by its SHA-1 so a same-named certificate
# someone else adds to the keychain can't be picked instead.
LOCAL_SHA1="${VOX_LOCAL_SIGNING_SHA1:-}"

# SHA-1s of code-signing identities (certificate + private key) whose
# certificate has not expired and whose name is exactly $1. `find-identity`
# without -v, because a self-signed certificate is listed as untrusted yet
# codesign can still use it.
valid_identity_hashes() {
  local name="$1" hash
  security find-identity -p codesigning 2>/dev/null \
    | sed -n "s/^ *[0-9]*) \([0-9A-F]\{40\}\) \"\(.*\)\".*/\1 \2/p" \
    | while read -r hash rest; do
        [[ "$rest" == "$name" ]] || continue
        if security find-certificate -a -Z -p -c "$name" 2>/dev/null \
          | awk -v h="$hash" '/^SHA-1 hash:/{p=($3==h)} p' \
          | sed -n '/BEGIN CERT/,/END CERT/p' \
          | openssl x509 -noout -checkend 0 >/dev/null 2>&1; then
          echo "$hash"
        fi
      done
}

# Without DEVELOPER_ID or CODE_SIGN_IDENTITY, prefer the local signing
# identity when the keychain has a valid one: a stable identity keeps
# Microphone and Accessibility grants across rebuilds and `vox update`, where
# ad-hoc signing loses them. Signing by hash avoids codesign's "ambiguous"
# error when an expired certificate of the same name is still around.
#
# Resolved only when it would be used, and read into a variable in full
# (deduplicated: a trusted identity is listed twice by find-identity) so no
# early-exiting reader like `head` or `grep -q` can SIGPIPE the producer under
# `set -o pipefail`.
resolve_local_identity() {
  local hashes first
  [[ -n "$LOCAL_IDENTITY" ]] || return 0
  hashes="$(valid_identity_hashes "$LOCAL_IDENTITY" | sort -u || true)"
  if [[ -n "$LOCAL_SHA1" ]]; then
    if grep -ix "$LOCAL_SHA1" <<<"$hashes" >/dev/null; then
      echo "$LOCAL_SHA1" | tr '[:lower:]' '[:upper:]'
      return 0
    fi
    echo "error: VOX_LOCAL_SIGNING_SHA1=$LOCAL_SHA1 is not a valid, unexpired \"$LOCAL_IDENTITY\" identity in the keychain" >&2
    return 1
  fi
  first="${hashes%%$'\n'*}"
  echo "$first"
}

LOCAL_RESOLVED=""
if [[ -n "${DEVELOPER_ID:-}" ]]; then
  IDENTITY="$DEVELOPER_ID"
elif [[ -n "${CODE_SIGN_IDENTITY:-}" ]]; then
  IDENTITY="$CODE_SIGN_IDENTITY"
else
  LOCAL_RESOLVED="$(resolve_local_identity)" || exit 1
  IDENTITY="${LOCAL_RESOLVED:--}"
  if [[ "$IDENTITY" == "-" ]]; then
    # An ad-hoc designated requirement is the build's cdhash, so it changes
    # on every rebuild and macOS stops honouring Accessibility/Microphone
    # grants made for an earlier build (the entry stays listed but no longer
    # applies). Say so rather than falling back quietly.
    echo "warning: no \"${LOCAL_IDENTITY:-Vox Local Signing}\" identity found; signing ad-hoc." >&2
    echo "         Accessibility and Microphone grants won't carry over to this build." >&2
    echo "         Run scripts/create-signing-cert.sh once for a stable identity." >&2
  fi
fi

if [[ ! -d "$APP" ]]; then
  echo "error: $APP not found. Run: make app" >&2
  exit 1
fi

EXTRA_FLAGS=()
if [[ "$IDENTITY" != "-" ]]; then
  # Hardened runtime for every real identity: blocks code injection
  # (DYLD_* variables, unsigned libraries) into a process that holds the
  # Microphone and Accessibility grants. Vox links only system frameworks
  # (whisper.cpp is static), so library validation has nothing to reject;
  # Resources/Vox.entitlements keeps audio-input, which the hardened runtime
  # requires for the microphone. Ad-hoc signatures reject the flag.
  EXTRA_FLAGS+=(--options runtime)
fi
if [[ -n "${DEVELOPER_ID:-}" ]]; then
  # A secure timestamp is required for notarization; it contacts Apple's
  # timestamp server, so only distributable builds ask for one.
  EXTRA_FLAGS+=(--timestamp)
fi

if [[ -x "$APP/Contents/MacOS/vox-cli" ]]; then
  codesign --force --sign "$IDENTITY" "${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"}" \
    --entitlements "$ENTITLEMENTS" "$APP/Contents/MacOS/vox-cli"
fi

codesign --force --sign "$IDENTITY" "${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"}" \
  --entitlements "$ENTITLEMENTS" "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"
LABEL="$IDENTITY"
[[ "$IDENTITY" != "$LOCAL_RESOLVED" || -z "$LOCAL_RESOLVED" ]] || LABEL="$LOCAL_IDENTITY ($IDENTITY)"
echo "==> Signed $APP with identity: $LABEL${EXTRA_FLAGS[*]:+ (${EXTRA_FLAGS[*]})}"
