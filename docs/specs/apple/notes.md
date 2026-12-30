# Notes: Mac and iPhone

One Markdown scratchpad for a session, its forks and the agent. The seven
boards on `Kit/apple/flows/notes` are exported to
[design/apple/flows/notes.json](../../../design/apple/flows/notes.json).
[Workspace](workspace.md) owns navigation and reconnecting;
[ADR 0025](../../adrs/0025-share-database-backed-scratchpads-across-session-families.md)
owns sharing, revisions and persistence.

## Shared scratchpad (01)

- **Mac:** choose **+ → Scratchpad** in a tile. If already open, select it
  where it is. The note icon and tab label supply the title. Opening it
  neither splits the tile nor adds a composer.
- **iPhone:** choose **Notes** in the session tab bar. Leave the message
  draft, chips and attachments in Chat. Show **Notes** alone in the header.
  Notes info and the editor’s VoiceOver description explain that the
  original session, all its forks and the agent share the saved notes.
- A fork of a fork shares the same notes. Starting an independent session
  in the same folder does not. Renaming or archiving doesn't change what
  is shared. Offer Notes only when the session supports a scratchpad;
  temporary sessions have none.
- Load through the active server and session. The server identifies the
  shared document. Never use a path, session title or a locally inferred
  parent to identify it. Notes isn't a file in the checkout.
- The agent can read or edit the saved text. Typing doesn't send a message,
  change the agent's context or expose the local draft to another session.
- Only a successful read of an empty document shows **Notes you and the
  agent share** at the first insertion point. It's a placeholder, not text
  to select, copy or save. Clearing the entire page is a valid edit.

## Editing and autosave (02)

Use the shared `NotesEditor` on an opaque surface. At standard size use
14 pt monospaced text on 22 pt lines, 20 pt side insets and 16 pt above
the first line. Show editable Markdown source. Wrap to the available width
without inserting breaks. Headings, links and checklist markers remain
text. No preview switch, file toolbar or permanent size counter.

- Keep native selection, copy, paste, undo, redo and Find. Return inserts a
  newline. Keep the insertion point visible above the keyboard. Restore the
  selection and scroll position when switching tabs or resizing the tile.
- On Mac, **Comment** on selected text opens Review's `CommentBox`. Follow
  the [text comment rules](review.md) for marks and chips. A comment waits
  with the next message; saving the notes doesn't submit it. iPhone keeps
  the native selection menu without a comment action.
- Keep the last confirmed text and revision separately from the current
  draft. Restart a five-second timer on each edit. Undoing back to the confirmed
  text cancels the timer if no write is outstanding.
- After five quiet seconds, send the whole draft with its expected revision.
  Allow typing but only one write at a time. Remember
  which text went out. If the person types or undoes while it saves, keep
  that newer draft and schedule the next save against the confirmed revision.
- Autosave silently on Mac and iPhone. Keep the Mac footer hidden
  and the phone title unchanged while typing, saving and after success.
  Preserve the caret, selection, scroll position and undo history.
- Attempt an immediate save on orderly Mac tab close and when leaving Notes
  or the foreground on iPhone. Wait for any pending write before flushing
  newer edits. Never bypass a conflict, validation error or disconnection.
  Keep the Mac tab open if the draft still needs attention.

## Shared edits and conflict review (03)

Apply a newer record from a read, a save response or `scratchpad.changed`
once. Ignore stale replies, duplicate revisions and events for another
session's document. Reconcile hidden tabs without selecting them.

- **No local edits:** adopt the text silently. Keep a valid selection and
  scroll anchor where possible. No badge, toast or focus change.
- **Same text as the draft:** advance the revision and clear the unsaved
  state. An echo of a pending save confirms the submitted text, not any
  later typing.
- **Different edits:** stop automatic writes and show the comparison in
  place immediately. Keep the draft editable. The event identifies the
  document, not the writer.

### Editing in the comparison

Show the diff in the existing editor, without a prompt or navigation step.
On iPhone the title becomes **Review changes**. Keep focus, the keyboard,
marked text, selection, undo history and scroll anchor. Don't switch tabs
or change the repository Diff target.

Show one scrolling comparison without a separate legend or subtitle.
Use Review's `DiffLine` with a sign instead of a line number. Preserve
blank lines and source order.

- Use `NotesChange` on the first line of each run of minus lines (**Latest**)
  or plus lines (**Your draft**). Start a new run when the sign changes or
  unchanged text intervenes. Leave unchanged lines unlabelled.
- Align the label to the trailing edge of the first row. Reserve its width
  and wrap long text under the text, not the sign. Don't repeat labels or
  signs on wrapped rows. Keep both out of selection, copying and saved text.

- Edit unchanged and added lines directly. Recompute the diff as the draft
  changes, anchoring the caret to the draft rather than a displayed row.
- Minus lines belong only to the shared copy. Allow selection and copying
  without the markers. Typing, deletion, paste and undo operate only on
  draft text, even across minus lines. Copy and paste shared text into the
  draft to combine versions. Kit never merges automatically.
- Switching tabs, navigating back or pressing Escape never chooses a version.
  Keep the draft and comparison together until resolved. If the texts match,
  adopt the shared revision and clear the comparison without a write.

Keep just two actions outside the scrolling text. Neither is the default
for Return, which still inserts a newline:

- **Accept Latest** discards the local draft and adopts the latest confirmed
  copy. It does not write to the server.
- **Overwrite** keeps unchanged lines and **Your draft** lines, omitting
  **Latest** lines. Replace the shared copy with that entire draft. Submit
  against exactly the revision displayed when chosen. Disable both
  actions during the write. On success clear the comparison and keep
  later typing as unsaved edits against the new revision.

## New changes during review (04)

If another edit arrives during review, or a replacement returns HTTP 409,
keep the draft and refresh the comparison. Show **Shared notes changed
again. Review the new comparison.** Announce the change and require a new
choice. Never retry the previous replacement against a newer revision. If
both versions now match, return to the saved editor. For a transport error,
keep review available and check the revision before retrying.

## Loading and errors (05)

- On Mac and iPhone, reserve the editor viewport on first open. If the
  notes aren't ready, show `NotesSkeleton` there. Use `IOSSkeleton` bars
  of varied widths with blank lines between groups. Match the editor’s
  insets and scaled line height. Reduce Motion stops the pulse. VoiceOver
  announces loading once and skips the individual bars.
- Replace the skeleton in place with the first confirmed text or the empty
  placeholder. Skip it for immediate reads. Never cover a loaded draft on
  refresh or reconnect. Only enable editing after a successful read.
- On failure, replace the skeleton with **Couldn’t open notes** and
  **Try Again**. Ignore repeated taps while retrying.
- After a failed save, keep the text editable. Show **Couldn’t save notes.**
  and **Retry** in the footer or phone notice. Retry submits the current
  draft with its revision, not an old snapshot. When a write may have
  reached the server, reconcile the latest copy first.
- If closing failed, leave the editor and error in place. A later save
  clears the error without closing a tab the person is using again.

## Reconnecting (06)

- Preserve the last page, draft and review state. Mac follows Workspace's
  read-only offline policy; selection and copying still work. On iPhone
  allow local typing in an already loaded editor. Show the session's
  reconnect countdown and **Retry now** above the editor because Notes has
  no composer. Don't start a separate reconnect loop.
- Disable remote writes and choices that would discard a draft using a
  stale copy. After reconnecting, fetch the current record first. If the
  base revision is unchanged, resume a waiting save. Otherwise follow the
  shared-edit rules, including for a save whose response was lost.
- If ownership transferred after deletion of a parent, reload through the
  surviving session. Preserve dirty text for comparison rather than applying
  an old revision to a different owner. Never carry it into an unrelated
  session. Permanent connection failures follow [Workspace](workspace.md).
- Unsaved edits survive tab changes in the live session. There is no durable
  local draft or guarantee of recovery after a crash or forced quit.

## Text limits and narrow views (07)

- On paste, normalize CRLF and CR to LF. Skip Unicode format characters
  (`Cf`) and control characters (`Cc`) except LF and tab. Insert the rest
  as one undoable edit, including in the comparison. If nothing remains,
  keep the draft, selection and undo history unchanged. Never modify the
  clipboard.
- If any characters were skipped, show one standard warning toast:
  **Skipped unsupported characters in pasted text.** On Mac it appears at
  the top right of the window, not inside the Scratchpad tile. Announce it
  once to VoiceOver. Keep focus in the editor and autosave normally.
- Check the resulting draft in UTF-8 bytes. Exactly 64 KiB fits. Above
  that limit, keep all supported text editable and show **Notes exceed
  64 KiB. Shorten the text to save.** Pause writes until the draft fits,
  then restart the save timer unless a conflict is waiting.
- Measure the available width and scaled text. Wrap notices before clipping
  actions; move the action below the message, aligned right. In review,
  group **Accept Latest** and **Overwrite** at the trailing
  edge, 8 pt apart, in that order. Stack them at full width when they
  don't fit in a row. Keep touch targets at least 44 pt. Reserve space
  for the last line above the actions, tab bar and keyboard. At large
  text sizes allow scrolling to reach every action rather than shrinking
  labels.
- VoiceOver identifies the editor, sharing scope and errors. Routine saves
  are silent.
  Announce a conflict once, not every keystroke or countdown tick. Read
  changed lines as “Only in the shared copy” or “Only in your draft” before
  the text. Keep review usable without colour or motion.

## Changes from the shipped apps

Notes moves into the iPhone tab bar as specified by Workspace. The Mac
keeps its Scratchpad tab. Both show an editable comparison as soon as
edits conflict. The design adds an explicit save retry on
iPhone, actionable validation errors and a fresh comparison when another
edit overtakes a replacement. These are target behaviours, not a promise
of local draft storage.
