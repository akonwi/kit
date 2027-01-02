# Transcript: Mac and iPhone

The **Agent** tab on the Mac and **Chat** on the iPhone show the conversation
in order. You can read a reply from the beginning while it grows, open a
command to see what failed and come back to the same line.

The Vellum page `Kit/apple/flows/transcript`, exported to
[design/apple/flows/transcript.json](../../../design/apple/flows/transcript.json),
uses the [Mica-forward design](../../adrs/0103-draw-the-apple-apps-with-mica-components.md).
Each section names its boards. See [Markdown](markdown.md) for the type,
spacing and rendering of prose, code, tables, figures and Mermaid diagrams.

## A turn (Mac 1, iPhone 1)

- Your message sits on an accent tint, with its attachments and
  [sent comments](review.md) inside. The agent's Markdown sits directly on
  the page. Leave space between messages, without dividers, repeated names
  or a toolbar on every reply.
- The first sign of work is the activity pill above the composer. Show
  “Thinking…” or the latest nonblank line of thought, then “Working…” as
  text or tools arrive. Keep the pill one line high. The running command
  already has a row in the conversation. For the timer, Stop and queued
  messages see [composer.md](composer.md).
- Show the reply in short phrases. Draw Markdown as it settles, reserving
  space for unfinished diagrams and figures. Links and controls in the
  preview don't act yet. Tool calls appear where they happen, between
  passages of prose. Don't turn thinking alone into a message.
- The server's completed message takes the same place as the preview. If
  only a few matching words remain, let them finish appearing. **Latest**
  shows them at once. If the server sends different text, replace the
  preview outright. The turn ends when the server says so, even if the
  words are catching up.
- Reduce Motion removes pacing and fades. VoiceOver gets one stable
  “Assistant is responding” status, then the completed message to navigate
  as soon as it arrives. See [ADR 0100](../../adrs/0100-stream-assistant-markdown-in-apple-transcripts.md).

## Reading (Mac 3, iPhone 1)

### Following a reply

- At the end, follow new output. When a new reply first grows taller than
  the visible conversation, keep its first line at the top and let the
  rest grow below the screen. Do this once, even if the whole reply arrived
  at once. Don't return to the first line after the reader has moved on.
- Scroll back to pause following. Keep the same message and the same place
  within it as images load, rows fold, the window changes width or the
  composer grows. A new message, including one from another device, doesn't
  take you away from what you're reading.
- **Jump to latest** goes straight to the end and resumes following. So
  does scrolling back to the end. Don't animate the scroll. Measure the
  visible area above the composer, activity, requests and keyboard. Give
  the last line room to clear them.
- Each open conversation remembers its own position and whether it was
  following. Switching tabs or participants doesn't count as scrolling.

### Mac

- Centre a reading column up to 780 pt wide with at least 32 pt on each
  side. **Full-width transcript** lifts the cap for prose, tools and
  section navigation, including in subagent tabs. The composer, queue and
  request dock keep their own width. Remeasure in place.
- Open recent history at the end. The rule for a new long reply doesn't
  apply to loading old messages. Within 8 pt of the bottom counts as at
  the end. At either vertical edge of a scrollable result, pass further
  scrolling that way to the conversation.
- Follow the [glass standard](../../../.agents/skills/design/SKILL.md#glass-surfaces) for floating controls.
  Centre the **↓ Latest** button above the composer when the last
  row is out of sight, the end of a tall reply is below the window, or
  the completed reply is still catching up. Hide it on arrival.
- While reading a completed reply taller than the visible conversation,
  float a pill at the top trailing edge of the reading column. It
  shows the current section, position (“2 / 3”) and up and down buttons.
  Use the rendered headings in order, with **Overview** for text before
  the first heading. Hide the pill when the reply leaves view or there's
  nowhere else to jump.
- Use Panel only for the overlay. A chooser in a fixed header stays plain.
  Showing or hiding the pill leaves the first line, scroll position and
  available height unchanged.
  If it would cover text, shorten its title first, then collapse it to a
  section menu button in the trailing gutter. Keep the full titles in the
  menu.
- Click the title to choose a section, or use the arrows to move one
  section at a time. Disable the arrow at either limit. Bring the actual
  heading into view clear of the pill and pause following. Scrolling updates the
  title. Section navigation belongs to this reply, not the whole session.

### iPhone

- In Chat, leave 16 pt at either side at the standard text size. Scrolling
  down shrinks the tab bar, not the reading column. Scrolling up restores
  it (see [workspace.md](workspace.md)).
- Use Mica’s 16 pt arc spinner beside the label when opening Chat,
  loading earlier messages, working or retrying. Match the label’s colour.
- Start at the end unless the last item in
  an idle conversation is a reply too tall to fit. Start that reply at
  its first line. Don't go back past a question, a tool call or a message
  you just sent to find a long reply.
- When scrolling settles less than 48 pt from the end, follow again.
  Otherwise show a round **↓** above the bottom controls, labelled
  **Jump to latest** for VoiceOver. Use it for a reply that's still
  catching up, too. Sending a new message brings you back to the end.

### Earlier messages

- Start with the server's recent messages. At the top of the main
  conversation offer **Load earlier messages** on the Mac or **Show
  earlier messages** on iPhone. On the Mac, also load as you scroll back
  within 240 pt of the top. Don't do that just because a short conversation
  fits on screen.
- Replace the control with a spinner during the request. Insert the page
  once, above the current line. Keep anything that arrived at the other
  end in the meantime. Remove the control when there's no older page.
- If loading fails, leave the messages in place and show the reason and
  **Retry** at the top. Retry the same page. If the server no longer
  recognises that place, reload recent messages instead and say why.
- The Mac can release older pages after 30 seconds back at the end or
  when a turn finishes there. Restore the earlier-messages control. This
  doesn't delete history on the server.

## Tool calls (Mac 1–2, iPhone 3)

### What folds together

- Group consecutive calls within one turn. Prose, a visible event or a
  new turn starts a new group. Put results on their calls, even if they
  finish out of order. Keep any recorded reasoning for a call above it,
  in muted italic Markdown aligned with the verb. It folds with the group.
- A single call on the Mac has a **1 tool call** disclosure. On iPhone it
  stands alone. When a second call arrives, keep the first call and any
  open detail under the new heading.
- Start a live group open through five calls. Fold it at six. A group with
  work outstanding is live, as is the latest group of the running turn
  between calls. A folded live group keeps a spinner. Fold finished groups
  by default, including groups loaded from history.
- Click or tap the heading to override the default. A deliberate choice
  wins over the sixth call, completion and switching away and back. Keep it
  for as long as the group is loaded. A folded group shows its count and,
  separately, any failures in danger text: “6 tool calls   1 failed”.
- On the Mac, opening the current live group resumes following. Opening
  an earlier group keeps its heading in place. On either device, inspecting
  an old result never jumps to the running turn.

### A row and its output

- Use plain rows without a surrounding card or separators. Hover on the
  Mac fills a capsule at 4% of the text colour without moving the text.
  Show the icon, verb,
  plugin source if any, argument and a short trailing result. Shorten a
  long path or argument before cutting a count or exit code. Keep the
  full value available in the detail.
- Distinguish planned, running, stopped and not run. A successful command
  needs only its duration. A failed command keeps its exit code in danger
  text even if a later run succeeds. On the boards the first test run
  exited 1 and the second passed. The group still has one failure.
- Open a row with details to show a bordered well below it, indented to
  the verb. Close it with the same row. Opening a different row closes the
  previous well in that group. Keep the newly opened row in view. A linked
  name opens its file, session, participant or task log instead of toggling
  the well.
- Show the command and its output, highlighted source for a read or write,
  matches with locations for a search, and numbered changed lines for an
  edit. Show the reason for a failure. If a command has no recorded text,
  say “No text output recorded.” Keep status and actions in the footer.
- Preview about twelve lines. **Show all 38 lines** expands the recorded
  text in place. **Copy** takes the full recorded output even from the
  preview. If the server cut it short, mark **Output truncated**. Neither
  action can recover missing lines.
- Offer **Open in Diff** only when the original comparison, file and hunk
  resolve. **Open in Shell** requires the exact [task log](shell.md) by run
  ID, not a command with the same name. If the destination disappears,
  keep the recorded output readable. Neither action reruns a command.
- Media presented by the group form a gallery below it, still visible
  when folded. Answered questions keep their answers or “Cancelled” in
  the row. Pending requests use the [interaction dock or sheet](interactions.md).

### Commands you ran and background tasks

- A [shell command you sent](composer.md) is its own entry. Show whether
  the agent sees its output. Keep the command and output separately
  copyable. On iPhone, wrap the output in a scroll up to 240 pt tall.
  Long-press for **Copy Command** and, if present, **Copy Output**.
- A background task's result stands alone. Its key opens that run's log,
  even after another run reuses the key. **Stop** on a running task stops
  that task, not the agent's turn. On iPhone, long-press the result to
  copy its summary.

## Message actions (Mac 1 and 3, iPhone 2)

### Mac

- Hover over a completed reply or focus its actions from the keyboard for
  a small group at its trailing edge. **Copy** takes the original
  Markdown. **More** and a secondary click on unselected message text
  offer **Copy Message as Markdown** and **Copy Message as Plain Text**.
  Showing the actions doesn't move the next message.
- Selected text has its own menu. **Copy** takes just the selected words.
  **Comment…** opens a [text comment](review.md) at an eligible selection.
  Returning to that comment reveals its words, opening a folded group and
  its tool result if needed. If the source is no longer loaded, edit at
  the comment chip instead.

### iPhone

- Long-press a message for **Copy** and **Select Text**. Copy takes the
  whole source, including Markdown. On both platforms message copy omits
  controls, attachments and comment cards.
- **Select Text** opens a sheet with the message as one selectable passage.
  Keep headings and link labels readable and code on its original lines,
  without fences. **Done** returns to the same place in Chat without
  starting a comment.
- Use the system selection handles. With words selected in a reply or your
  own message, offer **Comment** beside **Copy**. Copy takes only those
  words. Comment closes the sheet and opens a [text comment](review.md#comment-on-selected-words-in-chat-iphone-57)
  in the bottom composer. Keep the selected words visible above the
  keyboard. Restore the message draft and attachments on save or cancel.

### Code blocks

Use the shared [code card](markdown.md#code-and-diffs-03) with **Wrap** and
**Copy** on both platforms. Long-press **Copy Code** is an extra shortcut.

### Links and media

- Link labelled and bare web addresses in prose, not in code. On the Mac,
  underline links under the pointer and use the hand. A link's own menu
  comes first, then the selection or message actions. Open web pages in
  Kit, or ⌘-click for the default browser. Offer **Copy Link**. On iPhone
  open the browser.
- Open a file beside Agent on the Mac or in Files on iPhone, reusing an
  open file and marking the linked lines. On the Mac offer **Copy Path**
  and, for a range, **Copy Path and Line**. Finder and external apps need
  a file on this Mac. See [workspace.md](workspace.md).
- Show a session mention by title and open it on the same server. On the
  Mac its menu also offers **Copy ID**. Don't link unknown sessions, the
  current session or mentions in code.
- Open a picture or video at that item in the gallery. On iPhone swipe
  between items, pinch or double-tap to zoom a picture, pan while zoomed
  and share the current item. On the Mac offer **Copy Image**, **Save Image
  As…** and **Open in Preview**. Other attachments can be saved or shared.
  Put **Retry** on the item that failed to load.
- Open a diagram beside Agent on the Mac or full screen on iPhone. If it
  can't be drawn, show its source and the reason.

## Participants (Mac 4, iPhone 4)

- A subagent has its own conversation. **Task from Agent** introduces an
  assignment. Results go to Agent. In the main conversation, open the
  named result for its summary or the reason the task failed. Open the
  participant's name on the call for the full conversation.
- On the Mac, a conversation that starts while attached opens once as a
  background tab at the end of Agent's tile. Don't move focus or end a
  zoom. Existing conversations don't all open when attaching. Reuse an
  open tab. Closing it leaves the work running and the tab closed until
  you ask for it again.
- On iPhone, show the participant row under the header once there's a
  subagent. Keep **Agent** fixed at the left. Scroll the other chips
  sideways with an edge fade where more follow. Put failed or interrupted
  work first, then running or queued work, then the rest. Within each set
  use start order, then names with no known start alphabetically. Keep
  the selected chip in view as the order changes.
- A spinner marks running work. A warning dot marks a pending request.
  Finished work leaves no checkmark. If a request arrives while you're
  reading a subagent, mark Agent and let you return to answer it. Follow
  [interactions.md](interactions.md) even when the subagent asked.
- Show “Loading conversation…”, then the messages, “No messages yet” or
  the reason loading failed. Offer **Try again** for a recoverable failure.
  Keep messages already shown. Use the same reading and tool controls as
  for Agent, without Agent's earlier-messages button.
- Instead of a message field, show name, model, thinking level, “Results
  go to Agent” and **•••**. Show the participant's own activity and queued
  count when present. **Model** can change after running and queued work
  finish. **Thinking** can change sooner if supported. Give the reason for
  a disabled choice. Returning to Agent restores your draft.
- **Dismiss reviewer…** asks “Dismiss reviewer?” with “This stops active
  and queued work. You can’t undo it.” Offer **Cancel** and destructive
  **Dismiss**. Keep a failure with the participant. Dismissal here or on
  another device closes that conversation and returns its reader to Agent.
  If a conversation restarts under a selected name, show the new history
  with its own position, never the previous conversation's messages.

## Events and failures (Mac 4, iPhone 5)

- **Earlier context was summarized** opens the summary in place. A fork
  links to the forked session. A folder change names the new folder. A
  resource update shows one address or a count that opens its list.
  Don't print hidden model context as a message.
- A plugin message names its source and opens to its contents. A message
  from another session names its sender and links there. Keep an unknown
  sender as text.
- **Retrying in 12s** in the activity pill means the provider will try
  again automatically. Count down to the server's deadline. Keep the same
  turn and partial reply. Don't add a failure row for each attempt.
- An ended turn keeps the text and calls the server recorded, followed by
  **Stopped**, **Interrupted** or **The turn failed** and the selectable
  reason, if given. A successful turn needs no closing marker. The next
  message starts a new turn. No marker resends a message.
- A failure to send or stop belongs to the [composer](composer.md). Retry
  only that operation. If acknowledgement of a send was lost, check the
  server's conversation before offering another send. Keep the draft and
  never replay the write automatically.
- A dropped stream belongs to the [workspace](workspace.md). Keep the
  conversation and draft. Reconcile with the server on return, without
  duplicate rows or replaying old replies as live text. Keep the reading
  position if its message still exists, otherwise return to the end.

## Changes from the shipped apps

- **Tool details.** Both apps use the plain rows and expandable wells of
  ADR 0103. On iPhone **Show all** replaces the fixed 120-line preview
  that reports how many lines remain without showing them.
- **Message actions.** The Mac adds the hover group alongside the existing
  secondary-click menu. **Latest** moves from the trailing corner to the
  centre. On iPhone the same floating arrow works above either bottom bar
  instead of taking a composer slot or a subagent toolbar item.
- **Participants.** The iPhone's **Main** becomes **Agent**. The Mac puts
  subagent settings in the bottom bar rather than above the conversation.
  Neither offers a field for messaging a subagent directly.
