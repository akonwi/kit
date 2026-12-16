# Session tools

Persistent top-level sessions can discover and message peers through
`peer_session` and create new peers through `create_session`. Every
top-level session can reload its own configuration with `reload_session`; see
[Reloading a session](session-reload.md).

## Messaging a session

`peer_session` has two actions. `discover` lists the persistent sessions the
caller can message, or with `children: true` its child sessions. `send`
delivers a message
([ADR 0080](../adrs/0080-exchange-plain-messages-between-peer-sessions.md)):

```json
{
  "action": "send",
  "sessionId": "session_…",
  "message": "Run the API tests and report what fails.",
  "inReplyTo": "peermsg_…"
}
```

`inReplyTo` is optional and names the peer message being answered. A message
is at most 16 KiB.

The send returns once the message is delivered. If the recipient is idle, it
starts a turn that reads the message, and the result's `delivery` is
`started`. If the recipient is busy, its turn reads the message at its next
model call, or the next turn reads it, and `delivery` is `pending`. A turn
that ends with a message still unread is followed by a turn that reads it. A
message unread when the server stops is read when the server next loads the
session.

The recipient sees the message as context from the sending session, not as
user input. Kit doesn't wait for or require an answer. A session answers by
sending a message of its own, which reaches the original sender the same way.
A send is refused, as a tool error, when the recipient is the caller, unknown,
temporary, archived, being deleted, or already holds 64 unread messages and
other pending context.

For exchanges between Main and its subagents, see
[Subagents](subagents.md#exchanges).

## Creating a session

`create_session` requires an existing absolute working directory and a name. It
optionally accepts an initial prompt:

```json
{
  "cwd": "/absolute/path/to/project",
  "name": "Investigate API",
  "prompt": "Inspect the API boundary and report your findings."
}
```

The new session is persistent and independent. Creating it does not switch the
current client. If `prompt` is supplied, Kit admits it asynchronously and
returns the run ID. The session can then be discovered or contacted with
`peer_session`.

The new session's model and thinking level follow the server's
[new-session defaults](server-settings.md#new-sessions): `defaultModel` when
usable, otherwise Kit's default model, at the model's default thinking level.
The model cannot
choose either through this tool or create a temporary session.
