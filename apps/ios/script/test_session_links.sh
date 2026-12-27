#!/bin/sh
# Opens a session from a mention in another session's transcript, in the app
# on a simulator, against the server of an isolated Kit home that the app is
# already paired with (see test_pairing.sh). The server plays the stand-in
# model in script/fixtures/long_reply_model.py, which answers the message the
# test sends:
#
#   python3 apps/ios/script/fixtures/long_reply_model.py 60932 &
#   OPENAI_API_KEY=stand-in OPENAI_BASE_URL=http://127.0.0.1:60932/v1/ kit server run ...
#   KIT_HOME=/tmp/kit-ios-links apps/ios/script/test_session_links.sh "Fix SSE reconnect" "Mention target" session_… [simulator-udid]
#
# Screenshots of each step are kept in the result bundle.
set -eu

title=${1:?Pass the title of the session to send the mention from}
target=${2:?Pass the title of the session it mentions}
target_id=${3:?Pass the ID of the session it mentions}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS session links flow"
simulator=$(flow_simulator "${4:-}")

cd "$app_dir"
flow_run session_links env TEST_RUNNER_KIT_LINKS_SESSION="$title" TEST_RUNNER_KIT_LINKS_TARGET="$target" TEST_RUNNER_KIT_LINKS_TARGET_ID="$target_id" \
  xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/session-links-$(date +%s).xcresult" \
  -only-testing:KitUITests/SessionLinksUITests test
flow_finish
