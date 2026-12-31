# Servers and pairing: Mac and iPhone

The Vellum page `Kit/apple/flows/servers`, exported to
[design/apple/flows/servers.json](../../../design/apple/flows/servers.json),
uses the [Mica-forward design](../../adrs/0103-draw-the-apple-apps-with-mica-components.md).
Each section names its board. The QR on the boards contains sample text,
not a pairing link.

## Which device gets access?

- **Add Server** puts a server in this Mac’s list. The Mac can use another
  Kit home, SSH or a pairing link. The iPhone takes a link by camera or paste.
- **Pair a Device** makes a link for *another* device. Whoever redeems it
  gets full control of the Kit server, including the ability to stop it
  and pair more devices. Show that consequence beside the code.
- **Pair Again** replaces the credential this device uses for an existing
  server. **Remove** forgets it here. Neither action revokes a credential
  on the server. To revoke one, identify it with `kit server devices` and
  run `kit server devices revoke ID` on the server.

### What both apps check

- Separate the local server name, the address you connect to and the
  device name the server records. A server name is unique in this list:
  1–32 lowercase ASCII letters or digits, with `.`, `-` and `_` allowed
  after the first character. Reserve `local`. Suggest a free name; append
  `-2`, `-3`, etc. as needed, shortening the stem to fit.
- Check the whole [pairing link](../../features/pairing.md) locally before
  sending anything. Trim surrounding space. Require HTTP(S), host, optional
  port, `/pair` and a fragment of 26 lowercase base32 characters (`a`–`z`,
  `2`–`7`). Reject user info and queries. Show the destination, including
  any port, in full. Mask the fragment in the field. Never include a code
  or token in diagnostics, saved addresses, announcements or recent items.
- Don’t follow redirects when redeeming a code or making authenticated
  requests. Never send a token to a different origin. A duplicate address
  names the existing entry and offers **Pair Again** there. A different
  address cannot replace that entry, even if the server names match.
- Show `http://` and warn that the code and token travel unencrypted
  before sharing or redeeming a non-loopback HTTP link, including when
  pairing again. Use it only on a trusted private network. A lock means
  encrypted transport, not that Kit has verified who runs the server.
- One confirmation sends one request. Keep the form and any existing
  connection intact on failure. If redemption succeeded but saving failed,
  say which step failed. Retry saving while the token is available, not
  redemption. If it’s lost, ask for a new link and explain how to revoke
  the unused device. Don’t silently leave a half-saved entry.
- Once saved, **paired** and **online** are separate. A failed connection
  check, including a protocol mismatch, doesn’t undo pairing. Compare
  protocol numbers, not release versions. Check again after an update;
  don’t ask for a new code. The versions on the boards are examples.
- A failed list read isn’t an empty list. Keep the last good list, show
  the error with **Try Again** and prevent changes that would overwrite
  unread entries. Recheck names and addresses on save. Ignore late replies
  for removed entries or superseded checks, even if a name is reused.

## Mac

### Settings › Servers (Mac 1)

**This Mac** comes first, then saved servers. Kit and the `kit` command
share this list. Keep the selection in the Settings sidebar a Mica capsule.
Put **Add Server…** beside the heading, not in a particular server’s menu.
Each two-line `MacFormRow` shows the name above its Kit home, SSH destination
or web address, with the reported Kit version when known. At the trailing
edge put a short status, the next action if needed, then **•••**.

| Status | What to do here |
|---|---|
| Running (This Mac) or Connected | **Pair a Device…** in the menu |
| Connecting… or Reconnecting… | Small spinner; don’t start a second attempt |
| Can’t connect | Show the reason and **Retry** for this server |
| Waiting to sign in | **Sign In…** to SSH, not to a model provider |
| Host key changed | **Show Keys…** to compare; no trust override |
| Server stopped on the SSH host | **Start Server** on that host |
| Not paired, Pairing expired or Pairing revoked | **Pair Again** for that origin |
| Needs a newer Kit or newer Kit for Mac | Identify the side to update, with both protocols in the detail |

- Keep recovery actions available from the row’s menu too. Don’t offer
  to issue a link until the server can answer. A server problem affects
  only its own tabs and sessions; see [Workspace](workspace.md).
- **Rename…** selects the current name. Validate as for Add. On save,
  update open tabs, saved references and the command’s list together.
  Keep the connection, drafts and credential. This doesn’t rename the host.
- **Remove…** names the server, how many local tabs will close (if any)
  and which credentials Kit will forget. Don’t delete unrelated SSH keys
  or trust records. Use **Cancel** and a red **Remove**. Say that sessions,
  terminals and tasks keep running on the server. Other devices stay
  connected. Never offer Rename or Remove for **This Mac**.
- If a local server update is ready, show its version under **On this Mac**.
  **Restart Server…** names the interruption to connected devices and any
  active work. Cancel leaves it running. On confirmation show progress,
  reconnect and verify the running version. Keep a failure and retry here;
  don’t restart a remote host or offer restart as a substitute for installing
  an update that isn’t ready.

### Add Server and SSH sign-in (Mac 2)

- One `MacSheet`, **Location** focused above **Name**. The placeholder
  gives examples of all three forms. Update the hint and suggested name
  as the location changes until someone edits the name. Clearing the name
  resumes suggestions. Explain errors at the field and disable **Add Server**
  until both fields are valid. Return submits once; Escape cancels before
  submission. Show progress in the action row while working.
- **Pairing link:** show the host and where the device token will be saved.
  For a bare web address ask for the whole link from `kit server pair`.
  A malformed link never falls through to SSH. Use this Mac’s computer
  name as the device name, falling back to “Kit for Mac”. Store the token
  in the Keychain. Apply the same failure rules as iPhone 3.
- **Kit home:** expand `~/` and standardise the absolute path. Suggest the
  enclosing folder for a `.kit` directory. This uses that home’s local
  connection, not a device token. Reject the current home or one already
  listed. Don’t create a new home because someone mistyped a path.
- **SSH:** accept a host or `user@host`, including a configured alias.
  Save the destination first. Try to connect and start Kit there if needed.
  If sign-in is cancelled, blocked by another prompt or fails, say that
  the entry was saved and where to resume. Don’t ask to add it again.
- Before sending credentials to an unknown host, show the destination,
  key type and full selectable SHA256 fingerprint. **Connect** records
  trust after verification. **Cancel** doesn’t. For a changed key show
  saved and offered fingerprints, stop and direct the user to verify the
  change with the host owner outside Kit. Never present **Connect** here.
- Use the SSH agent or available keys first. If input is needed, name the
  account or key, mask passwords and passphrases, and respect each challenge’s
  echo setting. Offer **Save in Keychain** only for reusable secrets, off by
  default. Clear rejected input, keep the reason by the field and store
  only after success. One sign-in at a time; never transfer a prompt to
  another host. For provider sign-in, use
  [Settings → Providers](settings.md#mac-providers-08).

### Pair a Device and Pair Again (Mac 3)

- **Pair a Device…** names the issuing server. While it answers, show
  “Making a link…” in place of the QR. Prefer the saved web origin, then
  distinct advertised addresses another device could reach. Exclude
  loopback and the Mac’s SSH forward. Show a single address as text or a
  `MacPopUp` for several. Don’t claim the other device can reach it yet.
- The QR and **Copy Link** use the selected address and the same single-use
  code. Changing the address updates both, including the HTTP warning;
  it doesn’t reset the clock or grant another use. Copy only on request,
  briefly show **Copied**, and expire the clipboard item with the link.
  **Done** closes the sheet; closing doesn’t invalidate a copied link.
- With no usable address over SSH, ask for an HTTP(S) origin the other
  device can use. Reject paths, credentials, query, fragment and loopback
  before **Create Link**. For a loopback-only local server, offer to copy
  `kit server expose --tailscale` for that home. Say it may restart the
  server. Don’t run it. Watch for a new reachable address while open and
  request a fresh code after a restart.
- Count down to the server’s expiry, including across sleep. A normal
  link lasts five minutes; a first-device startup link can last an hour.
  At expiry remove the QR and copy action. **New Link** replaces that
  state with progress, then a new code or the failure with **Try Again**.
  Never leave an expired code covering the error. A countdown doesn’t
  prove that nobody has used the code.
- **Pair Again** takes a fresh link *for this Mac*. Fix the name and
  address. For a wrong origin show both addresses under the field without
  spending the code. On success replace the token and reconnect in place;
  keep tabs and drafts. A refused link leaves the old credential alone.

## iPhone

### First run and scanning (iPhone 1)

- With no saved server, **Pair with a Kit server** fills the screen. The Kit
  wordmark sits above directions to **Settings › Servers › Pair a Device…**
  on Mac, with `kit server pair` as the alternative. Put the ink
  **Scan pairing code** capsule at the foot, with
  **Paste pairing link** below it. The tabs appear after the first pairing.
- The iPhone pairs with a server at a web address. If the command prints
  several links, use one this iPhone can reach. Scanning and pasting take
  the same link. Neither spends the code until you tap **Pair**.
- **Scan pairing code** opens the camera full screen. Ask for camera access
  the first time. A square finder sits in the middle, with the rest of the
  picture dimmed. Below it: “Scan the pairing code” and
  “Each code works once.”
- A different QR code changes the second line to “That code isn’t a Kit
  pairing link.” Keep scanning. The first valid link gives a tap of
  feedback, closes the camera and opens **Pair server** for confirmation.
- With camera access denied or restricted, the finder says “Allow camera
  access to scan.” and offers **Open Settings**. With no camera it says
  “This device has no camera. Paste the link instead.”
- **×** closes the scanner. **Paste link instead** at the foot closes it
  and opens link entry. Finish closing one before presenting the other.
  When pairing again, both routes remember which server you picked.

### Pair server (iPhone 2)

- **Paste pairing link** opens the **Pair server** sheet with **×**, a
  multiline **Pairing link** field in mono and **Paste**. The field takes
  a whole link, like `https://host/pair#code`, not an address or a code
  alone. Typing works too. Don’t read the clipboard on opening the sheet.
- Use the shared link checks above. While the field is empty or incomplete,
  keep the example. For an invalid paste or completed entry, replace the
  hint with the reason in the danger colour. Never auto-submit.
- A valid link goes straight to confirmation in the same sheet. A scan
  starts here. Show the server symbol above its address in mono, without
  the path or code. For HTTPS, show the host and port, if any, with a
  closed lock labelled “Encrypted”.
- For HTTP, keep `http://` visible. A warning triangle and a **Not encrypted**
  warning above the fields say the code and this iPhone’s token travel
  unencrypted. Use it only on a private network such as a tailnet. **Pair**
  confirms with the warning in view. iOS may ask for Local Network access.
- **Server name** is what this iPhone calls the server. Suggest the host’s
  first label (`studio` for `studio.example.com`) or the whole IP address,
  made into a valid name. Add `-2`, `-3` and so on until it’s free.
  `local` is reserved, so `local` starts at `local-2`.
- Keep **Pair** disabled for a taken or invalid server name and explain
  why by the field. Changing the name doesn’t bypass the address check.
- **Device name** starts with the phone’s name and is editable. This is
  what the server lists in `kit server devices`. Use “Kit for iPhone” if
  the result is empty or starts with the reserved prefix `device_`.
  Trim spaces, drop control and formatting characters and a trailing
  `.local`, and keep up to 64 bytes without cutting a character in two.
  The device token stays in this iPhone’s Keychain. Kit and Share to Kit
  use the same saved servers and tokens.
- **Pair** at the top right becomes a spinner. Disable the fields,
  hide **×** and prevent swipe dismissal while waiting. Save the server
  and token, then check the connection and count its sessions. A successful
  first connection opens **Sessions**. Adding another returns to **Servers**.

### When pairing doesn’t go as planned (iPhone 3)

- Keep the address at the top. A refused code says “This link was already
  used or has expired”. Get a fresh link with `kit server pair`. **Scan
  again** returns to the camera after a scan; **Paste a new link** clears
  the field after a paste. Don’t offer to retry a spent code.
- **Too many pairing attempts** asks you to wait a minute and get a
  fresh link. The server rate-limits failed attempts, not valid codes.
  Offer the same scan or paste action as for a refused code. Don’t retry
  automatically.
- If the server has reached its device limit, ask the owner to revoke an
  unused device before trying again. A new link alone won’t fix this.
- **Can’t reach studio.example.com** asks you to check that this iPhone
  is on the server’s network and that the server is running. For a `.ts.net`
  name or a Tailscale address (`100.64.0.0` through `100.127.255.255`),
  the network advice changes to “Check that Tailscale is connected on
  this iPhone”. **Try again** uses the same link.
  The clock starts when the server issues the code, not at the scan.
- Other errors return to the form with the reason below the names. Keep
  the entries. A failed attempt to add a server frees the proposed name.
- Once the server accepts the code and the token is saved, a failed check
  doesn’t undo pairing. If the protocols differ, keep the sheet over the
  tabs and say **Paired. Update Kit on studio.** for an older server or
  **Paired. Update Kit on this iPhone.** for a newer one. Show Kit’s version
  on the server, both protocol numbers and which side to update. **Done**
  closes the sheet to **Servers** or the detail if pairing again.
- For other check failures close to **Servers** or the original detail,
  with the failure on the saved server. Losing the connection isn’t a reason to ask for
  a new pairing code.

### Servers (iPhone 4)

- **Servers** lists the saved servers by name. A second group below the
  list offers **Scan pairing code** and **Paste pairing link**, as on first
  run. A server stays in the list even when none of its sessions are live.
- Each row has a mark, the name in semibold, a line of detail and a
  disclosure arrow. Online and unreachable rows show the last known
  session count at the right. Show `0` for a known empty list and leave
  the count out if the server has never answered.

| State | Mark | Detail |
|---|---|---|
| Checking | Small spinner | Connecting… |
| Online | Success dot | Address and Kit version in mono, separated by · |
| Unreachable | Hollow ring | Can’t reach studio.example.com · tried 2m ago |
| No token on this iPhone | Warning dot | Not paired. Pair again. |
| Token expired or refused | Warning dot | No longer paired. Pair again. |
| Server protocol older | Warning dot | Update Kit on the server |
| App protocol older | Warning dot | Update Kit on this iPhone |
| Other failure | Warning dot | The error the check returned |

- Pull to refresh all servers. Coming back to the app checks them too.
  Check them independently. An online row stays online while checking;
  other rows show **Connecting…** until the check finishes. A missing
  token goes straight to **Not paired**.
- “Tried” is the time of the failed check, not the last successful one.
  It starts at “just now”, then counts whole minutes, hours and days.
  A failed check doesn’t clear a previous count. For the sessions that
  stay visible while a server is down, see [Sessions](sessions.md).

### One server, pairing again and removal (iPhone 5)

- Tap a row to open the server under its saved name. The first group shows
  **Status**, **Address** and, when known, **Sessions**. While offline,
  use **Last known sessions** and mute the count. An online server says
  “Online” with its Kit version below the group. An unreachable
  one shows when it was tried and the same network or Tailscale advice as
  pairing. A version mismatch names both protocols and the side to update.
- **Check now** or pull to refresh checks just this server. **Pair again
  with a code** and **Pair again with a link** are available even while
  online. For a missing, expired or refused token the footer says “Run
  kit server pair on the server, then pair again.”
- Pairing again keeps **Server name** fixed. The link must have the same
  scheme, host and port as the saved address, ignoring case in the scheme
  and host. A different address says “This link is for …, not …” with both
  addresses, never the codes. For paste, show it below the link field;
  for a scan, show the mismatch with **Scan again** instead of **Pair**.
- A successful pairing replaces this phone’s token for that server, checks
  it and returns to its detail. A refused code leaves the saved server
  and its existing token alone. A late answer for a removed server mustn’t
  bring it back or save a token for it.
- Swipe a row for **Remove**, or tap **Remove server** in red in its own
  group in the detail. Both ask “Remove studio?” with **Cancel** and a
  red **Remove**. Say this iPhone forgets the server and token. Sessions,
  terminals and tasks keep running on the server. Explain how to revoke
  access there. If removal fails, keep the row and
  show the error with **Try again**. Never report successful credential
  deletion if Keychain cleanup failed.
- Removing a server takes its sessions out of the list, not off the server.
  Return to **Servers** if others remain. Removing the last one returns to
  **Pair with a Kit server**, without tabs.
