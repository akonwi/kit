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
