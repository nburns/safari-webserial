#!/usr/bin/env bash
# Re-vendors the Web Serial tests this project runs (test tooling; never shipped):
#   upstream/  web-platform-tests serial/ plus the shared resources its tests load
#   chromium/  Chromium's wpt_internal/serial behavioral tests (they need a test-only fake, which Chromium
#              keeps out of upstream WPT)
# Usage: third_party/wpt/sync.sh [wpt-commit] [chromium-commit]   (defaults: the commits in COMMITS)
# Local patches live in patches/ and are re-applied after every sync.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
commits="$here/COMMITS"

recorded() {
  awk -v key="$1" '$1 == key { print $2 }' "$commits"
}

wpt_commit="${1:-$(recorded wpt)}"
chromium_commit="${2:-$(recorded chromium)}"
if [[ -z "$wpt_commit" || -z "$chromium_commit" ]]; then
  echo "usage: $0 <wpt-commit> <chromium-commit>" >&2
  exit 2
fi

fetch() {
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o "$2" -- "$1"
}

stage="$(mktemp -d)"
trap 'rm -rf -- "$stage"' EXIT

# Upstream WPT: everything under serial/, and only the shared files those tests load.
wpt_raw="https://raw.githubusercontent.com/web-platform-tests/wpt/$wpt_commit"
# The whole-repo tree listing is truncated, so list serial/'s own subtree.
fetch "https://api.github.com/repos/web-platform-tests/wpt/git/trees/$wpt_commit" "$stage/root.json"
serial_tree="$(python3 -I -c 'import json, sys
print(next(e["sha"] for e in json.load(open(sys.argv[1]))["tree"] if e["path"] == "serial"))' "$stage/root.json")"
fetch "https://api.github.com/repos/web-platform-tests/wpt/git/trees/$serial_tree?recursive=1" "$stage/tree.json"
python3 -I - "$stage/tree.json" >"$stage/serial-files" <<'PY'
import json, sys
tree = json.load(open(sys.argv[1]))
if tree.get("truncated"):
    sys.exit("tree listing truncated")
for entry in tree["tree"]:
    if entry["type"] == "blob":
        print("serial/" + entry["path"])
PY
shared=(
  LICENSE.md
  resources/testharness.js
  resources/testharnessreport.js
  resources/testdriver.js
  resources/testdriver-vendor.js
  resources/test-only-api.js
  resources/idlharness.js
  resources/webidl2/lib/webidl2.js
  resources/testdriver-actions.js
  common/get-host-info.sub.js
  interfaces/serial.idl
  interfaces/dom.idl
  interfaces/html.idl
)
mkdir -p "$stage/upstream"
while IFS= read -r path; do
  mkdir -p "$stage/upstream/$(dirname -- "$path")"
  fetch "$wpt_raw/$path" "$stage/upstream/$path"
done < <(cat "$stage/serial-files"; printf '%s\n' "${shared[@]}")

# Chromium wpt_internal/serial via gitiles (base64 text format).
gitiles="https://chromium.googlesource.com/chromium/src/+/$chromium_commit/third_party/blink/web_tests/wpt_internal/serial"
mkdir -p "$stage/chromium"
list_dir() {
  fetch "$gitiles/$1?format=JSON" "$stage/listing.json"
  # Gitiles prefixes JSON with an XSSI guard line.
  python3 -I - "$stage/listing.json" "$1" <<'PY'
import json, sys
text = open(sys.argv[1]).read().split("\n", 1)[1]
prefix = sys.argv[2].strip("/")
for entry in json.loads(text)["entries"]:
    path = f"{prefix}/{entry['name']}" if prefix else entry["name"]
    print(entry["type"], path)
PY
}
walk() {
  local kind path
  while read -r kind path; do
    if [[ "$kind" == "tree" ]]; then
      walk "$path"
    else
      mkdir -p "$stage/chromium/$(dirname -- "$path")"
      fetch "$gitiles/$path?format=TEXT" "$stage/chromium/$path.b64"
      base64 -d -i "$stage/chromium/$path.b64" -o "$stage/chromium/$path"
      rm -- "$stage/chromium/$path.b64"
    fi
  done < <(list_dir "$1")
}
walk ""
fetch "https://chromium.googlesource.com/chromium/src/+/$chromium_commit/LICENSE?format=TEXT" "$stage/chromium/LICENSE.b64"
base64 -d -i "$stage/chromium/LICENSE.b64" -o "$stage/chromium/LICENSE"
rm -- "$stage/chromium/LICENSE.b64"

rm -rf -- "$here/upstream" "$here/chromium"
mv -- "$stage/upstream" "$here/upstream"
mv -- "$stage/chromium" "$here/chromium"
printf 'wpt %s\nchromium %s\n' "$wpt_commit" "$chromium_commit" >"$commits"

shopt -s nullglob
for patch in "$here"/patches/*.patch; do
  patch -d "$here" -p1 --forward --quiet <"$patch"
done
echo "synced wpt $wpt_commit, chromium $chromium_commit"
