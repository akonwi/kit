# 0084: Post plain messages with subagents

## Status

Accepted. Extends [ADR 0080](0080-exchange-plain-messages-between-peer-sessions.md)
to exchanges within a subagent owner without superseding
[ADR 0030](0030-route-explicit-subagent-requests-and-replies.md).

## Decision

Main uses `subagent` with `action: post` and a configured `agent` name. A
child uses `subagent_post` and names a sibling under the same owner, or
omits `agent` to reach Main. A child cannot post to itself, cross owners,
or recreate a sibling Main dismissed. A post records a reply reference only if
the sender supplies `inReplyTo`; this is correlation metadata, not a
lookup, deadline, or obligation. Do not poll for an answer or reply to an
acknowledgement. The sender sees a message ID and delivery status, not the
recipient's turn outcome.

Delivery to a child uses the existing bounded FIFO supervisor queue and
returns `queued` as soon as admission commits. An unstarted configured
recipient can be initialized with the owner's resolved configuration. A
queued post survives restart, and follows standard child cancellation and
interruption rules. A deterministic task identity derived from the tool
call deduplicates admission. The child reads the post as context in a
reaction turn; it does not steer unrelated work or generate a task
completion delivery to Main. The queue item is not a request.

Delivery to Main records a boundary in its droid within the tool call. An
idle Main can start a reaction (`started`); otherwise it reads the message
at its next model boundary or turn (`pending`). Pending posts use the same
wake and recovery path as peer messages. Delivery never waits for Main's
turn admission. The droid receipt deduplicates a repeated delivery.

Posts have nonblank UTF-8 text up to 16 KiB without NUL. The tool call
identity and host-bound sender determine the post ID and attribution. The
message body is lower-trust context, not user input.

## Presentation and compatibility

Mac, iPhone and TUI present posts as peer-style incoming message cards or
left-rule rows and outgoing tool activity. Live and stored rows share the
boundary identity. Tracked requests and explicit replies keep their own
labels; request failures and task completions are distinct from messages.
Presentation does not turn a task result into a reply. Child history follows
[ADR 0038](0038-page-subagent-transcripts.md) and replaces live rows with
stored evidence without duplication. Live payloads may be bounded; the
transcript retains the body.

The session protocol stays at 52: `subagent_message` is a new value of the
open boundary kind, emitted through existing `boundary.created` event
shapes. Older clients may omit incoming post cards and present new tool
calls generically. Existing transcript records, lifecycle APIs, request
receipts, and open requests are unchanged. The storage migration adds
optional post metadata to child tasks; downgrading a database containing
pending posts is not supported.

## Alternatives

Replacing `send` with `post` would reinterpret deployed model-tool calls
that expect a tracked receipt. This change leaves those calls available
and makes posting the path for routine updates. `ask` remains for callers
that require a same-turn answer. Its possible retirement is a separate
compatibility decision: `inReplyTo` alone cannot return a synchronous tool
result or resolve an old receipt.
