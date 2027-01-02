# Review: Mac and iPhone

How you comment on code and selected words, and how those comments reach
the agent, on the Mac and the iPhone. The design is the Vellum page
`Kit/apple/flows/review`, exported to
[design/apple/flows/review.json](../../../design/apple/flows/review.json),
and draws on the accepted Mica-forward design
([ADR 0103](../../adrs/0103-draw-the-apple-apps-with-mica-components.md)).
The numbered phones appear on “iPhone · Comments” (1–4) and
“iPhone · Chat text” (5–7).

There are two kinds of comment
([ADR 0022](../../adrs/0022-model-draft-annotations-as-session-inputs.md),
[ADR 0070](../../adrs/0070-comment-on-selected-text.md)):

- A **line comment** is on lines of a diff or a file. The session keeps it on
  the server, tied to the lines and the revision they were written on, so
  every Mac and iPhone attached to the session shows the same ones.
- A **text comment** is on words selected anywhere else: a reply, your own
  message, a tool's output, the scratchpad. It's a draft in one app's
  composer and is lost if that app closes before sending.

Both kinds are drafts. They wait for the next message and go with it,
whether or not anything is typed. Nothing reaches the agent until you send.

Follow [Diff](diff.md#opening-a-comment-iphone-1-mac-1) to reopen a
comment’s original comparison. A failed lookup keeps the comment and
offers Retry. It does not mean the file or lines are gone.

On Mac the line `CommentBox` opens a gap under the selected lines. Use
[the solid panel](../../../.agents/skills/design/SKILL.md#glass-surfaces) there
and Panel for a selected-text popover. On iPhone the bottom composer changes
mode so the keyboard doesn't cover the selection.
Keep the accent on the selected lines. Saved notes stay opaque.

## Mac

### Comment on lines (Mac 1)

- In a diff or file, click a line number to comment on that line or drag
  across the numbers to select up to 200 lines. Keep the numbers visible
  on hover, focus and selection.
- In a split diff, the side you click decides whether the comment is on the
  old or the new lines. A comment covers lines on one side only.
- Selecting text in a diff or a file and choosing **Comment**, beside the
  selection or in its context menu, does the same for the lines the
  selection touches.
- The selected lines are tinted in accent, and their numbers turn accent.
- A comment box opens under the last selected line, focused, with the mic
  for dictation. A comment holds up to 16 KiB.
- Return or **Comment** saves it to the session. Esc or **Cancel** closes the
  box and keeps nothing. Comment waits until the field has text and
  dictated words have arrived.
- One box is open at a time. Choosing other lines while a box is open moves
  the box, and what you've written, to them.
- Selecting words in a reply, a message, a tool's output or the scratchpad
  and choosing Comment opens the same box at the selection, for a text
  comment. Terminals don't offer Comment.

### Comments waiting (Mac 2)

- A saved line comment sits under its lines in Diff and in the file, as a
  note naming its lines ("Lines 29–30"). Hovering the note shows Edit and
  Delete. Edit reopens the box with the comment's text, and its button
  reads **Save**.
- Words with a waiting text comment keep an accent wash and underline.
  Hovering them shows the comment; clicking opens it to edit or delete.
- Each waiting comment is also a chip in one row above the composer's field,
  with attachments and browser and diagram comments. A line comment's chip
  names its file and lines (`MicaTheme.swift:29–30`). A text comment's chip
  quotes its words.
- Clicking a chip brings its comment into view: Diff or the file for a line
  comment, opened and scrolled to the lines; the words for a text comment.
  The chip's × deletes the comment.
- When the chips don't fit, scroll the single row horizontally. Fade the
  edge where more chips follow. Bring a focused chip and its × fully into
  view. Never replace waiting chips with a count or overflow menu.
- Line comments are the session's, so one written on the iPhone appears here
  as soon as it's saved, and the other way round.

### Sent with the message (Mac 3)

- Sending from the workspace composer includes its waiting comments in
  creation order. Clear only accepted comments, across devices for shared
  line comments. [Share to Kit](share.md) sends independently and leaves
  the draft and waiting comments alone.
- A message can carry up to 64 line comments and 16 text comments.
- A prompt command such as `/review`, and a picked command, can't carry
  comments. The composer says so, and the comments stay.
- The comments are part of your message: inside its bubble, after its
  text, under a count ("3 comments"), closed. Opened, each comment is a
  card on the bubble's wash showing where it was written, the lines or
  words as they were when sent, and the comment. Line cards quote
  up to three lines; removed lines are tinted as removed.
- A card's ↗ opens its file, or Diff, at those lines. The quote is what was
  sent, even if the file has changed since.
- Recalling a sent message into the composer brings back only its text.

### The lines changed (Mac 4)

- Validate the original file revision and range with the server on both
  platforms. If the revision is stale, keep the text and block Send. Say
  “The file changed” if only the revision is known to have changed. Name
  specific lines only when their content changed.
- A failed lookup or incomplete [Diff](diff.md) is not proof of a change.
  Preserve the chip and original comparison and offer **Retry**.
- In Diff, a warning banner above the file's lines names the lines ("Lines
  29–30 changed after you commented"), with the comment, what the first line
  was, and **Delete** and **Choose new lines**.
- Choose new lines puts the comment's text in a box on the next lines you
  pick. Saving it there replaces the old comment.
- The comment's chip turns warning. A warning notice pill above the
  composer, as in the Composer spec, says why it can't send ("The lines under a comment changed. Choose new lines or delete
  it to send."), and Send is disabled until each changed comment is moved or
  deleted. Typing goes on as normal.
- Only after confirming the file left the original comparison does the
  chip offer Delete alone.

## iPhone

Line comments sync with the Mac. Comments on selected words in Chat stay
on this iPhone until sent.

### Comment on lines (iPhone 1)

- In Diff or an open file, tapping anywhere on a line selects the whole
  line, number and code, in an accent wash with its number in accent. A
  tap is enough: there's no small target to hit, and a swipe still
  scrolls.
- The selection has a handle at each end, like selected text: one above
  its first line on the left, one below its last line on the right.
  Dragging either moves that end a line at a time, on the same side,
  within one hunk and up to 200 lines. A removed line can only extend over
  removed lines.
- A line that can't take a comment says so in a note at the top of the
  file.
- Focus the bottom composer and bring up the keyboard. It's the message
  composer, with nothing added around it: the placeholder names the range
  (e.g. **Comment on lines 29–30** or **Comment on removed line 12**), the
  mic gives its place to Send once there's text, and ✕ at the start of the
  pill drops the comment. The mic and Send follow the message box setting,
  without its menu. Keep the selected lines in view above it.
- Tapping a different line or adjusting the handles changes the range,
  not the text. Tapping a selected line does nothing. The composer stays
  put as the code scrolls. Dismissing the keyboard doesn't cancel the edit.
- **Send** saves to the session, or updates an existing note. It waits for
  text. Ending a dictation saves its words, as it sends a message's. On
  failure keep the range and text, with the error above the field. **✕**
  drops just this edit. After success or cancellation restore the message
  draft and attachments.
- Keep an unfinished comment with its file and range across tab switches.
  Where its lines aren't shown, the placeholder names the file too.
  Return to that selection to resume. Don't send the message or start a
  second comment while one is unfinished. Tapping another chip returns to
  the existing edit without changing its target. Finish or cancel it before
  opening Find.

### Comments waiting (iPhone 2)

- A saved line comment sits under its lines as a card: its lines, "goes with
  your next message", and the comment. The card's ⋯ menu has Edit, which
  loads its text into the composer, and Delete.
- Each waiting comment is a chip above the composer on Chat, Diff and Files,
  in a row that scrolls sideways. Tap a line chip to open Diff or the file,
  switching the comparison and unfolding the file if needed. Tap a quoted
  chip to return to Chat. × removes just that comment.

### Sent with the message (iPhone 3)

- Send works as on the Mac: every waiting comment goes with the message, the
  chips and cards clear, and the composer refuses while a comment is being
  written.
- In Chat, the comments sit inside your message's bubble under a count, as
  on the Mac.
  Each line card shows its file and lines, up to three lines as they were sent,
  and the comment. Tapping a card opens Diff or the file at those lines.
- Sent text comments appear under their own closed count. Each shows the
  source, the selected words and the comment, regardless of which device
  sent it.

### The lines changed (iPhone 4)

- The card under the lines turns warning: "Lines 29–30 changed", the comment,
  what the first line was, and **Delete** and **Choose new lines** on the
  right, the second as the primary button, as on the Mac.
- Choose new lines asks for a line ("Tap a line for its new place.", with
  Cancel). Select the tapped line with its handles and load the comment
  into the composer. Keep the original anchor until Save.
- If its lines are gone, the card leads the file. Only when the server confirms
  the file left that comparison does the chip ask to delete it:
  "MicaTheme.swift:29–30 isn't in these changes any more. Delete the
  comment to send without it."
- The chip turns warning. The warning notice pill above the composer says
  why it can't send, and Send is disabled, as on the Mac.

### Comment on selected words in Chat (iPhone 5–7)

- Long-press a reply or your own message and choose **Select Text** in
  [Chat](transcript.md). Select words with the system handles. Offer
  **Comment** beside **Copy** for a nonempty selection. **Done** returns
  without starting a comment.
- **Comment** closes the sheet and returns to those words in Chat. Keep
  them visible above the keyboard. Show the quote instead of a line range
  in the bottom composer. Set aside the message, caret, attachments and
  chips while you type or dictate. As for lines, finish or cancel this
  edit before sending or starting another comment.
- **Send** adds a quoted chip; **✕** discards only the edit. Both
  restore the message draft. Keep the source (“Assistant reply” or “Your
  message”) and the exact selection with the comment. Follow ADR 0070:
  keep up to 4 KiB of the quote, indicate a cut, and allow up to 16 text
  comments per message. Text comments don’t depend on file revisions.
- Mark the words with an accent wash and underline until sent or removed.
  Tap the chip to reveal the original selection and edit it in the composer
  again. If the message is no longer loaded, edit from the captured
  quote. A refused send keeps the comment and its chip.

## Changes from the shipped apps

- **iPhone Chat.** The shipped iPhone reads sent text comments. The design
  also lets you write them from Select Text.

- **Changed comments, both apps.** The shipped apps let you press Send and
  then refuse ("Source changed. Replace or delete stale annotations before
  sending." on the Mac; "Didn't send. The code under a comment changed…" on
  the iPhone). This design warns as soon as a comment's lines change and
  disables Send. The shipped label is "Diff changed" or "File changed"; the
  design names the lines.
- **Wording.** The shipped action is "Select new range"; the design says
  "Choose new lines" on both. The Mac's sent-message disclosure says "N
  annotations"; the design says "N comments", as the iPhone and text
  comments already do.
- **Mac comment box.** The shipped box has a Select new range button for
  moving it. The design drops it: choosing other lines moves the inline editor.
- **Mac changed comment.** The shipped Mac shows a changed comment in a sheet
  with its captured source. The design puts it in a banner above the file's
  lines, with what the first line was.
- **Mac sent cards.** The shipped Mac lists sent line comments in a
  disclosure with their full captured source. The design draws them as
  cards inside the message bubble, as on the iPhone, quoting up to three
  lines, with ↗ to open the lines.
- **iPhone sent comments.** The shipped iPhone shows line comment cards
  open in the message bubble, the comment before its quote. The design keeps
  them in the bubble but under a closed count, quote first, as on the Mac.
- **iPhone line selection.** The shipped iPhone selects from the line
  number only, with one handle under the selection. The design selects
  the whole line from a tap anywhere on it, with handles at both ends.
- **iPhone Edit.** The shipped box says Comment when editing; the design says
  Save, as on the Mac.
