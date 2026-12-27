#!/bin/sh
# Uses Commands in the composer's menu in one session in the app on a
# simulator, against the server of an isolated Kit home that the app is
# already paired with (see test_pairing.sh). The session's project needs a
# prompt command named review (.agents/prompts/review.md), and a sibling
# folder named other. It searches commands, picks the prompt and removes it,
# opens the model choices, reloads the session's context, and changes the
# session's folder to ../other and back. No turn starts:
#
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_commands.sh "Fix SSE reconnect" [simulator-udid]
#
# Screenshots of each step are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS commands flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run commands env TEST_RUNNER_KIT_COMMANDS_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/commands-$(date +%s).xcresult" \
  -only-testing:KitUITests/CommandsUITests test
flow_finish
