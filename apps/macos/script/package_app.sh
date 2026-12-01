#!/usr/bin/env bash
# Build, sign, notarize, staple, and package an Apple Silicon desktop app.
# Does not tag, upload, publish, launch the app, or start a daemon.
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tag="${1:-}"
# A beta is macos-vX.Y.Z-beta.N (ADR 0078).
if [[ ! "$tag" =~ ^macos-v([0-9]+\.[0-9]+\.[0-9]+)(-beta\.([1-9][0-9]*))?$ ]]; then
  echo "usage: $0 macos-vX.Y.Z | macos-vX.Y.Z-beta.N" >&2
  exit 2
fi
version="${BASH_REMATCH[1]}"
beta="${BASH_REMATCH[3]}"
# Require a canonical app version before stamping a bundle.
python3 - "$version" <<'PYVERSION'
import sys
v = sys.argv[1]
if len(v) > 64:
    sys.exit("App version exceeds the canonical release limit")
parts = v.split(".")
if (len(parts) != 3 or any(not p or (len(p) > 1 and p[0] == "0") or
                           not p.isascii() or not p.isdecimal() or
                           int(p) > 18446744073709551615 for p in parts)):
    sys.exit("A canonical stable app version is required")
PYVERSION
repo="$(cd "$APP_ROOT/../.." && pwd)"
if [[ "$(git -C "$repo" rev-parse --is-shallow-repository)" != false ]]; then
  echo "A full checkout is required to derive a reliable build number" >&2
  exit 2
fi
commit="$(git -C "$repo" rev-parse HEAD)"
# A positive build number derived from the reviewed commit, increasing on
# ancestry-based releases; verify monotonicity against the previous app release.
# Sparkle compares it (ADR 0078): beta N of a commit is COUNT.N, so a later
# beta of the same commit is newer, and a release, cut from a later commit
# than its betas, is COUNT, which is newer than any COUNT-1.N.
build="$(git -C "$repo" rev-list --count "$commit")"
[[ "$build" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid source-derived build number" >&2; exit 2; }
if [[ -n "$beta" ]]; then build="$build.$beta"; fi
if [[ -n "$(git -C "$repo" status --porcelain)" ||
      "$(git -C "$repo" rev-parse -q --verify "refs/tags/$tag^{commit}" 2>/dev/null)" != "$commit" ]]; then
  echo "A clean checkout at the reviewed app release tag is required" >&2
  exit 2
fi
# A published app includes a CLI release that runs as Kit Server (ADR 0076).
if [[ -n "${KIT_MACOS_STAGING_KIT:-}" ]]; then
  echo "KIT_MACOS_STAGING_KIT is for staging builds only" >&2
  exit 2
fi
# The app's generated client speaks the protocol of this commit's contract,
# which the included kit must speak too.
"$APP_ROOT/../apple/KitShared/script/generate_openapi.sh" --check
app_protocol="$(python3 -c 'import json, sys; print(int(json.load(open(sys.argv[1]))["info"]["version"]))' "$repo/api/kit-session.openapi.json")"
identity="${KIT_DEVELOPER_ID_APPLICATION:-}"
profile="${KIT_NOTARY_KEYCHAIN_PROFILE:-kit}"
expected_team='M7B73F53MK'
if [[ "$identity" != "Developer ID Application:"*"($expected_team)" || -z "$profile" ]]; then
  echo "A Developer ID Application identity and notarytool keychain profile are required" >&2
  exit 2
fi
identities="$(security find-identity -v -p codesigning)"
if [[ "$identities" != *"\"$identity\""* ]]; then
  echo "The Developer ID Application identity is not available in the local keychain" >&2
  exit 2
fi

mkdir -p "$APP_ROOT/dist/releases"
artifact="kit_${tag}_darwin_arm64.zip"
if [[ -e "$APP_ROOT/dist/releases/$artifact" || -e "$APP_ROOT/dist/releases/$artifact.sha256" ]]; then
  echo "Release artifact already exists; refusing to overwrite it" >&2
  exit 2
fi
staging="$(mktemp -d "$APP_ROOT/dist/releases/.staging.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
app="$staging/Kit.app"
KIT_MACOS_APP_BUNDLE="$app" KIT_MACOS_CONFIGURATION=Release KIT_MACOS_ARCH=arm64 \
  KIT_MACOS_RELEASE_BUILD=1 KIT_MACOS_DERIVED_DATA="$staging/DerivedData" \
  KIT_MACOS_APP_VERSION="$version${beta:+-beta.$beta}" KIT_MACOS_APP_BUILD="$build" KIT_MACOS_SOURCE_COMMIT="$commit" \
  "$APP_ROOT/script/build_and_run.sh" --build

[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" == "$version${beta:+-beta.$beta}" ]]
# It reads Kit's feed and trusts Kit's update key (ADR 0078).
"$APP_ROOT/script/check_update_keys.sh" "$app"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")" == "$build" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :KitSourceCommit' "$app/Contents/Info.plist")" == "$commit" ]]
# A published app must never resolve an isolated development home: it has to
# read the user's real Kit state.
if /usr/libexec/PlistBuddy -c 'Print :KitDevHome' "$app/Contents/Info.plist" >/dev/null 2>&1; then
  echo "A release app bundle carries a development Kit home" >&2
  exit 1
fi
# A published app wears the release icon, never the Kit Dev ribbon.
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconName' "$app/Contents/Info.plist")" == Kit &&
   "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$app/Contents/Info.plist")" == Kit &&
   -s "$app/Contents/Resources/Kit.icns" && ! -e "$app/Contents/Resources/KitDev.icns" ]] || {
  echo "A release app bundle must use the release Kit icon" >&2
  exit 1
}
[[ "$(lipo -archs "$app/Contents/MacOS/Kit")" == arm64 ]] || { echo "Expected an arm64 app" >&2; exit 1; }
# Kit Server is the published CLI release merged into this commit.
server="$app/Contents/Helpers/Server.kit"
kit_version="$(/usr/libexec/PlistBuddy -c 'Print :KitServerVersion' "$app/Contents/Info.plist")"
kit_commit="$(git -C "$repo" rev-parse "v$kit_version^{commit}")"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$server/Contents/Info.plist")" == "$kit_version" &&
   "$(/usr/libexec/PlistBuddy -c 'Print :KitSourceCommit' "$server/Contents/Info.plist")" == "$kit_commit" ]] || {
  echo "Server.kit doesn't carry Kit $kit_version" >&2
  exit 1
}
if /usr/libexec/PlistBuddy -c 'Print :KitChannel' "$server/Contents/Info.plist" >/dev/null 2>&1; then
  echo "A release app bundle includes a channel's Kit Server" >&2
  exit 1
fi
[[ "$(ls -A "$app/Contents/Helpers")" == Server.kit ]] || { echo "Contents/Helpers holds more than Server.kit" >&2; exit 1; }
[[ ! -e "$app/Contents/Resources/fixture.json" && ! -e "$app/Contents/Resources/workspace.json" ]]
"$APP_ROOT/script/check_terminal_bundle.sh" "$app" "$staging/DerivedData/Build/Products/Release/Kit.dSYM"
# Sparkle, the updater, is the only other nested code: its framework, the
# Autoupdate installer and Updater.app, arm64 only and without XPC services.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
sparkle_code=("$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle")
sparkle_executables=("$sparkle/Versions/B/Sparkle" "$sparkle/Versions/B/Autoupdate"
  "$sparkle/Versions/B/Updater.app/Contents/MacOS/Updater")
[[ "$(ls -A "$app/Contents/Frameworks")" == Sparkle.framework ]] || { echo "Contents/Frameworks holds more than Sparkle.framework" >&2; exit 1; }
nested="$(find "$app/Contents" -type d \( -name '*.framework' -o -name '*.appex' -o -name '*.xpc' -o -name '*.app' -o -name '*.plugin' \) -print | sort)"
if [[ "$nested" != "$(printf '%s\n' "$sparkle" "$sparkle/Versions/B/Updater.app" | sort)" ]]; then
  echo "New nested code bundles require an explicit signing review" >&2
  exit 1
fi
for executable in "${sparkle_executables[@]}"; do
  [[ "$(lipo -archs "$executable")" == arm64 ]] || { echo "Expected arm64 Sparkle code: ${executable#"$app"/}" >&2; exit 1; }
done
while IFS= read -r -d '' entry; do
  if [[ "$entry" != "$app/Contents/MacOS/Kit" && "$entry" != "$server/Contents/MacOS/kit" &&
        " ${sparkle_executables[*]} " != *" $entry "* &&
        "$(file -b "$entry")" == *Mach-O* ]]; then
    echo "Unexpected nested Mach-O executable: ${entry#"$app"/}" >&2
    exit 1
  fi
done < <(find "$app/Contents" -type f -print0)
# Kit Server runs every session's programs, which ask for privacy access
# under its name, so it carries its own entitlements and hardened runtime.
# Sign inside-out; never rely on --deep to repair nested code at
# verification time.
codesign --force --options runtime --timestamp --entitlements "$APP_ROOT/Server.entitlements" --sign "$identity" "$server"
codesign --verify --strict --verbose=2 "$server"
server_signature="$(codesign --display --verbose=4 "$server" 2>&1)"
[[ "$server_signature" == *"Identifier=com.akonwi.kit.server"* && "$server_signature" == *"TeamIdentifier=$expected_team"* &&
   "$server_signature" == *"Authority=$identity"* && "$server_signature" == *"flags=0x10000(runtime)"* ]] || {
  echo "Unexpected Kit Server identifier, Developer ID authority, team, or hardened runtime" >&2
  exit 1
}
server_entitlements="$(codesign --display --entitlements - --xml "$server" 2>/dev/null)"
[[ "$server_entitlements" == *com.apple.security.automation.apple-events* &&
   "$server_entitlements" == *com.apple.security.device.camera* ]] || {
  echo "Kit Server is missing its entitlements" >&2
  exit 1
}
# Resource bundles can carry signatures of their own.
while IFS= read -r -d '' bundle; do
  codesign --force --timestamp --sign "$identity" "$bundle"
  codesign --verify --strict "$bundle"
  bundle_signature="$(codesign --display --verbose=4 "$bundle" 2>&1)"
  [[ "$bundle_signature" == *"TeamIdentifier=$expected_team"* && "$bundle_signature" == *"Authority=$identity"* ]] || {
    echo "Unexpected embedded bundle signing identity" >&2
    exit 1
  }
done < <(find "$app/Contents/Resources" -type d -name '*.bundle' -print0)
# Sparkle's code, inside out, with the app's identity and no entitlements.
for code in "${sparkle_code[@]}"; do
  codesign --force --options runtime --timestamp --sign "$identity" "$code"
  codesign --verify --strict "$code"
  code_signature="$(codesign --display --verbose=4 "$code" 2>&1)"
  [[ "$code_signature" == *"TeamIdentifier=$expected_team"* && "$code_signature" == *"Authority=$identity"* &&
     "$code_signature" == *"flags=0x10000(runtime)"* ]] || {
    echo "Unexpected Sparkle signing identity or missing hardened runtime: ${code#"$app"/}" >&2
    exit 1
  }
done
codesign --force --options runtime --timestamp --entitlements "$APP_ROOT/Kit.entitlements" --sign "$identity" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
signature="$(codesign --display --verbose=4 "$app" 2>&1)"
[[ "$signature" == *"TeamIdentifier=$expected_team"* && "$signature" == *"Authority=$identity"* && "$signature" == *"flags=0x10000(runtime)"* ]] || {
  echo "Unexpected Developer ID authority, team, or hardened runtime" >&2
  exit 1
}
# Programs run in a terminal can ask for these under Kit's name.
codesign --display --entitlements - --xml "$app" 2>/dev/null | grep -q 'com.apple.security.automation.apple-events' || {
  echo "The app is missing its terminal entitlements" >&2
  exit 1
}

# The signed Kit Server is that release's kit, and it serves this app's
# protocol, run in the foreground in a temporary Kit home.
"$APP_ROOT/script/check_included_kit.sh" "$app" "kit $kit_version ($kit_commit)" "$app_protocol"

submission="$staging/notarization.zip"
ditto -c -k --keepParent "$app" "$submission"
xcrun notarytool submit "$submission" --keychain-profile "$profile" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=2 "$app"
spctl --assess --type execute --verbose=2 "$server"
# Kit.app installs Kit Server into a Kit home as Kit Server.app. A copy that
# arrived with a quarantine flag must pass Gatekeeper and still run.
quarantined="$staging/quarantine/Kit Server.app"
mkdir -p "$(dirname "$quarantined")"
ditto "$server" "$quarantined"
xattr -w com.apple.quarantine "0081;$(printf '%x' "$(date +%s)");Kit;" "$quarantined"
spctl --assess --type execute --verbose=2 "$quarantined"
quarantine_home="$staging/quarantine/home"
version_output="$(KIT_HOME="$quarantine_home" "$quarantined/Contents/MacOS/kit" version)"
[[ "${version_output%%$'\n'*}" == "kit $kit_version ($kit_commit)" ]] || {
  echo "The quarantined Kit Server reports ${version_output%%$'\n'*}" >&2
  exit 1
}
KIT_HOME="$quarantine_home" "$quarantined/Contents/MacOS/kit" server --help >/dev/null
rm -rf "$staging/quarantine"

ditto -c -k --keepParent "$app" "$staging/$artifact"
(cd "$staging" && shasum -a 256 "$artifact" > "$artifact.sha256" && shasum -c "$artifact.sha256")
mv "$staging/$artifact" "$staging/$artifact.sha256" "$APP_ROOT/dist/releases/"
printf 'Includes Kit %s (%s), session protocol %s\n' "$kit_version" "$kit_commit" "$app_protocol"
printf 'Ready for downloaded-artifact verification (not published): %s\n' "$APP_ROOT/dist/releases/$artifact"
