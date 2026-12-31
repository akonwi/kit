# Sessions: Mac and iPhone

How you find a session, see what it needs, start one, and rename, fork or
delete it, on the Mac and the iPhone. The design is the Vellum page
`Kit/apple/flows/sessions`, exported to
[design/apple/flows/sessions.json](../../../design/apple/flows/sessions.json),
and draws on the accepted Mica-forward design
([ADR 0103](../../adrs/0103-draw-the-apple-apps-with-mica-components.md)).
Each section names its board.

A session has one status at a time, and both apps mark it the same way:

| Status | Mark |
|---|---|
| Waiting on you (a question, an approval, a sign-in) | **?** on the warning colour |
| Working | Mac: small Mica spinner. iPhone: accent spinner |
| A turn finished while you were elsewhere | No mark. On iPhone the title stays semibold until seen. |
| Last seen on a server that can't be reached (iPhone) | Hollow ring; title and preview muted |
| Nothing new | No mark |

## Mac

### The sidebar (Mac 1)

- The sidebar lists every session of every connected server, whether or not
  it's open in a tab. Listing a session never opens it; clicking its row
  does.
- The sidebar sits on the window frame, not in a panel of its own. As in
  Workspace, the toggle is a round glass button after the traffic lights.
  With one server, a matching **+** sits at the top right. The placement
  switch at the foot groups two icons in one glass capsule.
- Use Mica’s single-line `MacRow` with a capsule highlight. The selected
  row keeps its selection fill; hovering another row gives it the lighter
  hover fill. Each row has a title and at most one mark: a small
  `MacSpinner` or a warning `MacBadge` with **?**. A finished turn leaves
  no mark on the Mac, in the sidebar or the top tabs.
- Marks sit in one 18-point column at the sidebar's right edge, centred in
  it, so spinners and **?** line up from row to row. While ⌘ is held, a
  row's tab number follows its mark.
- A family's caret sits in an 18-point lane before the parent's title,
  pointing down while it's open and right while it's folded. Every row keeps the
  lane, so titles line up. A fork, or a session another session started,
  is indented 12 points under its parent, with no rail. A folded family
  shows its most urgent hidden mark on the parent's row.
- With one server the rows are a flat list. With more than one, rows group
  under each server's header: a server icon in the lane, the name (This Mac
  for the local one) without its kind of connection, and a caret after it
  that folds the server. **+** starts a session there, just before the mark
  column; a folded server puts its rows' most urgent mark in that column. A
  server that can't be reached shows a warning after its caret, its rows
  turn muted, and **Retry** takes the place of **+**.
- Dragging a row moves it and its family among its siblings: the family
  fades while it moves, and a 2-point accent line from the target's indent
  shows where it goes.
- A row's context menu has **Rename** and **Close Tab**, then **Delete…**
  apart. A row that isn't open has **Rename** and **Delete…**. While the
  server can't be reached, Rename and Delete are off and a disabled line
  says why ("Reconnecting…", "Session unavailable").

### Starting a session (Mac 2)

- ⌘T, or the sidebar's **+**, opens a New session tab: the launcher. A
  server header's **+** opens it on that server with the form showing. Its
  sidebar row, "New session", sits at the top of its server's group (at
  the top of the list with one server), and moves to the server its menu
  picks.
- With no sessions, show the [empty launcher](first-run.md#workspace-04).
- The launcher lists one server's sessions: active ones first (working or
  waiting, with their status in words), then recent ones with their age. A
  temporary session says so after its title. A server menu beside **New
  session** picks the server.
- Typing filters by title and folder. ↑ and ↓ move the highlight, and ↩
  opens the highlighted session in this tab.
- **New session** opens the form over the window: Server, Folder, Name
  (optional), Model and Thinking, and **Temporary session** ("Not saved.
  Gone when you delete it or this Mac's server stops.").
- On this Mac the folder is shown as a path with **Choose…**, which opens
  the folder picker. On another machine the field is a typed path, labelled
  with the server ("Folder on ranger"), with a note that `~` is your home
  folder there.
- When the server has no models, the form says so ("No models available.
  Sign in to a provider on this Mac to start a session."), with **Reload**
  and **Sign In…**, and Create is off.
- **Create** waits for the server, then opens the session in the tab that
  asked for it. When the server doesn't answer, the form stays open and says
  the session may have been made, and to look for it in the sidebar before
  trying again.

### Rename, fork and delete (Mac 3)

- Rename and Delete are in a row's and a tab's menu. In the command palette
  (⌘P), `/name` renames and `/fork` forks the current session; `/delete`
  disposes of a temporary one.
- **Rename** selects the title in place, without opening or switching
  sessions. Replace only the title in the sidebar row or top tab. Keep the
  status mark and indentation, pause dragging and hide the tab's close
  button during editing. A sidebar peek stays open until editing ends.
- `/name` edits the current session's visible title. If its row or tab
  isn't visible, edit the title in the session bar. `/name New title`
  submits the supplied name directly.
- Return or clicking elsewhere saves a changed, nonblank title. Esc
  restores the original. Wait for the server before updating other views.
  On failure keep the draft and show the reason beside the field so the
  user can retry. If the session disappears, end editing.
- **Fork session** continues from this session's history as it is now, in a
  new session under it in the sidebar. Name and First message are optional;
  a first message starts the fork's first turn. A failed fork keeps the
  sheet open, and Fork becomes Retry.
- When the fork is made, a toast says "Session forked" with its title and
  **Open**.
- **Delete…** asks first, in the words every Kit client uses: "Delete this
  session", "This cannot be undone." When it has running tasks the message
  reads "Running tasks will stop. This cannot be undone." A temporary
  session's alert is "Dispose temporary session?" and says it's removed
  from the server's memory.

### Hidden sidebar and top tabs (Mac 4)

- ⌘S hides and shows the sidebar. While it's hidden the sidebar toggle and
  **+** stay after the traffic lights, and the session's title follows
  them.
- While the sidebar is hidden and a session is waiting on you, a 6-point
  dot in the warning colour sits on the toggle.
- Resting the pointer on the toggle peeks the sidebar over the tiles, the
  window's full height, with a hairline and a shadow at its edge. It goes
  when the pointer leaves it.
- The placement switch at the sidebar's foot, or Session ▸ Session Tabs ▸
  On Top, puts session tabs in one glass `MacToolbarTabs` group. Each
  `MacToolbarTab` is 220 points wide, with room for a leading status mark
  and a close button on the selected tab. No dividers separate the tabs.
- One selection capsule slides between tabs. Titles and marks stay in
  place. With Reduce Motion, the selection changes immediately.
- Scroll horizontally to reach more tabs. Fade only the edges with tabs
  beyond them. Keep **+** and the placement switch outside the scroll area.
  Selecting a tab, including by keyboard or VoiceOver, brings it fully
  into view, clear of the fade.
- Top tabs are only the open sessions. The launcher still lists every one.

### Keyboard

| Keys | Action |
|---|---|
| ⌘T | New tab (the launcher) |
| ⌘S | Hide or show the sidebar |
| ⌘P | Command palette |
| ⌘1 … ⌘9 | Show tab 1 to 9 |
| ⇧⌘[ and ⇧⌘] | Previous and next tab |
| ⌘W | Close tab |

## iPhone

### The list (iPhone 1)

- With several paired servers, chips under the title let you choose **All**
  or one server. With one server, there's no filter row.
- Within that selection, **Needs you** lists sessions waiting for a response,
  longest wait first. Each session appears only once.
- **Other sessions** follows: unseen replies and changes (oldest first),
  working sessions, then the rest (latest activity first).
- If nothing needs you, show the rows without either heading. If every
  session needs you, omit **Other sessions**. Answering the last request
  leaves the selected server unchanged.
- Idle rows leave the mark column empty. An unseen reply or change keeps
  the title semibold and the row ahead of working sessions until seen.
- Each row shows the title, a one-line preview, its age, and its server
  and folder in mono. The preview says what
  it's asking ("Approve: …", "Question: …", in the warning colour), what
  it's doing, or how its last reply began.
- Pull to refresh. Tapping a row opens the session.
- A server that can't be reached gets a banner above the rows: "Can't reach
  ranger", "Its sessions show their state from 9:38 AM.", and **Retry**. Its
  rows keep their last-seen state under a hollow ring, with "Was asking: …"
  or "Was running …", sort with the idle rows, and leave Needs you.
- A long press lifts the row and offers **Rename…** and **Delete…**
  (**Dispose…** for a temporary session). Both are off while the server
  can't be reached.
- With nothing to list: "No sessions yet", "Sessions from This Mac show up
  here, including ones you start on your Mac."

### Starting a session (iPhone 2)

- **+** in the header opens **New session** as a sheet, with Cancel and
  Create.
- The form starts on the server of the latest session, in its latest
  folder. With more than one server paired, segments choose the server;
  switching moves to that server's latest folder and reloads its models.
- The folder is a typed path on every server. While the field has focus,
  the server segments and the rest of the form give way to up to five
  recent folders on that server ("Recent on This Mac"), with the typed part
  muted and the rest bold, and a footer: "Or type any path. `~` is your home
  folder on This Mac, /Users/akonwi." Tapping a folder picks it.
- Model and Thinking are pickers that start on the server's defaults. Name
  is optional. Below Name, show **Temporary session**, off on each new
  sheet. Explain “Kept in memory until you dispose of it or the server
  stops.” Keep the choice through folder edits, server changes and errors.
  Lock it while creation is pending or unconfirmed.
- When the server refuses the folder, the field is outlined in the danger
  colour and says "No folder at ~/Developer/kits on This Mac."
- When models don't load, Model shows **Reload**, the error shows under the
  form, and Create is off. When only the default model can't be read, the
  form says "Couldn't load the default model, so choose one."
- **Create** shows a spinner in its place and waits for the server, then
  closes the sheet and opens the session. When the answer is lost, the
  form says the server may have created the session and to close and pull
  to refresh Sessions before trying again; Create and the server segments
  stay off.

### Temporary sessions (iPhone 2 and Workspace iPhone 1)

- Remember the server and session ID before sending Create. Temporary
  sessions don’t appear in normal server listings. On refresh, reconnect
  or relaunch, check each remembered ID directly. Do this even if the
  creation reply was lost. Don’t repeat Create or switch to a saved session.
- Merge confirmed temporary sessions into Sessions once each. Show
  **Temporary** after the title. Keep the reference through a disconnect,
  not a local transcript. Back leaves the session running. Forget the
  reference on disposal, confirmed absence or removal of its server.
  See [ADR 0009](../../adrs/0009-keep-temporary-sessions-process-local.md).
- Open [Chat, Diff, Files and Shell](workspace.md#tabs-iphone-1). Omit
  Scratchpad and disable Fork with “Temporary sessions can’t be forked”.
  **Dispose…** asks “Dispose temporary session?” before removing it from
  server memory and stopping its work. Cancel leaves it running.

### Rename, fork and delete (iPhone 3)

- **•••** in a session's header opens its menu: **Details**, then
  **Rename…** and **Fork…**, then **Delete…** in red (**Dispose…** for a
  temporary session). Rename and Fork are also in the composer's command
  search.
- **Rename session** is a short sheet over the keyboard, with the current
  title. Save is off until the name changes, and waits for the server.
- **Fork session** has Name (optional) and First message (optional), and
  the footer "Continues from this session's current history in a separate
  session. A first message starts the fork's first turn." When it's made,
  the fork opens in place of the session it came from. A failed fork keeps
  the sheet, and Fork becomes Retry.
- **Delete…** asks with the same alert as the Mac: "Delete this session",
  "This cannot be undone.", or "Running tasks will stop. This cannot be
  undone." when they will. **Delete session** covers the screen with a
  spinner until the server answers, then returns to the list. A failure
  says "Couldn't delete" and why.
- Delete is off while the stream is down.
- A session deleted elsewhere closes, back to the screen before it.
- **Details** is a half sheet: the title, server and folder, Context ("41%
  used", "82k / 200k" and a bar), and the [full usage breakdown](details.md#context-and-usage),
  including cache reads and writes.

## Changes from the shipped apps

- **iPhone creation.** New session adds the Mac’s Temporary session option.
- **iPhone list.** A section at the top replaces the shipped **Needs you**
  filter and count. Only servers are filters.
- **iPhone session menu.** The shipped menu holds Changes, Open File…,
  Scratchpad, Details and Delete…, and keeps Rename and Fork in the
  composer's command search. Changes, Files and Notes are tabs in this
  design (see [workspace.md](workspace.md)), so the menu adds Rename… and
  Fork… beside Details and Delete…; both stay in the command search too.
- **Finished turns.** Both shipped apps mark unseen finished turns with a
  green check. This design removes the check on both platforms. On iPhone,
  unseen changes still affect title weight and list order.
- **Mac top tabs.** The edge fade replaces the overflow count and its menu.
- **Mac rename.** The title becomes editable in place instead of opening
  a sheet. The iPhone keeps its rename sheet.
- **Mac launcher row.** The shipped sidebar puts New session rows after
  every server's group, belonging to none. This design puts one at the top
  of the group of the server it lists.
- **Mac server headers.** The shipped header puts the reason a server's
  sessions aren't live after its caret in words ("· Reconnecting…"), keeps
  **+** beside **Retry** while the server is reconnecting, and puts a
  folded server's mark before **+**. This design shows a warning there,
  with the reason in its tooltip, lets **Retry** take the place of **+**,
  and puts **+** before the mark column so the header's mark lines up with
  the rows'.
- **Look.** The boards restyle both apps in Mica-forward. The behaviour
  above is otherwise the shipped apps'.

## Open questions

- Whether the iPhone list nests forks and child sessions under their
  parents, as the Mac sidebar does. It lists them flat today.
- Whether the iPhone's New session offers a folder browser for This Mac, as
  the Mac's Choose… does.
