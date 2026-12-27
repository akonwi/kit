#!/bin/sh
# Opens the session menu in one session in the app on a simulator, against
# the server of an isolated Kit home that the app is already paired with (see
# test_pairing.sh). From the composer's command search, it renames the session
# and back, and forks it; the menu deletes the fork. From the list, it renames
# the session and back with a long press on its row, and deletes a fork the
# same way. With KIT_MENU_MODEL naming a model that offers thinking levels, as
# the command search writes it, it also switches to that model, changes the
# thinking level, and switches both back. No turn starts:
#
#   KIT_HOME=/tmp/kit-ios-dev [KIT_MENU_MODEL="GPT-5.5"] \
#     apps/ios/script/test_session_menu.sh "Survey the demo project" [simulator-udid]
#
# Screenshots of each step are kept in the result bundle.
set -eu

title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS session menu flow"
simulator=$(flow_simulator "${2:-}")

cd "$app_dir"
flow_run session_menu env TEST_RUNNER_KIT_MENU_SESSION="$title" TEST_RUNNER_KIT_MENU_MODEL="${KIT_MENU_MODEL:-}" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/session-menu-$(date +%s).xcresult" \
  -only-testing:KitUITests/SessionMenuUITests test
flow_finish
