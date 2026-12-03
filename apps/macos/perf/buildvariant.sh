#!/bin/sh
# perf/buildvariant.sh LABEL: builds the worktree as the perf channel's
# Release app and keeps it, with its dSYM, as perf/bundles/KitPerf-LABEL.app.
set -u
cd "$(dirname "$0")/.."
mkdir -p perf/.out
label=${1:-}
# Labels name files under perf/; one plain file name component only.
case "$label" in
  ""|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) echo "usage: perf/buildvariant.sh LABEL (letters, digits, . _ -)"; exit 2 ;;
esac
B=$PWD/dist/KitPerf.app
log="perf/.out/kitperf-build-$label.log"
# Built fresh, so a failed build can't leave an older app to package.
rm -rf -- "$B"
KIT_MACOS_BUNDLE_ID=com.akonwi.kit.dev.perf KIT_MACOS_CHANNEL=perf KIT_MACOS_CONFIGURATION=Release \
  KIT_MACOS_APP_BUNDLE=$B env -u KIT_HOME script/build_and_run.sh --build > "$log" 2>&1
status=$?
# An older Ard fails the bundled server step after the app is built; the
# seeder serves the home instead. Only that failure is tolerated.
if [ $status -ne 0 ] && ! grep -q "requires Ard" "$log"; then tail -30 "$log"; exit 1; fi
test -x "$B/Contents/MacOS/Kit" || { tail -30 "$log"; exit 1; }
grep -E "error:" "$log" | grep -v "requires Ard" && exit 1
rm -rf "$B/Contents/Helpers"
for r in "$B"/Contents/Resources/*.bundle; do codesign --force --sign - "$r"; done
codesign --force --sign - "$B" && codesign --verify --deep --strict "$B"
rm -rf -- "perf/bundles/KitPerf-$label.app" "perf/bundles/KitPerf-$label.dSYM"
ditto "$B" "perf/bundles/KitPerf-$label.app"
ditto .build/xcode/Build/Products/Release/Kit.dSYM "perf/bundles/KitPerf-$label.dSYM"
echo "perf/bundles/KitPerf-$label.app"
