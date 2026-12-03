#!/bin/sh
# perf/profbench.sh: runs the headless scroll bench once (build it first, as
# benchrun.sh does) with Time Profiler attached to the test process. Writes
# perf/.out/bench.trace and perf/.out/bench.passes.json (the steady passes'
# times) and prints the test process's pid, for steady.py and buckets.py.
set -u
cd "$(dirname "$0")/.."
mkdir -p perf/.out
rm -rf perf/.out/bench.trace perf/.out/bench.pid
echo "load $(sysctl -n vm.loadavg)"
# The bench writes its own pid, so the profiler attaches to it and no other test.
TEST_RUNNER_KIT_PERF_BENCH=1 TEST_RUNNER_KIT_PERF_BENCH_PIDFILE="$PWD/perf/.out/bench.pid" caffeinate -dimsu xcodebuild \
  -scheme Kit -destination platform=macOS -derivedDataPath .build/xcode-rel -configuration Release ENABLE_TESTABILITY=YES \
  -skipPackagePluginValidation -only-testing:KitTests/TranscriptScrollBench test-without-building \
  > perf/.out/bench-prof.log 2>&1 < /dev/null &
for i in $(seq 1 1200); do [ -s perf/.out/bench.pid ] && break; sleep 0.1; done
PID=$(cat perf/.out/bench.pid 2>/dev/null) || { echo "the bench didn't start"; wait; exit 1; }
echo "xctest $PID"
xctrace record --template 'Time Profiler' --attach "$PID" --output perf/.out/bench.trace > perf/.out/xctrace.log 2>&1
wait
grep -E "BENCH total" perf/.out/bench-prof.log
grep -o 'BENCHT {.*}' perf/.out/bench-prof.log | sed 's/BENCHT //' | python3 -c '
import sys, json
rows = [json.loads(l) for l in sys.stdin]
json.dump([r for r in rows if r["name"][1] in "234"], open("perf/.out/bench.passes.json", "w"))'
