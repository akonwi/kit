#!/usr/bin/env bash
# Check that Gatekeeper accepts a notarized Kit Server, and a copy of it that
# carries a quarantine flag, as a downloaded or installed copy might, and that
# the quarantined copy still runs (ADR 0076, ADR 0079).
#
#   check_server_gatekeeper.sh BUNDLE EXPECTED_VERSION_LINE
#
# EXPECTED_VERSION_LINE is the first line `kit version` prints, such as
# "kit 0.70.0 (<commit>)". The copy runs in a temporary Kit home.
set -euo pipefail

[[ $# -eq 2 ]] || { echo "usage: $0 BUNDLE EXPECTED_VERSION_LINE" >&2; exit 2; }
server="$1" expected="$2"
[[ -d "$server/Contents" ]] || { echo "No bundle at $server" >&2; exit 2; }
spctl --assess --type execute --verbose=2 "$server"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
quarantined="$scratch/Kit Server.app"
ditto "$server" "$quarantined"
xattr -w com.apple.quarantine "0081;$(printf '%x' "$(date +%s)");Kit;" "$quarantined"
spctl --assess --type execute --verbose=2 "$quarantined"
version_output="$(KIT_HOME="$scratch/home" "$quarantined/Contents/MacOS/kit" version)"
[[ "${version_output%%$'\n'*}" == "$expected" ]] || {
  echo "The quarantined Kit Server reports ${version_output%%$'\n'*}" >&2
  exit 1
}
KIT_HOME="$scratch/home" "$quarantined/Contents/MacOS/kit" server --help >/dev/null
