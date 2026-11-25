#!/usr/bin/env bash
# Re-vendors the Public Suffix List (https://publicsuffix.org), used to group origins by site for the per-site
# quotas (ADR 0013). Dev tooling; nothing shipped fetches anything.
#   public_suffix_list.dat  the list as published (MPL-2.0)
#   test_psl.txt            the list's own checkPublicSuffix() vectors, used by both implementations' tests
#   public_suffix_rules.txt               generated: one rule per line, IDN labels in punycode, lowercase, no comments.
#                           Origins arrive punycoded (URL.origin), so the matchers only handle ASCII.
# Usage: third_party/psl/sync.sh [commit]   (default: the commit in COMMIT)
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
commit="${1:-$(cat -- "$here/COMMIT")}"
raw="https://raw.githubusercontent.com/publicsuffix/list/$commit"

stage="$(mktemp -d)"
trap 'rm -rf -- "$stage"' EXIT

curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o "$stage/public_suffix_list.dat" -- "$raw/public_suffix_list.dat"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o "$stage/test_psl.txt" -- "$raw/tests/test_psl.txt"

python3 -I - "$stage/public_suffix_list.dat" "$stage/public_suffix_rules.txt" <<'PY'
import sys

source, dest = sys.argv[1], sys.argv[2]
rules = []
for line in open(source, encoding="utf-8"):
    # A rule is the first whitespace-delimited token of a non-comment line.
    token = line.split()[0] if line.split() else ""
    if not token or token.startswith("//"):
        continue
    prefix = ""
    if token[0] in "!":
        prefix, token = token[0], token[1:]
    labels = []
    for label in token.split("."):
        if label == "*" or label.isascii():
            labels.append(label.lower())
        else:
            labels.append(label.encode("idna").decode("ascii"))
    rules.append(prefix + ".".join(labels))
with open(dest, "w", encoding="ascii") as out:
    out.write("\n".join(rules) + "\n")
print(f"{len(rules)} rules", file=sys.stderr)
PY

mv -- "$stage/public_suffix_list.dat" "$stage/test_psl.txt" "$stage/public_suffix_rules.txt" "$here/"
printf '%s\n' "$commit" > "$here/COMMIT"
