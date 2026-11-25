#!/usr/bin/env bash
# Put Kit Server in an app bundle at Contents/Helpers/Server.kit (ADR 0076),
# signed ad hoc with the hardened runtime; package_app.sh signs it again with
# Kit's Developer ID.
#
#   include_kit.sh --release APP COMMIT BUILD
#     The published CLI release: the newest vX.Y.Z tag merged into COMMIT,
#     downloaded from its GitHub release and checked against the asset digest
#     GitHub reports. Fails when offline or when the asset is missing.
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
ASSET_REPO=akonwi/kit

usage() { echo "usage: $0 --release APP COMMIT BUILD | --channel APP NAME BUILD" >&2; exit 2; }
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
--release)
  commit="$3"
  [[ "$commit" =~ ^[a-f0-9]{40}$ ]] || { echo "Invalid app commit" >&2; exit 2; }
  tags="$(git -C "$REPO" tag --merged "$commit" --list 'v*' --sort=-v:refname)"
  tag="$(grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$tags" | sed -n 1p || true)"
  [[ -n "$tag" ]] || { echo "No CLI release tag is merged into $commit" >&2; exit 1; }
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
  asset="kit_${tag}_darwin_arm64.tar.gz"
  auth=()
  [[ -z "${GH_TOKEN:-}" ]] || auth=(-H "Authorization: Bearer $GH_TOKEN")
  curl -fsSL --retry 3 "${auth[@]}" -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$ASSET_REPO/releases/tags/$tag" -o "$work/release.json" ||
    { echo "Couldn't read the $tag release from GitHub" >&2; exit 1; }
  found="$(python3 - "$work/release.json" "$tag" "$asset" <<'PY'
import json, re, sys
release = json.load(open(sys.argv[1]))
tag, name = sys.argv[2], sys.argv[3]
if release.get("tag_name") != tag or release.get("draft") or release.get("prerelease"):
    sys.exit(f"{tag} is not a published stable release")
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
  curl -fsSL --retry 3 "$url" -o "$work/$asset" || { echo "Couldn't download $asset" >&2; exit 1; }
  [[ "$(shasum -a 256 "$work/$asset" | awk '{print $1}')" == "$digest" ]] ||
    { echo "$asset doesn't match the digest GitHub reports" >&2; exit 1; }
  [[ "$(tar -tzf "$work/$asset")" == kit ]] || { echo "$asset holds more than kit" >&2; exit 1; }
  tar -xzf "$work/$asset" -C "$work" kit
  expected="kit $version ($tag_commit)"
  channel_entry=""
  ;;
--channel)
  channel="$3"
  [[ "$channel" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "Invalid channel '$channel'" >&2; exit 2; }
  version=dev
  tag_commit="$(git -C "$REPO" rev-parse HEAD)"
  (cd "$REPO/apps/web" && bun install --frozen-lockfile >/dev/null && bun run build >/dev/null)
  "$REPO/scripts/check-web-build.sh" "$REPO/internal/webui/build"
  (cd "$REPO/apps/cli" && ard deps fetch >/dev/null &&
    CGO_ENABLED=1 ard build main.ard --define channel="$channel" --define commit="$tag_commit" --out "$work/kit")
  expected="kit dev ($tag_commit)"
  channel_entry="<key>KitChannel</key><string>$channel</string>"
  ;;
*) usage ;;
esac

[[ "$(file -b "$work/kit")" == "Mach-O 64-bit executable arm64" ]] || { echo "kit isn't an arm64 executable" >&2; exit 1; }
rm -rf "$server"
mkdir -p "$server/Contents/MacOS"
cp "$work/kit" "$server/Contents/MacOS/kit"
chmod 755 "$server/Contents/MacOS/kit"
cat > "$server/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>kit</string>
<key>CFBundleIdentifier</key><string>com.akonwi.kit.server</string>
<key>CFBundleName</key><string>Kit Server</string>
<key>CFBundleDisplayName</key><string>Kit Server</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$build</string>
<key>KitSourceCommit</key><string>$tag_commit</string>
$channel_entry
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSAppleEventsUsageDescription</key><string>A program running in a Kit session wants to use AppleScript to control other apps.</string>
<key>NSBluetoothAlwaysUsageDescription</key><string>A program running in a Kit session wants to use Bluetooth.</string>
<key>NSCalendarsUsageDescription</key><string>A program running in a Kit session wants to access your calendars.</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>A program running in a Kit session wants to access your calendars.</string>
<key>NSCameraUsageDescription</key><string>A program running in a Kit session wants to use the camera.</string>
<key>NSContactsUsageDescription</key><string>A program running in a Kit session wants to access your contacts.</string>
<key>NSLocalNetworkUsageDescription</key><string>A program running in a Kit session wants to access the local network.</string>
<key>NSLocationUsageDescription</key><string>A program running in a Kit session wants to access your location.</string>
<key>NSMicrophoneUsageDescription</key><string>A program running in a Kit session wants to use the microphone.</string>
<key>NSAudioCaptureUsageDescription</key><string>A program running in a Kit session wants to record your computer's audio.</string>
<key>NSPhotoLibraryUsageDescription</key><string>A program running in a Kit session wants to access your photo library.</string>
<key>NSRemindersUsageDescription</key><string>A program running in a Kit session wants to access your reminders.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>A program running in a Kit session wants to use speech recognition.</string>
</dict></plist>
PLIST
codesign --force --options runtime --entitlements "$APP_ROOT/Server.entitlements" --sign - "$server"
codesign --verify --strict "$server"
# The included kit is the build it claims to be, before anything trusts it.
"$APP_ROOT/script/check_included_kit.sh" "$app" "$expected"
/usr/libexec/PlistBuddy -c "Delete :KitServerVersion" "$app/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :KitServerVersion string $version" "$app/Contents/Info.plist"
echo "$version"
