#!/bin/sh
# Opens CSV and TSV files from Open File in one session in the app on a simulator, against
# the server of an isolated Kit home that the app is already paired with (see
# test_pairing.sh). Make the session's folder with the fixture first:
#
#   python3 apps/ios/script/fixtures/make_tables_demo.py /tmp/kit-ios-tables
#   (create a session named "Tables demo" in that folder)
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_tables.sh "Tables demo" [simulator-udid]
#
# No model is needed. Screenshots of each step are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS tables flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run tables env TEST_RUNNER_KIT_TABLES_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -parallel-testing-enabled NO -resultBundlePath ".build/tables-$(date +%s).xcresult" \
  -only-testing:KitUITests/TablesUITests test
flow_finish
