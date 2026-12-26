#!/bin/sh
# Pairs the app in a simulator with the server of an isolated Kit home, end
# to end. The server must already be running for that home; this script
# never starts one and refuses the default home:
#
#   KIT_HOME=/tmp/kit-ios-dev kit server run &
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_pairing.sh [simulator-udid]
#
# A kit built for a channel reads KIT_DEV_HOME instead of KIT_HOME (ADR 0047),
# so this script names the home in both when it runs kit.
#
# It reinstalls the app and empties its app group's folder, where paired
# servers and drafts are kept and which outlives the app on a simulator, so
# the app starts with no paired servers.
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS pairing flow"
simulator=$(flow_simulator "${1:-}")

link=$(KIT_DEV_HOME="$KIT_HOME" kit server pair | sed -n 's/^ *\(http[^ ]*\/pair#[a-z2-7]*\)$/\1/p' | tail -n 1)
[ -n "$link" ] || { echo "kit server pair printed no link." >&2; exit 1; }

xcrun simctl uninstall "$simulator" com.akonwi.kit.dev 2>/dev/null || true
groups="$HOME/Library/Developer/CoreSimulator/Devices/$simulator/data/Containers/Shared/AppGroup"
for metadata in "$groups"/*/.com.apple.mobile_container_manager.metadata.plist; do
  [ -f "$metadata" ] || continue
  [ "$(/usr/libexec/PlistBuddy -c 'Print :MCMMetadataIdentifier' "$metadata" 2>/dev/null)" = group.com.akonwi.kit.dev ] || continue
  rm -rf "$(dirname "$metadata")/Library"
done
cd "$app_dir"
flow_run pairing env TEST_RUNNER_KIT_PAIRING_LINK="$link" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -parallel-testing-enabled NO -resultBundlePath ".build/pairing-$(date +%s).xcresult" \
  -only-testing:KitUITests/PairingUITests test
flow_finish
