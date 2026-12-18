# 0095: Let clients ignore members they don't know

## Status

Accepted. Amends the decoding rules of
[ADR 0032](0032-model-protocol-variants-as-discriminated-unions.md) and
[ADR 0035](0035-describe-server-push-streams-in-the-session-contract.md), and
extends the open snapshot members of
[ADR 0072](0072-share-shell-executions-with-every-attached-client.md) to every
record a server sends.

## Context

Kit's clients are the terminal client, which reads the session API through
the Go client, and the Mac and iPhone apps, which read it through the
generated Swift client. Each decodes a record into the members its protocol
declares.

A member a server adds to a record is new information. A client that doesn't
know it has nothing to do with it, and the record's declared members mean
what they meant before. Rejecting the whole record anyway turns every
addition into an outage for older clients: a response fails, a stream ends,
or a snapshot can't be read, so a session the client could otherwise show
disappears.

Session routes require an exact protocol match, which keeps a client from
reading a session record it doesn't understand. Server routes such as
`/v1/settings` don't require one, so that a client can manage any server it
pairs with. Every member a server adds to their records breaks each client
that rejects unknown members, and a protocol bump wouldn't help, because those
routes don't check it.

## Decision

### Clients ignore unknown members

A client ignores a member it doesn't know in anything the server sends:
responses, error bodies and their details, stream records, session events,
snapshots, and every record nested in them, at any depth. A union variant
ignores a member its kind doesn't declare, including a member another kind
declares.

Ignoring a member doesn't relax anything else. A client still rejects a
record that omits a required member, gives a member the wrong type or an
invalid value, repeats a member in a stream record, carries a kind of a closed
union it doesn't know, or breaks the framing and bounds of its stream. Open
unions still skip unknown kinds as ADR 0072 describes.

An error code that declares no details may arrive with details; a client
ignores them, like any unknown member.

### The server stays strict about requests

The server rejects a request with a member the operation doesn't declare, as
`invalid_request` (ADR 0034). A request the server can't fully interpret
mustn't do part of what its sender meant.

### The contract says so

The OpenAPI contract allows additional properties in every schema the server
sends: response bodies, error envelopes and variants, stream payloads, the
`SessionEvent` and `TranscriptContent` unions, and every schema they reach. A
schema that only requests reach keeps `additionalProperties: false`. Maps keep
their value schemas. Generated clients follow the contract, so they ignore
unknown members without special handling.

### Compatibility

Adding an optional member to a record the server sends is additive. A client
from before this decision still rejects it, so where such clients can meet
the server, a new member is sent only when it carries information they can't
infer from its absence: a new setting is sent only while it differs from its
default.

Adding a required member, changing a member's type or meaning, removing a
member, or adding a kind to a closed union is still a protocol change.

## Consequences

- A server can add a member to a response, error, stream record, event, or
  snapshot without breaking a client released after this decision.
- Server routes without a protocol check, such as settings, can grow without
  breaking current clients, which is the only way they can grow safely.
- A client can no longer notice that a server sent a member the contract
  doesn't declare. Server conformance tests catch missing and malformed
  members, but not extra ones; the server encodes its typed contract records,
  which carry only declared members.
- Clients from before this decision reject unknown members until they're
  updated, so the first additions to server routes are sent only when their
  value differs from the default.
- A client can't tell a member left out for its default from one a server
  too old to have it never sends, so it shows the default for both.
