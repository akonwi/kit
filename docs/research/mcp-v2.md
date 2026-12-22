# Supporting the latest MCP revision in droids: research

This is an exploration, not a decision. It was checked against Kit at
`89892ca7` (session protocol 52), `github.com/modelcontextprotocol/go-sdk`
v1.7.0 (the version Kit pins), v1.8.0 and v1.9.0, and the MCP specification
repository on 2026-12-02.

"MCP v2" here means the latest specification revision, **`2026-07-28`**. No
newer revision exists; the spec repository has only `draft` beyond it. The
research covers these features in particular: elicitation, resources and
subscriptions, prompts, progress, cancellation and long-running tools (tasks),
and OAuth. Sampling, roots and logging are deprecated in this revision
(SEP-2577) and are covered only where they affect those features.

Throwaway tests (removed, never committed) ran droids' `Manager` against
go-sdk servers in process, over in-memory transport (which stands in for
stdio) and over streamable HTTP, stateless and stateful. With the user's
permission, the user's configured `everything` reference server was called
through production Kit as ordinary tool calls.

## Summary

- **droids already speaks `2026-07-28`, by accident.** go-sdk v1.7.0 defaults
  to it. `Client.Connect` sends `server/discover` first and falls back to
  `initialize` at `2025-11-25` on any error. Verified:

  | Server | Negotiated | Handshake |
  |---|---|---|
  | in-memory / stdio, go-sdk v1.7+ | `2026-07-28` | `server/discover` |
  | streamable HTTP, `Stateless: true` | `2026-07-28` | `server/discover`, no session ID |
  | streamable HTTP, stateful | `2025-11-25` | `server/discover` fails, then `initialize` |

  Tools, list and call work the same on both paths. droids neither knows nor
  reports which revision a namespace negotiated.
- **Only tools are exposed.** `droids/mcp` wraps each server as one namespace
  tool with `list`, `search`, `describe`, `call` and `logout`. It doesn't
  expose resources, resource templates, prompts, subscriptions or progress.
  Resource links and embedded resources in tool results reach the model as raw
  JSON text, which it can't follow (confirmed with `everything`'s
  `get-resource-links`).
- **Elicitation fails the call on both revisions.** droids sets no
  `ElicitationHandler`, so it declares no `elicitation` capability. A server
  that asks anyway, through multi-round-trip (MRTR) on `2026-07-28` or through
  the go-sdk server's legacy shim, gets `client does not support elicitation`,
  and the tool call fails. Well-behaved servers hide such tools instead:
  `everything` lists no elicitation or sampling tools to Kit.
- **The call's context reaches an elicitation handler only on `2026-07-28`.**
  Under MRTR, go-sdk calls the handler from the `CallTool` context, so droids'
  per-call values, including the owner conversation that may ask the user, are
  present. On legacy servers `elicitation/create` arrives as an independent
  request, and the handler gets a context with no link to the tool call.
- **No progress.** droids sends no `progressToken`, so servers send no
  progress. `everything`'s `trigger-long-running-operation` ran with no
  visible progress.
- **Tasks don't work.** `everything`'s `simulate-research-query` is listed but
  fails with `-32601 … requires task augmentation (taskSupport: 'required')`.
  In `2026-07-28`, tasks moved into an extension (`io.modelcontextprotocol/tasks`,
  SEP-2663) that go-sdk doesn't implement in any release.
- **OAuth works on both revisions, with one bug.** If the user declines or
  fails authorization, they're asked twice: once for `server/discover`, and
  again for the `initialize` fallback. Reproduced on v1.7.0 and v1.9.0 with a
  counting `OAuthHandler`: one connect produced two `Authorize` calls.
- **Upgrading go-sdk to v1.9.0 is low risk and worth doing first.** It's a
  one-line change in `go.mod` plus `go mod tidy` in `apps/cli`. With it, `go
  build ./...`, `go vet ./...`, `go test ./...` and `go test -race` on the MCP
  packages pass unchanged. It fixes `2026-07-28` defects droids is exposed to
  today, such as one failed request breaking a stateless HTTP connection, and
  it bounds peer-controlled input.
- **Recommendation:** fix the double sign-in prompt on its own, then upgrade
  go-sdk to v1.9.0 on its own branch. After that, make elicitation (form mode)
  reach the user through droids live interactions using the existing
  question kinds, then add progress, then resources. Leave prompts, URL-mode
  elicitation and tasks to decisions below. None of the early stages changes
  Kit's wire contract.

## 1. What `2026-07-28` changes for a client

From the revision's changelog
(`docs/specification/2026-07-28/changelog.mdx`) and go-sdk's docs, these are
the changes that matter to a client:

| Change | SEP | Client impact |
|---|---|---|
| No `initialize` handshake; every request carries `_meta` `io.modelcontextprotocol/{protocolVersion, clientCapabilities, clientInfo}` | 2575 | go-sdk adds it to every request |
| `server/discover` (servers MUST implement) | 2575 | go-sdk probes with it, then falls back |
| No protocol sessions or `Mcp-Session-Id`; no `DELETE` on close | 2567 | go-sdk |
| `subscriptions/listen` replaces the HTTP GET stream and `resources/subscribe`; change notifications are opt-in and tagged with a subscription ID | 2575 | go-sdk opens it when a list-changed handler is set |
| Progress and log notifications flow on the related request's response stream | 2575 | transparent |
| `ping`, `logging/setLevel`, `notifications/roots/list_changed` removed; log level is per request in `_meta` | 2575 | droids uses none |
| MRTR: servers no longer send requests to clients; `tools/call`, `prompts/get` and `resources/read` may return `resultType: "input_required"` with `inputRequests`, and the client retries with `inputResponses` and an opaque `requestState` | 2322 | go-sdk retries automatically through the handlers it's given |
| Every result carries `resultType` | 2322 | go-sdk |
| No SSE resumability; a broken stream loses the request, and the client must re-issue it | 2575 | the call fails; droids returns the error to the model |
| On HTTP, closing the response stream is the cancellation; on stdio, `notifications/cancelled` | 2575 | go-sdk |
| `Mcp-Method`, `Mcp-Name` and `Mcp-Param-*` (from `x-mcp-header` tool parameters) HTTP headers | 2243 | go-sdk; see §6 |
| `ttlMs` and `cacheScope` on list results and `resources/read` | 2549 | go-sdk caches; droids keeps its own tool cache |
| Tasks moved to an extension, redesigned (`tasks/get` polling, `tasks/update`) | 2663 | not in go-sdk |
| URL-mode elicitation's `elicitationId` and `notifications/elicitation/complete` removed; the client learns the outcome by retrying | — | affects URL mode only |
| Resource-not-found becomes `-32602` | 2164 | error text only |
| OAuth: validate RFC 9207 `iss`; DCR needs `application_type`; credentials keyed by issuer and re-registered when it changes; DCR deprecated in favour of Client ID Metadata Documents | 2468, 837, 2352 | see below |
| Roots, sampling, logging and HTTP+SSE deprecated | 2577, 2596 | droids uses none of them on purpose |

## 2. What droids and Kit do today

### Connection and transports

`droids/mcp/manager.go` connects lazily, on a namespace's first use, with
`sdkmcp.NewClient(…, &ClientOptions{ToolListChangedHandler: …})` and
`client.Connect(ctx, transport, nil)`. Kit builds the transports in
`internal/mcpruntime` ([ADR 0028](../adrs/0028-own-mcp-transport-construction.md)):

- **stdio:** `sdkmcp.IOTransport` over a supervised child process.
  `2026-07-28` servers are reached through `server/discover`, and older ones
  through the fallback. Old stdio servers get one extra request, which they
  answer with method-not-found.
- **streamable HTTP:** `sdkmcp.StreamableClientTransport` with Kit's
  `scopedRoundTripper` (configured headers and bearer tokens on the same
  origin only, and a bounded graceful `DELETE`). Against a stateless
  `2026-07-28` server, there's no session ID and no `DELETE`. A stateful server
  negotiates down to `2025-11-25`. Against a v1.7.0 stateful go-sdk server, the
  discover probe got a plain-text 400; v1.8.0+ servers return a JSON-RPC
  `-32022` with the versions they support.

What every request advertises today: `clientInfo` `droids-mcp-<name>` `0.1.0`,
and `clientCapabilities` `{roots: {listChanged: true}}`. go-sdk advertises
roots by default even though droids has none. `everything`'s `get-roots-list`
reports "the client supports roots but no roots are currently configured".

### List-changed notifications

droids caches each namespace's tools and invalidates the cache on
`notifications/tools/list_changed`. On `2026-07-28`, go-sdk opens
`subscriptions/listen` for it during `Connect`. When the server rejects the
listen request, `Connect` still succeeds (verified), but no list-changed
notification arrives. droids then keeps its cached list until the connection
is replaced. v1.8.0 subscribes only when the server advertises
`tools.listChanged`, and tolerates a 404 on stateless servers.

### Reconnects

droids drops a session on `ErrConnectionClosed`, `ErrSessionMissing` or a
changed credential generation, and the next call reconnects, running
`server/discover` again. On v1.7.0, any failed independent request on a
stateless `2026-07-28` HTTP connection fails the whole connection, so one
failed call forces a reconnect. v1.9.0 fixes this.

### OAuth (`internal/mcpruntime/oauth.go`, `droids/mcp/authorize.go`)

OAuth works at the HTTP layer through `StreamableClientTransport.OAuthHandler`,
which reacts to 401 and 403 responses, so it doesn't depend on the protocol
revision. Kit's handler wraps go-sdk's `AuthorizationCodeHandler`:

- It uses dynamic client registration with `RedirectURIs` set to
  `http://127.0.0.1:53173/mcp/callback`. go-sdk infers `application_type`
  (`native` for loopback), which satisfies SEP-837. It doesn't use Client ID
  Metadata Documents, which would need a Kit-hosted https metadata URL.
- It passes the redirect's `iss` through, and go-sdk validates it (SEP-2468).
- It saves the issuer and reuses the registered client as a pre-registered
  client next time. If the authorization server's issuer changes, go-sdk fails
  with "issuer does not match pre-registered credentials issuer" instead of
  registering again, which SEP-2352 requires. The user has to log out and try
  again. This is a small gap that doesn't depend on the revision.
- **The user is asked twice on decline.** The `server/discover` request gets a
  401, so `Authorize` asks the user. If they decline, discover fails,
  `Connect` falls back to `initialize`, which gets another 401, and Kit asks
  again. go-sdk has no option to stop that fallback: `Client.Connect` falls
  back on any discover error (go-sdk #1014). The only fallback control,
  `ClientSessionOptions.ProtocolVersion`, pins one revision for every server.
  Neither droids nor Kit can make a declined discover end the connection
  attempt directly. Kit can get the same result for the user:
  `recoveringOAuthHandler` belongs to one transport, which serves one
  `Connect`. It can remember a declined or failed authorization and return
  the same error to the fallback's 401 without asking again. `Connect` then
  fails with the decline after one extra unauthenticated request, and the
  user is asked once. The fix is in `internal/mcpruntime` only and is
  independent of the go-sdk version.

How the authorization question reaches the user today: `droids/mcp` carries
the calling tool call in the context (`callContext`). Kit installs an
`Authorizer` with `Manager.SetAuthorizer(sessionID, …)`
(`internal/session/authorize.go`), and that authorizer asks a **live**
`QuestionAuthorize` interaction through `droid.Ask` with `Call` set
([ADR 0073](../adrs/0073-make-droids-the-unit-applications-compose-and-share-conversation-ui.md)).
Only the owner conversation may ask. Subagents borrow the namespaces but run
in conversations no user watches, so they get "needs authorization" instead.
Steering declines the question, and the turn ending cancels it.

## 3. Elicitation and MRTR versus droids interactions

### What happens today

- **`2026-07-28` server:** an `input_required` result goes to go-sdk's MRTR
  middleware, which is on by default. With no handler, it fails with
  `multi round-trip: fulfilling input request "q": client does not support
  elicitation`, and droids returns that error to the model.
- **Legacy server:** an `elicitation/create` request gets a JSON-RPC error
  back, and the server's tool usually fails.
- **Servers that follow the spec** don't send what the client didn't declare
  (MRTR MUST), so most simply hide such tools.

### How it should reach the user

An elicitation must reach the person through the same route as authorization:
a live interaction on the tool call that caused it, asked only from the owner
conversation. This keeps every client's existing interaction dock, the
restart rules (a live interaction is settled as unavailable after a restart),
steering (declines it), and the turn ending (cancels it).

Proposed shape, which stays application-neutral in droids:

1. **Generalize the hook.** Replace `Authorizer` with one hook that asks any
   `droids.Question` on the owner's tool call:
   `func(ctx, droids.ToolContext, droids.Question) (droids.Settlement, error)`.
   Authorization becomes a `QuestionAuthorize` asked through it. Kit's
   `mcpAuthorizer` is already this plus URL validation, and the validation
   stays in Kit.
2. **Map form-mode elicitation in `droids/mcp`.** Set `ElicitationHandler` and
   declare `elicitation: {form: {}}`. The form schema is a flat object of
   primitives, which maps onto the existing question kinds with no wire
   change:

   | Elicitation | droids question |
   |---|---|
   | one `boolean` | `confirm` |
   | one `string` (no enum) | `input` (default as `InitialValue`) |
   | one single-select enum | `select` |
   | several properties, or a multi-select array | `guided` (`text`, `select`, `multiselect`, `boolean`) |
   | `number`, `integer`, string `format`/length | `text`, validated and converted in droids before replying |

   The title names the server ("The docs MCP server asks"), which the spec
   requires, and the detail is the server's message. The settlement maps to
   the elicitation result: answered is `accept` with the content, declined is
   `decline`, and cancelled or unavailable is `cancel`. A schema that is too
   large, or that the question limits can't hold (32 guided questions, 64
   options, 128-byte labels), is answered `cancel` without asking.
   Non-owner conversations (subagents) answer `cancel`. go-sdk validates the
   content against the schema and applies defaults.
3. **Only answer elicitations we can attribute.** On `2026-07-28`, the
   handler's context is the call's context (verified), so it works directly.
   On legacy servers, the context has no tool call. droids can attribute the
   request only when the namespace has exactly one call in flight, from any
   conversation, and it's the owner's; otherwise it answers `cancel`. A simpler choice is to
   answer `cancel` on legacy servers always, but that's worse for most legacy
   servers, which elicit during one call.
4. **Ask MRTR requests one at a time.** go-sdk fans a round's
   `inputRequests` out concurrently, and droids allows only 8 pending
   interactions. A per-call lock in the handler presents them in sequence.
   MRTR also caps retries at 10, which bounds a server that keeps asking.

MRTR has a useful property for Kit: on `2026-07-28` the server holds no open
request while the user thinks, so an answer given hours later from a phone
still works, unless the server's `requestState` expires. On legacy servers,
the server's request stays open the whole time, and its own timeouts apply.

Elicited answers are stored with the interaction in the droid's store, like
any other answer. Servers MUST NOT ask for secrets in form mode; Kit can't
enforce that, but the question shows which server is asking.

**URL mode** (`mode: "url"`) asks the client to show the full URL, get
consent, open it outside the client, and later retry. No existing question
kind fits. `authorize` needs a loopback redirect and an answer value, and a
`confirm` with the URL in its detail doesn't give clients a safe way to open
it. A new `open_url`-style kind means a new `InteractionKind`, a closed union
member, which is breaking: protocol **53**, plus UI in all four clients. The
answer should mean "I've finished", not "I consent", so the retry doesn't
immediately ask again. Declaring form mode only avoids all of this: servers
MUST NOT send modes the client didn't declare.

**Sampling and roots** stay undeclared. Both are deprecated. droids should
also stop advertising roots by setting an explicit
`Capabilities: &ClientCapabilities{}`. That removes roots from
`2026-07-28` requests. go-sdk still encodes the deprecated `Roots` struct
field of the legacy `initialize` request as `"roots": {}`, so older servers
keep seeing an empty roots capability.

## 4. Stateless implications

- **Reconnects:** cheap on `2026-07-28`. A reconnect is just
  `server/discover`, with no server state to lose. droids' invalidate-and-retry
  model fits. Don't cache the `ClientSession` across a changed credential
  generation, which droids already avoids.
- **List-changed:** depends on `subscriptions/listen`, which is a long-lived
  POST stream on HTTP. Proxies may drop it; v1.9.0 adds server keep-alives. A
  server without listen support leaves droids' tool cache stale until
  reconnect. Honouring `ttlMs` (SEP-2549) in droids' own cache, or deferring
  to go-sdk's cache, would make lists refresh without notifications.
- **Resources and subscriptions:** `resources/subscribe` is gone in
  `2026-07-28`, and go-sdk's `ClientSession.Subscribe` opens one
  `subscriptions/listen` per URI instead. See §C below for the implemented
  resource-update boundary and Kit’s reaction policy.
- **Progress:** request-scoped, on the request's own stream, so it works the
  same on both revisions once droids sends a `progressToken` (see §7).
- **Cancellation:** droids cancels the call's context on abort and on namespace
  close or logout. go-sdk turns that into a closed stream on HTTP, or
  `notifications/cancelled` on stdio and legacy HTTP. v1.7.0 waits up to 5s
  for the cancel notification to be delivered. v1.8.0 sends it
  asynchronously, which makes aborts faster.
- **Long-running tools:** no timeout beyond the turn's. A broken HTTP stream
  loses the call (no resumability), and droids reports the error to the model.
  The model may retry; droids shouldn't retry automatically, because the tool
  may not be idempotent.
- **Logging:** droids sends no `logLevel`, so `2026-07-28` servers MUST NOT
  send log messages. Legacy servers' log notifications are dropped. That's
  fine, since logging is deprecated.

## 5. go-sdk v1.7.0 → v1.9.0

Neither v1.8.0 (2026-09-14) nor v1.9.0 (2026-11-30) adds a protocol revision.
Both harden and fix the `2026-07-28` implementation.

Relevant to droids and Kit:

- **v1.8.0:**
  - Bounds input: JSON nesting depth, SSE event size, the stdio frame size
    (16 MiB by default) and DCR response size.
  - Fixes `Client.Connect` leaks.
  - Subscribes only when the server advertises the capability, and tolerates
    a 404 on `subscriptions/listen`.
  - Sends the cancel notification asynchronously (MCPGODEBUG
    `blockingcancelnotify` restores the old behaviour).
  - Stateful servers return `-32022`, so the client renegotiates cleanly.
  - MRTR retries no longer mutate the caller's params.
  - Exports `ClientSessionOptions.ProtocolVersion`, so a client can pin a
    revision.
- **v1.9.0:**
  - One failed request no longer breaks a stateless streamable client (#1353;
    MCPGODEBUG `fatalnewprotocolerrors` reverts it).
  - HTTP and OAuth clients no longer follow cross-origin or method-changing
    redirects unless `CheckRedirect` is set. Kit copies `CheckRedirect` from
    its base client, which is normally nil, so the stricter default applies.
  - Disabled capabilities no longer expose roots.
  - MRTR input requests go through receiving middleware.
  - Delivered responses are kept when the caller cancels.
  - `StructuredContent` numbers decode as `json.Number` (exact). droids
    re-encodes them for details unchanged.
  - Client caches are capped.
  - OAuth: re-authorizes when the token expires without a refresh token,
    reuses DCR clients, requires S256 PKCE, and parses `WWW-Authenticate` in
    linear time.
  - Removes seven v1.7.0 MCPGODEBUG flags. Kit sets none.

Measured: the upgrade changes `go.mod`/`go.sum` (go-sdk only), and
`apps/cli/go.mod` needs `go mod tidy`. That tidy also moves `gofrs/flock` to a
direct requirement, which is pre-existing drift. Without the tidy,
`internal/daemonctl`'s subprocess builds fail with "updates to go.mod needed".
After it, all of these pass with no code changes:

- `go build ./...`
- `go vet ./...`
- `go test ./...`
- `go test -race` on `droids/mcp`, `internal/mcpruntime` and `internal/server`

The probes behaved the same on v1.9.0.

Risk by step:

| Step | Risk |
|---|---|
| v1.7.0 → v1.8.0 | Low. Behaviour changes: async cancel, stricter bounds (a stdio server sending a frame over 16 MiB now fails), `-32022` from stateful servers |
| v1.8.0 → v1.9.0 | Low to medium. Stricter redirects (an HTTP MCP server that redirects to another origin stops working, which is the safer default), stricter validation of malformed server messages, `json.Number` in structured content |
| Skipping v1.8.0 | No reason not to. v1.9.0 includes everything in v1.8.0 |

Recommend going straight to v1.9.0 as its own commit, before any feature
work, with tests that pin the probe matrix (§7).

## 6. Effects outside droids

- **Kit status (`MCPServerStatus`):** unchanged. Exposing the negotiated
  revision would mean changing the fields of a snapshot member, which
  `docs/api-development.md` treats as breaking, and it doesn't help the user.
  Keep it in logs or diagnostics if needed.
- **Authorization flow:** unchanged apart from the double prompt fix (§2) and
  the optional issuer-change re-registration. If elicitation generalizes the
  `Authorizer` hook, `internal/session/authorize.go` moves to the new hook,
  with the same owner gating.
- **Interactions and clients:** form-mode elicitation reuses `confirm`,
  `input`, `select` and `guided`, so there's no wire change and every client
  shows it already. URL-mode elicitation needs a new interaction kind:
  protocol 53 and UI in the TUI, macOS, iPhone and browser clients.
- **Prompts:** see §8. Showing them in Kit's command palette changes the wire
  contract.
- **HTTP headers (SEP-2243):** go-sdk sets `Mcp-Method`, `Mcp-Name` and
  `Mcp-Param-*`. Kit's `scopedRoundTripper` applies user-configured headers
  with `Set` after go-sdk, so a configured header named `Mcp-*` would override
  them. `mcpconfig` could reject reserved `Mcp-` header names. Tool arguments
  marked `x-mcp-header` travel as HTTP headers to the same origin, which
  proxies may log. The server chooses this, and Kit's cross-origin stripping
  still applies.
- **Plugin protocol v2** ([ADR 0065](../adrs/0065-stabilize-the-plugin-protocol-as-version-2.md))
  has nothing to do with MCP. "v2" there is Kit's plugin RPC version.
- **Kit session protocol:** stays at 52 through stages 0 to 4 below. Only URL
  elicitation, structured progress, or MCP prompts in the palette need 53,
  which needs the user's approval.

## 7. Testing

- **go-sdk conformance:** `mcp/testdata/conformance/server/*.txtar` covers
  servers (discover, MRTR, prompts, resources, versions). Client conformance
  runs `scripts/client-conformance.sh`, which needs `npx
  @modelcontextprotocol/conformance` against go-sdk's own client, so it tests
  go-sdk, not droids. It isn't worth wiring into Kit.
- **droids tests (main coverage):** a table over server kind × revision, using
  go-sdk servers in process, like the probes:
  - in-memory, which stands in for stdio
  - streamable HTTP with `Stateless: true` (`2026-07-28`)
  - stateful streamable HTTP (`2025-11-25`)
  - a server pinned with `ServerOptions.SupportedProtocolVersions` (v1.8.0+)

  Assert the negotiated version (`ClientSession.InitializeResult()`), tools,
  elicitation through each question kind and settlement, and attribution on
  legacy servers. Also cover progress deltas, cancellation on abort, a
  rejected `subscriptions/listen`, the reconnect after a dropped stream, and
  OAuth asking at most once per connect (Kit's `mcpruntime` tests with an
  `httptest` authorization server, like `oauth_test.go`).
- **Live:** the user's `everything` server (TypeScript reference) shows what
  a non-Go server does with roots, resource links, progress, tasks and
  capability-gated tools. Its elicitation tool appears only once droids
  declares the capability. Use other configured servers (OAuth ones in
  particular) only with the user's say-so, from a development build against an
  isolated `KIT_DEV_HOME`, never production `~/.kit` credentials.

Stage 2 was checked live, with a throwaway harness running droids' manager
over stdio against `@modelcontextprotocol/server-everything`:

- **2.4.0** negotiated `2026-07-28`. `trigger-elicitation-request` asked one
  guided question covering every field type, and the server accepted the
  answers. `trigger-multi-step-elicitation` asked two rounds carried by
  `requestState`.
- **2026.1.26** negotiated `2025-11-25`. The same form arrived as
  `elicitation/create` and was attributed to the only call in flight.
- Tools that run as tasks fail with "Missing required client capability:
  extensions", as expected.
- Fields are asked in name order: go-sdk decodes the schema into a map.

## 8. Resources, prompts, progress and tasks

- **Resources (model-facing, droids only):** add `resources` (list resources
  and templates), and `read` (by URI), to the namespace tool. Map
  `TextResourceContents` to text and image blobs to image content, describe
  other blobs, and bound sizes like schemas. Turn resource links and embedded
  resources in tool results into short text the model can follow with
  `read`. `resources/read` can also return `input_required`, which MRTR
  handles. There's no wire change.
- **Prompts:** in MCP, prompts are user-controlled templates with named
  arguments that return a list of messages (user and assistant, text, image,
  resources). Kit's prompt commands (`internal/promptcommands`) are
  file-backed templates with positional arguments, which the palette lists at
  session load. Putting MCP prompts there means:
  - a new `PromptCommand.Source` value and no absolute `Location`, so the
    snapshot validation changes (protocol 53);
  - named arguments that the palette's single `Args` string doesn't model;
  - assistant-role messages that don't fit "submit as my prompt";
  - listing prompts at load, which contradicts lazy connection; it could
    instead list servers that are already connected, or list on demand.

  Exposing prompts to the model would go against the spec's intent. Options:
  defer; palette with protocol 53; or palette only for single-user-message
  prompts with a free-text argument string.
- **Progress:** set a per-call `progressToken` and a
  `ProgressNotificationHandler` that routes by token to that call's
  `ToolUpdate` (under a lock, and dropped once the call returns, because
  `ToolUpdate` must not be kept after `Execute`). droids' deltas are
  append-only, so progress shows as throttled lines such as "3/5: analyzing",
  with no wire change. A replaceable progress bar would need a droids progress
  concept and a wire change (53).
- **Tasks (SEP-2663):** not in go-sdk (go-sdk #626 is open, #1559 asks for
  listen support). Until then, droids should hide or label tools whose
  `execution.taskSupport` is `required`, so the model doesn't call tools that
  can only fail. Real task support (polling `tasks/get`, `tasks/update` for
  input, cancel) would make a long-running MCP call a background job, which
  touches droids' turn model. Revisit once go-sdk and servers adopt it.

## Recommendation and staged plan

Target **go-sdk v1.9.0**. Each stage leaves Kit working and can merge on its
own. Stages 0 to 4 keep session protocol 52.

0. **Ask once on a declined MCP sign-in.** Latch a declined or failed
   authorization in `recoveringOAuthHandler` for the transport's lifetime,
   with an `httptest` test that counts the questions. This is its own small
   change, on v1.7.0 or v1.9.0, so it can ship ahead of everything else.
1. **Upgrade go-sdk to v1.9.0** on its own branch: `go.mod`/`go.sum` and the
   `apps/cli` tidy, with no feature work. Optionally, register again when
   the issuer changes.
2. **Form-mode elicitation through droids interactions.** Generalize the
   `Authorizer` hook to ask any question on the owner's call. Map form
   schemas to the existing question kinds, attribute legacy elicitations when
   there's one owner call in flight, and present MRTR rounds in sequence.
   Declare `elicitation: {form: {}}` and stop advertising roots. Add the
   revision-matrix tests in `droids/mcp`. Concurrency work follows the
   go-concurrency skill.
3. **Progress** as throttled append-only deltas.
4. **Resources** for the model (`resources`, `read`), and readable resource
   links. Hide or label tools that require tasks.
5. **Decisions, each needing protocol 53 if taken:** URL-mode elicitation, MCP
   prompts in the palette, and structured progress. They can share one
   protocol bump if they land between the same stable releases.
6. **Later:** the tasks extension once go-sdk supports it, and resource
   subscriptions once there's a consumer.

The user chose stages 0, 1 and 2. Prompts and URL-mode elicitation are
deferred; stages 3 and 4 are not scheduled. Stage 2 is decided in
[ADR 0081](../adrs/0081-let-mcp-servers-ask-the-person-through-droids-interactions.md).

Stages 0 and 1 landed first. Reviewing stage 1 found that Kit's own OAuth
token sources always tried to refresh an expired token, even with no
refresh token. That failed before any request was sent, so the server never
answered 401, and every call failed until the user logged out. Stage 1
fixed it as well: such a token is now sent as is, and the server's 401
starts a new authorization.

## Events and notifications: plan

Checked against main `f4229589`, go-sdk v1.9.0 and the released contract of
v0.69.1. Against v0.69.1, `scripts/check-openapi-compatibility.sh` is clean
before any of this work.

How server activity can reach Kit's clients today, without contract changes:

- **Tool output deltas.** `tool.output.delta` events already carry a running
  tool's append-only output to every client. The macOS, iPhone and TUI
  clients append deltas live and replace them with the final result when
  the call completes, so progress lines vanish once the call is done. The
  model sees only the final result.
- **MCP status.** The snapshot carries `mcpServers` with tool counts. The
  macOS MCP view polls the snapshot while it's open, and the TUI picker reads
  the snapshot. No event announces MCP changes, and none is needed for
  counts.
- **Boundary messages.** A boundary's `boundaryKind` is a free string in the
  contract, not an enum. Clients show only the kinds they know (bash,
  plugin, peer, subagent inbox, cwd, fork, summary) and hide others. A new
  kind is therefore additive: released clients hide it, and no OpenAPI
  schema changes.

What go-sdk does with notifications (v1.9.0 source):

- `subscriptions/listen` for list changes is opened once in `Connect`. When
  the stream ends for any reason other than the client closing it, go-sdk
  drops the error and doesn't re-open it. Nothing tells the application.
- `ClientSession.Subscribe(uri)` opens one listen stream per URI. When that
  stream ends, go-sdk clears the subscription silently, and calling
  `Subscribe` again re-opens it. Older servers use `resources/subscribe`.
- Progress arrives as `notifications/progress` on the call's own stream,
  keyed by the `progressToken` the client sent. droids sends none today.

### Stages

| Stage | Change | Contract | Gate vs v0.69.1 | UI |
|---|---|---|---|---|
| A. Progress | droids/mcp | none | clean | none: existing tool output |
| B. Resources for the model | droids/mcp | none | clean | none |
| C. Resource updates | droids/mcp, Kit session | new boundary kind, a free string | clean | new transcript row, designed in Paper |
| D. Reconnects | droids/mcp | none | clean | none |
| E. Task status | — | — | — | blocked on go-sdk |

**A. Progress.** Each remote call sends a `progressToken`. A
`ProgressNotificationHandler` routes notifications by token to that call's
tool update, under a lock, and drops them once the call returns. Lines look
like "Analyzing (3/5)" or the server's message alone. Updates are throttled:
a new line only when the message or whole-percent progress changes, at most
one per second. The call's final result replaces them.

**B. Resources for the model.** The namespace tool gains `resources` (list
resources and templates) and `read` (one URI). Text contents become text,
image blobs become images, other blobs a one-line description, all bounded
like schemas. Resource links and embedded resources in tool results become
short text the model can follow with `read`. Lists honour `ttlMs` and are
refreshed on `toolsListChanged` and `resourcesListChanged`, so a server whose
listen stream dropped is still re-read when its lists expire. `read` can
return `input_required`, which the existing elicitation handling covers.

As built:
- droids caches a `2026-07-28` server's tool list for its `ttlMs`, as go-sdk's
  own client cache does. An older server's list is cached until it says the
  list changed, as before, because older results carry no `ttlMs` and go-sdk
  decodes a missing one as 0.
- Lists are read across at most 100 pages. A read shows at most
  `MaxReadBytes` of text, headers and notes included, and at most 5 MiB of
  images.
- Resources aren't cached in droids; go-sdk caches them by `ttlMs`.
- Tools whose `execution.taskSupport` is `required` can't be hidden: go-sdk's
  `Tool` type has no `execution` field, so it drops it while decoding. Such a
  call fails with the server's own error, which says the tool needs tasks.

**C. Resource updates.** The namespace tool gains `subscribe` and
`unsubscribe` for a URI, bounded per namespace. A manager hook, like the
Asker, hands each `resources/updated` to the application, only for
subscriptions made from the owner conversation. Updates to one URI are
coalesced. Kit delivers each as a boundary message of a new kind,
`mcp_resource_updated`, with details naming the server, the URI and the
time, and content telling the model which resource changed and that `read`
returns the new contents. Subscriptions last as long as the connection; a
reconnect re-subscribes them, and a restart drops them. Decisions:

- **Who subscribes:** the model, through the namespace tool (proposed), or
  the user too.
- **What an update does:** deliver the update as context, optionally starting
  a reaction under [ADR 0098](../adrs/0098-react-to-subscribed-mcp-resource-updates.md).
- **UI:** a transcript row like "docs MCP server: `notes://today` changed",
  designed in Paper first. Released clients hide the row.

As built:
- Only the session's own model can subscribe; subagents borrowing a namespace
  can't. A namespace holds at most 32 subscriptions; logging out drops them.
- Kit informs the next model step and can start a context-only turn when an
  eligible update would otherwise sit unread and no user prompt is queued.
  Unread updates can share one follow-up. `mcp.resourceReactions: false` in
  the server settings selects Inform-only delivery. See ADR 0098 for admission
  and feedback suppression.
- droids/mcp collects a server's updates for a second and hands them to
  `Manager.SetResourceUpdates` as one `ResourceUpdate`: at most 100 URIs,
  each once, and a count of the rest. An update counts only for a
  subscribed resource or one beneath it, which a server may report instead.
- Kit keeps at most one `mcp_resource_updated` boundary pending per server.
  Later updates fold into it through `Droid.ReviseBoundary` until a turn
  reads it, so updates can't crowd out peer messages within the 64 pending
  boundaries. One boundary names at most 100 URIs in 32 KiB, counting the
  rest. Each revision is announced again as `boundary.created` under the same
  ID, and clients replace the row.
- The row is the one decided in Paper (Kit App and Kit · TUI, "Decided · MCP
  resource updates → A marker"): "↻ <server> updated <uri>", or "N
  resources" that opens to the list. Resource calls are titled List <server>
  resources, Read, Subscribe to, and Unsubscribe from <server>.

**D. Reconnects.** Because go-sdk neither re-opens nor reports a dropped
listen stream, droids can't reconnect it directly. Within droids, stage B's
TTL refresh covers list changes, and a subscribed namespace calls
`Subscribe` again for its URIs whenever it reads or lists, and on a bounded
timer while subscriptions exist, which re-opens any stream go-sdk cleared. A
proper fix needs go-sdk to report or re-open ended listen streams. That
would be an upstream change, which is the user's call.

As built:
- On a `2026-07-28` session, a namespace with subscriptions calls
  `Subscribe` again for each of them every 30 seconds, and whenever the model
  lists or reads its resources. go-sdk does nothing for a subscription whose
  stream is open and re-opens one it forgot, so a renewal sends nothing while
  streams stay open. A server that keeps refusing a resource sees at most
  one attempt for it per renewal.
- Older sessions keep subscriptions on the server, so nothing renews them.
- The timer runs only while subscriptions exist and a session is connected.
  A reconnect renews them and starts it again; unsubscribing from the last
  resource, logging out, and closing stop it. Closing waits for a renewal in
  progress, so none opens a stream on a closing session.
- The list-changed stream that `Connect` opens can't be re-opened through
  go-sdk's API. A server whose stream dropped is re-read when its tool list's
  `ttlMs` expires, and go-sdk re-reads resource lists by theirs.

**E. Task status** waits for go-sdk's tasks extension support.
