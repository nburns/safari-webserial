#!/usr/bin/env bash
# M0 SPIKE: build the app with the spike extension scripts and the given background manifest variant.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
root="$here/.."
variant="${1:?usage: install-variant.sh mv3-scripts|mv3-persistent|mv3-sw|mv2-persistent}"
manifest="$here/extension/manifests/$variant.json"
[ -f "$manifest" ] || { echo "unknown variant: $variant" >&2; exit 64; }

make -C "$root" generate
cp -- "$here/extension/background.js" "$here/extension/content.js" "$root/extension/dist/"
cp -- "$manifest" "$root/extension/dist/manifest.json"
xcodebuild -project "$root/app/WebSerial.xcodeproj" -scheme WebSerial -configuration Debug build -quiet
