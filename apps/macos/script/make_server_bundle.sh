#!/usr/bin/env bash
# Wrap a kit executable as a Kit Server bundle (ADR 0076, ADR 0079), signed
# ad hoc with the hardened runtime and Kit Server's entitlements. Releases
# sign it again with Kit's Developer ID (sign_server.sh).
#
#   make_server_bundle.sh KIT BUNDLE VERSION COMMIT BUILD PROTOCOL [CHANNEL]
#
# KIT is an arm64 kit; BUNDLE is the directory to create (Server.kit inside
# an app, or Kit Server.app on its own), which must not exist. VERSION is the
# kit's version (X.Y.Z, X.Y.Z-rc.N, or dev), COMMIT its full source commit,
# BUILD the bundle build number, PROTOCOL its session protocol, and CHANNEL
# the Kit home channel a development build is bound to.
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

[[ $# -eq 6 || $# -eq 7 ]] || { echo "usage: $0 KIT BUNDLE VERSION COMMIT BUILD PROTOCOL [CHANNEL]" >&2; exit 2; }
kit="$1" bundle="$2" version="$3" commit="$4" build="$5" protocol="$6" channel="${7:-}"
[[ "$(file -b "$kit")" == "Mach-O 64-bit executable arm64" ]] || { echo "kit isn't an arm64 executable" >&2; exit 1; }
[[ ! -e "$bundle" ]] || { echo "$bundle already exists" >&2; exit 2; }
[[ "$version" =~ ^([0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?|dev)$ ]] || { echo "Invalid kit version '$version'" >&2; exit 2; }
[[ "$commit" =~ ^[a-f0-9]{40}$ ]] || { echo "Invalid source commit" >&2; exit 2; }
[[ "$build" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || { echo "Invalid build number" >&2; exit 2; }
[[ "$protocol" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid session protocol" >&2; exit 2; }
channel_entry=""
if [[ -n "$channel" ]]; then
  [[ "$channel" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "Invalid channel '$channel'" >&2; exit 2; }
  channel_entry="<key>KitChannel</key><string>$channel</string>"
fi

mkdir -p "$bundle/Contents/MacOS"
cp "$kit" "$bundle/Contents/MacOS/kit"
chmod 755 "$bundle/Contents/MacOS/kit"
# KitSessionProtocol is sealed by the signature, so an installer can trust it
# once the bundle verifies (ADR 0079).
cat > "$bundle/Contents/Info.plist" <<PLIST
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
<key>KitSourceCommit</key><string>$commit</string>
<key>KitSessionProtocol</key><string>$protocol</string>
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
codesign --force --options runtime --entitlements "$APP_ROOT/Server.entitlements" --sign - "$bundle"
codesign --verify --strict "$bundle"
