# Sourced by scripts that build test clients for the app's XPC service (ADR 0004). Sets root, team, identity,
# service and appex_id, and defines build_client. Needs a Developer ID identity for TEAM_ID in the keychain;
# TEAM_ID defaults to DEVELOPMENT_TEAM in app/Config/Local.xcconfig.
# shellcheck shell=bash disable=SC2034  # the variables are for the sourcing script

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
team="${TEAM_ID:-$(awk -F' *= *' '$1 == "DEVELOPMENT_TEAM" { print $2 }' "$root/app/Config/Local.xcconfig")}"
[ -n "$team" ] || { echo "error: set TEAM_ID or DEVELOPMENT_TEAM in app/Config/Local.xcconfig" >&2; exit 64; }
identity="${SIGN_IDENTITY:-Developer ID Application}"
service="$team.io.burns.webserial.xpc"
appex_id="io.burns.WebSerialExtension"

# build_client <out> <main.swift>: compiles a client with BridgeXPC.swift and an embedded Info.plist naming
# the appex (sandboxed command-line tools trap at launch without one).
build_client() {
  local out="$1" main="$2" plist
  plist="$(mktemp)"
  cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>$appex_id</string></dict></plist>
PLIST
  swiftc -O -swift-version 6 -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$plist" \
    -o "$out" -- "$main" "$root/app/Shared/BridgeXPC.swift"
  rm -f -- "$plist"
}
