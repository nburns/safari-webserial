#!/usr/bin/env bash
# M0 SPIKE: builds three signing variants of the XPC test client.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
out="${1:?usage: build.sh <outdir> <team-id>}"
team="${2:?usage: build.sh <outdir> <team-id>}"
identity="Developer ID Application"
mkdir -p -- "$out"

cat > "$out/ent-sandboxed.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.application-groups</key><array><string>${team}.io.burns.webserial</string></array>
</dict></plist>
PLIST

# Sandboxed command-line tools trap at launch without an embedded Info.plist bundle identifier.
cat > "$out/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.burns.WebSerialExtension</string>
</dict></plist>
PLIST

swiftc -O -swift-version 6 -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$out/Info.plist" \
  -o "$out/client" -- "$here/main.swift" "$here/../../app/Shared/SpikeXPC.swift"

# Positive control: team-signed, sandboxed, claims the appex identifier.
cp -- "$out/client" "$out/client-as-appex"
codesign -f -s "$identity" -i io.burns.WebSerialExtension -o runtime --entitlements "$out/ent-sandboxed.plist" -- "$out/client-as-appex"
# Foreign: same team, sandboxed, different identifier.
cp -- "$out/client" "$out/client-team-other-id"
codesign -f -s "$identity" -i io.burns.SomethingElse -o runtime --entitlements "$out/ent-sandboxed.plist" -- "$out/client-team-other-id"
# Foreign: ad-hoc, un-sandboxed, claims the appex identifier.
cp -- "$out/client" "$out/client-adhoc"
codesign -f -s - -i io.burns.WebSerialExtension -- "$out/client-adhoc"
