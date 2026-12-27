#!/bin/sh
# Opens files from Open File in one session in the app on a simulator, against
# the server of an isolated Kit home that the app is already paired with (see
# test_pairing.sh). Make the session's folder with the fixture first:
#
#   python3 apps/ios/script/fixtures/make_files_demo.py /tmp/kit-ios-files-demo
#   (create a session named "Files demo" in that folder)
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_files.sh "Files demo" [simulator-udid]
#
# Run the server with the stand-in model in fixtures/long_reply_model.py
# (see apps/ios/README.md) for the transcript file link and sent comment.
# Screenshots of each step are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS files flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run files env TEST_RUNNER_KIT_FILES_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/files-$(date +%s).xcresult" \
  -only-testing:KitUITests/FilesUITests test
flow_finish
