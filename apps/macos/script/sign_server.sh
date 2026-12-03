#!/usr/bin/env bash
# Sign a Kit Server bundle with Kit's Developer ID (ADR 0076, ADR 0079): the
# hardened runtime, a secure timestamp and Kit Server's entitlements, which
# programs its sessions run ask for privacy access under. Never uses --deep.
#
#   sign_server.sh BUNDLE IDENTITY   sign, then check
#   sign_server.sh --check BUNDLE    only check a bundle signed before
#
# IDENTITY is the Developer ID Application identity in the keychain. The
# check is Kit Server's Developer ID requirement (serverbundle's
# DeveloperIDRequirement), the hardened runtime, a secure timestamp, and
# exactly the entitlements in Server.entitlements.
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
expected_team='M7B73F53MK'
requirement="anchor apple generic and identifier \"com.akonwi.kit.server\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$expected_team\""

usage() { echo "usage: $0 BUNDLE IDENTITY | --check BUNDLE" >&2; exit 2; }
[[ $# -eq 2 ]] || usage
if [[ "$1" == --check ]]; then
  server="$2" identity=""
else
  server="$1" identity="$2"
  [[ "$identity" == "Developer ID Application:"*"($expected_team)" ]] || { echo "A Developer ID Application identity of team $expected_team is required" >&2; exit 2; }
fi
[[ -d "$server/Contents" ]] || { echo "No bundle at $server" >&2; exit 2; }

if [[ -n "$identity" ]]; then
  codesign --force --options runtime --timestamp --entitlements "$APP_ROOT/Server.entitlements" --sign "$identity" "$server"
fi
codesign --verify --strict --verbose=2 -R="$requirement" "$server"
signature="$(codesign --display --verbose=4 "$server" 2>&1)"
[[ "$signature" == *"Identifier=com.akonwi.kit.server"* && "$signature" == *"TeamIdentifier=$expected_team"* &&
   "$signature" == *"flags=0x10000(runtime)"* && "$signature" == *"Timestamp="* ]] || {
  echo "Unexpected Kit Server identifier, team, hardened runtime, or secure timestamp" >&2
  exit 1
}
if [[ -n "$identity" && "$signature" != *"Authority=$identity"* ]]; then
  echo "Kit Server isn't signed by $identity" >&2
  exit 1
fi
# Exactly Kit Server's entitlements: none missing, none added.
codesign --display --entitlements - --xml "$server" 2>/dev/null |
  python3 -c '
import plistlib, sys
signed = plistlib.loads(sys.stdin.buffer.read() or plistlib.dumps({}))
expected = plistlib.load(open(sys.argv[1], "rb"))
if signed != expected:
    missing = sorted(set(expected) - set(signed))
    extra = sorted(set(signed) - set(expected))
    sys.exit(f"Kit Server has other entitlements than Server.entitlements; missing {missing}, extra {extra}")
' "$APP_ROOT/Server.entitlements"
