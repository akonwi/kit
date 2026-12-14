# 0088: Move the command line into Ard

## Status

Accepted. Amends the command-line and Go-bridge parts of
[ADR 0035](0035-build-the-terminal-client-with-ard-and-cooper.md). The server
decision of ADR 0035 is unchanged.

## Context

The `kit` executable is built from the Ard project in `apps/cli`. Its terminal
client is Ard, but the command line around it is Go in `apps/cli/ffi/cli`:
command parsing with Cobra, the headless commands, interactive setup, server
selection, pairing, login, and updates. More Go sits in bridges under
`apps/cli/ffi` and in `internal/` packages that only the command line uses,
such as `daemonctl`, `savedservers`, `serverupdate`, `selfupdate`,
`serverbundle`, `serverfeed`, and `shellenv`.

Ard now imports Go functions with several results as tuples, calls Go function
values and variadic functions, builds Go structs and pointers to Ard values,
selects declarations per platform with `#platform`, and decodes JSON into Ard
structs. Most of that Go can be written in Ard against the same Go standard
library and Kit packages.

Go cannot import Ard. Ard builds generated Go under the ignored
`apps/cli/ard-out/`, which no other Go package can import. A Go package can
therefore move to Ard only when every package that imports it, including
tests, tools, and other modules, is Ard.

The server cannot move this way. `api` and `droids` are public Go APIs, and
`api` depends on 17 `internal` packages. `internal/server` is imported by the
`api` contract tests and by `apps/macos/perf/seed`. The session contract and
OpenAPI document are generated from Go types.

## Decision

### Ard owns the command line

The command line of `kit` is Ard in `apps/cli`:

- Ard builds the command tree with Cobra, as the Go command line does: Ard
  closures are the commands' run functions, and Cobra parses arguments and
  flags and prints help and usage errors. `main.ard` maps results to exit
  codes. Commands, flags, help text, output, and exit codes stay as they
  are; changing one is a compatibility decision of its own.
- Headless commands, interactive setup, server selection, pairing, login,
  and updates are Ard modules.
- The daemon role remains one call into the Go server. Ard owns the process
  around it: arguments, signals, and the exit code.

### Go stays behind contracts

- The server, sessions, persistence, plugins, the agent runtime (`droids`),
  and the public client and contract (`api`) remain Go, as ADR 0035 decides.
- Ard calls Kit's Go packages and the Go standard library directly. Bridges
  under `apps/cli/ffi` exist only for calls Ard interop does not express,
  such as promoted fields, pointers to interfaces, and pointers to pointers.
- A package under `internal/` moves to Ard only after every importer of it is
  Ard. Shared fixtures under `testdata/` stay the reference that other
  clients follow, and the Ard implementation's tests read them.

### Compatibility is proven by fixtures

Before a command moves, its help, usage errors, output, and exit codes are
recorded as fixtures run against the Go implementation, and the Ard
implementation must produce the same bytes. When a command moves, its
recorded cases move to the Ard tests unchanged.

### Only what a process shows is tested through one

Tests run Kit's code in process: the command line with `ard test`, and the
daemon's lifecycle in `internal/daemonctl` against servers it runs in the
test's process. No Go test builds `kit`.

What only a real process shows is covered by smoke tests of the built `kit`
in `apps/cli/smoke`: the daemon a start leaves running and the launcher that
owns it, a restart replacing a daemon another build started, how the kit
inside Kit.app runs the Kit Server it installs, and that `kit acp` writes
only protocol messages to stdout. They start real daemons, so they run only
when asked: in CI after `kit` is built, and before a release.

## Consequences

- The command line is tested with `ard test`. Go tests of code that moves are
  replaced by Ard tests and fixtures, not kept beside it.
- `apps/cli/go.mod` keeps the Go dependencies Ard code imports, including
  Cobra.
- Ard's prefix `not` negates the whole expression to its right, unlike Go's
  `!`. Code moved from Go writes `not` last in a condition or names the
  negated value.
- Code ported from Go is not retired, only moved, unless the port also
  removes behavior or a bridge. Reports of progress count both.
- The server can move to Ard only if Go code can import Ard packages, for
  example through an Ard target that writes an importable Go package into
  the root module, or if its Go importers stop importing it. Either is a
  separate decision.
