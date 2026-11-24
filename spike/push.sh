#!/usr/bin/env bash
# M0 SPIKE: ask the running app to push a message to the extension via SFSafariApplication.dispatchMessage.
set -euo pipefail
# Optional $1: benchmark spec "<op>:<bytes>:<iterations>:<inflight>" run by the background (e.g. xpc:65536:200:1).
bench="${1:-}"
# shellcheck disable=SC2016 # JXA's $ is literal
osascript -l JavaScript - "$bench" <<'JXA'
ObjC.import("Foundation");
function run(argv) {
  const info = argv[0] ? $.NSDictionary.dictionaryWithObjectForKey(argv[0], "bench") : $();
  $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately("io.burns.webserial.spike.push", $(), info, true);
  return "posted";
}
JXA
