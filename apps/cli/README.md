# Ard entry point

`apps/cli` is an Ard project that builds the `kit` executable. `main.ard` is
the process entry point: it applies build metadata, turns interrupt and
termination signals into command cancellation and exit codes, and runs the
interactive commands. `command_line.ard` builds the command tree with Cobra
and runs the headless commands (`command_line::parse`), which are Ard under
`command_line/`. `command_line/interactive.ard` opens the server and
settings an interactive command runs with and prepares the terminal client's
options (`tui/launch.ard`), while `main.ard` runs the terminal apps in
between: `kit sessions` runs the inline session picker (`tui::pick_session`)
and then the terminal client (`tui::run`). `tui/login.ard` runs the
provider logins the terminal client and `kit auth` start on a server.
`cancellation.ard` wraps Go contexts for cancellation and timeouts.
`command_line/acp.ard` runs `kit acp`, which serves the Agent Client Protocol
implemented in `command_line/acp/`.

Tests of commands that need a server run one in process for an isolated home
with `ffi/servertest`; `test/support.ard` holds the helpers they share. The
`kit acp` tests run theirs with a scripted model provider and check its
messages against the ACP schema with `ffi/acptest`; `test/acp_peer.ard` drives
the connection (see `testdata/acp/README.md`).

Releases build `kit` from this entry point (`.github/workflows/release.yml`).
The terminal client is written in Ard with Cooper (`tui.ard`, `tui/`). Its
Markdown parser (`tui/markdown/parser.ard`) walks Goldmark's tree and reads
the fields Ard interop doesn't reach with `ffi/markdownast`.

The directory is a separate Go module (`github.com/akonwi/kit/apps/cli`) that
replaces `github.com/akonwi/kit` with the repository root, so root
`go build ./...` and `go test ./...` do not include it.

## Cooper

The terminal client depends on [Cooper](https://github.com/akonwi/cooper) as
a Git dependency pinned to a commit in `ard.toml` and locked in `ard.lock`.
Ard builds from its dependency cache and never fetches on its own, so restore
the locked commit after cloning or after the lock changes:

```sh
ard deps fetch
```

To move to a newer Cooper commit that is on GitHub, run
`ard add github.com/akonwi/cooper@<commit>` (or `ard update cooper` for the
latest `main`) and commit `ard.toml` and `ard.lock` together. To develop
against an unpushed local Cooper checkout, temporarily set
`cooper = { path = "../../../cooper" }` in `ard.toml`. Ard builds the path even
though `ard.lock` still pins a commit; `ard deps verify` reports the mismatch
until you pin a commit again. Don't follow its `ard update cooper` hint, which
would lock the path. Push the Cooper change and pin its commit with `ard add`,
which rewrites `ard.toml` and `ard.lock`, before committing Kit.

## Pending requests

When a request is pending, Tab cycles focus forward and Shift+Tab cycles
backward between the dock and the composer. F6 also switches between them.
Inside the dock, use Left/Right to switch confirmation answers and
Page Up/Page Down to move through guided questions.

## Develop

Run commands from this directory. A build bound to a channel uses
`~/.local/state/kit/<channel>/home` as its default Kit home instead of `~/.kit`,
and reads `KIT_DEV_HOME` instead of `KIT_HOME`, which every agent shell
inherits from its server. See `.agents/skills/worktree-development/SKILL.md`
before starting a daemon.

`kit` links the terminal library, `libghostty-vt`. Build it once in each
checkout, and point `pkg-config` at it in every shell that builds or tests
`kit`. The script needs the Zig version it names, and does nothing when the
library is current:

```sh
../../scripts/build_libghostty_vt.sh
export PKG_CONFIG_PATH="$(cd ../.. && pwd)/.build/libghostty-vt/lib/pkgconfig"
```

Go's build cache can keep the path of a library from a checkout that has since
been deleted. If linking fails because `libghostty-vt.a` is missing there, run
`go clean -cache`, which every Go project on the machine shares.

Then:

```sh
ard deps fetch
ard format --check .
ard check main.ard
ard test
gofmt -l ffi
go vet ./...
KIT_HOME="$(mktemp -d)" go test ./...
ard build main.ard --out /tmp/kit-dev/kit
KIT_HOME=/tmp/kit-dev/home /tmp/kit-dev/kit version
```

The last line prints the isolated home a channel-bound build resolves, because
that home is not the default one.

## Smoke tests

The smoke tests in `smoke/` run a built `kit` for what only a real process
shows: the daemon a start leaves running and the launcher that owns it, a
restart replacing a daemon another build started, how the kit inside Kit.app
runs the Kit Server it installs, and that `kit acp` writes only protocol
messages to stdout. They need a second build labeled with another version,
and start real daemons in temporary Kit homes, so they run only when asked:

```sh
ard build main.ard --out /tmp/kit-dev/kit
ard build main.ard --define version=smoke-other --out /tmp/kit-dev/other/kit
KIT_SMOKE_KIT=/tmp/kit-dev/kit KIT_SMOKE_OTHER_KIT=/tmp/kit-dev/other/kit \
  go test -tags smoke -count=1 ./smoke
```

CI runs them after building `kit`. Run them before landing a change to the
daemon's lifecycle, `kit acp`, or how Kit.app's kit runs an installed Kit
Server, and before a release.

`ard build` regenerates `ard-out/`, which is ignored and not formatted.

## Mermaid fixtures

The Mermaid renderer in `tui/mermaid` is the reference whose parsers the Apple
clients' Swift port in `apps/apple/KitShared/Sources/KitMermaid` follows
([ADR 0046](../../docs/adrs/0046-draw-mermaid-diagrams-with-kits-own-renderer.md)).
`test/mermaid_fixtures_test.ard` checks it against the shared fixtures in
`testdata/mermaid`: each `.mmd` source, its drawing in the matching `.txt`,
and in the matching `.regions` the cells where it drew each node, edge,
subgraph, participant, message, note, and block a person can point at to
annotate. `testdata/mermaid/annotations` holds comments on those parts and the
text the model gets for them (`tui/mermaid/annotation.ard`). After changing
the renderer or the annotation text, or adding a source, review what it makes
and write it:

```sh
KIT_UPDATE_MERMAID_FIXTURES=1 ard test test/mermaid_fixtures_test.ard
```

A change to what a parser accepts, its reasons, or the annotation text
updates the Swift port in the same change, until the macOS client's
`MermaidFixtureTests` pass. A change to the terminal's drawing alone needs
none.

## Diff fixtures

`fenced_diff` in `tui/tool_blocks.ard` decides how each line of a ```` ```diff ````
or ```` ```patch ```` fence reads, and the macOS app's `UnifiedDiff` follows it.
The shared fixtures in `testdata/diffs` pair each `.diff` source with the kind
and text of its lines in the matching `.txt`. After changing how lines are read,
or adding a source, review the records it makes and write them:

```sh
KIT_UPDATE_DIFF_FIXTURES=1 ard test test/tool_blocks_test.ard
```

Then update `UnifiedDiff` in the same change until the macOS client's
`DiffFenceTests` pass.

## Release build

Release builds must define the version and commit; `--release` rejects
defaults. Build values replace `-ldflags -X` version stamping. `ard build`
inherits the environment, so Go toolchain flags pass through `GOFLAGS`; append
to an existing `GOFLAGS` rather than replacing it. With Go 1.22 and newer,
`-s` also implies `-w`.

```sh
CGO_ENABLED=1 GOFLAGS="${GOFLAGS:+$GOFLAGS }-trimpath -ldflags=-s" \
  ard build main.ard --release \
  --define version="$version" --define commit="$commit" --out "$out/kit"
```

Stamping a real version is what makes this a release build. A release names no
channel and resolves `~/.kit` exactly as it always has; `--define channel=NAME`
is the only thing that binds a build to an isolated
`~/.local/state/kit/NAME/home` (ADR 0047).

## Command cases

`testdata/command_cases.json` records what the command line does with a list
of arguments: the exit code, stdout, stderr, and the command it chose with its
options. The cases were recorded against the Go command line
([ADR 0088](../../docs/adrs/0088-move-the-command-line-into-ard.md));
`test/command_line_test.ard` runs the Ard command tree against them, and checks
that every visible command has a help case.

## Find fixtures

`tui/textfind.ard` is the find matcher the Apple clients' `TextFind` agrees
with. `test/find_fixtures_test.ard` checks it against the shared cases and
rules in `testdata/find`; change a rule there and in both matchers together.

## Figure fixtures

The figures in `tui/figure` are likewise the reference for the Apple clients'
port in `apps/apple/KitShared/Sources/KitFigures`
([ADR 0054](../../docs/adrs/0054-draw-data-figures-from-fenced-markdown.md),
grammar in [`docs/figures.md`](../../docs/figures.md)).
`test/figure_fixtures_test.ard` checks it against the shared fixtures in
`testdata/figures`: each `.md` fence and, in the matching `.txt`, the parsed
figure and its drawing, or the reason it isn't drawn. After changing a figure,
or adding a fence, review what it makes and write it:

```sh
KIT_UPDATE_FIGURE_FIXTURES=1 ard test test/figure_fixtures_test.ard
```
