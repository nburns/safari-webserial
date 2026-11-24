#!/usr/bin/env bash
# Notarize a .app with Apple and staple the ticket, so Safari lists the
# extension without "Allow Unsigned Extensions".
#
# Auth: NOTARY_PROFILE names a keychain profile stored via
#   xcrun notarytool store-credentials
set -euo pipefail

APP="${1:?usage: notarize.sh <path-to-.app>}"
PROFILE="${NOTARY_PROFILE:?set NOTARY_PROFILE to a notarytool keychain profile name}"

[ -d "$APP" ] || { echo "error: no app bundle at $APP" >&2; exit 66; }

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT

# notarytool rejects get-task-allow (Debug) binaries; fail fast with a clear message
if codesign -d --entitlements - --xml -- "$APP" 2>/dev/null | grep -q get-task-allow; then
  echo "error: $APP has get-task-allow (Debug build); notarize a Release build" >&2
  exit 65
fi

ZIP="$WORK/$(basename -- "$APP").zip"
echo "==> Zipping $APP"
ditto -c -k --keepParent -- "$APP" "$ZIP"

echo "==> Submitting to Apple notary service (profile: $PROFILE)"
RESULT="$WORK/submit.json"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" \
  --wait --timeout 30m --output-format json > "$RESULT"

STATUS="$(plutil -extract status raw -o - -- "$RESULT")"
SUBMISSION_ID="$(plutil -extract id raw -o - -- "$RESULT")"
if [ "$STATUS" != "Accepted" ]; then
  echo "error: notarization $SUBMISSION_ID finished with status: $STATUS" >&2
  xcrun notarytool log "$SUBMISSION_ID" --keychain-profile "$PROFILE" >&2 || true
  exit 1
fi

echo "==> Stapling ticket"
xcrun stapler staple "$APP"

echo "==> Verifying"
spctl --assess -vv --type execute "$APP"
echo "==> Notarized and stapled: $APP"
