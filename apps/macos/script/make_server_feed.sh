#!/usr/bin/env bash
# Add a CLI release's Kit Server to the server feed, website/server.json
# (ADR 0079). Publishes nothing: the release commits the result to main with
# its own approval, deploy.yml serves it as https://akonwi.io/kit/server.json,
# and `server_feed.py live` checks that it does.
#
#   make_server_feed.sh TAG [ZIP]
#
# TAG is vX.Y.Z or vX.Y.Z-rc.N. ZIP defaults to
# apps/macos/dist/servers/kit-server_TAG_darwin_arm64.zip, the archive
# package_server.sh made. It refuses:
#   - a tag that isn't the same commit here and on GitHub, or a release that
#     isn't published, or is a prerelease when it isn't a candidate or the
#     reverse;
#   - a ZIP that isn't the release's published asset (GitHub's SHA-256), or
#     isn't exactly a stapled Kit Server archive;
#   - a Kit Server that isn't Kit's notarized Developer ID build with its
#     entitlements, that Gatekeeper doesn't accept quarantined, or whose
#     signed Info.plist doesn't name TAG's version, commit and protocol and
#     no channel;
#   - a tag lower than a published release before it, or speaking an older
#     protocol (check_release_order.sh), or not above every item in the feed.
#
# Environment:
#   KIT_SERVER_FEED   the feed to update (default website/server.json)
#   GH_TOKEN          optional, for GitHub's API
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo="$(cd "$APP_ROOT/../.." && pwd)"
ASSET_REPO=akonwi/kit
die() { echo "make_server_feed: $*" >&2; exit 1; }

[[ $# -eq 1 || $# -eq 2 ]] || { sed -n 2,26p "$0" >&2; exit 2; }
tag="$1"
[[ "$tag" =~ ^v([0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?)$ ]] || { sed -n 2,26p "$0" >&2; exit 2; }
version="${BASH_REMATCH[1]}"
candidate=0
[[ "$tag" == *-rc.* ]] && candidate=1
asset="kit-server_${tag}_darwin_arm64.zip"
zip="${2:-$APP_ROOT/dist/servers/$asset}"
feed="${KIT_SERVER_FEED:-$repo/website/server.json}"
[[ -f "$zip" ]] || die "no archive at $zip"
[[ -f "$feed" ]] || die "no feed at $feed"
python3 "$APP_ROOT/script/server_feed.py" check "$feed"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
auth=()
[[ -z "${GH_TOKEN:-}" ]] || auth=(-H "Authorization: Bearer $GH_TOKEN")
github() {
  curl -fsSL --retry 3 "${auth[@]+"${auth[@]}"}" -H 'Accept: application/vnd.github+json' "https://api.github.com/$1" -o "$2"
}

# The tag is the same commit here and on GitHub.
commit="$(git -C "$repo" rev-parse -q --verify "refs/tags/$tag^{commit}")" || die "there's no local tag $tag"
github "repos/$ASSET_REPO/commits/$tag" "$work/commit.json" || die "GitHub has no tag $tag"
remote="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["sha"])' "$work/commit.json")"
[[ "$remote" == "$commit" ]] || die "$tag is $remote on GitHub but $commit here"

# The ZIP is the asset the published release carries.
github "repos/$ASSET_REPO/releases/tags/$tag" "$work/release.json" || die "GitHub has no release $tag"
digest="$(shasum -a 256 "$zip" | awk '{print $1}')"
python3 - "$work/release.json" "$tag" "$asset" "$digest" "$candidate" <<'PY' || die "the GitHub release doesn't match"
import json, sys
release = json.load(open(sys.argv[1]))
tag, asset, digest, candidate = sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] == "1"
if release.get("tag_name") != tag or release.get("draft"):
    sys.exit(f"make_server_feed: {tag} isn't a published release")
if bool(release.get("prerelease")) != candidate:
    sys.exit("make_server_feed: a release candidate is a prerelease, and a release isn't")
found = [a for a in release.get("assets", []) if a.get("name") == asset]
if len(found) != 1 or found[0].get("digest") != "sha256:" + digest:
    sys.exit(f"make_server_feed: the published {asset} isn't this archive")
if found[0].get("state", "uploaded") != "uploaded":
    sys.exit(f"make_server_feed: {asset} isn't fully uploaded")
PY

# Every published CLI release takes part in the order check.
: > "$work/published"
for page in $(seq 1 20); do
  github "repos/$ASSET_REPO/releases?per_page=100&page=$page" "$work/releases.json" || die "couldn't list releases on GitHub"
  count="$(python3 - "$work/releases.json" "$work/published" <<'PY'
import json, re, sys
releases = json.load(open(sys.argv[1]))
with open(sys.argv[2], "a") as out:
    for release in releases:
        tag = release.get("tag_name", "")
        if not release.get("draft") and re.fullmatch(r"v\d+\.\d+\.\d+(-rc\.[1-9]\d*)?", tag):
            out.write(tag + "\n")
print(len(releases))
PY
  )"
  [[ "$count" == 100 ]] || break
done
protocol="$("$APP_ROOT/script/check_release_order.sh" --published "$work/published" "$tag" "$repo")"

# The Kit Server inside is the one installers accept.
"$APP_ROOT/script/check_server_archive.sh" "$zip"
ditto -x -k "$zip" "$work/x"
bundle="$work/x/Kit Server.app"
"$APP_ROOT/script/sign_server.sh" --check "$bundle"
xcrun stapler validate "$bundle" >/dev/null || die "Kit Server has no notarization ticket"
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$bundle/Contents/Info.plist" 2>/dev/null; }
[[ "$(plist CFBundleShortVersionString)" == "$version" ]] || die "the archive's Kit Server isn't $version"
[[ "$(plist KitSourceCommit)" == "$commit" ]] || die "Kit Server isn't built from $tag's commit $commit"
[[ "$(plist KitSessionProtocol)" == "$protocol" ]] || die "Kit Server doesn't name $tag's session protocol $protocol"
! plist KitChannel >/dev/null || die "Kit Server is bound to a channel"
"$APP_ROOT/script/check_server_gatekeeper.sh" "$bundle" "kit $version ($commit)"

python3 "$APP_ROOT/script/server_feed.py" add "$feed" "$version" "$protocol" "$digest" > "$work/server.json"
python3 "$APP_ROOT/script/server_feed.py" check "$work/server.json"
cp "$work/server.json" "$feed"
echo "Added Kit Server $version (protocol $protocol) to $feed"
