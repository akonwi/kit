#!/usr/bin/env bash
# Check that a CLI release tag keeps Kit's versions in step with its session
# protocols (ADR 0079): it is higher than every release tag before it in
# history, candidates included, and its protocol is never lower than theirs.
# Installers rely on this: a higher version never speaks an older protocol.
#
#   check_release_order.sh [--published FILE] TAG [REPO]
#
# TAG is vX.Y.Z or vX.Y.Z-rc.N. It reads the repository's tags. With
# --published, FILE lists the tags of every published CLI release, one a
# line; each must be a tag here, and in TAG's history or after it, so none
# is left out of the comparison.
set -euo pipefail
published=""
if [[ "${1:-}" == --published ]]; then
  [[ $# -ge 2 ]] || { echo "usage: $0 [--published FILE] TAG [REPO]" >&2; exit 2; }
  published="$2"
  shift 2
fi
[[ $# -eq 1 || $# -eq 2 ]] || { echo "usage: $0 [--published FILE] TAG [REPO]" >&2; exit 2; }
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
release_tag='^v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$'
if [[ -n "$published" ]]; then
  # Releases are cut from main, so every published release is in this one's
  # history or comes after it.
  while IFS= read -r other; do
    [[ -n "$other" && "$other" != "$tag" ]] || continue
    [[ "$other" =~ $release_tag ]] || { echo "Published release $other isn't a CLI release tag" >&2; exit 1; }
    git -C "$repo" rev-parse -q --verify "refs/tags/$other" >/dev/null ||
      { echo "Published release $other has no tag here; fetch tags first" >&2; exit 1; }
    git -C "$repo" merge-base --is-ancestor "$other^{commit}" "$tag^{commit}" ||
      git -C "$repo" merge-base --is-ancestor "$tag^{commit}" "$other^{commit}" ||
      { echo "Published release $other is neither before nor after $tag in history" >&2; exit 1; }
  done <"$published"
fi
# Each release in this one's history came before it; each with this one in
# its history came after it.
earlier=() later=()
while IFS= read -r other; do
  [[ "$other" != "$tag" && "$other" =~ $release_tag ]] || continue
  if git -C "$repo" merge-base --is-ancestor "$other^{commit}" "$tag^{commit}"; then
    earlier+=("$other $(protocol_of "$other")")
  elif git -C "$repo" merge-base --is-ancestor "$tag^{commit}" "$other^{commit}"; then
    later+=("$other $(protocol_of "$other")")
  fi
done < <(git -C "$repo" tag --list 'v*')

{
  printf 'before %s\n' "${earlier[@]+"${earlier[@]}"}"
  printf 'after %s\n' "${later[@]+"${later[@]}"}"
} | python3 -c '
import re, sys
tag, mine = sys.argv[1], int(sys.argv[2])
def key(t):
    m = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)(?:-rc\.(\d+))?", t)
    major, minor, patch, rc = m.groups()
    # A candidate orders below its release: 0.70.0-rc.2 < 0.70.0.
    return (int(major), int(minor), int(patch), int(rc) if rc else float("inf"))
problems = []
for line in sys.stdin:
    fields = line.split()
    if len(fields) != 3:
        continue
    when, other, protocol = fields
    protocol = int(protocol)
    if when == "before":
        if key(other) >= key(tag):
            problems.append(f"{other} came before {tag} but isn\u2019t lower")
        if protocol > mine:
            problems.append(f"{other} came before {tag} and speaks protocol {protocol}, above its {mine}")
    else:
        if key(other) <= key(tag):
            problems.append(f"{other} came after {tag} but isn\u2019t higher")
        if protocol and protocol < mine:
            problems.append(f"{other} came after {tag} and speaks protocol {protocol}, below its {mine}")
if problems:
    sys.exit("\n".join(sorted(problems)))
' "$tag" "$mine"
echo "$mine"
