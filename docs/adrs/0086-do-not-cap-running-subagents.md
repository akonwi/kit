# 0086: Do not cap running subagents

## Status

Accepted. Amends [ADR 0001](0001-native-go-architecture.md),
[ADR 0030](0030-route-explicit-subagent-requests-and-replies.md), and
[ADR 0040](0040-do-not-limit-autonomous-turn-chains.md) where they bound
subagent execution.

## Context

A parent session delegates to named subagents so that independent work can
proceed in parallel. A fixed number of running children per parent session
and per server makes delegated work wait behind unrelated children, even when
the person intends every child to run at once. Such a number does not reflect
the provider, machine, or workload, and each child conversation already runs
at most one task at a time.

## Decision

The subagent supervisor does not limit how many children run at once, per
parent session or per server. Every queued task whose conversation has no
running task is eligible, and the scheduler claims eligible tasks until none
remains. There is no configurable running limit.

These bounds remain:

- one running task per child conversation, with the conversation's queued
  tasks run in FIFO order;
- one durable conversation per agent name in a parent session;
- the per-conversation, per-session, and global bounds on queued tasks;
- the bounds on message sizes, pending request delivery, and live child event
  journals;
- the daemon-wide bound on concurrent autonomous parent reactions.

The scheduler claims in sweeps that take at most one task from each parent
session with eligible work, in rotation, so the order of claims stays fair
across sessions. It settles requests and admits pending deliveries between
sweeps, so a long run of claims does not delay them.
Shutdown, cancellation, dismissal, and restart recovery treat each running task
as before: shutdown and recovery interrupt running tasks and keep queued tasks
queued.

## Consequences

- Children of one parent, and of different parents, start as soon as they are
  queued.
- The number of running children is limited only by how many conversations
  have work: at most one per configured agent name in each parent session.
- Many simultaneous children can reach provider rate limits or use more memory,
  file handles, and processes than before. The person controls this by what
  they delegate, and can cancel or dismiss children.
