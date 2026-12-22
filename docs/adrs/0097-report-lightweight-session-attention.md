# 0097: Report lightweight session attention

## Status

Accepted

## Decision

`GET /v1/sessions/activity?detail=attention` reports the IDs and statuses
of non-idle persisted sessions, ordered by ID. A waiting session also
carries `since`, the creation time of its oldest pending interaction (ADR
0061). Running sessions omit it. An omitted ID is idle, not deleted.

The response echoes `"detail":"attention"` even when `sessions` is empty.
Clients that need the timestamp fall back to the attention-ordered session
list when the response does not confirm the detail. Omitting the query
parameter preserves the status-only response. This is additive within
session protocol 53.

## Rationale

A client can maintain saved session summaries through catalog events (ADR
0096) and sample attention without rereading the full catalog. Attention is
point-in-time runtime state. The oldest pending interaction can change even
when the session remains waiting, so neither a persisted activity timestamp
nor a catalog update can stand in for this read.
