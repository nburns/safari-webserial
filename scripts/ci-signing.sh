#!/usr/bin/env bash
# Release-workflow signing setup on a throwaway keychain (.github/workflows/release.yml).
#
#   scripts/ci-signing.sh setup     import the Developer ID identity and store a notarytool profile
#   scripts/ci-signing.sh cleanup   delete the keychain (and with it the identity and the profile)
#
# Environment:
#   KEYCHAIN_PATH                  keychain file to create (both commands)
#   KEYCHAIN_PASSWORD              its password (setup)
#   DEVELOPER_ID_P12_BASE64        Developer ID Application certificate + private key, .p12, base64 (setup)
#   DEVELOPER_ID_P12_PASSWORD      the .p12's password (setup)
#   NOTARY_API_KEY_P8_BASE64       App Store Connect API key (.p8), base64 (setup)
#   NOTARY_API_KEY_ID              its key ID (setup)
#   NOTARY_API_ISSUER_ID           issuer UUID; leave empty for an individual API key (setup)
#   NOTARY_PROFILE                 notarytool profile name to store (setup)
#   NOTARY_VALIDATE                0 skips notarytool's online credential check (local dry runs only)
set -euo pipefail

: "${KEYCHAIN_PATH:?set KEYCHAIN_PATH}"

cleanup() {
  if [ -f "$KEYCHAIN_PATH" ]; then
    security delete-keychain "$KEYCHAIN_PATH"
    echo "==> Deleted $KEYCHAIN_PATH"
  fi
}

setup() {
  : "${KEYCHAIN_PASSWORD:?set KEYCHAIN_PASSWORD}"
  : "${DEVELOPER_ID_P12_BASE64:?set DEVELOPER_ID_P12_BASE64}"
  : "${DEVELOPER_ID_P12_PASSWORD:?set DEVELOPER_ID_P12_PASSWORD}"
  : "${NOTARY_API_KEY_P8_BASE64:?set NOTARY_API_KEY_P8_BASE64}"
  : "${NOTARY_API_KEY_ID:?set NOTARY_API_KEY_ID}"
  : "${NOTARY_PROFILE:?set NOTARY_PROFILE}"

  local work
  work="$(mktemp -d)"
  # The decoded key material must not outlive this step.
  trap 'rm -rf -- "$work"' RETURN

  echo "==> Keychain $KEYCHAIN_PATH"
  security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
  security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
  security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"

  echo "==> Developer ID identity"
  base64 --decode > "$work/identity.p12" <<< "$DEVELOPER_ID_P12_BASE64"
  security import "$work/identity.p12" -k "$KEYCHAIN_PATH" -P "$DEVELOPER_ID_P12_PASSWORD" -f pkcs12 \
    -T /usr/bin/codesign -T /usr/bin/security
  # Lets codesign use the key without a UI prompt.
  security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" > /dev/null

  # codesign and xcodebuild find identities through the user search list.
  local existing=()
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%\"}"
    existing+=("${line#\"}")
  done < <(security list-keychains -d user)
  security list-keychains -d user -s "$KEYCHAIN_PATH" "${existing[@]}"

  local identities
  identities="$(security find-identity -p codesigning "$KEYCHAIN_PATH")"
  if ! grep -q '"Developer ID Application: ' <<< "$identities"; then
    echo "error: no Developer ID Application identity in the imported .p12:" >&2
    echo "$identities" >&2
    exit 1
  fi
  grep '"Developer ID Application: ' <<< "$identities" | sed 's/^ */    /'

  echo "==> notarytool profile $NOTARY_PROFILE"
  base64 --decode > "$work/notary.p8" <<< "$NOTARY_API_KEY_P8_BASE64"
  local args=(--key "$work/notary.p8" --key-id "$NOTARY_API_KEY_ID" --keychain "$KEYCHAIN_PATH")
  if [ -n "${NOTARY_API_ISSUER_ID:-}" ]; then
    args+=(--issuer "$NOTARY_API_ISSUER_ID")
  fi
  if [ "${NOTARY_VALIDATE:-1}" = "0" ]; then
    args+=(--no-validate)
  fi
  xcrun notarytool store-credentials "$NOTARY_PROFILE" "${args[@]}"
}

case "${1:-}" in
  setup) setup ;;
  cleanup) cleanup ;;
  *) echo "usage: ci-signing.sh setup|cleanup" >&2; exit 64 ;;
esac
