# 0047: Give development builds an isolated Kit home

## Status

Accepted

## Context

`~/.kit` is production state: the database, credentials, attachments, settings,
daemon discovery, locks, and logs. AGENTS.md and the worktree-development skill
require every development invocation to set `KIT_HOME` explicitly, but that rule
depends on a person remembering it every time — in a test run, a manual build, a
shell from yesterday, or a new CI job.

A plain `kit` invocation can discover, start, or replace the daemon that owns
that state. A development build that forgets `KIT_HOME` therefore does not fail
loudly; it reads and migrates a live database it was never meant to see, and two
independently evolving builds can end up sharing one database. The failure is
silent and unrecoverable.

The environment cannot be trusted to name a deliberate home either. A Kit server
sets `KIT_HOME` to its own home for every process it starts, so every agent's
shell under the installed Kit carries `KIT_HOME=~/.kit`, as does every program
that shell launches, including a development app opened with `open`. A
development build that honors `KIT_HOME` is one inherited variable away from
production, and nothing can tell that inherited value from one a person typed.

Isolation must therefore not depend on discipline. The binary should know whether
it is a development build and, when it is, choose state that cannot collide with
production — while leaving every explicit choice to the operator.

## Decision

A build is bound to a channel, and the channel is the whole decision.

`internal/version` carries `Channel`, and the channel decides which variable
names a home. A build with **no channel** resolves an explicit home, then
`KIT_HOME`, then `~/.kit`; `KIT_HOME` is how tests, containers, and multi-home
machines choose its state. A build **bound to a channel** resolves an explicit
home, then `KIT_DEV_HOME`, then its isolated home:

```
~/.local/state/kit/<channel>/home
```

A bound build ignores `KIT_HOME`, so the home an agent's shell inherits never
reaches it. `KIT_DEV_HOME` is the deliberate override: Kit never sets it for the
processes it starts, and a server started under launchd is not given the
starter's, so it is present only where a person or script chose it, such as a
scratch home for one run. A bound build that ignores a `KIT_HOME` naming
neither `~/.kit` nor its own home says so on stderr, since that value was
probably meant for it; the inherited `~/.kit` is ignored quietly. The explicit
home is internal: a server is started with its home as an argument.

The layout is identical on macOS and Linux; Kit's supported systems are
single-user developer machines, and one path keeps the home predictable when
moving between them. A channel is the namespace, so a worktree that needs its own
state names one at build time (`--define channel=NAME`); `dev` is the usual name
for everyday isolated development. A build that names no channel is unbound.
Channels are validated as a single path segment so a channel can never escape
the state directory.

The resolved home is a derived path, never created by resolution: `Resolve`
selects, and a directory appears only when a command needs it, exactly as `~/.kit`
does today.

Because a channel-bound home is not the familiar one, it is always visible.
`kit version` and `kit server status` report the home such a build resolves, so
nobody has to guess which state a binary owns.

The macOS client follows the same rule. `SharedSettingsStore.home` and daemon
discovery resolve through one `DevHomeResolver`. A GUI app opened from the Dock
or Finder gets no shell environment, so a development bundle is bound to a
channel at build time (`KIT_MACOS_CHANNEL=NAME build_and_run.sh`), which writes
the channel's home into the bundle's `Info.plist` as `KitDevHome`. A bundle
carrying that key resolves `KIT_DEV_HOME`, then that home, and ignores
`KIT_HOME`, which `open` passes from its caller's environment. A bundle without
it, including every release, resolves `KIT_HOME`, then `~/.kit`, like an unbound
CLI build. The development scripts also launch a bound bundle without
`KIT_HOME`. The app runs its included kit with both variables set to its home,
so a bound and a release kit each read the one meant for them. Development
bundles keep their own bundle identifier, so development preferences and window
restoration also stay separate.

## Consequences

- A build bound to a channel cannot read or migrate production state by
  forgetting one variable: `~/.kit` is not its default at all.
- Two builds that need separate state take different channels instead of racing
  for `~/.kit`.
- Themes saved in a channel's home persist across rebuilds, and a channel's
  own home keeps its credentials in a directory every channel shares
  ([ADR 0102](./0102-share-credentials-among-development-homes.md)), so
  isolation does not mean reauthenticating every time.
- Naming a channel is the only act that opts a build into isolated state, and it
  is a build-time choice made deliberately. A production release names nothing
  and behaves exactly as it always has: its build command is unchanged, and the
  release smoke test asserts that a published binary reports no channel home.
- An unbound build still resolves `~/.kit`, so an ordinary `go test ./...` or a
  locally built binary without a channel is unchanged.
- An agent's shell, which inherits its server's `KIT_HOME`, cannot point a
  bound build at that server's home, from the CLI or through `open`.
- Tests and CI keep explicit `KIT_HOME`, since test binaries and release builds
  name no channel. A bound build run in a scratch home takes `KIT_DEV_HOME`;
  `KIT_HOME` does nothing for it.
- Consoles, containers, and service managers that run a development build in a
  different `HOME` get a different isolated home, which is the intended answer.
