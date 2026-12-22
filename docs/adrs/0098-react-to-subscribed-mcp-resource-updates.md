# 0098: React to subscribed MCP resource updates

## Status

Accepted

## Decision

Kit can start a context-only turn when a loaded session's own MCP subscription
reports an update. The server's `mcp.resourceReactions` setting defaults to on.
The server checks it for new updates and again before admitting a queued resource
reaction. Off means Inform-only: updates remain context for the next model step,
without starting a turn on their own. Turning it off does not cancel a turn
already admitted. Clients, MCP servers, and the Droids SDK do not own this setting.

Kit coalesces each server's updates into one pending boundary. When idle and no
user prompt is queued, Kit uses `Droid.ReactTo` to record a new boundary and
admit the turn atomically. When admission is busy, Kit informs the droid instead.
A running turn reads the boundaries at its next model step. If any eligible
updates are still unread when the session can start a turn, Kit admits one
context-only follow-up that reads all pending boundaries together. A queued
user prompt always takes precedence and can read those boundaries itself.
Admission rejection leaves updates Inform-only when the droid can record them.
Wake eligibility is not persisted or transferred to a replacement MCP manager.

Subscription reports are data, not user input or approval. A reaction uses
normal tool permissions and approvals. While a resource reaction runs, Kit
holds incoming resource updates for that session and informs the droid when the
turn settles. For two seconds after settlement, reports remain Inform-only.
MCP batches notifications and does not attribute them to a specific call, so
this guard also applies to independent updates in that window. It does not set
a delayed wake. In-flight deliveries and updates held during reactions are
bounded, with excess dropped rather than building an unbounded backlog.
Delivery is best effort when the droid cannot persist another boundary.

## Rationale

An idle session can respond to a resource it chose to watch without a synthetic
user prompt. Atomic admission and normal follow-up priority preserve the user's
queue, and coalescing means a burst does not require a turn per notification.
Holding updates during a reaction prevents a tool that changes the resource
from keeping the same reaction running through repeated model steps. The short
window also covers notifications that the MCP manager batches until after the
turn settles. People can opt out without changing their subscriptions.
