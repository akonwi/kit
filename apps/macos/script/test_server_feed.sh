#!/usr/bin/env bash
# Test the server feed tools (ADR 0079) without GitHub or signing keys:
# server_feed.py, and make_server_feed.sh's refusals before it reads GitHub.
set -euo pipefail
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
feed_py="$SCRIPTS/server_feed.py"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
pass() { echo "ok - $1"; }
fail() { echo "not ok - $1" >&2; failures=$((failures + 1)); }
expect_failure() {
  local name="$1"
  shift
  if "$@" >/dev/null 2>&1; then fail "$name"; else pass "$name"; fi
}
digest() { printf '%064d' 0 | tr 0 "${1:-a}"; }
versions() {
  python3 -c 'import json, sys; print(" ".join("%s/%s" % (i["version"], i["protocol"]) for i in json.load(open(sys.argv[1]))["servers"]))' "$1"
}
# add FEED VERSION PROTOCOL writes FEED with the item added.
add() { python3 "$feed_py" add "$1" "$2" "$3" "$(digest)" > "$1.new" && mv "$1.new" "$1"; }

printf '{\n  "servers": []\n}\n' > "$work/feed.json"
python3 "$feed_py" check "$work/feed.json" && pass "an empty feed checks" || fail "an empty feed checks"
cmp -s "$work/feed.json" "$SCRIPTS/../../../website/server.json" || python3 "$feed_py" check "$SCRIPTS/../../../website/server.json" &&
  pass "website/server.json checks" || fail "website/server.json checks"

python3 "$feed_py" check "$SCRIPTS/../../../internal/serverfeed/testdata/largest.json" &&
  pass "the largest numbers clients read check" || fail "the largest numbers clients read check"

# The feed keeps, for each protocol, the newest release and a newer candidate.
steps=(
  "0.71.0 53|0.71.0/53"
  "0.71.1-rc.1 53|0.71.1-rc.1/53 0.71.0/53"
  "0.71.1-rc.2 53|0.71.1-rc.2/53 0.71.0/53"
  "0.71.1 53|0.71.1/53"
  "0.72.0-rc.1 54|0.72.0-rc.1/54 0.71.1/53"
  "0.72.0 54|0.72.0/54 0.71.1/53"
  "0.72.1 54|0.72.1/54 0.71.1/53"
)
for step in "${steps[@]}"; do
  read -r version protocol <<<"${step%%|*}"
  want="${step#*|}"
  if add "$work/feed.json" "$version" "$protocol" && python3 "$feed_py" check "$work/feed.json" &&
     [[ "$(versions "$work/feed.json")" == "$want" ]]; then
    pass "adding $version keeps $want"
  else
    fail "adding $version keeps $want (got $(versions "$work/feed.json"))"
  fi
done
python3 - "$work/feed.json" <<'PY' && pass "items carry their tag and channel" || fail "items carry their tag and channel"
import json, sys
items = json.load(open(sys.argv[1]))["servers"]
assert items[0] == {"version": "0.72.1", "tag": "v0.72.1", "protocol": 54, "channel": "stable", "sha256": "a" * 64}, items[0]
PY
cp "$work/feed.json" "$work/before.json"
expect_failure "refuses a version already in the feed" python3 "$feed_py" add "$work/feed.json" 0.72.1 54 "$(digest)"
expect_failure "refuses a lower version" python3 "$feed_py" add "$work/feed.json" 0.72.0 54 "$(digest)"
expect_failure "refuses a lower version's candidate" python3 "$feed_py" add "$work/feed.json" 0.72.1-rc.1 54 "$(digest)"
expect_failure "refuses an older protocol" python3 "$feed_py" add "$work/feed.json" 0.73.0 53 "$(digest)"
expect_failure "refuses a malformed version" python3 "$feed_py" add "$work/feed.json" 0.73 54 "$(digest)"
expect_failure "refuses a malformed digest" python3 "$feed_py" add "$work/feed.json" 0.73.0 54 "$(digest A)"
expect_failure "refuses a malformed protocol" python3 "$feed_py" add "$work/feed.json" 0.73.0 0 "$(digest)"
expect_failure "refuses a protocol clients can't hold" python3 "$feed_py" add "$work/feed.json" 0.73.0 2147483648 "$(digest)"
expect_failure "refuses a version clients can't hold" python3 "$feed_py" add "$work/feed.json" 0.9223372036854775808.0 54 "$(digest)"
cmp -s "$work/feed.json" "$work/before.json" && pass "add never writes the feed" || fail "add never writes the feed"

# check refuses what clients wouldn't read in full.
# bad NAME JSON checks JSON formatted as server_feed.py writes it, so only
# what NAME says is wrong; raw_bad checks JSON as given.
bad() {
  python3 -c 'import json, sys; sys.stdout.write(json.dumps(json.loads(sys.argv[1]), indent=2) + "\n")' "$2" > "$work/bad.json"
  local why
  why="$(python3 "$feed_py" check "$work/bad.json" 2>&1)" && { fail "check refuses $1"; return; }
  [[ "$why" != *"isn't formatted"* ]] && pass "check refuses $1" || fail "check refuses $1 (only for its formatting)"
}
raw_bad() {
  printf '%s\n' "$2" > "$work/bad.json"
  expect_failure "check refuses $1" python3 "$feed_py" check "$work/bad.json"
}
item() { printf '{"version": "%s", "tag": "v%s", "protocol": %s, "channel": "%s", "sha256": "%s"}' "$1" "$1" "$2" "$3" "$(digest)"; }
bad "a document that isn't a feed" '[]'
bad "another top-level field" '{"servers": [], "x": 1}'
raw_bad "repeated keys" '{"servers": [], "servers": []}'
bad "a stable channel on a candidate" "{\"servers\": [$(item 0.71.0-rc.1 53 stable)]}"
bad "a beta channel on a release" "{\"servers\": [$(item 0.71.0 53 beta)]}"
bad "an unknown field" '{"servers": [{"version": "0.71.0", "tag": "v0.71.0", "protocol": 53, "channel": "stable", "sha256": "'"$(digest)"'", "url": "x"}]}'
bad "a tag that isn't its version's" '{"servers": [{"version": "0.71.0", "tag": "v0.71.1", "protocol": 53, "channel": "stable", "sha256": "'"$(digest)"'"}]}'
bad "a string protocol" '{"servers": [{"version": "0.71.0", "tag": "v0.71.0", "protocol": "53", "channel": "stable", "sha256": "'"$(digest)"'"}]}'
bad "a boolean protocol" '{"servers": [{"version": "0.71.0", "tag": "v0.71.0", "protocol": true, "channel": "stable", "sha256": "'"$(digest)"'"}]}'
bad "a protocol clients can't hold" "{\"servers\": [$(item 0.71.0 9223372036854775808 stable)]}"
bad "a candidate number clients can't hold" "{\"servers\": [$(item 0.71.0-rc.9223372036854775808 53 beta)]}"
bad "a version listed twice" "{\"servers\": [$(item 0.71.0 53 stable), $(item 0.71.0 53 stable)]}"
bad "an older item first" "{\"servers\": [$(item 0.71.0 53 stable), $(item 0.72.0 54 stable)]}"
bad "a superseded release" "{\"servers\": [$(item 0.71.1 53 stable), $(item 0.71.0 53 stable)]}"
bad "a candidate older than its protocol's release" "{\"servers\": [$(item 0.71.1 53 stable), $(item 0.71.1-rc.1 53 beta)]}"
bad "a higher version on an older protocol" "{\"servers\": [$(item 0.72.0 53 stable), $(item 0.71.0 54 stable)]}"
raw_bad "another formatting" "{\"servers\": [$(item 0.71.0 53 stable)]}"

# make_server_feed.sh refuses before reading GitHub.
touch "$work/empty.zip"
expect_failure "make_server_feed refuses a tag that isn't a release" "$SCRIPTS/make_server_feed.sh" v0.71 "$work/empty.zip"
expect_failure "make_server_feed refuses a missing archive" "$SCRIPTS/make_server_feed.sh" v0.71.0 "$work/missing.zip"
printf '{}\n' > "$work/broken.json"
expect_failure "make_server_feed refuses a feed that doesn't check" env KIT_SERVER_FEED="$work/broken.json" \
  "$SCRIPTS/make_server_feed.sh" v0.71.0 "$work/empty.zip"
expect_failure "make_server_feed refuses a tag that doesn't exist here" env KIT_SERVER_FEED="$work/feed.json" \
  "$SCRIPTS/make_server_feed.sh" v0.0.1 "$work/empty.zip"

[[ "$failures" == 0 ]] && echo "all passed" || { echo "$failures failed" >&2; exit 1; }
