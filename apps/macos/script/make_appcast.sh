#!/usr/bin/env bash
# Writes Kit for Mac's update feed (ADR 0078) for a published app release,
# signed with Kit's update key. Publishes nothing: the release commits the
# result, website/appcast.xml, to main, and deploy.yml serves it.
#
#   make_appcast.sh TAG NOTES.md [ZIP]
#
# TAG is macos-vX.Y.Z or macos-vX.Y.Z-beta.N. NOTES.md is the release's
# curated notes for people who use the app, the file given to
# gh release create --notes-file; with Kit's key the release's GitHub body
# must match it. Kit's update sheet shows them until GitHub lists the
# release. ZIP defaults to
# dist/releases/kit_TAG_darwin_arm64.zip, the archive package_app.sh made.
#
# The feed holds the newest release and, when newer, the newest beta
# (<sparkle:channel>beta</sparkle:channel>); Sparkle needs nothing older.
# Each item's enclosure is the release's ZIP on GitHub Releases.
#
# It refuses:
#   - a key file another user can read, or one whose public half isn't the
#     key the app trusts, checked on a random nonce before anything else is
#     signed;
#   - an existing feed this key didn't sign;
#   - with Kit's key, an app that isn't Developer ID signed by Kit and
#     notarized, or isn't built from TAG's commit (here and on GitHub) with
#     its build number, or a ZIP that isn't the asset GitHub publishes for TAG
#     (same SHA-256), or a beta that isn't a GitHub prerelease;
#   - empty notes, or with Kit's key, notes that aren't the GitHub Release's;
#   - a build number that isn't above every item already in the feed.
#
# The private key is only ever a path given to Sparkle's sign_update; this
# script never reads, prints or copies it. Environment:
#   KIT_SPARKLE_KEY   the key file (default ~/.apple-developer/keys/kit_sparkle_ed25519.key)
#   KIT_APPCAST       the feed to update (default website/appcast.xml)
#   KIT_APPCAST_OFFLINE=1  skip the GitHub checks; refused with Kit's key
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo="$(cd "$APP_ROOT/../.." && pwd)"
source "$APP_ROOT/script/update_feed.sh"
die() { echo "make_appcast: $*" >&2; exit 1; }

tag="${1:-}" notes="${2:-}"
[[ "$tag" =~ ^macos-v([0-9]+\.[0-9]+\.[0-9]+)(-beta\.([1-9][0-9]*))?$ && -f "$notes" ]] || {
  sed -n 2,11p "$0" >&2; exit 2; }
version="${tag#macos-v}"
beta="${BASH_REMATCH[3]}"
asset="kit_${tag}_darwin_arm64.zip"
zip="${3:-$APP_ROOT/dist/releases/$asset}"
feed="${KIT_APPCAST:-$repo/website/appcast.xml}"
key="$KIT_UPDATE_KEY_FILE"
url="https://github.com/akonwi/kit/releases/download/$tag/$asset"
grep -q '[^[:space:]]' "$notes" || die "$notes is empty; the feed carries the release's notes"
[[ -f "$zip" ]] || die "no archive at $zip"
[[ -f "$key" ]] || die "no key file at $key (make_update_key.sh makes one)"
[[ "$(stat -f %Lp "$key")" =~ ^[0-7]00$ ]] || die "$key is readable by other users; chmod 600 it"

# Sparkle's tools come with the resolved package (ADR 0078).
derived="${KIT_MACOS_DERIVED_DATA:-$APP_ROOT/.build/xcode}"
sign="$derived/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
if [[ ! -x "$sign" ]]; then
  (cd "$APP_ROOT" && xcodebuild -resolvePackageDependencies -scheme Kit -derivedDataPath "$derived" >/dev/null)
fi
[[ -x "$sign" ]] || die "sign_update isn't in the resolved Sparkle package"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ditto -x -k "$zip" "$work/x"
app="$work/x/Kit.app"
plist="$app/Contents/Info.plist"
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || die "$plist has no $1"; }
[[ "$(read_key CFBundleShortVersionString)" == "$version" ]] || die "the archive's app isn't $version"
build="$(read_key CFBundleVersion)"
min_os="$(read_key LSMinimumSystemVersion)"
app_key="$(read_key SUPublicEDKey)"
[[ "$build" =~ ^[1-9][0-9]*(\.[1-9][0-9]*)?$ ]] || die "build $build isn't COUNT or COUNT.N"
if [[ -n "$beta" ]]; then
  [[ "$build" == *".$beta" ]] || die "beta $beta's build is COUNT.$beta, not $build"
else
  [[ "$build" != *.* ]] || die "a release's build is the commit count, not $build"
fi

# The key must be the one the app trusts before it signs anything of the
# app's: it signs a random nonce, which the app's key must verify. So the
# key is Kit's exactly when the app trusts Kit's key, and then every gate
# below runs before the archive is signed.
cat > "$work/verify.swift" <<'SWIFT'
import CryptoKit
import Foundation
let args = CommandLine.arguments
guard let publicKey = Data(base64Encoded: args[1]), let signature = Data(base64Encoded: args[2]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
      let data = FileManager.default.contents(atPath: args[3]), key.isValidSignature(signature, for: data) else { exit(1) }
SWIFT
head -c 32 /dev/urandom > "$work/nonce"
nonce_signature="$("$sign" --ed-key-file "$key" -p "$work/nonce")" || die "sign_update can't use $key"
swift "$work/verify.swift" "$app_key" "$nonce_signature" "$work/nonce" || die "$key isn't the key the app trusts"

if [[ "$app_key" == "$KIT_UPDATE_PUBLIC_KEY" ]]; then
  [[ "${KIT_APPCAST_OFFLINE:-0}" != 1 ]] || die "Kit's key signs only a published release"
  "$APP_ROOT/script/check_update_keys.sh" "$app"
  # Only a notarized app from Kit's Developer ID is ever signed with Kit's
  # key: an archive this key signs installs on every copy.
  requirement='anchor apple generic and identifier "com.akonwi.kit" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "M7B73F53MK"'
  codesign --verify --deep --strict -R="$requirement" "$app" 2>/dev/null || die "the app isn't signed with Kit's Developer ID"
  xcrun stapler validate "$app" >/dev/null 2>&1 || die "the app has no notarization ticket"
  spctl --assess --type execute "$app" 2>/dev/null || die "Gatekeeper doesn't accept the app"
  # The app is built from TAG's commit, local and on GitHub, with its build.
  commit="$(git -C "$repo" rev-parse --verify --quiet "$tag^{commit}")" || die "there's no local tag $tag"
  remote="$(gh api "repos/akonwi/kit/commits/$tag" --jq .sha)" || die "GitHub has no tag $tag"
  [[ "$remote" == "$commit" ]] || die "$tag is $remote on GitHub but $commit here"
  [[ "$(read_key KitSourceCommit)" == "$commit" ]] || die "the app isn't built from $tag's commit $commit"
  expected="$(git -C "$repo" rev-list --count "$commit")${beta:+.$beta}"
  [[ "$build" == "$expected" ]] || die "$tag's build is $expected, not $build"
  # The archive is the one GitHub publishes for TAG.
  release="$(gh release view "$tag" -R akonwi/kit --json isDraft,isPrerelease,assets,body)" || die "GitHub has no release $tag"
  python3 - "$release" "$asset" "$(shasum -a 256 "$zip" | awk '{print $1}')" "${beta:+beta}" "$notes" <<'PY' || die "the GitHub release doesn't match"
import json, sys
release, asset, digest, beta = json.loads(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
notes = open(sys.argv[5], encoding="utf-8").read()
same = lambda text: text.replace("\r\n", "\n").strip()
if same(release["body"] or "") != same(notes):
    sys.exit("make_appcast: the notes aren't the GitHub Release's; use its --notes-file")
if release["isDraft"]: sys.exit("make_appcast: the release is still a draft")
if release["isPrerelease"] != bool(beta): sys.exit("make_appcast: a beta is a prerelease, and a release isn't")
found = [a for a in release["assets"] if a["name"] == asset]
if not found or found[0].get("digest") != "sha256:" + digest:
    sys.exit("make_appcast: the published " + asset + " isn't this archive")
PY
fi

signature="$("$sign" --ed-key-file "$key" -p "$zip")"
# The app's own key must verify the signature: a feed never offers an
# update the installed copies would refuse.
swift "$work/verify.swift" "$app_key" "$signature" "$zip" || die "$key isn't the key the app trusts"

# The feed keeps items it already has only if this key signed it: a changed
# item would otherwise be re-signed and offered.
if [[ -e "$feed" ]]; then
  "$sign" --verify --ed-key-file "$key" "$feed" >/dev/null 2>&1 || die "$feed isn't signed by $key; restore it from main"
fi

python3 - "$feed" "$work/appcast.xml" "$notes" "$version" "$build" "$min_os" "$url" "$(stat -f %z "$zip")" \
  "$signature" "${beta:+beta}" <<'PY'
import email.utils, os, re, sys, xml.etree.ElementTree as ET
from xml.sax.saxutils import escape

old, out, notes_path, version, build, min_os, url, length, signature, beta = sys.argv[1:]
SP = "http://www.andymatuschak.org/xml-namespaces/sparkle"

def build_key(text):
    return tuple(int(p) for p in text.split("."))

items = []
if os.path.exists(old):
    text = open(old, encoding="utf-8").read()
    text, marker, suffix = text.rpartition("<!-- sparkle-signatures:\n")
    if not marker or not re.fullmatch(r"edSignature: [A-Za-z0-9+/]+=*\nlength: [0-9]+\n-->\s*", suffix):
        sys.exit("make_appcast: the feed doesn't end in Sparkle's signature")
    for item in ET.fromstring(text).iter("item"):
        enclosure = item.find("enclosure")
        description = item.find("description")
        items.append({
            "version": item.findtext(f"{{{SP}}}shortVersionString"),
            "build": item.findtext(f"{{{SP}}}version"),
            "min_os": item.findtext(f"{{{SP}}}minimumSystemVersion"),
            "date": item.findtext("pubDate"),
            "channel": item.findtext(f"{{{SP}}}channel") or "",
            "url": enclosure.get("url"),
            "length": enclosure.get("length"),
            "signature": enclosure.get(f"{{{SP}}}edSignature"),
            "notes": description.text if description is not None else "",
        })
newest = max((build_key(i["build"]) for i in items), default=None)
if newest is not None and build_key(build) <= newest:
    sys.exit(f"make_appcast: build {build} isn't above the feed's {'.'.join(map(str, newest))}")

new = {"version": version, "build": build, "min_os": min_os,
       "date": email.utils.formatdate(usegmt=True), "channel": beta, "url": url, "length": length,
       "signature": signature, "notes": open(notes_path, encoding="utf-8").read().strip()}
releases = [i for i in items if not i["channel"]]
if beta:
    # The newest release stays for everyone; this beta is for those who ask.
    keep = sorted(releases, key=lambda i: build_key(i["build"]))[-1:] + [new]
else:
    keep = [new]

def cdata(text):
    return "<![CDATA[" + text.replace("]]>", "]]]]><![CDATA[>") + "]]>"

def a(value):
    return escape(value, {'"': "&quot;"})

lines = ['<?xml version="1.0" encoding="utf-8"?>',
         f'<rss version="2.0" xmlns:sparkle="{SP}">',
         "  <channel>",
         "    <title>Kit for Mac</title>"]
for i in sorted(keep, key=lambda i: build_key(i["build"]), reverse=True):
    lines += ["    <item>",
              f"      <title>Kit {escape(i['version'])}</title>",
              f"      <sparkle:version>{escape(i['build'])}</sparkle:version>",
              f"      <sparkle:shortVersionString>{escape(i['version'])}</sparkle:shortVersionString>",
              f"      <sparkle:minimumSystemVersion>{escape(i['min_os'])}</sparkle:minimumSystemVersion>"]
    if i["channel"]:
        lines.append(f"      <sparkle:channel>{escape(i['channel'])}</sparkle:channel>")
    lines += [f"      <pubDate>{escape(i['date'])}</pubDate>"]
    if i["notes"]:
        lines.append(f'      <description sparkle:format="markdown">{cdata(i["notes"])}</description>')
    lines += [f'      <enclosure url="{a(i["url"])}" length="{a(i["length"])}" type="application/octet-stream" '
              f'sparkle:edSignature="{a(i["signature"])}"/>',
              "    </item>"]
lines += ["  </channel>", "</rss>", ""]
open(out, "w", encoding="utf-8").write("\n".join(lines))
PY
xmllint --noout "$work/appcast.xml" || die "the feed isn't well-formed"
# The feed's own signature, which sign_update appends as a comment.
"$sign" --ed-key-file "$key" "$work/appcast.xml" >/dev/null
"$sign" --verify --ed-key-file "$key" "$work/appcast.xml" >/dev/null || die "the feed's signature doesn't verify"
mkdir -p "$(dirname "$feed")"
mv "$work/appcast.xml" "$feed"
echo "$feed offers Kit $version (build $build)${beta:+ on the beta channel}"
