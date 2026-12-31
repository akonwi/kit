# Shell: Mac and iPhone

A **terminal** is an interactive shell on the session’s server. A **task**
is a background command with a read-only log. A command sent with `!` in
the [composer](composer.md) belongs to the [transcript](transcript.md).
Typing in a terminal doesn’t send a message or start a task.

The eight boards on `Kit/apple/flows/shell` are exported to
[design/apple/flows/shell.json](../../../design/apple/flows/shell.json).
[ADR 0101](../../adrs/0101-host-authoritative-remote-terminals-with-libghostty-vt.md)
defines shared terminals, [ADR 0091](../../adrs/0091-run-bash-commands-as-background-tasks.md)
background tasks and [ADR 0072](../../adrs/0072-share-shell-executions-with-every-attached-client.md)
composer commands.

## Terminals and tasks (01)

- **Mac:** a tile’s **+ → Terminal** opens a submenu headed by the server
  name. Offer **New Terminal**, then the session’s live terminals. Show the
  title and current folder. Check open terminals, not the parent menu item.
  Selecting one focuses its tab wherever it is; otherwise append a tab to
  the focused tile. A task key or **Open in Shell** in the transcript opens
  that run’s log beside Agent or selects its existing tab, following
  [Workspace](workspace.md). Neither pane has a composer.
- **iPhone:** the **Shell** tab shows the server and session folder under
  its title. Use the shared `ShellTerminals` and `ShellTasks` groups.
  **New terminal** follows existing shells. Each task row shows its
  command and state, with elapsed time while running and time since
  completion otherwise. Tapping the row opens the log. **Stop** has its
  own hit target and never opens the row.
- [Temporary sessions](sessions.md) support terminals but not background
  tasks. Omit the Tasks group. [Removing a server](servers.md) detaches
  this client without closing terminals or stopping tasks on that server.
- Push a terminal or log within Shell, with the title above the server and
  folder. A link from Chat switches to Shell and opens that exact run.
  Back returns to the list at the same position; Back there returns to
  sessions. Switching tabs keeps Shell’s stack and leaves the message draft
  in Chat. Dismiss the keyboard on leaving. Don’t focus it on return.
- Scope both lists and all actions to the selected server and session. Use
  the terminal ID or task ID within that scope, never a title, folder,
  command or reusable task key. A fork doesn’t inherit live processes or
  task records. Don’t turn an inherited result into a link to a new run.
- **New Terminal** creates one shell in the session’s current directory,
  even when the server is **This Mac**. Disable repeat activation while
  creating. Open the returned ID. Don’t run a startup command from the
  clipboard, draft or last terminal. A later change of session folder
  doesn’t move an existing process.
- Keep terminals in creation order as titles and directories change. Use
  the last reported title, falling back to **Terminal**; use the starting
  folder until the shell reports another. Distinguish otherwise identical
  entries by start time. Treat reported names as text, not trusted host
  identity. Keep the actual server name accessible in the Mac tab tooltip
  and iPhone header.

## Shared terminal (02)

Draw a single opaque, full-width grid below the tab strip or navigation
bar. Use Mica surface, text, selection and focus roles. At standard size
use 14 pt monospace on 22 pt rows, 16 pt side insets and 14 pt above the
first row. The prompt, colours, cursor shape and alternate screen come
from the terminal. Don’t draw an additional input field or a second title.

- Attach to the selected ID. Apply the server’s screen snapshot, dimensions,
  cursor and modes before live output. Both devices see the same shell.
  The server orders their input. Don’t echo keys locally or claim exclusive
  control. Focus, selection, scrollback position and Find are local.
- Measure whole cells after chrome, safe areas, keyboard and accessory.
  The last active attach or resize sets the shared dimensions. Send a
  changed size after a local layout change settles, including rotation,
  keyboard changes and tile resizing. Never send zero dimensions, resize
  from a hidden view or echo a size broadcast back to the server.
- Honour a size set elsewhere. Pan a wider grid and leave spare space on a
  larger display. Don’t rewrap remote rows, scale down the type or split a
  wide character. Keep the cursor visible when typing, including in
  landscape. Retain the reading position instead when reviewing history.
- Follow live output until the reader scrolls away, selects or searches.
  Keep the visible text anchored as output arrives. **Latest output** above
  the bottom controls returns to the live screen. Typing also returns to
  the cursor. Respect an application’s alternate screen and mouse modes;
  don’t turn local selection or panning into application input.
- Drag on Mac or long-press on iPhone to select. Copy visible characters
  in source order with hard line breaks, without soft wraps or escape
  sequences. No **Comment**. **Find** searches the retained buffer, not
  server history. A fresh attachment need not have earlier scrollback.
- A bell in a background Mac tab sets Workspace’s bell mark. Clear it on
  return. Neither bells nor output select a tab or summon the keyboard.

## Input and paste (03)

- Only the focused, connected terminal accepts keys. On Mac, focus the
  grid when explicitly opening a terminal. On iPhone, open for reading;
  tap the grid to type. Replace the bottom tab bar with the system keyboard
  and `TerminalKeys` while it’s up. Dismissal restores navigation without
  sending Escape or Return.
- Send committed text once. Keep marked text local until the input method
  commits it. Disable predictions, autocorrection, automatic capitalization
  and smart punctuation. Return sends the terminal’s Return key. There’s no
  Send button or Kit command history. The shell owns editing and history.
- Above the software keyboard, show **Esc**, **Tab**, **Ctrl**, **Alt**,
  left, down, up, right and dismiss in that order. Ctrl and Alt each arm
  one key; show selection, tap again to disarm and clear after use, blur or
  disconnect. Keep dismiss reachable and scroll the keys horizontally when
  44 pt targets don’t fit. With a hardware keyboard, provide the same key
  mapping without reserving software keyboard space.
- Preserve system and Workspace shortcuts. **⌘C** copies a selection;
  **Ctrl+C** sends a control character to the process. Neither stops a
  background task. **⌘V** and the edit menu use the same paste path.
  Escape closes Find or cancels an alert before it can reach the shell.
- Paste plain text. For any CR or LF, even a trailing newline, ask **Paste
  multiple lines?** with **Line breaks can run commands on Studio.** Use
  the actual server name. **Cancel** sends nothing. **Paste** sends the
  reviewed clipboard contents once, using bracketed paste if enabled.
  Never append Return. Don’t reread a changed clipboard, retarget the
  paste or hold it for reconnection. Cancel if the attachment changes.

## Running tasks (04)

- Show the session’s running tasks first, then finished runs, newest first
  within each group. Combine live events and the session snapshot by ID.
  Read the session’s task list for history; the snapshot isn’t a complete
  list. Load more with its next cursor. Keep the visible row anchored as
  runs start, settle or move. Don’t list foreground commands as tasks.
- The tab or navigation title is the task key. In `TaskHeader`, let the
  command wrap on the left. Align state and elapsed time on the right,
  just before **Stop** while running. If space is too tight, move the
  right-hand group together below the command. Keep the header visible
  as the log scrolls.
- Open at the latest output. Follow new text until scrolling away, selecting
  or opening Find. **Latest output** resumes following. Use the grid’s type
  and margins but wrap long log lines, preserving original text for Copy.
  Log text never acts on the terminal, device clipboard or workspace.
- **⌘F** or **More → Find** searches loaded text. Show the current match,
  count, previous, next and close. Keep the match anchored as output grows.
  Escape closes Find. A tap on the log never opens a keyboard. Closing a log
  releases its reader, not the task.
- In the list and log, use a circular icon button with a filled stop square.
  Give it a **Stop task** tooltip on Mac and include the task key in its
  accessible name. Keep a 44 pt touch target.
- **Stop** requests cancellation of this run by ID. Change **Running** to
  **Stopping…** and disable the icon everywhere on this client. Keep
  reading output. Never infer success from sending the request. If the
  run finished first, use its real outcome. On rejection, show the reason
  beside the action and restore Stop if still running. After a lost reply,
  refresh status before enabling Stop again. Never retry a cancellation
  automatically. Stopping the agent’s turn doesn’t stop the task or vice versa.

## Task outcomes (05)

Replace elapsed time with the duration. Remove Stop and update the same
row, open log, transcript reference and Workspace tab mark together.

| Server result | State | Mac tab |
|---|---|---|
| Starting or running | Starting or Running | Activity spinner |
| Clean exit | Exited 0 | Terminal icon |
| Nonzero exit or signal | Exited 1 or the reported signal | Danger mark |
| Timeout | Timed out | Danger mark |
| Cancelled | Stopped | Warning mark |
| Interrupted | Interrupted | Warning mark |

- Use the actual code, signal and times when known. Never invent an exit
  code for a stopped process. A dropped log connection isn’t an outcome.
- Read combined output in byte ranges of at most 64 KiB. Continue from the
  server’s next offset, carrying incomplete characters and formatting across
  reads. Don’t duplicate a retried range. A completion event can precede the
  last read; finish only at the end of the settled log. An empty read while
  running means wait, not **No output**.
- Retain output on error. **Retry** reads the missing range, never runs the
  command. Distinguish reported truncation from a failed read. Keep prior
  runs accessible after key reuse. A missing log leaves the recorded result
  intact. Session deletion follows [Sessions](sessions.md).

## Close a terminal (06)

- Closing a live terminal stops its shell for everyone. On Mac, use the
  usual tab close button, shown in place of the icon on hover, or ⌘W.
  On iPhone use **More → Close Terminal…**.
- Ask **Close this terminal?** once, even at an idle prompt. Name the
  command when known, the server and the effect on others: **This stops
  swift test on Studio and closes the terminal for everyone.** Otherwise
  say **This closes the terminal on Studio for everyone.** Cancel keeps it
  open. Put **Close Terminal** on the right, never as the Return default.
- Bind the confirmation to the terminal ID. Disable input and repeat close
  requests while waiting. On success remove the tab or return to the Shell
  list. On rejection keep the view, show the reason and restore input only
  if connected. After a lost reply, check that ID rather than retrying Close.
- When the process exits or another device closes it, dismiss any pending
  confirmation and remove the terminal from live lists. Keep the last grid
  readable and copyable. Show **Terminal exited** with status if known.
  Closing an exited tab needs no confirmation. **New Terminal** starts a
  fresh shell.
- Switching tabs, moving a tab, going back on iPhone, leaving a session or
  quitting the client doesn’t close a shared terminal. Reopen it by ID.
  Restoring a layout must never create a shell.
- A Mac-only local process is different. Identify it as local and never
  list it on other devices. Closing its owner ends it; confirm first when a
  foreground process is running, including on quit. Never substitute one
  for a failed server connection.

## Connection recovery (07)

- Until the first screen arrives, reserve the grid with `ShellSkeleton`.
  Skip it on fast loads. Refreshes never cover existing output.
- Reconnecting, unavailable and exited terminals use the same `ShellNotice`
  directly above the grid. Update it in place as the state changes. A clean
  exit needs no warning icon.
- When just the terminal connection drops, freeze that grid, keep copy and
  scrolling available, dismiss input and show the notice with the retry
  countdown and **Retry now**. Other terminals and tasks remain usable.
  When the session goes offline, use Workspace’s single recovery banner
  instead. Pause log reads and disable creation, input, paste, resize,
  Close Terminal and Stop for that session. Don’t buffer keys or replay actions.
- On reconnect, reattach visible terminals by ID. Replace stale screens
  with fresh snapshots before accepting input. Ignore old callbacks,
  including a late exit from a previous attachment. Resume log reads by
  offset and refresh task state. Keep the selected tab and reading position
  where the same content remains. Never restore an armed modifier.
- A confirmed missing ID ends retries. Show **Terminal no longer available**
  with the last screen and, if supported, **New Terminal**. A server restart
  can end a shell. Loss of connectivity alone proves no such thing.

## Empty and unavailable (08)

- Load each group independently, reserving row heights with skeletons.
  With no shells keep **New terminal**. Only a successful empty task list
  shows **No tasks yet**. Only a settled, successfully read empty log shows
  **No output**.
- **Couldn’t load tasks** offers **Retry** within Tasks. Apply the same rule
  to Terminals. Keep previous rows and retry a failed next page in place.
  Before a first screen, show **Couldn’t connect to zsh** and **Retry** in
  the pane. Retry attaches to the same ID. If a create reply was lost,
  refresh the list before offering another creation.
- Omit unsupported groups and creation actions. If neither group is
  supported, keep the Shell tab stable and show **Shell isn’t available for
  this session**. A temporary connection error isn’t a capability change.
  Pairing and compatibility errors use [Servers](servers.md) recovery.

## Accessibility and verification

Expose the host, title, folder, run state and outcome in words. Give Stop
and Close Terminal accessible names that include their targets. Announce modifier
state, disconnection, recovery and completion once, not every tick or line.
Let VoiceOver navigate text without sending input. Scale type and remeasure
cells; wrap labels and stack actions before reducing hit targets. Preserve
readable focus and selection in both appearances and with Increase Contrast.

Verify with two devices on one shell: resize one, scroll the other, leave
both and reattach. Cancel a close, then confirm it while the other device
is reading. Repeat with a lost connection during paste confirmation.
For tasks, stop a run as it exits, reuse its key and open the first result
from Chat. Verify the final bytes, original ID and reading position survive
a failed read and retry.
