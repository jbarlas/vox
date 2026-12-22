#!/usr/bin/env bash
# Creates a self-signed code-signing identity ("Vox Local Signing" by
# default) in the login keychain. scripts/sign.sh — and so `make app` and
# `vox update` — use it automatically when neither DEVELOPER_ID nor
# CODE_SIGN_IDENTITY is set, so Microphone and Accessibility grants survive
# rebuilds. Everything happens locally; nothing is sent anywhere.
#
#   scripts/create-signing-cert.sh [name]
set -euo pipefail

NAME="${1:-${VOX_LOCAL_SIGNING_IDENTITY:-Vox Local Signing}}"
KEYCHAIN="${KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
DAYS="${DAYS:-3650}"

# An identity of this name counts as existing only if its certificate hasn't
# expired; an expired one is left in place (remove it in Keychain Access) and
# a new one is created, which scripts/sign.sh then prefers.
valid_existing() {
  security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null \
    | sed -n "s/^ *[0-9]*) \([0-9A-F]\{40\}\) \"\(.*\)\".*/\1 \2/p" \
    | while read -r hash rest; do
        [[ "$rest" == "$NAME" ]] || continue
        security find-certificate -a -Z -p -c "$NAME" "$KEYCHAIN" 2>/dev/null \
          | awk -v h="$hash" '/^SHA-1 hash:/{p=($3==h)} p' \
          | sed -n '/BEGIN CERT/,/END CERT/p' \
          | openssl x509 -noout -checkend 0 >/dev/null 2>&1 && echo "$hash"
      done
}

if [[ -n "$(valid_existing)" ]]; then
  echo "==> \"$NAME\" already exists in $KEYCHAIN and hasn't expired; nothing to do."
  exit 0
fi
if security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "\"$NAME\""; then
  echo "==> \"$NAME\" exists but has expired; creating a new one."
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# A throwaway password only protects the .p12 for the few seconds it exists.
P12_PASS="$(openssl rand -hex 16)"

cat >"$WORK/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF

echo "==> Creating a self-signed code-signing certificate \"$NAME\" (valid $DAYS days)"
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days "$DAYS" \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -config "$WORK/cert.cnf" 2>/dev/null

# macOS `security import` only reads PKCS#12 files built with the old
# SHA1/3DES algorithms; OpenSSL 3+ defaults to AES/SHA-256 (a "MAC
# verification failed" error). Naming them explicitly works for OpenSSL 1.x,
# 3.x, 4.x and LibreSSL alike.
openssl pkcs12 -export -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 -name "$NAME" \
  -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -out "$WORK/identity.p12" -passout "pass:$P12_PASS"

echo "==> Importing into $KEYCHAIN (non-exportable key; codesign may use it without prompting)"
# -x: the private key can never be exported from the keychain again.
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$P12_PASS" -x -T /usr/bin/codesign

security find-identity -p codesigning "$KEYCHAIN" | grep -F "\"$NAME\""
cat <<MSG
==> Done. It shows as CSSMERR_TP_NOT_TRUSTED; that is expected for a
    self-signed certificate and doesn't stop codesign from using it.
    Rebuild with \`make app\` (or \`vox update\`); the first build signed with it
    changes the app's identity, so run \`vox update --allow-permission-reset\`
    once and grant Microphone and Accessibility again.
MSG
