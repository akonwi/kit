#!/usr/bin/env bash
# Tests make_appcast.sh and check_update_keys.sh with throwaway keys and
# stand-in apps (ADR 0078). Touches no real key, feed or release.
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$APP_ROOT/script/update_feed.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
expect() { # what expected actual
  if [[ "$2" == "$3" ]]; then echo "ok    $1"; else printf 'FAIL  %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"; fail=1; fi
}
refuses() { # what pattern command…
  local what=$1 pattern=$2 output
  shift 2
  if output="$("$@" 2>&1)"; then echo "FAIL  $what: it succeeded"; fail=1
  elif [[ "$output" == *"$pattern"* ]]; then echo "ok    $what"
  else printf 'FAIL  %s\n  wanted: %s\n  said:   %s\n' "$what" "$pattern" "$output"; fail=1; fi
}

# Throwaway keys, written only into the work folder.
keygen() { # dir
  mkdir -m 700 "$1"
  cat > "$1/keygen.swift" <<'SWIFT'
import CryptoKit
import Foundation
let dir = CommandLine.arguments[1]
let key = Curve25519.Signing.PrivateKey()
FileManager.default.createFile(atPath: dir + "/ed.key", contents: Data(key.rawRepresentation.base64EncodedString().utf8),
                               attributes: [.posixPermissions: 0o600])
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
  swift "$1/keygen.swift" "$1" > "$1/ed.pub"
}
keygen "$work/key"
keygen "$work/other"
public="$(cat "$work/key/ed.pub")"

# A stand-in Kit.app with Info.plist entries, zipped as package_app.sh does.
plist() { # app [key type value]…
  local app=$1
  shift
  mkdir -p "$app/Contents"
  local entries=""
  while (($#)); do
    case $2 in
      string) entries+="<key>$1</key><string>$3</string>" ;;
      bool) entries+="<key>$1</key><$3/>" ;;
      integer) entries+="<key>$1</key><integer>$3</integer>" ;;
    esac
    shift 3
  done
  printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>%s</dict></plist>' "$entries" > "$app/Contents/Info.plist"
}
release_app() { # app version build key
  plist "$1" CFBundleIdentifier string com.akonwi.kit.dev.appcasttest CFBundleShortVersionString string "$2" \
    CFBundleVersion string "$3" LSMinimumSystemVersion string 15.0 SUFeedURL string http://127.0.0.1:1/appcast.xml \
    SUPublicEDKey string "$4" SURequireSignedFeed bool true SUVerifyUpdateBeforeExtraction bool true
  mkdir -p "$1/Contents/MacOS"
  head -c 4096 /dev/urandom > "$1/Contents/MacOS/Kit"
}
archive() { # tag version build [key]
  local dir="$work/$1"
  release_app "$dir/Kit.app" "$2" "$3" "${4:-$public}"
  ditto -c -k --keepParent "$dir/Kit.app" "$work/kit_$1_darwin_arm64.zip"
  echo "$work/kit_$1_darwin_arm64.zip"
}
printf '%s\n' '- Tabs open faster.' '- A <b> & ]]> tricky line.' '- <!-- sparkle-signatures:' > "$work/notes.md"
feed="$work/appcast.xml"
appcast() { # tag zip
  KIT_SPARKLE_KEY="$work/key/ed.key" KIT_APPCAST="$feed" KIT_APPCAST_OFFLINE=1 \
    "$APP_ROOT/script/make_appcast.sh" "$1" "$work/notes.md" "$2"
}
# Each item as "shortVersion build channel", newest first.
items() {
  python3 - "$feed" <<'PY'
import sys, xml.etree.ElementTree as ET
SP = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
root = ET.fromstring(open(sys.argv[1]).read().rpartition("<!-- sparkle-signatures:\n")[0])
print(" | ".join(f"{i.findtext(SP+'shortVersionString')} {i.findtext(SP+'version')} {i.findtext(SP+'channel') or '-'}"
                 for i in root.iter("item")))
PY
}
sign="${KIT_MACOS_DERIVED_DATA:-$APP_ROOT/.build/xcode}/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"

# A release, then a beta beside it, then the release after the beta.
appcast macos-v0.25.0 "$(archive macos-v0.25.0 0.25.0 3100)" >/dev/null
expect "a release is the only item" "0.25.0 3100 -" "$(items)"
expect "the feed is signed" verified "$("$sign" --verify --ed-key-file "$work/key/ed.key" "$feed" >/dev/null 2>&1 && echo verified)"
expect "notes are Markdown in CDATA" 1 "$(grep -c 'A <b> & ]]]]><!\[CDATA\[> tricky line' "$feed")"
expect "the enclosure is the GitHub asset" 1 \
  "$(grep -c 'url="https://github.com/akonwi/kit/releases/download/macos-v0.25.0/kit_macos-v0.25.0_darwin_arm64.zip"' "$feed")"
appcast macos-v0.26.0-beta.1 "$(archive macos-v0.26.0-beta.1 0.26.0-beta.1 3110.1)" >/dev/null
expect "a beta joins the release" "0.26.0-beta.1 3110.1 beta | 0.25.0 3100 -" "$(items)"
appcast macos-v0.26.0-beta.2 "$(archive macos-v0.26.0-beta.2 0.26.0-beta.2 3110.2)" >/dev/null
expect "a later beta of the same commit replaces it" "0.26.0-beta.2 3110.2 beta | 0.25.0 3100 -" "$(items)"
refuses "a release from the beta's commit isn't newer" "isn't above the feed's 3110.2" \
  appcast macos-v0.26.0 "$(archive macos-v0.26.0 0.26.0 3110)"
appcast macos-v0.26.0 "$(archive macos-v0.26.0 0.26.0 3111)" >/dev/null
expect "the release after its betas stands alone" "0.26.0 3111 -" "$(items)"
expect "the feed is still signed" verified "$("$sign" --verify --ed-key-file "$work/key/ed.key" "$feed" >/dev/null 2>&1 && echo verified)"

refuses "an older build" "isn't above the feed's 3111" appcast macos-v0.27.0 "$(archive macos-v0.27.0 0.27.0 3105)"
refuses "a beta whose build isn't COUNT.N" "beta 3's build is COUNT.3" \
  appcast macos-v0.27.0-beta.3 "$(archive macos-v0.27.0-beta.3 0.27.0-beta.3 3120.1)"
refuses "a release with a beta's build" "a release's build is the commit count" \
  appcast macos-v0.27.0 "$(archive macos-v0.27.0 0.27.0 3120.1)"
refuses "an app that trusts another key" "isn't the key the app trusts" \
  appcast macos-v0.27.0 "$(archive macos-v0.27.0 0.27.0 3120 "$(cat "$work/other/ed.pub")")"
chmod 644 "$work/key/ed.key"
refuses "a key file others can read" "readable by other users" appcast macos-v0.27.0 "$(archive macos-v0.27.0 0.27.0 3120)"
chmod 600 "$work/key/ed.key"
refuses "a throwaway key for an app that trusts Kit's" "isn't the key the app trusts" \
  appcast macos-v0.27.0 "$(archive macos-v0.27.0 0.27.0 3120 "$KIT_UPDATE_PUBLIC_KEY")"
printf '\n  \n' > "$work/empty.md"
refuses "empty notes" "the feed carries the release's notes" env KIT_SPARKLE_KEY="$work/key/ed.key" KIT_APPCAST="$feed" \
  KIT_APPCAST_OFFLINE=1 "$APP_ROOT/script/make_appcast.sh" macos-v0.27.0 "$work/empty.md" "$(archive macos-v0.27.0 0.27.0 3120)"
expect "a refused run leaves the feed" "0.26.0 3111 -" "$(items)"

# Sparkle installs an update whose feed signature verifies; one changed
# after signing doesn't (sparkle_update_test.sh checks Sparkle refuses it).
sed -i '' 's/Kit for Mac/Kit for Mac (changed)/' "$feed"
expect "a changed feed fails verification" failed "$("$sign" --verify --ed-key-file "$work/key/ed.key" "$feed" >/dev/null 2>&1 || echo failed)"
refuses "adding to a changed feed" "isn't signed by" appcast macos-v0.27.0 "$(archive macos-v0.27.0 0.27.0 3120)"
sed -i '' '/<!-- sparkle-signatures:$/,$d' "$feed"
"$sign" --ed-key-file "$work/other/ed.key" "$feed" >/dev/null
refuses "adding to a feed another key signed" "isn't signed by" appcast macos-v0.27.0 "$(archive macos-v0.27.0 0.27.0 3120)"

# check_update_keys.sh on built Info.plists.
check() { "$APP_ROOT/script/check_update_keys.sh" "$1"; }
secure=(SURequireSignedFeed bool true SUVerifyUpdateBeforeExtraction bool true)
plist "$work/rel.app" CFBundleIdentifier string com.akonwi.kit SUFeedURL string "$KIT_UPDATE_FEED" \
  SUPublicEDKey string "$KIT_UPDATE_PUBLIC_KEY" SUEnableAutomaticChecks bool true SUAutomaticallyUpdate bool true \
  SUScheduledCheckInterval integer 7200 "${secure[@]}"
expect "a release reads Kit's feed" ok "$(check "$work/rel.app" && echo ok)"
plist "$work/relnokey.app" CFBundleIdentifier string com.akonwi.kit
refuses "a release without the feed" "a release reads" check "$work/relnokey.app"
plist "$work/relhttp.app" CFBundleIdentifier string com.akonwi.kit SUFeedURL string http://akonwi.io/kit/appcast.xml \
  SUPublicEDKey string "$KIT_UPDATE_PUBLIC_KEY" "${secure[@]}"
refuses "a release over HTTP" "a release reads" check "$work/relhttp.app"
plist "$work/dev.app" CFBundleIdentifier string com.akonwi.kit.dev
expect "Kit Dev carries no update keys" ok "$(check "$work/dev.app" && echo ok)"
plist "$work/channel.app" CFBundleIdentifier string com.akonwi.kit.dev KitDevHome string /tmp/h \
  SUFeedURL string "$KIT_UPDATE_FEED" SUPublicEDKey string "$KIT_UPDATE_PUBLIC_KEY"
refuses "a channel build with the real feed" "never updates itself" check "$work/channel.app"
plist "$work/relchannel.app" CFBundleIdentifier string com.akonwi.kit KitDevHome string /tmp/h \
  SUEnableAutomaticChecks bool true
refuses "a release bound to a channel with any update key" "never updates itself" check "$work/relchannel.app"
plist "$work/test.app" CFBundleIdentifier string com.akonwi.kit.dev.updtest SUFeedURL string http://127.0.0.1:8768/appcast.xml \
  SUPublicEDKey string "$public" "${secure[@]}"
expect "a test bundle reads a feed on this Mac" ok "$(check "$work/test.app" && echo ok)"
plist "$work/testreal.app" CFBundleIdentifier string com.akonwi.kit.dev.updtest SUFeedURL string http://127.0.0.1:8768/appcast.xml \
  SUPublicEDKey string "$KIT_UPDATE_PUBLIC_KEY" "${secure[@]}"
refuses "a test bundle with Kit's key" "never Kit's" check "$work/testreal.app"
plist "$work/testremote.app" CFBundleIdentifier string com.akonwi.kit.dev.updtest SUFeedURL string "$KIT_UPDATE_FEED" \
  SUPublicEDKey string "$public" "${secure[@]}"
refuses "a test bundle with the real feed" "reads a feed on this Mac" check "$work/testremote.app"
exit "$fail"
