# MCP code mode

With code mode on, a session that has MCP servers also has the `codemode`
tool. The model writes one JavaScript program that calls the servers'
read-only tools, pages through, filters and joins their results, and returns
only the answer. Large reads, and lookups that join one server's results
against another's, then cost one tool call and a short answer instead of a
call, and its whole result, for every page.

The decision and the evaluation behind it are in
[ADR 0094](../adrs/0094-run-javascript-programs-across-mcp-namespaces.md).

## Turning it off

Code mode is a setting of the Kit server, on by default. Turn off **Code
mode** in the terminal client's `/settings` or in the Mac app's Settings ›
Models, or set `mcp.codeMode` in the server's `$KIT_HOME/settings.json`:

```json
{
  "mcp": {
    "codeMode": false
  }
}
```

It applies to every MCP server of every session on that server, when a
session runtime next loads or reloads its MCP servers (for example after a
[reload](session-reload.md)). A value that isn't a boolean is logged as a
warning in the server's log and treated as on. MCP server configuration has
no code mode field, so `.mcp.json` files stay portable.

## What a program can do

A program runs as the body of an async function on QuickJS, an ES2023 engine
inside the Kit server. Each MCP server is an object in the global `mcp`, keyed
by its namespace tool's name, and usually also a global of its own (`-`
becomes `_`). A remote tool is a method that takes its arguments as one
object:

```js
const page = await storage.list_buckets({ cursor })
const team = await mcp["team-directory"].get_team({ id })
```

A result is the tool's structured content when it has some, and otherwise its
text. A failed call rejects with an `Error`. There is no console, timer,
`fetch`, `require` or `import`.

A program may call only tools their server marks `readOnlyHint: true`; the
namespace's `describe` shows **Read-only: yes** for them. Anything else stays
an ordinary `call`, so every write is a separate, visible tool call. The hint
is the server's own claim: if a server marks a tool that writes as read-only,
a program can write through it, and turning code mode off is the remedy.

Remote calls inside a run aren't confirmed or hooked one by one; the run is.
A server's question or an OAuth sign-in during a run reaches the person as it
does during `call` ([MCP authorization](mcp-authorization.md)), and time spent
waiting for the answer doesn't count against the run. Subagents get `codemode`
with the MCP servers they borrow from their session, and, as with `call`,
can't be asked.

## Limits

| Bound | Limit |
| --- | --- |
| Program source | 64 KiB |
| Remote calls | 200 |
| Running time, not counting time waiting for the person | 60 s |
| Engine memory | 64 MiB |
| Remote result bytes received | 8 MiB |
| Call depth | 5,000 frames |
| Answer returned to the model | 32 KiB |

A run that reaches one stops with an error naming it. The memory and
call-depth bounds are enforced by the engine, which raises them as errors a
program can catch; a program that catches one and goes on still can't exceed
the bound.

## What a run records

The model reads the answer, or the error that stopped the run: a syntax
error at its line and column (nothing ran), an uncaught error with its program
frames, or the bound reached. Each remote call is shown as progress while the
run is in flight. The result's details record the outcome (`answered`,
`syntax_error`, `error` or `limit`, with the bound), and every remote call
with its namespace, tool, arguments (or only their size, past 4 KiB),
whether it succeeded and its result's size. Results themselves aren't kept.

A run interrupted while executing, for example by a server restart, isn't run
again.
