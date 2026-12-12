#!/usr/bin/env bash
# Put Kit Server in an app bundle at Contents/Helpers/Server.kit (ADR 0076).
# A release's Kit Server is the one it published, signed with Kit's Developer
# ID and notarized (ADR 0079); otherwise it is made from kit and signed ad hoc
# with the hardened runtime, and package_app.sh signs it with Kit's
# Developer ID.
#
#   include_kit.sh --release APP COMMIT BUILD
#     The published CLI release: the newest vX.Y.Z tag merged into COMMIT,
#     downloaded from its GitHub release and checked against the asset digest
#     GitHub reports: its Kit Server, else its kit. Fails when offline or
#     when the release has neither.
#   include_kit.sh --beta-release APP COMMIT BUILD
#     For an app beta only: as --release, but includes the newest
#     vX.Y.Z-rc.N tag merged into COMMIT when it is newer than that release.
#     The candidate must be a published GitHub prerelease with its Kit
#     Server, and speak the app's session protocol.
#   include_kit.sh --channel APP NAME BUILD
#     kit built from this checkout for channel NAME, which installs only in
#     that channel's Kit home.
#
# Prints the included kit version. Never runs a server.
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "$APP_ROOT/../.." && pwd)"
# The first CLI release whose kit installs and runs itself as Kit Server.
MIN_KIT=0.68.0
# The first CLI release that publishes its Kit Server (ADR 0079). An app
# includes the Kit Server of this release or a later one as published,
# never one it signs itself.
MIN_SERVER_ASSET=0.71.0
ASSET_REPO=akonwi/kit

usage() { echo "usage: $0 --release APP COMMIT BUILD | --beta-release APP COMMIT BUILD | --channel APP NAME BUILD" >&2; exit 2; }
[[ $# -eq 4 ]] || usage
mode="$1" app="$2" build="$4"
[[ -d "$app/Contents" ]] || { echo "No app bundle at $app" >&2; exit 2; }
[[ "$build" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || { echo "Invalid build number" >&2; exit 2; }
server="$app/Contents/Helpers/Server.kit"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# protocol_of REV prints the session protocol of the contract at REV.
protocol_of() {
  git -C "$REPO" show "$1:api/kit-session.openapi.json" |
    python3 -c 'import json, sys; print(int(json.load(sys.stdin)["info"]["version"]))'
}

case "$mode" in
--release | --beta-release)
  commit="$3"
  [[ "$commit" =~ ^[a-f0-9]{40}$ ]] || { echo "Invalid app commit" >&2; exit 2; }
  # A release includes the newest CLI release; a beta, the newest release
  # or release candidate.
  kind=release
  [[ "$mode" == --release ]] || kind=beta
  tag="$(git -C "$REPO" tag --merged "$commit" --list 'v*' | python3 "$APP_ROOT/script/included_kit.py" tag "$kind")" ||
    { echo "No CLI release tag is merged into $commit" >&2; exit 1; }
  version="${tag#v}"
  tag_commit="$(git -C "$REPO" rev-parse "$tag^{commit}")"
  # A release refuses these; a non-distributable staging build
  # (KIT_MACOS_STAGING_KIT=1) only warns, so packaging is exercised between
  # CLI releases.
  refuse() {
    if [[ "${KIT_MACOS_STAGING_KIT:-0}" == 1 ]]; then
      echo "warning (staging build): $1" >&2
    else
      echo "$1" >&2
      exit 1
    fi
  }
  if [[ "$(printf '%s\n%s\n' "$MIN_KIT" "$version" | sort -V | head -n 1)" != "$MIN_KIT" ]]; then
    refuse "$tag predates Kit Server ($MIN_KIT); release the CLI first"
  fi
  # An app never carries a server it can't use.
  app_protocol="$(protocol_of "$commit")"
  kit_protocol="$(protocol_of "$tag_commit")"
  if [[ "$app_protocol" != "$kit_protocol" ]]; then
    refuse "$tag speaks session protocol $kit_protocol, but the app speaks $app_protocol; release the CLI first"
  fi
  auth=()
  [[ -z "${GH_TOKEN:-}" ]] || auth=(-H "Authorization: Bearer $GH_TOKEN")
  curl -fsSL --retry 3 "${auth[@]+"${auth[@]}"}" -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$ASSET_REPO/releases/tags/$tag" -o "$work/release.json" ||
    { echo "Couldn't read the $tag release from GitHub" >&2; exit 1; }
  # download NAME downloads the release's asset NAME into $work, checked
  # against the digest GitHub reports, and fails when it has none.
  download() {
    local found url digest
    found="$(python3 "$APP_ROOT/script/included_kit.py" asset "$work/release.json" "$tag" "$1")" || return 1
    read -r url digest <<<"$found"
    curl -fsSL --retry 3 "$url" -o "$work/$1" || { echo "Couldn't download $1" >&2; return 1; }
    [[ "$(shasum -a 256 "$work/$1" | awk '{print $1}')" == "$digest" ]] ||
      { echo "$1 doesn't match the digest GitHub reports" >&2; return 1; }
  }
  # The release's own Kit Server, signed and notarized when the CLI release
  # published it (ADR 0079), so the app includes what Kit for Mac installs
  # on its own. A release before MIN_SERVER_ASSET has only its tarball,
  # which package_app.sh signs.
  signed_zip="kit-server_${tag}_darwin_arm64.zip"
  if python3 -c 'import json, sys; sys.exit(not any(a.get("name") == sys.argv[2] for a in json.load(open(sys.argv[1])).get("assets", [])))' \
      "$work/release.json" "$signed_zip"; then
    download "$signed_zip" || exit 1
    "$APP_ROOT/script/check_server_archive.sh" "$work/$signed_zip"
    mkdir "$work/unpacked"
    ditto -x -k "$work/$signed_zip" "$work/unpacked"
    signed="$work/unpacked/Kit Server.app"
    "$APP_ROOT/script/sign_server.sh" --check "$signed" >/dev/null
    xcrun stapler validate "$signed" >/dev/null
    plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$signed/Contents/Info.plist" 2>/dev/null; }
    [[ "$(plist CFBundleShortVersionString)" == "$version" && "$(plist KitSourceCommit)" == "$tag_commit" &&
       "$(plist KitSessionProtocol)" == "$kit_protocol" && -z "$(plist KitChannel)" ]] ||
      { echo "$signed_zip doesn't carry Kit $version ($tag_commit), protocol $kit_protocol" >&2; exit 1; }
  else
    # A candidate is included only as the Kit Server it published, even in
    # a staging build.
    [[ "$tag" != *-rc.* ]] || { echo "$tag has no $signed_zip; publish it with package_server.sh first" >&2; exit 1; }
    if [[ "$(printf '%s\n%s\n' "$MIN_SERVER_ASSET" "$version" | sort -V | head -n 1)" == "$MIN_SERVER_ASSET" ]]; then
      refuse "$tag has no $signed_zip; publish it with package_server.sh first"
    fi
    tarball="kit_${tag}_darwin_arm64.tar.gz"
    download "$tarball" || exit 1
    [[ "$(tar -tzf "$work/$tarball")" == kit ]] || { echo "$tarball holds more than kit" >&2; exit 1; }
    tar -xzf "$work/$tarball" -C "$work" kit
  fi
  expected="kit $version ($tag_commit)"
  channel=""
  ;;
--channel)
  channel="$3"
  [[ "$channel" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "Invalid channel '$channel'" >&2; exit 2; }
  version=dev
  tag_commit="$(git -C "$REPO" rev-parse HEAD)"
  (cd "$REPO/apps/cli" && ard deps fetch >/dev/null &&
    CGO_ENABLED=1 ard build main.ard --define channel="$channel" --define commit="$tag_commit" --out "$work/kit")
  expected="kit dev ($tag_commit)"
  kit_protocol="$(python3 -c 'import json, sys; print(int(json.load(open(sys.argv[1]))["info"]["version"]))' "$REPO/api/kit-session.openapi.json")"
  ;;
*) usage ;;
esac

rm -rf "$server"
mkdir -p "$(dirname "$server")"
if [[ -n "${signed:-}" ]]; then
  ditto "$signed" "$server"
else
  "$APP_ROOT/script/make_server_bundle.sh" "$work/kit" "$server" "$version" "$tag_commit" "$build" "$kit_protocol" ${channel:+"$channel"}
fi
# The included kit is the build it claims to be, before anything trusts it.
"$APP_ROOT/script/check_included_kit.sh" "$app" "$expected"
/usr/libexec/PlistBuddy -c "Delete :KitServerVersion" "$app/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :KitServerVersion string $version" "$app/Contents/Info.plist"
echo "$version"
