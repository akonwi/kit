# Command palette: Mac and iPhone

Find a session command, run it or choose a value without losing the draft.
On Mac the palette takes keyboard focus over the workspace. On iPhone the
[composer](composer.md) lends its field to search above the keyboard.
The six boards in `Kit/apple/flows/palette` use the Composer page's Mica
components. See the [Vellum export](../../../design/apple/flows/palette.json).

## Search and availability

- Search the active session's built-ins, prompts and plugin commands.
  Show the command name, what it does and, where applicable, the argument
  hint and source. Use the prompt's location (e.g. project or user) or the
  plugin's name. Distinguish rows by identity, not display name.
- Use the same `CmdRow` for built-ins, prompts and plugins. Start with the
  name. No command needs an icon or reserves space for one. Provider marks
  belong to model choices, not commands.
- Use `CommandSearch` in `KitShared`. Match case-insensitively, rewarding
  exact matches, prefixes, word boundaries and consecutive letters. Give
  names more weight than aliases and aliases more than descriptions.
  Break ties in catalog order.
- Omit actions the session doesn't offer. Keep temporarily unavailable
  commands searchable. Dim the row, keep the reason legible and announce
  it with the command to VoiceOver.
  Check availability again on activation. If the command disappeared,
  refresh the list rather than running another row in its place.
- Keep the query separate from the message. Dismissal restores the text,
  selection, attachments, comments and any previously picked command.
  Never apply a late result to a different session.

## Mac search (01)

- Open with ⌘P, **+ → Commands** or `/` in an empty composer. Center the
  card horizontally, its top about a quarter of the way down the
  window. Keep the workspace undimmed but route keys to the palette.
  For both clients use the [glass standard](../../../.agents/skills/design/SKILL.md#glass-surfaces).
- Align the command name, argument hint, description and right-aligned
  source in separate columns. Use 12-point monospace for names and hints,
  13-point text for descriptions and 11-point monospace for sources. Measure
  the name and hint columns across the whole catalog so filtering never
  shifts them. Leave missing hints blank. Highlight the entire 28-point row.
- With an empty query, list commands alphabetically. A built-in takes
  precedence over a prompt of the same name. Ignore one leading slash.
  Filter on the command word only. Start on the first enabled match, or
  the first row if none can run.
- ↑ and ↓ move the highlight and scroll it into view. Hover doesn't move
  keyboard selection. Click a row or press Return to choose. Tab completes
  the highlighted name and adds a space. Keep the selected source even if
  another row has the same name.
- Keep the field and **Tab complete** hint outside the scrolling rows.
  Hide the hint when there's nothing to complete. Keep the card's height
  and center **No commands match “…”** in the results area with the query.
- Escape or a click outside closes the palette, including from a choice
  list. Return focus to the previous editor unless the action opened a
  different surface. Back inside a form returns to the command list.

## Mac arguments and refusals (02)

- The first space ends the command word. In `review apps/apple`, editing
  `apps/apple` doesn't change the results or selection. Pass everything
  after that one separator literally to prompts and plugins, including
  extra spaces. Return runs the selected command.
- Reject NUL and input over 128 KiB for prompts or 64 KiB for plugins,
  measured in UTF-8. Show the error in a dismissible `MacToast` below the
  palette. Keep the field focused and the input intact. Clear the toast on
  edit or dismissal. Choosing an unavailable command instead briefly
  emphasizes its inline reason, such as **idle only**.
- A palette prompt runs independently of the composer. It carries no draft
  attachments or comments and joins the follow-up queue during a turn.
- `cd`, `name` and `fork` open their forms. With a nonblank argument,
  submit its trimmed value immediately. Show progress there. On failure
  keep the entered value and the reason together for correction and retry.
  `cd` acts on the session's server, not this Mac.
- Use the same destinations and confirmations as the corresponding menus:
  [sessions](sessions.md), [files](files.md), [browser](browser.md),
  [terminal](shell.md) and [workspace](workspace.md). For example,
  `browser [url]` opens a tab; `delete` still requires confirmation.

## Mac choices (03)

Start each picker with `PickerHeading`: its title and a short description
of what the choice affects. If the choice is locked, show the reason in
place of the description. Put search directly below the heading, then the
options. Keep the heading and search visible as the options scroll.

Use the whole search string, including spaces. Reveal the current value on
open. A checkmark identifies the saved value independently of the highlight.
Return or a click commits the highlighted or clicked row and closes the list.

- **Model** and **Thinking** open the same lists as the two parts of the
  composer pill. Both apps follow the choice rules below.
- **Theme** lists Kit dark, Kit light and installed themes, read on open.
  Moving the highlight previews the theme across the app. Choosing saves
  it for the current appearance only. Dismissing restores the saved theme.
- **Tabs** searches open tabs by title. Use the path, directory or browser
  address without credentials to distinguish similar titles. Focus the
  existing tab in its own tile, even if another tab has the same title.

## iPhone commands (04)

- Tap **+ → Commands** or the command mark on a picked command. Typing
  `/name` in a message doesn't open search. Sending it invokes the
  [prompt](../../features/prompt-commands.md) with the words that follow.
- The command mark leads the search field. Replace mic and Send with a
  separate **×** to close. Grow the list upward to at most 308 points.
  Keep the field above the keyboard. Shorten and scroll the list before
  sacrificing the field.
  Command rows are 44 points tall at the default text size, with 3 points
  of vertical padding per edge. Let rows grow for larger text.
- In narrow layouts, stack the description and argument hint under the
  monospaced name. Keep the source or current value at the trailing edge.
- Show up to three **Recent** commands still in the catalog. List the rest
  under **Session**, **Prompts** and **Plugins**, skipping empty sections.
  Typing produces one ranked list. Return chooses the first enabled command;
  if none can run it does nothing. Record a choice, not a search or dismissal.
- Under **Session**, `debug` opens [session details](details.md) and
  `mcp` opens the [MCP server list](details.md#mcp-servers-mac-0304-iphone-05).
- A built-in performs its action or opens its destination. A plugin without
  arguments runs immediately. A prompt or plugin that takes arguments waits
  for Send. Restore the draft words for editing and show the command chip,
  description and argument hint in the card above the field. Tap the chip
  to remove the command without erasing the words.

## Model and Thinking (03, 05)

- On iPhone open a searchable page in the same panel. Keep the keyboard up.
  **‹** returns to commands; **×** ends search. Tap a choice to apply it.
  Neither opening nor filtering the list changes the saved value.
- Refresh the session's models on open. Search names, IDs and providers.
  Show the provider mark, name and context size even on the checked row.
  Use the [composer's provider marks](composer.md#model-commands-and-shell-mac-2).
- If a turn starts with Model open, dim the choices and show **Model can
  change when the turn ends**. Keep the current value readable. Thinking
  can still change mid-turn. List only the current model's supported levels;
  omit the iPhone Thinking command for a model without levels.

## Empty results and recovery (06)

- For a completed search with no matches, say **No commands match**,
  **No models match** or **No levels match** on iPhone. Keep the query
  editable. Clearing it restores the full list and any current checkmark.
- On either platform, reserve rows with skeletons during a slow first model
  load. Skip them for instant results. Keep existing rows during refresh.
- If loading fails, show the reason and **Try Again** in the list. Retry
  for this session with the same query. A reply after dismissal must not
  reopen the list or change the model.
