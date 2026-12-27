#!/bin/sh
# Opens Changes in one session in the app on a simulator, against the server
# of an isolated Kit home that the app is already paired with (see
# test_pairing.sh). The session's folder must be a git repository on a
# branch whose commits ahead of its base touch BRANCH_FILE, with uncommitted
# changes to FILE. It reads the diff, folds a file, wraps lines, switches to
# Branch, and goes back to uncommitted changes:
#
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_changes.sh \
#     "Survey the demo project" client.go greet.go [simulator-udid]
#
# Screenshots of each step are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}
file=${2:?Pass a file the uncommitted changes touch}
branch_file=${3:?Pass a file the branch commits touch}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS changes flow"
simulator=$(flow_simulator "${4:-}")

cd "$app_dir"
flow_run changes env TEST_RUNNER_KIT_CHANGES_SESSION="$title" TEST_RUNNER_KIT_CHANGES_FILE="$file" TEST_RUNNER_KIT_CHANGES_BRANCH_FILE="$branch_file" \
  xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/changes-$(date +%s).xcresult" \
  -only-testing:KitUITests/ChangesUITests test
flow_finish
