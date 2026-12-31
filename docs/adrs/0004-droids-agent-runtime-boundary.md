# 0004: Model a droid as an autonomous agent runtime

## Status

Moved to [droids ADR 0007](https://github.com/akonwi/droids/blob/main/docs/adrs/0007-model-a-droid-as-an-autonomous-agent-runtime.md) with the runtime
([ADR 0104](./0104-consume-droids-as-an-external-module.md)). The text
as accepted here is at [0004 in Kit commit f2ea6aa8](https://github.com/akonwi/kit/blob/f2ea6aa85281a2b3958f581cce95417329abd790/docs/adrs/0004-droids-agent-runtime-boundary.md).

## Kit integration

Kit acts as an operator console and host for droids:

```text
Kit
  constructs and configures droids
  supplies concrete adapters and shared resources
  supervises process lifetime
  routes authenticated client operations
  projects droid events and snapshots into Kit's protocol
  presents droid state in terminal and web clients
```

Kit owns:

- daemon and server lifecycle;
- session discovery and application metadata;
- authentication and provider, tool, and plugin composition;
- selecting droid configuration from user settings;
- one dedicated SQLite Store and database path per session droid;
- external-service adapters;
- process supervision for parent and child droids;
- protocol validation, client synchronization, and transport backpressure;
- transcript, Activity, composer, queue, retry, and error presentation.

Kit does not maintain a parallel agent state machine. Its session host delegates
prompt admission, retries, compaction, tool-call admission, continuation, abort,
and settlement to the selected droid. Kit may own a caller-level queue for
deferred follow-up prompts.

The interaction is:

```text
client prompt
  Kit authenticates and selects a droid
  droid admits prompt + turn + execution through its Store
  Kit returns the projected execution handle

droid runs autonomously
  Kit projects durable and live events to attached clients
  clients render the projected state

client steering prompt / abort
  Kit validates and routes the request
  droid performs the transition
  Kit projects the result
```

Each child agent is another configured droid. A supervisor submits child
completion as a boundary message to the parent droid; the parent owns its
admission, ordering, and consumption.
