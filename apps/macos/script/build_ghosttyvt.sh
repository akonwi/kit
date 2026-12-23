#!/usr/bin/env bash
# Builds libghostty-vt as a dynamic macOS arm64 framework into Vendor/GhosttyVt
# (not committed), at the same pinned Ghostty commit as build_ghosttykit.sh:
#
#   GhosttyVt.xcframework    dynamic libghostty-vt framework for macOS arm64
#
# Dynamic linkage keeps libghostty-vt's internal symbols (wuffs, simdutf,
# highway, compiler-rt) isolated from static libghostty-internal.a in
# GhosttyKit.xcframework via Mach-O two-level namespaces. Only public
# _ghostty_* VT entry points are exported.
#
#   build_ghosttyvt.sh            build if missing or out of date
#   build_ghosttyvt.sh --check    exit 1 if missing or out of date
#   build_ghosttyvt.sh --force    rebuild
set -euo pipefail
APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:-build}"
case "$MODE" in build|--check|--force) ;; *) echo "usage: $0 [--check|--force]" >&2; exit 2 ;; esac

GHOSTTY_COMMIT="$(sed -n 's/^GHOSTTY_COMMIT=//p' "$APP_ROOT/script/build_ghosttykit.sh")"
ZIG_VERSION="$(sed -n 's/^ZIG_VERSION=//p' "$APP_ROOT/script/build_ghosttykit.sh")"
BUILD_FLAGS=(-Demit-lib-vt=true -Doptimize=ReleaseFast -Di18n=false -Dsentry=false -Demit-xcframework=false)

OUT="$APP_ROOT/Vendor/GhosttyVt"
SRC="${GHOSTTY_SRC:-$APP_ROOT/.build/ghostty-src}"
stamp="$(
  {
    echo "$GHOSTTY_COMMIT $ZIG_VERSION ${BUILD_FLAGS[*]}"
    shasum -a 256 "${BASH_SOURCE[0]}" "$APP_ROOT/script/build_ghosttykit.sh" | awk '{print $1}'
  } | shasum -a 256 | awk '{print $1}'
)"

if [[ "$MODE" != --force && -f "$OUT/STAMP" && "$(cat "$OUT/STAMP")" == "$stamp" ]]; then exit 0; fi
if [[ "$MODE" == --check ]]; then
  echo "Vendor/GhosttyVt is missing or out of date; run $0" >&2
  exit 1
fi

command -v zig >/dev/null || { echo "Zig $ZIG_VERSION is required to build libghostty-vt" >&2; exit 1; }
[[ "$(zig version)" == "$ZIG_VERSION" ]] || { echo "Zig $ZIG_VERSION is required, found $(zig version)" >&2; exit 1; }

if [[ ! -d "$SRC/.git" ]]; then
  rm -rf "$SRC"
  git init -q "$SRC"
  git -C "$SRC" remote add origin https://github.com/ghostty-org/ghostty.git
fi
if [[ "$(git -C "$SRC" rev-parse -q --verify HEAD 2>/dev/null)" != "$GHOSTTY_COMMIT" ]]; then
  git -C "$SRC" fetch -q --depth 1 origin "$GHOSTTY_COMMIT"
  git -C "$SRC" checkout -q --detach "$GHOSTTY_COMMIT"
fi
if [[ -n "$(git -C "$SRC" status --porcelain --untracked-files=no)" ]]; then
  echo "Ghostty source checkout $SRC has tracked modifications" >&2
  exit 1
fi

DYLIB="$SRC/zig-out/lib/libghostty-vt.0.1.0.dylib"
DYLIB_STAMP="$SRC/zig-out/lib/.ghostty-vt-stamp"
if [[ "$MODE" == --force || ! -f "$DYLIB" || ! -f "$DYLIB_STAMP" || "$(cat "$DYLIB_STAMP")" != "$stamp" ]]; then
  (cd "$SRC" && zig build "${BUILD_FLAGS[@]}")
  echo "$stamp" > "$DYLIB_STAMP"
fi
[[ -f "$DYLIB" ]] || { echo "libghostty-vt dylib was not built at $DYLIB" >&2; exit 1; }

stage="$(mktemp -d "$APP_ROOT/Vendor/.ghosttyvt.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

fw="$stage/framework/GhosttyVt.framework"
mkdir -p "$fw/Versions/A/Headers/ghostty" "$fw/Versions/A/Modules" "$fw/Versions/A/Resources"
cp "$DYLIB" "$fw/Versions/A/GhosttyVt"
install_name_tool -id "@rpath/GhosttyVt.framework/Versions/A/GhosttyVt" "$fw/Versions/A/GhosttyVt"
cp -R "$SRC/include/ghostty/" "$fw/Versions/A/Headers/ghostty/"
find "$fw/Versions/A/Headers" -type f ! -name '*.h' -delete
# Rewrite angle-bracket includes to the framework namespace so Clang/Swift
# resolve nested headers without extra header search paths.
find "$fw/Versions/A/Headers" -type f -name '*.h' -exec \
  sed -i '' 's|#include <ghostty/|#include <GhosttyVt/ghostty/|g' {} +

cat > "$fw/Versions/A/Modules/module.modulemap" <<'MAP'
framework module GhosttyVt {
    umbrella header "ghostty/vt.h"
    export *
    module * { export * }
}
MAP

cat > "$fw/Versions/A/Resources/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>GhosttyVt</string>
    <key>CFBundleIdentifier</key>
    <string>com.akonwi.kit.GhosttyVt</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>GhosttyVt</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
</dict>
</plist>
PLIST

ln -s A "$fw/Versions/Current"
ln -s Versions/Current/GhosttyVt "$fw/GhosttyVt"
ln -s Versions/Current/Headers "$fw/Headers"
ln -s Versions/Current/Modules "$fw/Modules"
ln -s Versions/Current/Resources "$fw/Resources"

codesign --force --sign - "$fw"

mkdir -p "$stage/out"
xcodebuild -create-xcframework -framework "$fw" -output "$stage/out/GhosttyVt.xcframework" >/dev/null
echo "$stamp" > "$stage/out/STAMP"

rm -rf "$OUT"
mv "$stage/out" "$OUT"
trap - EXIT
echo "libghostty-vt @ $GHOSTTY_COMMIT -> $OUT" >&2
