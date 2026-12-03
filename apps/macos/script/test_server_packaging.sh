#!/usr/bin/env bash
# Test the Kit Server packaging helpers (ADR 0079) without signing keys:
# make_server_bundle.sh, check_server_archive.sh and check_release_order.sh.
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

if [[ "$failures" -gt 0 ]]; then
  echo "$failures failed" >&2
  exit 1
fi
echo "all passed"
