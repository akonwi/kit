# Process-free task terminal spike

This standalone macOS fixture links **only** the pinned `libghostty-vt`, not
GhosttyKit. Compiled-in bytes feed the VT grid; Swift reads its cells and paints
an offscreen Core Graphics bitmap with Core Text. There is no app/window,
helper, shell, server connection, clipboard callback, or input path. Kitty
image storage is disabled. The fixture takes no log input.

It checks split UTF-8 and SGR colors, LF/CRLF handling, carriage-return
redraws, scrollback, and bitmap pixels for host-chosen colors, ANSI colors,
and glyphs. It does not implement other SGR styles, a safe streaming filter,
or a shippable grid view, and it does not change Kit's task pane.

Use a fresh scratch checkout of Ghostty at the `GHOSTTY_COMMIT` in
[build_ghosttykit.sh](../../script/build_ghosttykit.sh). With that script's
Zig version, build the standalone archive in the scratch checkout:

```sh
slot="$HOME/.local/share/kit-heavy-slot/bin/kit-heavy-slot"
(cd "$GHOSTTY_SRC" && "$slot" -- env ZIG_GLOBAL_CACHE_DIR="$GHOSTTY_SRC/.zig-global" \
  zig build -Demit-lib-vt=true -Doptimize=ReleaseFast -Di18n=false -Dsentry=false -j4)
apps/macos/Fixtures/TaskTerminal/run.sh "$GHOSTTY_SRC"
```

The fixture build and executable are disposable. No artifacts are added to
Kit's package or installed in its vendor/cache directories.
