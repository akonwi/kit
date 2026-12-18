# 0094: Run JavaScript programs across MCP namespaces

## Status

Accepted. Builds on [ADR 0081](0081-let-mcp-servers-ask-the-person-through-droids-interactions.md)
(questions from MCP servers) and [ADR 0028](0028-own-mcp-transport-construction.md)
(MCP transports).

## Context

`droids/mcp` exposes each configured MCP server as one namespace tool with
the actions `list`, `search`, `describe`, `call`, `resources`, `read`,
`subscribe` and `unsubscribe`. Each `call` is one model round trip, and its
whole result enters the conversation. A task that pages through a large
collection, or joins one server's results against another's, costs a
request and the full text of every intermediate result.

Code mode lets the model write one program that makes those calls, across
any of the connected servers, filters and joins their results, and returns
only the answer.

An offline harness with live runs compared four ways of doing the same work
on two models, Claude Opus 5.5 and GPT-6.2 Sol at high effort. Its ten
generated tasks page through up to several hundred records and filter them
with other calls' results, among decoys that catch plausible mistakes.

| Way | Correct (Claude / GPT) | Programs that failed to run | Tokens for all ten (Claude / GPT) |
|---|---|---|---|
| Ordinary tool calls | 10 / 9 | — | 1,892k / 1,087k |
| Ard, typed records | 9 / 10 | 16 of 29 / 37 of 52 | 181k / 184k |
| Ard, JSON values | 10 / 10 | 39 of 55 / 22 of 32 | 452k / 136k |
| JavaScript | 10 / 10 | 0 of 10 / 0 of 10 | 64k / 34k |

Every JavaScript task took one program and one answer, the fewest requests
possible. Programs made 4 to 127 tool calls each. Ard's type checking caught
mistakes before any tool ran, but models spent most of their Ard requests
learning its syntax, and typed results gave no consistent advantage over
JSON. A language models already write well matters more than checking.

MCP servers are where code mode applies first: their results are JSON, and
joining data from several servers is work the model otherwise does by
copying results between calls. Starting there also limits code mode to
read-only work through servers the person already connected, so it can be
assessed before it reaches Kit's own tools.

## Decision

### A Kit server setting adds the `mcp_run` tool

Code mode is one setting of the Kit server, on by default. The `mcp.codeMode`
boolean in `$KIT_HOME/settings.json` turns it off for every MCP namespace on
that server:

```json
{
  "mcp": {
    "codeMode": false
  }
}
```

A non-boolean value produces a settings warning and uses the default. A
changed value takes effect when a runtime loads or reloads its MCP
namespaces. MCP server configuration has no code mode field, so shared
`.mcp.json` files stay portable to other MCP clients.

With the setting on, a conversation that has at least one MCP namespace also
has the `mcp_run` tool. Its `code` field is a JavaScript program (ES2023),
run as the body of an async function: it may `await`, and it `return`s the
answer as a string. Any other value it returns is encoded as JSON, and an
error it throws ends the run. Namespace tools keep all their actions, so a
single lookup remains one `call`. droids reserves the `mcp_` prefix, so no
namespace tool can share the name.

`mcp_run` runs as one tool call through droids' normal validation, hooks,
confirmation and durable phases.

### Each namespace is an object

Every namespace the conversation has is an object in the global `mcp`, keyed
by its tool name, and also a global of its own under that name with `-`
replaced by `_` when that is a valid identifier that does not shadow a
built-in or another global. A remote tool is a method of its namespace
object, named as the server names it, that takes the tool's arguments as one
object:

```js
const page = await storage.list_buckets({ cursor })
const team = await mcp["team-directory"].get_team({ id })
```

Methods return promises, so programs `await` them; remote calls run one at a
time. A result is the call's `structuredContent` when present, as a plain
object, and otherwise its text content as a string. A result with `isError`
rejects with an `Error` whose message is its text. Reading a method a
namespace lacks throws an error that names the closest of its tools. A
namespace connects on its first call, as it does for `call`, and compiling
the program never connects.

For example, with a `storage` server and a `team-directory` server, to find
the largest bucket whose owning team is archived:

```js
const archived = new Map()
let best = null
let cursor
do {
  const page = await storage.list_buckets({ cursor })
  for (const bucket of page.items) {
    const team = bucket.owner_team_id
    if (!team) continue
    if (!archived.has(team)) {
      archived.set(team, (await mcp["team-directory"].get_team({ id: team })).archived)
    }
    if (archived.get(team) && (!best || bucket.size_bytes > best.size_bytes)) best = bucket
  }
  cursor = page.next_cursor
} while (cursor)
if (!best) throw new Error("no bucket owned by an archived team")
return best.name
```

There is no `console`, timer, `fetch`, `require` or `import`; the namespaces
are the only way out of the program.

### Programs call read-only tools only

A program may call a remote tool only if its server marks it with
`readOnlyHint: true`. Calling any other tool throws an `Error` that names the
tool and says to use the namespace's `call`, so every write stays a
separate, visible tool call. The hint is the server's own claim; code mode
trusts it as far as the person trusts the servers they connected.

### Discovery stays outside programs

The model learns a server's tools with its namespace's `list`, `search` and
`describe` before it writes a program, as it does before a `call`.
`describe` shows a tool's input schema, its output schema when the server
declares one, and whether a program may call it. For a tool without an
output schema, the model learns the shape from a `call`. `mcp_run`'s
description lists the namespaces available to programs, with each one's
description.

### The engine

Programs run on `modernc.org/quickjs`, QuickJS translated to pure Go, so the
release build stays CGO-free. Each run gets a fresh engine. Kit compiles the
whole program before running any of it, so a syntax error calls nothing and
names its line and column in the model's program. Errors thrown at run time
list the program's frames, with repeated frames collapsed and at most eight
listed.

The engine runs on `modernc.org/libc`, as Kit's SQLite store does. Translated
packages are generated against one `libc` version and must run on exactly
that version, and Go builds every package with one: the highest any
dependency requires. A mismatch builds without complaint. Kit therefore pins
`modernc.org/quickjs`, `modernc.org/libquickjs` and `modernc.org/sqlite` to
releases that require the same `libc` version, and a test fails the build
when the `libc` version Go selects differs from the one either SQLite or
libquickjs requires. They are upgraded together.

Each run sets the engine's call-depth limit to 5,000 frames explicitly. The
translated engine recurses on the goroutine's stack, and libquickjs releases
before v0.16.0 start with a limit too large to stop recursion before that
stack overflows, which ends the process instead of raising an error.

### droids offers the seam; Kit owns the engine

`droids/mcp` lets an application call a namespace's remote tools on behalf
of a tool call it is executing: given the calling tool context, a namespace
name, a remote tool and its arguments, the manager calls it with the same
connection, attribution, progress, elicitation and authorization the
namespace's `call` action has. It also reports which namespaces a
conversation has and each remote tool's annotations.

Kit implements `mcp_run` in `internal/codemode`, and offers it beside the
namespace tools when `mcp.codeMode` is on. droids gains no engine
dependency.

### Subagents

A subagent's `mcp_run` has an object for each namespace it borrows from its
owner. Subagents cannot ask the person, so a server's question or a sign-in
during their run fails as it does during their `call`.

### Questions and sign-ins mid-run

A program's remote calls carry the `mcp_run` call's tool context, so a
server's question or an OAuth sign-in during a run reaches the person
exactly as it would during the namespace's `call` (ADR 0081). Remote calls
run one at a time, so at most one question is open. Cancelling the run
interrupts the program and cancels the remote call in flight.

### Bounds

Bounds apply to the whole run, across every namespace it calls:

| Bound | Default |
|---|---|
| Program source | 64 KiB |
| Remote calls | 200 |
| Wall clock, not counting time waiting for the person | 60 s |
| Engine memory | 64 MiB |
| Remote result bytes held | 8 MiB |
| Call depth | 5,000 frames |
| Answer returned to the model | 32 KiB |

A run that reaches one stops with an error naming the bound and its value.

### What a run reports

A run returns the answer text, or the error that stopped it: a syntax error
at its position, an uncaught error with its program frames, or the bound it
reached. A program that fails to compile calls nothing.

Its details record the outcome and every remote call, in order, with its
namespace, tool and arguments, whether it succeeded, and the size of its
result. They do not keep results. Each remote call is also published as
progress while the run is in flight, so the UI can show it live.

```json
{
  "outcome": "answered",
  "calls": [
    {"namespace": "storage", "tool": "list_buckets", "args": {}, "ok": true, "bytes": 41208},
    {"namespace": "team-directory", "tool": "get_team", "args": {"id": "team-001"}, "ok": true, "bytes": 96},
    {"namespace": "storage", "tool": "list_buckets", "args": {"cursor": "c2"}, "ok": true, "bytes": 40977}
  ],
  "remote_bytes": 82281
}
```

The outcome is one of `answered`, `syntax_error`, `error` (the program threw
or failed) and `limit`, the last naming the bound.

### Interruption

A run is one tool call. If it is interrupted while executing, droids treats
continuing as unsafe, as it does for any tool call, and does not run it
again. The progress already published records which remote calls began.

### Guidance

`mcp_run`'s description is the complete reference: how a program is run and
returns, the namespace objects and how results and errors arrive, what is
unavailable, and the available namespaces. Models need no guide to the
language itself.

### Assessing the rollout

Code mode extends beyond MCP only if it pays off here. The measures:

- tokens per task with code mode, against the same tasks with code mode
  off;
- the share of runs that fail, by outcome, and the runs taken before one
  succeeds;
- the share of MCP work done through `mcp_run` rather than `call`, and how
  often a run uses more than one namespace;
- bounds reached.

Every run's details carry what the last three need, so they can be
aggregated from session data.

## Alternatives considered

### Ard

Rejected for code mode. Ard checks a whole program's types before it runs,
which catches a misspelled field before any call, but models had not seen
its syntax: about two thirds of their Ard programs failed to compile, and
JavaScript programs, unchecked, were as accurate at a fraction of the
tokens. Ard would also need in-memory source modules and JSON decoding that
ignores undeclared fields before it could serve MCP results.

### goja

Rejected. goja is a mature pure-Go JavaScript engine, but it has no memory
limit, and a program running inside the daemon must not be able to exhaust
the process's memory. It also adds about 8.8 MB to a stripped binary, against
about 2.3 MB for QuickJS beside Kit's SQLite.

### psychoscript

Rejected. psychoscript is a confined JavaScript interpreter with durable,
resumable runs, but it is TypeScript or Rust. Embedding it means a
JavaScript runtime as a user requirement, cgo, a WebAssembly runtime, or a
helper binary per platform.

## Consequences

- Large reads, and joins across servers, cost a fraction of the tokens.
- Writes never happen inside a program. A task that reads and then writes
  takes an `mcp_run` and a `call`.
- Remote calls inside a run are not confirmed or hooked one by one; the run
  is. The details and progress show each one.
- Nothing checks a program's use of results before it runs. A misspelled
  field reads as `undefined` and can turn a comparison quietly false.
- Every session with MCP namespaces has `mcp_run` unless its server turns
  code mode off.
- Code mode is all or nothing per Kit server. A server whose tools mislabel
  writes as read-only can't be excluded on its own; turning the setting off
  is the remedy, and until then a program can write through it without a
  visible `call`.
- SQLite and QuickJS upgrade together, on a shared `libc` release; either
  may wait for the other.
- Kit's stripped binary grows by about 2.3 MB.
