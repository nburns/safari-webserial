#!/usr/bin/env bash
# Fails unless every given bundle is free of dev hooks: an extension dist directory, a WebSerial.app (its
# appex's scripts and the app binary), or a mounted DMG. Release builds must not expose window.__webserialDev
# to pages or honour the WSDevChooserAutoSelect defaults key (docs/protocol.md, "Dev hooks").
#
#   scripts/check-release-bundle.sh <extension/dist | WebSerial.app | dir containing WebSerial.app> ...
set -euo pipefail

[ "$#" -gt 0 ] || { echo "usage: check-release-bundle.sh <dist-dir|WebSerial.app|dir> ..." >&2; exit 64; }

if [ -n "${WEBSERIAL_DEV:-}" ]; then
  echo "error: WEBSERIAL_DEV is set ('$WEBSERIAL_DEV'); release builds must be made without it" >&2
  exit 1
fi

# Page and background dev entry points, and the app's unattended-chooser defaults keys.
JS_MARKERS=(__webserialDev dev.probe dev.ballast)
BIN_MARKERS=(WSDevChooserAutoSelect WSDevChooserRemember)

failed=0
checked_polyfill=0
checked_binary=0

check_js_dir() {
  local dir="$1" marker hit
  [ -f "$dir/polyfill.js" ] || { echo "error: no polyfill.js in $dir" >&2; failed=1; return; }
  checked_polyfill=$((checked_polyfill + 1))
  for marker in "${JS_MARKERS[@]}"; do
    while IFS= read -r hit; do
      echo "error: dev hook '$marker' found in $hit" >&2
      failed=1
    done < <(grep -rlF --include='*.js' -- "$marker" "$dir" || true)
  done
}

check_binary() {
  local bin="$1" marker
  [ -f "$bin" ] || { echo "error: no executable at $bin" >&2; failed=1; return; }
  checked_binary=$((checked_binary + 1))
  for marker in "${BIN_MARKERS[@]}"; do
    if grep -aqF -- "$marker" "$bin"; then
      echo "error: dev hook '$marker' compiled into $bin" >&2
      failed=1
    fi
  done
}

check_app() {
  local app="$1"
  check_binary "$app/Contents/MacOS/WebSerial"
  check_js_dir "$app/Contents/PlugIns/WebSerialExtension.appex/Contents/Resources"
}

for target in "$@"; do
  if [ -d "$target/Contents/PlugIns" ]; then
    check_app "$target"
  elif [ -d "$target/WebSerial.app" ]; then
    check_app "$target/WebSerial.app"
  elif [ -d "$target" ]; then
    check_js_dir "$target"
  else
    echo "error: $target is not a directory" >&2
    failed=1
  fi
done

if [ "$failed" -ne 0 ]; then
  echo "FAIL: dev hooks present (or bundle incomplete); rebuild without WEBSERIAL_DEV" >&2
  exit 1
fi
echo "ok: no dev hooks ($checked_polyfill script bundle(s), $checked_binary app binary(ies))"
