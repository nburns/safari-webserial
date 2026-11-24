#!/usr/bin/env bash
# M0 SPIKE: build and notarize the Release app with the spike extension scripts and a background manifest variant.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
root="$here/.."
variant="${1:?usage: install-variant.sh mv3-scripts|mv3-persistent|mv3-sw|mv2-persistent}"
manifest="$here/extension/manifests/$variant.json"
[ -f "$manifest" ] || { echo "unknown variant: $variant" >&2; exit 64; }

make -C "$root" generate
cp -- "$here/extension/background.js" "$here/extension/content.js" "$root/extension/dist/"
cp -- "$manifest" "$root/extension/dist/manifest.json"
# Safari only lists notarized builds (or any build with Develop > Allow Unsigned Extensions).
make -C "$root" release-app notarize-app

app="$root/build/DerivedData/Build/Products/Release/WebSerial.app"
codesign --verify --deep --strict -- "$app"
# Safari marks the extension removed when the bundle is replaced under it; re-adding makes it rediscover it.
appex="$app/Contents/PlugIns/WebSerialExtension.appex"
pluginkit -r "$appex"
sleep 2
pluginkit -a "$appex"
pluginkit -m -v -i io.burns.WebSerialExtension

# Safari's extension list goes stale when the bundle is replaced under it; relaunch so the new build is loaded.
osascript -e 'tell application "Safari" to quit'
while pgrep -x Safari >/dev/null; do sleep 0.5; done
open -g -a Safari
