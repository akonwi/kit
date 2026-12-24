# Kit

Kit is a native coding agent for macOS and Linux with a terminal UI, headless
commands, durable sessions, concurrent subagents, and language-neutral process
plugins. Windows is not supported.

Kit is implemented in Go, with its terminal client written in
[Ard](https://ard.run). Its architecture is recorded in
[`docs/adrs/0001-native-go-architecture.md`](docs/adrs/0001-native-go-architecture.md),
and outstanding work is tracked in [Kit issues](https://github.com/akonwi/kit/issues).

## Architecture

- one Go executable for the CLI, daemon/server, agent orchestration, and TUI
- a reusable public [`droids`](./droids) agent runtime, importable as
  `github.com/akonwi/kit/droids` and seeded from
  [`github.com/akonwi/droids`](https://github.com/akonwi/droids)
- a native terminal client in [`apps/cli`](apps/cli), written in Ard with the
  [Cooper](https://github.com/akonwi/cooper) terminal UI toolkit
- SQLite for authoritative session/runtime state
- JSON-RPC child processes for custom plugins written in any language

Kit stores data under `~/.kit` by default. Set `KIT_HOME` to an explicit
isolated location when developing or testing.

## Installation

On Apple Silicon Macs running macOS 15 or newer, install Kit for Mac. It
includes the `kit` command and the Kit server, and keeps them up to date:

```sh
brew install --cask akonwi/tap/kit-app
```

Or download `kit_macos-vX.Y.Z_darwin_arm64.zip` from the newest `macos-v`
release. On first launch, its Set up Kit checklist offers to move this Mac's
server and `kit` command over from Homebrew's formula or another copy, and to
put `kit` on your shell's `PATH`, asking before each change. See
[Kit for Mac's server and kit command](docs/features/kit-for-mac.md).

On Linux, Intel Macs, Macs without the app, and SSH hosts, install the CLI
and server with Homebrew:

```sh
brew install akonwi/tap/kit
```

Kit for Mac starts a server on an SSH host only when you add that host or
choose Start Server, as `kit attach` does, and never updates it.

Kit for Mac and the CLI have independent version numbers. Each one tells you
when a newer release is out. Kit for Mac updates itself and the `kit` it
includes, and `kit server update` installs newer Kit Servers on the same
session protocol between app releases; `kit update` installs the newest CLI
everywhere else. See [Updates and release notes](docs/features/releases.md).

## CLI

```sh
# Start the native TUI, resuming this directory's latest usable session:
kit

# Choose an exact session, force a new saved session, or work temporarily:
kit --session <long-or-short-id>
kit new --name "Focused work"
kit --temp
kit sessions

# Run one headless turn. Piped stdin is prepended to the prompt:
kit print "Continue the latest session for this directory"
kit print --model openai/gpt-4o-mini "Say hello"
cat changes.diff | kit print --temp "Review this diff"

# Serve the Agent Client Protocol for an editor such as Zed (the editor runs it):
kit acp

# Attach to another Kit home's running server, by path or saved name:
kit attach ~/.kit-dev
kit servers add dev ~/.kit-dev
kit attach dev
kit attach          # pick from saved servers

# Pair with a server on another machine (link from `kit server pair` there):
kit servers add vps https://kit.example.ts.net/pair#…
kit attach vps --cwd ~/src/app

# Attach to a host over SSH; Kit starts its server and forwards a port:
kit attach me@devbox
kit servers add devbox me@devbox

# Pair another device with this server, and manage paired devices:
kit server pair
kit server devices

# Inspect the complete command tree and operate the local daemon:
kit --help
kit server status
kit server restart

# Log the server in to OpenAI Codex with a headless device flow:
kit auth login openai-codex
kit auth status
kit auth logout openai-codex
```

A normal `kit` invocation starts the native terminal client. It
starts or discovers the daemon, offers OpenAI, Anthropic, OpenCode Zen,
OpenCode Go, SubQ, and Google Gemini API-key login plus OpenAI Codex and
Claude Pro/Max subscription login when credentials are
missing, resumes the latest usable session
for the selected working directory, and restores its persisted transcript snapshot. `kit sessions` opens a bounded
primary-screen session manager before transitioning to the normal TUI for an
opened session. `--temp` uses an in-memory session that is disposed when its
foreground command exits. Logins run on the server, which stores the
credentials ([provider login](docs/features/provider-login.md)). Claude
subscription login relays the browser's localhost redirect to the server; if
that redirect cannot be received, the login dialog accepts the authorization
code instead. New sessions started without `--model` use the server's default
model ([server settings](docs/features/server-settings.md)).

Print mode creates and resumes droids sessions through the local session-client
boundary, writes only final assistant prose to stdout, and keeps diagnostics on
stderr. `kit acp` serves the [Agent Client Protocol](docs/features/acp.md) on
stdin and stdout, so editors such as Zed can open Kit sessions. Codex can derive account and expiry metadata from
its access token; `OPENAI_CODEX_ACCOUNT_ID`, `OPENAI_CODEX_ID_TOKEN`,
`OPENAI_CODEX_FEDRAMP`, and Unix-millisecond `OPENAI_CODEX_EXPIRES_AT` are
available when explicit metadata is needed. `ANTHROPIC_OAUTH_TOKEN` supplies a
managed Claude subscription access token. `OPENCODE_API_KEY` enables both the `opencode/*` OpenCode Zen catalog through
`https://opencode.ai/zen/v1` and the `opencode-go/*` catalog through
`https://opencode.ai/zen/go/v1`; models are routed to Responses, Chat Completions,
Anthropic Messages, or Google's Interactions API according to their models.dev metadata, which the server keeps fresh ([model catalog](docs/features/model-catalog.md)). `GEMINI_API_KEY`, or
`GOOGLE_API_KEY`, enables the `google/*` Gemini catalog through Google's
Interactions API. `SUBQ_API_KEY` enables the `subq/*` Savant catalog using
SubQ's Chat Completions endpoint at `https://api.subq.ai/v1`; use
`subq/subq-savant-latest` or a reviewed versioned model. SubQ is also available
through standard API-key login ([SubQ provider](docs/features/subq-provider.md)).
Without explicit provider environment credentials, the
daemon uses the locked, atomic `~/.kit/auth.json` store and
persists refresh-token rotations. Provider environment is read only at daemon
startup, takes precedence over the file store, and refreshes only in memory, so
restart the daemon after changing it. Stored login/logout generations are
observed without restarting the daemon.

## Development

Kit requires Go 1.27 or newer. Building the `kit` executable from `apps/cli`
also requires the [Ard](https://ard.run) compiler; see
[`apps/cli/README.md`](apps/cli/README.md). The Go CLI and daemon do not
require a JavaScript runtime.

```sh
gofmt -l .
go build ./...
go vet ./...
go test ./...
```

The macOS client lives in [`apps/macos/`](apps/macos/).

Pull-request CI selects jobs from the paths changed by the PR. When a job
starts reading files outside its own component, update the
[routing rules](.github/scripts/pr-checks.sh) and
[their tests](.github/scripts/test-pr-checks.sh). Release and deploy workflows
use their own triggers.
