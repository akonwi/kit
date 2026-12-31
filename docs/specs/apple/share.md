# Share to Kit: iPhone

Vellum: `Kit/apple/flows/share`
([export](../../../design/apple/flows/share.json)). The share extension
opens over the source app. Finish or cancel there without opening Kit or
switching the session in its workspace.

## Choose a session (iPhone 1 and 3)

- Read one web link, or up to eight images and files, while asking each
  paired server for sessions. Show the page title or host, filename or
  count below **Share to Kit**. If nothing is supported, name the accepted
  types. If any file fails to load, give the failed and total counts and ask
  the person to share again. Never offer to send an incomplete selection.
- Show skeleton rows on a slow first load. List sessions as servers reply,
  most recently active first. Put the server and folder below the title.
  Match every search word across those three fields. Keep the query and
  the selected server and session IDs stable as results arrive.
- Show each failed server and reason below available results. If all fail,
  show those errors instead of “No sessions”. Wait for the last response
  before declaring no matches. Clearing the search restores the list.
- With no paired server, direct the person to [pair one](servers.md) in
  Kit. With no sessions on connected servers, direct them to [start a
  session](sessions.md). × cancels the share.

## Review and share (iPhone 1)

- Choosing a session opens the preview, destination and optional **Message** field.
  Back returns to the list with the text intact. No upload starts until
  the person chooses an action.
- Show the link title and address, or filenames and up to four thumbnails.
  For more than four files, use the fourth tile for the remaining count.
  VoiceOver reads full names and addresses even when truncated visually.
- Grow the field from three to eight lines before scrolling. Pin equal-width
  actions above the keyboard, **Send Now** on the left and **Add to Draft**
  primary on the right. Stack them when the labels don’t fit, draft first.
- **Add to Draft** closes after saving the share locally. When Kit takes
  the share, append it once to that session’s open or saved [composer
  draft](composer.md). Keep existing text and attachments. Append the message
  then the URL as separate paragraphs, skipping empty parts. Convert a shell
  draft to a message first so the shared text can’t run as a command.
- **Send Now** submits just the message and shared URL or attachments, not the
  existing draft or pending comments. It queues when busy and doesn’t answer
  or decline an unseen [request](interactions.md). Close once the server
  accepts the message.

## Recovery (iPhone 2)

- If the model is known not to accept images, name it beside the session
  and disable both actions for a share containing images. Allow Back.
- Both actions upload files to the selected session first. Show “Uploading…”
  above the actions, then “Sending…” for a send. Announce progress and
  failures to VoiceOver. Block editing, repeat taps, Back and dismissal
  while working.
- On upload failure, name the file and reason. Keep the message and selection.
  Tapping either action again retries failed uploads and reuses successful
  ones only for the same destination. Don’t submit or save a partial share.
- On a definite rejection or failed draft save, show the reason in place
  and restore editing. If the server is no longer paired, return to the
  picker to choose another destination without losing the message.
- If delivery is uncertain, show **Send not confirmed**. Ask the person to
  check the session before sending again. **Add to Draft** saves the exact
  attempted message, including uploaded attachments. **Done** closes without
  saving. If saving fails, keep these choices. Never retry the send here.
