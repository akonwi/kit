# Developing the Kit session API and client SDKs

Kit has one session protocol and multiple client implementations. A capability is
complete only when the canonical contract, server, maintained clients, generated
artifacts, and compatibility checks agree.

This guide is procedural. The architectural decisions remain authoritative:

- [ADR 0031](adrs/0031-publish-go-defined-openapi-contract.md): Go-defined OpenAPI contract
- [ADR 0032](adrs/0032-model-protocol-variants-as-discriminated-unions.md): closed protocol unions
- [ADR 0034](adrs/0034-use-one-error-body-for-the-session-api.md): declared errors
- [ADR 0035](adrs/0035-describe-server-push-streams-in-the-session-contract.md): SSE streams
- [ADR 0038](adrs/0038-expose-a-typed-go-client-api.md): public stateful Go client

## Ownership

| Concern | Owner |
| --- | --- |
| Wire records, enum values, validation | `api/contract` |
| Operation method, path, parameters, responses, errors, and stream metadata | `internal/httpapi` catalog |
| Committed language-neutral contract | `api/kit-session.openapi.json` |
| Server behavior | `internal/server` and the owning domain package |
| Go transport mechanics | `internal/clienttransport` |
| Public Go behavior and state | `api.Client`, `api.Session`, and public handles |
| Swift generated transport/types | `apps/apple/KitShared/Sources/KitClient/GeneratedSources` |
| Swift semantic behavior and projections | `apps/apple/KitShared/Sources/KitClient` |

There must be one canonical wire record and one production Go client behavior.
Do not add parallel request records, raw HTTP calls in maintained clients, or a
second reconnect/cache implementation.

## Scripted client fixtures

For tests that need a real HTTP client and canonical session SSE without a Kit
Server daemon, use `internal/kittest`. The same `kittest.Approval()` scenario
can run directly in `droidstest.NewScriptedDroid` or behind the loopback stub:

```go
script := kittest.Approval()
stub := kittest.NewServer(t, script)
// AccessToken is an inert placeholder required by the Endpoint constructor.
client, err := kit.Connect(ctx, kit.Endpoint(stub.URL, kit.AccessToken("unused-test-token")))
if err != nil {
    t.Fatal(err)
}
t.Cleanup(func() { _ = client.Close() })
session, err := client.Attach(ctx, kittest.SessionID)
if err != nil {
    t.Fatal(err)
}
_, err = session.SendMessage(ctx, kit.Message{Text: "Draft a release note"})
if err != nil {
    t.Fatal(err)
}
// session.Watch(ctx) now starts with a snapshot containing two pending requests.
// RespondInteraction uses their request IDs; stub.Submissions() records inputs.
```

The stub starts idle and publishes canonical events in response to each
matched input. `kittest.Approval()` exercises scoped request settlement.
`kittest.PartialFailure()` streams a partial reply, reports a failed turn,
then accepts a fresh prompt in the same session. `kittest.ToolWithBoundaries()`
exercises a canned tool call and context arriving before and during a turn.
Or pass your own
[`droidstest.Script`](https://github.com/akonwi/droids#test-a-droids-sdk-consumer).

See the [SDK scenario test](../internal/kittest/scenario_test.go) and
[Kit client test](../api/scripted_fixture_test.go). The stub covers scripted
session behavior, not server discovery, steering, or other daemon features.
Use client-specific presentation fixtures for rendering tests that do not need HTTP.

## Adding a capability

### 1. Decide whether the wire contract changes

A Go convenience method that composes existing operations may require only a
public Go API change. A new route, field, enum value, error, event, or payload
changes the wire contract and must follow the remaining steps.

For wire changes:

1. Add or update records and validation in `api/contract`.
2. Add or update the typed operation in the `internal/httpapi` catalog,
   including every success response and declared error.
3. For SSE, declare record names, payload schemas, resumability, and the encoded
   record bound as required by ADR 0035.
4. Implement the server handler through the catalog. Do not add an unregistered
   route or hand-maintained duplicate path.
5. Decide compatibility explicitly. Additive optional fields and operations are
   normally protocol-compatible. Removing or reinterpreting fields, tightening
   accepted shapes, and changing required values or union behavior are breaking
   and require a `SessionProtocolVersion` bump.

An operation is retired in two steps. First mark it `Deprecated` in the
catalog, which the OpenAPI document publishes, and move every maintained client
off it. Once no maintained client calls it, remove it from the server, the
catalog, the Go client, and the generated clients. Removing a deprecated
operation needs no protocol bump, and the compatibility gate accepts it: every
other operation still matches exactly, and an older client that still calls the
removed one gets an unrouted `404` for it alone. The release notes say which
released clients lose what.

Use stable error codes and closed discriminated unions. Clients must not infer
behavior from error strings or unknown union shapes.

A union is closed for a protocol version unless it is open. Adding a kind to
a closed union is breaking: the Go client and generated Swift reject a kind
they don't know (ADR 0032), and the compatibility gate reports the new `oneOf`
variant. The `SessionEvent` union is open (ADR 0072): clients skip an event
whose kind they don't know, and the gate accepts a variant added to a union
the released contract declares open (`x-kit-open-union`). A new session event
kind is therefore additive. It still needs a case in each client that shows
it.

Clients ignore members they don't know in everything the server sends,
at any depth, including members a union variant doesn't declare (ADR 0095).
The contract allows additional properties in every schema a response, error,
or stream record reaches; schemas only requests reach stay closed, and the
server rejects unknown request members. A new optional member of a record the
server sends is therefore additive. Clients released before ADR 0095 still
reject it, so on routes that don't check the protocol, such as
`/v1/settings`, send a new member only when its value differs from the
default those clients assume. Removing a member, making one required, or
changing its type or meaning is still breaking. Session routes require an
exact protocol match.

`SessionProtocolVersion` identifies a released compatibility boundary, not each
individual wire-changing commit. Multiple breaking changes merged after the
latest stable release share one next protocol number. Increment it again only
after a stable release has published the current number.

### 2. Update the public Go client

Add the typed transport operation under `internal/clienttransport`, then expose
client-owned behavior through `api.Client`, `api.Session`, or a public handle.
Public capabilities are direct methods rather than optional capability facets.

Keep these ownership rules:

- `api.Client` owns connection compatibility, lifetime, and concurrent sessions.
- `api.Session` owns snapshot caching, mutation serialization, reconciliation,
  replay, resynchronization, and reconnect policy.
- caller cancellation detaches; it never implies turn or bash abort;
- malformed or undeclared responses become `ProtocolError`;
- declared failures become `ServerError` with stable codes;
- unsupported direct capabilities return the public unsupported error.

Test client-owned state and recovery with fake typed transports. Add focused
adapter tests only for mechanics not guaranteed by the shared catalog, such as
headers, redirects, SSE framing, cancellation, and bounded streaming content.
Do not add a duplicate production-server conformance suite.

If a new contract type must be convenient from the parent package, regenerate
and verify aliases:

```sh
go generate ./api
go test ./api/...
```

### 3. Regenerate the OpenAPI document

From the repository root:

```sh
go run ./internal/httpapi/openapi/cmd/emit
go test ./internal/httpapi/openapi
```

Commit `api/kit-session.openapi.json` with the source changes. Review its diff,
not merely the generator result. CI compares it with the released contract and
requires a protocol bump for breaking changes.

The document declares each error response once under `components/responses`,
named for the error variants it carries, such as `ConflictOrInstanceMismatch`.
Operations that answer a status with the same codes refer to the same entry.
Inlining an envelope in every operation multiplies the generated Swift client,
which every Apple build compiles.

Check compatibility locally with the oasdiff version CI installs:

```sh
go install github.com/oasdiff/oasdiff@v1.33.0
scripts/check-openapi-compatibility.sh "$(gh api repos/akonwi/kit/releases/latest --jq .tag_name)"
```

When oasdiff reports a break that changes no client-visible wire behavior,
such as publishing a schema the released contract described incorrectly, the
finding may be excused in `scripts/openapi-compatibility-exceptions.txt`
instead of bumping the protocol. Each line is the finding's method, path, and
complete text, so it excuses exactly that finding. Record why in the file, and
remove the line once the latest release publishes the change.

### 4. Update the Swift client

Regenerate the committed, tag-filtered Swift transport and types:

```sh
apps/apple/KitShared/script/generate_openapi.sh
apps/apple/KitShared/script/generate_openapi.sh --check
```

Generated code is only the wire layer. Update `apps/apple/KitShared/Sources/KitClient`
when the capability needs semantic projection, validation not expressible in
OpenAPI, state caching, retries, replay, or UI-facing behavior. Use the generated
operation and schema types rather than introducing a raw URLSession route.

Add focused Swift tests for the generated-operation integration and handwritten
behavior. Then run:

```sh
cd apps/macos
xcodebuild -scheme Kit -destination 'platform=macOS' \
  -derivedDataPath .build/xcode -skipPackagePluginValidation test
```

The live-server smoke suite is optional and must use isolated state as described
in [`apps/macos/README.md`](../apps/macos/README.md). It is not a substitute for
contract and client-owned behavior tests.

### 5. Update maintained callers and documentation

Use the new direct API in the native TUI, print mode, the macOS client, and the
iPhone app where applicable. Do not restore imports of retired internal client stacks or add
caller-owned reconnect loops.

Document public lifecycle, cancellation, error, or compatibility behavior when
it changes. File outstanding or deferred client work as a GitHub issue, not in
an ADR or an informal checklist.

## Definition of done

- [ ] Canonical records and validation are updated in `api/contract`.
- [ ] The typed operation and all declared errors/stream metadata are catalogued.
- [ ] The server implements the catalogued operation.
- [ ] The public Go client exposes the capability at the correct ownership layer.
- [ ] Go state/recovery and necessary transport mechanics have focused tests.
- [ ] Parent-package aliases are regenerated when required.
- [ ] The committed OpenAPI document is regenerated and reviewed.
- [ ] Swift generated sources pass their staleness check.
- [ ] Handwritten Swift behavior/projections and tests are updated when needed.
- [ ] Maintained callers use the public capability without raw transport logic.
- [ ] Compatibility is additive or accompanied by a protocol-version decision.
- [ ] Formatting, build, vet, isolated Go tests, and relevant race tests pass.
- [ ] macOS tests pass for changes affecting the Swift client.
