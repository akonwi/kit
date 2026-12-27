#!/bin/sh
# Dictation in the app on a simulator with its scripted microphone, against
# the server of an isolated Kit home that the app is already paired with
# (see test_pairing.sh). The session's folder must be a git repository with
# uncommitted changes. It sends with a tap and with a hold (each starts a
# turn), cancels a hold by sliding left, shows refused access and silence,
# and dictates a comment:
#
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_dictation.sh \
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
flow_header "iOS dictation flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run dictation env TEST_RUNNER_KIT_DICTATION_SESSION="$title" \
  xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/dictation-$(date +%s).xcresult" \
  -only-testing:KitUITests/DictationUITests test
flow_finish
