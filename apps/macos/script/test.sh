#!/usr/bin/env bash
# Runs the macOS app's tests: builds them once, runs every suite but those
# that load real WebKit pages, then runs those on their own, one test at a
# time.
#
# WebKit hands a page its loads, navigation callbacks and input on the main
# thread. Run alongside the rest of the suite, whose tests keep the main
# actor busy, a WebKit suite's first page has taken longer than `eventually`
# waits on CI's runners; run after it, the same tests take a second or two.
# Run in parallel with each other, the WebKit suites' first pages can
# slow a click's navigation past the five seconds a click lets a page
# open a tab or start a download.
#
# Usage: script/test.sh [RESULTS_DIR]
# With RESULTS_DIR, each pass leaves its result bundle there.
set -euo pipefail

cd "$(dirname "$0")/.."

# Suites that load real WebKit pages. A new suite that does belongs here.
webkit_suites=(
  BrowserAgentScriptTests
  BrowserAnnotateScriptTests
  BrowserDownloadTests
  BrowserLinkClickTests
  BrowserLinkPolicyTests
  BrowserLocalPageTests
  BrowserMouseButtonTests
  BrowserNativeInputTests
)

results="${1:-}"
if [[ -z "$results" ]]; then
  results="$(mktemp -d)"
  trap 'rm -rf "$results"' EXIT
fi
mkdir -p "$results"
rm -rf "$results/KitTests.xcresult" "$results/KitWebKitTests.xcresult"

xcodebuild=(xcodebuild -scheme Kit -destination 'platform=macOS' -derivedDataPath .build/xcode -skipPackagePluginValidation)
skip=()
only=()
for suite in "${webkit_suites[@]}"; do
  skip+=("-skip-testing:KitTests/$suite")
  only+=("-only-testing:KitTests/$suite")
done

"${xcodebuild[@]}" build-for-testing

status=0
"${xcodebuild[@]}" -resultBundlePath "$results/KitTests.xcresult" "${skip[@]}" test-without-building || status=1
"${xcodebuild[@]}" -resultBundlePath "$results/KitWebKitTests.xcresult" -parallel-testing-enabled NO "${only[@]}" \
  test-without-building || status=1

# A suite renamed out from under the list would leave this pass with
# nothing to run, and pass.
webkit_count="$(xcrun xcresulttool get test-results summary --path "$results/KitWebKitTests.xcresult" |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["totalTestCount"])')"
if (( webkit_count == 0 )); then
  echo "The WebKit pass ran no tests: check script/test.sh's suite names." >&2
  status=1
fi
exit "$status"
