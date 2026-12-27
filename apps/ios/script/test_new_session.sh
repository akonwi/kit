#!/bin/sh
# Starts a session from the Sessions list in the app on a simulator, against
# the server of an isolated Kit home that the app is already paired with (see
# test_pairing.sh). A missing folder is refused first; then a session is
# created in FOLDER, a folder on that server, opened, and deleted. No turn
# starts:
#
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_new_session.sh /tmp/kit-ios-demo [simulator-udid]
#
# Screenshots of each step are kept in the result bundle.
set -eu

folder=${1:?Pass a folder on that server to start the session in}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS new session flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run new_session env TEST_RUNNER_KIT_NEW_SESSION_FOLDER="$folder" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/new-session-$(date +%s).xcresult" \
  -only-testing:KitUITests/NewSessionUITests test
flow_finish
