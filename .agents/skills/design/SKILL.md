---
name: design
description: Kit's UI design language and visual standards. Use when building or modifying any UI component, view, screen, overlay, or workspace pane. Covers themes, surface hierarchy, workspace layout, interaction, and component conventions.
---

# Kit Design Language

Kit's UI is **utilitarian, pleasant, and intuitive**. It should communicate state and available actions clearly without drawing attention to decoration. Every visual choice should improve comprehension, navigation, or feedback.

The native TUI in `apps/cli` implements this semantic language in Ard with Cooper; the macOS and iOS apps implement it in SwiftUI.

## Root Shell Boundary

The v2 TUI is **viewport-native**. The terminal viewport is the application's
outer boundary; the root shell must not draw a complete enclosing border.

- Render global header, content, composer, and status regions edge to edge.
- Use full-width horizontal separators where adjacent regions need structure.
- Do not spend the first/last terminal columns or rows on decorative outer
  `│`, corner, top, or bottom border cells.
- Paint the full viewport background so edge-to-edge presentation looks
  intentional when the Kit theme differs from the terminal background.
- Dialogs, focused controls, and local semantic regions may still be framed.
  Viewport-native applies only to the root application boundary.
- Center root empty/auth content within the measured content region, not the
  raw viewport, so optional workspace regions do not offset it.
- Keep the root boundary decision in the shell wrapper. Child screens and
  panes must not recreate a full-screen frame.

This lets Kit inhabit a terminal or multiplexer pane without drawing a second
box inside its existing boundary, preserves two columns and rows, and reduces
border junction and resize artifacts.

## Root Shell Chrome

Preserve the established shell information layout while removing only the
outer frame:

- The top-left header owns the attached session name.
- The top-right header owns model and thinking settings, context usage, and
  conditional global contributions such as update or new-release indicators.
- Present context usage as a bare percentage inside the model-information
  cluster, such as `41%`; do not draw the main-branch colored progress bar.
- Do not add an elapsed-turn timer to the header.
- The bottom-left footer owns ephemeral modes and intermediate states, such as
  queued follow-ups, bash composer mode, or active connection recovery.
- The bottom-right footer owns the current working directory and Git/VCS
  information. When width is tight, shorten the cwd before a complete VCS
  suffix or linked PR label; keep plugin overflow labeled where it fits.
- Workspace hints remain inside the workspace pane that owns them; do not move
  them into global header metadata.
- Global chrome describes only the attached session. Subagent status remains in
  Agent activity, notifications, the modal subagent picker, and explicitly
  opened conversation tabs.
- Width-aware contribution packing may hide lower-priority items, but it must
  preserve these ownership roles and use labeled overflow.

Show context percentage when session context exists and the value is available;
omit an empty-session `0%` or unavailable value. Use `progressNormal`,
`progressWarning`, and `progressCritical` on the percentage text at the existing
thresholds. The header separator remains structural and does not visualize
context progress.

### Footer state versus toast feedback

- **Footer state** reflects a current, ephemeral mode or intermediate state. It
  clears when that condition ends; it is not a history of completed actions.
  Do not use the global footer for operation progress already communicated by
  its initiating surface or transcript.
- **Persistent toasts** communicate errors and warnings that need acknowledgement.
  Keep them visible until dismissed; an intermediate footer state must not turn
  into a persistent error message in place. For example, a final transcript
  synchronization failure clears its syncing footer state and opens a persistent
  error toast.
- **Dismissable, nonpersistent toasts** communicate informative outcomes or
  one-off feedback. They may expire but remain manually dismissable while shown.
  Do not leave confirmation text in the footer after the operation has ended.
- Put feedback in a local surface when it has a clear owner (such as attachment
  upload state beside its composer attachment), rather than using global chrome.

### What warrants a toast

A toast is for a point-in-time outcome with no better home in view: a failure,
an outcome the user can act on, a background event, or the result of an
explicit request that would otherwise be invisible. Before adding one, check
for a better owner:

- **Ongoing states** (a running plugin command, compaction, retry countdowns)
  belong in the activity/pending slot above the composer, not a persistent
  toast.
- **Errors tied to a control or input** belong beside it: invalid palette
  arguments are reported under the palette's search field, which stays open;
  shell-command failures appear in the composer's activity slot with Retry.
- **Turn outcomes** belong in the transcript: a turn that fails, stops, or is
  interrupted closes with a row carrying the server's reason.
- **Pane-owned events** stay in that pane, such as a browser tab's blocked
  download strip.
- **Routine successes the UI already shows** get nothing; a completed
  compaction is its transcript marker.

Toasts that remain follow these rules: errors always persist until
acknowledged, with a recovery action where one exists; warnings show for
about 8 s unless they need acknowledgement; informative toasts show for about
5 s. A repeat of a showing toast joins it with a `×N` count and restarts its
lifetime instead of stacking, unless each carries an action for its own
target. Group related warnings into one toast with an
action that opens their owning surface. The native macOS app also speaks new
toasts to VoiceOver. In the macOS command palette, activating an unavailable
row flashes the row's inline reason instead of raising a toast.

## Theme System

Kit does not have a fixed application palette. The system theme is derived at runtime from the terminal's foreground, background, cursor, and ANSI colors. User themes may override semantic tokens from `~/.kit/themes/`.

The relevant sources are:

- `internal/theme` — user-theme definitions and their semantic token names
- `apps/cli/tui/theme.ard` — the terminal client's `Theme`, the terminal-derived system theme, and token resolution

### Semantic token roles

Use semantic tokens rather than assuming a literal color:

| Role | Common tokens |
|---|---|
| Base surfaces | `bg`, `bgSurface`, `bgMuted`, `bgAccent`, `bgTransparent` |
| Borders | `borderDefault`, `borderFocused`, `borderAccent` |
| Text hierarchy | `textPrimary`, `textSecondary`, `textMuted`, `textPlaceholder` |
| Status | `toolText`, `errorText`, `warningText`, `metaText` |
| Feature identity | `reviewText`, `subagentText`, `attachmentText`, `debugLabel` |
| Pickers | `pickerBg`, `pickerFocusedBg`, `pickerFocusedText`, `pickerItemText` |
| Progress | `progressNormal`, `progressWarning`, `progressCritical` |
| Diffs | the `diffAdded*`, `diffRemoved*`, and `diffCursor*` families |

### Rules

- Read colors from the reactive `theme` store inside JSX. Do not hardcode resolved color values in components.
- Name new tokens by semantic purpose, not hue.
- Reuse an existing token when its role fits. Add a token only for a genuinely distinct semantic role.
- Add new tokens to `ThemeTokens` and provide a system-theme value in `buildSystemTheme`; account for both dark and light terminal backgrounds.
- Use `syntaxStyle()` for syntax-highlighted code.
- Every `scrollbox` should use `style={scrollbarStyle()}` unless it deliberately has no visible scrollbar.
- Header context usage uses `progressNormal` below 80%, `progressWarning` from 80% through 90%, and `progressCritical` above 90%.

## Glass surfaces

[ADR 0105](../../../docs/adrs/0105-choose-glass-by-surface.md) · Vellum `Kit/apple/glass`

**Does anything actually pass behind the control?** Check the layout. A gap
or opaque band stays solid. Switch to Panel only if content scrolls under it.

| Surface | Treatment |
| --- | --- |
| Mac sidebar, top tabs, toolbar groups, gutters, Settings list | Share one **Frame**. |
| Selected-text, diagram and browser comments; palette, custom menus, toasts, Latest | Floating Mac **Panel**. |
| Mac composer, queue, approval dock, line comment in a gap | Solid **Panel fallback**. |
| Section chooser | Plain in a solid header. Panel only as a floating transcript pill. |
| iPhone composer, queue, find, recording and other floating controls | **Native** over scrolling content. |
| System menus, toolbars, alerts, sheets | Leave to the OS. Keep Kit dialog and sheet bodies opaque. |
| Tiles, cards, code, saved comments, Settings detail | Opaque. |
| Terminal client | Semantic cell fills and separators, no imitation glass. |
| Website, HTML previews and sign-in pages | Solid. Don’t restyle sites opened in Kit. |

On macOS 26+, paint colour **over** regular glass in the same shape. Don’t
use `.tint` (it greys the theme) or fade the text. No added stroke or shadow.

- **Frame:** rectangular `WindowBackdrop(color:)`, `theme.frame` at **50%**
  (`theme.raised` in Settings) to keep the desktop visible.
- **Panel:** `theme.surface` in light, `theme.raised` in dark at **70%** to
  quiet moving detail. Continuous 16 pt corners; capsule for a single row of
  buttons, circle for one icon. Keep only the popover window’s own shadow.
- **Panel fallback:** same shape and colour at **100%**, no material,
  one 0.5 pt `border` edge.
- **Native:** regular glass, no overlay, extra edge or shadow. Use the
  component’s shape. Only standalone buttons get interactive glass.

**Mac fills, glass or solid:** use `theme.text` behind controls, not opaque
grey or another layer of glass. Keep labels full strength and primary actions
solid. Use spacing instead of an inner frame.

- Secondary button, rest → hover → press: **8 → 12 → 16% light**,
  **12 → 18 → 24% dark**. Change only the fill. Press takes precedence.
- Selection (sidebar, top session tab, current breadcrumb) and active custom
  menu or palette highlight: **12% light / 18% dark**. Keep saved checkmarks.
- Row or tab hover: **4% in both**. Selection replaces hover; never stack fills.
- Plain controls: clear at rest, **4%** on hover, **8% light / 12% dark**
  on press. No decorative outline. Keep keyboard focus visible.

If a custom popup overlaps glass, make it solid. Keep `glassEffect` inside
shared helpers: `WindowBackdrop` for Frame, `glassPanel` for Panel and
`conversationGlass(in:)` on iPhone. If the helper doesn’t exist or isn’t
reachable yet, add or expose it instead of writing the effect in a feature.

**Window glass** and **Tint with theme** default on. Tint off removes only
Frame’s overlay. Window glass off or macOS 15 makes both Mac surfaces solid;
hide both settings on macOS 15. Disable Tint whenever Frame is opaque
without clearing the preference.
Reduce Transparency or Increase Contrast makes custom glass solid on both
clients. For Increase Contrast use a 1 pt `strongBorder` on panels and
strengthen focus. Reduce Motion skips custom transitions.

Check native light, dark and custom themes over scrolling code, saturated
charts, white and black pages and busy desktops. Require **4.5:1** for Panel
and solid text (including muted labels and placeholders), **3:1** for icons
and focus. Strengthen ink or use solid if needed. **Frame exception:** muted
text can miss 4.5:1 even at 50%. Offer Window glass off, Reduce Transparency
or Increase Contrast.

## Surface Taxonomy

Choose a surface by interaction scope and presentation, not by its component name. A picker may be transient or modal depending on what it searches and how much context it owns.

### Transient overlay

Examples: `InlinePicker`, compact overflow pickers, toast notifications.

- Floats over existing content without replacing its context
- No modal backdrop
- Low visual weight and short-lived interaction
- Transient pickers commonly use `pickerBg` and avoid extra framing when placement already establishes the boundary
- Toasts are the exception: use `theme.bg` with a semantic variant-colored border and matching status icon/text

### Dialog

Examples: settings, login, session exploration, command palette, workspace file finder.

- Centered above the current screen without dimming or recoloring the background
  unless it is a picker-style dialog
- Picker-style dialogs such as the command palette and session explorer share a
  top-quarter anchor and a 20-row minimum height, clamped to the viewport
- Uses a trapped focus scope so the undimmed background does not remain keyboard-active
- Uses `Dialog.Root` when its structure fits
- Content box has a `borderDefault` outer border and uses the surrounding `bg` background; do not tint the whole dialog when an undimmed shell remains visible behind it
- Width and height are bounded for the terminal rather than tied to one assumed viewport
- Header, tabs, and footer use `flexShrink={0}` so the body owns compression and scrolling
- Picker-style dialog footers stay fixed at the bottom behind a full-width top
  divider; use the shared picker dialog structure rather than feature-local chrome
- Header metadata must add useful task context. Omit obvious counts such as `1 option`; they are noise when the list itself communicates its size.
- Avoid nested borders unless an inner border conveys a distinct interactive state

OpenTUI paints border cells with the box background, which can create an inset appearance on filled surfaces. Keep dialog and border-cell backgrounds continuous; do not add decorative inner borders to compensate.

Palette pickers use `palette::new_picker`; inline pickers use `tui/inline_picker.ard`. Do not fork picker interaction and selection styling.

### Interaction dock

Examples: model- or plugin-invoked confirmation, short input, selection, and guided questions.

- On macOS and in the TUI, the dock sits above the composer without a backdrop and does not capture its focus. On iPhone, the request opens in a native bottom sheet with pinned actions. Swiping it down leaves a pending pill and returns to the unchanged composer.
- Keeps its existing frame, theme, headings, and actions. Keep the transcript visible and scrollable where room permits; bound and scroll the dock before crowding out the composer.
- On macOS and in the TUI, enter the dock by clicking or by cycling focus with Tab and Shift+Tab while a request is pending. F6 also works in the TUI. Enter and Escape act in the focused surface; Escape in the composer is not a request response.
- A real message sent from the composer declines only the shown request, atomically with admitting the message. A turn-owned request steers its running turn without promoting queued follow-ups; a standalone request uses normal start/queue behavior. A stale request is not retargeted. This never answers or approves anything.
- Opening, typing in, editing, or adding attachments to the composer does not settle a request. Empty Return does not implicitly promote the queue while a request is shown. Explicit dock actions and explicit Send Now keep their own behavior.
- Guided requests show a step trail in the header meta (`●` answered, `◉` current, `○` remaining) instead of "Question i of N".
- Uses `InteractionDock.Root`, `InteractionDock.Header`, `InteractionDock.Body`, and `InteractionDock.Footer`
- Shows the oldest pending request and identifies queue position when needed. Switching sessions or detaching never cancels a request.
- Public plugin `confirm`, `input`, and `select` primitives use this surface; arbitrary custom plugin UI remains a dialog

### Full-screen takeover

Examples: Pager and fatal-error presentation.

- Occupies the viewport without an outer border
- Prefer `ScreenLayout` for absolute takeover surfaces with header/content/footer slots
- Prefer `ScreenHeader` for structured screen headers
- Content owns scrolling; header and footer remain fixed
- This category does not include File, Diff, or other workspace tabs

Root application states may own their root layout directly when they are not overlays. Do not force the main shell into `ScreenLayout` merely for visual consistency.

### Workspace surface

Examples: files, diffs, scratchpad, activity, releases, MCP, diagrams, and explicitly opened subagent conversations.

A workspace surface is persistent layout, not an overlay tier. Agent and retained workspace panes are full-width peer tabs at every viewport size, with the composer fixed below them.

## Screen Layout Primitives

### `ScreenLayout`

Use `ScreenLayout` for full-screen takeover surfaces that follow the header/content/footer pattern:

```tsx
<ScreenLayout header={header} footer={footer}>
  <ScrollableContent />
</ScreenLayout>
```

Do not place a second full-height framed box inside it.

### `ScreenHeader`

`ScreenHeader` supports two variants:

- `framed` (default) — complete border for a top-level screen header
- `strip` — compact fixed-height row with only a bottom separator

Both support left/right content and an optional progress overlay. Keep right-side metadata concise and non-wrapping where possible.

```tsx
<ScreenHeader
  variant="strip"
  left={<text>Title</text>}
  right={<text>metadata</text>}
  progress={42}
  progressColor={theme.progressNormal}
/>
```

## Session Multiplexing and Subagent Oversight

The native architecture supports many concurrent sessions, but the TUI presents
one attached session at a time. Do not add global session strips, session rails,
cross-session running counts, or other ambient multiplexing chrome. Users who
want simultaneous session views compose Kit clients with terminal tabs, panes,
tmux, or another native terminal workflow.

- Keep session exploration and switching available on demand through the
  command palette and session explorer; it is not persistent shell
  navigation.
- Global chrome describes only the attached session and its active run.
- The daemon's multi-session capability should make attach/detach and terminal
  multiplexing safe without demanding permanent visual presence.
- Subagents belong to their owning session.
- A modal picker presents the session's roster and status; there is no retained
  Subagents roster tab.
- Selecting a conversation from the picker, Agent activity, a notification, or
  another explicit entry point creates or activates one retained workspace tab
  for that durable conversation.
- In the macOS app, a subagent conversation that starts while its session is
  attached opens a background tab at the end of the Agent tab's tile, once:
  it isn't selected, doesn't take focus, and doesn't end a zoom, and a tab the
  user closes stays closed for that conversation. Conversations already
  started when the session attaches open only when asked. A conversation that
  ends, wherever it was dismissed, closes its tab. Other clients don't create
  tabs for background subagent work, and no client reorders tabs or steals
  focus for it.
- Individual subagent tabs show that conversation's activity. Reopening the same
  conversation focuses the existing tab rather than duplicating it.

## Workspace Tabs and Panes

Native v2 workspace architecture is documented in
`docs/adrs/0018-retained-native-workspace-shell.md`.

### Registry contract

Pane descriptors are plain data in `WorkspacePane`. Each entry in `WORKSPACE_PANE_DEFINITIONS` owns:

- `identity` — stable deduplication identity
- `label` — tab title and disambiguation
- `closable` — close policy
- `available` — optional runtime availability
- `render` — retained pane body

Do not store JSX, components, or callbacks in pane descriptors. Identity reflects the resource: mutable files use workspace incarnation plus canonical path, review-pinned files use review target plus path, diffs use their authoritative logical working-tree/commit/branch target, and subagent tabs use durable conversation identity. Line, range, and hunk anchors are navigation input rather than identity. Do not create retained tabs for transcript-recorded diffs or arbitrary historical snapshots.

### Chrome ownership

- `WorkspacePaneHost` owns the full-width Agent/workspace tab strip, labeled overflow, modal pane picker, selection, and retention.
- Agent is permanently first and contains the existing transcript presentation unchanged; omit the strip while no secondary pane is open.
- The composer remains fixed and available beneath every selected tab of the client showing the whole session (single views have none; see below). `Tab` and `Shift+Tab` move focus between the selected Agent/workspace content and composer; only active modal layers trap those focus intents locally.
- Directory browsing uses the modal workspace file picker, not a retained Explorer tab. Opening a file creates or selects its File tab.
- Annotations render inline at their anchored lines or ranges and project immediately as synchronized structured chips above the fixed composer on every tab. Activating a chip reveals its resource and anchor. Review is a target-scoped workflow over annotations across File and Diff tabs, not a Review tab; target, changed-file, draft-summary, and submission flows use bounded modals.
- The subagent roster uses a modal status picker. Only explicitly opened durable conversations, and on macOS those started while the session is attached, become retained tabs.
- Pane bodies must not add another outer edge border.
- The tab owns the pane title.
- Use `WorkspacePanelLayout` for the shared optional-header/body/footer structure.
- Add `WorkspacePanelHeader` only when the pane has useful scope or live metadata beyond its tab label.
- In a context strip, place scope or identity on the left and live metrics/status on the right. A lone context value aligns left.
- `WorkspacePanelLayout` owns the footer's top separator. Its hint bar is borderless.

### Tab strip

- The active tab is visually distinct without adding a second framed container around its pane.
- Use `CHEVRON_LEFT` / `CHEVRON_RIGHT` for strip navigation and `TIMES` for closable tabs.
- Preserve tab order when revealing an active tab. Keep Agent and the selected tab visible where width permits and use a labeled count such as `⋯ 3 more` for overflow.
- The pane-list and overflow action opens the shared picker as a modal dialog; do not replace the selected content surface with an ad hoc list.
- Pane labels should stay concise. Disambiguate resource labels only when duplicates are present.

### Body and lifecycle

- The body uses `flexGrow={1}` and `overflow="hidden"`; put scrolling on the specific content region that needs it.
- Hidden pane bodies remain mounted when local editor, selection, or scroll state must survive tab switches.
- Gate keyboard layers, mouse interaction, focus, polling, and expensive watchers with the pane's `active` state where appropriate.
- Call `onFocusRequest` before a mouse action assumes keyboard ownership.
- Terminal resizing preserves the selected tab and retained state; width changes only label packing, overflow, wrapping, and feature-owned internal layout.

### Single views

A terminal client started with `kit --view` (or `kit attach … --view`) shows one workspace view
([ADR 0067](../../../docs/adrs/0067-place-workspace-views-in-rex-panes.md)).
Under Rex, unless `workspacePanes` is `tabs`, Kit opens every view this
way, in its own Rex pane. The multiplexer's pane then plays the tab's role.

- Keep the session header and footer, and put the view's pane directly
  beneath the header rule. There's no Agent tab, transcript, composer, dock,
  or annotation chips. The client showing the whole session owns those.
- A tab strip appears only when the view has opened a second view of its
  own, and it has no Agent entry.
- With nothing open, center the wordmark over a muted instruction that says
  how to close the view.
- A single view reports no terminal status and raises no session-level
  alerts.

### In-pane drawers

Use an in-pane drawer for navigation that belongs to one pane, such as a repository tree in a file viewer.

- Use `WorkspaceSidebarToggle` for the compact leading toggle rail.
- The toggle is visually borderless, horizontally centered, and must provide hover feedback.
- Start secondary navigation collapsed unless the feature specifically benefits from persistent visibility.
- Use a named, tested width threshold to choose split presentation versus full-width drawer presentation.
- Keep drawer focus and keybindings separate from the content body's focus.

## Headers, Footers, and Hints

### Binding-hint policy

Hint bars teach bindings a user cannot guess; they do not narrate universal
terminal primitives. Do not show hints for:

- Arrow keys for list/navigation movement.
- Enter for selecting, submitting, or confirming.
- Esc for dismissing a dialog or elevated context.

These are intuitive primitives shared by every terminal UI; showing them is
noise that crowds out the hint that matters. Reserve hint slots for bindings
that are custom or unique to the view, such as a composer shortcut, a picker
toggle, or paging and overflow keys. A view with no custom bindings shows no
hint bar at all (a status slot may still be present).

### `HintBar`

`HintBar` renders `key action · key action · ...` and is **bordered by default**.

- Use the default border when the hint bar is the outermost screen footer.
- Pass `borderless` inside dialogs, pickers, and `WorkspacePanelLayout`, where the parent already provides structure.

```tsx
<HintBar bindings={bindings} />
<HintBar borderless bindings={bindings} />
```

### `KeymapHintBar`

Prefer `KeymapHintBar` for registered commands. It reads active bindings from the keymap registry, so user customizations appear automatically.

```tsx
<KeymapHintBar borderless group="file-viewer" />
```

Use `prefixBindings` or `suffixBindings` for ad-hoc actions that are not keyboard commands, such as `Click comment`. Use plain `HintBar` only for small, intentionally non-rebindable binding sets.

## Spacing and Structure

- `paddingX={1}` is the standard horizontal breathing room.
- Prefer borders and separators for vertical structure; avoid routine `paddingY` around single-line rows.
- Use `gap` between flex children rather than accumulating child margins.
- Header and footer regions use `flexShrink={0}`; the main content region uses `flexGrow={1}` and owns overflow.
- Named semantic dimensions are allowed for minimum widths, dialog bounds, toggle rails, and responsive thresholds. Measure available space and avoid assumptions about a fixed terminal width.

## Transcript Layout

The native TUI transcript mirrors the macOS transcript's reading layout:

- Transcript rows keep at least `transcriptMinMargin` (2 cells) on each
  side and otherwise span the available width. Header, composer, and footer
  chrome stay edge to edge.
- Items within the column are separated by one blank row.
- User messages use the accent wash as a card: two cells of horizontal padding
  and half-block (`▄`/`▀`) top and bottom edges drawn in the wash color over
  the transcript background.
- When the latest message is scrolled entirely out of view, a compact
  `↓ Latest` shortcut floats at the transcript's bottom-right corner, one row
  above the composer separator. A tall final message keeps it hidden until the
  viewport scrolls past the message. Activating it re-pins follow and hides the
  shortcut. Retained subagent conversation tabs use the same shortcut.
- While a tall assistant message occupies the viewport, a one-row section strip
  is pinned to the top of the main transcript: the current heading title
  (leading non-heading content is Overview), `n / total`, then the previous and
  next arrows together. Clicking the title opens the section list over that
  title, dropping down through the section; choosing one, or the arrows, jumps
  there and unpins follow. Retained subagent conversation tabs use the same strip.
- Assistant prose and tool-group headers share the column's leading edge. Tool
  rows use the header's indicator column for their state icons, so tool titles
  align with the group label; interleaved thinking and prose indent to the same
  title column.
- A tool row is one line that never widens the column. Its chip leads and its
  result facts trail; when both don't fit, the chip keeps its width up to half
  the space between title and chevron, or more beside short facts, and each
  truncates what it can't show. Counts and codes stay whole; prose facts, such
  as an Ask row's answer, cut at the end and show in full in the row's well.

The macOS transcript keeps a 32 pt gutter on each side of its rows and, by
default, centres them in a 780 pt reading column. Settings › Workspace ›
Full-width transcript, mirrored by View › Full-Width Transcript, is a global
app preference that is off by default. Turning it on lifts the cap, so rows
fill the pane. Panes narrower than 844 pt look the same at either setting.

- **Follows the setting:** the reading strip, subagent conversation tabs, and
  Markdown file previews.
- **Ignores the setting:** the composer, queued tray, and interaction dock,
  which keep their centred 844 pt column.
- **Live change:** a change re-measures rows in place and keeps the reading
  position.
- **Sizing:** size transcript columns through `TranscriptLayout` and the
  `transcriptFullWidth` environment value, not literal widths.

## Component Conventions

### Borders and reusable surfaces

- Borders communicate structure or state, not decoration.
- Avoid more than two or three visible nested border layers.
- Default/inactive structure uses `borderDefault`.
- Focused or editing controls use `borderFocused` or `borderAccent` according to interaction strength.
- Reuse shared surfaces when two features should look identical. Review and full-file comments use `ReviewNoteBox`; do not recreate that box styling locally.

### Text hierarchy

1. `textPrimary` — labels, content, and active values
2. `textSecondary` — supporting text and descriptions
3. `textMuted` — metadata, inactive labels, and hints
4. `textPlaceholder` — placeholders and tertiary guidance

Do not describe these tokens by assumed light/dark colors; user and terminal themes may invert their resolved values.

### Markdown

- Parse native TUI Markdown into renderer-neutral semantic blocks; do not render HTML or prebuilt ANSI strings into the terminal.
- Keep fenced code as explicit language/source blocks so syntax tokenization can be added independently of Markdown parsing and mapped into reactive theme styles.
- Cache parsed documents by stable content identity. Rebuild width- and theme-dependent widgets rather than caching painted output.
- Render headings through weight and semantic emphasis rather than literal heading markers. Use hanging indents for wrapped list items and a quiet left border for block quotes.
- Render labeled Markdown links using their label only, without appending the raw destination. Bare URLs remain visible as URLs; empty link labels fall back to the destination. Retain the full destination in OSC 8 metadata and activation behavior only for validated `http`, `https`, and `mailto` targets.
- The Apple clients link bare `http` and `https` addresses in prose as GitHub does (the GFM autolink extension), never in code spans or fences, so they behave as labeled links do.
- In the macOS app, right-clicking or Control-clicking a link in rendered Markdown shows the link's own items: a web link offers Open Link (in Kit's browser, as a click does), Open in Default Browser, and Copy Link; a file link Open File and Copy Path (plain), with Copy Path and Line and a dimmed first item naming the file and lines (`server.go#L42-L50`) for a link to lines, then Reveal in Finder, Open in Default App, and Open With (the default app, the others by name, then Other…), as a file tab's menu offers them, dimmed with the reason when the server isn't on this Mac; a session mention Open Session and Copy ID. When the link's text has a selection, the system's items for it follow, without the system's own link items; otherwise a transcript message's Copy Message items follow. ⌘-clicking a web link opens the default browser, and a file link opens the file in its default app when the session's server is on this Mac (in Kit otherwise). A hovered file link's tooltip is its path as linked, with its lines.
- A link to a file's lines (`path#L42-L50` in the target) opens or reuses the file's tab and centres the lines. Code selects them, in the editor's accent selection, until the next click; rendered Markdown tints the blocks showing them with the accent at 12% and the comment bar in their margin until the next click in the tab.
- Fenced code uses a subtle surface, preserves selectable source order, expands tabs consistently, and wraps rather than silently clipping in transcript-width layouts. The macOS app's code cards wrap by default, in the transcript and in Markdown previews: a wrapped line continues two columns past its own indentation (at most half the card's width in), a token longer than a line breaks where the line ends, and Copy, selection, and find keep the source as written. A fence holding box-drawing characters (U+2500–U+257F), as tree output and ASCII diagrams do, starts unwrapped and scrolls sideways. A Wrap toggle before Copy turns wrapping off or on for that card alone, kept while its transcript or preview is open and never saved: on, it keeps the hover fill with its icon and word in the text colour; off, it's muted, and hovering it fills it without brightening it. Identical fences in one message keep separate choices. A Mermaid diagram's or figure's source, shown because it couldn't be drawn, has no toggle.
- ```` ```diff ```` and ```` ```patch ```` fences use the rows tool output gives a unified diff: muted hunks, changed lines on the diff fills, and the marker in its own lane. The terminal wraps long lines under their text and keeps file header lines as written, in bold; the macOS app names each file once by its new path and wraps by default, with the code cards' Wrap toggle to scroll sideways instead, as it always wraps a unified diff in tool output and an edit's changed lines, which have no header: a wrapped line continues two columns past its own indentation, on its line's fill, with the marker on its first row only, and hunk and file name lines wrap too. The Diff tab keeps its own wrap setting. Lines before any file header are changes, and rows draw while the fence streams.
- Stream the latest thinking line as muted Markdown in the fixed one-row pending slot. Keep full thinking as Markdown evidence when a tool-backed Activity source exists, but do not create a transcript drawer for thinking alone.
- Buffer assistant text deltas by message identity. Main and subagent transcripts on Mac and iPhone may show a paced, noninteractive Markdown draft, but the completed message is authoritative. Do not animate scroll geometry. Reduce Motion bypasses pacing and fades; VoiceOver reads a stable reply status until the completed Markdown is available. Thinking and tool activity remain live.
- Live tool groups auto-expand through five calls and collapse at six. Manual expansion/collapse overrides that default. A collapsed active group keeps the shared spinner, including between tool calls; completed groups use the normal collapsed presentation. The macOS app follows the terminal client: a lone call has a "1 tool call" header too, and a finished run collapses. The reasoning before a call is muted italic Markdown in its run, indented to the tool titles. It folds with the run and returns in order when the run is opened.

### Interactive elements

- **Focused row:** use a background highlight such as `bgMuted`; do not add a decorative row border.
- **Pickers:** a centered modal list is a *palette picker* and must render
  through `palette::new_picker` (`apps/cli/tui/palette.ard`), which owns the
  frame, filtering, the search field, rows, selection, and overflow
  presentation. Pass the catalog, not filtered items, and let the picker own
  the query and the shared fuzzy matcher. The command palette, whose query
  carries command arguments, composes the lower-level `palette::header` and
  `palette::body` instead. A list anchored to the composer or another point is
  an *inline picker* and renders through `apps/cli/tui/inline_picker.ard`. See
  "Picker terminology" in `docs/design/v2-ui-direction.md`.
- **Selected-text copying:** acknowledge Kit-handled copies with a brief, theme-derived pulse of the copied selection's background rather than a success toast. Preserve text color, selection, and focus; repeated copies restart the bounded pulse. This indicates that Kit issued the copy, not that the terminal acknowledged clipboard storage. Terminal-native copying outside Kit has no in-app feedback.
- **Selection menu:** a secondary click while text is selected opens a transient context menu (`apps/cli/tui/selection_menu.ard`) on the row below the pointer, or ending on the row above when it would cross the bottom edge, so the clicked text stays visible. It offers Copy, which shares the Kit-handled copy pulse, and Comment, which opens a comment box on the selected words; the comment waits as a composer chip and is sent as a block after the message (ADR 0070). Offer Comment only for a selection that starts in a message, a tool's or shell run's output, a subagent's transcript, or the Scratchpad (`apps/cli/tui/comment_regions.ard`), named by the innermost of them; omit it when no composer is shown and everywhere else, such as the composer, chrome, and File and Diff tabs, whose lines take annotations. The menu uses the inline-picker frame without a backdrop and highlights the active row with the `pickerSelected` background tint alone, without a gutter accent; takes focus for Up, Down, Enter, and Escape, and acts only on a primary release. Any outside press closes it, and a secondary press elsewhere moves it.
- **Comment box:** a comment on selected words or on a diagram's part opens in a card at what it comments on (`apps/cli/tui/comment_box.ard`), like the macOS popover: on the row below it at its column, or ending on the row above when there's no room below, moved left from the right edge and narrowed to a narrow terminal. It uses the selection menu's frame and holds the words (two muted lines after `▎`), a three-row field, and Cancel and Comment. Enter saves, Shift+Enter starts a line, and Escape or a press outside closes it. Clicking a waiting comment's chip reopens the card at the chip with Delete, in the danger color, and Save.
- **macOS comment box:** comment boxes on selected text, a browser element, or a diagram part edit in the composer's own editor (`DictatedCommentField` over `GrowingComposerEditor`): Return adds the comment, Shift-, Option-, or ⌘-Return starts a line, Esc cancels, and the mic dictates as in the composer. The field shows two lines and grows to eight before it scrolls. Clicking a waiting text comment's chip shows its words: it selects or opens their tab (a subagent's only while its conversation goes on), opens the tool group and row holding them, scrolls them to the middle of the transcript (and of a tool's well) without animation, and opens the popover at their mark with the comment focused, caret at its end, and Delete and Save. Where they can't be shown, as in history that's been let go, an ended conversation, or words drawn without a mark, the popover opens at the chip.
- **Disabled command:** keep stable command catalogs visible and searchable. Render
  unavailable rows with disabled/muted text plus a concise reason such as
  `⊘ idle only`; disable pointer activation. Keyboard activation of a selected
  unavailable command keeps the palette open and reports the reason with a
  warning toast. Ephemeral action feedback belongs in a toast, not by replacing
  a picker’s fixed navigation footer.
- **Input:** transparent background with `borderDefault` when idle, `borderFocused` when focused, and `borderAccent` while editing when those states are distinct.
- A single-line input that owns a row fills all available horizontal space by default. Compact intrinsic-width inputs must be an explicit exception. In the native TUI, a row-owning Cooper `cui::input` grows to fill its row (`flex_grow: 1.0`); give an input intrinsic width only when an intentionally compact control is required.
- Presentation tests for new row-owning inputs must render a value longer than the toolkit's intrinsic minimum width and assert that the complete value remains visible at a representative viewport width. This catches accidentally shrink-wrapped fields.
- **Toggle:** use the established four-cell track and two-cell knob; active track uses `toggleOn`.
- **Compact clickable control:** show immediate hover feedback, commonly `bgMuted` plus `textPrimary`. Communicate focus with the control background instead of decorative brackets around its label. A terminal pointer shape is optional supplemental feedback, never the only feedback, and must be reset on mouse-out.
- **Navigable URL:** underline the displayed link text and attach OSC 8 hyperlink metadata when the target is safe. Labeled Markdown links display only their label; bare URLs display their literal target. When the TUI has mouse reporting enabled, also handle activation explicitly because terminal-native clicks may be delivered to the app. Do not replace useful URLs with opaque `click here` copy.
- **macOS pointer and hover:** links in rendered Markdown (web URLs, file paths, session mentions) show the pointing hand and an accent underline under every line of the link while hovered, in the transcript and in Markdown file previews. Elements that open something as a link does (a tool row's ↗ chip, a path in a tool well, a fork marker's session, a peer message's sender, an image preview) also take the hand. Buttons, disclosures, and expandable rows keep the arrow and show a `bgMuted` hover fill instead (`HoverFillButtonStyle` for small text buttons such as a code card's Copy). Hover only paints: it never changes a size or layout, and selectable text keeps its I-beam and drag selection. `TranscriptClickable` records which kinds take the hand.
- **macOS scroll bars:** scroll views use Kit's scroller, so they blend into their surface. Use `KitScrollView` in place of SwiftUI's `ScrollView`, `useKitScrollers(theme)` on an AppKit scroll view, and `KitScrollerCoordinator` for a CodeEdit editor. When the system shows legacy scroll bars (a mouse is attached, or Show scroll bars is set to Always), the gutter is the view's own background with no track, and the knob is a `textMuted` pill softened toward `bg`. It is 6 pt thick and 3 pt from the edge, and widens to 9 pt at full strength on hover or drag. Increase Contrast makes it a step stronger. Overlay scroll bars stay the system's own.
- Handle only the primary mouse button for activation. Prevent propagation when the action should not also select or focus an ancestor.

### Transcript images

- Render an image in the main transcript only when message content or an explicit presentation tool identifies it as an image; do not infer images from paths mentioned in prose.
- Reserve fixed rows before loading an inline preview so decoding cannot shift surrounding transcript content unexpectedly.
- Keep restored image history collapsed, allow at most one expanded transcript preview, and mount the image renderable only while expanded to bound native image memory.
- Open clicked transcript images in a workspace preview pane by default; native application launch is an explicit pane action.
- Use OpenTUI image protocol `auto` so Kitty, Sixel, and Unicode-block fallback follow renderer capabilities.
- Keep image rows minimally framed. The transcript entry and disclosure row establish context; do not add a decorative preview border.

### Diffs and inline comments

- Present changed files as titled sections in one continuous scroll document.
  File/hunk shortcuts jump within that document, not between isolated file views.
  Keep loading, continuation, retry, and non-text states local to their section;
  preserve loaded evidence and viewport position as other sections load.
- A file section's header folds the file. Its path is a link, underlined
  under the pointer, that opens or selects the file's File tab without
  closing the Diff: beside the Diff's tile in the macOS app, and at the first
  change in the terminal. The tab shows the working-tree file whatever the
  target; a deleted file, or one that isn't a regular file, has no link.
- Use the `diffAdded*`, `diffRemoved*`, and `diffCursor*` token families rather than custom tints.
- Keep line-number gutters visually distinct from content while preserving one cursor state across the row.
- File and Diff viewers share the same code-facing `+` gutter action on the
  hovered or keyboard-current source line. Clicking comments on that line;
  dragging in the gutter selects a bounded range. Source text remains selectable,
  and hovering must not relocate an active comment editor. Read-only or stale
  evidence must not offer an actionable comment button.
- Use named glyphs such as `DASHED_VERTICAL` and `DIAMOND` for diff markers.
- Render a saved annotation immediately after its anchored line or range and project the same comment as a structured attachment chip above the composer.
- Keep inline annotations and chips synchronized through edit, anchor navigation, removal, stale state, submission, and successful consumption.
- Use `ReviewNoteBox` for saved review/file annotations and `MessageComposer` for inline editing.
- Changed-file and normal-file notes must share the same annotation surface, padding, border, and text hierarchy.

## Glyphs

Reuse a glyph for the meaning listed here rather than introducing a new symbol for the same state. This list records important semantics, not every glyph in use.

- `CHECK` `✓` — success or current selection
- `CROSS` `✗` — error or failure
- `CIRCLE_SLASH` `⊘` — aborted or cancelled
- `CIRCLE_FILLED` `●` / `CIRCLE_EMPTY` `○` — active/dirty versus inactive/clean state
- `TRIANGLE_UP` `▲` — warning status
- `TRIANGLE_RIGHT` `▸` / `TRIANGLE_DOWN` `▾` — inline collapsed/expanded state
- `CHEVRON_LEFT` `‹` / `CHEVRON_RIGHT` `›` — directional navigation or opening/closing adjacent detail
- `TIMES` `×` — close or dismiss
- `MIDDLE_DOT` `·` — inline metadata separator
- `SPINNER_FRAMES` — standard 80ms loading spinner. Native loading surfaces mount the shared spinner widget; feature-specific state must not own or duplicate its frames, cadence, or lifecycle. In the macOS app, a session tab whose server is connecting or whose session hasn't arrived shows `SessionSkeleton` instead: the conversation tile's tab strip, a few placeholder bars in the reading column, and an empty composer, in their places, so the session replaces it without moving. The tab keeps its saved title meanwhile. A tab whose server says the session doesn't exist, before the session was ever shown, closes and leaves the saved windows.

## Loading content

Use skeletons that match the incoming content’s layout, not a spinner that
expands into a full view. Replace placeholders in place as content becomes
ready. Skip skeletons for instant loads and keep existing content visible
while refreshing.

## Empty States

Distinguish prominent application empty states from local list empties.

### Primary or first-run empty state

- Center vertically and horizontally in the available content area.
- Use `k i t` in `textPrimary` with `HEAVY_LINE` (`━`) repeated 11 times in `borderAccent` when the Kit wordmark is appropriate.
- Put instruction text in `textSecondary` and command guidance in `textPlaceholder`.

### Local empty state

- Keep it quiet and contextual.
- Use concise `textMuted` copy such as `No changed files` or `No results`.
- Do not repeat the Kit wordmark inside drawers, lists, or nested panels.

## App Icons

The released apps use `assets/kit/Kit.icon`. Development builds (the macOS Kit
Dev bundle and the iOS Debug configuration) use `assets/kit/KitDev.icon`: the
same tile with an amber DEV ribbon across the top-right corner. Never change
`Kit.icon` to mark a build; regenerate both documents with
`assets/kit/script/generate.swift` (see `assets/kit/README.md`).

## Anti-patterns

- **Fixed palette assumptions:** hardcoded hex values or descriptions that require a dark background.
- **Duplicate chrome:** pane bodies adding host-owned edge borders, tab titles, or footer separators.
- **Too much chrome:** decorative inner borders or more than two or three nested frames.
- **Local copies of shared UI:** recreating note boxes, headers, hint bars, or picker selection styling instead of using their shared primitives.
- **Hardcoded glyphs:** inline Unicode affordances when a named glyph exists.
- **Viewport magic numbers:** dimensions tied to an assumed terminal size instead of measured layout and named semantic bounds.
- **Stale keyboard hints:** bare hint text or manual binding arrays for commands represented in the keymap registry.
- **Inactive retained work:** hidden panes consuming input, stealing focus, polling, or running expensive watchers without need.
- **Oversized list rows:** inconsistent heights or unbounded secondary text where truncation would preserve scanability.
