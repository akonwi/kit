#!/usr/bin/env bash
# Launches a channel-bound development bundle repeatedly and reports how long
# each launch milestone took (see Sources/Kit/Support/LaunchMetrics.swift).
#
#   apps/macos/script/measure_launch.sh --app PATH [--runs N] [--state FILE|none]
#     [--floor] [--baseline PATH] [--cold] [--json FILE] [--timeout SECONDS]
#
# Times are from the `open` call, which stands in for the Dock click, to each
# milestone. The app is usable at `interactive`: launched, a window on screen
# with its local state, and the main thread idle. The launch ends at
# firstContentFrame, the selected session's transcript or the launcher's list.
# "longest pass" is the main run loop's longest pass between the two: input
# that arrives during a pass is handled in the next, so it is the longest a
# click could wait.
#
# --state copies FILE over the bundle's saved windows (windows.json) before
#   each launch, so every launch restores the same tabs; "none" removes them,
#   for a launch with no saved windows.
# --floor also launches an empty SwiftUI app (launch_floor.swift) before each
#   of the bundle's launches, as the floor this Mac sets under its current load.
# --baseline also launches another build of the bundle, held to the same rules,
#   before each of its launches, and reports the difference run by run, so a
#   change is measured under the same load as what it changes.
# --cold runs `sudo purge` before each launch to drop the file cache, and asks
#   for a password.
#
# The bundle must be bound to a channel (its Info.plist names KitDevHome) and
# carry its own identifier (com.akonwi.kit.dev.NAME, from KIT_MACOS_BUNDLE_ID),
# so relaunching it never touches ~/.kit, an installed Kit.app, or the Kit Dev
# in everyday use. It is launched without KIT_HOME, which an agent's shell
# inherits from its server and which such a bundle ignores (ADR 0047);
# KIT_DEV_HOME chooses another home. It is quit between launches by its path,
# as Quit does, so it saves its windows. Each launch makes it the active app.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP=""
RUNS=10
COLD=0
FLOOR=0
BASELINE=""
JSON=""
STATE=""
TIMEOUT=30
usage() { echo "usage: $0 --app PATH [--runs N] [--state FILE|none] [--floor] [--baseline PATH] [--cold] [--json FILE] [--timeout SECONDS]" >&2; exit 2; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --runs) RUNS="$2"; shift 2 ;;
    --cold) COLD=1; shift ;;
    --floor) FLOOR=1; shift ;;
    --baseline) BASELINE="$2"; shift 2 ;;
    --json) JSON="$2"; shift 2 ;;
    --state) STATE="$2"; shift 2 ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[[ "$RUNS" =~ ^[1-9][0-9]*$ ]] || usage
# Checks a bundle may be relaunched, and prints its identifier and home.
check_bundle() {
  [[ -n "$1" && -d "$1" ]] || { echo "No bundle at '$1'" >&2; usage; }
  local plist="$1/Contents/Info.plist" id home
  id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")"
  home="$(/usr/libexec/PlistBuddy -c 'Print :KitDevHome' "$plist" 2>/dev/null || true)"
  [[ "$id" =~ ^com\.akonwi\.kit\.dev\.[A-Za-z0-9-]+$ ]] || {
    echo "Refusing $id: build with KIT_MACOS_BUNDLE_ID=com.akonwi.kit.dev.NAME" >&2; exit 2; }
  [[ -n "$home" && "$home" != "$HOME/.kit" ]] || {
    echo "Refusing a bundle without a channel home: build with KIT_MACOS_CHANNEL=NAME" >&2; exit 2; }
  echo "$id" "$home"
}
read -r BUNDLE_ID DEV_HOME < <(check_bundle "$APP")
DEV_HOME="${KIT_DEV_HOME:-$DEV_HOME}"
[[ "${DEV_HOME%/}" != "$HOME/.kit" ]] || { echo "Refusing KIT_DEV_HOME=$KIT_DEV_HOME: it is ~/.kit" >&2; exit 2; }
APP="$(cd -P "$APP" && pwd)"
[[ -f "$DEV_HOME/run/server.json" ]] || echo "warning: no server is registered in $DEV_HOME" >&2
BASELINE_ID=""
if [[ -n "$BASELINE" ]]; then
  read -r BASELINE_ID _ < <(check_bundle "$BASELINE")
  BASELINE="$(cd -P "$BASELINE" && pwd)"
fi
[[ -z "$STATE" || "$STATE" == none || -f "$STATE" ]] || { echo "No state file at '$STATE'" >&2; exit 2; }

FLOOR_APP=""
if [[ "$FLOOR" == 1 ]]; then
  FLOOR_DIR="${TMPDIR:-/tmp}/kit-launch-floor"
  mkdir -p "$FLOOR_DIR"
  FLOOR_APP="$(cd -P "$FLOOR_DIR" && pwd)/Floor.app"
  if [[ ! -x "$FLOOR_APP/Contents/MacOS/Floor" || "$SCRIPT_DIR/launch_floor.swift" -nt "$FLOOR_APP/Contents/MacOS/Floor" ]]; then
    mkdir -p "$FLOOR_APP/Contents/MacOS"
    xcrun swiftc -O -parse-as-library "$SCRIPT_DIR/launch_floor.swift" -o "$FLOOR_APP/Contents/MacOS/Floor"
    cat > "$FLOOR_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Floor</string>
<key>CFBundleIdentifier</key><string>com.akonwi.kit.dev.launchfloor</string>
<key>CFBundleName</key><string>Launch Floor</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
    codesign --force --sign - "$FLOOR_APP" 2>/dev/null
  fi
fi
[[ "$COLD" == 0 ]] || sudo -v

unset KIT_HOME
exec python3 - "$APP" "$RUNS" "$COLD" "$TIMEOUT" "$JSON" "$DEV_HOME" "$BUNDLE_ID" "$STATE" "$FLOOR_APP" "$BASELINE" "$BASELINE_ID" <<'PY'
import json, os, shutil, statistics, subprocess, sys, tempfile, time

app, runs, cold, timeout, json_out, home = sys.argv[1], int(sys.argv[2]), sys.argv[3] == "1", float(sys.argv[4]), sys.argv[5], sys.argv[6]
bundle_id, state, floor_app, baseline, baseline_id = sys.argv[7], sys.argv[8], sys.argv[9], sys.argv[10], sys.argv[11]

def saved_windows(identifier):
    return os.path.expanduser(f"~/Library/Application Support/{identifier}/windows.json")

def restore_state(identifier):
    path = saved_windows(identifier)
    if state == "none":
        if os.path.exists(path):
            os.remove(path)
    elif state:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        shutil.copyfile(state, path)
order = ["processStart", "main", "appInit", "delegateInit", "willFinishLaunching", "windowContent", "didFinishLaunching",
         "firstWindow", "windowVisible", "interactive", "serverConnected", "sessionDelivered", "sessionShown", "contentReady",
         "firstContentFrame", "composerFocused"]
phases = [("LaunchServices → exec", None, "processStart"), ("exec → main (dyld, init)", "processStart", "main"),
          ("main → delegate", "main", "delegateInit"), ("delegate → willFinishLaunching", "delegateInit", "willFinishLaunching"),
          ("willFinish → didFinishLaunching", "willFinishLaunching", "didFinishLaunching"),
          ("didFinishLaunching → window", "didFinishLaunching", "windowVisible"),
          ("window → interactive", "windowVisible", "interactive"),
          ("window → session delivered", "windowVisible", "sessionDelivered"),
          ("delivered → session shown", "sessionDelivered", "sessionShown"),
          ("session shown → content ready", "sessionShown", "contentReady"),
          ("content ready → frame", "contentReady", "firstContentFrame")]

def executable(bundle):
    bundle = os.path.realpath(bundle)
    with open(os.path.join(bundle, "Contents/Info.plist"), "rb") as f:
        import plistlib
        return os.path.join(bundle, "Contents/MacOS", plistlib.load(f)["CFBundleExecutable"])

def pids(bundle):
    out = subprocess.run(["pgrep", "-f", "^" + executable(bundle) + "$"], capture_output=True, text=True).stdout
    return [int(p) for p in out.split()]

def quit_app(bundle, deadline=10):
    if not pids(bundle):
        return
    # Quit as the menu does, so the app saves its windows. A terminal still
    # starting its shell can make it ask first; then it is terminated.
    try:
        subprocess.run(["osascript", "-e", f'tell application "{bundle}" to quit'], capture_output=True, timeout=deadline)
    except subprocess.TimeoutExpired:
        pass
    end = time.time() + deadline
    while pids(bundle) and time.time() < end:
        time.sleep(0.1)
    for signal in ("-TERM", "-KILL"):
        if not pids(bundle):
            return
        print(f"{bundle} did not quit; sending {signal[1:]}", file=sys.stderr)
        subprocess.run(["kill", signal] + [str(p) for p in pids(bundle)])
        time.sleep(2)

def launch(bundle, report):
    """Launches the bundle once and returns each milestone in ms from `open`."""
    if cold:
        subprocess.run(["sudo", "purge"], check=True)
        time.sleep(1)
    start = time.time()
    subprocess.run(["open", "-n", "--env", f"KIT_LAUNCH_REPORT={report}", bundle], check=True)
    end = start + timeout
    while not os.path.exists(report) and time.time() < end:
        time.sleep(0.02)
    if not os.path.exists(report):
        quit_app(bundle)
        sys.exit(f"{bundle}: no launch report within {timeout:.0f}s")
    time.sleep(0.05)
    with open(report) as f:
        data = json.load(f)
    launch_services = (data["processStart"] - start) * 1000
    times = {"processStart": launch_services}
    for name, ms in data["milestonesMs"].items():
        times[name] = launch_services + ms
    for name, ms in data.get("cpuMs", {}).items():
        times["cpu:" + name] = ms
    for name, ms in data.get("mainThreadCPUMs", {}).items():
        times["main-cpu:" + name] = ms
    if "longestPassAfterInteractiveMs" in data:
        times["longestPass"] = data["longestPassAfterInteractiveMs"]
    # Let the launch's own work finish before quitting, and the quit's
    # before the next launch, so launches don't overlap.
    time.sleep(1)
    quit_app(bundle)
    time.sleep(2)
    return times

def pct(values, p):
    values = sorted(values)
    k = (len(values) - 1) * p
    lo = int(k)
    hi = min(lo + 1, len(values) - 1)
    return values[lo] + (values[hi] - values[lo]) * (k - lo)

def stats(values):
    return {"min": min(values), "median": statistics.median(values), "p90": pct(values, 0.9), "n": len(values)}

for bundle in filter(None, [app, floor_app, baseline]):
    if pids(bundle):
        sys.exit(f"{bundle} is already running; quit it first")

print(f"bundle {app}\nhome   {home}\nruns   {runs} ({'cold: sudo purge before each' if cold else 'warm'})"
      + (f", each after a launch of {floor_app}" if floor_app else "")
      + (f", each after a launch of {baseline}" if baseline else ""), file=sys.stderr)
results, floors, baselines = [], [], []
report_dir = tempfile.mkdtemp(prefix="kit-launch-")
for run in range(runs):
    if floor_app:
        floors.append(launch(floor_app, os.path.join(report_dir, f"floor{run}.json")))
    if baseline:
        restore_state(baseline_id)
        baselines.append(launch(baseline, os.path.join(report_dir, f"baseline{run}.json")))
    restore_state(bundle_id)
    times = launch(app, os.path.join(report_dir, f"run{run}.json"))
    results.append(times)
    nan = float("nan")
    line = (f"run {run + 1}: interactive {times.get('interactive', nan):.0f} ms, "
            f"firstContentFrame {times.get('firstContentFrame', nan):.0f} ms")
    if floor_app:
        line += f" (floor {floors[-1].get('interactive', nan):.0f} ms)"
    if baseline:
        line += (f" (baseline {baselines[-1].get('interactive', nan):.0f}, "
                 f"{baselines[-1].get('firstContentFrame', nan):.0f} ms)")
    print(line, file=sys.stderr)

summary = {}
header = f"\n{'milestone (ms from open)':<26}{'min':>8}{'median':>8}{'p90':>8}{'n':>4}"
print(header + (f"{'base med':>10}{'Δ med':>8}" if baseline else ""))
for name in order:
    values = [r[name] for r in results if name in r]
    if values:
        summary[name] = s = stats(values)
        line = f"{name:<26}{s['min']:>8.0f}{s['median']:>8.0f}{s['p90']:>8.0f}{s['n']:>4}"
        if baseline:
            pairs = [(r[name], b[name]) for r, b in zip(results, baselines) if name in r and name in b]
            if pairs:
                line += f"{statistics.median([b for _, b in pairs]):>10.0f}{statistics.median([a - b for a, b in pairs]):>+8.0f}"
        print(line)

main_cpu = [("main thread to interactive", "main-cpu:interactive"),
            ("main thread to first frame", "cpu:mainThread"), ("process to first frame", "cpu:process")]
print(f"\n{'CPU time (ms)':<34}{'min':>8}{'median':>8}{'p90':>8}" + (f"{'base med':>10}{'Δ med':>8}" if baseline else ""))
for label, name in main_cpu:
    values = [r[name] for r in results if name in r]
    if values:
        summary[name] = s = stats(values)
        line = f"{label:<34}{s['min']:>8.0f}{s['median']:>8.0f}{s['p90']:>8.0f}"
        base = [b[name] for b in baselines if name in b]
        if base:
            line += f"{statistics.median(base):>10.0f}{s['median'] - statistics.median(base):>+8.0f}"
        print(line)
floor_cpu = [f["main-cpu:interactive"] for f in floors if "main-cpu:interactive" in f]
if floor_cpu:
    print(f"{'empty app, main thread':<34}{min(floor_cpu):>8.0f}{statistics.median(floor_cpu):>8.0f}{pct(floor_cpu, 0.9):>8.0f}")

def phase(runs, a, b):
    return [r[b] - (r[a] if a else 0) for r in runs if b in r and (a is None or a in r)]

print(f"\n{'phase (ms)':<34}{'min':>8}{'median':>8}{'p90':>8}" + (f"{'base med':>10}{'Δ med':>8}" if baseline else ""))
for label, a, b in phases:
    values = phase(results, a, b)
    if values:
        line = f"{label:<34}{min(values):>8.0f}{statistics.median(values):>8.0f}{pct(values, 0.9):>8.0f}"
        base = phase(baselines, a, b)
        if base:
            line += f"{statistics.median(base):>10.0f}{statistics.median(values) - statistics.median(base):>+8.0f}"
        print(line)

busy = [r["longestPass"] for r in results if "longestPass" in r]
if busy:
    summary["longestPass"] = s = stats(busy)
    line = f"\n{'longest pass, interactive → frame':<34}{s['min']:>8.0f}{s['median']:>8.0f}{s['p90']:>8.0f}"
    base = [b["longestPass"] for b in baselines if "longestPass" in b]
    if base:
        line += f"{statistics.median(base):>10.0f}{s['median'] - statistics.median(base):>+8.0f}"
    print(line)

floor_summary = None
if floors:
    # The empty app is interactive and shows its content in the same frame.
    floor_values = [r["interactive"] for r in floors]
    floor_summary = stats(floor_values)
    s = floor_summary
    print(f"\n{'empty SwiftUI app (floor)':<34}{s['min']:>8.0f}{s['median']:>8.0f}{s['p90']:>8.0f}")
    for name in ("interactive", "firstContentFrame"):
        over = [r[name] - f["interactive"] for r, f in zip(results, floors) if name in r]
        if over:
            print(f"{name + ' minus floor, per run':<34}{min(over):>8.0f}{statistics.median(over):>8.0f}{pct(over, 0.9):>8.0f}")
if json_out:
    with open(json_out, "w") as f:
        json.dump({"bundle": app, "cold": cold, "runs": results, "summary": summary,
                   "floorRuns": floors, "floor": floor_summary,
                   "baseline": baseline or None, "baselineRuns": baselines}, f, indent=2)
PY
