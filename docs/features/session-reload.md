# Reloading a session

Reload rebuilds a loaded session's configuration from disk and applies it to
the running session. It keeps the conversation and the work in progress.

## Starting a reload

- A person runs **reload** from the native command palette (`Ctrl+P`, or `/`
  from an empty composer).
- The model calls `reload_session`, usually after it has created or changed
  Kit configuration for the user. The tool takes no arguments and reloads
  only the session that calls it
  ([ADR 0093](../adrs/0093-let-the-model-reload-its-own-session.md)).

Both start the same reload. Neither restarts the server. Subagents don't
receive `reload_session`: a child's configuration is fixed when it opens, and
a child can't reload its parent. When a child needs a reload, it asks the
parent or tells the user.

## What reload applies

Reload rediscovers and replaces:

- [context guidance](context-guidance.md) (`AGENTS.md` files)
- [skills](skills.md), their catalog in the system prompt, and
  `activate_skill`
- [prompt commands](prompt-commands.md), including the `readClaudeConfigs`
  setting
- [subagent definitions](subagents.md) for later dispatches
- MCP server configuration
- plugins: every instance stops and new instances start, so plugins
  discovered or edited since the last start run, and their tools,
  interceptors, commands, and subagents register again
- the session model's context window from
  [model overrides](model-overrides.md)

Reload keeps the conversation history, pending boundaries, queued follow-ups,
the event stream that clients follow, running [background
tasks](background-tasks.md) and direct bash commands, and subagent
conversations, which keep the definitions they started with. It doesn't change
the session's model, thinking level, or [working directory](session-cwd.md).
The [compaction model](compaction.md) applies when a session runtime next
opens, such as after a server restart or a model change.

## Timing

Reload may run while a turn or a direct bash command is active. A provider
request already in flight keeps the configuration it captured. The next
provider request uses the reloaded system prompt and tools, whether it belongs
to the current turn or the next one.

When the model calls `reload_session`, the next request of the same turn uses
the reloaded configuration. Tool calls that come after `reload_session` in the
same response run with the previous configuration. A call to a tool from a
stopped plugin instance fails. A call is blocked when the reload changed
tool-call interception.

## Failure

If reload can't build or apply the replacement, the previous configuration
stays active and the error is reported: to the client for the palette
command, or as the tool's error result for `reload_session`. Reload is refused
while another change to the session is in progress, such as a model change,
compaction, or another reload.

A reload's diagnostics report omitted or invalid files. The palette shows them
in its result. A `reload_session` result lists up to 20 of them, one bounded
line each, and counts the rest. Plugins start after the reload has applied,
so a plugin that fails to start is reported the way any plugin failure is,
not in the result.

## Plugins and approvals

`reload_session` is an ordinary tool call. Tool-call interceptors see it
before it runs, named `reload_session`, and may reject it. Reload doesn't
grant approvals or bypass an interceptor.

Reload stops every plugin instance, including those whose interceptors
approve tool calls. Until a new instance registers its interceptor again,
later tool calls run without it, as the [plugin
protocol](../plugin-protocol/v2.md#tool-call-interception) describes. A
reload from the model behaves the same way here as one from the palette.
