# 0093: Let the model reload its own session

## Status

Accepted

## Context

A loaded session reads its context guidance, skills, prompt commands, subagent
definitions, MCP configuration, and plugins once, and a person applies later
edits with the client reload command. Models often make those edits for the
user. Without a way to reload, the model must ask the person to run the
command before the change takes effect.

Session reload is authoritative server state. It already runs during active
work: it rebuilds the session's runtime bundle, replaces the droid's request
configuration for the next provider request, restarts the session's plugins,
and leaves the previous configuration in place when the replacement can't be
built or applied.

Subagent runtimes have no reload. A child builds its prompt and tools when it
opens and keeps them.

## Decision

Kit gives every top-level session a `reload_session` model tool. It takes no
arguments and reloads the calling session through the same session manager
operation as the client reload command, so the two have the same effects,
serialization, failures, and diagnostics. It never names another session and
never restarts the server.

The tool runs inside one of the calling session's turns. The reload neither
waits for that turn nor for another transition of the session: when a model
change, compaction, cwd change, or other reload holds the session's
transition, the tool reports that the session is busy and the turn continues.
The next provider request of the same turn uses the reloaded configuration.
Calls later in the same model response keep the configuration that response
was produced with.

Subagents don't receive the tool, so a child never reloads its parent.

The tool is an ordinary tool call. Tool-call interceptors see it before it
runs and may reject it. Like a client reload, it stops every plugin instance,
so later calls run without an interceptor until its plugin's next generation
registers one. Kit accepts that window for the model's reload as it does for a
person's.

## Required properties

- The tool reloads only the calling session's runtime.
- A reload from the tool and one from a client produce the same runtime.
- The tool can't deadlock with its own turn or wait on another transition.
- A failed reload leaves the previous configuration active and is the tool's
  error result.
- History, pending boundaries, queued follow-ups, the event stream, background
  tasks, direct bash commands, and subagent conversations are preserved.
- The tool grants no approval and bypasses no interceptor.
- The result lists a bounded number of bounded diagnostic lines and carries
  no file contents.

## Consequences

The model can apply configuration it writes without the person's help. An
interceptor that must keep its approvals continuous rejects `reload_session`.
A child that needs its parent reloaded asks the parent or the person. Making
interception continuous across plugin restarts would change every reload and
is a separate decision.
