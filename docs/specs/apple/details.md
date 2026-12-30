# Session details and MCP status

Use `debug` to check the session's context and usage, and `mcp` to see
which tool servers the session can reach. Both are read-only destinations
in the [command palette](palette.md). The boards are in Vellum at
`Kit/apple/flows/details` ([export](../../../design/apple/flows/details.json)).

## Session details (01–02)

- **Mac:** Open `debug` inside the palette. Put the session title under
  **Session details**. Show the current model, thinking level (`default`
  when unspecified) and parent. For a fork, show the parent's name if
  available and its selectable ID. Otherwise show **None**.
- **iPhone:** **••• → Details** and `debug` open the same `PhoneDetails`
  half sheet as [Sessions](sessions.md). Lead with the title, server and
  working folder. Allow two lines for the title. Shorten the folder on
  screen but give VoiceOver the full path. Tap × or swipe down to close.
- On both Mac pages, keep the title and Back button fixed as the body
  scrolls. Back returns to commands. Escape closes the entire palette.
  Preserve the draft, selection and transcript position.

### Context and usage

Context is the space in use now. Usage is cumulative across the session,
regardless of how much of the transcript is loaded. Use the shared session
values and formatting on both platforms. For a fork, show the context and
usage the server reports for that session, just as for any other session.

- With a token count and positive capacity, show the percentage used,
  count, capacity and a bar. Cap the fill and percentage at 100%. Read
  them as one value to VoiceOver. Otherwise show **Context size unknown**
  in place of the bar and numbers.
- Show Input, Output and Reasoning in the first row, then Cache read,
  Cache write and Cost. Put Total tokens below a divider on both
  platforms. Use the server's total, not a sum of the
  displayed categories. If usage is missing, show **Usage unavailable**
  without affecting context. A reported zero is a valid reading.
- Use grouped integers on Mac and compact counts such as `82k` on iPhone.
  Use two decimal places for cost, six for positive costs under a cent.
  Stack figures and allow scrolling at larger text sizes. Never clip a
  figure or separate it from its label.

## MCP servers (Mac 03–04, iPhone 05)

`mcp` lists the active session's tool servers, separate from the
[Kit servers](servers.md) the app connects to. Opening the list doesn't
start a server or sign in.

- **Mac:** Open `mcp` inside the palette.
- **iPhone:** Choose `mcp` under **+ → Commands → Session**. Open a large
  sheet with a scrolling list and a fixed header. Stack the status below
  the name when space is tight. Tap × or swipe down to return to the
  conversation without losing the draft or reading position.
- Show the configured count under **MCP servers** for a live, nonempty
  list. For an empty list, show the session title there instead.
- Pair each name with its reported status in words. Use a small activity
  indicator for **Connecting** and **Authorizing**. Preserve unfamiliar
  states rather than calling them errors. Don't rely on color alone.
- Show the description when present, transport, tool count and **OAuth
  saved** only for stored authorization. This isn't evidence of a live
  connection. Never show credentials. Label the selectable configuration
  path **User config**, **Project** or **Kit project** according to the
  source. Wrap long paths. Keep the last error with the affected server.
- Put configuration warnings after the list. Keep them visible even with
  **No MCP servers configured**. Show that message only for a confirmed
  empty list. Use skeletons for a slow first load without a snapshot.
- Start with the session's snapshot and refresh every two seconds while
  open. On a lost connection, label existing data **Last known status ·
  Reconnecting**. Without a snapshot, show the connection problem instead
  of an empty list. Replace stale data in place when the session responds.
  Preserve scroll position and avoid announcing unchanged rows on refresh.
- Stop monitoring on dismissal or a change of session or Kit server.
  Ignore late results. Never show one session's status in another.
