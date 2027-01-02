# Composer: Mac and iPhone

How you write to the agent: the draft and what goes with it, the model and
thinking level, commands, shell commands, dictation, and what the composer
does while a turn runs. The design is the Vellum page
`Kit/apple/flows/composer`, exported to
[design/apple/flows/composer.json](../../../design/apple/flows/composer.json),
and draws on the accepted Mica-forward design
([ADR 0103](../../adrs/0103-draw-the-apple-apps-with-mica-components.md)),
whose `Composer` and `PhoneComposer` components it uses. Each section names
its board.

The rules on both apps:

- Keep the message text and attachments for this server and session across
  switches, disconnects and relaunches. The server owns saved line comments.
  Text, diagram and browser comments stay in this client until sent, removed
  or the app closes. [Notes](notes.md) has its own draft and save rules.
- A message can carry text, up to eight attachments, and comments on
  [lines, text and diagrams](review.md) or [browser elements](browser.md).
  Attachments-only and comments-only messages are allowed; a video needs
  words with it.
- A message is resolved when it's sent: its attachments are read and its
  comments captured then ([Follow-ups](../../features/follow-ups.md)).
- **Send** during a turn normally queues the message. It starts its own turn when
  the running one ends, in the order sent. **Send now** steers the running
  turn with everything queued instead. **Edit** always brings back the
  whole queue as one draft. There’s no per-message edit action.
- While a send is unanswered, the draft is locked and the button is a
  spinner. Once the server has it, the draft clears. If the server refuses
  it, the draft comes back exactly as it was, with the reason above the
  composer. If the answer is lost, the app asks the server whether it
  arrived before deciding which.
- A prompt command is a message that starts with `/name`. It runs the
  command's template with what follows as its arguments, and takes no
  attachments or comments
  ([Prompt commands](../../features/prompt-commands.md)).
- A shell command runs in the session's folder and shows in the transcript
  for everyone attached ([ADR 0072](../../adrs/0072-share-shell-executions-with-every-attached-client.md)).
  `!` lets the agent see its output; `!!` doesn't. One runs at a time, and
  it takes no attachments, comments or command.
- One field dictates at a time, across both apps' fields in a session.
- While a request waits on you, the placeholder is "Or reply instead…", and
  sending a message instead declines only the displayed request. If it
  belongs to the turn, the message steers it without touching the queue.
  Empty Return never promotes queued messages while a request waits.
  On iPhone, [Diff and Files](interactions.md#outside-chat-iphone-3) show the same
  waiting bar as Chat, even when a draft hides the placeholder.

## Mac

### Writing a message (Mac 1)

- The composer, queue and approval dock occupy an opaque band below the
  transcript. Use the [solid panel](../../../.agents/skills/design/SKILL.md#glass-surfaces).
  Order the composer from top to bottom: the row of
  things going with the message, the text, then a row with the model pill
  at the left and, at the right, **+** and the mic sharing one pill, then
  Send. When the mic is hidden the pill holds **+** alone.
- Return sends. ⌘Return starts a new line. The field grows to 240 points,
  then scrolls.
- **+** opens a menu above it, right edges aligned: **Attach Files…**, then **Mention a File** (@),
  **Mention a Session** (#), **Commands** (/) and **Shell Command** (!).
  Each item shows the character that does the same as you type, so the menu
  teaches the keys.
- Files dropped or pasted onto the composer attach. Pasted images attach as
  images; pasted text stays text.
- `@` at the start of a word lists the session's files, best match first,
  as you type after it. ↑↓ move, Return inserts `@path `, Esc closes.
  `#` does the same for the server's other sessions, with what each is
  doing, and inserts a link to the session.
- Everything going with the message sits in one row above the text:
  comments, images as thumbnails, and files as chips, each with ×. A
  row that overflows scrolls horizontally. Keep the focused chip in view
  rather than replacing chips with a count. An image still uploading shows
  a spinner; one that failed turns red and offers to try again. Send waits
  until every upload is done.
- **↑** in an empty composer lists your earlier messages in this session,
  oldest at the top and newest at the bottom, nearest the composer, with the
  newest selected. ↑ moves to older messages, loading more past the top;
  ↓ comes back. Typing filters them; Return puts one in the composer; Esc
  closes. In a shell command, ↑ lists earlier shell commands instead.

### Model, commands and shell (Mac 2)

- The pill names the session's model and thinking level, led by the
  model's provider mark. Clicking the
  model opens the command palette on its model list, the one `/model`
  opens: searchable by name, id or provider, each row with its context
  size and its provider, the current one marked and selected. Each row
  leads with its provider's mark: Phosphor's `open-ai-logo` for OpenAI and
  OpenAI Codex and `google-logo` for Google, and drawn marks in Phosphor's
  grid for Anthropic and OpenCode (Zen and Go). A provider without a mark,
  such as SubQ, keeps the sparkle, in the list and in the pill. Clicking the
  level opens the palette on the model's thinking levels, as `/thinking`
  does. Return or a click applies the choice and closes the palette; Esc
  closes it unchanged. A model without thinking levels shows only its name.
- Opening the model list re-reads the server's catalog, so newly offered
  models appear.
- While a turn runs, the model list is dimmed with "Model can change when
  the turn ends". The thinking level can still change.
- `/` in an empty composer opens the command palette, with the session's
  prompt commands and plugin commands as well as the app's. A command that
  takes arguments takes them after its name in the palette's field; each
  row says where it comes from (project, user, claude, or the plugin).
  Typing `/name args` in the composer and sending works too.
- `!` at the start of an empty composer makes the draft a shell command: the
  text turns monospaced, a **Shell** chip replaces the model pill, and a line
  above says where it runs. **Agent sees the output** beside the chip
  toggles `!` and `!!`. Esc, the chip's ×, or deleting the `!` makes it a
  message again. **+** is dimmed and the mic hidden.
- While a shell command runs, Send is Stop, and stops the command.

### While a turn runs (Mac 3)

- The Agent tab shows its running mark and a pill above the composer, a
  spinner and a few words, says what the agent is doing: "Thinking…" or
  its latest line of thought, "Working…", "Compacting context…", or
  "Retrying in 12s". It doesn't name the running tool call, which the
  transcript already shows. How long the turn has run sits at its right
  end, in small monospaced figures. The pill is as wide as
  the composer and one line tall, its words cut short at the end, so it
  doesn't change size as activity streams in.
- The button is **Stop**. ⌘. stops from anywhere in the session's tile.
- Stop asks the server to stop the turn, and shows a spinner until the turn
  ends. If it fails, the pill says "Couldn't stop the turn:" and why,
  with **Retry**.
- Typing turns Stop into Send. Sent messages wait in the queue.
- The queue sits above the composer: "2 queued", **Edit**, **Clear** and
  **Send now**, then the first three messages and "N more". Edit moves the
  queued messages back into the composer, joined, with their attachments.
  Clear removes them. Send now steers the running turn with them.
- With no pending request, Return in an empty composer does what Send
  now does. ↑ in an empty composer does what Edit does before history.
- If a queued message can't start, the queue is **held**: "2 held", and a
  red pill above it says "Couldn't start:" and the reason, as every other
  failed send does. Nothing new can be sent until the queue is edited or
  cleared.
- The queue is the server's, so every app attached to the session shows the
  same one.

### Dictation and sending (Mac 4)

- The mic shows while the draft has no words. Clicking it records in the
  text's place: ✕, a red dot, the time, the microphone's level, and "Return
  to finish · Esc to discard". Send becomes ✓.
- Return or ✓ stops and puts the words in the draft at the caret, to read
  and send. Esc or ✕ throws the recording away.
- The first recording may wait for the system's speech model; a pill
  above the composer says so. If Kit can't use the microphone, the pill
  says so with **Open Settings**.
- While a send is unanswered, the draft dims and Send is a spinner.
- A refused send puts the draft back, attachments and comments included,
  with the reason in a red pill above the composer and **Dismiss**. Typing hides
  the reason.
- Some problems hold Send before anything goes, said in the same place:
  images the model can't read (with **Change Model**, the images marked),
  a comment on lines that changed, a comment still being written, or more
  than eight attachments.
- Every such notice, a held queue's reason included, is a pill sized
  to its words, its actions as small buttons at its end. Red is for
  refusals and failures, amber for what holds Send. The pill saying what
  the agent is doing is the composer's width instead.
- Spinners take the colour of the words beside them: muted in a pill or a
  resting tab, the accent in the focused tab.

## iPhone

### Writing (iPhone 1)

- Float the composer over the scrolling transcript above the tab bar,
  with **+** before it. Use the [native treatment](../../../.agents/skills/design/SKILL.md#glass-surfaces).
  The keyboard covers the tab bar while you type. The field is 48 points
  tall with 24-point corners, so one line is a capsule. Long text wraps
  and the field grows upward, up to six lines, then scrolls; its corners
  stay 24 points, and + and Send stay at the bottom, level with the last
  line. Every line starts at the same left edge; nothing sits beside the
  text but the mic and Send.
- Send is a 32-point circle 8 points in from the field's bottom and
  trailing edges. The mic sits just before it, their centers 44 apart.
- The mic sits in the field while it has no words. Once there are words,
  Send is the only button. With nothing to send or stop, Send is dimmed.
- **+** opens a menu: **Photo Library**, **Take Photo** and **Choose File**,
  then **Message History**, **Commands** and **Shell Command**. Picking
  a file attaches it and starts its upload.
- **Message History** shows your earlier messages in this session in the
  same search panel as Commands. Start at the newest message at the
  bottom. Scroll up to load older messages. Typing filters the list, not
  the draft. Show “No messages yet” or “No matches” as appropriate.
- Tap a result to insert its text at the selection, without sending or
  reattaching files or comments. Keep existing attachments and chips.
  × restores the draft and selection. With a hardware keyboard, ↑ in an
  empty field follows the Mac rules, including queue precedence.
- Attachments wait above the capsule: images as tiles, other files as
  chips, each with ×. A row of more than four scrolls sideways. Photos are
  scaled to what models take.
- [Share to Kit](share.md) can append a link, images or files to this
  draft. **Send** in the share sheet sends them separately and leaves
  this draft untouched.
- **Commands** opens the command search over the composer: the field
  becomes its search, with the command mark before it and × after it. The
  list grows up from the field, shrinking to stay above the keyboard.
  Return picks the first enabled command. See [Command palette](palette.md).
- A plugin without arguments runs immediately. Picking a prompt or a
  plugin that takes arguments puts the command mark at the start of the
  field and a card above it: the command's chip, what it does and
  what to type after it. Send runs it with the field's words. Tapping the
  chip removes the command; tapping the command mark reopens the search.
- **Model** and **Thinking** in the search open a page of choices with ‹
  to go back. The model page dims its choices while a turn runs, as the Mac
  does.

### Line comments (Files 05, Review iPhone 1)

- In Files and Diff, `LineCommentComposer` uses the existing `PhoneComposer`
  with a separate comment draft. Set aside the message text, selection,
  attachments and chips. Replace + and Send with the range, Cancel and
  Comment (Save for edits) above the field. The mic inserts dictated text;
  neither dictation nor Return sends a message. Return adds a line break.
- In Chat, **Select Text → Comment** uses the same controls with the
  selected words in place of the line range. The quoted chip reopens the
  edit in Chat. See [Review](review.md#comment-on-selected-words-in-chat-iphone-57).
- Restore the message on save or cancellation. A saved note joins the chips
  for the next message. See [Review](review.md) for selection and recovery.

### Shell, turns and dictation (iPhone 2)

- `!` at the start of the field, or **Shell Command** in +, makes the draft
  a shell command: monospaced text, and a card above the field with a
  **Shell** chip, where it runs and whether the agent sees the output, and
  **Hide** or **Show**. The chip is in the card from the start, so the
  text keeps the field's whole width. Tapping the chip makes the draft a
  message again.
- While a turn or shell command runs and the field is empty, the button is
  **Stop**, and a pill above the capsule, as wide as the composer, says
  what the agent is doing. Words make it Send, which queues.
- The queue is a card above the capsule, with the same header, rows
  and held state as the Mac. Send now is dimmed while the queue is held.
- Dictation sends. Tap the mic, speak, and tap ↑: the words go as a
  message, with any attachments and comments waiting. Or hold the mic,
  speak, and let go. While holding, slide left past "‹ Slide to cancel" to
  throw it away; the mic turns red when letting go would. A "Let go to
  send" tip sits above the held mic, clear of the finger.
- While recording, the strip takes the field's place: ✕, a red dot, the
  time, the level, and the hint. The words stay in the strip until the
  server has them, so they never flash in the field.
- If the dictated message is refused, its words stay in the field to fix.
- A refused message comes back to the field, attachments included, with the
  reason in a red pill above the capsule. Typing hides it.

## Changes from the shipped apps

- **Mac +.** The shipped Mac composer has no + and no way to pick files;
  attachments come only by drop or paste. The design adds + with Attach
  Files… and the mention, command and shell entries, each showing its key.
- **Mac model pill.** The shipped chip is split in two halves, each with
  its own popover list. The design keeps the two targets but opens the
  command palette's model and thinking lists, so the palette is the one
  way to change either, however many models there are.
- **Mac ⌘.** The shipped app stops a turn only with the Stop button. The
  design adds ⌘. while the session's tile is focused.
- **Mac attachments row.** The shipped composer shows uploads in a separate
  strip under the comments. The design keeps one row for comments, images
  and files, as ADR 0070 asks.
- **Mac Stop while typing.** The shipped Mac keeps Stop while a turn runs,
  even with a draft, and Return queues. The design does as the iPhone does:
  words make the button Send, and ⌘. still stops.
- **Mac mic.** The shipped mic takes Send's place while there's nothing to
  send. The design keeps it beside a dimmed Send, so Send never moves.
- **Activity pill, both apps.** The shipped iPhone names the running tool
  call and times it; the shipped Mac shows no time. The design leaves the
  tool call to the transcript, shows what the Mac shows (thinking,
  working, compacting, retrying), and times the turn at the right end.
- **Status pills, both apps.** The shipped Mac shows what the agent is
  doing, and the composer's problems, in a full-width bordered card above
  the composer; the iPhone shows them as plain lines above the capsule.
  The activity pill spans the composer. Error and warning pills fit their
  contents.
- **iPhone +.** The shipped composer has one button at the end of the
  capsule: a tap does the main action and a press and hold opens the rest,
  or, by a setting, a chevron beside it. The design puts + before the
  capsule and drops the setting.
- **Shell chip, both apps.** The shipped Mac shows "Shell" and a text
  button reading "Include in context" or "Excluded from context". The
  design says **Agent sees the output** on the Mac and keeps the iPhone's
  card.
- **iPhone mode chips.** The shipped iPhone puts the Shell chip, and a
  picked command's chip, in the field before the text. The design moves
  them into the card above, leaves the field to the text, and gives the
  field 24-point corners so it stays tidy when it grows.
