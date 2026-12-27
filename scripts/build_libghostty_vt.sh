#!/usr/bin/env bash
# Builds libghostty-vt statically for the Go server module (ADR 0101) into
# .build/libghostty-vt (gitignored), with pkg-config metadata at
# .build/libghostty-vt/lib/pkgconfig/libghostty-vt-static.pc.
#
#   build_libghostty_vt.sh            build if missing or out of date
#   build_libghostty_vt.sh --check    exit 1 if missing or out of date
#   build_libghostty_vt.sh --force    rebuild
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:-build}"
case "$MODE" in
  build|--check|--force) ;;
  *) echo "usage: $0 [--check|--force]" >&2; exit 2 ;;
esac

GHOSTTY_COMMIT=eab9d18bcf61cf4899616fdc6ece62db7914f26d
ZIG_VERSION=0.17.1
BUILD_FLAGS=(-Demit-lib-vt=true -Doptimize=ReleaseFast -Di18n=false -Dsentry=false -Demit-xcframework=false)

OUT="${LIBGHOSTTY_VT_PREFIX:-$REPO_ROOT/.build/libghostty-vt}"
SRC="${GHOSTTY_SRC:-$REPO_ROOT/.build/ghostty-vt-src}"

stamp="$(
  {
    echo "$GHOSTTY_COMMIT $ZIG_VERSION ${BUILD_FLAGS[*]} $(uname -s) $(uname -m)"
    shasum -a 256 "${BASH_SOURCE[0]}" | awk '{print $1}'
  } | shasum -a 256 | awk '{print $1}'
)"

if [[ "$MODE" != --force && -f "$OUT/STAMP" && "$(cat "$OUT/STAMP")" == "$stamp" && -f "$OUT/lib/libghostty-vt.a" ]]; then
  exit 0
fi
if [[ "$MODE" == --check ]]; then
  echo "$OUT is missing or out of date; run $0" >&2
  exit 1
fi

command -v zig >/dev/null || { echo "Zig $ZIG_VERSION is required to build libghostty-vt" >&2; exit 1; }
[[ "$(zig version)" == "$ZIG_VERSION" ]] || { echo "Zig $ZIG_VERSION is required, found $(zig version)" >&2; exit 1; }

if [[ ! -d "$SRC/.git" ]]; then
  mkdir -p "$SRC"
  git -C "$SRC" init
  git -C "$SRC" remote add origin https://github.com/ghostty-org/ghostty.git
fi
if ! git -C "$SRC" rev-parse --verify "${GHOSTTY_COMMIT}^{commit}" >/dev/null 2>&1; then
  git -C "$SRC" fetch --depth 1 origin "$GHOSTTY_COMMIT"
fi
git -C "$SRC" checkout --detach "$GHOSTTY_COMMIT"

rm -rf "$OUT"
mkdir -p "$OUT"
(
  cd "$SRC"
  zig build "${BUILD_FLAGS[@]}" --prefix "$OUT"
)
echo "$stamp" > "$OUT/STAMP"
