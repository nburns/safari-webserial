#!/usr/bin/env bash
# Builds scripts/bridge-client (a stand-in appex for the M5 robustness checks, ADR 0013), signs it as the
# appex so the installed agent accepts it, and runs it against the agent's service with the given command:
#   scripts/bridge-client.sh hello | grant ... | hold ... | try-open ... | touch ... | matrix ... | fuzz-xpc ...
# Unsandboxed on purpose: the kill matrix signals the agent and reads lsof/ps. Set BRIDGE_CLIENT to reuse a
# binary built earlier.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/appex-client.sh
. "$here/lib/appex-client.sh"

client="${BRIDGE_CLIENT:-}"
if [ -z "$client" ]; then
  client="$root/build/bridge-client"
  mkdir -p -- "$root/build"
  build_client "$client" "$here/bridge-client/main.swift"
  codesign -f -s "$identity" -i "$appex_id" -o runtime -- "$client" 2> /dev/null
fi
exec "$client" "$service" "$@"
