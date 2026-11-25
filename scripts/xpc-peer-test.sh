#!/usr/bin/env bash
# Checks that the installed WebSerial agent's XPC listener serves only the appex (ADR 0004): builds one
# client binary, signs it as the appex (positive control), as another identifier of the same team, and
# ad-hoc while claiming the appex identifier, and expects exactly the first to get a reply.
#
# Needs the app installed and its launch agent registered (make install, launch once); signing as in
# scripts/lib/appex-client.sh.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/appex-client.sh
. "$here/lib/appex-client.sh"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

cat > "$work/sandboxed.entitlements" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.application-groups</key><array><string>$team.io.burns.webserial</string></array>
</dict></plist>
PLIST
build_client "$work/client" "$here/xpc-peer-client/main.swift"

sign() { # <name> <codesign args...>
  local name="$1"
  shift
  cp -- "$work/client" "$work/$name"
  codesign -f "$@" -- "$work/$name" 2> /dev/null
}
sign as-appex -s "$identity" -i "$appex_id" -o runtime --entitlements "$work/sandboxed.entitlements"
sign team-other-id -s "$identity" -i io.burns.SomethingElse -o runtime --entitlements "$work/sandboxed.entitlements"
sign adhoc-claims-appex -s - -i "$appex_id"

failures=0
expect() { # <client> <accepted|rejected>
  local client="$1" want="$2" output code
  set +e
  output="$("$work/$client" "$service" 2>&1)"
  code=$?
  set -e
  local got
  case "$code" in
    0) got=accepted ;;
    2) got=rejected ;;
    *) got="error (exit $code)" ;;
  esac
  if [ "$got" = "$want" ]; then
    echo "ok   $client: $got ($output)"
  else
    echo "FAIL $client: expected $want, got $got (exit $code: $output)"
    failures=$((failures + 1))
  fi
}
expect as-appex accepted
expect team-other-id rejected
expect adhoc-claims-appex rejected

if [ "$failures" -ne 0 ]; then
  echo "$failures peer-validation check(s) failed" >&2
  exit 1
fi
echo "XPC peer validation: all checks passed"
