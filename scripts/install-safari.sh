#!/usr/bin/env bash
# Point Safari at a freshly built, notarized WebSerial.app: re-register the appex with pluginkit, restart the
# app's launchd agent so the new binary serves XPC, and relaunch Safari (its extension list goes stale when
# the bundle is replaced underneath it).
set -euo pipefail

APP="${1:?usage: install-safari.sh <path-to-WebSerial.app>}"
APPEX="$APP/Contents/PlugIns/WebSerialExtension.appex"
EXT_ID="io.burns.WebSerialExtension"

[ -d "$APPEX" ] || { echo "error: no appex at $APPEX" >&2; exit 66; }
# Safari silently hides extensions whose seal is broken.
codesign --verify --deep --strict -- "$APP"
spctl --assess --type execute -- "$APP"

registered="$(pluginkit -m -v -i "$EXT_ID" | awk -F'\t' 'NF >= 4 { print $NF }')"
while IFS= read -r path; do
  [ -n "$path" ] || continue
  echo "==> pluginkit -r $path"
  pluginkit -r "$path"
done <<< "$registered"
sleep 2
pluginkit -a "$APPEX"
pluginkit -m -v -i "$EXT_ID"

# launchd respawns the agent from the new binary on the next XPC lookup.
if pkill -x WebSerial; then
  while pgrep -x WebSerial > /dev/null; do sleep 0.2; done
fi

if pgrep -x Safari > /dev/null; then
  osascript -e 'tell application "Safari" to quit'
  while pgrep -x Safari > /dev/null; do sleep 0.5; done
fi
open -g -a Safari
echo "==> Safari relaunched with $APP"
