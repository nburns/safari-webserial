#!/usr/bin/env bash
# Regenerates every raster icon from the SVG sources in assets/icons/:
#   extension/public/toolbar-{16,32,48,64}.png   (template glyph, toolbar.svg)
#   extension/public/icon-{48,96,128,256,512}.png (full-bleed, icon.svg)
#   app/WebSerial/Resources/AppIcon.icns          (margined, app-icon.svg)
# The PNGs and the icns are committed; run this after editing an SVG.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd -- "$ROOT"

command -v rsvg-convert > /dev/null || { echo "error: rsvg-convert is required (brew install librsvg)" >&2; exit 1; }

render() {
  local src="$1" out="$2" px="$3"
  rsvg-convert --width="$px" --height="$px" --output "$out" -- "$src"
  [ -s "$out" ] || { echo "error: rsvg-convert produced no output for $out" >&2; exit 1; }
}

render assets/icons/toolbar-16.svg extension/public/toolbar-16.png 16
for s in 32 48 64; do
  render assets/icons/toolbar.svg "extension/public/toolbar-$s.png" "$s"
done
for s in 48 96 128 256 512; do
  render assets/icons/icon.svg "extension/public/icon-$s.png" "$s"
done

TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
ICONSET="$TMP/AppIcon.iconset"
mkdir -p -- "$ICONSET"
for s in 16 32 128 256 512; do
  render assets/icons/app-icon.svg "$ICONSET/icon_${s}x${s}.png" "$s"
  render assets/icons/app-icon.svg "$ICONSET/icon_${s}x${s}@2x.png" "$((s * 2))"
done
mkdir -p -- app/WebSerial/Resources
iconutil -c icns -o app/WebSerial/Resources/AppIcon.icns "$ICONSET"
echo "icons regenerated"
