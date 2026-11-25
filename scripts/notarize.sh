#!/usr/bin/env bash
# Notarize a .app or .dmg with Apple and staple the ticket, so Safari lists the extension without
# "Allow Unsigned Extensions" and Gatekeeper accepts the download offline.
#
# Auth: NOTARY_PROFILE names a keychain profile stored via
#   xcrun notarytool store-credentials
# NOTARY_KEYCHAIN optionally names the keychain holding it (CI uses a throwaway keychain).
set -euo pipefail

TARGET="${1:?usage: notarize.sh <path-to-.app|.dmg>}"
PROFILE="${NOTARY_PROFILE:?set NOTARY_PROFILE to a notarytool keychain profile name}"
AUTH=(--keychain-profile "$PROFILE")
if [ -n "${NOTARY_KEYCHAIN:-}" ]; then
  AUTH+=(--keychain "$NOTARY_KEYCHAIN")
fi

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT

case "$TARGET" in
  *.app)
    [ -d "$TARGET" ] || { echo "error: no app bundle at $TARGET" >&2; exit 66; }
    # notarytool rejects get-task-allow (Debug) binaries; fail fast with a clear message
    if codesign -d --entitlements - --xml -- "$TARGET" 2>/dev/null | grep -q get-task-allow; then
      echo "error: $TARGET has get-task-allow (Debug build); notarize a Release build" >&2
      exit 65
    fi
    UPLOAD="$WORK/$(basename -- "$TARGET").zip"
    echo "==> Zipping $TARGET"
    ditto -c -k --keepParent -- "$TARGET" "$UPLOAD"
    ;;
  *.dmg)
    [ -f "$TARGET" ] || { echo "error: no disk image at $TARGET" >&2; exit 66; }
    codesign --verify --strict -- "$TARGET"
    UPLOAD="$TARGET"
    ;;
  *)
    echo "error: $TARGET is neither a .app nor a .dmg" >&2
    exit 64
    ;;
esac

echo "==> Submitting $(basename -- "$UPLOAD") to Apple notary service (profile: $PROFILE)"
RESULT="$WORK/submit.json"
xcrun notarytool submit "$UPLOAD" "${AUTH[@]}" \
  --wait --timeout 30m --output-format json > "$RESULT"

STATUS="$(plutil -extract status raw -o - -- "$RESULT")"
SUBMISSION_ID="$(plutil -extract id raw -o - -- "$RESULT")"
if [ "$STATUS" != "Accepted" ]; then
  echo "error: notarization $SUBMISSION_ID finished with status: $STATUS" >&2
  xcrun notarytool log "$SUBMISSION_ID" "${AUTH[@]}" >&2 || echo "warning: could not fetch the notary log" >&2
  exit 1
fi

echo "==> Stapling ticket"
xcrun stapler staple "$TARGET"
xcrun stapler validate "$TARGET"

echo "==> Verifying"
case "$TARGET" in
  *.app) spctl --assess -vv --type execute -- "$TARGET" ;;
  *.dmg) spctl --assess -vv --type open --context context:primary-signature -- "$TARGET" ;;
esac
echo "==> Notarized and stapled: $TARGET"
