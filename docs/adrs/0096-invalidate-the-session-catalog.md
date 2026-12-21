# 0096: Stream changes to the persisted session catalog

## Status

Accepted.

## Decision

`GET /v1/session-catalog/events` is an authenticated server-scoped SSE
subscription. The record name and payload `kind` agree:

- `session.created` and `session.updated` carry a complete `session` summary
  in the same form as the ordinary list. Replace or insert by ID, reapplying
  local filters and sort order. A rename is an update, not a second event.
- `session.deleted` carries `sessionId`. Remove that entry if present.
- `session.catalog.changed` asks the client to reload the list. It is always
  first, including on reconnect. It also covers gaps and changes that cannot
  be represented reliably as individual summaries.

Subscribe before listing. Serialize application of list results and updates:
a late list response must not overwrite a newer update. Clients can buffer
changes received during a read and apply them in order afterward, or schedule
another read if the buffer fills. Upserts and removals must be idempotent.

## Rationale

A bounded log of changed identities lets multiple subscribers share a single
history without queuing full session summaries or blocking mutations. The
server reads the latest committed summary at delivery, so intermediate values
may be skipped. Slow subscribers can resynchronize without durable cursors.
Ordinary changes cost one affected summary instead of a full list per client.

This stream does not carry transient attention status or transcript deltas.
Absence from a list is not proof of deletion. ADR 0089's deletion stream and
lookup remain available for clients that need durable deletion confirmation.
The new operation is additive within protocol 53: clients of `/v1/events`
expect only deletion records. On an older server's 404 clients may poll.
