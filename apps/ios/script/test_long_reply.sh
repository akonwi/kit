#!/bin/sh
# Sends a message whose reply is several screens long, then one whose reply
# fits, in the app on a simulator, against the server of an isolated Kit home
# that the app is already paired with (see test_pairing.sh). The server plays
# the stand-in model in script/fixtures/long_reply_model.py instead of a real
# one:
#
#   python3 apps/ios/script/fixtures/long_reply_model.py 60932 &
#   OPENAI_API_KEY=stand-in OPENAI_BASE_URL=http://127.0.0.1:60932/v1/ kit server run ...
#   KIT_HOME=/tmp/kit-ios-long apps/ios/script/test_long_reply.sh "Fix SSE reconnect" [simulator-udid]
#
# Screenshots of each reply are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS long reply flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run long_reply env TEST_RUNNER_KIT_LONG_REPLY_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/long-reply-$(date +%s).xcresult" \
  -only-testing:KitUITests/LongReplyUITests test
flow_finish
