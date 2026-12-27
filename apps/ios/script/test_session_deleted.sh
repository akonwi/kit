#!/bin/sh
# Opens a session in the app on a simulator, then deletes it as another
# client would, against the server of an isolated Kit home that the app is
# already paired with (see test_pairing.sh). The test reads that home's
# run/server.json and server.token to delete the session through the API,
# and checks that the app closes its screen and drops its row. The session
# is deleted for good, so name one made for this:
#
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_session_deleted.sh "Throwaway" session_… [simulator-udid]
#
# No model is needed. Screenshots of each step are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}
session=${2:?Pass the session ID}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS session deleted flow"
simulator=$(flow_simulator "${3:-}")

cd "$app_dir"
flow_run session_deleted env TEST_RUNNER_KIT_DELETED_SESSION="$title" TEST_RUNNER_KIT_DELETED_SESSION_ID="$session" \
TEST_RUNNER_KIT_DELETED_SESSION_HOME="$(CDPATH= cd -- "$KIT_HOME" && pwd)" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/session-deleted-$(date +%s).xcresult" \
  -only-testing:KitUITests/SessionDeletedUITests test
flow_finish
