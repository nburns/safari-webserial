#!/usr/bin/env bash
# Downloads the firmware the esptool-js hardware test flashes (MicroPython for generic ESP32), pinned by hash.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
name="ESP32_GENERIC-20260824-v1.29.0.bin"
sha256="e67ad6015a0a504c1fec9aa9bbf589d0432ed28e62546f4f8dd8a147f8bd95f6"

mkdir -p -- "$here/firmware"
dest="$here/firmware/$name"
curl -fsSL --retry 3 -o "$dest.part" -- "https://micropython.org/resources/firmware/$name"
actual="$(shasum -a 256 -- "$dest.part" | awk '{ print $1 }')"
if [[ "$actual" != "$sha256" ]]; then
  rm -f -- "$dest.part"
  echo "checksum mismatch for $name: $actual" >&2
  exit 1
fi
mv -- "$dest.part" "$dest"
echo "$dest"
