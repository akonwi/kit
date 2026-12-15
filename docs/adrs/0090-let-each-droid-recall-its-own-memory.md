# 0090: Let each droid recall its own memory

## Status

Accepted.

## Context

Compaction replaces a droid's active context with a summary and a recent
tail. The summary omits tool output, thinking, and detail the summarizer did
not anticipate needing, so a long-running conversation loses exact facts it
once had: an error message, a file's contents, a decision's wording. The
droid's message history keeps all of it, immutably, but the model cannot
reach it.

Pre-computed memory (extracted facts, rolling summaries, embeddings) guesses
at future questions when it compresses. Searching the source history defers
that compression until a question exists, and lets the model decide what is
relevant.

## Decision

Droids gives every droid bounded, read-only recall of its own conversation.
`Droid.SearchMemory` finds earlier messages that contain every term of a query
and returns snippets with references. `Droid.ReadMemory` returns the exact
text around a reference. `SearchMemoryTool(name)` and `ReadMemoryTool(name)`
expose them to the model under names the application chooses.

Memory reads the droid's own Store. It takes no conversation or session
argument and cannot reach another conversation. It needs no index, schema,
migration, background summarizer, or embedding pipeline, and writes nothing.

### What memory shows

Memory is the model's view of its own conversation: user input as the model
received it, assistant text, tool calls with their arguments, tool result
text and error status, and context messages with their framing. It omits
thinking and its signatures, provider metadata and replay signatures, tool
result details, file and image data, and compaction summaries; attachments
appear as placeholders. `History` remains the complete record for
applications.

Memory leaves out its own activity so recall does not find itself: calls to
tools marked as memory tools, and results whose details carry the
`droids_memory` marker, which still identifies them after a tool is renamed.
A read shows such messages as omitted so the conversation's order stays
visible. A search covers history up to the newest message when it begins.
Text the model copies elsewhere, into a file or another tool's arguments, is
ordinary history.

### References

A `MemoryRef` is a message's history sequence and its message ID. Both are
stable across restarts and compaction. Fork copies history in order with each
message's ID; with MemoryStore and sqlitestore, which number history from 1
without gaps, it also keeps sequences, so a reference from before a fork
names the same message in both conversations. A read whose message ID does
not match the message at its sequence fails rather than returning another
message.

### Bounds

A query is 1–200 bytes of 1–8 terms of at least two characters; every term
must appear, ignoring case, and a quoted phrase is one term. A search returns
at most 20 matches, newest first, with snippets of at most 300 bytes. One
search examines at most 2,000 messages and 16 MiB of remembered text, and says
where to continue. A read covers at most 10 messages on each side of a
reference and returns at most 24 KiB; one message reads in 16 KiB pieces with
an offset that continues it.

### Kit

Every Kit session droid, persistent or temporary, and every subagent droid
has `search_memory` and `read_memory`. A temporary session's memory ends with
the session ([ADR 0009](0009-keep-temporary-sessions-process-local.md)).
Deleting a session removes its memory with its droid store
([ADR 0028](0028-hard-delete-persisted-sessions.md)); copies a fork made
before the deletion are the fork's own history. Clients present the calls as
ordinary tool calls; the session protocol, plugin protocol, and storage are
unchanged.

## Alternatives

Read-only SQL over a projection of the history would let the model express
arbitrary queries, but it needs a materialized projection per call for
in-memory stores, an authorizer, and work limits, and offers little that
filtered search and read windows do not.

A full-text index would make large histories faster to search. It is a
derived store with its own migration and deletion obligations, and can be
added behind the same methods if bounded scans prove too slow.

Automatic summaries or embeddings compress at write time, which is what this
decision avoids.
