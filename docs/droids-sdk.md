# Droids in Kit

## Status

Accepted

## Purpose

Kit's sessions run on [droids](https://github.com/akonwi/droids), an
application-neutral Go runtime for autonomous model agents. This document
describes how Kit depends on and hosts that runtime. The runtime's own API and
behavioral contracts are specified in the droids repository's
[`docs/spec.md`](https://github.com/akonwi/droids/blob/main/docs/spec.md),
and its architecture decisions are in its
[`docs/adrs`](https://github.com/akonwi/droids/tree/main/docs/adrs). Kit's
ADRs that were moved there keep the parts that concern Kit as a host, and
[ADR 0104](./adrs/0104-consume-droids-as-an-external-module.md) sets the
module boundary.

## Dependency

Kit imports the runtime from the `github.com/akonwi/droids` module family:

```text
github.com/akonwi/droids                 runtime, domain types, providers, tools, MemoryStore
github.com/akonwi/droids/alarm           durable conversation alarms
github.com/akonwi/droids/sqlitestore     CGO-free SQLite Store and migrations
github.com/akonwi/droids/droidstest      scripted fake and Store conformance support
github.com/akonwi/droids/mcp             MCP namespace tools and transport contracts
github.com/akonwi/droids/anthropicoauth  Anthropic OAuth protocol helpers
github.com/akonwi/droids/openaicodex     OpenAI Codex OAuth protocol helpers
```

`go.mod` and `apps/cli/go.mod` require the same tagged release. Maintained
clients do not import droids; they consume Kit's session protocol and client
projections.

## Changing the runtime

1. Make and test the change in the droids repository, following its
   `AGENTS.md`, and release it with a new tag.
2. In Kit, raise the required version in both modules:

   ```sh
   go get github.com/akonwi/droids@vX.Y.Z && go mod tidy
   (cd apps/cli && go get github.com/akonwi/droids@vX.Y.Z)
   ```

   Don't run `go mod tidy` in `apps/cli`: it can't see the Go that Ard
   generates and would drop requirements the build needs.

3. Run Kit's validation.

To develop both together, point Kit at a local checkout with a `go.work`
file or a temporary `replace` directive. Do not commit either.

## Kit adapter boundary

Kit configures droids with:

- authenticated providers;
- Kit coding and plugin tools;
- a dedicated SQLite Store and database path for each session;
- retry and execution settings;
- optional compaction prompt/model overrides.

Kit allocates a distinct database path for each session's droid. It does not
attach droids to Kit's server-wide database or reuse one SQLite Store across
sessions.

Kit projects droid snapshots and events into its protocol. It does not reserve
parallel run records, perform retries, decide compaction, or settle executions
itself. Kit's follow-ups are the droid's queued prompts; Kit follows the turns
the queue starts. Kit's session protocol reports total cache writes
(`CacheWrite`), not the one-hour subset.

The Kit session supervisor may load, retain, evict, and shut down droid
instances. Client disconnect does not abort them. The droid remains the
authority for prompt admission and abort.
