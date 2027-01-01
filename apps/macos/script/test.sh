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

# Suites that wait for state or layout the app changes asynchronously.
# Beside the rest of the suite, the main actor's other tests starve them
# into their 60-second waits; alone and serialized they pass. A new suite
# that waits like this belongs here.
timing_suites=(
  InteractiveTerminalTests
  NativeTranscriptTests
  OfflineSessionTests
  SubagentTests
)

results="${1:-}"
if [[ -z "$results" ]]; then
  results="$(mktemp -d)"
  trap 'rm -rf "$results"' EXIT
fi
mkdir -p "$results"
rm -rf "$results/KitTests.xcresult" "$results/KitTimingTests.xcresult" "$results/KitWebKitTests.xcresult"

# A newer local Xcode tests against a different SwiftUI test host than CI's;
# say so rather than letting its failures look like CI's.
if ! script/check_toolchain.sh; then
  echo "warning: the toolchain check failed; continuing" >&2
fi

# Every test shares one app host and main actor. Left alone, Swift Testing
# starts them all at once, and a test that waits can starve into its
# 60-second limit behind the other 2,000. This many run at a time instead,
# which takes no longer. xcodebuild's own worker options count test
# processes, not the tests in one. xcodebuild hands the test host each
# TEST_RUNNER_ variable without its prefix.
width="${KIT_TEST_WIDTH:-16}"
width_variable=SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH
export "TEST_RUNNER_$width_variable=$width"

# The variable is experimental, and an Xcode without it would ignore it.
testing="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer/Library/Frameworks/Testing.framework/Testing"
if ! grep -q "$width_variable" "$testing"; then
  echo "This Xcode's Swift Testing doesn't read $width_variable, which keeps the" >&2
  echo "suite from starving its own tests. Find what replaced it for script/test.sh." >&2
  exit 1
fi

xcodebuild=(xcodebuild -scheme Kit -destination 'platform=macOS' -derivedDataPath .build/xcode -skipPackagePluginValidation)
skip=()
only=()
for suite in "${webkit_suites[@]}"; do
  skip+=("-skip-testing:KitTests/$suite")
  only+=("-only-testing:KitTests/$suite")
done
timing_only=()
for suite in "${timing_suites[@]}"; do
  skip+=("-skip-testing:KitTests/$suite")
  timing_only+=("-only-testing:KitTests/$suite")
done

# The script cd'd to apps/macos above, so the repository root is ../...
. "../../scripts/run-evidence.sh"
{
  run_evidence_header "Kit macOS tests"
  echo "destination: platform=macOS"
  echo "tests at once: $width"
  echo "command: ${xcodebuild[*]}"
} | tee "$results/run-header.txt"

"${xcodebuild[@]}" build-for-testing

status=0
"${xcodebuild[@]}" -resultBundlePath "$results/KitTests.xcresult" "${skip[@]}" \
  test-without-building || status=1
"${xcodebuild[@]}" -resultBundlePath "$results/KitTimingTests.xcresult" -parallel-testing-enabled NO "${timing_only[@]}" \
  test-without-building || status=1
"${xcodebuild[@]}" -resultBundlePath "$results/KitWebKitTests.xcresult" -parallel-testing-enabled NO "${only[@]}" \
  test-without-building || status=1

# A suite renamed out from under a list would leave its pass with nothing
# to run, and pass.
for pass in KitTimingTests KitWebKitTests; do
  count="$(xcrun xcresulttool get test-results summary --path "$results/$pass.xcresult" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["totalTestCount"])')"
  if (( count == 0 )); then
    echo "The $pass pass ran no tests: check script/test.sh's suite names." >&2
    status=1
  fi
done
exit "$status"
