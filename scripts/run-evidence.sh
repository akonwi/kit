# Runs evidence header
#
# Prints what a later reader needs to interpret a test run: which source,
# toolchain and machine it ran on. POSIX sh, so both the macOS (bash) and iOS
# (sh) scripts can source it.
#
#   . scripts/run-evidence.sh
#   run_evidence_header "Kit macOS tests"
#
# Every command is guarded: a missing tool prints nothing rather than ending
# the caller's run.

run_evidence_header() {
  _title=${1:-run}
  echo "== $_title $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "host: $(uname -srm)"
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    _dirty=""
    if ! git diff --quiet >/dev/null 2>&1; then _dirty=" (dirty)"; fi
    echo "source: $(git rev-parse HEAD 2>/dev/null)$_dirty"
  fi
  if command -v xcodebuild >/dev/null 2>&1; then
    echo "xcode: $(xcodebuild -version 2>/dev/null | tr '\n' ' ')"
    echo "developer_dir: ${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || echo unknown)}"
  fi
  if command -v swift >/dev/null 2>&1; then
    echo "swift: $(swift --version 2>/dev/null | head -n 1)"
  fi
  if command -v sysctl >/dev/null 2>&1; then
    echo "loadavg: $(sysctl -n vm.loadavg 2>/dev/null)"
    echo "memory: $(sysctl -n hw.memsize 2>/dev/null) bytes, swap: $(sysctl -n vm.swapusage 2>/dev/null)"
  fi
  if command -v memory_pressure >/dev/null 2>&1; then
    echo "pressure: $(memory_pressure 2>/dev/null | tail -n 1)"
  fi
  if command -v xcrun >/dev/null 2>&1; then
    echo "booted simulators: $(xcrun simctl list devices booted 2>/dev/null | grep -c '(Booted)' || true)"
  fi
}
