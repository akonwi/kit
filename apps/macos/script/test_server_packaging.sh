#!/usr/bin/env bash
# Test the Kit Server packaging helpers (ADR 0079) without signing keys:
# make_server_bundle.sh, check_server_archive.sh, check_release_order.sh and
# included_kit.py.
set -euo pipefail
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
pass() { echo "ok - $1"; }
fail() { echo "not ok - $1" >&2; failures=$((failures + 1)); }
# expect_failure NAME COMMAND... passes when COMMAND fails.
expect_failure() {
  local name="$1"
  shift
  if "$@" >/dev/null 2>&1; then fail "$name"; else pass "$name"; fi
}
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"; }

# A stand-in kit: any arm64 executable.
printf 'int main(void) { return 0; }\n' | clang -arch arm64 -x c - -o "$work/kit"
commit="$(printf '%040d' 7 | tr 0 a)"

# make_server_bundle.sh
bundle="$work/Kit Server.app"
"$SCRIPTS/make_server_bundle.sh" "$work/kit" "$bundle" 0.71.0-rc.2 "$commit" 4021 53
[[ "$(plist "$bundle" CFBundleIdentifier)" == com.akonwi.kit.server &&
   "$(plist "$bundle" CFBundleShortVersionString)" == 0.71.0-rc.2 &&
   "$(plist "$bundle" CFBundleVersion)" == 4021 &&
   "$(plist "$bundle" KitSourceCommit)" == "$commit" &&
   "$(plist "$bundle" KitSessionProtocol)" == 53 &&
   "$(plist "$bundle" CFBundleExecutable)" == kit ]] && pass "bundle names its version, commit, build and protocol" ||
  fail "bundle names its version, commit, build and protocol"
expect_failure "a release bundle names no channel" plist "$bundle" KitChannel
signature="$(codesign --display --verbose=4 "$bundle" 2>&1)"
[[ "$signature" == *'flags=0x10002(adhoc,runtime)'* ]] && pass "bundle is signed ad hoc with the hardened runtime" ||
  fail "bundle is signed ad hoc with the hardened runtime"
[[ "$(codesign --display --entitlements - --xml "$bundle" 2>/dev/null)" == *com.apple.security.device.camera* ]] &&
  pass "bundle carries Kit Server's entitlements" || fail "bundle carries Kit Server's entitlements"
"$SCRIPTS/make_server_bundle.sh" "$work/kit" "$work/Channel.kit" dev "$commit" 1 53 ci
[[ "$(plist "$work/Channel.kit" KitChannel)" == ci ]] && pass "a channel's bundle names its channel" ||
  fail "a channel's bundle names its channel"
expect_failure "refuses an existing bundle" "$SCRIPTS/make_server_bundle.sh" "$work/kit" "$bundle" 0.71.0 "$commit" 1 53
expect_failure "refuses a malformed version" "$SCRIPTS/make_server_bundle.sh" "$work/kit" "$work/x.kit" 0.71 "$commit" 1 53
expect_failure "refuses a malformed protocol" "$SCRIPTS/make_server_bundle.sh" "$work/kit" "$work/y.kit" 0.71.0 "$commit" 1 0
printf 'not a program' > "$work/text"
expect_failure "refuses something that isn't an arm64 executable" "$SCRIPTS/make_server_bundle.sh" "$work/text" "$work/z.kit" 0.71.0 "$commit" 1 53

# check_server_archive.sh
(cd "$work" && ditto -c -k --keepParent --norsrc --noextattr "Kit Server.app" good.zip)
"$SCRIPTS/check_server_archive.sh" --unstapled "$work/good.zip" && pass "accepts a Kit Server archive" || fail "accepts a Kit Server archive"
expect_failure "refuses an archive without its stapled ticket" "$SCRIPTS/check_server_archive.sh" "$work/good.zip"
# A stand-in ticket where stapler puts one.
cp "$bundle/Contents/Info.plist" "$bundle/Contents/CodeResources"
(cd "$work" && ditto -c -k --keepParent --norsrc --noextattr "Kit Server.app" stapled.zip)
rm "$bundle/Contents/CodeResources"
"$SCRIPTS/check_server_archive.sh" "$work/stapled.zip" && pass "accepts a stapled Kit Server archive" ||
  fail "accepts a stapled Kit Server archive"
# bad_archive NAME SPEC writes a variant of the bundle's entries.
bad_archive() {
  python3 - "$work/$1.zip" "$bundle" "$2" <<'PY'
import os, stat, sys, zipfile
out, bundle, spec = sys.argv[1:]
root = "Kit Server.app/"
files = {
    root + "Contents/Info.plist": os.path.join(bundle, "Contents/Info.plist"),
    root + "Contents/MacOS/kit": os.path.join(bundle, "Contents/MacOS/kit"),
    root + "Contents/_CodeSignature/CodeResources": os.path.join(bundle, "Contents/_CodeSignature/CodeResources"),
}
def add(archive, name, data, mode):
    info = zipfile.ZipInfo(name)
    info.external_attr = mode << 16
    archive.writestr(info, data)
with zipfile.ZipFile(out, "w") as archive:
    for name, source in files.items():
        if spec == "missing-kit" and name.endswith("MacOS/kit"):
            continue
        mode = 0o100755 if name.endswith("MacOS/kit") and spec != "plain-kit" else 0o100644
        add(archive, name, open(source, "rb").read(), mode)
    if spec == "extra":
        add(archive, root + "Contents/Resources/extra", b"x", 0o100644)
    if spec == "parent":
        add(archive, "../evil", b"x", 0o100644)
    if spec == "absolute":
        add(archive, "/tmp/evil", b"x", 0o100644)
    if spec == "link":
        add(archive, root + "Contents/CodeResources", b"/etc/passwd", stat.S_IFLNK | 0o777)
    if spec == "fork":
        add(archive, "__MACOSX/Kit Server.app/._Info.plist", b"x", 0o100644)
    if spec == "second":
        add(archive, "Other.app/Contents/Info.plist", b"x", 0o100644)
PY
}
for spec in missing-kit plain-kit extra parent absolute link fork second; do
  bad_archive "$spec" "$spec"
  expect_failure "refuses an archive: $spec" "$SCRIPTS/check_server_archive.sh" --unstapled "$work/$spec.zip"
done

# check_release_order.sh, against a repository of releases.
repo="$work/repo"
git init -q "$repo"
git -C "$repo" config user.email test@example.com
git -C "$repo" config user.name Test
release() { # release TAG PROTOCOL
  mkdir -p "$repo/api"
  printf '{"info": {"version": "%s"}}\n' "$2" > "$repo/api/kit-session.openapi.json"
  git -C "$repo" add -A && git -C "$repo" commit -q --allow-empty -m "$1" && git -C "$repo" tag "$1"
}
release v0.1.0 1
release v0.2.0-rc.1 1
release v0.2.0 2
release v0.2.1 2
[[ "$("$SCRIPTS/check_release_order.sh" v0.2.1 "$repo")" == 2 ]] && pass "accepts a release above every earlier one" ||
  fail "accepts a release above every earlier one"
[[ "$("$SCRIPTS/check_release_order.sh" v0.2.0 "$repo")" == 2 ]] && pass "a release follows its candidate" ||
  fail "a release follows its candidate"
printf 'v0.1.0\nv0.2.0-rc.1\nv0.2.0\nv0.2.1\n' > "$work/published"
[[ "$("$SCRIPTS/check_release_order.sh" --published "$work/published" v0.2.0 "$repo")" == 2 ]] &&
  pass "accepts published releases before and after it" || fail "accepts published releases before and after it"
printf 'v0.1.0\nv0.9.0\n' > "$work/missing"
expect_failure "refuses a published release without a tag here" "$SCRIPTS/check_release_order.sh" --published "$work/missing" v0.2.1 "$repo"
git -C "$repo" checkout -q -b side v0.1.0
release v0.1.1 1
git -C "$repo" checkout -q -
printf 'v0.1.1\n' > "$work/side"
expect_failure "refuses a published release on another branch" "$SCRIPTS/check_release_order.sh" --published "$work/side" v0.2.1 "$repo"
[[ "$("$SCRIPTS/check_release_order.sh" v0.2.1 "$repo")" == 2 ]] && pass "without a published list, ignores other branches" ||
  fail "without a published list, ignores other branches"
release v0.2.0-rc.2 2
expect_failure "refuses a candidate after its release" "$SCRIPTS/check_release_order.sh" v0.2.0-rc.2 "$repo"
release v0.1.5 2
expect_failure "refuses a lower version after a higher one" "$SCRIPTS/check_release_order.sh" v0.1.5 "$repo"
release v0.3.0 1
expect_failure "refuses an older protocol after a newer one" "$SCRIPTS/check_release_order.sh" v0.3.0 "$repo"
expect_failure "refuses a tag that isn't a release" "$SCRIPTS/check_release_order.sh" macos-v0.1.0 "$repo"

# included_kit.py: the CLI release a Kit for Mac package includes.
# chosen KIND TAGS... prints the tag included_kit.py chooses.
chosen() {
  local kind="$1"
  shift
  printf '%s\n' "$@" | python3 "$SCRIPTS/included_kit.py" tag "$kind"
}
published=(v0.72.0-rc.1 v0.72.0 v0.73.0 v0.74.0-rc.1)
[[ "$(chosen release "${published[@]}")" == v0.73.0 ]] && pass "a release includes the newest release, never a candidate" ||
  fail "a release includes the newest release, never a candidate"
[[ "$(chosen beta "${published[@]}")" == v0.74.0-rc.1 ]] && pass "a beta includes a candidate newer than every release" ||
  fail "a beta includes a candidate newer than every release"
[[ "$(chosen beta "${published[@]}" v0.74.0)" == v0.74.0 ]] && pass "a beta includes a release over its candidates" ||
  fail "a beta includes a release over its candidates"
[[ "$(chosen beta v0.73.0 v0.74.0-rc.9 v0.74.0-rc.10)" == v0.74.0-rc.10 ]] && pass "candidates order by number" ||
  fail "candidates order by number"
[[ "$(chosen beta v0.73.0 v0.74.0-beta.1 v0.74.0-rc.0 v0.74.0-rc.01 v00.75.0-rc.1 v0.75.0-rc.1.1 v0.76)" == v0.73.0 ]] &&
  pass "only releases and canonical candidates count" || fail "only releases and canonical candidates count"
expect_failure "a release refuses only candidates" chosen release v0.74.0-rc.1
expect_failure "refuses no release" chosen beta
expect_failure "a beta refuses a candidate without a release" chosen beta v0.74.0-rc.1
[[ "$(chosen beta v0.73.0 v0.73.0-rc.2)" == v0.73.0 ]] && pass "a beta never includes a candidate older than a release" ||
  fail "a beta never includes a candidate older than a release"

# release_json NAME TAG PRERELEASE [DRAFT] writes GitHub's release TAG with a Kit Server asset.
release_json() {
  python3 - "$work/$1.json" "$2" "$3" "${4:-false}" <<'PY'
import json, sys
path, tag, prerelease, draft = sys.argv[1:]
name = f"kit-server_{tag}_darwin_arm64.zip"
json.dump({"tag_name": tag, "draft": draft == "true", "prerelease": prerelease == "true",
           "assets": [{"name": name, "browser_download_url": f"https://example.invalid/{name}",
                       "digest": "sha256:" + "a" * 64}]}, open(path, "w"))
PY
}
asset() { python3 "$SCRIPTS/included_kit.py" asset "$work/$1.json" "$2" "kit-server_$2_darwin_arm64.zip"; }
release_json stable v0.73.0 false
release_json candidate v0.74.0-rc.1 true
[[ "$(asset stable v0.73.0)" == "https://example.invalid/kit-server_v0.73.0_darwin_arm64.zip $(printf 'a%.0s' {1..64})" ]] &&
  pass "names a release's asset and digest" || fail "names a release's asset and digest"
[[ "$(asset candidate v0.74.0-rc.1)" == "https://example.invalid/kit-server_v0.74.0-rc.1_darwin_arm64.zip $(printf 'a%.0s' {1..64})" ]] &&
  pass "names a published candidate's asset and digest" || fail "names a published candidate's asset and digest"
release_json prerelease v0.73.0 true
expect_failure "refuses a release GitHub lists as a prerelease" asset prerelease v0.73.0
release_json unmarked v0.74.0-rc.1 false
expect_failure "refuses a candidate GitHub doesn't list as a prerelease" asset unmarked v0.74.0-rc.1
release_json draft v0.74.0-rc.1 true true
expect_failure "refuses a draft candidate" asset draft v0.74.0-rc.1
expect_failure "refuses another tag's release" asset candidate v0.74.0-rc.2
python3 - "$work/candidate.json" "$work/undigested.json" <<'PY'
import json, sys
release = json.load(open(sys.argv[1]))
del release["assets"][0]["digest"]
json.dump(release, open(sys.argv[2], "w"))
PY
expect_failure "refuses a candidate asset without a digest" asset undigested v0.74.0-rc.1

if [[ "$failures" -gt 0 ]]; then
  echo "$failures failed" >&2
  exit 1
fi
echo "all passed"
