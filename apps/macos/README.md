# Kit for macOS

Native SwiftUI/AppKit client for the Kit v2 server. Requires macOS 15+ and
Xcode 26 or newer; CI tests with the version `.xcode-version` names. The Go
server remains authoritative for sessions, files, execution, and shared
state; the app does not embed the agent engine or database.

## Build and run

```sh
apps/macos/script/build_and_run.sh --verify
```

The script builds and packages `apps/macos/dist/Kit.app`, then launches it.
`--build` packages without launching. Xcode is required for the editor dependency's
resource generation.

Terminal panes and task logs use process-free `libghostty-vt` (`GhosttyVt`).
The first build runs `script/build_ghosttyvt.sh`, which builds it as a dynamic
framework at the Ghostty commit pinned in the script into `Vendor/GhosttyVt`
(not committed). Later builds reuse it until the pin or build flags change.
It needs the Zig version the script names (currently 0.16.0, `brew install zig`)
and builds without gettext and Sentry. `script/check_terminal_bundle.sh` checks
a built app for `GhosttyVt.framework` and the absence of gettext and Sentry
symbols. Licenses that the Ghostty sources don't carry are kept in
`ThirdParty/Ghostty`.

The development bundle is ad-hoc signed and must not be
published. It is named Kit Dev with the bundle identifier `com.akonwi.kit.dev`,
so its preferences and window restoration stay separate from an installed
Kit.app, and relaunching it never stops the installed app. It wears the Kit Dev
icon (`assets/kit/KitDev.icon`, an amber DEV ribbon); release builds keep
`Kit.icon`. The separately signed macOS app release procedure is documented below;
bundled-daemon work is tracked by [#143](https://github.com/akonwi/kit/issues/143).

Start a compatible Kit daemon separately. The app discovers it through
`$KIT_HOME/run`, defaulting to `~/.kit/run`, and checks identity and protocol
compatibility. To keep a development bundle off production state, bind it to a
channel, as with the CLI's `--define channel=NAME`:

```sh
KIT_MACOS_CHANNEL=dev apps/macos/script/build_and_run.sh --verify
```

The bundle then uses `~/.local/state/kit/dev/home` instead of `~/.kit`
([ADR 0047](../../docs/adrs/0047-give-development-builds-an-isolated-kit-home.md)).
It ignores `KIT_HOME`, which `open` would pass from an agent's shell, where it
names that shell's server's home; set `KIT_DEV_HOME` to launch it against
another home.
A channel's bundle also includes Kit Server in `Contents/Helpers/Server.kit`:
`kit` built from this checkout for that channel, which installs only in the
channel's home and never in `~/.kit`
([ADR 0076](../../docs/adrs/0076-include-the-kit-server-in-the-macos-app.md)).
On launch the bundle installs it there and starts that home's server under
launchd when none runs; Settings › Servers restarts it. Kit Dev and channel
builds never offer the Set up Kit checklist or **Install kit Command**, so
they never change your `kit` or Homebrew installation;
only a release build serving `~/.kit` does. Building it needs Go,
the pinned Ard on `PATH`, and Bun, as `apps/cli` does. To remove the server
afterwards, run `kit server stop` with the channel's `KIT_HOME`.

Without a channel the bundle uses `~/.kit` and includes no Kit Server, so it
never installs, starts, or restarts a server; it connects to the one already
running there. It never reads a separate legacy home. There is no demo launch
mode or packaged private transcript data.

## Apple Silicon app release

The macOS 15+ Apple Silicon app is released separately from the Go executable
as a notarized GitHub Release ZIP and a separate Homebrew Cask; see
[ADR 0029](../../docs/adrs/0029-distribute-native-macos-app-separately.md).
Installed release builds update themselves
([ADR 0048](../../docs/adrs/0048-check-for-updates-from-each-client.md)): the
app checks GitHub's releases at launch and every two hours, and **Kit › Check
for Updates…** checks now. When you choose **Update**, it downloads the
`macos-vX.Y.Z` archive and installs it only when the archive matches GitHub's
SHA-256 digest, is signed with Kit's Developer ID, and passes Gatekeeper. The
app is replaced when you quit or choose **Relaunch to update**. Development and
channel builds never check. Users can also replace the app by hand or upgrade
the Cask, which is marked `auto_updates`.

The app **does not include or start** a server. Install and start a compatible Kit
server separately. Discovery authenticates the registered server, checks its
identity and readiness, and checks protocol compatibility. The app attaches to
any server speaking its session protocol (50 for this build), regardless of the
server's release label; the app and CLI need not share a version. Apps 0.7.0 and
earlier use older protocols and cannot attach to a protocol-50 server. Incompatible running
servers are left alone; update to compatible releases rather than restarting or
replacing one from the app.

An operator with a **Developer ID Application** certificate and a `notarytool`
keychain profile can prepare an artifact without launching the app, touching
the daemon, tagging, or publishing:

```sh
export KIT_DEVELOPER_ID_APPLICATION='Developer ID Application: Akonwi Ngoh (M7B73F53MK)'
# The operator's existing notarytool profile is named kit (the script defaults to it).
apps/macos/script/package_app.sh macos-vX.Y.Z
```

Run it only from a clean checkout at the reviewed `macos-vX.Y.Z` tag; the
initial app version was `0.1.0`. The script builds arm64 Release, stamps app
version, source-derived build number, and source commit; includes Kit Server
from the newest CLI release merged into that commit (for a
`macos-vX.Y.Z-beta.N`, a newer published release candidate instead;
`script/include_kit.sh`, checked against GitHub's digest for the asset): the
signed and notarized
`kit-server_vX.Y.Z_darwin_arm64.zip` the release published, or for an older
release its `kit`, which it then signs with hardened runtime; signs the app;
notarizes and staples the app; checks Gatekeeper for the app and Kit Server;
and writes
`apps/macos/dist/releases/kit_macos-vX.Y.Z_darwin_arm64.zip` plus its SHA-256
file. It fails if required credentials are missing. The development
`build_and_run.sh` remains ad-hoc signed by default; **never publish its output**.

Each CLI release publishes its Kit Server on its own
([ADR 0079](../../docs/adrs/0079-update-kit-server-independently-of-kit-for-mac.md)).
From a clean checkout at the `vX.Y.Z` tag, with the same identity and profile:

```sh
apps/macos/script/package_server.sh vX.Y.Z            # writes apps/macos/dist/servers/
apps/macos/script/package_server.sh vX.Y.Z --upload   # and attaches it to the release
```

Once it is uploaded, and with its own approval, the release offers it to Kit
for Mac through the server feed, `website/server.json`, which `deploy.yml`
serves as `https://akonwi.io/kit/server.json`:

```sh
apps/macos/script/make_server_feed.sh vX.Y.Z                      # rewrites website/server.json
python3 apps/macos/script/server_feed.py live website/server.json  # after the deploy
```

`script/test_server_packaging.sh` and `script/test_server_feed.sh` test
these tools without keys.

Before release, confirm the build number increases over the last app release,
then run the full macOS tests and prepare curated notes stating the
source commit, protocol compatibility range, macOS 15+ Apple Silicon support,
the included Kit version, and install and upgrade steps (the in-app
updater, manual replacement, and the Cask). Check Set up Kit by hand on a
separate macOS account or VM, as the release skill describes. Create a **draft** GitHub
Release for the tag with `--latest=false`, so the CLI stays the Latest release,
and upload the ZIP and checksum. Freshly download those
assets outside the checkout; verify `shasum -c`, bundle contents and source
commit, Developer ID signature, stapled ticket, Gatekeeper acceptance, launch,
and a live connection to a compatible server with an isolated `KIT_HOME`.
Also verify incompatible-server recovery and preservation of settings, drafts,
and window restoration after replacing the app. Only then publish the draft
as a regular release; installed apps ignore drafts and prereleases, and install
only an asset named `kit_macos-vX.Y.Z_darwin_arm64.zip` whose GitHub digest it
matches. Add/update a **separate** Homebrew Cask referencing the
published asset URL and exact SHA-256 without changing the CLI formula. Review
the in-app, manual, and Cask upgrade paths. This is not release authorization or a claim
that these gates have passed.

## Navigation

The session sidebar lists the inventory of known servers, with children under
parents. Drag a session to move it among siblings; descendants move with it.
Activity doesn't change the order, and new sessions follow existing siblings.
Closing a tab leaves its session in the list. Opening a session that another
window already shows brings that window forward. The placement toggle or
Session > Session Tabs switches to a top strip of open tabs only.

Open windows, tabs, and tile layouts restore on launch. Without a saved layout,
Kit shows the launcher. Cmd+T opens it in a new tab; Cmd+W closes the current
tab. Cmd+1–9 select open tabs, and Cmd+Shift+[ and ] move between them. Drag
the sidebar edge to resize it between 200 and 400 points, double-click it to
reset, or let go short of 120 points to hide it. Cmd+S (View > Hide Sidebar) or
the toggle beside the traffic lights hides or shows it. While hidden, hover
over the toggle or hold Cmd to peek; tab numbers appear while Cmd is held.

Within a session, the workspace is a split tree of tiles, and each tile holds tabs
for Agent, files, Diff, Scratchpad, and subagents. New panes open in the focused
tile. Drag a tab along a tab strip to reorder it or onto another tile's strip or
middle to move it there, or near
a tile's edge (or into the gap beside it) to split that tile; a preview shows where
it will land. A tile's split buttons or a tab's context menu also move a tab into a
new tile on the right or below. Drag the gap between tiles to resize them; double-click it to
even them out. Zoom fills the workspace with one tile. Closing a tile's last tab
removes the tile. Each open session tab keeps its arrangement across relaunch; closing the tab forgets it.
Focusing a tile moves the keyboard to its composer or editor, and clicking into a
tile's composer, editor, or transcript focuses that tile.
The Agent pane has its own composer, activity card, queued messages, and interaction
dock, all addressing the parent session, and Diff comments go to it. A subagent pane
shows that subagent's activity card and queued task count; it has no composer. Enter submits; Cmd+Enter inserts a newline. Cmd+P, or `/` in an
empty composer, opens the command palette. It lists the TUI's commands, prompt and
plugin commands, and the tile commands; Tab completes the selected command so its
arguments can be typed after it, as in `cd ~/src` or `review auth module`.
Cmd+, opens settings. The Tile menu splits, zooms, equalizes, focuses, and resizes
tiles and moves tabs between them; `docs/design/macos-client.md` lists the shortcuts.
Diff, Scratchpad, files, and subagents open from the Tile and Session menus and the
command palette. There is no footer: compaction, provider retry, and notices appear
in the Agent pane's activity card. The session bar above the workspace shows the
cwd, Git branch, pull request, and plugin footer items.

File views read from the session server and support highlighted, selectable
content. The Diff toolbar opens working-tree, branch, and commit comparisons with
old/new line numbers and inline comments. Use Unified/Split and Wrap in the header
to adjust the presentation. Drag a gutter range to annotate it.
Scratchpad edits synchronize through the bound session with guarded autosave
and conflict review. Subagent conversations are read-only by product decision.

While Kit is inactive, a completed or failed turn or a new input request briefly
bounces its Dock icon. Closely timed events share one bounce; initial snapshots
and reconnects do not replay attention feedback. No notification permission is needed.

Session toasts float at the top right of the workspace. Confirmations expire after
ten seconds; hovering or keyboard focus keeps them visible, and warnings and
errors that need acknowledgement stay until dismissed. Every toast can be
dismissed with ×. Toasts are local to each session and do not send system
notifications. Compaction outcomes, shell
operation errors, run failures, and subagent-definition diagnostics use this surface;
compaction progress appears in the Agent pane's activity card, while reload progress appears in the command
palette until hidden or complete. Hiding the palette does not stop the reload.
Input-specific errors remain at their source.

Tool calls appear as the terminal client shows them. A run of calls, even a
single call, sits under a disclosure header ("1 tool call", "3 tool calls ·
1 failed"). While the turn is live, a run of up to five calls stays open; it
collapses when its sixth call arrives and once the turn finishes. The model's
reasoning before each call is muted italic Markdown above that call's row,
lined up with the row titles. It folds with the run, and comes back in its
original order when the run is opened. Assistant replies stay outside the
runs, in the text colour. The collapsed summary shows activity, the
cumulative call count, and failures. A manual expand/collapse choice takes
precedence and stays with the session. Automatic changes preserve the
scroll position.

Long final responses open at their beginning when you were following the live turn.
Reading earlier content keeps your current position. A quiet section menu and
previous/next controls navigate the visible long response using its rendered
Markdown headings; scrolling remains continuous and the composer stays available.
Latest resumes following the bottom. Loading a saved transcript does not initiate
a new-response jump. The same behavior applies to subagent conversations.

Transcripts read in a centred 780 pt column. Settings › Workspace ›
Full-width transcript (also View › Full-Width Transcript) lets them fill wide
panes, and Markdown file previews follow the transcript. The composer keeps its
centred column at either setting.

On macOS 26 and later, the window frame (the session sidebar or top tabs, the
session bar, and the gaps between tiles) and the Settings section list are
Liquid Glass, while tiles stay opaque
([ADR 0064](../../docs/adrs/0064-draw-the-macos-window-frame-on-liquid-glass.md)).
Settings › Appearance › Window glass turns it off, and Tint with theme colours
the glass with the theme. Reduce Transparency and
macOS 15 always draw the opaque frame.

## Development and validation

The macOS client uses the committed, tag-filtered generated OpenAPI client in the shared `KitClient` module (`apps/apple/KitShared`). After changing `api/kit-session.openapi.json`:

```sh
apps/apple/KitShared/script/generate_openapi.sh
apps/apple/KitShared/script/generate_openapi.sh --check
```

Run the macOS tests:

```sh
apps/macos/script/test.sh
```

It builds the tests once, runs every suite but those that load real WebKit
pages, then runs those on their own, one at a time, as CI does: WebKit does its work on the
main thread, and beside the rest of the suite a page can take longer to load
than a test waits. A suite that loads real pages belongs in the script's
list. It runs 16 tests at a time (`KIT_TEST_WIDTH` changes that), since every
test shares one app host and main actor, and it writes what the run ran
on (source, Xcode, load, swap, booted simulators) before the tests.
`xcodebuild -scheme Kit -destination 'platform=macOS' -derivedDataPath
.build/xcode -skipPackagePluginValidation test` still runs everything at once.

CI tests with the Xcode named in `.xcode-version`, the same one the app is
built and released with; `script/check_toolchain.sh` reports when the Xcode in
use differs. Its test host gives SwiftUI's newer selectable text, so the tests
of link hover, link menus, comment reveal and find in rendered Markdown fail
while Kit.app catches up
([#349](https://github.com/akonwi/kit/issues/349)): that is the compatibility
work, not a reason to test another Xcode.

The terminal is its own module, `Sources/KitTerminal`, and the app hands it
its colors and font. Its tests build and run without the app's:

```sh
xcodebuild -scheme KitTerminal -destination 'platform=macOS' \
  -derivedDataPath .build/xcode -skipPackagePluginValidation test
```

The suite runs under `xcodebuild` only, not `swift test`. Window and WebKit
tests rely on AppKit's event loop, and `swift test` runs the main run loop
once and exits when AppKit stops it to deliver events: the process can end
mid-run without a summary, and tests that pass under `xcodebuild` fail there.

The read-only local-server compatibility check is opt-in:

```sh
TEST_RUNNER_KIT_LIVE_TEST=1 xcodebuild -scheme Kit \
  -destination 'platform=macOS' -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -only-testing:KitTests/LiveClientSmokeTests test
```

Mermaid diagrams are read by `KitMermaid`, a Swift port of the terminal
client's parsers. `MermaidFixtureTests` holds it to the reference's fixtures in
`testdata/mermaid`: what it reads and refuses, and how it names each part;
see the terminal client's README for regenerating them. The apps lay
diagrams out as graphics in `KitMermaidScene/Graphic` ([ADR 0092](../../docs/adrs/0092-lay-out-mermaid-diagrams-for-the-apple-clients.md)).
Their tests run with `swift test --filter KitMermaidTests` in
`apps/apple/KitShared`; `KIT_MERMAID_BENCH=1` with `-c release` adds timings.
A diagram's Annotate button, on its transcript card or in its Diagram tab,
outlines the part under the pointer; a click opens a comment box, and the
comment waits in the composer as a chip until the message is sent with its
text block (`DiagramAnnotationText`, held to `testdata/mermaid/annotations`).

In a browser tab, use the camera button or **Tile → New Screenshot**
(⇧⌘S). Click an outlined element, drag a region, or press Return to capture
the visible area. Closing the preview discards the capture. **Copy** puts
it on the clipboard; **Save** writes to Downloads.
**Add to message** uploads it as a regular attachment without sending the
message. Copy and Save do not upload it.

Other opt-in integration checks are documented at their test declarations;
some create temporary sessions and invoke model or shell work. Ordinary tests
use synthetic clients. `Fixtures/Themes` contains Flexoki import-regression
inputs used by `ThemeTests`, not app resources.

### Launch time

The launch target is half a Dock bounce, about 350 ms from clicking the Dock
icon. One bounce takes about 700 ms on macOS 26, measured frame by frame from
a screen recording of an app that keeps the Dock bouncing. Two points are
measured against it:

- **Interactive**: AppKit has finished launching, a window is on screen with
  what Kit knows without its servers (its tabs and the selected tab's bar,
  outline, or launcher), and the main thread has gone idle, so a click or a
  shortcut is handled at once. Until the first content frame, the report
  also gives the main run loop's longest pass, the longest a click could
  wait to be handled.
- **First content frame**: the selected session's transcript, with its rows
  measured, or the launcher's session list.

The app marks its launch milestones as Points of Interest signposts
(subsystem `com.akonwi.kit.launch`), which Instruments shows beside a Time
Profiler or App Launch recording. `script/measure_launch.sh` launches a
bundle repeatedly and reports each milestone's minimum, median, and 90th
percentile, in milliseconds from the `open` call that stands in for the
click. Measure a Release build with its own identity and channel, so the
repeated launches never touch `~/.kit`, an installed Kit, or a Kit Dev in
everyday use, with that channel's server running:

```sh
KIT_MACOS_BUNDLE_ID=com.akonwi.kit.dev.launch KIT_MACOS_CHANNEL=launch \
  KIT_MACOS_CONFIGURATION=Release KIT_MACOS_APP_BUNDLE="$PWD/apps/macos/dist/KitLaunch.app" \
  apps/macos/script/build_and_run.sh --build
apps/macos/script/measure_launch.sh --app apps/macos/dist/KitLaunch.app --runs 10 \
  --state windows.json
```

`--state` copies a saved `windows.json` into place before each launch, so
every launch restores the same tabs; `--state none` launches without saved
windows. `--floor` launches an empty SwiftUI app (`script/launch_floor.swift`)
before each of the bundle's launches and reports both, since the Mac's load
moves every launch; the empty app's time is the floor Kit's is held against.
The empty app is interactive and shows its content in the same frame.
`--cold` drops the file cache with `sudo purge` before each launch.
The script quits the bundle between launches and makes it the active app
each time.

## References

- [Session API and SDK development](../../docs/api-development.md)
- [Client architecture](../../docs/adrs/0013-native-macos-client.md)
- [Source editing and highlighting decision](../../docs/adrs/0013-native-source-editing-and-highlighting.md)
- [Kit design (Vellum export)](../../design/README.md)
- [Client implementation reference](../../docs/design/macos-client.md)
- [Outstanding work](https://github.com/akonwi/kit/issues?q=is%3Aopen+label%3Amacos)

### Settings

The Settings window separates app-local Appearance preferences (themes and
interface/code typography) from Models defaults shared with the TUI. Models
reads `$KIT_HOME/settings.json`, defaulting to `~/.kit/settings.json`, and
edits `defaultModel` and per-provider/model `modelOverrides.contextWindow` values.
Local daemon discovery uses the same home. Appearance discovers custom themes in
`$KIT_HOME/themes` (defaulting to `~/.kit/themes`), the same directory used by
the TUI. Theme files are managed directly in that directory; light and dark
assignments remain app-local. New sessions prefer the configured default when it is available;
changing it does not reconfigure existing sessions.

Settings writes re-read the latest document, preserve unrelated JSON fields,
and replace the file atomically. Reads and writes are limited to 1 MB. Invalid
configuration is reported without overwriting it; unavailable model catalogs do
not prevent editing saved overrides. Removing an override restores the model's
default context limit. As with the CLI settings store, simultaneous writes by
independent processes are last-writer-wins. App-local appearance remains in
UserDefaults and does not change the terminal theme.
