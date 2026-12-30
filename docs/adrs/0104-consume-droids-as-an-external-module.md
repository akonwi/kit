# 0104: Consume droids as an external module

## Status

Accepted

Supersedes [ADR 0043](./0043-publish-droids-from-the-kit-module.md).

## Context

Kit seeded its agent runtime from `github.com/akonwi/droids` commit `69dc707`
([ADR 0002](./0002-internalize-agent-core.md)) so the runtime and Kit's server
could change together while both were young.
[ADR 0043](./0043-publish-droids-from-the-kit-module.md) then published that
runtime from Kit's module as `github.com/akonwi/kit/droids`, versioned with
Kit's releases, so other Go applications could embed it while Kit kept
changing the two atomically.

The runtime is now stable. Its boundary, specified by
[ADR 0004](./0004-droids-agent-runtime-boundary.md), holds: Kit uses only the
public droids packages, and no droids package imports Kit. Keeping the source in
Kit's module no longer buys atomic changes Kit needs, and it costs the
runtime's other users: they take Kit's dependencies and releases to get it,
and the standalone `github.com/akonwi/droids` module remains on an older,
diverging design.

## Decision

The droids runtime lives in its own repository and module,
`github.com/akonwi/droids`, from release v0.5.0
([droids ADR 0006](https://github.com/akonwi/droids/blob/main/docs/adrs/0006-adopt-the-runtime-developed-in-kit.md)).
The package family keeps its shape under that module path:

- `droids` for the runtime, domain types, providers, tools, and MemoryStore;
- `droids/alarm` for opt-in durable alarms;
- `droids/sqlitestore` for the CGO-free SQLite Store;
- `droids/droidstest` for the scripted fake and Store conformance support;
- `droids/mcp` for MCP namespace tools and transport contracts;
- `droids/anthropicoauth` and `droids/openaicodex` for OAuth protocol helpers.

Kit has no `droids` directory and no `github.com/akonwi/kit/droids` packages.
It requires a tagged release of `github.com/akonwi/droids` in `go.mod`, and
`apps/cli` requires the same version. A committed `go.mod` never replaces the
module with a local path. A change Kit needs in the runtime is made, tested,
and released in the droids repository first, then adopted by raising Kit's
required version; a temporary local `replace` or `go.work` may be used to
develop both together but is not committed.

The module boundary keeps the invariants ADR 0043 set: droids does not import
Kit or depend on Kit's state, Kit's maintained clients consume Kit's session
protocol rather than runtime types, and the server remains authoritative for
sessions. The droids API and behavior specification lives in the droids
repository; [`../droids-sdk.md`](../droids-sdk.md) describes how Kit hosts the
runtime.

## Consequences

Positive:

- droids versions and releases are independent of Kit's;
- other applications embed the runtime without depending on Kit's module;
- the module boundary makes it impossible for droids to import Kit internals.

Trade-offs:

- a change spanning droids and Kit needs a droids release before Kit can
  merge it;
- Kit's tests no longer run against unreleased runtime changes unless a
  developer points Kit at a local droids checkout;
- the runtime's history before v0.5.0 remains in Kit's repository.

## Related

- [ADR 0002: Internalize the droids agent core during the rewrite](./0002-internalize-agent-core.md)
- [ADR 0004: Model a droid as an autonomous agent runtime](./0004-droids-agent-runtime-boundary.md)
- [ADR 0043: Publish droids from the Kit module](./0043-publish-droids-from-the-kit-module.md)
- [`../droids-sdk.md`](../droids-sdk.md)
- [`github.com/akonwi/droids`](https://github.com/akonwi/droids)
