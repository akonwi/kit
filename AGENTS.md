Outstanding work is tracked in [Kit issues](https://github.com/akonwi/kit/issues) and the
[Kit project](https://github.com/users/akonwi/projects/4).

Kit uses `~/.kit` by default. Set `KIT_HOME` to an explicit isolated directory
for development and tests when production state must not be read or mutated. A
build bound to a channel with `--define channel=NAME` defaults to
`~/.local/state/kit/NAME/home` instead and ignores `KIT_HOME`
([ADR 0047](docs/adrs/0047-give-development-builds-an-isolated-kit-home.md));
set `KIT_DEV_HOME` when a run of such a build needs a particular home. A
channel's own home keeps provider and MCP credentials in
`~/.local/state/kit/credentials`, shared by every channel
([ADR 0102](docs/adrs/0102-share-credentials-among-development-homes.md)). Agent
shells inherit `KIT_HOME=~/.kit` from the server they run under, so an unbound
build run from one uses production state unless the run sets `KIT_HOME`.

When working from a development worktree, do not launch a development daemon,
replace or restart the existing daemon, or open/migrate the production `~/.kit`
database without explicit user authorization. A normal `kit` invocation may
start or replace a daemon. Follow `.agents/skills/worktree-development/SKILL.md`
before running a development build against a Kit home; keep ordinary access to
existing sessions on their current server when compatible.

## Design language

Kit's UI design language is documented in `.agents/skills/design/SKILL.md`. All
TUI and macOS UI work must preserve its surface hierarchy, palette, layout,
interaction, and component conventions unless a new decision explicitly changes
it.

The TUI is written in Ard with Cooper in `apps/cli`
([ADR 0035](docs/adrs/0035-build-the-terminal-client-with-ard-and-cooper.md)),
and releases build the `kit` executable from it. The maintained clients are the
TUI, the macOS app (`apps/macos`), and the iPhone app (`apps/ios`). The
macOS and iPhone apps share
`apps/apple/KitShared`; a change there is a change to both, so build and
test both.

## Architecture rules

- The Go server is authoritative for sessions and shared state.
- Maintained Kit clients consume server/session-client contracts; they do not
  import the droids runtime, SQLite implementations, or concrete server internals.
- The agent runtime is the external, application-neutral
  `github.com/akonwi/droids` module, required at a tagged release in `go.mod`
  and `apps/cli/go.mod`
  ([ADR 0104](docs/adrs/0104-consume-droids-as-an-external-module.md)). Make
  runtime changes in that repository and release them before Kit adopts them;
  never commit a local `replace` of it.
- `internal/auth` owns machine-managed provider credentials. Keep auth files
  private, locked, atomically replaced, and generation-checked.
- Runtime, persistence, protocol, client, and renderer types have distinct
  owners and are projected explicitly.
- Do not introduce process-global cwd or active-session state.
- Multiple sessions may run concurrently; serialize mutation within a session.
- Subagents are supervised concurrent executions with durable state and mailbox
  delivery.
- Built-ins are compiled Go packages. Custom plugins are child processes using
  the public RPC protocol.
- Preserve canonical wire values and validate both sides of every process or
  network boundary.
- When adding or changing session API capabilities, follow
  [`docs/api-development.md`](docs/api-development.md) so the contract, public
  Go client, generated OpenAPI, Swift client, compatibility decision, and
  validation remain aligned.
- Create packages to enforce meaningful ownership/dependency boundaries, not
  merely to hold shared types.
- Once an interface is accepted, implement through it rather than bypassing it
  for expediency.
- Record architectural decisions under `docs/adrs/`. Record all outstanding and
  deferred work as GitHub issues in `akonwi/kit`, labeled `core`, `tui`, or
  `macos` and added to the Kit project; do not maintain work lists in the
  repository.
- Write ADRs as descriptions of the proposed or accepted target state and its
  rationale. Do not narrate previous implementations or historical state in an
  ADR; put necessary historical comparisons in migration documents, issues,
  or commit history instead.

## Go conventions

- Follow standard Go style and keep exported identifiers documented.
- Thread `context.Context` through blocking work.
- Make goroutine ownership, cancellation, and channel closure explicit.
- Prefer bounded queues and concurrency over unbounded goroutine creation.
- Follow `.agents/skills/go-concurrency/SKILL.md` when writing, reviewing, or
  debugging concurrent code, `-race` reports, or flaky timing tests.
- Keep SQLite transactions short and preserve foreign-key enforcement.
- Keep the release build CGO-free unless an ADR explicitly changes that goal.

## Testing conventions

- UI presentation tests must assert the visible content, style, geometry, focus,
  or interaction that is expected. Prefer exact expected rows, cells, snapshots,
  and state transitions so each test documents the intended experience.
- Ard unit tests normally live beside the code they cover. Use a separate test
  file when the scenario is complex or needs a dedicated harness; do not add
  unit tests for simple code without meaningful behavior to protect.
- Do not define presentation behavior by asserting that unwanted text, glyphs,
  or styles are absent. Use negative assertions only when a test explicitly
  captures a discovered regression.

## Commit conventions

Use Conventional Commits, preferably `type(scope): summary`. Common types are
`feat`, `fix`, `refactor`, `docs`, `test`, `chore`, `perf`, `build`, and `ci`.

## Validation

For Go changes, run:

```sh
gofmt -l .
go build ./...
go vet ./...
go test ./...
```

`gofmt -l .` must print nothing outside ignored `ard-out/` build output. Also
run `go test -race ./...` for changes to daemon, session, subagent, plugin, or
other concurrency-sensitive code when the platform supports it.

`apps/cli` is a separate Go module and Ard project that builds the released
`kit` executable. `command_line.ard` builds its command tree, its commands
are Ard under `command_line/`, and its interactive flow runs in `main.ard`
([ADR 0088](docs/adrs/0088-move-the-command-line-into-ard.md)). For changes
there, run the checks listed in `apps/cli/README.md`, including its smoke
tests of the built `kit` when a change touches the daemon's lifecycle,
`kit acp`, or how Kit.app's kit runs an installed Kit Server.

For macOS app changes, run the tests with `xcodebuild` as
`apps/macos/README.md` shows; `swift test` doesn't run that suite reliably.

For iPhone app changes, run its unit tests and the UI test scripts for the
flows you touched, against an isolated server built from the same commit, as
`apps/ios/README.md` shows. An iPhone build works only with a server on its
session protocol, so a TestFlight build from a `main` with a new protocol
ships with the CLI release that has it.

For TypeScript plugin helper changes, run `bun install` and `bun run check`
in `sdk/plugin`, and see `sdk/plugin/README.md`. Bun is a development
dependency only and must not become a user runtime requirement.

Before publishing a release, follow `.agents/skills/release/SKILL.md` and
report material limitations honestly. Open issues track future work; they
are not automatic release blockers.
