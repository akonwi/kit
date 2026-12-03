# Peer messages instead of peer queries: research

This is an exploration, not a decision. It was checked against Kit at
`89892ca7` (session protocol 52, released in v0.69.1). It asks whether the
peer queries of
[ADR 0014](../adrs/0014-route-durable-peer-session-queries.md) can become plain
messages, delivered as droids context boundaries, without the durable inbox
of issue #131. The proposal it led to is
[ADR 0080](../adrs/0080-exchange-plain-messages-between-peer-sessions.md).

## Summary

- **Both directions are already boundaries.** A query reaches its recipient as
  a `peer_query` boundary, and its result returns to the sender as a
  `peer_result` boundary. The machinery around them exists for two rules: the
  recipient's turn is bound to the request and its final text becomes the
  reply, and a route check refuses cycles.
- **droids already delivers a pending boundary the way a message needs.**
  `Droid.Inform` records it durably and idempotently by receipt ID. Any turn
  consumes every pending boundary when it starts and at each model boundary
  (`startTurnLocked`, `prepareModelBoundary`), and a turn can't finish while
  one is pending. An idle droid needs `React` or `ReactTo` to start a turn.
- **Dropping the two rules removes all shared state.** The recipient droid's
  pending boundaries and receipts are the durable queue and the deduplication.
  No table, request states, scheduler, worker pool or scan loop remains.
- **The cycle check is the only loop guard today.**
  [ADR 0040](../adrs/0040-do-not-limit-autonomous-turn-chains.md) lists
  "peer-query cycle rejection, thread depth, and cross-session hop count" as
  the bound on peer work. Plain messages need an explicit replacement or an
  explicit decision to rely on guidance and the user's abort.
- **The wire change is small.** The only API surface is the
  `peer_query.changed` session event, which no client reacts to. The
  `SessionEvent` union is open, so dropping it needs no protocol bump.
  `peer_message` boundaries ride the existing open `boundaryKind` string.
- **Clients don't show incoming peer messages.** The browser and Apple
  clients draw no row for a `peer_query` or `peer_result` boundary, so a
  query-started turn has no visible trigger. Apple shows `subagent_inbox`
  boundaries as rows, which is the closest precedent. The
  tool-call presentations of `peer_session` know `inspect`, `wait` and request
  states and need updating.

## What peer queries do today

```
sender turn                      Kit server                         recipient
───────────                      ──────────                         ─────────
peer_session send ─▶ SendPeerQuery: route/cycle check,
                     AdmitPeerQuery (peer_session_queries, queued)
                     wakePeerQuery ─▶ worker (≤16), mailbox slot
                                      wait until recipient idle
                                      ClaimNextPeerQuery (processing)
                                      Inform peer_query boundary ───▶ pending
                                      React("peer:"+id) ────────────▶ bound turn
                                      BindPeerRecipientTurn
                                      … turn settles …
                     completePeerRun: final text → result (completed/…)
pending ◀── Inform peer_result ◀──── deliverPeerResult
peer_session inspect/wait ─▶ poll the table (≤30 s)
```

| Piece | Where | Exists because of |
| --- | --- | --- |
| `peer_session_queries` table, 6 indexes, 8 states, generations | `internal/storage/migrations/0005_peer_queries.sql`, `internal/storage/peer_queries.go` (349 lines) | reply binding, inspect/wait |
| Per-recipient workers, 5 s scan, startup recovery | `internal/session/peer_queries.go` `StartPeerQueries`, `scanPeerQueries`, `runPeerQueries` | holding a query until the recipient is idle |
| `BindPeerRecipientTurn`, `peerRequest` on the run, `completePeerRun` | `peer_queries.go`, `manager.go` `launchAdmittedRunLocked` | reply binding |
| `Route`, `HopCount`, `PeerQueryByRecipientTurn` | `SendPeerQuery` | cycle check |
| `inspect`, `wait` actions, `threadId`, `precedingRequestId` | `internal/peer/tool.go` | request state |
| `peerActive`, `peerAdmissionCounts` | `manager.go`, `model_deletion.go` | deletion waits for in-flight requests |
| `archived` → `recipient_archived` update | `internal/storage/sessions.go` | queued requests outliving the recipient |
| `EventPeerQueryChanged` / `peer_query.changed` | `internal/session/events.go`, `api/contract`, OpenAPI, Swift, web schema | request state changes |

The cycle check works only because of the binding: a send made during a bound
recipient turn inherits that request's route, so A→B→A is refused while B is
answering A. Without binding there is no "while answering", so there is no
route to check.

## droids behavior a message relies on

From `droids/sdk_runtime.go` and `droids/sdk_loop.go`:

- **`Inform(message)`** records a pending boundary and one durable receipt per
  receipt ID in one commit. A repeat whose receipts are all held returns nil;
  a partial repeat is an error. It fails with `ErrBusy` when 64 boundaries
  (`maxPendingBoundaries`) are already pending, whatever their source. It
  never starts a turn.
- **Consumption.** `startTurnLocked` moves every pending boundary into the new
  turn's context, for user prompts, queued follow-ups and reactions alike.
  During a turn, `prepareModelBoundary` does the same before each model call,
  the way steering is consumed. `tryFinishRunSuccess` won't settle a turn
  while boundaries are pending, so one that arrives during the last model
  call still gets a further model call.
- **Paused, waiting (on a user interaction), interrupted** turns are occupied.
  A boundary informed then waits for the turn to resume.
- **Settled turns keep pending boundaries.** Abort, failure and interruption
  don't clear them, so a boundary can be pending on an idle droid.
- **`React(key)`** starts a context-only turn from pending boundaries, is
  idempotent by key, and fails with `ErrBusy` while occupied or compacting and
  `ErrUnsafeContinuation` when nothing is pending.
- **`ReactTo(message)`** records a boundary and starts its turn atomically, and
  records nothing when it can't (`ErrBusy`), as plugin messages use
  ([ADR 0041](../adrs/0041-let-plugins-submit-session-messages.md)).
- Model framing is `[kind from source]` (`BoundaryFraming`).

From Kit:

- A running turn holds its session's `admissionMu` until it settles. A send
  from a turn already holds the sender's, so a send must never wait on the
  recipient's; `TryLock` and a fallback to `Inform` avoid lock-order cycles
  between two sessions messaging each other.
- `informBoundary` (`internal/session/boundaries.go`) already announces each
  new boundary to clients as `boundary.created`.
- Runtimes stay loaded until deletion or a configuration reload. After a
  server restart, a session's follow-up queue and interrupted turn resume
  only when the server next loads it
  ([follow-ups](../features/follow-ups.md)).
- `StopIfIdle` counts queued follow-ups as busy because they will start a
  turn. Pending peer messages on an idle session are the same kind of
  imminent work.

## The proposed model

A send is one tool call. Kit validates it, loads the recipient, and gives it a
`peer_message` boundary:

```
peer_session send ─▶ validate, ID = f(sender, turn, tool call)
                     recipient admission free and idle? ── yes ─▶ ReactTo  → turn started
                                                       └─ no  ─▶ Inform   → pending
                     tool result: delivered (started | pending) or a typed error
recipient settles with a peer message still pending ─▶ React
```

A reply is another send, optionally naming the message it answers. Either side
can message the other at any time.

### Delivery cases

| Recipient when the send arrives | Result |
| --- | --- |
| Idle, admission free | `ReactTo` starts a turn that reads the message. |
| Running a turn | `Inform`; the turn reads it at its next model boundary. |
| Waiting on its user, paused | `Inform`; read when the turn resumes. |
| Settling, compacting, reconfiguring, or a race lost to a user prompt | `Inform`; the next turn reads it, or Kit reacts once the session settles. |
| Queued follow-ups | `Inform`; the follow-up's turn reads it. |
| 64 pending boundaries | Tool error: recipient full. |
| Archived, deleted, being deleted, temporary, self | Tool error. |

The last two rows are the only failures. They are known synchronously, so the
send's tool result can carry them without a later boundary.

### Waking a recipient that settles with a message pending

A boundary informed while a turn is busy is read by that turn unless the turn
ends first: aborted, failed, interrupted, or finished in the instant before
`Inform`. Something must then start a turn. Options:

1. **Hook on settle and on load.** When a run, context operation or runtime
   transition ends, and when a runtime loads, Kit checks for pending
   `peer_message` boundaries and reacts. No shared state. After a server
   restart, delivery resumes when the session next loads, like follow-ups and
   interrupted turns. A send itself loads its recipient, so only work already
   pending at restart waits.
2. **A wake index.** A shared-store row per recipient with possibly unread
   messages, deleted once droids reports them consumed, plus a startup scan.
   Restart-proof without a load, at the cost of a table and a scan, which is
   most of what this change removes.

Option 1 is consistent with how follow-ups already behave across restarts.

### A server stop during a send

A send loads its recipient, so a recipient that isn't loaded is no gap. The
gap is a server stop while the send's tool call runs. droids never re-runs a
tool call cut off mid-run: the call is left `executing` without a result,
resuming reports `ErrUnsafeContinuation`, and Kit aborts the turn
(`continueDroidToTerminal`). The message arrived if the recipient's store
recorded it before the stop. Options:

1. **Accept at most once.** The sender's model sees an interrupted call and
   may send again, so the recipient may get the message twice.
2. **Resumable tools in droids.** A tool opts in to being re-run after an
   interruption. A send whose ID comes from the sender's turn and tool-call
   IDs is idempotent through the recipient's receipts, so the re-run
   delivers it exactly once and returns the real result.
3. **A sender-side outbox** in the shared store, written before delivery,
   deleted after, and replayed by a startup scan.

After a **user abort**, reacting at once would start a new turn the moment the
user stopped one. The alternative is to leave the message pending until the
session's next turn, which the user is about to start anyway, and to react
only after other settles.

### Runaway loops

Without the route, A and B can exchange messages without end, for example by
acknowledging each other's acknowledgements. Options:

| Option | Loop guard | Conflict with ADR 0040 |
| --- | --- | --- |
| Guidance only | Tool description and system prompt: replies are optional, never acknowledge an acknowledgement, don't message to say you have nothing to add. The user aborts a runaway pair. | None; ADR 0040 drops the peer bullet. |
| Guidance + `wake: false` | A sender can mark a message as information that doesn't start a turn on an idle recipient. | None, but it only helps when the model uses it. |
| Cap automatic turns per pair | After N peer-message turns between two sessions without user input, messages still arrive but stop starting turns. | Direct: ADR 0040 rejects turn counts and stranded boundaries. |
| No wake for replies | A message with `inReplyTo` never starts a turn. | Partial; it strands answers a sender is waiting for. |

ADR 0040's argument applies here too: any count stops legitimate work, such as
a coordinator session and its workers, at an arbitrary point.

### Eligibility and limits

Today: the tool is installed only for persistent sessions; discovery and send
exclude self, temporary, archived and deleting sessions; a message is at most
16 KiB. The droids pending-boundary bound (64 per conversation, shared by all
sources) is the only queue bound that remains. Per-sender and per-recipient
queue bounds, hop count, thread depth and retention have nothing left to
bound.

### Migration

- **Storage.** A migration drops `peer_session_queries` and its indexes; the
  archive path stops updating it. Terminal results already reached senders as
  `peer_result` boundaries in their transcripts, so no history is lost there.
- **In-flight requests at upgrade.** Queued requests haven't reached their
  recipients; processing ones have a recipient turn whose final text would
  have become a reply. Options: drop them; deliver a final `peer_result`
  boundary telling each sender its query was dropped; or convert queued ones
  into peer messages. Peer queries are short-lived and rarely in flight
  across an upgrade.
- **Tool.** `peer_session` keeps `discover` and `send`; `send` gains
  `inReplyTo` and loses `threadId` and `precedingRequestId`; `inspect` and
  `wait` go. Recorded transcripts keep their old tool envelopes, so client
  presentations must still render old `inspect`, `wait` and request states.
- **Wire.** Drop `peer_query.changed` from `api/contract`, the server, the
  OpenAPI document and generated Swift and TypeScript. The union is open
  (ADR 0072), so clients on either side of the change skip a kind they don't
  know. No route or snapshot member changes. The compatibility gate may need
  an exception for the removed variant. No protocol bump.
- **Clients.** `PeerSessionPresentation` (Apple), `toolpresentation`
  (terminal) and `tools.ts` (browser) title `send` as "Ask session" and show
  request states; they should present a sent message. Showing incoming
  `peer_message` rows, as plugin messages are shown, is optional and new for
  every client.

### Subagents

[ADR 0030](../adrs/0030-route-explicit-subagent-requests-and-replies.md)
subagent requests have the same shape as peer queries plus explicit replies,
an inbox, deadlines and parent-only `ask`. They live inside one session's
supervisor, with a different store and lifecycle. Moving them to messages is
a separate change with its own migration; nothing in this one depends on it.

### Prompt and tool guidance

`internal/systemprompt/prompt.go` says to "use peer_session to consult" a
`#[session:<id>]`. The tool description promises request IDs and waiting.
Both need the new semantics: a send delivers a message and returns at once;
answers, if any, arrive later as peer messages in this conversation; don't
poll or wait; reply only when asked something or when the sender needs the
information.
