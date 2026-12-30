# Settings

The boards are in Vellum at `Kit/apple/flows/settings`
([export](../../../design/apple/flows/settings.json)). Appearance and
workspace preferences belong to this app on this device. Apply changes
immediately and keep them across launches. Changing sessions, switching
servers or going offline doesn't change them.

## Mac navigation

- **Kit → Settings…** (⌘,) opens or focuses one window. Start on Appearance
  the first time, then remember the last section. If the saved section no
  longer exists, return to Appearance.
- Share `SettingsSidebar` with [Servers](servers.md). In order: Appearance,
  Workspace, Servers, Models, Providers, Updates. Keep the selected capsule
  and sidebar in view as the right side scrolls. Use the same selection for
  pointer and keyboard navigation. VoiceOver announces the selected section.
- A direct request takes precedence over the remembered section. For
  example, **Add Server…** selects Servers and opens its dialog. Closing it
  returns to Servers. Keep the window behind a modal out of the focus order.
- Models and Providers act on the selected server. Keep its name visible
  and carry the selection between those sections. Changing the target in
  Settings doesn't switch the session in another window.

## Appearance (01)

- **System** follows macOS, including changes while Kit is running. **Light**
  and **Dark** pin the mode. Mark the active theme with text. Changing modes
  doesn't overwrite either theme assignment.
- Each picker offers Kit dark, Kit light and installed themes. Default to
  Kit light for Light and Kit dark for Dark. Allow either theme in either
  slot. Render the same `SettingsPreview` in both, with the actual palette
  and type choices. Stack previews if two won't fit.
- Choosing a theme for the inactive mode changes its preview, not the
  window. Choosing for the active mode updates all windows. The
  [palette](palette.md) previews highlights temporarily. Cancel restores
  the saved choice; committing changes only the active mode.
- Refresh installed themes on open. List only available themes. If a
  saved theme can't load, show the built-in fallback as the selection
  and use it for the preview and active appearance. Don't show a warning
  or a disabled entry for the missing theme.
- **Window glass** and **Tint with theme** default on where supported.
  Tint covers the glass with the theme color at 50%. Without tint, use
  system glass. Keep tiles and settings content opaque. With glass off
  or Reduce Transparency on, use an opaque frame and disable tint without
  clearing it. Explain the system override next to Window glass. Hide both
  controls before macOS 26. See [ADR 0064](../../adrs/0064-draw-the-macos-window-frame-on-liquid-glass.md).
- **Typography:** Interface defaults to System at 13 pt (10–20). Code and
  technical text defaults to bundled JetBrains Mono at 12 pt (9–22).
  Offer installed families for the interface, fixed-pitch families and
  System monospace for code. Fall back to the matching system face if a
  font is missing. Step one point at a time, stopping at the bounds.
  **Restore Defaults** resets both fonts and sizes, not themes or glass.
- At larger sizes let rows grow or move controls below their labels.
  Keep the focused control visible as the form reflows. Give each size
  control the font role, current value and unit as its accessible name
  and value.

## Workspace (02)

- **Focus follows the pointer** starts on. Moving into a tile focuses it.
  With it off, click to focus. Keyboard focus commands work either way.
- **Full-width transcript** starts off. It shares one preference with
  **View → Full-Width Transcript**. On, the main conversation, participant
  conversations and Markdown file previews use the available width. Off,
  center the reading column up to 780 pt. Keep the current text in view
  on reflow. The composer, queue and interaction dock keep their own width.
- **Diff layout** starts at **Unified**. **Side by side** uses two columns
  where they fit. A narrow pane temporarily uses Unified without changing
  the preference. **Wrap diff lines** starts off. When on, wrap long lines
  in either layout instead of scrolling sideways. Apply both choices to
  open Diff panes without losing the current file or review comments.

## Updates (03)

Show the installed **Kit for Mac** version here. Keep the local **Kit
Server** version and restart action in [Servers](servers.md). Checking can
look for both updates; installing or restarting one doesn't install or
restart the other. See [ADR 0078](../../adrs/0078-update-kit-for-mac-with-sparkle.md)
and [ADR 0079](../../adrs/0079-update-kit-server-independently-of-kit-for-mac.md).

- **Check Now** supplements automatic checks every two hours. **Update…**
  opens the available app update. While downloading, replace the action
  with the target version and progress, omitting unknown percentages.
- When ready, offer **Relaunch to Update**. Otherwise install on quit.
  Closing Settings is not quitting. On failure keep the reason in the
  version row and offer **Retry**.
- **Get beta updates** covers both the Mac app and the local server.
  Refresh update eligibility when it changes. Turning it off doesn't
  downgrade either installation.
- Development builds explain why checks are unavailable. Omit the
  update action and disable the beta switch.

## iPhone appearance (04)

- Open **Settings** from the root tab bar beside Sessions and Servers.
  Keep the tab bar visible. Changing tabs preserves the session draft and
  reading position.
- Offer **System**, **Light** and **Dark**. Default to System and follow
  iOS appearance changes while the app is open. Light and Dark override
  iOS for Kit on this iPhone only. Update the whole app immediately.
- Below the mode control, show **Light theme** and **Dark theme** with
  their current choices. Show the server name beneath a custom theme's
  name. Default to Kit light and Kit dark respectively.
- Show the active theme in the shared `SettingsPreview` below the rows. Follow
  Dynamic Type for text and code. Let the sample wrap and the page scroll
  at larger sizes. VoiceOver reads the selected mode and identifies the
  sample as a preview, not a live conversation.
- Keep Settings focused on appearance, as in the [iPhone exploration](../../../design/explorations/iphone-settings.json).
  The [composer](composer.md) uses **+** for attachments and commands,
  replacing the shipped Send Button preference.

## iPhone server themes (05)

- Tap **Light theme** or **Dark theme** to open a pop-up menu anchored
  to the row's value. Use up/down chevrons. Keep Settings in place and
  let long menus scroll with the checked item initially visible.
- List **Kit light** and
  **Kit dark** first, then group compatible themes by paired server. Omit
  empty groups. Identify each theme by server identity and theme ID, not
  display name. VoiceOver reads the source, name and checked state.
- Tap a theme to save and dismiss. Tap outside to dismiss unchanged.
  Return focus to the row. Update Kit immediately for the active mode.
  For the other mode,
  update its row now and apply it when that mode becomes active. Switching
  sessions or servers never switches themes.
- Keep built-ins available while loading. Refresh each server independently
  on open and reconnect. Use a skeleton for a slow first fetch. Keep the
  last validated list and colors available offline, including across
  launches. Label cached groups **Offline** when disconnected. A failed
  refresh isn't an empty list.
- When a successful refresh confirms a theme is gone or incompatible,
  or its server is unpaired, remove that choice and use the built-in for
  each affected mode. Show the fallback in the row, checkmark and preview,
  without a warning. Never substitute another server's same-named theme.
  On unpair, discard that server's cache and ignore late responses.

**Server requirement.** The existing server settings API doesn't expose
[theme files](../../features/themes.md). This design requires read-only
access to a paired server's compatible theme names, IDs and color definitions
without opening a session. Validate the supported color roles and use Kit's
fallbacks for omitted values. Servers without this capability contribute no
themes. The phone doesn't write settings or theme files to the server.

## Mac models (06)

Models and Providers share `SettingsTarget` in the fixed header. Show the
server name even with one server. With several, use a pop-up menu and
distinguish duplicate names by address. Bind requests to the selected
server's identity. Disable switching during a save or sign-in. On a switch,
clear the previous form and drafts, load the new target and ignore late
responses. If the target disappears, ask for another rather than sending
anything to a fallback.

- **Default model** applies to new sessions without an explicit model.
  Show the model name directly. Without an override, show the model the
  server would use now, or **No model available** if it has none. Offer
  **Clear Override** in the menu only when an override is set. Existing
  sessions keep their model.
- **Compaction model** summarizes context. **Session’s own model** clears
  the override. Existing sessions pick up a change on Reload.
- Both menus pair model names with providers. Save exact `provider/model`
  IDs. Keep a saved ID visible when absent from the catalog. If the catalog
  fails, keep saved settings editable, including the clear choices and
  manual context limits. **Reload Models** refreshes only the catalog.
- **Prompt cache** requests Short or Long retention. Long requests at least
  an hour; the provider determines the actual lifetime.
- **Claude Code commands** makes project `.claude/commands` available as
  prompt commands after Reload. **Code mode** lets models call multiple
  MCP tools in one script. An absent code mode preference means on.

## Mac context limits (07)

- **Add Model** opens an inline editor above the saved overrides. Choose
  a model without an override to fill its exact ID and suggested limit,
  or type the ID. Omit the picker without a catalog. Place **Model identifier**
  and **Context limit** side by side with labels above. Give the identifier
  the remaining width. Stack the fields if they won't fit. **Cancel** or
  Escape discards the draft. Close on **Add** only after a successful save.
- Use a number field for new and saved limits. Enforce a minimum of 1 and
  a maximum of 100,000,000 whole tokens for typing and paste. Allow an
  empty field while editing. Disable Add while empty; leaving an empty
  saved field restores its confirmed value.
- Require a unique `provider/model`. Disable Add and explain an invalid
  or duplicate ID beside the identifier field. At 256 overrides, disable
  Add Model until one is removed.
- Show saved limits in server order with the exact ID below the name.
  Return or leaving a field saves a valid change. Escape restores the
  confirmed value. The × removes only that override, restoring the model's
  own limit. Name the model in its tooltip and VoiceOver label. Send zero
  only for removal. See the [settings contract](../../../api/contract/settings.go).

## Mac providers (08)

- List providers in server order. **Sign In** and **Sign Out** convey the
  status without a separate label. Show **Connected** only on environment
  rows without a button. It means the server has a credential, not that a
  request succeeded. VoiceOver announces provider, status and source
  together. Refresh on opening the list, returning to the app and
  after credential changes. A failed fetch offers **Retry**, not a list of
  disconnected providers.
- If the server offers several methods, **Sign In** opens a `MacMenu`
  anchored to the button. Keep the provider list in place. Escape or a
  click outside dismisses the menu and returns focus to the button without
  starting a login. Choosing a method opens its sign-in step. With one
  method, skip the menu. Anthropic's **Claude Pro or Max** and **API Key**
  are alternatives for one credential, not separate connections.
- **Sign Out** removes a stored credential for all sessions on that server.
  Disable repeat actions while pending. On failure keep the last confirmed
  status and show the reason beside the provider. Refresh before retrying.
  Environment credentials take precedence. Label their source and omit
  sign-in, replacement and sign-out actions.

## Mac sign-in (09)

Use the same [provider login](../../features/provider-login.md) steps as
first run. Keep the server visible. Focus the first action or input and
return focus to the initiating provider when the list returns.

- **Device code:** Show the selectable code, **Copy**, verification address
  and **Open**. Acknowledge with **Copied** in place. Wait for the server
  and show remaining time when known. Announce expiry, not every tick.
- **Browser:** Open the default browser. **Reopen** uses the same login.
  Listen on loopback only during this step. Accept one matching redirect
  for the current login. Keep manual code or final address submission
  available, including when the listener can't start. Disable Submit while
  empty or pending. Never submit both paths for the same attempt.
- **API key:** Start with an empty secure field. Disable **Save Key** for
  blank input. Send once per submission to the selected server and clear
  the field. Never read back a saved key, persist drafts or include secrets
  or authorization URLs in diagnostics or errors.
- **Cancel**, Escape or leaving the flow stops listening and waiting,
  clears transient input and cancels a pending login on its original
  server. Ignore stale callbacks. Closing a step doesn't undo a completed
  credential change.

## Mac recovery (10)

- On expiry or login failure remove stale instructions. **Try Again**
  starts a fresh attempt for the same server, provider and method.
- Once connected, refresh providers, models and the saved default. Keep a
  working default; otherwise suggest a model from the connected provider
  when available. **Done** saves a changed default. If the default couldn't
  be read, never write a suggestion without an explicit choice. Omit the
  picker if no models are available. **Skip** returns without writing.
  If saving fails, **Retry Save** retries only the default, not sign-in.
- Save one field or override at a time. Send only that change. On failure,
  show the reason beside the field and reread confirmed settings before
  another write. Keep an unsaved Add Model draft separate from saved rows.
- If settings can't be read, replace the form with the reason and **Reload
  Settings**. A settings HTTP 409 means the server's `settings.json` needs
  repair. Refer to its log and reload after repair. Don't offer to overwrite
  the file or treat this as a concurrent edit.
