#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dir="$root/.build/streaming-playground"
unset KIT_MACOS_CHANNEL KIT_MACOS_RELEASE_BUILD KIT_MACOS_SPARKLE_FEED KIT_MACOS_SPARKLE_PUBLIC_KEY
export KIT_HOME="$dir/home" KIT_DEV_HOME="$dir/dev-home"
export KIT_MACOS_BUNDLE_ID=com.akonwi.kit.dev.streaming-playground
export KIT_MACOS_APP_BUNDLE="$dir/Streaming Playground.app"
export KIT_MACOS_CONFIGURATION=Release KIT_MACOS_DERIVED_DATA="$dir/xcode"
mkdir -p "$KIT_HOME" "$KIT_DEV_HOME"
exec "$root/script/build_and_run.sh" "${1:---verify}"
