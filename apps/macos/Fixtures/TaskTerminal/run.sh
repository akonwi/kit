#!/usr/bin/env bash
# Run with a fresh, pinned standalone VT build; never install it in Kit.
set -euo pipefail
fixture="$(cd "$(dirname "$0")" && pwd)"
header_pin="$(sed -n 's/^GHOSTTY_COMMIT=//p' "$fixture/../../script/build_ghosttykit.sh")"
src="$(cd "${1:?usage: run.sh /path/to/built/ghostty}" && pwd)"
if [[ "$(git -C "$src" rev-parse HEAD)" != "$header_pin" ]] ||
   [[ -n "$(git -C "$src" status --porcelain --untracked-files=no)" ]]; then
  echo "Expected a clean Ghostty checkout at $header_pin" >&2
  exit 1
fi
archive="$src/zig-out/lib/libghostty-vt.a"
[[ -f "$archive" ]] || { echo "Missing standalone VT archive: $archive" >&2; exit 1; }

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/module.modulemap" <<MAP
module GhosttyVt {
    umbrella header "$src/include/ghostty/vt.h"
    export *
}
MAP
mkdir "$scratch/home"
slot="${HOME}/.local/share/kit-heavy-slot/bin/kit-heavy-slot"
"$slot" -- xcrun swiftc -swift-version 6 -module-cache-path "$scratch/module-cache" \
  -I "$scratch" -Xcc -I -Xcc "$src/include" "$fixture/TerminalGrid.swift" \
  "$fixture/GridDrawing.swift" "$fixture/main.swift" "$archive" -lc++ -o "$scratch/task-terminal-fixture"
KIT_HOME="$scratch/home" KIT_DEV_HOME="$scratch/home" "$scratch/task-terminal-fixture"
