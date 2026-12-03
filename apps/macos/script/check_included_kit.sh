#!/usr/bin/env bash
# Check the Kit Server an app bundle includes (ADR 0076):
#   check_included_kit.sh APP EXPECTED_VERSION_LINE [PROTOCOL]
# It must hold only its kit, report EXPECTED_VERSION_LINE, such as
# "kit 0.68.0 (<commit>)", and answer `kit server --help`. With PROTOCOL, it
# also runs a server in the foreground in a temporary Kit home and checks the
# session protocol it reports. Nothing touches ~/.kit or launchd.
#
# A release kit inside a bundle installs that bundle into its Kit home first,
# which only Kit's Developer ID signature passes. So until package_app.sh
# signs it, an ad hoc signed release Server.kit is checked by running a copy
# of the same kit outside the bundle; a signed one runs in place.
set -euo pipefail
[[ $# -eq 2 || $# -eq 3 ]] || { echo "usage: $0 APP EXPECTED_VERSION_LINE [PROTOCOL]" >&2; exit 2; }
app="$1" expected="$2" protocol="${3:-}"
server="$app/Contents/Helpers/Server.kit"
kit="$server/Contents/MacOS/kit"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$server/Contents/Info.plist")" == com.akonwi.kit.server ]] ||
  { echo "Server.kit isn't Kit Server" >&2; exit 1; }
while IFS= read -r -d '' entry; do
  case "${entry#"$server"/}" in
  # Contents/CodeResources is the notarization ticket stapler adds.
  Contents/Info.plist | Contents/MacOS/kit | Contents/_CodeSignature/CodeResources | Contents/CodeResources) ;;
  *) echo "Unexpected file in Server.kit: ${entry#"$server"/}" >&2; exit 1 ;;
  esac
done < <(find "$server" -type f -print0)
[[ "$(file -b "$kit")" == "Mach-O 64-bit executable arm64" ]] || { echo "Server.kit's kit isn't arm64" >&2; exit 1; }

scratch="$(mktemp -d)"
pid=""
cleanup() {
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  rm -rf "$scratch"
}
trap cleanup EXIT
# A release kit reads KIT_HOME; a kit bound to a channel reads KIT_DEV_HOME
# and ignores KIT_HOME (ADR 0047).
export KIT_HOME="$scratch/home" KIT_DEV_HOME="$scratch/home"
run="$kit"
release_version='^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$'
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$server/Contents/Info.plist")" =~ $release_version &&
      "$(codesign --display --verbose=2 "$server" 2>&1)" == *$'\nSignature=adhoc'* ]]; then
  mkdir "$scratch/unbundled"
  run="$scratch/unbundled/kit"
  cp "$kit" "$run"
  cmp -s "$kit" "$run" || { echo "Couldn't copy Server.kit's kit" >&2; exit 1; }
fi
# Capture the output before taking its first line, so no SIGPIPE ends kit.
output="$("$run" version)"
if [[ "${output%%$'\n'*}" != "$expected" ]]; then
  printf 'Server.kit reports %s; want %s\n' "${output%%$'\n'*}" "$expected" >&2
  exit 1
fi
reported="$(sed -n 's/^home: //p' <<<"$output")"
if [[ -n "$reported" && "$reported" != "$KIT_HOME" ]]; then
  echo "Server.kit's kit ignores its Kit home: $reported" >&2
  exit 1
fi
"$run" server --help >/dev/null

if [[ -n "$protocol" ]]; then
  # The protocol the bundle claims, which installers trust once it verifies
  # (ADR 0079), is the one its server speaks.
  claimed="$(/usr/libexec/PlistBuddy -c 'Print :KitSessionProtocol' "$server/Contents/Info.plist" 2>/dev/null || true)"
  [[ "$claimed" == "$protocol" ]] || { echo "Server.kit claims session protocol ${claimed:-none}; want $protocol" >&2; exit 1; }
  "$run" server run --listen 127.0.0.1:0 >"$scratch/server.log" 2>&1 &
  pid=$!
  status=""
  for _ in $(seq 1 120); do
    if status="$("$run" server status --json 2>/dev/null)"; then break; fi
    kill -0 "$pid" 2>/dev/null || { cat "$scratch/server.log" >&2; echo "Server.kit's server exited" >&2; exit 1; }
    status=""
    sleep 0.5
  done
  [[ -n "$status" ]] || { cat "$scratch/server.log" >&2; echo "Server.kit's server didn't start" >&2; exit 1; }
  spoken="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1])["protocolVersion"])' "$status")"
  [[ "$spoken" == "$protocol" ]] || { echo "Server.kit's server speaks protocol $spoken; want $protocol" >&2; exit 1; }
fi
