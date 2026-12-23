# 0091: Run bash commands as background tasks

## Status

Accepted. Extends the `bash` tool and the shell execution model of
[ADR 0072](0072-share-shell-executions-with-every-attached-client.md), and
delivers outcomes through the context boundaries and wake path of
[ADR 0080](0080-exchange-plain-messages-between-peer-sessions.md), whose wake
worker it widens. Amends
[ADR 0028](0028-hard-delete-persisted-sessions.md) and
[ADR 0071](0071-let-a-session-delete-its-child-sessions.md) for sessions with
running tasks.

## Context

A model often starts work that outlasts a reasonable tool call: a test
suite, a build, a deployment, a long download. A `bash` call blocks its turn
until the command ends or times out. The model either waits, holding the
session busy, or arranges its own callback, which requires a terminal
multiplexer, the session ID, the right Kit home and build, and a retry loop,
and arrives as a prompt from the user.

Some providers offer asynchronous tool calls, where a call stays pending
across responses and its result arrives later under its original call ID.
That is specific to a provider and model, and constrains ordering,
compaction, forks and model changes.

The Kit server already runs shell commands outside turns. A direct composer
command runs on the server in its own process group, which a watcher stops if
the server dies. It is stored in durable shell history, announced to every
attached client, can be aborted, and joins the conversation as a context
boundary when it settles. droids records context boundaries idempotently by
receipt, and Kit starts a reaction turn for a boundary when the session is
idle; a busy session reads it at its next model boundary.

## Decision

### A background task is a bash command that outlives its tool call

The `bash` tool accepts `background`, a key the model chooses for the task,
such as `tests` or `build:web`. A key is 1–64 bytes of ASCII letters,
digits, `.`, `_`, `:` or `-`. The shell, working directory,
`KIT_SESSION_ID` and command size are the same as for a foreground command.
`timeout` is optional and, unlike a foreground command's, has no default.

The model names a task by its key everywhere: in `tasks` and in the task's
outcome. A key names at most one running task in a session. Starting a task
under the key of a running one is a tool error that names it. A key whose
task has settled can start a new task.

A background call starts the command and returns at once. Its result is the
task, not the command's output:

```
Started task "tests" in the background. Output: <log path>
```

The result's details carry the key, the task ID, and the log path.

The `bash` tool's description says how background tasks work: the call
returns at once, the outcome arrives later as a `[task_result]` message for
the key, the model shouldn't poll or sleep for it, and `tasks` reads the
output. Neither the call's result nor the outcome repeats this.

A background call is an ordinary `bash` call. Tool policy, tool
confirmation and plugin interceptors see it with its arguments, including
`background`, before it runs, and a policy that covers `bash` covers it.
Starting a task does not approve anything else.

### Starting a task

Kit gives each task an ID, `task_…`, derived from the session, turn and
tool-call IDs. Clients and the session API address tasks by ID. The model
addresses tasks by key, and by ID only to reach an earlier task under a key
that has since run again.

A task moves through `starting`, `running`, and one terminal status. Kit
stores the whole request (ID, session, key, command, working directory and
timeout) as `starting` before it launches the process, then marks it
`running`. The database allows one task in `starting` or `running` per
session and key, so two calls with the same key can't both start.

A replayed call returns the task it started. A call whose ID matches a task
with a different key, command, working directory or timeout is a tool
error. A task found `starting` when the server starts never launched, or
launched without being recorded, and becomes `interrupted`.

The process belongs to the session manager, not to the tool call or turn.
Kit launches it under a context the manager owns only after the call has
passed policy, confirmation and interceptors. Cancelling the call before
the task is stored as `starting` starts nothing; once it is stored, aborting
the call or the turn doesn't touch the task.

Only persistent sessions run background tasks, including sessions that
another session started. Kit gives the capability to the `bash` tool of
those sessions' runtimes alone, and the tool checks at execution that the
calling conversation is that session. In a temporary session or a subagent
conversation, which share the session's `bash` tool, `background` is a tool
error and foreground commands work as before.

### The outcome is new context, not a pending tool call

The call that starts a task completes normally, and the provider never holds
an open call for it. When the task ends, Kit records a context boundary of
kind `task_result` in the session's droid, with the task ID as its ID and
the key as its source. It reports the outcome and carries none of the
command's output. The model reads it framed as `[task_result from tests]`:

```
Task "tests" (go test ./...) exited with status 1 after 4m12s.
```

The text names how the task ended: an exit status, a signal, a timeout, a
cancellation and by whom, or an interruption. The boundary's details carry
`version` 1, `taskId`, `key`, `command`, `status`, `exitCode`, `signal`,
`startedAt`, `completedAt`, and `logPath`.

The model reads output with `tasks`, so it arrives as an ordinary tool
result, as a foreground command's does. Nothing links the outcome to the
starting call except the key. It needs no provider support and works with
every model.

### The `tasks` tool

Sessions that can start background tasks have a `tasks` tool with three
actions:

- `list` finds the session's tasks with the filters below and returns one
  page of them, each with its ID, key, command (shortened to 256 bytes),
  status, start and end times, exit code or signal, and log path.
- `result` takes a `key` or an `id`. With a key it reads the most recent
  task under it. It returns the task's outcome with the last 8 KiB of its
  output at most, cut at a line or character boundary, and the log path. For
  a running task it returns its status and how long it has run, without
  output.
- `cancel` takes a `key` or an `id` and stops that task while it runs.

The model reads the whole log with `read`. The tool offers no wait.

### Listing tasks

The `list` action and the session API's task listing share one query. Every
filter is optional, and filters combine with AND:

| Filter | Matches |
|---|---|
| `keys` | any of the given keys exactly |
| `keyPrefix` | keys that start with it, such as `build:` |
| `query` | a substring of the key or the command, ignoring ASCII case |
| `state` | `running` or `settled` |
| `outcomes` | any of `succeeded`, `failed`, `timed_out`, `cancelled`, `interrupted` |
| `startedAfter`, `startedBefore` | the task's start time, RFC 3339 |
| `settledAfter`, `settledBefore` | the task's end time, RFC 3339 |

A task in `starting` lists as running. `succeeded` is a command that exited
with status 0, and `failed` one that exited with another status or was
killed by a signal it didn't receive from Kit.

Results are ordered by start time, newest first, or oldest first with
`order: "oldest"`, and ties by ID. A request asks for a page of `limit`
tasks, 20 by default and at most 100, and gets an opaque `cursor` for the
next page when there is one. A cursor holds its position in the order, so
tasks that start while a client pages through don't repeat or shift
results. A malformed filter or cursor is an error that names it.

The session API adds two filters the tool doesn't offer: `sessionIds`,
which lists tasks across the named sessions or, when omitted, every
session's, and `delivered`, which matches whether a task's outcome has been
delivered. The tool always lists only its own session's tasks.

### Cancelling

`cancel` resolves a key to a task ID once and acts only on that task, so a
repeated or replayed cancel never reaches a later task under the same key.
It records the intent to cancel against its tool call, sends TERM to the
task's process group, then KILL after 5 seconds, and returns once the task
settles, with its outcome.

A task settles once. Kit moves it to a terminal status in one guarded
update, and the cancellation and the command's own exit race for it. When
the cancellation wins, the status is `cancelled` and the `cancel` result
reports it. Once the turn that made the call has ended, Kit looks for that
result in the conversation: if it is there, Kit marks the task delivered,
so no `task_result` follows; if the turn ended without it, for example
because it was aborted, the `task_result` is delivered. When the command's
exit wins, `cancel` returns that outcome and its
`task_result` is delivered as usual. When no task under the key is running,
`cancel` returns the most recent one's outcome and changes nothing.

A person stopping a task from a client cancels it the same way, and its
`task_result` names them.

Kit stops a task by its process group. A process that leaves the group,
for example with `setsid`, isn't stopped and isn't tracked. A task's record
describes the command Kit started.

### Delivery

When a task settles, the session's wake worker records its outcome as a
pending boundary (`Inform`):

- **If the session can start a turn now**, the worker starts a reaction turn
  that reads it.
- **Otherwise** a running turn reads it at its next model boundary, and a
  queued follow-up's turn when it starts.

The session's wake worker starts a turn whenever the session can start one
and holds any pending boundary that Kit delivers: peer messages, subagent
posts and task outcomes. It keeps starting turns until none is pending, so
outcomes don't accumulate on an idle session. Pending boundaries reach the
droid's limit of 64 only while the session is busy.

The task record is an outbox. Its `delivered` flag means the session's droid
durably holds the boundary, not that a model has read it. Delivery is at
least once, and the droid accepts each task's boundary once:

1. Kit calls `Inform` with the task ID as the boundary's ID.
2. After an error, Kit checks whether the droid holds the boundary's
   receipt, since an operation that reports failure may have recorded it.
3. Once the droid holds it, Kit sets `delivered` if it isn't set.

A server that stops between the droid recording the boundary and Kit setting
`delivered` delivers it again, and the droid drops the repeat by its
receipt. An outcome that can't be recorded yet, because the droid holds 64
pending boundaries or the server stops, is delivered again when the session
loads, when a turn ends, and when the wake worker drains pending boundaries.

A delivery holds a count on its session, as a peer message does. Deletion
refuses to start while one is held, and no delivery starts once deletion
has begun.

Turns that outcomes start run with the session's model, tools, interceptors
and policy. Kit does not limit the tasks or turns that follow one another
([ADR 0040](0040-do-not-limit-autonomous-turn-chains.md)); the user stops a
loop by aborting a turn and cancelling its tasks.

### Lifecycle

Reloading the session, changing its model or working directory, compacting
it, or aborting a turn does not touch its tasks. A task keeps the working
directory it started in.

| Event | Status |
|---|---|
| The command exits | `completed`, with its exit status |
| Its timeout, if any, passes | `timed_out`; the process group is stopped |
| The model cancels it | `cancelled`; the outcome is the `cancel` result |
| A person stops it from a client | `cancelled`; its outcome is delivered |
| The session is deleted | stopped; records and logs are removed with the session |
| The server stops or restarts | `interrupted`; its outcome is delivered when the session next loads |

Kit has no operation that archives a session. One that is added cancels the
session's running tasks, as deletion does, and records their outcomes
without starting a turn.

A background task has no timeout unless its call sets one, within the
`bash` tool's existing maximum. Without one, it runs until it exits or is
cancelled, so a long-lived process such as a development server can run as
a task.

Kit doesn't limit how many background tasks a session or the server runs at
once, as [ADR 0086](0086-do-not-cap-running-subagents.md) doesn't limit
running subagents. Tasks don't share the one direct composer command a
session runs at a time.

### Forks

A forked session inherits the conversation up to its fork point, which
includes `task_result` boundaries recorded before it, pending ones too. It
inherits no task records and no running processes. Outcomes recorded after
the fork go only to the session that started the task.

### Restart

A running task counts as work when the server decides whether it is idle
enough to restart, so an idle restart or update waits for it.

A server that stops refuses new tasks, cancels every task's context, waits
for each process group to exit and each terminal status to be stored, and
then closes its stores. Each task it stopped is `interrupted`. After a
crash, the watcher that every command runs with stops the process group,
and on startup Kit records every task still `starting` or `running` as
`interrupted`. Their outcomes are delivered when each session loads, like
any undelivered outcome.

### Deleting a session with running tasks

Deleting a session with running tasks cancels them, and requires the
person's confirmation. A delete request that doesn't confirm cancelling
tasks is refused with a conflict while tasks run. A client that lists the
session's running tasks, before deleting or after a conflict, asks the person
and repeats the request with that confirmation, which covers whatever tasks
are running when deletion begins.

A model deleting its child sessions
([ADR 0071](0071-let-a-session-delete-its-child-sessions.md)) says in the
approval it already asks for which children have running tasks. The
approval confirms cancelling them.

### Logs

A task writes its combined output to a log in a directory for its session
under the server's Kit home: directories `0700`, files `0600`, opened
without following symbolic links. Kit derives every log path; no request
names one. A log is capped at 64 MiB, like a foreground command's captured
output.

A task's record and log last as long as its session, so listing reaches
every task the session has run. Kit removes them when the session is
deleted.

### Clients and protocol

The session API gains:

- `task.started` and `task.completed` events, session-scoped like the bash
  events, each carrying the task without its output;
- a `tasks` snapshot member listing running tasks, then settled tasks whose
  outcomes are undelivered, at most 100, with `moreTasks` when it leaves
  some out, which a client then reads by listing;
- listing tasks with the query above, across sessions or within some, and
  cancelling one by ID;
- reading a task's log from a byte offset, at most 64 KiB per request, as
  base64 bytes with the next offset, the log's size, and whether the task has
  settled, so a client can follow a running task;
- an optional confirmation on session deletion that running tasks may be
  cancelled, refused otherwise with the existing `conflict` code while tasks
  run.

Reading the log by offset is for clients only. Every maintained client shows
a background `bash` call as a task with its key and status, shows a
`task_result` as a transcript row with the outcome and a way to open the log, and lets
the person stop a running task.

Each addition is a new event kind, a new top-level snapshot member, a new
operation, or an optional input, which clients tolerate under ADR 0072, and
the conflict uses the existing error code and body. The session protocol version
doesn't change. The OpenAPI compatibility check against the latest release,
described in [`../api-development.md`](../api-development.md), must agree. If
it reports a breaking change, this decision is reopened before the protocol
version changes. The contract, Go client, OpenAPI document and Swift clients
change together, as that document describes.

### Rex log viewers

With Rex workspace panes enabled, a newly started task opens a split to the
right of the terminal client without taking focus. If a tiled block already
touches the client’s right edge, the split opens below the lowest such
block in the same window. The split closes when its
reader reaches the end of the settled log. Clicking a task chip opens the
exact run in Rex; a replay opened after settlement stays until the user
closes it. Kit falls back to its built-in log tab when Rex placement is
unavailable. Kit never starts Rex. Unlike the managed workspace panes in
[ADR 0067](0067-place-workspace-views-in-rex-panes.md), task blocks aren't
closed when their launching client exits.

The block runs a log-only client, not a shell. It attaches to the existing
server using the same Kit home or remote attachment route and credentials,
then reads byte ranges for the exact session and task IDs. Closing the block
ends only the reader. The operation needs no session API change.

## Consequences

### Positive

- The model can start long work and keep going, or end its turn, without a
  terminal multiplexer, a callback command or a retry loop.
- Outcomes reach the session that started the task, and no other, as
  context rather than as user prompts.
- Command output reaches the model only as tool results.
- Every provider and model supports it, and nothing pends across responses.
- Tool policy and interceptors apply to background commands as to any
  `bash` call.

### Trade-offs

- An outcome can arrive during a busy turn and redirect it.
- Reading a failure's output takes the model one more tool call.
- Tasks don't survive a server restart. An idle restart waits for them, and
  one that doesn't wait interrupts them.
- An outcome pending when the server stops waits until its session loads.
- Task logs, up to 64 MiB each, take disk space until their session is
  deleted.
- Nothing limits how many processes a session's tasks run. The person
  sees every running task and can stop it.
- Work a command moves out of its process group isn't stopped or tracked.

## Alternatives considered

### Provider-native asynchronous tool calls

Rejected for now. They depend on a provider and model, need pending-call
state across responses, and complicate compaction, forks and model changes.
A task gives the same benefit with ordinary calls.

### A completion notice that commands post to their session

Rejected. A command would need the server's build, home and session ID, and
its notice would describe an unverified process. Running the task on the
server makes its identity, outcome and output known.

### Output in the outcome

Rejected. An outcome can start a turn on its own, and output in it would
reach the model as context rather than as a tool result. Reading output
with `tasks` keeps it in the form every other command's output takes.

### A separate tool for background commands

Rejected. Policies and interceptors written for `bash` wouldn't apply to it.

### Background composer commands

Rejected. A session runs one composer command at a time, and composer
commands settle in sequence. Background tasks run concurrently and settle in
any order, so they are their own records, run with the same runner.

### Surviving server restarts

Deferred. Detached processes with exit status files would let tasks outlive
the server, at the cost of reattaching to processes Kit no longer
supervises.

## References

- [0028: Hard-delete persisted sessions](0028-hard-delete-persisted-sessions.md)
- [0040: Do not limit autonomous turn chains](0040-do-not-limit-autonomous-turn-chains.md)
- [0071: Let a session delete its child sessions](0071-let-a-session-delete-its-child-sessions.md)
- [0072: Share shell executions with every attached client](0072-share-shell-executions-with-every-attached-client.md)
- [0080: Exchange plain messages between peer sessions](0080-exchange-plain-messages-between-peer-sessions.md)
- [0086: Do not cap running subagents](0086-do-not-cap-running-subagents.md)
