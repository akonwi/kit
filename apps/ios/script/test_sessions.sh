#!/bin/sh
# Opens sessions in the app on a simulator, one after another, against the
# server of an isolated Kit home that the app is already paired with (see
# test_pairing.sh). Pass the titles of sessions on that server:
#
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_sessions.sh "Fix SSE reconnect|Release notes" [simulator-udid]
#
# Screenshots of the list and each transcript are kept in the result bundle.
set -eu

titles=${1:?Pass session titles separated by |}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS sessions flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run sessions env TEST_RUNNER_KIT_SESSION_TITLES="$titles" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/sessions-$(date +%s).xcresult" \
  -only-testing:KitUITests/SessionsUITests test
flow_finish
