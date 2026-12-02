# Figures

Kit draws data figures from fenced Markdown, as decided in
[ADR 0054](adrs/0054-draw-data-figures-from-fenced-markdown.md). This is the
reference grammar for each figure. A figure is drawn only once every
maintained client (the terminal, the macOS app, and the browser) implements
it; until then its fence shows as an ordinary code block.

## Shared rules

A figure is a fenced code block whose info string is the figure's name
followed by attributes: ```` ```name key="value" … ````.

- **Attributes:** `key="value"` only, in double quotes, each key at most
  once, and at most 8 of them. Every figure takes `title` (plain text, cut
  at 48 cells). An unknown or repeated key means the figure isn't drawn,
  and the reason names the key. The info string is first decoded as
  CommonMark decodes it (entities such as `&amp;`, and backslash escapes);
  the attributes themselves have no escapes.
- **Items:** one per list line (`- ` or `1. `). Blank lines between items are
  fine.
- **Bold:** `**…**` around a whole item (or a stat's value) marks the item to
  read, and it takes the accent. Each figure says how many bold items it
  allows. Most allow zero or one, `tree` allows any number, and `delta`
  allows bold only on its last row. More than allowed is an error.
- **Italic:** `*…*` around a whole item makes it recede (muted).
- **Notes:** ` — note` (an em dash with spaces; ` -- ` also works) adds a
  muted note.
- **Labels:** `label: value` splits at a `: ` (a colon followed by a space).
  In spec and timeline, whose values are prose, the label is everything
  before the first `: `, so `14:11: rolled back` has the label `14:11`. In
  bars, delta, meter, score and stack, whose values are numbers, each `: ` is
  tried from the left and the first whose rest reads as the figure's value
  wins, so `Up: text layout: 5.91 → 0.89` has the label `Up: text layout`
  and a stack segment name can still hold `: `. When none reads, the error
  is about the value after the last `: `. Other inline Markdown in labels (code, links) is shown as plain
  text.
- **Numbers:** an optional sign, digits with optional `,` groups, an optional
  `.` fraction, an optional `$` prefix, and an optional unit of 1–4 ASCII
  letters or `%`, with or without a space before it (`38ms`, `84 kb`,
  `1.2M`). They must be finite with |x| <= 1e15. They are shown exactly as
  written; parsing is only for scale.
- **Runs:** `x*n` expands into n copies of a value (n <= 200).
- **Limits:** an info string of at most 1 KB and a body of at most 8 KB.
  Labels are cut at 32 cells with `…` unless a figure says otherwise,
  control characters are stripped, and widths are measured in terminal
  cells. Chart rows never wrap; a figure
  that doesn't fit scrolls sideways. Prose (step and timeline bodies,
  callouts) wraps inside the frame.
- **Failure:** a figure that isn't drawn shows its source with a one-line
  reason, as Mermaid diagrams do. While a message streams, a figure shows its
  source until its fence closes.

## Callouts

Callouts are GitHub alerts, not fences.

```markdown
> [!WARNING] Optional title
> Any Markdown body.
```

Kinds: NOTE, TIP, IMPORTANT, WARNING, CAUTION (marker is case-insensitive).
Any other kind is a plain quote. No Obsidian names, no fold markers.

## Figures

### stat

````markdown
```stat title="This week"
- **12,400** docs — +18%
    4 5 5 6 8 7 9
- 4,100 copies
- 860 shipped
```
````

- 1–4 items: `VALUE LABEL [— note]`. VALUE is the first token (or the bold
  span), shown verbatim. It is not parsed as a number. A value of at most 16
  characters is drawn large. A longer one is drawn at the label's size
  instead (in the terminal, not bold and cut at 32 cells with `…`), and the
  rest of the figure is unchanged.
- A before and after (`8s → 2s`, or from 8s to 2s) belongs in a `delta`
  figure, not a stat. A value longer than 16 characters with `→` or `->` in
  it means the figure isn't drawn, and the reason points to `delta`.
- An optional indented line of numbers under an item is its sparkline
  (2–60 points). The last point gets the accent.

### bars

````markdown
```bars title="Routes"
- /docs: 12,400
- **/install: 4,100**
- /plot: 860
```
````

- 1–20 rows: `label: value [— note]`. One value per row; values must be >= 0.
- Row order is kept as written. The author sorts.
- `max="N"` fixes the scale; by default the largest value fills the track.
- `percent="first"` adds each row's share of the first row (a funnel);
  `percent="total"` adds each row's share of the sum. A share past 9999%
  shows as `>9999%`.
- With a bold row, it gets the accent and the others are muted. With no bold
  row, every bar is neutral.

### meter

Single:

````markdown
```meter title="Coverage"
67% — of lines covered by tests
```
````

One line: `N%` (0–100), a fraction `0.67`, or `a / b`. Over 100% clamps and
turns warning.

Rows against a target:

````markdown
```meter title="Budget"
- Design: 42 / 40
- Motion: 18 / 24
- **Docs: 9 / 12**
```
````

- 1–12 rows: `label: value / target [— note]`; every row needs a target.
- Each row is scaled to its own target, so every tick lands in one column.
  The track runs past the tick to 125%, and a value beyond that clamps.
- A row over its target turns warning.

### timeline

````markdown
```timeline title="Shipped"
- Mar 12: CLI copies the files
- **Mar 18: Docs, live previews**

    Indented paragraph: the item's body.

- Apr 02: Registry listed
```
````

- 1–20 items: `when: event [— note]`, with an optional indented body.
- The bold item is now: accent `●`. Items before it are `●`; items after it
  are muted `○`. With no bold item, every item gets a plain `●`.

### steps

````markdown
```steps title="Release"
1. Freeze the tokens
2. **Ship the registry JSON**

   Waiting on the CDN purge

3. Write the postmortem
```
````

- 1–20 items in an ordered list, each a title with an optional indented body.
  Numbering starts at the list's first number.
- The bold item is current (accent number, bold title). Items before it are
  done (muted `✓`). With no bold item, every step is numbered and none is done.
- Steps are a sequence. Items that start with a `[ ]` or `[x]` box are a
  checklist, so the steps figure isn't drawn and its reason points to
  `checklist`.

### checklist

````markdown
```checklist title="Web adoption"
- [x] Port the figure renderer
- [ ] Web adoption branch — two parts

  Lands once both are done.

  - [x] Rebase on main
  - [ ] **Second approval** — in review
- [ ] Update docs/figures.md
```
````

- 1–20 tasks, subtasks included, each `[ ] title` (open) or `[x] title`
  (done; `[X]` also works) with an optional note and indented body. Every
  item needs a box and a title. `- ` and `1. ` items both work; tasks aren't
  numbered.
- **Subtasks:** one level of tasks indented under a task, all at the same
  indent, after the task's body. A subtask has a box and an optional note
  but no body or subtasks of its own. Subtasks are inset under their task's
  title. A task's box is what's written: Kit doesn't check a task when its
  subtasks are done.
- Tasks are done in any order. A done task is a muted `✓` with a muted
  title; an open task is an empty box.
- The bold task is the one in hand: an accent box and a bold title. Zero or
  one task (or subtask) is bold, and it can't be checked. Bold goes after the box
  (`- [ ] **title**`) or around it (`- **[ ] title**`).
- Italic tasks recede.

### decision

````markdown
```decision title="Database" status="accepted" date="Mar 12"
- **Postgres** — we already run it
- *Mongo* — no joins we trust
- SQLite — fine until the second writer

Revisit if writes pass 2k a second.
```
````

- `status`: `proposed`, `accepted`, `rejected` or `superseded`; `date` is free
  text, cut at 20 cells. Both are optional and appear on the first row. An
  accepted status is shown as a success and a rejected one as a danger;
  proposed is plain text and superseded is muted.
- 2–8 options: `option [— reason]`, with no indented lines. Bold is the
  choice (accent `●`), italic is ruled out (muted `×`), plain was considered
  (`○`). Zero or one bold.
- One paragraph after the list is a closing note that wraps. Nothing may
  follow it: another paragraph or another item is an error.

### delta

Changes, with an optional total:

````markdown
```delta title="Bundle"
- vendor: 84 kb
- app: +31 kb
- sourcemaps: -12 kb
- **shipped: 103 kb**
```
````

Before and after:

````markdown
```delta title="Traffic" from="2025" to="2026" change="percent" better="up"
- docs: 8,200 → 12,400
- copy: 5,100 → 4,100
```
````

- 1–20 rows. Every row uses the same form: either `label: value` (a leading
  `+` or `-` marks added or removed, and an unsigned value is kept) or
  `label: from → to` (`->` works too). A mix of the two is an error.
- Bold is allowed only on the last row, which makes it the total, drawn
  under a rule. Totals are shown as written, not computed.
- A signed value shows its sign in a lane of its own (`−` for a minus) and
  the value without it. A signed zero changed nothing, so it shows no sign.
- `from`/`to` are column headings for the before-and-after form, which shows
  each value before it muted. A row's values before and after are in the
  same unit (`$` included).
- `change="percent"` or `change="absolute"` adds a computed change column to
  the before-and-after form. By default there is none. A percent change is
  of the value before, rounded to a whole percent (half away from zero),
  signed `+` or `−` unless it rounds to zero, and `–` when the value before
  is zero; past 9999% either way it shows as `+>9999%` or `−>9999%`. An
  absolute change is written like its values: the most decimals either has
  (at most 6), `,` groups if either has them, and the value after's `$` and
  unit.
- `from`, `to` and `change` need the before-and-after form; on `label:
  value` rows they are an error.
- `better="up"` or `better="down"` colours changes success or danger. Without
  it, changes keep the text colour and only the sign glyphs show direction,
  because a bigger number isn't always better.

### spec

````markdown
```spec title="Type"
- Family: Geist Mono
- **Size: 14 / 21**
- Tracking: +0.02em

    An indented paragraph is a muted note under the value.
```
````

- 1–30 rows of `label: value`. Labels form one aligned column, cut at 24
  cells. Values are prose: they wrap within the value column.
- Zero or one bold row. Its value takes the accent.

### tree

````markdown
```tree title="Registry"
- registry/default
  - graph-frame
    - graph-frame.tsx — ui
    - graph-motion.ts — lib
  - graph-tree
    - **graph-tree.tsx** — ui
```
````

- Every line is a `- ` node with a name. Nesting is by indentation (two spaces per
  level; tabs or uneven indents are an error), one level at a time. Depth at
  most 8, nodes at most 200, and more than one root is allowed.
- Notes line up in one muted column.
- Unlike other figures, any number of nodes may be bold (changed files, say).

### compare

````markdown
```compare title="Plans"
| | Solo | **Studio** |
| --- | --- | --- |
| Registry | yes | yes |
| Private source | no | yes |
| Price | $0 | $24 |
```
````

- A GFM table: the first column holds row labels, then 1–6 option columns,
  with at most 30 rows. Every row starts with `|` and has a cell for every
  column, and the second row is the `| --- |` divider. The heading over the
  labels isn't shown, and a `|` can't be escaped inside a cell.
- `yes` draws `✓` and `no` draws a muted `–`; anything else is shown as written.
- A bold column heading is the pick: that column gets the accent. Zero or one.
- How this differs from a plain table: glyphs, a pick column, the frame, and
  cells that never wrap.

### score

````markdown
```score title="Review"
- Performance: 4/5
- Accessibility: 5/5
- **Docs: 2.5/5**
```
````

- 1–20 rows of `label: N/M`. M is the same on every row, from 1 to 10. N is a
  multiple of 0.5 from 0 to M, written as a whole number or with `.0` or
  `.5`.
- Drawn as `●●◐○○` with the written value. Zero or one bold row.

### stack

````markdown
```stack title="Bundle"
- marketing: 48 js, 22 css, 30 images
- **docs: 28 js, 18 css, 54 images**
```
````

- 1–12 rows of `label: value name, value name, …`, the segments split at
  `, ` and each at its first space, so a unit is written without one, as in
  `48kb js`. Every row has the same segment names in the same order, at
  least 2 of them. Values must be >= 0, all in the same unit.
- A stack compares a few parts across rows. More than 4 parts, or one total
  broken into many parts, belongs in a `bars` figure, one row per part. A
  figure with a one-segment row isn't drawn, and the reason points to
  `bars`. Neither is one whose rows have more than 4 segments and differ in
  their names or order; its reason points to `bars` too.
- Rows with more than 4 segments are folded to 4: the 3 segments with the
  largest sums across all rows are kept, in the order written, and the rest
  are added into a last segment named `other`, so every row keeps the same
  segments and its total is unchanged. A segment already named `other` is
  never kept; it is added into the fold. The legend names the fold
  `other (…)` with the folded names in the order written, as many whole
  names as fit in 32 characters and then `…`, as in
  `other (dyld, window, server, …)`; a written `other` isn't listed.
- Each row's total is computed and shown after the track, written like the
  row's values: the most decimals any has (at most 6), `,` groups if any
  has them, and the first value's `$` and unit.
- Segments are shaded `█ ▓ ▒ ░` in order, with a legend under the rows.
- Each row fills the track by default (shares). `scale="shared"` makes the
  largest total fill the track, so the rows' lengths compare.
- Bold row gets the accent and the others are muted, the same as bars.

### plot, heatmap, gantt

These figures are named but their grammar isn't specified yet. Until it is,
their fences show as code.
