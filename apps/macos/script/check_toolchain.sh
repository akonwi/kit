#!/usr/bin/env bash
# Reports the Xcode in use and compares it with .xcode-version, the version
# the macOS CI tests with (macos.yml sets DEVELOPER_DIR to it).
#
#   check_toolchain.sh            print and warn on a mismatch (exit 0)
#   check_toolchain.sh --require  exit 1 on a mismatch (CI)
#
# A local Xcode newer than the pin is not wrong by itself, but its test host
# differs from the one Kit.app gets, so its suite results do not describe CI's.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
require=0
case "${1:-}" in
  "") ;;
  --require) require=1 ;;
  *) echo "usage: $0 [--require]" >&2; exit 2 ;;
esac

pin_file="$root/.xcode-version"
[[ -f "$pin_file" ]] || { echo "check_toolchain: no $pin_file" >&2; exit 2; }
pinned="$(tr -d '[:space:]' < "$pin_file")"
active="$(xcodebuild -version 2>/dev/null | sed -n 's/^Xcode //p' | head -n 1)" || true
[[ -n "$active" ]] || { echo "check_toolchain: xcodebuild is not available" >&2; exit 2; }

echo "xcode: $active (${DEVELOPER_DIR:-$(xcode-select -p)})"
echo "pinned: $pinned (.xcode-version, what CI tests with)"

if [[ "$active" == "$pinned" ]]; then
  exit 0
fi

cat >&2 <<EOF
warning: Xcode $active is in use, but CI tests with Xcode $pinned.
A different test host can fail or pass suites CI does not, so compare with
care (see apps/macos/README.md).
EOF
if (( require )); then exit 1; fi
exit 0
