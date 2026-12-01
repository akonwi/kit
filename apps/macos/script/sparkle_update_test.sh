#!/usr/bin/env bash
# Tests a Sparkle update end to end on this Mac, publishing nothing.
#
# Builds Kit Dev once under the throwaway identity com.akonwi.kit.dev.sparkletest,
# bound to the channel sparkle-update-test (its own Kit home and launchd
# label), with a test feed on 127.0.0.1. v2 is a copy with a higher version
# and build, re-signed. A temporary EdDSA key signs v2's archive and the feed;
# it never leaves the work folder and is never printed. Then it:
#
#   1. launches v1 from the work folder; it starts the channel's Kit Server,
#      finds v2, downloads it, and waits to install it on quit;
#   2. quits v1, so Sparkle replaces it with v2;
#   3. checks the replaced app: v2's version, a valid signature, and
#      Contents/Helpers/Server.kit intact and identical to v2's;
#   4. launches v2 and checks its Kit Server still runs from the home's
#      installed versions;
#   5. puts v1 back and launches it with KIT_SPARKLE_TEST_RELAUNCH=1, which
#      runs Relaunch to update as soon as v2 is ready, and checks that v2
#      replaced it and opened;
#   6. serves a tampered feed and checks that it's refused.
#
# It always stops the channel's server and removes the home, the work folder,
# and the test identity's preferences, caches and saved state.
#
#   sparkle_update_test.sh [--keep]   --keep leaves the work folder
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
keep=0
[[ "${1:-}" == --keep ]] && keep=1

id=com.akonwi.kit.dev.sparkletest
channel=sparkle-update-test
home="$HOME/.local/state/kit/$channel/home"
port=8768
feed="http://127.0.0.1:$port/appcast.xml"
# The test never reads or changes another Kit home. Channel-bound builds read
# KIT_DEV_HOME and ignore KIT_HOME, which agent shells inherit from the
# production server; it's dropped anyway so nothing here can use it.
unset KIT_HOME
export KIT_DEV_HOME="$home"
[[ ! -e "$home" ]] || { echo "$home exists; remove it (after kit server stop) first" >&2; exit 2; }
if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then echo "port $port is in use" >&2; exit 2; fi

# The real path: an app Sparkle relaunches runs from it, not from /tmp.
work="$(cd "$(mktemp -d /tmp/kit-sparkle-update.XXXXXX)" && pwd -P)"
server_pid=""
cleanup() {
  [[ -n "$server_pid" ]] && kill "$server_pid" 2>/dev/null || true
  pkill -f "^$work/.*/Contents/MacOS/Kit\$" 2>/dev/null || true
  local kit="$work/app/Kit Sparkle Test.app/Contents/Helpers/Server.kit/Contents/MacOS/kit"
  if [[ -d "$home" && -x "$kit" ]]; then KIT_DEV_HOME="$home" "$kit" server stop >/dev/null 2>&1 || true; fi
  rm -rf "$home"
  rmdir "$(dirname "$home")" 2>/dev/null || true
  defaults delete "$id" >/dev/null 2>&1 || true
  rm -rf "$HOME/Library/Caches/$id" "$HOME/Library/Saved Application State/$id.savedState" \
    "$HOME/Library/HTTPStorages/$id" "$HOME/Library/WebKit/$id"
  if [[ "$keep" == 1 ]]; then echo "kept $work" >&2; else rm -rf "$work"; fi
}
trap cleanup EXIT

fail=0
expect() { # what expected actual
  if [[ "$2" == "$3" ]]; then echo "ok    $1: $3"; else echo "FAIL  $1: $3, expected $2"; fail=1; fi
}

# A throwaway Ed25519 key, written only into the work folder.
mkdir -m 700 "$work/key"
cat > "$work/key/keygen.swift" <<'SWIFT'
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
let dir = CommandLine.arguments[1]
FileManager.default.createFile(atPath: dir + "/ed.key", contents: Data(key.rawRepresentation.base64EncodedString().utf8),
                               attributes: [.posixPermissions: 0o600])
try! key.publicKey.rawRepresentation.base64EncodedString().write(toFile: dir + "/ed.pub", atomically: true, encoding: .utf8)
SWIFT
swift "$work/key/keygen.swift" "$work/key"
public_key="$(cat "$work/key/ed.pub")"

echo "Building v1…" >&2
v1="$work/app/Kit Sparkle Test.app"
mkdir -p "$work/app" "$work/v2" "$work/feed"
KIT_MACOS_APP_BUNDLE="$v1" KIT_MACOS_BUNDLE_ID="$id" KIT_MACOS_CHANNEL="$channel" \
  KIT_MACOS_APP_VERSION=0.0.1 KIT_MACOS_APP_BUILD=1 \
  KIT_MACOS_SPARKLE_FEED="$feed" KIT_MACOS_SPARKLE_PUBLIC_KEY="$public_key" \
  "$APP_ROOT/script/build_and_run.sh" --build >"$work/build.log" 2>&1 || { tail -20 "$work/build.log" >&2; exit 1; }

# A copy of v1 to put back for the relaunch run.
ditto "$v1" "$work/v1-pristine.app"
# v2: the same build with a higher version and build number.
v2="$work/v2/Kit Sparkle Test.app"
ditto "$v1" "$v2"
plutil -replace CFBundleShortVersionString -string 0.0.2 "$v2/Contents/Info.plist"
plutil -replace CFBundleVersion -string 2 "$v2/Contents/Info.plist"
codesign --force --sign - "$v2"
codesign --verify --deep --strict "$v2"
ditto -c -k --keepParent "$v2" "$work/feed/Kit-2.zip"

sign_update="$APP_ROOT/.build/xcode/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
[[ -x "$sign_update" ]] || { echo "sign_update isn't in the resolved Sparkle package" >&2; exit 1; }
signature="$("$sign_update" --ed-key-file "$work/key/ed.key" -p "$work/feed/Kit-2.zip")"
cat > "$work/feed/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Kit</title>
    <item>
      <title>Kit 0.0.2</title>
      <sparkle:version>2</sparkle:version>
      <sparkle:shortVersionString>0.0.2</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <enclosure url="http://127.0.0.1:$port/Kit-2.zip" length="$(stat -f %z "$work/feed/Kit-2.zip")" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
"$sign_update" --ed-key-file "$work/key/ed.key" "$work/feed/appcast.xml" >/dev/null
"$sign_update" --verify --ed-key-file "$work/key/ed.key" "$work/feed/appcast.xml" >/dev/null

(cd "$work/feed" && exec python3 -m http.server "$port" --bind 127.0.0.1 >"$work/http.log" 2>&1) &
server_pid=$!
sleep 1

launch() { # app log [VAR=value…]
  local app=$1 log=$2
  shift 2
  local extra=()
  for assignment in "$@"; do extra+=(--env "$assignment"); done
  # Sparkle checks at launch only when its interval has passed since the
  # last check, so each run forgets it.
  defaults delete "$id" SULastCheckTime >/dev/null 2>&1 || true
  open -n -g -a "$app" --env KIT_DEV_HOME="$home" "${extra[@]}" --stdout "$log" --stderr "$log"
}
quit() { # app
  osascript -e "tell application id \"$id\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 60); do pgrep -f "^$1/Contents/MacOS/Kit\$" >/dev/null || return 0; sleep 0.5; done
  echo "the app didn't quit" >&2
  return 1
}
wait_for() { # file pattern seconds
  for _ in $(seq 1 "$3"); do grep -q "$2" "$1" 2>/dev/null && return 0; sleep 1; done
  return 1
}

echo "Launching v1…" >&2
launch "$v1" "$work/run1.log"
if ! wait_for "$work/run1.log" "installs on quit" 90; then
  echo "FAIL  v1 didn't get the update ready: $(grep 'Kit update' "$work/run1.log" | tail -3)"
  fail=1
fi
# The included Kit Server is installed and running in the channel's home.
for _ in $(seq 1 60); do [[ -L "$home/server/Current" ]] && break; sleep 1; done
expect "v1 installed its Kit Server" yes "$([[ -L "$home/server/Current" ]] && echo yes || echo no)"
quit "$v1"
# Sparkle's installer replaces the app after it exits.
for _ in $(seq 1 60); do
  [[ "$(plutil -extract CFBundleVersion raw "$v1/Contents/Info.plist" 2>/dev/null)" == 2 ]] && break
  sleep 1
done
expect "after quit, build" 2 "$(plutil -extract CFBundleVersion raw "$v1/Contents/Info.plist" 2>/dev/null)"
expect "app signature" valid "$(codesign --verify --deep --strict "$v1" 2>/dev/null && echo valid || echo invalid)"
expect "Server.kit signature" valid "$(codesign --verify --strict "$v1/Contents/Helpers/Server.kit" 2>/dev/null && echo valid || echo invalid)"
expect "Server.kit unchanged" same "$(diff -r "$v1/Contents/Helpers/Server.kit" "$v2/Contents/Helpers/Server.kit" >/dev/null && echo same || echo different)"
expect "quarantine" none "$(xattr -p com.apple.quarantine "$v1" 2>/dev/null || echo none)"

echo "Launching v2…" >&2
launch "$v1" "$work/run2.log"
wait_for "$work/run2.log" "cycle finished" 60 || true
status="$(KIT_DEV_HOME="$home" "$v1/Contents/Helpers/Server.kit/Contents/MacOS/kit" server status --json 2>/dev/null || true)"
pid="$(sed -n 's/.*"pid": *\([0-9]*\).*/\1/p' <<<"$status")"
running="$( [[ -n "$pid" ]] && ps -o comm= -p "$pid" || true)"
expect "Kit Server runs from the home's installed versions" yes "$([[ "$running" == "$home/server/Versions/"* ]] && echo yes || echo "no ($running)")"
expect "v2 found no newer update" yes \
  "$(grep 'Kit update: cycle finished' "$work/run2.log" | grep -q 'Code=1001' && ! grep -q 'Kit update: found' "$work/run2.log" &&
     echo yes || echo no)"
quit "$v1"

echo "Relaunching v1 to update…" >&2
rm -rf "$v1"
ditto "$work/v1-pristine.app" "$v1"
launch "$v1" "$work/run-relaunch.log" KIT_SPARKLE_TEST_RELAUNCH=1
for _ in $(seq 1 90); do
  [[ "$(plutil -extract CFBundleVersion raw "$v1/Contents/Info.plist" 2>/dev/null)" == 2 ]] &&
    pgrep -f "^$v1/Contents/MacOS/Kit\$" >/dev/null && break
  sleep 1
done
expect "Relaunch to update installed build" 2 "$(plutil -extract CFBundleVersion raw "$v1/Contents/Info.plist" 2>/dev/null)"
expect "the updated app opened again" yes "$(pgrep -f "^$v1/Contents/MacOS/Kit\$" >/dev/null && echo yes || echo no)"
expect "Server.kit after relaunch" valid "$(codesign --verify --strict "$v1/Contents/Helpers/Server.kit" 2>/dev/null && echo valid || echo invalid)"
quit "$v1"

# A feed changed after signing is refused.
sed -i '' 's/<title>Kit<\/title>/<title>Kit (changed)<\/title>/' "$work/feed/appcast.xml"
plutil -replace CFBundleVersion -string 1 "$v1/Contents/Info.plist" 2>/dev/null || true
codesign --force --sign - "$v1"
requests="$(grep -c 'GET /appcast.xml' "$work/http.log" || true)"
launch "$v1" "$work/run3.log"
wait_for "$work/run3.log" "cycle finished" 60 || true
expect "v1 read the tampered feed" yes \
  "$([[ "$(grep -c 'GET /appcast.xml' "$work/http.log" || true)" -gt "$requests" ]] && echo yes || echo no)"
# Sparkle's own refusal: the feed's EdDSA signature doesn't match
# (SUSparkleErrorDomain 1000, with 3002 beneath it).
expect "tampered feed refused" yes \
  "$(grep 'Kit update: cycle finished' "$work/run3.log" | grep -q 'Code=3002 "EdDSA signature does not match' &&
     ! grep -q 'Kit update: found' "$work/run3.log" && echo yes || echo no)"
quit "$v1"

exit "$fail"
