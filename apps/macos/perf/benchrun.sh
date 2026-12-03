#!/bin/sh
# perf/benchrun.sh LABEL: builds the Release test bundle, then runs the
# headless scroll bench (Tests/KitTests/TranscriptScrollBench.swift) twice,
# printing load and the steady passes' total. Logs go to perf/.out/.
set -u
case "${1:-}" in
  ""|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) echo "usage: perf/benchrun.sh LABEL (letters, digits, . _ -)"; exit 2 ;;
esac
cd "$(dirname "$0")/.."
mkdir -p perf/.out
X="xcodebuild -scheme Kit -destination platform=macOS -derivedDataPath .build/xcode-rel -configuration Release ENABLE_TESTABILITY=YES -skipPackagePluginValidation"
caffeinate -dimsu $X build-for-testing > "perf/.out/bench-build-$1.log" 2>&1 < /dev/null \
  || { echo BUILD FAILED; grep error: "perf/.out/bench-build-$1.log" | head; exit 1; }
for i in 1 2; do
  echo "load $(sysctl -n vm.loadavg)"
  TEST_RUNNER_KIT_PERF_BENCH=1 caffeinate -dimsu $X -only-testing:KitTests/TranscriptScrollBench test-without-building \
    > "perf/.out/bench-$1-$i.log" 2>&1 < /dev/null
  grep -E "BENCH (pass [234]|total)" "perf/.out/bench-$1-$i.log"
done
