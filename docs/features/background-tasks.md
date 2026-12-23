# Background tasks

The agent can run a `bash` command as a background task: the call returns at
once, the agent keeps working or ends its turn, and the task's outcome arrives
in the session when the command ends
([ADR 0091](../adrs/0091-run-bash-commands-as-background-tasks.md)).

## Starting a task

A `bash` call with `background` set to a key, such as `tests` or `build:web`,
starts the command as a task under that key and returns its log path. A key is
1–64 ASCII letters, digits, `.`, `_`, `:` or `-`. Only one running task in a
session can have a key; once it ends, the key can start another.

A background command runs like any other `bash` command: in the session's
working directory, with `KIT_SESSION_ID` set, through the same tool policy and
plugin interceptors. It has no timeout unless the call sets one.

Only persistent sessions run background tasks. Subagents and temporary
sessions run commands in the foreground.

## Outcomes

When a task ends, Kit adds a `task_result` to the session's conversation, such
as `Task "tests" (go test ./...) exited with status 1 after 4m12s.` It says
how the task ended and carries none of its output:

- If the session is idle, the outcome starts a turn.
- If a turn is running, the agent reads it at its next model call.

The agent reads output with the `tasks` tool, or the whole log with `read`.
This is new context, not a pending tool call, so it works with every model.

## The tasks tool

- `list` finds the session's tasks and returns a page of them, newest first.
  Filters: `keys`, `keyPrefix`, `query` (part of the key or command), `state`
  (`running` or `settled`), `outcomes` (`succeeded`, `failed`, `timed_out`,
  `cancelled`, `interrupted`), and start and end times. `limit` sets the page
  size, 20 by default and at most 100, and `cursor` continues a listing.
- `result` returns a task's outcome with the end of its output.
- `cancel` stops a running task and returns its outcome; no `task_result`
  follows.

`result` and `cancel` take a `key`, meaning the most recent task under it, or
an `id` from `list`.

## Lifecycle

- Aborting a turn, reloading the session, or changing its model or working
  directory doesn't stop its tasks.
- Deleting a session stops its running tasks, and asks first.
- A running task keeps an idle server from restarting. If the server stops
  anyway, its tasks are interrupted, and their outcomes arrive when each
  session next loads.
- Kit stops a task by its process group. A process that leaves the group
  isn't stopped.

Logs are kept in the Kit home's `tasks` directory, at most 64 MiB each, until
their session is deleted.

## The session API

Clients see tasks through the session API:

- A session's snapshot lists its running tasks and the ended ones whose
  outcomes the session hasn't received, under `tasks`, at most 100, with
  `moreTasks` set when it leaves some out. The `task.started`
  and `task.completed` events carry each change.
- `POST /v1/background-tasks/query` lists tasks across sessions, or within
  those named by `sessionIds`, with the `tasks` tool's filters and a
  `delivered` filter.
- `GET /v1/sessions/{sessionID}/background-tasks/{taskID}/log` reads a task's
  log from a byte `offset`, at most 64 KiB at a time, so a client can follow
  a running task.
- `POST /v1/sessions/{sessionID}/background-tasks/{taskID}/cancel` stops a
  task for the person, and the session's agent reads its outcome.
- Deleting a session with running tasks fails with `conflict` unless the
  request sets `cancelTasks=true`. A client lists the session's running tasks
  and asks the person first.

## Watching in Rex

In Rex, when workspace panes are enabled, new tasks open to the right of
Kit without taking focus. If a tiled block is already directly to the right,
the task opens below it instead. The split follows the running task and closes
when its log is complete. Click a task chip to open its log in Rex. A replay
of a finished task stays open until you close it.

Kit uses its built-in log tab when Rex placement is unavailable. Closing
either viewer doesn't stop the task.

The split reads the task by ID through the same Kit server attachment. It
never runs the task's command or reads the task's log path on the client.
