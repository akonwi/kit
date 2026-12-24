#!/usr/bin/env bash
# Checks that an assembled Kit.app embeds GhosttyVt.framework and that no
# gettext (LGPL) or Sentry code was linked with it.
set -euo pipefail
app="${1:?usage: $0 path/to/Kit.app [path/to/Kit.dSYM]}"
framework_binary="$app/Contents/Frameworks/GhosttyVt.framework/Versions/A/GhosttyVt"
[[ -s "$framework_binary" ]] || { echo "Missing GhosttyVt.framework in $app" >&2; exit 1; }
symbols="$(nm -gU "$framework_binary")"
grep -q ' T _ghostty_terminal_new$' <<<"$symbols" || { echo "libghostty-vt symbols not found in GhosttyVt.framework" >&2; exit 1; }
if grep -E ' _(libintl_[A-Za-z_]+|bindtextdomain|dcgettext|sentry_[A-Za-z_]+)$' <<<"$symbols"; then
  echo "GhosttyVt links gettext or Sentry code" >&2
  exit 1
fi
