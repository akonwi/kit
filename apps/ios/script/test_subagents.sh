#!/bin/sh
# Switches a session's transcript between Main and its subagents, and
# dismisses one, in the app on a simulator, against the server of an
# isolated Kit home that the app is already paired with (see
# test_pairing.sh). The server plays a scripted model instead of a real
# one; set it up with script/fixtures/make_subagents_demo.py:
#
#   KIT_HOME=/tmp/kit-ios-agents apps/ios/script/test_subagents.sh "Fix SSE reconnect" [simulator-udid]
#
# The dismiss test removes designer, so set the session up again before
# running the script a second time. Screenshots of each step are kept in the result
# bundle.
set -eu

title=${1:?Pass the title of the session whose main agent started the subagents}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS subagents flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run subagents env TEST_RUNNER_KIT_SUBAGENTS_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/subagents-$(date +%s).xcresult" \
  -only-testing:KitUITests/SubagentsUITests/test1SwitchBetweenAgents \
  -only-testing:KitUITests/SubagentsUITests/test2DismissAnAgent test
flow_finish
