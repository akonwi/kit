# 0053: Classify compaction failures

## Status

Moved to [droids ADR 0012](https://github.com/akonwi/droids/blob/main/docs/adrs/0012-classify-compaction-failures.md) with the runtime
([ADR 0104](./0104-consume-droids-as-an-external-module.md)). The text
as accepted here is at [0053 in Kit commit f2ea6aa8](https://github.com/akonwi/kit/blob/f2ea6aa85281a2b3958f581cce95417329abd790/docs/adrs/0053-classify-compaction-failures.md).

## Kit

### Where the reason lives

- **Persisted.** Droids records the reason on the durable `compaction.failed`
  event and on the error of a turn that compaction failed. The turn record
  survives restarts, so `GET …/turns/{turnID}` explains the failure after a
  reconnect or a server restart.
- **Live.** A failed `compaction.completed`, inside or outside a turn,
  carries `compactionFailureReason` and no error text. A failed
  `turn.completed` carries `compactionFailureReason` when compaction failed
  the turn, alongside its usual error message.
- **Turn status.** `TurnInfo` and `PromptOutcome` carry
  `compactionFailureReason` on a failed turn.
- **Operations.** `compactSession`, and `configureSession` when a model change
  needs compaction, answer a failed compaction with HTTP 422 and the error code
  `compaction_failed`, whose details are `{"reason": …}`. A compaction
  refused as busy or conflicting, or canceled by its request or a closing
  session, is not answered as `compaction_failed`; its live event still
  carries the reason.

The server maps an undeclared reason to `internal_error` before it sends it,
and checks every event against the rules clients apply. Clients reject a
reason they do not declare, and a reason on any other event or on a turn that
did not fail. Failures recorded without a reason remain unclassified: a turn
keeps its stored error message, and a live failure projects as
`internal_error`.

### What never crosses

The reason is the only explanation that leaves the server. Provider messages
and HTTP bodies, provider error codes and request IDs, credentials, prompt and
summary content, and Go error text stay in the server log.

### Clients

Clients word each reason themselves. The terminal client and print mode share
one table, and the macOS app keeps its own with the same sentences. A failed
turn reads "Context compaction failed." followed by the reason's sentence. A
failed explicit compaction or model change shows the sentence, and the macOS
app offers Retry only for reasons that might not repeat: not for
`summary_truncated`, `policy_stop`, or `not_adaptable`.

### Consequences

- Users see why compaction failed without provider text reaching any client.
- Session protocol 50 carries the reason. The `compaction_failed` code replaces
  `unprocessable` for these operations, and `compaction.completed` no longer
  carries an error message; both are part of protocol 50's breaking change.
- Adding a reason is a protocol change, because clients decode the vocabulary
  strictly.
- A compaction outside any turn is explained live and in its operation's
  response; snapshots do not keep a history of past compaction failures.
