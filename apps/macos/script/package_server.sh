#!/usr/bin/env bash
# Build, sign, notarize, staple, and archive the Kit Server of a CLI release
# (ADR 0079), and with --upload attach it to the release's GitHub Release.
#
#   package_server.sh TAG [--kit KIT] [--upload]
#
# TAG is vX.Y.Z or vX.Y.Z-rc.N, and this checkout must be clean and at its
# commit, so the bundle's Info.plist and entitlements are the release's.
# Kit Server wraps the release's published kit_TAG_darwin_arm64.tar.gz,
# checked against the SHA-256 digest GitHub reports. --kit takes a kit built
# locally from TAG instead, for a trial; it never uploads.
#
# Needs KIT_DEVELOPER_ID_APPLICATION (the Developer ID Application identity
# in the keychain) and KIT_NOTARY_KEYCHAIN_PROFILE (default kit). Writes
# apps/macos/dist/servers/kit-server_TAG_darwin_arm64.zip and .sha256. Never
# tags, pushes, or starts a server outside a temporary Kit home.
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo="$(cd "$APP_ROOT/../.." && pwd)"
ASSET_REPO=akonwi/kit

usage() { echo "usage: $0 vX.Y.Z[-rc.N] [--kit KIT] [--upload]" >&2; exit 2; }
[[ $# -ge 1 ]] || usage
tag="$1"
shift
local_kit="" upload=0
while [[ $# -gt 0 ]]; do
  case "$1" in
  --kit) [[ $# -ge 2 ]] || usage; local_kit="$2"; shift 2 ;;
  --upload) upload=1; shift ;;
  *) usage ;;
  esac
done
[[ "$tag" =~ ^v([0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?)$ ]] || usage
version="${BASH_REMATCH[1]}"
candidate=0
[[ "$tag" == *-rc.* ]] && candidate=1
if [[ -n "$local_kit" && "$upload" == 1 ]]; then
  echo "A Kit Server made from a local kit is never uploaded" >&2
  exit 2
fi

commit="$(git -C "$repo" rev-parse HEAD)"
if [[ -n "$(git -C "$repo" status --porcelain)" ||
      "$(git -C "$repo" rev-parse -q --verify "refs/tags/$tag^{commit}" 2>/dev/null)" != "$commit" ]]; then
  echo "A clean checkout at the release tag $tag is required" >&2
  exit 2
fi
if [[ "$(git -C "$repo" rev-parse --is-shallow-repository)" != false ]]; then
  echo "A full checkout is required to check release order and derive the build number" >&2
  exit 2
fi
# A higher version never speaks an older protocol; installers rely on it.
protocol="$("$APP_ROOT/script/check_release_order.sh" "$tag" "$repo")"
build="$(git -C "$repo" rev-list --count "$commit")"

identity="${KIT_DEVELOPER_ID_APPLICATION:-}"
profile="${KIT_NOTARY_KEYCHAIN_PROFILE:-kit}"
if [[ "$identity" != "Developer ID Application:"*"(M7B73F53MK)" || -z "$profile" ]]; then
  echo "A Developer ID Application identity and notarytool keychain profile are required" >&2
  exit 2
fi
if [[ "$(security find-identity -v -p codesigning)" != *"\"$identity\""* ]]; then
  echo "The Developer ID Application identity is not available in the local keychain" >&2
  exit 2
fi

out="$APP_ROOT/dist/servers"
artifact="kit-server_${tag}_darwin_arm64.zip"
mkdir -p "$out"
if [[ -e "$out/$artifact" || -e "$out/$artifact.sha256" ]]; then
  echo "$out/$artifact already exists; refusing to overwrite it" >&2
  exit 2
fi
staging="$(mktemp -d "$out/.staging.XXXXXX")"
trap 'rm -rf "$staging"' EXIT

# release_json reads the release from GitHub into $staging/release.json.
release_json() {
  local auth=()
  [[ -z "${GH_TOKEN:-}" ]] || auth=(-H "Authorization: Bearer $GH_TOKEN")
  curl -fsSL --retry 3 "${auth[@]+"${auth[@]}"}" -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$ASSET_REPO/releases/tags/$tag" -o "$staging/release.json" ||
    { echo "Couldn't read the $tag release from GitHub" >&2; exit 1; }
}

if [[ -n "$local_kit" ]]; then
  cp "$local_kit" "$staging/kit"
else
  release_json
  tarball="kit_${tag}_darwin_arm64.tar.gz"
  found="$(python3 - "$staging/release.json" "$tag" "$tarball" "$candidate" <<'PY'
import json, re, sys
release = json.load(open(sys.argv[1]))
tag, name, candidate = sys.argv[2], sys.argv[3], sys.argv[4] == "1"
if release.get("tag_name") != tag or release.get("draft"):
    sys.exit(f"{tag} is not a published release")
if bool(release.get("prerelease")) != candidate:
    sys.exit(f"{tag} should {'' if candidate else 'not '}be a prerelease")
assets = [a for a in release.get("assets", []) if a.get("name") == name]
if len(assets) != 1:
    sys.exit(f"{tag} has no {name}")
digest = assets[0].get("digest") or ""
if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
    sys.exit(f"GitHub reports no sha256 digest for {name}")
print(assets[0]["browser_download_url"], digest.removeprefix("sha256:"))
PY
  )" || exit 1
  read -r url digest <<<"$found"
  curl -fsSL --retry 3 "$url" -o "$staging/$tarball" || { echo "Couldn't download $tarball" >&2; exit 1; }
  [[ "$(shasum -a 256 "$staging/$tarball" | awk '{print $1}')" == "$digest" ]] ||
    { echo "$tarball doesn't match the digest GitHub reports" >&2; exit 1; }
  [[ "$(tar -tzf "$staging/$tarball")" == kit ]] || { echo "$tarball holds more than kit" >&2; exit 1; }
  tar -xzf "$staging/$tarball" -C "$staging" kit
fi
expected="kit $version ($commit)"

# Kit Server is checked inside a stand-in app, as an app includes it, then
# signed, notarized and stapled on its own as Kit Server.app.
check_app="$staging/Check.app"
server="$check_app/Contents/Helpers/Server.kit"
mkdir -p "$check_app/Contents/Helpers"
"$APP_ROOT/script/make_server_bundle.sh" "$staging/kit" "$server" "$version" "$commit" "$build" "$protocol"
"$APP_ROOT/script/sign_server.sh" "$server" "$identity"
# It reports this release and serves its protocol, in a temporary Kit home.
"$APP_ROOT/script/check_included_kit.sh" "$check_app" "$expected" "$protocol"
bundle="$staging/Kit Server.app"
ditto "$server" "$bundle"
"$APP_ROOT/script/sign_server.sh" --check "$bundle"

ditto -c -k --keepParent "$bundle" "$staging/notarization.zip"
xcrun notarytool submit "$staging/notarization.zip" --keychain-profile "$profile" --wait
xcrun stapler staple "$bundle"
xcrun stapler validate "$bundle"
"$APP_ROOT/script/sign_server.sh" --check "$bundle"
"$APP_ROOT/script/check_server_gatekeeper.sh" "$bundle" "$expected"

# Only Kit Server's own files, without resource forks or extended
# attributes, which installers refuse (ADR 0079).
(cd "$staging" && ditto -c -k --keepParent --norsrc --noextattr "Kit Server.app" "$artifact")
"$APP_ROOT/script/check_server_archive.sh" "$staging/$artifact"
(cd "$staging" && shasum -a 256 "$artifact" > "$artifact.sha256" && shasum -c "$artifact.sha256")
mv "$staging/$artifact" "$staging/$artifact.sha256" "$out/"
printf 'Kit Server %s (%s), session protocol %s, build %s\n' "$version" "$commit" "$protocol" "$build"

if [[ "$upload" == 1 ]]; then
  release_json
  python3 - "$staging/release.json" "$artifact" <<'PY' || exit 1
import json, sys
release = json.load(open(sys.argv[1]))
if any(a.get("name") == sys.argv[2] for a in release.get("assets", [])):
    sys.exit(f"The release already has {sys.argv[2]}; refusing to replace it")
PY
  gh release upload "$tag" "$out/$artifact" --repo "$ASSET_REPO"
  release_json
  python3 - "$staging/release.json" "$artifact" "$(awk '{print $1}' "$out/$artifact.sha256")" <<'PY' || exit 1
import json, sys
release = json.load(open(sys.argv[1]))
assets = [a for a in release.get("assets", []) if a.get("name") == sys.argv[2]]
if len(assets) != 1 or assets[0].get("digest") != "sha256:" + sys.argv[3]:
    sys.exit(f"GitHub doesn't report the uploaded {sys.argv[2]}'s digest")
PY
  echo "Uploaded $artifact to $tag"
else
  echo "Not uploaded: $out/$artifact"
fi
