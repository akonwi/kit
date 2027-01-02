# Browser: Mac and iPhone

On Mac, open a page beside the conversation and work with it without
leaving the session. On iPhone, open ordinary web links in the system
browser. Browser tabs, history and sign-ins on the Mac don’t travel with
the session to the phone.

The seven boards on `Kit/apple/flows/browser` are exported to
[design/apple/flows/browser.json](../../../design/apple/flows/browser.json).
[Workspace](workspace.md) owns placement, focus and tab state. The
[Mac client design](../../design/macos-client.md#browser-tabs) describes
page handling. The sample report is web content, not Kit styling.

## Navigation (01)

- **+ → Browser** creates a blank tab in the focused tile, even if another
  browser tab is open. The palette’s `browser [url]` can take an address.
  A tab is identified by its own ID, not the URL. Two views of one address
  can have different history, forms and scroll positions.
- Use `PaneTab` with the page title, capped at 180 pt. Fall back to the
  host, local filename or **New tab**. Closing stops only this page.
- Show the site’s favicon in its original colours, even on a focused tab.
  Fit it in 14 × 14 pt with 3 pt corners, or 16 × 16 pt in overflow.
  Prefer the declared site icon, then the Apple touch icon. If neither is
  declared, try `/favicon.ico`. Use Kit’s browser icon while waiting or if
  no usable image arrives. Hover swaps either icon for Close without
  shifting the title.
- A blank tab focuses **Enter address** over an empty surface. A loaded
  tab gives the page the keyboard; a failure gives it to the address.
  Clicking the field selects the entire address. Keep the edit separate
  from the live URL so a redirect can’t overwrite typing. Return navigates;
  Escape restores the latest address. Ignore an empty submission.
- Accept web addresses and local paths. Never send input to a search
  engine. Respect explicit HTTP or HTTPS. For a bare host use HTTP for
  localhost, its subdomains, loopback addresses and `.local`, HTTPS
  otherwise. Keep explicit ports. See board 07 for local files.
- At rest, omit the web scheme, emphasize host and port, and mute the
  remainder. Preserve the host ahead of a long path. Show the full address
  when editing. Omit usernames and passwords from displayed, copied,
  restored and listed addresses.
- `BrowserToolbar` sits directly under the tab strip. Back, Forward,
  Reload, the flexible address, Annotate, Screenshot, Copy Address and
  Open in Default Browser appear in that order. Keep a 30 pt field and
  28 pt icon targets at standard size. If those actions crowd the address,
  move the last four together to **More** in the same order. Keep an
  active mode’s controls visible below the toolbar even when it collapses.
- Disable history controls at their limits and page actions without a
  target. During a load, swap Reload for Stop in place and draw progress
  along the bottom 2 pt of the toolbar. Stop cancels that load. Don’t put
  Kit placeholders over a live page or recolour the site on theme change.
- A two-finger swipe or mouse history button steps the same tab. Handle
  one step per button release anywhere in the pane. Moving, hiding or
  revealing a tab preserves its live page without reloading it.

## Links and tabs (02)

- **Mac, from Kit:** clicking a web link in the [transcript](transcript.md)
  opens a tab beside Agent. ⌘-click uses the default browser. Secondary
  click offers **Open Link**, **Open in Default Browser** and **Copy Link**
  before selection or message actions. Copy the link target, not the label.
- **Mac, within a page:** follow ordinary links in place. ⌘-click or
  middle-click opens a tab next to its opener; add Shift to keep it in
  the background. Keep successive children in opening order. A site’s new
  window is another tab in the same tile. Closing that window leaves the
  opener intact. A child opened solely for a download can disappear while
  the download continues.
- **iPhone:** hand web links to the system browser. Keep the session, tab,
  reading position, selection and draft for the return. Don’t add a sixth
  workspace tab. Session mentions and [file links](files.md) stay in Kit.
- Follow [Interactions](interactions.md) for sign-in. On Mac, open the
  authorization page once. An expected redirect goes to the waiting
  request and closes its tab when accepted. Closing the page isn’t
  approval. On iPhone, use a system authentication sheet for sign-in
  instead of opening an ordinary web link. Kit captures the matching
  redirect and returns it to the original request automatically.

## Agent and page tools (03)

- The Mac browser tools belong to the attached workspace, not every window
  on the Mac. Identify a tab by ID even if two titles match. Exclude tabs
  waiting for an authorization redirect. Never redirect a stale operation
  to the foreground tab. See [ADR 0051](../../adrs/0051-let-attached-clients-host-session-plugins.md).
- An agent action can reveal the target tab in its tile. Don’t activate a
  hidden session, bring a window forward or take focus from the draft.
  Preserve the page’s own focus for form input. Serialize actions per tab.
- On a visible page, use the compact 14 × 18 pt arrow from board 03. Its
  rounded tip, shoulders and tail are symmetric about the stem before the
  26.6° left tilt. Keep the accent fill, 1.2 pt white outline and soft
  shadow. The tip lands on the target, independent of page zoom.
- Glide for 400 ms. On press, expand a 1.5 pt accent ring around the tip
  from 8 to 24 pt in diameter as it fades over 300 ms. With Reduce Motion,
  place the pointer directly and fade the ring in place. Fade the pointer
  after the last action. Never intercept clicks, move the system pointer
  or include the overlay in screenshots. A read alone needs no pointer.
- **⌘F** opens Find below the toolbar for this document. Show the current
  match, count, previous, next and close. Step with Return and Shift-Return.
  Keep the query on no match and show **No matches**. Escape restores page
  focus. Clear highlights when the document changes. **⌘+**, **⌘−** and
  **⌘0** change or reset page zoom, not Kit chrome or other tabs.
- **Copy Address** copies the complete sanitized URL. Show the shared
  [copy glimmer](README.md#copy-feedback) across the address field without
  replacing the URL or disturbing an edit. **Open in Default Browser**
  leaves the Kit tab intact.

## Element comments (04)

- **Annotate** selects elements instead of activating the page. Mark the
  toolbar control active and show the mode strip with **Done**. Hover
  outlines a target and shows its label and dimensions. Hold ⌘ for the
  innermost element. A cross-origin frame selects as one element.
- Click to select. Anchor the editor beside the selection, flipping and
  clamping it to the visible pane. Apply the [glass standard](../../../.agents/skills/design/SKILL.md#glass-surfaces)
  to the path, screenshot toggle and comment controls as one unit.
  Keep the target outline aligned on scroll, resize and zoom. Preserve
  typed text and let the editor keep its own editing keys.
- Give the current element chip the selection fill and a full-strength
  label. Use plain, borderless controls for ancestor crumbs and the ↑ and ↓
  parent and child buttons. Keep their hit areas and focus rings. Disabled
  arrows dim and don’t respond to hover or press.
- Use [Review’s](review.md) `CommentBox`, including dictation and multiline
  editing. **Comment** or Return saves nonempty text to the draft. Cancel
  or Escape drops the current selection. Done or Escape with no selection
  returns to browsing. Neither sends the message. Navigation clears picking
  state. If a selected element disappears, don’t capture a different one.
- **Attach screenshot** starts on and remembers changes. Take the visible
  element plus an 8 pt margin clipped to the viewport, without Kit overlays.
  A comment records the page address, element description, relevant page
  context and the person’s words at capture time, not a live reference.
- Put a removable chip above this session’s [composer](composer.md). Open
  it to inspect the capture even after the page changes or closes. Removing
  it discards that comment and its image, not the draft. A failed image
  upload shows the reason and **Send Without It**. That action removes the
  image, not the comment, and doesn’t send immediately. Keep affected chips
  until the message is accepted. Sent captures are read-only.

## Screenshots (05)

- **Screenshot** and Annotate are mutually exclusive. Highlight the active
  control. Click for an element, drag for a region, or choose **Visible
  Area** or Return for the current viewport. Escape or Cancel exits without
  a capture. Keep the page from following the click or drag.
- Use page coordinates at the current zoom and display scale. Bound the
  crop to visible content. Exclude browser chrome, Kit overlays and the
  selection outline. Never scroll the page to assemble a longer image.
- While capturing, prevent duplicate requests. On failure keep the picker
  open, show the reason in the strip and allow a new target or cancellation.
  Discard late results after navigation, cancellation or closing the tab.
- Fit the image in a preview without stretching. Group **Copy** and **Save**
  at the bottom right, in that order. Copy puts the image on the clipboard.
  Save writes a PNG to Downloads with a unique name. Keep the preview open
  with local feedback and **Show in Finder** after saving. Keep both actions
  available after failure. Neither action changes the draft. To include a
  capture with an element comment, use **Annotate**.

## Page requests and downloads (06)

- Use native window sheets for page alerts, confirms, text prompts, login,
  file selection and download approval. Identify the requesting site from
  the browser, separately from the page’s message. Present one request at a
  time. Cancel or Escape is never approval.
- A hidden page’s dialog, chooser or download waits with Workspace’s warning
  dot and a named state in overflow. Present on reveal, without switching
  tabs automatically. Cancel hidden login and external-app requests. Close
  or navigation must not transfer a pending answer to the next document.
- **Don’t allow more dialogs from this page** applies until the next page.
  Download suppression is independent. The agent may answer supported page
  dialogs and supply allowed workspace files to a chooser. A download
  approval, OS permission or login sheet is not a page dialog.
- Start a download the person requested, including navigation from Kit’s
  controls, a window such a click opened, or a download within five seconds
  of clicking or typing in the page. Agent input and history buttons don’t
  count. Otherwise ask **Download “week-24.pdf”?** with the actual filename,
  site, **Don’t Allow** and **Allow**. Only the person can allow it.
- Hold the original request rather than repeating it. A newer request from
  that page replaces the waiting one in place. Decline an unanswered request
  on navigation. Never reuse approval for a different download.
- Save to Downloads, sanitize filenames, number collisions and preserve web
  quarantine. Use the window’s completion toast with **Show in Finder** or
  a persistent error toast with the reason. A clicked mail, phone or app
  link asks before opening another app. Refuse unsolicited launches.

## Local pages and recovery (07)

- Pages run on this Mac even for a remote session. `localhost` refers to
  the Mac. A `file:///` URL, absolute path or `~/` path entered in the field
  opens a local file. Display its readable full file URL. Reload rereads it.
- For a file URL from Kit, use the browser only for files on this Mac.
  Offer **Open File** for source. Session files on another server use Files;
  ordinary paths in a message also use Files. An agent can navigate to a
  local file URL only when the session server runs on this Mac.
- Scope local resources to the containing folder and its descendants. A
  user-clicked link outside it can open another file with its own folder.
  Don’t grant that navigation to a script or let a web page open local
  files. Don’t assume WebKit revokes previous folder grants on navigation.
- Invalid text shows **Can’t open “weekly report”** with **That isn’t a web
  address or a file.** Keep the input editable. A valid address that fails
  shows **Can’t reach localhost**, the engine’s reason and **Try Again**
  for that address. Use the actual host. A crashed page gets one automatic
  reload, then a visible failure rather than a loop.
- During session recovery, browsing, copying and saving still work. Keep
  existing draft chips. Disable actions requiring the session connection;
  Workspace supplies the retry banner. Don’t reload pages on reconnection.
- Restore tabs at their last addresses on demand, without back history.
  Keep Kit’s persistent site data separate from Safari’s. Restoring the
  session on another device doesn’t copy cookies or a live document.

## Review checks

Check a narrow tile with a long host, a dark theme over a light page and
keyboard-only navigation. Icon controls need tooltips and accessible names.
Announce the selected element, waiting request, copy and capture outcomes,
not pointer motion. Verify that moving a tab preserves a half-filled form,
an agent click leaves an unsolicited download waiting, and returning on
iPhone leaves a half-written message intact. Find and page zoom are target
behaviour, not claims about the shipped build.
