#!/bin/sh
# Runs shell commands from the composer in one session in the app on a
# simulator, against the server of an isolated Kit home that the app is
# already paired with (see test_pairing.sh). It starts one from the
# composer's menu and others with a typed !, hides one's output from the
# agent, and lets one fail. The commands only echo; no turn starts:
#
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_shell.sh "Survey the demo project" [simulator-udid]
#
# Screenshots of each step are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS shell flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run shell env TEST_RUNNER_KIT_SHELL_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/shell-$(date +%s).xcresult" \
  -only-testing:KitUITests/ShellUITests test
flow_finish
