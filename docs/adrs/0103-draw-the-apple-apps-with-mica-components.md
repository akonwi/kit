# 0103: Draw the Apple apps with Mica's components

## Status

Accepted. Applies to the macOS app of
[ADR 0013](0013-native-macos-client.md) and the iPhone app of
[ADR 0056](0056-build-a-native-ios-client.md). [ADR 0064](0064-draw-the-macos-window-frame-on-liquid-glass.md)
and [ADR 0105](0105-choose-glass-by-surface.md) govern glass surfaces.

## Context

Kit's Mac and iPhone apps sit beside system apps drawn by macOS 26 and
iOS 26: capsule controls, glass toolbars and menus, grouped lists, and a
bottom tab bar on iPhone. Mica is a design system that draws those parts. Its
foundations, Mac components and iOS components are the Vellum project
**Mica**. When Kit keeps a private set of components with its own radii,
outlines and accent rules, every screen needs its own decisions, and the
apps drift from the platform and from each other.

Kit's information architecture is settled: the session sidebar, tiled panes
with tabs, the transcript with tool calls, the plugin homes of
[ADR 0026](0026-scope-plugin-processes-and-route-plugin-ui.md), and
subagents as participants. This decision is about how those parts are drawn.

## Decision

The design is the Vellum page `Kit/apple/mica-forward`, exported to
`design/apple/mica-forward.json`. It uses Mica's foundations and its Mac and
iOS components directly. Kit adds only the parts Mica has no equivalent for:
PaneTab, ToolRow, ToolCard, ToolWell, Composer and Participant.

### Shape and colour

- Every control, tab and row highlight is a capsule. Cards have 12 pt
  corners; the window, menus and the composer have 16 pt corners.
- Controls use plain or filled styles without decorative outlines.
- Accent marks focus, selection, a checked item, unread, and the user's
  turn, which keeps an accent tint so it stands out from the agent's
  prose. Primary actions are ink, not accent.

### Mac workspace

- Each tile is an opaque white sheet with a 1 pt border and 12 pt corners,
  8 pt from its neighbours and the window edge. The sidebar sits on the
  window colour with no panel of its own.
- The focused tile's border is accent and its selected tab is the tinted
  accent capsule. Other tiles' selected tabs are grey capsules. The split
  and zoom buttons show on the focused tile, and on other tiles only under
  the pointer.
- The toolbar begins with the sidebar toggle, a round icon button after the
  traffic lights. The session title follows, with the folder, the branch,
  and the pull request and checks chips beneath it. Plugin status items are
  text-only chips at the trailing end, one per item, before the More
  button.
- Collapsing the sidebar keeps the toggle in place and gives the tiles the
  full width. A warning dot on the toggle means a hidden session is waiting
  for an answer.

### Glass

- The window frame follows [ADR 0064](0064-draw-the-macos-window-frame-on-liquid-glass.md).
  Control surfaces follow the [glass standard](../../.agents/skills/design/SKILL.md#glass-surfaces)
  in [ADR 0105](0105-choose-glass-by-surface.md).

### Transcript

- Tool calls are plain rows under their disclosure, with no card or
  separators, so the transcript reads as continuous prose. On Mac, a row’s hover
  capsule uses 4% of the text colour.
- A row shows its verb, its argument and a short trailing detail. A
  successful command shows only its duration; a failed one shows its exit
  code in the danger colour. A plugin's call carries its source capsule.
- Opening a row shows its well beneath it, indented to the verb: a bordered
  sheet with the call's output, hunk or matches and a status line with its
  actions. The well is the only bordered element in a tool list. Long output
  stops at about twelve lines, with Show all to expand it in place.
- Checks, terminals and tasks are grouped cards.

### Overlays

- On Mac the palette, Kit menus and toasts use the floating Panel recipe.
  Highlight the active row with the selection fill. Keep the saved value’s
  checkmark independent of the highlight.
- A docked Mac approval sits above the composer on a solid panel of the
  same shape. It takes neither the composer's place nor its focus.
- Every toast, Kit's or a plugin's, goes in one stack of cards in the
  window's top trailing corner: an icon, a title, a detail, actions at the
  bottom trailing corner, and a close button at the top trailing corner. A
  plugin's toast shows its tone's icon and its source capsule; only Kit's
  own toasts choose their icon.

### iPhone

- A session's tabs, Chat, Diff, Files, Notes and Shell, are a glass tab bar
  at the bottom, so each session reads as its own workspace.
- The composer is the tab bar's accessory, the place iOS 26 gives a mini
  player. Scrolling the transcript shrinks the bar to the current tab and
  pulls the composer in beside it. While typing, the keyboard covers the
  bar. Shell has no composer.
- The participants row sits under the header.

## Consequences

- Both apps change their surfaces, controls and lists, and the iPhone app
  moves its tab switcher from under the header into the tab bar.
- Kit's design depends on the Vellum project Mica, which lives outside this
  repository. The export refers to it beside this checkout, in
  `../vellum/projects/mica`. A change to a Mica component changes Kit's
  boards with it.
- New screens start from Mica's components. A Kit-specific component is
  added only for a part Mica does not have.
