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
argument and cannot reach another conversation. It needs no background
summarizer or embedding pipeline.

### What memory shows

Memory is the model's view of its own conversation: user input as the model
received it, assistant text, tool calls with their arguments, tool result
text and error status, and context messages with their framing. It omits
thinking and its signatures, provider metadata and replay signatures, tool
result details, file and image data, and compaction summaries; attachments
appear as placeholders. `History` remains the complete record for
applications. A search also matches a tool result by its tool's name, which
precedes the result's text for searching but not in reads.

When a droid has memory tools, compaction places a notice after its summary:
the summarized messages are no longer in context, and their exact text,
including tool output the summary leaves out, can be searched and read with
the named tools. A model otherwise has no cue that what it no longer sees is
still there. The notice is a separate block of the summary message, and a
later compaction leaves it out of the summary it updates. The notice is left
out when only the summary without it would shrink context, so it never stops a
compaction.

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

### Index

A Store may implement `MemoryIndex`, an optional capability that keeps each
message's remembered text, lowercased, keyed by its history sequence. The
index is derived: droids builds it from history as searches need it, verifies
every candidate it returns against the message itself, and rebuilds it when
the way droids derives indexed text changes. A search extends the index over
at most 5,000 newly remembered messages, reads the messages the index does
not yet cover one by one, newest first, and reads only candidates among the
rest. A Store's index must return every entry that contains all the terms
and may return others, so search results are the same with or without one.
Indexed text leaves out only what memory always leaves out, so it does not
depend on which tools are memory tools.

MemoryStore keeps its index in memory. sqlitestore keeps it in the droid's
database file as a contentless FTS5 table of trigrams without positions,
which costs a small fraction of the indexed text's size and is removed with
the file. Its tables are created when a writable Store opens rather than by a
migration, so a release that does not know them still opens the database,
and the next search indexes what that release appended. A query asks for
every trigram of every term of three or more characters, which finds a
superset of the matches; shorter terms narrow nothing.

### Bounds

A query is 1–200 bytes of 1–8 terms of at least two characters; every term
must appear, ignoring case, and a quoted phrase is one term. A search returns
at most 20 matches, newest first, with snippets of at most 300 bytes. One
search examines at most 2,000 messages and 4 MiB of stored messages, or one
message larger than that, and says where to continue. It weighs each message's
stored size before decoding it, and loads messages in small pages, so it
decodes no more than it examines. Index catch-up reads at most 5,000 messages
and 8 MiB of stored messages per search, with the same exception for a single
larger message. A read covers at most 10 messages on each side of a
reference and returns at most 24 KiB: the message read gets up to 16 KiB and
its neighbors share the rest, at most 4 KiB each. An offset continues a
message that was cut.

### Kit

Every Kit session droid, persistent or temporary, and every subagent droid
has `search_memory` and `read_memory`. A temporary session's memory ends with
the session ([ADR 0009](0009-keep-temporary-sessions-process-local.md)).
Deleting a session removes its memory, and its index, with its droid store
([ADR 0028](0028-hard-delete-persisted-sessions.md)); copies a fork made
before the deletion are the fork's own history. Clients present the calls as
ordinary tool calls; the session protocol, plugin protocol, and storage are
unchanged.

## Alternatives

Read-only SQL over a projection of the history would let the model express
arbitrary queries, but it needs a materialized projection per call for
in-memory stores, an authorizer, and work limits, and offers little that
filtered search and read windows do not.

Building the index as messages are committed would keep it current without
work at search time, but it would add indexing to every commit and couple the
Store contract's commit path to memory. Extending it at search time keeps
commits unchanged, and covers histories written before the index existed.

A tokenized index (words rather than trigrams) would be smaller still, but it
matches words rather than substrings, so its results would differ from a
search of the messages themselves. Trigrams with positions would answer
phrase queries exactly, at several times the size; droids verifies every
candidate, so positions buy nothing.

Automatic summaries or embeddings compress at write time, which is what this
decision avoids.
