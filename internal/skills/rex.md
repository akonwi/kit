---
name: rex
description: Use Rex, the terminal multiplexer on this machine, to run commands in panes the user can watch and take over, read their output, and be called back when a long job ends. Use when the user mentions Rex, panes, or tabs, or wants a long-running or interactive command they can see.
---

# Rex in Kit

The `rex` command on this machine is:

```sh
REX={{rex}}
```

Run it as `"$REX" …`, since it may not be on `PATH`.

## Start with Rex's guide

Run `"$REX" skill show` and follow it for Rex's commands and options. It comes
from the installed Rex, so it matches that version.

Pass `--autostart=false` to every command. If Rex isn't running, tell the user
instead of starting it.

## Where you run

Your commands run on the Kit server, not in a Rex pane, so parts of Rex's guide
don't apply as written:

- Ignore `REX_SESSION` and `REX_BLOCK` in your environment. They come from
  wherever the Kit server started, not from where the user is.
- You have no pane of your own, so "here" and "beside you" name nothing. Find
  the user's Rex sessions with `"$REX" ls --json`, and ask which to use when
  more than one could fit.
- Open panes with `--focus=false` unless the user asked to see one, so you
  don't move their focus.
- Rex starts a pane's command with the login shell's environment, not yours.
  Pass any variable the command needs with `env`:
  `"$REX" run --autostart=false --focus=false -- env NAME=value command`.
- Close the panes you opened once you no longer need them. Don't close or type
  into other panes unless the user asks.

## Long jobs

To run a long job and hear when it ends, don't use a pane: run it with
`bash` and `background` set to a key for it. The call returns at once, and
the job's outcome arrives later as a `[task_result]` message. Open a Rex pane
for a command only when the user wants to watch it or work in it.
