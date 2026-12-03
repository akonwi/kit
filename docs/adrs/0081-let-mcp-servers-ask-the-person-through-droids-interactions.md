# 0081: Let MCP servers ask the person through droids interactions

## Status

Accepted. Builds on [ADR 0073](0073-make-droids-the-unit-applications-compose-and-share-conversation-ui.md)
(interactions) and [ADR 0028](0028-own-mcp-transport-construction.md) (MCP
transports). Research: [docs/research/mcp-v2.md](../research/mcp-v2.md).

## Context

`droids/mcp` exposes each configured MCP server as one namespace tool and
connects with `github.com/modelcontextprotocol/go-sdk`. The SDK negotiates
MCP `2026-07-28` with servers that support it and `2025-11-25` with older
ones.

MCP elicitation lets a server ask the user for input while it handles a
request. In `2026-07-28` this is a multi-round-trip request: the server
answers `tools/call`, `prompts/get` or `resources/read` with
`input_required` and its `inputRequests`. The client asks the user, then
retries the request with `inputResponses` and the server's opaque
`requestState`. Older servers send a separate `elicitation/create` request
while the call runs. Form mode asks for a flat object of strings, numbers,
booleans and enums. URL mode sends the user to a web page.

A client that doesn't declare the `elicitation` capability gets no
elicitations from servers that follow the spec, and tools that depend on them
fail or are hidden. droids declares none.

Kit already asks the person on behalf of an MCP server for OAuth
authorization. `droids/mcp` carries the calling tool call in its context, and
an application-supplied `Authorizer` asks a live `authorize` interaction on
that call. Only the conversation that owns the manager may ask; subagents
borrow its namespaces in conversations no person watches.

## Decision

### One hook for questions from MCP servers

`droids/mcp` offers applications one hook that asks the person a
`droids.Question` on the owner conversation's tool call and returns the
settlement:

```go
type Asker func(ctx context.Context, call droids.ToolContext, question droids.Question) (droids.Settlement, error)

func (m *Manager) SetAsker(owner droids.ConversationID, asker Asker)
```

It replaces `Authorizer` and `SetAuthorizer`. OAuth authorization is an
`authorize` question asked through it. The owner rule is unchanged: a call
from any other conversation, a call that has returned, or a manager with no
asker cannot ask. Applications keep their own validation. Kit's hook
validates authorization URLs and asks through the session's live
interactions, so steering declines the question, the turn ending cancels it,
and a restart settles it as unavailable.

### Form-mode elicitation

`droids/mcp` declares `elicitation: {form: {}}` and answers form elicitations
through the hook. It maps the requested schema onto the existing question
kinds:

| Requested schema | Question |
|---|---|
| one `boolean` | `confirm` |
| one `string` without an enum | `input`, with the default as its initial value |
| one single-select enum | `select` |
| several properties, or a multi-select array | `guided`, with `text`, `select`, `multiselect` and `boolean` steps |
| `number`, `integer`, string formats and lengths | `text`, validated and converted by droids |

The question's title names the server, and its detail is the server's
message. The settlement becomes the elicitation result:

- answered → `accept` with the content;
- declined → `decline`;
- cancelled or unavailable → `cancel`.

droids answers `cancel` without asking when it can't attribute the
elicitation to a call the owner made, or when the schema exceeds the
question limits. droids checks an answer against the schema before
replying, and asks again, saying what didn't fit, up to three times. go-sdk
applies the schema's defaults.

Attribution:

- On `2026-07-28`, the elicitation is handled inside the call's own request,
  so it belongs to that call.
- On older revisions, `elicitation/create` arrives on its own. droids
  attributes it to the namespace's only call in flight. When several calls
  are in flight, from any conversation, it can't tell which caused it and
  answers `cancel`.
- go-sdk handles a server's requests in a context that keeps the values of
  the context the connection was made with. The call that connects may ask
  and show progress while it connects, for example to sign in, but droids
  ignores its values on the connection once the connection is made, so a
  later request is never attributed to it.

When droids answers `cancel` without asking, each call the elicitation may
belong to ends its result with a note naming the server and why the
question went unasked, so the model and the person see what happened. An
elicitation that arrives while no call is in flight belongs to no result.

The input requests of one round are asked one at a time.

URL-mode elicitation, sampling and roots are not declared, so servers that
follow the spec don't send them. go-sdk always encodes the roots field of
the older `initialize` request, so servers at older revisions see an empty
roots capability; droids has no roots to list. URL mode needs its own question kind and
client UI. Sampling and roots are deprecated.

### Kit's contract

Kit's session contract, interaction kinds and clients are unchanged. MCP
questions arrive as the confirm, input, select, guided and authorize
interactions every client already shows. Session protocol stays at 52.

## Consequences

Positive:

- Servers that ask for confirmation or missing details work in every droids
  application. In Kit, the person answers in the interaction dock of any
  client.
- On `2026-07-28` the server holds no request open while the person answers,
  so a question can wait for an answer from a phone, as long as the server
  keeps its `requestState` valid.
- One hook serves authorization and elicitation, with one ownership rule.

Trade-offs:

- Answers to MCP questions are stored with the interaction in the droid's
  store, like other answers. Servers must not ask for secrets in form mode;
  droids can't enforce that, but each question names its server.
- On older revisions, an elicitation during concurrent calls to one namespace
  is cancelled rather than guessed.
- Rich form controls (number fields, dates, defaults on guided steps) are
  approximated with text.
- go-sdk decodes a server's schema into a map, so a form's fields are asked
  in name order, not the order the server wrote them.
- Applications using `SetAuthorizer` move to `SetAsker`.

## Alternatives considered

- **Call `droids.Ask` from the tool's context directly.** It would ask in
  whichever conversation ran the call, including subagents that no person
  watches. The owner rule needs the application's hook.
- **Let go-sdk answer automatically, or decline every elicitation.** The
  person never sees what the server asked.
- **A dedicated elicitation interaction kind.** It would carry the schema
  faithfully but change Kit's contract (a breaking change to a closed union)
  and every client, for little gain over the existing kinds.
- **Disable the SDK's multi-round-trip handling and retry in droids.** The
  SDK's retry already runs in the call's context and bounds the rounds.
  Owning the loop would add code without changing behaviour.
