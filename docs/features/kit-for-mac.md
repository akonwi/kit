# Kit for Mac's server and kit command

Kit for Mac includes the `kit` command and the Kit server of one CLI release,
and updates them when it updates itself
([ADR 0076](../adrs/0076-include-the-kit-server-in-the-macos-app.md)).
This page covers this Mac's server and the `kit` your shell runs. Servers on
other machines keep their own installations.

## The server on this Mac

When Kit for Mac launches, it installs its Kit server in `~/.kit/server` and
starts it under launchd when no server runs. A server that already runs, such
as one Homebrew's `kit` started, keeps running, and the app uses it while its
protocol matches.

`~/.kit/server/Current` leads to the version that runs, and `~/.kit/server`
keeps at most two versions. After the app updates, the server keeps running
the old version until it restarts. Settings › Servers shows the Kit Server
panel:

- **Kit Server X is ready: restart to use it** offers **Restart Server…**,
  which says how many sessions are working or waiting on you before it
  restarts.
- **Restart automatically when idle**, off by default, restarts it once no
  session is working or waiting on you. It never restarts a server another
  `kit` started.
- When the server doesn't start, the panel says why and offers **Open Server
  Log** and **Try Again**.

An update, a launch, or reconnecting never restarts the server just because
a newer version waits; only you or **Restart automatically when idle** do.

## Set up Kit

Kit for Mac checks two things on launch: this Mac's server runs the version
the app installed, and a new login shell's `kit` is the app's. When either
isn't true, the Set up Kit checklist appears once, over the main window after
your windows have reopened. **Later** closes it; it stays in Settings ›
Servers until both are done. Quitting while it is open shows it again on the
next launch.

**Server** names the running server and what started it, such as *Kit
0.67.0, started by Homebrew's kit*. **Restart Now…** asks inside the item,
with the sessions it would stop, then starts the app's version.

**Command line** names the `kit` your shell finds and offers one action.
Each asks first, in an alert that lists the command it runs, the link it
makes, and the line it adds to which file:

| What your shell runs | Action | What it changes |
| --- | --- | --- |
| Homebrew's `kit` formula | **Switch to Kit's kit…** | Runs `brew uninstall akonwi/tap/kit`, links `~/.local/bin/kit`, and adds the `PATH` line when needed |
| Another copy, such as a release archive's `kit` | **Use Kit's kit…** | Moves that file to the Trash and links Kit's `kit` in its place |
| Another copy in a folder Kit can't write | **Install kit Command…** | Links `~/.local/bin/kit` and adds the `PATH` line when needed |
| No `kit` | **Install kit Command…** | The same |

**Kit › Install kit Command…** offers the same action while your shell's `kit`
isn't the app's.

Each link leads to `~/.kit/server/Current/Kit Server.app/Contents/MacOS/kit`,
so it keeps working as the app updates. At `~/.local/bin/kit`, Kit replaces
only a link it made. Another file there stays, and the item says so, unless
it is the `kit` your shell runs and you chose **Use Kit's kit**.

When `~/.local/bin` isn't on your login shell's `PATH`, Kit appends this line
to `~/.zprofile` for zsh, or to the profile bash reads first
(`~/.bash_profile`, `~/.bash_login`, or `~/.profile`):

```sh
export PATH="$HOME/.local/bin:$PATH" # Added by Kit
```

It adds the line once and leaves the rest of the file as it was. For other
shells, add `~/.local/bin` to `PATH` yourself. When Homebrew fails, the item
shows its last lines of output and the command to run in a terminal.

After an action, Kit checks again from a new login shell and shows the item
as done, or why it still isn't.

Terminals, Kit for Mac's terminal tabs included, run your login shell's
`kit`. Until Set up Kit links Kit's, that is another `kit`, which can be too
old for Kit Server after an update that changes the protocol. Once it is
done, every new terminal runs the `kit` that matches the server.

Development and channel builds of Kit for Mac never show the checklist or
change your `kit`, shell profile, Homebrew installation, or Trash.

### Undoing it

- Remove `~/.local/bin/kit`, and the line ending in `# Added by Kit` from
  your profile.
- A `kit` that **Use Kit's kit** replaced is in the Trash.
- `brew install akonwi/tap/kit` reinstalls the formula. Remove
  `~/.local/bin/kit` first if it comes earlier on your `PATH`.

## `kit update`

The `kit` included in Kit for Mac doesn't update itself. `kit update` says
that Kit for Mac updates it and opens the app. See
[Updates and release notes](releases.md).

## Homebrew

The `kit-app` cask installs Kit for Mac and links `$(brew --prefix)/bin/kit`
to its `kit`. When Homebrew's `kit` formula is installed, the cask leaves the
formula's link in place, and Set up Kit offers to switch. Homebrew adds the
link only when it installs or reinstalls the cask, not when the app updates
itself.

Uninstalling, reinstalling, or upgrading the cask stops the server Kit for
Mac installed, but only while no session is working or waiting on you, then
removes `~/.kit/server` once nothing runs from it. Otherwise both stay, and
Homebrew says to stop the server with `kit server stop` first. Sessions and
settings in `~/.kit` stay, and the app installs its server again when it next
launches.

Homebrew upgrades the cask with `brew upgrade --greedy`, and with a plain
`brew upgrade` when the installed app is older than the cask, unless
`HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS` is set.
