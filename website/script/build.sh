#!/bin/sh
# Assemble a standalone site with the canonical branding assets.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
out=${1:?Usage: website/script/build.sh OUTPUT_DIRECTORY}
mkdir -p "$out/assets/kit/fonts" "$out/images"
for file in index.html theme.css kit-window.css style.css site.js backdrop.js demo.js chapters.js; do
  cp "$root/website/$file" "$out/"
done
# Kit for Mac's signed update feed (ADR 0078), served as /kit/appcast.xml.
cp "$root/website/appcast.xml" "$out/"
# Kit Server's update feed (ADR 0079), served as /kit/server.json. A feed
# clients wouldn't read in full is never deployed.
python3 "$root/apps/macos/script/server_feed.py" check "$root/website/server.json"
cp "$root/website/server.json" "$out/"
cp "$root/website/images/"*.png "$root/website/images/"*.webp "$out/images/"
cp "$root/assets/kit/app-icon.svg" "$out/assets/kit/"
cp "$root/assets/kit/fonts/"*.ttf "$root/assets/kit/fonts/OFL.txt" "$out/assets/kit/fonts/"
