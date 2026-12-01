#!/usr/bin/env bash
# Checks the update keys in a built Kit.app's Info.plist (ADR 0078):
#
#   - Kit for Mac's release (com.akonwi.kit, no KitDevHome) reads the real
#     feed over HTTPS with Kit's public key, a signed feed, verification
#     before extraction, automatic checks every two hours and automatic
#     downloads.
#   - A test bundle (com.akonwi.kit.dev.NAME) may read a feed on this Mac
#     with a key of its own, never Kit's.
#   - Every other bundle, Kit Dev and channel builds included, carries no
#     update key at all.
#
#   check_update_keys.sh APP
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$APP_ROOT/script/update_feed.sh"
app="${1:?usage: $0 APP}"
plist="$app/Contents/Info.plist"
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || true; }
fail() { echo "$app: $*" >&2; exit 1; }
id="$(read_key CFBundleIdentifier)"
dev_home="$(read_key KitDevHome)"
feed="$(read_key SUFeedURL)"
key="$(read_key SUPublicEDKey)"
keys=(SUFeedURL SUPublicEDKey SUEnableAutomaticChecks SUAutomaticallyUpdate SUScheduledCheckInterval
  SURequireSignedFeed SUVerifyUpdateBeforeExtraction SUEnableSystemProfiling SUAllowsAutomaticUpdates)
present() { for name in "${keys[@]}"; do [[ -z "$(read_key "$name")" ]] || echo "$name"; done; }
secure() {
  [[ "$(read_key SURequireSignedFeed)" == true && "$(read_key SUVerifyUpdateBeforeExtraction)" == true ]] ||
    fail "a feed must be signed and each update checked before it is unpacked"
  [[ -z "$(read_key SUEnableSystemProfiling)" || "$(read_key SUEnableSystemProfiling)" == false ]] ||
    fail "Sparkle's system profile stays off"
}
if [[ "$id" == com.akonwi.kit && -z "$dev_home" ]]; then
  [[ "$feed" == "$KIT_UPDATE_FEED" ]] || fail "a release reads $KIT_UPDATE_FEED, not '$feed'"
  [[ "$key" == "$KIT_UPDATE_PUBLIC_KEY" ]] || fail "a release trusts Kit's update key, not '$key'"
  secure
  [[ "$(read_key SUEnableAutomaticChecks)" == true && "$(read_key SUAutomaticallyUpdate)" == true &&
     "$(read_key SUScheduledCheckInterval)" == 7200 ]] ||
    fail "a release checks every two hours and downloads updates on its own"
elif [[ "$id" =~ ^com\.akonwi\.kit\.dev\.[A-Za-z0-9-]+$ && -n "$feed" ]]; then
  [[ "$feed" =~ ^http://(127\.0\.0\.1|localhost):[0-9]+/ ]] || fail "a test bundle reads a feed on this Mac, not '$feed'"
  [[ -n "$key" && "$key" != "$KIT_UPDATE_PUBLIC_KEY" ]] || fail "a test bundle trusts a test key, never Kit's"
  secure
else
  extra="$(present)"
  [[ -z "$extra" ]] || fail "this build never updates itself, but carries: $(echo $extra)"
fi
