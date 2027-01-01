# Helpers shared by the iOS UI flow scripts.
#
#   . "$script_dir/lib/flow.sh"
#   flow_init
#   flow_require_home
#   simulator=$(flow_simulator "${2:-}")
#   flow_run pairing env TEST_RUNNER_KIT_PAIRING_LINK="$link" xcodebuild ...
#   flow_finish
#
# `flow_run` never lets `set -e` end the run early: it records each label's
# exit code, prints a `RESULT <label> <code>` line, and `flow_finish` exits
# non-zero if any of them failed. A script that runs several flows therefore
# cannot report success because its last one passed.
#
# POSIX sh, like the scripts that source it.

FLOW_PIDS=""
FLOW_STATUS=0

flow_init() {
  trap 'flow_exit' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# Registers a process this script started (a fixture model, say) so it is
# stopped however the script ends. Never register a server the caller runs.
flow_track() {
  FLOW_PIDS="$FLOW_PIDS $1"
}

flow_cleanup() {
  for _pid in $FLOW_PIDS; do
    kill "$_pid" 2>/dev/null || true
    wait "$_pid" 2>/dev/null || true
  done
}

# Keeps the script's own exit status through cleanup.
flow_exit() {
  _status=$?
  flow_cleanup
  exit "$_status"
}

flow_require_home() {
  : "${KIT_HOME:?Set KIT_HOME to an isolated Kit home whose server is running}"
  case "$KIT_HOME" in
    "$HOME/.kit" | "$HOME/.kit/") echo "Refusing the default Kit home; use an isolated one." >&2; exit 1 ;;
  esac
}

flow_header() {
  _flow_root="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
  . "$_flow_root/scripts/run-evidence.sh"
  run_evidence_header "${1:-iOS UI flow}"
}

# Prints the simulator UDID to stdout, and what was chosen to stderr.
flow_simulator() {
  _requested=${1:-}
  if [ -n "$_requested" ]; then
    _simulator=$_requested
  else
    _simulator=$(xcrun simctl list devices booted | sed -n 's/.*(\([0-9A-F-]\{36\}\)) (Booted).*/\1/p' | head -n 1)
  fi
  if [ -z "$_simulator" ]; then
    echo "Boot a simulator or pass its UDID." >&2
    exit 1
  fi
  _booted=$(xcrun simctl list devices booted | grep -c '(Booted)' || true)
  if [ "${_booted:-0}" -gt 1 ]; then
    echo "warning: $_booted simulators are booted; this flow shares the Mac's memory with them" >&2
  fi
  echo "simulator: $_simulator ($(xcrun simctl list devices | sed -n "s/^ *\(.*\) ($_simulator).*/\1/p" | head -n 1))" >&2
  printf '%s\n' "$_simulator"
}

flow_run() {
  _label=$1
  shift
  # A result bundle is checked after the run: xcodebuild reports success when
  # -only-testing selects nothing, which has looked green twice.
  _bundle=""
  _previous=""
  for _argument in "$@"; do
    if [ "$_previous" = "-resultBundlePath" ]; then _bundle=$_argument; fi
    _previous=$_argument
  done
  echo "--- $_label"
  if "$@"; then
    _code=0
  else
    _code=$?
  fi
  if [ -n "$_bundle" ] && [ "$_code" -eq 0 ]; then
    _count=$(xcrun xcresulttool get test-results summary --path "$_bundle" 2>/dev/null |
      python3 -c 'import json, sys; print(json.load(sys.stdin)["totalTestCount"])' 2>/dev/null) || _count=unknown
    echo "SELECTED $_count"
    if [ "$_count" = 0 ]; then
      echo "flow_run: $_label selected no tests; check its -only-testing selectors" >&2
      _code=1
    fi
  fi
  echo "RESULT $_label $_code"
  # Keep the first failing code, so a single failing flow still exits with
  # xcodebuild's own code (65 for test failures, say).
  if [ "$_code" -ne 0 ] && [ "$FLOW_STATUS" -eq 0 ]; then FLOW_STATUS=$_code; fi
  return 0
}

flow_finish() {
  exit "$FLOW_STATUS"
}
