# Workspace: Mac and iPhone

How a session's panes are arranged, moved and kept, on the Mac and the
iPhone. The design is the Vellum page `Kit/apple/flows/workspace`, exported
to [design/apple/flows/workspace.json](../../../design/apple/flows/workspace.json),
and draws on the accepted Mica-forward design
([ADR 0103](../../adrs/0103-draw-the-apple-apps-with-mica-components.md)).
Each section names its board.

## Mac

A session's workspace is a tree of tiles. A tile holds tabs, one selected,
and one tile has focus. Agent is a tab like the others, but it can't be
closed. The arrangement (tiles, tabs, sizes, focus and zoom) belongs to the
session and comes back when the session is reopened.

### Add a pane (Mac 1)

- The **+** after a tile's tabs focuses that tile and opens a menu of panes:
  Browser, Diff, Scratchpad, Terminal, then Open file… (⌘O). Omit Scratchpad
  from the menu and command palette when the session has none.
- [Browser](browser.md) always opens a new tab with the address focused.
- A single-instance pane already open in the session has a check. Choosing it
  selects that pane in whichever tile holds it; it never opens a second copy.
- **Terminal** opens a submenu of live shells and **New Terminal** when
  the session's server supports them. Check individual open shells. Closing
  a live terminal tab asks for confirmation, then stops the shell for
  everyone. See [Shell](shell.md).
- Open file… shows the file picker. Open File on This Mac… (⇧⌘O) opens a
  local file.
- A new pane opens as the last tab of the focused tile and is selected. Opening
  one ends a zoom.
- A link in the transcript (a file, a page, a diagram) opens **beside** the
  Agent tab: in the neighbouring tile, preferring the one on its right, or in
  a new tile on its right when Agent's tile is alone. A pane that is already
  open is selected where it is.

### Move or split a tab (Mac 2)

- Dragging a tab lifts it under the pointer. Its old place stays dimmed until
  it lands.
- Over a tile's tab strip, the tab joins that tile at the gap nearest the
  pointer, which also reorders a tile's own tabs.
- Over a tile's content, the tab joins the tile, unless the pointer is within
  30% of an edge. Then it splits the tile on that side. The half it would
  fill is drawn in accent, labelled with the side ("Split right").
- In the gap between two tiles, it splits between them.
- Letting go selects the tab in its new place and focuses that tile. Esc
  cancels and returns it.
- A tile that loses its last tab closes. A tile's only tab can't split away
  from it, and a tab can't join its own tile.
- From the keyboard, ⇧⌥⌘ + arrow moves the selected tab into the neighbouring
  tile that way. At the workspace's edge it splits a new tile on that side
  instead, if its tile has other tabs. ⌘D and ⇧⌘D split the selected tab
  right and down.

### Zoom (Mac 3)

- ⇧⌘↩ or the zoom button fills the workspace with the focused tile. It needs
  at least two tiles.
- While zoomed, the button is on and the tile says how many tiles it covers
  ("Zoomed · 2 tiles hidden"). The others keep their state behind it.
- The transcript keeps its [width preference](settings.md#workspace-02).
  By default the reading column stays centered.
- The zoom ends on ⇧⌘↩ again, on focusing another tile (⌥⌘ + arrow), on
  selecting a pane in a hidden tile, and on opening, splitting, moving or
  joining panes.
- Resizing tiles (⌃⌘ + arrow) does nothing while zoomed.

### Tab states and overflow (Mac 4)

- A tab always keeps an icon's width, so a change of state never shifts the
  strip.
- A running subagent or task shows a spinner in the icon's place.
- A task that failed or timed out shows a danger mark; one that was stopped,
  a warning mark. A task that finished cleanly shows its usual icon.
- A tab waiting for an answer, such as a page dialog or a download to allow,
  adds a warning dot after its name. A terminal that rang its bell adds an
  accent dot, cleared when the tab is selected.
- Hovering a closable tab shows its close button in the icon's place.
- Tabs that don't fit scroll under an edge fade. A count (+3) after them opens
  a menu of the hidden tabs, each with its state in words. Choosing one
  selects it and scrolls it into view.

### Server unavailable (Mac 5)

- The session stays on screen as last known: tiles, tabs, transcript, draft
  and comments stay where they were.
- A banner across the session names the server's state and what fixes it:
  the reason, the retry countdown, Server Settings… and Try Now.
- Until the server is back the session is read-only. It can be read,
  selected and copied, and its tabs arranged. The composer, a waiting
  question, comments and the scratchpad are disabled with their contents kept.
  File and Diff don't refresh.
- Freeze shared terminals and task logs, keeping their last output. Browser
  and Mac-only local terminals keep working.
- The sidebar keeps the server's sessions, without live markers, and offers
  Retry beside the server's name.
- When the server returns, the banner goes and the session catches up in
  place.

### Keyboard

| Command | Keys |
|---|---|
| Open File… | ⌘O |
| Open File on This Mac… | ⇧⌘O |
| Split Right / Split Down | ⌘D / ⇧⌘D |
| Zoom / Unzoom Tile | ⇧⌘↩ |
| Equalize Tiles | ⌃⌘= |
| Focus Tile | ⌥⌘ + arrow |
| Move Tab | ⇧⌥⌘ + arrow |
| Resize Tile | ⌃⌘ + arrow |
| Previous / Next Tab in Tile | ⌃⇧⇥ / ⌃⇥ |

Join All Tabs, in the Tile menu, gathers every pane into one tile, Agent
first.

## iPhone

### Tabs (iPhone 1)

- Show **Chat, Diff, Files, Notes, Shell** in that order. Omit Notes when
  the session has no scratchpad.
- Restore tabs by name, not position. If a restored tab isn’t available,
  select Chat. A connection failure alone never removes Notes.
- Each tab keeps its own scroll position, open file and back stack, so
  switching tabs never loses your place.
- A file link in Chat switches to Files and opens the file at the linked
  lines, marked and scrolled into view.
- Back in a file returns to the Files list, not to Chat. Back on a tab's
  first screen returns to the session list.
- Files' first screen is a search over every file in the session's folder,
  ranked as you type. A path typed from `/` or `~/` opens that file wherever
  it is on the server.
- Chat, Diff and Files keep the composer above the tab bar, with one shared
  draft, so a follow-up can be sent from any of them. Notes and Shell hide
  the composer, and the draft waits in Chat.
- While a [request waits outside Chat](interactions.md#outside-chat-iphone-3),
  mark Chat with a warning dot and show the waiting bar above the composer
  wherever it's visible. Keep the current tab and keyboard focus.
- Web links open in the [system browser](browser.md). Mac browser tabs
  don’t appear on iPhone.
- [Shell](shell.md) lists the session's interactive terminals and read-only
  task logs. Stop targets a running task. Back from either detail returns to
  Shell without stopping the process.

### Diff and Notes (iPhone 2)

- Scrolling Chat down shrinks the tab bar to a button for the current tab
  beside the composer. Tapping it, or scrolling up, restores the bar.
- Diff shows the session's changes as one scroll, a section per file, each
  folding from its header. The header's subtitle sums them ("2 files · +14
  −3").
- Segments choose what's compared: Uncommitted or Branch, as on the Mac. A
  switch dims the shown diff until the new one arrives.
- Diff checks for changes while it's shown.
- [Notes](notes.md) is the scratchpad the session shares with its forks and
  the agent. The header reads **Notes**. Save silently five seconds after
  typing stops and when leaving the screen or the foreground.
- Shared edits arrive without a tab badge. If edits conflict, pause autosave
  and show the diff immediately in Notes. Edit the draft in place, then
  choose **Accept Latest** or **Overwrite**.

### Losing the server (iPhone 3)

- When the stream drops, every tab keeps what it showed: the transcript, the
  open file, the diff and the notes.
- A warning toast pill above the composer counts down to the next try,
  "Reconnecting in 8 seconds", with Retry now, on every tab that has the
  composer. On Notes show it above the editor. On Shell show it below the
  header on the list, terminal and task log. Use one session retry loop,
  not a second terminal notice. While retrying it reads "Reconnecting…". It stays
  until the stream returns. The app retries on its own, waiting longer each
  time, up to 15 seconds between tries.
- You can keep typing. Send, answers to questions and session actions wait
  for the connection, and the session menu says why ("Reconnect to
  compact").
- When the stream returns, the toast goes, the transcript catches up with what
  ran meanwhile, and the draft is still there to send.
- When retrying can't help, because the session is gone, the iPhone is no
  longer paired, or the server and app don't match, the session gives way to
  the reason and what fixes it (Open Servers to pair again). The tab bar and
  composer go with it.

## Changes from the shipped apps

- **iPhone navigation.** The shipped app pushes Changes, a file and the
  scratchpad over the transcript, and finds files in an Open File sheet.
  This design makes them tabs with their own state, and adds Shell as a tab.
- **iPhone Diff target.** The shipped app picks Uncommitted or Branch from a
  pill menu, which also names a commit shown from elsewhere. Segments match
  the Mac. [Diff](diff.md) names a commit or alternate base below the
  segments and leaves both unselected.
- **Mac.** The boards restyle the shipped workspace in Mica-forward, and the
  behaviour above is the shipped app's with one addition: the overflow menu
  names each hidden tab's state ("Running"), where the shipped menu shows
  only titles and icons. Tabs are drawn with the PaneTab component, as pills
  in place of the shipped underline.
