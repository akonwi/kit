# 0089: Tell every client when a session is deleted

## Status

Accepted.

## Context

Deleting a persisted session is permanent
([ADR 0028](0028-hard-delete-persisted-sessions.md)). A person may delete a
session from one client, or a model may delete its child sessions
([ADR 0071](0071-let-a-session-delete-its-child-sessions.md)), while other
clients still list the session, show it, run work for it, or keep state for
it: drafts, read marks, window layouts. Each session's live stream
([ADR 0011](0011-use-sse-for-session-events.md)) reaches only clients
attached to that session, and it ends when the session goes, without saying
why.

A client that was not connected when a session was deleted must still learn
of it, and must not mistake other absences for a deletion. The session list
omits archived sessions, which keep their data, and temporary sessions, whose
IDs only their creator knows.

## Decision

### The server event stream

`GET /v1/events` (`streamServerEvents`) is a server-scoped SSE stream
([ADR 0035](0035-describe-server-push-streams-in-the-session-contract.md))
whose one record, `session.deleted`, carries `{"sessionId": …}`. It needs the
same credential and session protocol version as every session route.

- The server announces a persisted session once, when the registry
  transaction that removes its row commits, whether the deletion came from a
  client, a model, or a rollback. Cleanup of the session's stores that fails
  afterwards doesn't withhold the announcement: the session is already gone
  from every list and snapshot. Repeating a deletion to retry its cleanup
  announces nothing.
- A refused deletion announces nothing. Disposing of a temporary session
  announces nothing, so no other client learns its ID.
- The server subscribes before the response starts, so a client that sees
  the stream open hears of every deletion committed afterwards.
- The stream sends nothing on connect and doesn't resume. The server retains
  the most recent 256 deletions for subscribers that haven't read them; a
  subscriber that falls further behind has its stream ended and recovers as
  on any reconnect.

### Looking up missed deletions

`POST /v1/session-deletions/lookup` (`lookupSessionDeletions`) takes 1 to
256 session IDs and returns, in ID order, those that name a deleted persisted
session. It answers from the registry's permanent reservation of deleted IDs,
so a listed ID is proof of deletion; an archived, temporary, or unknown ID is
never listed. A client rejects an answer that names an ID it didn't ask
about.

### Clients

A client watches each server it is connected to. On every connection it opens
the event stream first, then looks up the persisted sessions it knows of, then
follows live records. A lookup that fails proves nothing: the client
reconnects and asks again, and nothing in a failed or unasked batch is judged.

A client tells two things apart:

- **Hiding a row.** A successful list that omits a session hides it; the
  session may be archived. Nothing else is let go.
- **Letting go of a deleted session.** On a `session.deleted` record, a
  lookup that lists the session, or the success of its own deletion, a client
  closes the session's views with the navigation it already has, cancels the
  session's streams and tasks, and forgets what it keeps for the session,
  both in memory and on disk. Letting go is idempotent and scoped to the
  server the notice came from.

Requests in flight when a session is let go can't bring it back. A client
fences each one with its connection generation, which changes when the
server at an address changes, and with a bounded set of that server's
recently deleted IDs. The set is forgotten when the generation changes, and
no result begun under an earlier generation, or before the oldest
remembered deletion, is kept. IDs are never reused, so the set only covers
work in flight.

Something that may write what a client keeps for a session after the
session is let go, such as a closing screen, its composer, or a dictation
still transcribing, holds a claim on the session. Letting go releases every
claim on it, and a released claim writes nothing, however many deletions
follow.

The terminal client quits, saying the session was deleted, when its attached
session is deleted; a single-view client of that session exits.

### Compatibility

Both operations are additive, so the session protocol version doesn't
change. Servers that predate them answer with an unrouted 404, and clients
stop watching that server; they still hide rows a list omits, but let go of a
session only when they deleted it themselves.

## Consequences

- Clients let go of deleted sessions as the deletion happens, including
  sessions they were not watching, and catch up after reconnecting.
- Archiving a session never erases what a client keeps for it.
- Each connected client holds one more long-lived stream per server.
- A client keeps state for sessions deleted through an older server until it
  next deletes them itself or connects to a newer server.

## Related

- [ADR 0011: Use SSE for session event delivery](0011-use-sse-for-session-events.md)
- [ADR 0028: Hard-delete persisted sessions](0028-hard-delete-persisted-sessions.md)
- [ADR 0035: Describe server-push streams in the session contract](0035-describe-server-push-streams-in-the-session-contract.md)
- [ADR 0071: Let a session delete its child sessions](0071-let-a-session-delete-its-child-sessions.md)
