# Notes: Mac and iPhone

One Markdown scratchpad for a session, its forks and the agent. The eight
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
  draft, chips and attachments in Chat. The subtitle reads **Shared with
  forks of this session** or, in a fork, **Shared with the original
  session**. Save and conflict states temporarily take its place.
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
  draft. On edit, show **Unsaved** in a quiet Mac footer or the phone
  subtitle. Restart a five-second timer. Undoing back to the confirmed
  text cancels the timer if no write is outstanding.
- After five quiet seconds, send the whole draft with its expected revision.
  Show **Saving…**. Allow typing but only one write at a time. Remember
  which text went out. If the person types or undoes while it saves, keep
  that newer draft and schedule the next save against the confirmed revision.
- When the latest draft is confirmed, remove the footer or restore the
  sharing subtitle. No success toast. A save must not reset the caret,
  selection, scroll position or undo history.
- Attempt an immediate save on orderly Mac tab close and when leaving Notes
  or the foreground on iPhone. Wait for any pending write before flushing
  newer edits. Never bypass a conflict, validation error or disconnection.
  Keep the Mac tab open if the draft still needs attention.

## Shared edits (03)

Apply a newer record from a read, a save response or `scratchpad.changed`
once. Ignore stale replies, duplicate revisions and events for another
session's document. Reconcile hidden tabs without selecting them.

- **No local edits:** adopt the text silently. Keep a valid selection and
  scroll anchor where possible. No badge, toast or focus change.
- **Same text as the draft:** advance the revision and clear the unsaved
  state. An echo of a pending save confirms the submitted text, not any
  later typing.
- **Different edits:** keep the local draft in the editor. Stop automatic
  writes. Show `NotesNotice` above the text: **Shared notes changed. Your
  draft is still here.** Offer **Review changes**. On iPhone the subtitle
  reads **Conflict**. The event identifies the document, not the writer.
- Editing can continue. Leaving the tab, waiting or reconnecting cannot
  choose a winner. If the two versions become identical, clear the conflict.

## Review changes (04–05)

Replace the editor body in the same tile or push one level inside Notes.
Keep the editor's position for the return. This isn't the repository Diff
tab and doesn't change its target. Dismiss the keyboard.

Show one selectable, scrolling comparison from **− Shared copy** to
**+ Your draft**. Use Review's `DiffLine` with a sign instead of the line
number. Show unchanged text and blank lines in order. Removed lines are
only in the shared copy; added lines are only in the draft. Wrap under the
text, with one sign on the first line. Copy source text without the marker
column. Don't show patch headers, hunk actions or a second editor.

Keep the choices outside the scrolling text:

- **Use shared** discards the local draft and adopts the latest confirmed
  copy. It does not write to the server.
- **Replace shared with mine** is destructive. Submit the entire draft
  against exactly the revision displayed when chosen. Disable repeated
  submissions until it finishes. On success return to the saved editor.
- **Keep editing** is the primary, non-destructive action. Escape or Back
  does the same. Return to the unchanged draft with the conflict unresolved.
  To combine versions, copy lines from the comparison and edit the draft.
  Kit never merges automatically.

If another edit arrives during review, or a replacement returns HTTP 409,
keep the draft and refresh the comparison. Show **Shared notes changed
again. Review the new comparison.** Announce the change and require a new
choice. Never retry the previous replacement against a newer revision. If
both versions now match, return to the saved editor. For a transport error,
keep review available and check the revision before retrying.

## Loading and errors (06)

- Before the first read finishes, show a spinner and **Loading…** instead
  of an editable empty page. On failure, **Couldn’t open notes** and
  **Try Again** repeat the read. Ignore repeated taps while loading.
- After a failed save, keep the text editable. Show **Couldn’t save notes.**
  and **Retry** in the footer or phone notice. Retry submits the current
  draft with its revision, not an old snapshot. When a write may have
  reached the server, reconcile the latest copy first.
- If closing failed, leave the editor and error in place. A later save
  clears the error without closing a tab the person is using again.

## Reconnecting (07)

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

## Text limits and narrow views (08)

- Check the UTF-8 size after normalizing line endings to LF. Exactly 64 KiB
  fits. Over that limit show **Notes exceed 64 KiB. Shorten the text to
  save.** Keep the whole paste available for editing or copying.
- Reject Unicode format characters and control characters other than LF
  and tab. Offer **Find character** to select the first offending character.
  Mark an invisible one without inserting the warning symbol into the text.
  Do not silently strip it. Clear the error when valid and restart the save
  timer unless blocked by a conflict.
- Measure the available width and scaled text. Wrap notices before clipping
  actions; move the action below the message, aligned right. In review,
  place **Keep editing** at the right of a row or last in a full-width
  stack. Keep touch targets at least 44 pt. Reserve space for the last
  line above the actions, tab bar and keyboard. At large text sizes allow
  scrolling to reach every action rather than shrinking labels.
- VoiceOver identifies the editor, sharing scope, unsaved state and errors.
  Announce a conflict once, not every keystroke or countdown tick. Read
  changed lines as “Only in the shared copy” or “Only in your draft” before
  the text. Keep review usable without colour or motion.

## Changes from the shipped apps

Notes moves into the iPhone tab bar as specified by Workspace. The Mac
keeps its Scratchpad tab. Both use the same labelled, wrapping comparison
and put the safe action last. The design adds an explicit save retry on
iPhone, actionable validation errors and a fresh comparison when another
edit overtakes a replacement. These are target behaviours, not a promise
of local draft storage.
