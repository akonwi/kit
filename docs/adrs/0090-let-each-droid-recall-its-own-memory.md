# 0090: Let each droid recall its own memory

## Status

Moved to [droids ADR 0015](https://github.com/akonwi/droids/blob/main/docs/adrs/0015-let-each-droid-recall-its-own-memory.md) with the runtime
([ADR 0104](./0104-consume-droids-as-an-external-module.md)). The text
as accepted here is at [0090 in Kit commit f2ea6aa8](https://github.com/akonwi/kit/blob/f2ea6aa85281a2b3958f581cce95417329abd790/docs/adrs/0090-let-each-droid-recall-its-own-memory.md).

## Kit

Every Kit session droid, persistent or temporary, and every subagent droid
has `search_memory` and `read_memory`. A temporary session's memory ends with
the session ([ADR 0009](0009-keep-temporary-sessions-process-local.md)).
Deleting a session removes its memory, and its index, with its droid store
([ADR 0028](0028-hard-delete-persisted-sessions.md)); copies a fork made
before the deletion are the fork's own history. Clients present the calls as
ordinary tool calls; the session protocol, plugin protocol, and storage are
unchanged.
