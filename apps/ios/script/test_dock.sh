#!/bin/sh
# Answers a choice, a confirmation, and guided questions from the dock in one
# session in the app on a simulator, against the server of an isolated Kit home
# that the app is already paired with (see test_pairing.sh). This starts a real
# turn that asks the agent to call the interaction tools, so the session's model
# must be signed in on that server:
#
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_dock.sh "Survey the demo project" [simulator-udid]
#
# Screenshots of each request are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS dock flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run dock env TEST_RUNNER_KIT_DOCK_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/dock-$(date +%s).xcresult" \
  -only-testing:KitUITests/DockUITests test
flow_finish
