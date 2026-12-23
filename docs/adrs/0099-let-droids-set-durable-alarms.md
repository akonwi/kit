# 0099: Let Droids set durable alarms

## Status

Accepted

## Decision

Applications opt in by opening a Droids alarm scheduler on a dedicated SQLite
file and registering its tools. A droid can set, list, and cancel its own
alarms. Set accepts a delay and a note, with an optional fixed repeat interval.
Normal tool policy applies. The scheduler owns timers and alarm records; the
Droid runtime and conversation store retain their existing roles.

A firing asks the host for the target Droid, reopening it if needed. The
scheduler uses `EnqueueBoundary` to hand off the note to the same durable FIFO
as user follow-ups. The item starts a separate turn when it reaches the head
of the queue and the Droid is idle. It is external context, not a user prompt,
steering, or approval. A busy Droid does not delay handoff unless its queue is
full. Restored queues use the application's normal `StartQueue` supervision.

A recurring alarm that is overdue fires once, then returns to the original
cadence at the first future occurrence. A stable boundary ID for each
occurrence makes retries after queue admission idempotent if the Droid's store
is durable. Alarm cancellation cannot undo a successful handoff; the host can
withdraw an item that is still in the follow-up queue.

## Rationale

Alarms should wake conversations even if they were unloaded, but only the
embedding application knows how to load and supervise its conversations. The
optional scheduler makes timing and restart semantics reusable without putting
a host lifecycle inside the Droid runtime. Nothing starts the host process
while it is offline.

## Kit integration

Kit Server opens one scheduler in its own home and enables the tools for
persistent primary sessions. It loads the target through the session manager
and follows alarm turns through the ordinary queue follower. Alarms appear as
existing boundary events and context records, not composer drafts or user
messages. Deleted and archived sessions no longer receive alarms. The server
closes its scheduler before tearing down session runtimes.
