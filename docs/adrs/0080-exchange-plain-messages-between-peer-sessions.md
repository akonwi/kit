# 0080: Exchange plain messages between peer sessions

## Status

Accepted. Supersedes [ADR 0014](0014-route-durable-peer-session-queries.md).
Amends [ADR 0040](0040-do-not-limit-autonomous-turn-chains.md), which no
longer lists peer routing among the bounds on autonomous work, and the busy
sessions of [ADR 0071](0071-let-a-session-delete-its-child-sessions.md).
Research: [docs/research/peer-messages.md](../research/peer-messages.md).

## Context

Persistent sessions work in parallel and need to tell each other things: a
coordinating session hands work to other sessions, they report back, and
sessions that forked from one conversation compare what they found. Each
session has its own droid, transcript and turns, and the Kit server owns
everything that crosses between them.

droids already gives a conversation durable context from outside: a boundary
message, recorded idempotently by receipt ID. An idle droid reads pending
boundaries when Kit starts a reaction turn. A busy droid reads them at its
next model boundary, the way it reads steering, and doesn't finish a turn
while one is still pending. Plugin messages and subagent results arrive this
way.

Coupling a message to a reply makes a conversation between sessions much
more complex than this mechanism. It needs request state, a recipient turn
bound to each request, a scheduler that holds requests until the recipient is
idle, and route tracking to stop a request from coming back to its sender.
Sessions that talk to each other mostly send instructions, reports and
answers. None of these needs a binding to a particular turn.

## Decision

### A message is a boundary in the recipient's conversation

A persistent session sends another persistent session a message with the
`peer_session` tool. The server records it in the recipient's droid as a
context boundary with kind `peer_message` and the sender's session ID as its
source. The recipient reads it as context, never as a user message, and
responds however it judges best. That can mean nothing, a tool call, or a
message back. Kit doesn't bind any turn to a message, wait for a reply, or
treat a turn's final text as one.

A reply is an ordinary send that names the message it answers. Either session
can message the other at any time. Nothing tracks threads, routes or request
states, and the server keeps no record of a message beyond the recipient's
droid store.

### The tool

`peer_session` has two actions:

- `discover` lists eligible sessions, or with `children: true` the caller's
  child sessions, as before.
- `send` takes `sessionId`, `message`, and an optional `inReplyTo` message ID.
  It returns once the message is delivered or refused:

  ```json
  {"action": "send", "message": {"id": "peermsg_…", "recipientSessionId": "session_…", "delivery": "started"}}
  ```

  `delivery` is `started` when the recipient began a turn to read the
  message, and `pending` when the recipient is busy and will read it at its
  next model boundary or turn.

The message ID is derived from the sender's session, turn and tool-call IDs.
`inReplyTo` must be a well-formed message ID. Kit passes it on as
correlation metadata and doesn't check it against any record.

### Delivery

A send is delivered within its tool call. Kit validates the request, loads
the recipient's runtime if it isn't loaded, and then:

- **If the recipient can start a turn now**, Kit records the message and
  starts a reaction turn that reads it, in one droids operation (`ReactTo`).
  Kit can start a turn when no turn, queued follow-up, context operation or
  runtime transition holds the recipient's admission.
- **Otherwise** Kit records the message as a pending boundary (`Inform`). A
  running turn reads it at its next model boundary. A paused turn or one
  waiting on its user reads it when it resumes. A queued follow-up's turn
  reads it when it starts.

The send never waits for the recipient's admission. A turn that sends a
message holds its own session's admission, so two sessions messaging each
other at once would otherwise deadlock.

When the recipient's turn, context operation or runtime transition ends with
peer messages still pending, Kit starts a reaction turn for them. This
happens however the turn ended, including a user abort. A message that
arrives after a turn's last model call is still read this way. Kit also
reacts to pending peer messages when it loads a session's runtime.

A server restart leaves pending messages in the recipient's droid store.
Delivery resumes when the server next loads that session, the same as for
queued follow-ups and interrupted turns. A send loads its recipient, so only
messages already pending when the server stopped wait for a load. A session
with pending peer messages counts as working when the server decides whether
it is idle enough to restart.

A message is delivered at most once. The recipient's boundary receipts drop a
repeated delivery of the same message ID. If the server stops while a send is
running, the sender's turn ends like any tool call cut off mid-run. The
message arrived if the recipient's store recorded it before the stop.
Otherwise it never arrives. The sender's model can't tell which and may send
again.

### What the sender learns

The send's result is the only thing the sender learns. A refused send is a
tool error that names the reason:

| Recipient | Error |
| --- | --- |
| The sender itself, or a malformed ID | invalid |
| Unknown, deleted, temporary, or not persistent | not found |
| Archived | archived |
| Being deleted | being deleted |
| 64 pending boundaries, from any source | full: it has too many unread messages |
| Can't be loaded, or the server is stopping | unavailable |

An invalid message is also refused. That covers a blank or oversized message,
invalid UTF-8, a NUL, and a malformed `inReplyTo`. Kit reports nothing after
delivery. If the recipient's turn fails, the user aborts it, or the
recipient is deleted before it reads the message, the sender isn't told.

### Eligibility and limits

Only persistent sessions have the tool, and only persistent sessions that
aren't archived or being deleted can receive a message. A message is non-blank
UTF-8 without NUL and at most 16 KiB. The recipient's droid bounds pending
boundaries to 64. Kit adds no queue, per-sender limit or retention policy of
its own.

A send holds a delivery count on both sessions for the duration of the call.
Neither session can be deleted while its count is held, and deletion reports
it as busy because a peer message to or from it is being delivered. Deleting
a session removes its unread messages with its droid store.

### Loops

Kit doesn't count or limit the messages two sessions exchange, or the turns
those messages start. Guidance keeps exchanges short. The tool description
and the system prompt say that:

- a send delivers a message and returns at once;
- an answer, if one comes, arrives later as a peer message in this
  conversation, so the model shouldn't poll or wait for it;
- a reply is optional, and is warranted only when the message asks for
  something or the sender needs the information;
- an acknowledgement needs no reply, and a session shouldn't message only to
  say it has nothing to add.

The user stops a runaway exchange by aborting either session's turn. Each
reaction turn's source is visible in the transcript.

### Model context

The recipient's model sees the droids framing `[peer_message from
session_…]`, then:

```
Message peermsg_… from session "<name>" (session_…), in reply to peermsg_…:
<text>
```

Kit omits the reply clause when the message isn't a reply, and makes the name
safe for rendering. The boundary's details carry `version` 1, `messageId`,
`senderSessionId`, the sender's name at send time, `inReplyTo` and the text.

### Presentation

`boundary.created` already announces each new boundary to clients. Every
maintained client shows an incoming `peer_message` as a card titled
"Message from" and the sender's name at send time, or its session ID when it
had none, above the whole message as Markdown. Where a client can open
another session, the sender's name opens it. The card doesn't show the reply
reference, which is for the model. Each client shows a `send` tool call as
"Message session" with its recipient and delivery result: "Delivered", or
"Delivered · busy" when the recipient reads it at its next model boundary.
A refused send is a failed tool call whose error gives the reason. Clients
keep rendering recorded `peer_session` calls from before this change,
including their `inspect` and `wait` actions and request states.

### Wire

The server no longer emits `peer_query.changed`. Kit removes it from the
session contract, the OpenAPI document and the generated clients. The
session event union is open, so clients on either side of the change skip a
kind they don't know, and the session protocol version doesn't change.
`peer_message` is a value of the existing open boundary kind string. The
OpenAPI compatibility check against the latest release, described in
[`../api-development.md`](../api-development.md), must agree. If it reports
the removal or any other change as breaking, this decision is reopened before
the protocol version changes.

### Compatibility

Released clients show nothing for a boundary kind they don't know, and they
don't treat one as an error. That covers Kit for Mac 0.25.x, the iPhone
TestFlight build 20261202.0425, and the terminal, browser and ACP clients of
Kit 0.69.x:

- **Apple** (Mac and iPhone share `KitShared`, unchanged in this respect
  since before both releases): `contextRow` returns no row for an unknown
  kind. That applies to stored transcripts and to `boundary.created`.
- **Browser**: `contextRow` returns no row for an unknown kind, both in
  history and live.
- **Terminal**: a context message projects to `Role::other`, which renders no
  row. `boundary.created` matters to it only for shell commands.
- **ACP replay** replays only plugin message and summary boundaries.

These clients therefore show no row for an incoming peer message, as they
show none for a peer query today. They present a recorded `send` call from
its arguments, titled "Ask session" in the terminal and Apple clients and
"Peer session" in the browser. Apple doesn't decode the new result and shows
its status as "Peer result unavailable". None of them reports an error.

Transcripts keep their `peer_query` and `peer_result` boundaries and their
`peer_session` calls with `inspect`, `wait` and request states. Every
maintained client keeps presenting them as it does now: the boundaries as no
row, and the calls with their recorded action and state. Each client's tests
include a fixture transcript with both boundaries and old calls, and assert
the exact rows it produces.

### Upgrade

Nothing reads or writes the peer query table any more. It stays in the
database, unused, so a server can still be downgraded to a release before
this change. The next migration that Kit needs for another reason drops it.
Queries that are queued or processing when the upgrade lands are abandoned,
and their senders get no result. A
`peer_query` boundary already in a recipient's droid store stays there and
its next turn reads it as context. A recipient turn already running for a
query finishes as an ordinary turn. Earlier `peer_query` and `peer_result`
boundaries stay in transcripts.

### Subagents

Subagent requests and replies keep the model of
[ADR 0030](0030-route-explicit-subagent-requests-and-replies.md). Moving
them to plain messages would be a separate decision.

## Consequences

### Positive

- One tool call delivers a message. Kit has no shared table, request states,
  scheduler, worker pool, scan loop or route to keep consistent with droid
  stores.
- A recipient reads a message during its current work instead of after it,
  so a coordinator's instructions reach a busy session promptly.
- A sender gets delivery failures immediately as tool errors.
- Sessions can report, answer and follow up in any order, which is how
  coordinator and worker sessions behave.

### Trade-offs

- Nothing mechanical stops two sessions from messaging each other without
  end; guidance and the user's abort do.
- A sender learns that a message arrived, never what became of it. It must
  ask for an answer and expect one as a later message.
- A message that arrives during a busy turn can redirect that turn's work.
  That turn's final text may mix the original task with the message.
- A server stop during a send can lose the message, and the sender can't tell
  whether it arrived.
- A message pending when the server stops waits until the recipient's session
  loads again.
- Queries in flight at upgrade are dropped.

## Alternatives considered

### Keep request and reply binding

Rejected. Binding is what requires request state, idle-only scheduling and
route checks, and few exchanges between sessions need a reply tied to a
particular turn.

### A durable inbox with explicit replies

Rejected. An inbox adds list, inspect and reply operations and unread,
replied and expired states. That's more machinery than binding, for the same
exchanges.

### Hold messages until the recipient is idle

Rejected. droids delivers every pending boundary at the next model boundary,
so Kit would have to hold messages outside droids in a queue of its own.

### Cap the turns peer messages start

Rejected for the reasons in ADR 0040. A count stops legitimate work, such as
a coordinator and its workers, at an arbitrary point, and leaves messages
unread.

### Exactly-once delivery across a server stop

Rejected. It needs a sender-side outbox in the shared store, or droids
support for re-running a tool call that was cut off. Either costs more than
an occasional lost or repeated message, which the sender's model can
recover from.

## References

- [0014: Route durable queries between peer sessions](0014-route-durable-peer-session-queries.md)
- [0040: Do not limit autonomous turn chains](0040-do-not-limit-autonomous-turn-chains.md)
- [0041: Let plugins submit session messages](0041-let-plugins-submit-session-messages.md)
- [0071: Let a session delete its child sessions](0071-let-a-session-delete-its-child-sessions.md)
- [0072: Share shell executions with every attached client](0072-share-shell-executions-with-every-attached-client.md)
- [0073: Make droids the unit applications compose](0073-make-droids-the-unit-applications-compose-and-share-conversation-ui.md)
