#!/usr/bin/env bash
# Check that a CLI release tag keeps Kit's versions in step with its session
# protocols (ADR 0079): it is higher than every release tag before it in
# history, candidates included, and its protocol is never lower than theirs.
# Installers rely on this: a higher version never speaks an older protocol.
#
#   check_release_order.sh TAG [REPO]
#
# TAG is vX.Y.Z or vX.Y.Z-rc.N. Reads only the repository's tags.
set -euo pipefail
[[ $# -eq 1 || $# -eq 2 ]] || { echo "usage: $0 TAG [REPO]" >&2; exit 2; }
tag="$1"
repo="${2:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$ ]] || { echo "Expected a release tag vX.Y.Z or vX.Y.Z-rc.N" >&2; exit 2; }
git -C "$repo" rev-parse -q --verify "refs/tags/$tag" >/dev/null || { echo "No tag $tag" >&2; exit 2; }

# protocol_of REV prints the session protocol of the contract at REV, or 0
# for a release from before the contract was recorded there.
protocol_of() {
  if git -C "$repo" cat-file -e "$1:api/kit-session.openapi.json" 2>/dev/null; then
    git -C "$repo" show "$1:api/kit-session.openapi.json" |
      python3 -c 'import json, sys; print(int(json.load(sys.stdin)["info"]["version"]))'
  else
    echo 0
  fi
}

mine="$(protocol_of "$tag")"
[[ "$mine" != 0 ]] || { echo "$tag records no session protocol" >&2; exit 1; }
earlier=()
while IFS= read -r other; do
  [[ "$other" != "$tag" && "$other" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$ ]] || continue
  # The other release came before this one when its commit is in this one's
  # history. Releases are cut from main, so that is every earlier release.
  git -C "$repo" merge-base --is-ancestor "$other^{commit}" "$tag^{commit}" || continue
  earlier+=("$other $(protocol_of "$other")")
done < <(git -C "$repo" tag --list 'v*')

printf '%s\n' "${earlier[@]+"${earlier[@]}"}" | python3 -c '
import re, sys
tag, mine = sys.argv[1], int(sys.argv[2])
def key(t):
    m = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)(?:-rc\.(\d+))?", t)
    major, minor, patch, rc = m.groups()
    # A candidate orders below its release: 0.70.0-rc.2 < 0.70.0.
    return (int(major), int(minor), int(patch), int(rc) if rc else float("inf"))
problems = []
for line in sys.stdin:
    if not line.strip():
        continue
    other, protocol = line.split()
    if key(other) >= key(tag):
        problems.append(f"{other} came before {tag} but isn\u2019t lower")
    if int(protocol) > mine:
        problems.append(f"{other} came before {tag} and speaks protocol {protocol}, above its {mine}")
if problems:
    sys.exit("\n".join(sorted(problems)))
' "$tag" "$mine"
echo "$mine"
