# Interactions: Mac and iPhone

How the apps show a request that waits on you: the agent's questions, a
plugin's approval, and an MCP server's sign-in. The design is the Vellum page
`Kit/apple/flows/interactions`, exported to
[design/apple/flows/interactions.json](../../../design/apple/flows/interactions.json),
and draws on the accepted Mica-forward design
([ADR 0103](../../adrs/0103-draw-the-apple-apps-with-mica-components.md)).
Each section names its board and, on iPhone, the numbered phones.

A request comes from the agent's ask tools, from a plugin, or from an MCP
server through the agent
([ADR 0012](../../adrs/0012-model-user-interactions.md),
[ADR 0081](../../adrs/0081-let-mcp-servers-ask-the-person-through-droids-interactions.md)).
The server keeps it, so every Mac and iPhone attached to the session shows
the same requests, and the first answer from any of them settles it. A
request is one of:

- **Yes or no**: two buttons, labelled by the request ("Allow" and "Deny")
  or Yes and No.
- **Typed answer**: a field, with dictation.
- **Single choice** or **multiple choice**: lettered options, each with an
  optional line of detail.
- **Guided**: several of the above, asked one at a time and sent together.
- **Sign in**: an MCP server's authorization page and the address it
  redirects to.

The rules on both apps:

- Only an explicit answer can approve a request. On Mac, × or Esc in
  the request declines it. Folding the iPhone sheet, closing the sign-in
  browser or switching tabs leaves the request pending.
- Sending a composer message instead declines only the displayed request,
  together with accepting the message. For a turn-owned request, steer that
  turn without sending queued follow-ups. For a standalone request, admit
  the message normally. Rejection leaves the draft and request intact.
- Bind the send to the displayed request ID. If it changes before submission,
  keep the draft for review. If it settles in flight, admit the message
  normally without targeting another request. See
  [ADR 0073](../../adrs/0073-make-droids-the-unit-applications-compose-and-share-conversation-ui.md).
- Requests wait in the order they arrived. One shows at a time; "1 of 2"
  says more wait behind it, and the next takes its place once it's settled.
- After you answer, the request stays in its sending state for a moment, so
  a plugin's follow-up replaces it without a flash. An answer the server
  refuses stays up with the error under it, to try again.
- While the server is unreachable, a request stays on screen, disabled, with
  your partial answers kept (see [workspace.md](workspace.md), Server
  unavailable).
- A request the app can't answer, from a newer server, says why and offers
  only Cancel.
- Answered requests stay in the transcript as a row: **Ask**, **Confirm** or
  **Ask questions**, the title, and the answer or "Cancelled". A guided
  row opens to each question and its answer.

## Mac

### A question arrives (Mac 1)

- The request is a card above the Agent tab's composer. The transcript stays
  readable above it, and the composer stays usable below it. The card grows
  to half the tile, then its body scrolls.
- The header has a warning **?**, the title, who asks if it's a plugin, the
  queue ("1 of 2"), and × to decline.
- The card takes keyboard focus when it appears, unless another tile is
  focused; then it waits until you come back. Tab moves between the card
  and the composer.
- A single choice answers at once: click an option, type its letter, or move
  with ↑↓ and press Return or Space. It has no footer.
- Esc in the card declines. During dictation, Esc stops recording first.
  Esc in the composer never declines a request.
- The composer's placeholder becomes **Or reply instead…**. Sending a
  message declines the request and steers its turn, if it has one.

### Approve a tool (Mac 2)

- A yes-or-no request has two buttons, each with its key: **Deny n** and
  **Allow y**. Put the primary action on the right. Allow is the default
  unless the request specifies Deny. ←→ change the highlighted choice
  without reordering the buttons. Return activates the highlighted choice.
- A plugin's request names the plugin beside the title (`guard`).
- The tool waiting on the answer shows in the transcript with "Needs
  approval" until it's settled.

### Several questions (Mac 3)

- A guided request has its own title, then each question in turn, with
  Mica's page dots in the header, one per question, the current one dark.
  Past eight questions the dots become a count ("3/12").
- The footer has **‹ Back** on the left once past the first question, then
  **Skip** for an optional question, then **Next**, or **Submit** on the
  last.
- Back and Page Up return to an earlier question with its answer kept. Page
  Down and Return move on.
- A multiple choice toggles options with clicks, letters or Space, and Return
  moves on with what's checked. Nothing checked skips an optional question.
- × declines the whole set; no answers are sent.

### Sign in to a server (Mac 4)

- The title is the server's ("Authorize the linear MCP server"). The card
  shows the page's address, a line saying what to do, a field for the
  address, and **Open** and **Submit**.
- The page opens once by itself in a browser tab beside the conversation,
  with that tab focused. Approve there and Kit catches the redirect and
  answers for you; nothing needs pasting.
- Signing in from another browser, paste the address it ends up at and
  Submit. **Open** brings the page back if its tab was closed.
- The call waiting on the sign-in shows in the transcript as "Signing in".

### Asked while you look elsewhere (Mac 5)

- A request shows only on its session's Agent tab, so elsewhere it is
  marked.
- The Agent tab adds a warning dot after its name while another tab is
  selected, as other waiting tabs do ([workspace.md](workspace.md), Tab
  states). Hovering doesn’t reveal the request title. Selecting the tab
  shows the card, which takes focus.
- The sidebar shows a warning **?** beside every session waiting on you.
  Finished turns have no mark.
- If Kit isn't the frontmost app, its Dock icon bounces once for a new
  request, at most every two seconds.

## iPhone

### A question arrives (iPhone 1, phone 1)

- The request opens as a sheet over the conversation, at half height; drag
  it up for the full screen. The body scrolls; the buttons stay at the
  bottom.
- The header has a warning **?**, the title, who asks and the queue under
  it, and **⌄** to fold the sheet. There's no ×: folding never declines,
  and you decline by sending a message instead.
- Options are radio buttons for one choice and checkboxes for several, with
  their detail under the label. Tapping an option selects it; **Submit**
  answers, so a stray tap never sends.

### Folded to read the transcript (iPhone 1, phone 2)

- Swiping the sheet down, or ⌄, folds it into a bar above the composer:
  **?**, "Waiting for you", the title, and **Answer**. Tapping the bar or
  Answer, or swiping it up, opens the sheet again.
- The sheet grows out of that bar and shrinks back into it. Once an answer
  is sent there is nothing to fold, so the sheet shrinks into the composer.
- A new request opens automatically only while viewing the Agent in Chat,
  even if the last one was folded.
- The composer's placeholder becomes **Or reply instead…**. Sending a
  message, typed or dictated, declines the request.

### Approve a tool (iPhone 1, phone 3)

- Give the two answers equal width. Put the primary action on the right
  using the theme’s primary button style. Respect the same default as on
  Mac. Tap an answer to submit it.

### Several questions (iPhone 1, phone 4)

- The header has the set's title, the page dots, and ⌄; there's no ×.
  "QUESTION 2 OF 3" sits over each question.
- There's one button. It reads **Next**; **Skip** while an optional
  question has no answer; **Submit** on the last question. Sending a message
  declines the whole set.
- Swiping left on the question does what the button does. Swiping right
  goes back a question, with its answer kept. Tapping the dot of an earlier
  question goes back to it. The question slides with the swipe.
- VoiceOver offers Previous question and Next question as actions on the
  question, in place of the swipes.

### Sign in to a server (iPhone 2, phone 1)

- Show the authorization address and **Continue**. Open the page in a
  system authentication sheet over Kit. After approval, Kit captures the
  callback automatically. No copying, pasting or second submit.
- Accept only the expected redirect and state for this live request,
  server and session. Deliver it once. Never put the callback in Chat,
  history or the clipboard. Dismiss the browser and clear the request
  when the server confirms. Ignore late callbacks, including after the
  request was answered elsewhere.
- Closing the browser leaves the request pending. **Continue** reopens
  it. If sign-in fails, show the reason and **Try Again** in the sheet.
  Keep the session, draft and reading position throughout.

### Waiting marks (iPhone 2, phones 2 and 3)

- While you read a subagent, the **Agent** chip has a warning dot.
- A chip is marked only while there's something to see: a spinner while
  the subagent runs, a dot while it waits on you. An idle or finished
  subagent shows its icon and name alone, as a finished tab does on the Mac.
- In [Sessions](sessions.md#the-list-iphone-1), waiting sessions appear
  once under **Needs you**, longest wait first, each with a warning **?**.
  Each preview says what it asks, in warning: "Question:", "Approve:" or
  "Sign in:", then the title. A session last seen from a server that can't be
  reached says "Was asking: …" in grey.

### Outside Chat (iPhone 3)

- When a request arrives in Diff, Files, Notes or Shell, mark **Chat** with
  a warning dot. Keep the current tab, scroll position, keyboard and focus.
  VoiceOver announces “Chat, waiting for you” without moving focus. If the
  tab bar is hidden, show the mark when it returns.
- In Diff and Files, put the same `PendingRequest` bar as in Chat above
  the shared composer. Keep the draft. **Answer** opens the sheet over
  the current tab. Folding or answering returns to the same spot. Don't
  replace Find, a comment editor or another active control with a sheet.
- Notes and Shell keep their own controls. Tap Chat to reach the waiting
  bar, then Answer. Switching tabs never answers or declines a request.
  While viewing a subagent in Chat, use the Agent chip's warning dot.
- Searching, saving a comment or using the terminal doesn’t decline a
  request. Neither does sending from [Share to Kit](share.md).
- When another client answers, dismiss the stale sheet and update the bar
  for the next request. Clear the bar and dot when none remain.

## Changes from the shipped apps

- **Mac sidebar.** The shipped sidebar doesn't mark a session that waits on
  you. The design adds **?**, as the iPhone's Sessions list has.
- **Mac Agent tab.** The shipped Agent tab has no mark when a request waits
  behind another tab. The design adds the warning dot other waiting tabs
  use.
- **Composer placeholder.** Both apps keep "Ask Kit…" while a request waits.
  The design says "Or reply instead…", since sending declines the request.
- **Question dots, both apps.** The shipped trail fills answered questions
  and rings the current one in accent. The design uses Mica's page dots,
  which mark only the current question.
- **Mac source.** The shipped card shows the plugin's name as plain grey
  text; the design puts it in a pill.
- **Mac sign-in hint.** The shipped line is "Approve access at this address
  in Kit's browser, and Kit continues. In another browser, paste the address
  it ends up at." The design says "Approve access in Kit's browser and Kit
  continues. Signing in elsewhere? Paste the address that browser ends up
  at."
- **Mac transcript.** The shipped transcript shows the waiting tool as
  running. The design says "Needs approval" or "Signing in" in its place.
- **iPhone × and Skip questions.** The shipped sheet has × to decline a
  request, and Skip questions under a guided set's buttons. The design drops
  both; sending a message declines, as on the Mac.
- **iPhone guided buttons.** The shipped sheet has Back, Skip and Next
  side by side. The design keeps one button that reads Next, Skip or Submit,
  and moves back with a swipe or a dot.
- **iPhone finished subagents.** The shipped chip shows a green
  checkmark once a subagent is done. The design shows no mark.
- **iPhone Agent chip.** The shipped chip is labelled "Main" and its mark is
  an accent dot. The design says "Agent", as the Mac does, with a warning
  dot, as every other waiting mark has.
