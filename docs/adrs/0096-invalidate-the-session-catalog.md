# 0096: Invalidate the session catalog with a dedicated stream

## Status

Accepted.

## Decision

`GET /v1/session-catalog/events` is an authenticated server-scoped SSE
subscription. Its `session.catalog.changed` record (`{"changed":true}`)
asks the client to read the current session list. The first record is sent
on every connection. Further records may coalesce. A client that receives
one while fetching the list must refresh again after that fetch completes.

The manager broadcasts changes to persisted catalog membership, metadata
and activity ordering by closing and replacing a shared channel. Each
reader captures its next channel before delivering the notice. A write
racing a client's list read therefore leaves another notice pending.
A disconnect needs no replay log or cursor: reconnect and list again.
This signal does not replace individual session streams, and absence from a
list is not evidence of deletion. Use the deletion subscription and lookup
in ADR 0089 for that guarantee.

## Rationale

A refresh signal is bounded even during bursts, does not reveal session
contents, and keeps list filtering and ordering authoritative on the server.
A separate operation is additive within protocol 53: clients of `/v1/events`
expect only deletion records. A client encountering an older server's 404
can continue to refresh its catalog periodically.
