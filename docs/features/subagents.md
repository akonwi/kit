# Subagents

Subagents are durable, asynchronous child executions owned by one persisted
parent session. They use independent model context and conversation storage
while sharing the parent's workspace and applicable coding guidance.

## Definitions

Kit discovers non-recursive Markdown definitions from:

1. `$KIT_HOME/agents/*.md`
2. `<session cwd>/.kit/agents/*.md`

Files are loaded in sorted filename order and the first definition for a name
wins, so user definitions override project definitions. A definition requires
frontmatter `name` and `description`, accepts an optional model selector, and
uses its Markdown body as child instructions. Unrecognized frontmatter fields,
such as a `tools` list written for another agent harness, are ignored. Both canonical `provider/model`
selectors and production-compatible model IDs are retained during discovery.
At delegation time, a bare model ID selects the first matching available provider
in provider registration order. An explicit `provider/model` selects only that
provider; it never switches providers to resolve an unavailable model. Kit stores
the resolved canonical selector for the child. If the requested model cannot be
resolved, the child inherits the active parent droid's model and thinking
configuration and the client shows an ephemeral warning toast.

```markdown
---
name: scout
description: Inspects a repository and reports concise evidence.
model: openai/gpt-5.6-sol
---
Inspect only. Cite exact file paths.
```

Malformed and duplicate definitions produce non-fatal diagnostics. Native
clients show each newly encountered diagnostic as a persistent warning toast;
the roster also retains the current warning count. Reload the session context
to apply changed definitions to an already loaded parent.

Once a durable child conversation exists, its effective model and thinking level
can be changed independently of its definition and parent. Thinking changes may
be applied while the child is running: an in-flight provider request keeps its
captured configuration and the next request observes the change. Model changes
require the child to have no active or queued work so Kit can safely adapt its
stored context. Accepted values are stored on the conversation, survive client
detachment and daemon restart, and are broadcast to attached clients. Concurrent
changes are serialized by the server and the last accepted change is
authoritative. Dismissing the conversation removes these overrides; a later
conversation starts again from the current definition or parent defaults.

Session plugins may also register live definitions. Their canonical names are
`<plugin-id>.<local-id>` and their roster source identifies the owning plugin.
Filesystem definitions take precedence over a conflicting canonical name.
Registration and removal update the next model request and subsequent subagent
dispatch without requiring reload. Removing or losing a plugin definition stops
new child creation but does not abort or rewrite an existing durable conversation,
which retains its snapshotted definition and normal inspect, message, wait,
cancel, and dismiss operations.

## Model tool

The parent receives one `subagent` tool with these actions:

- `list_agents`
- `start`
- `message`
- `inspect`
- `wait`
- `cancel`
- `dismiss`

The model addresses subagents only by configured agent name; conversation and
task IDs are internal persistence details. `start(agent, message)` creates or
continues the named child session. `message(agent, message)` durably steers its
active droids turn through the same steering mechanism as a main session, so the
message is consumed at the next safe model boundary without interrupting an
in-flight provider response. If no turn is active, it starts or queues a new
turn instead. `wait(agent)` blocks until the child has no active or queued work
and returns immediately when it is already settled. A message after interruption
creates a new internal task linked to the interrupted task; Kit never
automatically retries interrupted work.

Only persisted sessions expose configured subagents and the `subagent` tool.
Temporary sessions omit that capability because their process-local lifecycle
cannot provide the durability promised by this feature.

## Exchanges

Use `subagent` with `action: post`, `agent`, and `message` to send a plain
message to a named child. A child uses `subagent_post` with `agent` to
message a sibling, or leaves `agent` out to message Main. These sends don't
wait for an answer. The recipient can post back with optional `inReplyTo`
set to the message ID. A post to a child is queued; one to Main starts a
reaction or is pending for its next model boundary. See
[ADR 0084](../adrs/0084-post-plain-messages-with-subagents.md).

A plain post is distinct from `message` (steering/follow-up), `start`
(delegation), and `send`/`ask` (tracked requests). A tracked request gets an
explicit `subagent_reply`; the child finishing a turn does not answer it.
Parent `ask` waits for the reply as its tool result. Parent `inspect_request`
and child `subagent_inspect`/`subagent_inbox` still handle tracked receipts.

## Scheduling and recovery

Kit runs one daemon-wide scheduler. It does not limit how many children run
at once, per parent session or across the server
([ADR 0086](../adrs/0086-do-not-cap-running-subagents.md)). One conversation
never runs more than one task at a time and runs its queued tasks in FIFO
order; a task starts as soon as its conversation has no running task. Queued
tasks are bounded per conversation, per parent session, and across the server.
When several parent sessions have work, the scheduler starts it in rotation
among them.

Client detachment does not cancel child work. During daemon shutdown or startup
recovery, running tasks become `interrupted`; queued tasks remain queued and are
scheduled after recovery commits. Interrupted tasks are not resumed
implicitly.

## Results and isolation

Each conversation has its own droids SQLite store under
`$KIT_HOME/droids/subagents/`. Kit's main SQLite database owns conversation and
task lifecycle, scheduling, bounded summaries, and the parent mailbox.

A terminal parent-assigned task atomically creates an idempotent mailbox item. If the parent is
active, Kit admits that item as a droids boundary for the next safe model
boundary. If the parent is idle or unloaded, Kit loads it and starts an
autonomous context-only reaction turn. The model sees the bounded completion
boundary and decides whether to respond, use tools, delegate more work, or stop.
Kit runs autonomous parent reactions in at most four concurrent sessions and
does not limit how many consecutive reactions a session runs; the user can
abort any autonomous turn. Attached native clients watch
session-wide run admission and settlement, so autonomous responses appear
without requiring another user interaction. Only the agent identity, terminal state, bounded result metadata, and summary
enter parent context—never internal IDs or the child transcript. Pending
mailbox owners are scanned after startup so a crash cannot strand a committed
completion.

Children cannot invoke the `subagent` tool. Dismissal aborts active and queued
work, tombstones the conversation, and removes its child conversation store
after runtime cleanup.

## Native workspace

Open `/subagents` from the command palette to show the current session's modal
roster and status picker. It merges active conversations with discovered
definitions, sorts active states before available agents, and shows each agent's
status, description, model, source, and latest activity. Selecting a durable
conversation creates or focuses its retained child transcript tab. Starting or
activating background work does not create tabs or change their order.

Child tabs project durable history and live events through the same transcript
presentation used by the parent, including Markdown, buffered assistant prose,
pending thinking, tool-work chips, and inline tool activity. They follow live
output when pinned, open at the final response, and use the durable completion
summary while full history is still loading. Subagent-name labels in Agent work
chips and Activity tool rows open that same retained tab. Running work can be
cancelled, and conversations are dismissed through confirmed destructive
dismissal. The picker refreshes while open; an individual conversation refreshes
while its tab is active.
