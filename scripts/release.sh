#!/usr/bin/env bash
# Builds the release DMG: a hookless Release WebSerial.app, signed with Developer ID, notarized and stapled,
# inside a signed, notarized, stapled disk image. Used by `make release-dmg` and .github/workflows/release.yml.
#
#   NOTARY_PROFILE=<notarytool keychain profile> scripts/release.sh
#
# Optional: NOTARY_KEYCHAIN (keychain holding the profile), RELEASE_TAG (e.g. v0.1.0; must match the app's
# version), RELEASE_DIR (output directory, default build/release), RELEASE_ALLOW_DIRTY=1 (test builds from a
# working tree with uncommitted changes).
# Output: $RELEASE_DIR/WebSerial-<version>.dmg and its .sha256.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd -- "$ROOT"

if [ -n "${WEBSERIAL_DEV:-}" ]; then
  echo "error: WEBSERIAL_DEV is set; release builds must not contain dev hooks (unset it)" >&2
  exit 1
fi
: "${NOTARY_PROFILE:?set NOTARY_PROFILE to a notarytool keychain profile name}"
# A release is built from a commit, not from whatever is in the working tree.
if [ "${RELEASE_ALLOW_DIRTY:-0}" != "1" ] && [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "error: uncommitted changes; commit them, or set RELEASE_ALLOW_DIRTY=1 for a test build" >&2
  git status --short --untracked-files=no >&2
  exit 1
fi

OUT="${RELEASE_DIR:-$ROOT/build/release}"
DERIVED="$OUT/DerivedData"
APP="$DERIVED/Build/Products/Release/WebSerial.app"
VOLNAME="WebSerial for Safari"

plist_version() {
  # PlistBuddy takes no "--"; the path is always absolute or ./-relative here.
  /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$1" || { echo "error: no version in $1" >&2; exit 1; }
}

json_version() {
  plutil -extract version raw -o - -- "$1" || { echo "error: no version in $1" >&2; exit 1; }
}

LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# Every WebSerial.app this script creates (build product, DMG staging copy, mounted image) gets registered with
# LaunchServices, and Safari may then load the extension or launch the agent from it instead of the installed
# app. Each is unregistered as soon as it exists and again on the way out; only the DMG is the product.
BUNDLES=()
MOUNT=""
forget() {
  BUNDLES+=("$1")
  "$LSREGISTER" -u "$1" || echo "warning: could not unregister $1" >&2
}
finish() {
  local b
  for b in ${BUNDLES[@]+"${BUNDLES[@]}"}; do
    if [ -d "$b" ]; then
      "$LSREGISTER" -u "$b" || echo "warning: could not unregister $b" >&2
    fi
  done
  if [ -n "$MOUNT" ]; then
    hdiutil detach -quiet "$MOUNT" || echo "warning: could not detach $MOUNT" >&2
    rmdir -- "$MOUNT" || echo "warning: could not remove $MOUNT" >&2
  fi
  rm -rf -- "$DERIVED" "$OUT/dmg-root"
}
trap finish EXIT

echo "==> Clean output: $OUT"
rm -rf -- "$OUT"
mkdir -p -- "$OUT"

echo "==> Extension bundle (release) and Xcode project"
make generate
"$ROOT/scripts/check-release-bundle.sh" extension/dist

echo "==> Release app build"
make release-app DERIVED_DATA="$DERIVED"
forget "$APP"

VERSION="$(plist_version "$APP/Contents/Info.plist")"
for other in \
  "$(plist_version "$APP/Contents/PlugIns/WebSerialExtension.appex/Contents/Info.plist")" \
  "$(json_version extension/public/manifest.json)" \
  "$(json_version extension/package.json)"; do
  if [ "$other" != "$VERSION" ]; then
    echo "error: version mismatch: app $VERSION vs $other (project.yml, manifest.json, package.json)" >&2
    exit 1
  fi
done
if [ -n "${RELEASE_TAG:-}" ] && [ "$RELEASE_TAG" != "v$VERSION" ]; then
  echo "error: tag $RELEASE_TAG does not match app version $VERSION" >&2
  exit 1
fi

echo "==> Verify signature and hardened runtime"
codesign --verify --deep --strict -- "$APP"
SIGNING="$(codesign -dvv -- "$APP" 2>&1)"
IDENTITY="$(sed -n 's/^Authority=\(Developer ID Application: .*\)$/\1/p' <<< "$SIGNING")"
if [ -z "$IDENTITY" ]; then
  echo "error: $APP is not signed with a Developer ID Application certificate:" >&2
  echo "$SIGNING" >&2
  exit 1
fi
grep -q 'flags=.*runtime' <<< "$SIGNING" || { echo "error: hardened runtime is off" >&2; exit 1; }
grep -q '^Timestamp=' <<< "$SIGNING" || { echo "error: signature has no secure timestamp" >&2; exit 1; }
"$ROOT/scripts/check-release-bundle.sh" "$APP"

echo "==> Notarize app"
"$ROOT/scripts/notarize.sh" "$APP"

echo "==> Disk image"
STAGE="$OUT/dmg-root"
DMG="$OUT/WebSerial-$VERSION.dmg"
mkdir -p -- "$STAGE"
ditto -- "$APP" "$STAGE/WebSerial.app"
forget "$STAGE/WebSerial.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "$VOLNAME" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG"
codesign --sign "$IDENTITY" --timestamp -- "$DMG"

echo "==> Notarize disk image"
"$ROOT/scripts/notarize.sh" "$DMG"

echo "==> Verify the image as a user would receive it"
MOUNT="$(mktemp -d)"
hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$MOUNT" "$DMG" > /dev/null
forget "$MOUNT/WebSerial.app"
codesign --verify --deep --strict -- "$MOUNT/WebSerial.app"
xcrun stapler validate "$MOUNT/WebSerial.app"
spctl --assess -vv --type execute -- "$MOUNT/WebSerial.app"
"$ROOT/scripts/check-release-bundle.sh" "$MOUNT"

(cd -- "$OUT" && shasum -a 256 -- "$(basename -- "$DMG")" > "$(basename -- "$DMG").sha256")
echo "==> Release ready: $DMG"
cat -- "$DMG.sha256"
