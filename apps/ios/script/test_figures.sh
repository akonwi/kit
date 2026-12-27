#!/bin/sh
# Opens a Mermaid diagram from one session's transcript on its own, pinches
# it, and closes it, in the app on a simulator, against the server of an
# isolated Kit home that the app is already paired with (see
# test_pairing.sh). Post the diagram into the session first with
# script/fixtures/post_figures.py:
#
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_figures.sh "Figures demo" [simulator-udid]
#
# Screenshots of each step are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS figures flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run figures env TEST_RUNNER_KIT_FIGURES_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/figures-$(date +%s).xcresult" \
  -only-testing:KitUITests/FiguresUITests test
flow_finish
