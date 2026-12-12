# 0076: Include the Kit server in the macOS app

## Status

Accepted. Supersedes the external-server requirement of
[ADR 0029](0029-distribute-native-macos-app-separately.md). Amends
[ADR 0045](0045-connect-clients-to-local-ssh-and-network-servers.md) so the
app starts its own home's server, and amends
[ADR 0048](0048-check-for-updates-from-each-client.md) for a `kit` that the
app installs.

## Context

On a Mac, Kit has two parts: the native app, and `kit`. `kit` is both the
terminal client and the server that owns `~/.kit`. Sessions run in the
server, so the app is useless until a compatible server runs, and a client
and server attach only when their session protocols match exactly.

When the two install and update independently, every breaking release needs
three actions in the right order: update the app, update `kit`, and restart
the server. Skipping one leaves tabs on an incompatible-server state.

A server inherits the environment of the process that started it. The bash
tool, direct shell commands, and MCP stdio servers inherit it from the
server. That environment has to look like the user's login shell: `PATH`
with Homebrew and language toolchains, proxy settings, and the system
services a GUI session reaches, such as the DNS resolver and the keychain.
A server started from a detached shell outside the user's GUI session
can't resolve hostnames.

The server has no live handoff. Stopping it cancels running turns and
pending interactions. Sessions themselves are durable and reopen on the
next server.

Rex's macOS app solves the same problem: a GUI app paired with a CLI that
is also the server. This decision follows its model.

## Decision

### Kit.app contains Kit Server

`Kit.app/Contents/Helpers/Server.kit` is a helper bundle:

- `Contents/MacOS/kit` is the `kit` executable the CLI release publishes
  for `darwin_arm64`, unchanged except for its signature.
- Its `Info.plist` names the bundle identifier `com.akonwi.kit.server`, the
  name **Kit Server**, `LSUIElement`, the release version and source commit,
  and the privacy usage descriptions that programs run by sessions can
  trigger.
- It is signed inside-out with Kit's Developer ID, hardened runtime, a
  secure timestamp, and the entitlements those programs need, then
  notarized and stapled with the app.

The extension isn't `.app`, so Launch Services never registers a second
application inside Kit.app. The installed copy is named `Kit Server.app`,
because macOS presents privacy permissions under an application's name.

Kit Server is its own responsible process. macOS attributes privacy
decisions for the server and every program it runs to **Kit Server**,
whether the app or a terminal started it.

The bundle adds about 65 MB to Kit.app and about 19 MB to its download.
Like the app, it is Apple Silicon only.

### Installed versions per home

A home's server runs from an installed copy, never from inside Kit.app. A
home holds at most two versions: the one that runs, and one newer version
waiting for a restart.

```
<home>/server/Versions/<X.Y.Z>/Kit Server.app
<home>/server/Current -> Versions/<X.Y.Z>
```

The running server executes from its version's directory, so a newer
version is installed beside it rather than over it.

- **Installing** copies an included Kit Server into `Versions/<X.Y.Z>` when
  that version isn't there and is newer than `Current`. The copy is written
  beside its destination and renamed into place, replacing any older
  waiting version. A release app checks that the copy satisfies Kit's
  Developer ID code requirement. Installing never touches `Current` or a
  running server.
- **Starting** a server takes the newest installed version, points `Current`
  at it under the startup lock, removes the version it replaced, and
  launches `Current`. A start therefore never runs a version older than one
  already installed. Starting with a waiting version is how a server
  upgrades.

Kit.app installs its included Kit Server on every launch. The `kit` inside
Kit.app (see [The `kit` command](#the-kit-command)) installs it too when it
runs before the app ever has.

A `kit` outside Kit.app (Linux, an Intel Mac, a Mac without the app) keeps
staging a copy of itself as the home's daemon executable, as it does today.
In a home that has installed versions, such a `kit` starts the newest
installed version when it is at least its own version, and otherwise
refuses to start a server and says to update Kit for Mac. In either
direction, an older `kit` never replaces a newer server. A development
build outside the installed versions starts itself, as development needs.

### The server runs under launchd on macOS

On macOS, `kit` starts a server as a per-user launchd agent in the user's
GUI domain (`gui/<uid>`). A Mac reached over SSH with nobody logged in to
its desktop has no GUI domain; there `kit` starts the server as a detached
process, and the server still reads the login-shell environment.

- The label is `com.akonwi.kit.server.<hash of the home path>`, so each
  home, including each channel and test home, has its own agent. `kit` only
  bootstraps, stops, or removes the label of the home it resolved, so a
  development or test server never touches another home's agent.
- The job description is written to `<home>/run`, bootstrapped, and removed
  when the server exits. The job is neither a login item nor kept alive: it
  runs from the moment something starts it until it is stopped.
- Its program is `Current`'s `kit` (or the staged executable outside an
  installed home) with `__server --home <home>`. Its output goes to the
  home's server log. It is given the starter's environment, except the
  starting command's session identifier.
- The existing startup and lifetime locks still serialize starts, so the
  app and any number of terminal clients can race to start one server.

Running in the GUI domain gives the server the same system services as
applications, whether it was started by Kit.app or by a terminal.

### The server reads the login-shell environment

On macOS, a starting server reads the user's login-shell environment itself
before it serves anything, whoever started it:

- It runs the user's login shell (the account's shell, else `$SHELL`, else
  `/bin/zsh`) as `-l -i -c`, so both profile and rc files apply, with a
  command that writes the environment NUL-separated (`/usr/bin/env -0`) to
  a private file, so nothing rc files print is mistaken for it. The shell
  runs in the user's home directory in a new session with no controlling
  terminal and its input closed, so an rc file that prompts reads
  end-of-file instead of waiting. Its process group is killed when it
  exits, so nothing its rc files started is left running.
- The result is laid over the environment the server was started with. The
  shell's values win, so every server finds the same tools; variables only
  the starter set, such as an API key exported in one terminal, still reach
  the server. Kit's own variables keep the values they were started with.
- The shell has 10 seconds. If it times out, exits non-zero, or prints no
  environment, it is killed. The server then starts with
  launchd's environment, with `/opt/homebrew/bin`, `/opt/homebrew/sbin`, and
  `/usr/local/bin` added to `PATH`. It records the failure in its log and
  reports it in server status, and clients show it as a server warning. The
  next start tries again.

A server has one environment for all its sessions.

### Kit.app starts and replaces its own server

- On launch, Kit.app installs its included Kit Server, then starts its own
  home's server when none is running. Its own home is `~/.kit`, or the
  channel home of a channel-bound Kit Dev. It never starts, stops, or
  replaces a server in another home or on another machine.
- **Version skew.** Kit never replaces a newer server with an older one. When
  the running server is older than the newest installed version, that
  version is waiting. Settings › Servers says **Kit Server X.Y.Z is ready:
  restart to use it** and offers **Restart Server**. A newer running server
  is used as it is, and when its protocol differs, the tabs ask to update
  Kit.app.
- **Restart Server** says how many sessions are working or waiting on the
  user before it restarts, because a restart stops them. It then stops the
  server and starts the waiting version.
- **Restart automatically when idle** is a setting, off by default. When it
  is on and a version is waiting, the app asks the server to stop only if
  idle. It retries when activity ends and never stops a server with work
  running. When a restart doesn't bring up the waiting version, the app
  doesn't retry that version on its own. A server too old to stop only when
  idle is never restarted automatically, nor is one that doesn't run an
  installed Kit Server version. The app names the server process it
  checked (`kit server restart --if-idle --pid N`), so a server started
  since then keeps running.
- When the waiting version speaks another protocol, the running server
  can't serve this app. Tabs on this Mac's server then show **Kit Server
  needs a restart to finish updating**, with the same count and **Restart
  Server**, instead of instructions to update and restart `kit` by hand.
  Sessions on the old server keep running until the user restarts it.
- A running server that `kit` started as a detached process, such as one
  started before Kit included its server, is treated like any other running
  server, except that it never restarts automatically. It keeps running,
  and it moves to launchd only when the user restarts it. Launching the
  app never stops it.

The app's own update (ADR 0048) is unchanged: it replaces Kit.app when the
user relaunches or quits. On the next launch, the new Kit.app installs its
Kit Server and the waiting-version rules above apply.

### Stopping only when idle

The server has a shutdown-if-idle operation (`POST /v1/shutdown/if-idle`)
beside its shutdown operation. A server is idle when no session is working
or waiting on the user, which is the condition the session activity
operation reports, and nothing else a stop would lose is running: a turn or
command in a temporary session, or queued prompts that will start a turn.
The check and the stop happen in one step: work that starts while the
server checks makes it check again, a server where work keeps starting is
busy, and once it stops it refuses new work. Checking never makes other
work wait. A server that isn't
idle keeps running and answers with a conflict whose details count the
working and waiting sessions.

It is a separate operation rather than an argument of shutdown, so a server
that predates it refuses the request instead of stopping regardless.

The authenticated health operation reports the same count, and a warning
when the server couldn't read the login-shell environment. Health is read
before compatibility is known, so an app can show the count for a server
with another protocol. A server without the count is shown as possibly
busy. The additions are optional fields and a new operation, so they don't
change the session protocol.

### The `kit` command

Every `kit` link Kit makes runs the home's `Current` executable, so once the
login shell's `kit` is Kit.app's, a terminal client always matches the
running server, even after Kit.app updates and before the server restarts.

- Kit.app installs the `kit` command with **Install kit Command**, in its
  menu, in Settings › Servers, and in the setup checklist (see
  [Moving to the included server](#moving-to-the-included-server)). It is
  offered only while the login shell runs Homebrew's formula, or finds no
  `kit` and Kit's link isn't installed yet. That covers a ZIP install, and a cask install that Kit.app updated in place, since
  Homebrew adds an auto-updating cask's links only when it installs the
  cask. It links `~/.local/bin/kit` to the home's `Current` `kit`, and
  replaces only a link it made.
- Terminal tabs in Kit.app run the login shell's `kit`, as any terminal
  does. Kit doesn't put `Current` first on their `PATH`: each tab starts a
  login shell, where `path_helper` and profiles such as `brew shellenv` put
  their own directories ahead of anything inherited, so only a change to the
  shell's own startup would hold, and Kit doesn't patch its terminal's shell
  integration for that. Until the setup checklist links Kit's `kit`, a tab
  may run another `kit`, which can be too old for the server after an update
  that changes the protocol; once it does, every new login shell runs
  `Current`.
- The Homebrew cask links `$(brew --prefix)/bin/kit` to the `kit` inside
  Kit.app. A `kit` inside Kit.app installs its included Kit Server when
  needed, then runs the home's `Current` in its place, with the same
  arguments.
- A `kit` that starts its home's server, after which `Current` points at
  another version, runs that version in its place, so a client never starts
  against a server it doesn't match.
- These links never change when Kit.app updates, because its path and the
  `Current` path stay the same. Every Kit link leads to `Current`, so
  whichever comes first on `PATH` runs the same `kit`.

### `kit` doesn't update itself inside Kit.app

A `kit` inside Kit.app or an installed Kit Server is updated by Kit.app.

- `kit update` says that Kit for Mac updates this `kit`, then opens Kit.app.
- The terminal client's update notice offers to open Kit for Mac instead of
  installing.
- Neither writes inside Kit.app or `<home>/server`.

### Homebrew

- The `kit` formula remains the installation for Linux, Intel Macs, and
  Macs without the app. On Apple Silicon Macs its caveats recommend the
  `kit-app` cask, which includes `kit`.
- Both own `bin/kit`, and Homebrew can't declare a conflict between a cask
  and a formula. A cask installed beside the formula skips its `bin/kit`
  link and leaves the formula's. Moving to the cask means uninstalling the
  formula, which the setup checklist does with the user's confirmation. The
  running server keeps running, and the app uses it while its protocol
  matches. Its next start runs Kit.app's installed version under launchd.
- The cask has no uninstall step. Upgrading, reinstalling, or removing it
  leaves the running server and `<home>/server` alone; the app installs its
  newer server when it launches. The cask's `zap` removes `~/.kit/server`,
  and its caveat says to stop the server first. Homebrew's declarative
  uninstall steps run in a sandbox with a temporary `HOME` and on every
  upgrade too, so a cleanup there would have to be handed or recover the real Kit home
  and could cut off running work during a routine upgrade; leaving the
  server alone is simpler and avoids that.

Servers on other machines, reached over SSH or by URL, still use the formula
or the release tarballs. Kit never installs or updates a server on another
machine.

### Moving to the included server

Kit.app checks two things on launch: this Mac's server runs its installed
Kit Server under launchd, and the login shell's `kit` is Kit.app's. When
either isn't true, the app shows a **Set up Kit** checklist once per
installation, as a sheet over the main window after restored windows have
settled; quitting before dismissing it shows it again on the next launch.
It stays in a Set up Kit section of Settings › Servers until both are
true. Each item shows what it found, the one action that fixes it, and
what that action will do. Nothing runs without the user's confirmation,
nothing runs on launch or when Settings opens, and a failed step says what
failed and how to recover. Development and channel builds of Kit.app don't
offer the checklist or **Install kit Command**, so they never change the
user's `kit` or Homebrew installation.

**Server.** The item names the running server's version and how it was
started, such as *Kit 0.67.0, started by Homebrew's kit*.

- **Restart Now** confirms inside the item with the count of working and
  waiting sessions.
- If the new server fails to start, the item shows the launchd or startup
  error, with **Open Server Log** and **Try Again**.
- While this item is open, Settings › Servers shows it in place of the Kit
  Server panel.

**Command line.** The item names the `kit` the login shell finds. Kit
never edits a shell profile and never removes a file it didn't make; its
only changes are uninstalling Homebrew's formula and linking
`~/.local/bin/kit`. Each action confirms in an alert that lists the command
it runs and the link it makes.

- **Homebrew's formula.** **Switch to Kit's kit** confirms, then runs
  `brew uninstall akonwi/tap/kit` with the login-shell environment, with
  its output shown in the item, and links `~/.local/bin/kit`. When `brew`
  fails, the item shows its last lines of output and the command to run in
  a terminal.
- **Nothing.** **Install kit Command** links `~/.local/bin/kit`.
- **Another file**, such as a release tarball's executable. The item names
  it and asks the user to remove it, then check again.
- When `~/.local/bin` isn't on the login shell's `PATH`, the confirmation
  says so, and the item then shows `export PATH="$HOME/.local/bin:$PATH"`
  to add to the shell's profile, with **Copy Command** and **Check Again**.

The checklist then checks again from a new login shell, and shows each item
as done or with the reason it still isn't.

### Each app release includes a published CLI release

Kit.app and `kit` keep their own versions: the app is `macos-vA.B.C`, and
`kit` is `vX.Y.Z`. Each app release includes one published CLI release: the
newest `vX.Y.Z` tag at or before the app's release commit. That is usually
the CLI release cut from the same commit. An app release without a new CLI
release includes the same `kit` as the app release before it.

An app beta (`macos-vA.B.C-beta.N`, ADR 0078) includes instead the newest
release candidate (`vX.Y.Z-rc.N`, ADR 0079) at or before its commit when it
is newer than that CLI release, so a beta can carry a new session protocol
with that protocol's candidate before the CLI release. Packaging includes a
candidate only as the Kit Server it published as a GitHub prerelease, checked
against GitHub's digest, Kit's Developer ID signature and stapled ticket, and
its signed version, commit and protocol, and only when that protocol is the
app's. The included `kit` reports `kit X.Y.Z-rc.N (<tag commit>)`. An app
release never includes a candidate.

Packaging downloads that release's `kit_vX.Y.Z_darwin_arm64.tar.gz` and
checks it against the SHA-256 digest GitHub reports for the asset. It fails
when GitHub can't be reached or the asset is missing, and never builds `kit`
itself, so the app includes exactly the `kit` that every other installation
of that release runs. It then signs the executable again with Kit's Developer
ID, the hardened runtime, and Kit Server's entitlements. Server.kit's
`Info.plist` carries that version and commit, and Kit.app's carries the
included version as `KitServerVersion`. App release notes name the included
Kit version.
Packaging refuses to build unless all of these hold:

- the CLI release includes Kit Server support, so its `kit` installs and
  runs itself as Kit Server;
- the included `kit` reports `kit X.Y.Z (<tag commit>)` and names no channel;
- the included `kit` speaks the app's session protocol, so an app never
  ships a server it can't use: a protocol change reaches the app only after
  a CLI release carries it;
- the nested bundle and the app verify with Kit's Developer ID, hardened
  runtime, and the expected entitlements, and after notarization Gatekeeper
  accepts both the nested bundle and a quarantined copy of it.

The app still carries no other nested code.

The first release that includes Kit Server keeps the session protocol of
the release before it. Users can then update the app, the server, and the
formula in any order while they move over.

### Development bundles

A Kit Dev bundled to a channel includes a Kit Server built for the same
channel. It installs and starts that server in the channel's home, under
that home's own launchd label. An unchanneled Kit Dev includes no Kit Server,
and it never installs, starts, stops, or restarts a server. A Kit Server
that names a channel is never installed into `~/.kit`, whatever version it
reports.

## Consequences

- An app user installs and updates one thing. Each app update brings the
  server and terminal client it was released with. The only remaining step
  is a server restart, which the user times or delegates to idle time.
- A terminal client always matches the running server, so a waiting update
  never breaks `kit`.
- A breaking release still disconnects Kit.app from the old server until it
  restarts. Removing that requires a server that speaks more than one
  protocol, which this decision doesn't introduce.
- Every server started on macOS runs under launchd with the login-shell
  environment. This applies to servers started by the app and by terminals,
  so tool behavior no longer depends on which terminal started the server.
- Kit.app grows by about 65 MB. Each installed home keeps one or two server
  versions of about 65 MB each.
- Packaging the app requires a published CLI release
  that speaks the app's protocol. The two keep independent versions and
  release cadences.
- The session API gains a shutdown-if-idle operation, and an activity count
  and environment warning in health.
- Intel Macs and Linux keep the formula and tarballs.
