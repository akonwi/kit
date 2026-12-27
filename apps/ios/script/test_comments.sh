#!/bin/sh
# Comments on one session's changes in the app on a simulator, against the
# server of an isolated Kit home that the app is already paired with (see
# test_pairing.sh). The session's folder must be a git repository with
# uncommitted changes and no comments. It selects lines, stretches the
# selection, saves a comment, edits it, shows it from its chip, deletes it,
# and sends another with a message (then stops the turn it starts):
#
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_comments.sh \
#     "Survey the demo project" [simulator-udid]
#
# Screenshots of each step are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS comments flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run comments env TEST_RUNNER_KIT_COMMENTS_SESSION="$title" \
  xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/comments-$(date +%s).xcresult" \
  -only-testing:KitUITests/CommentsUITests/testComments test
flow_finish
