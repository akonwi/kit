# 0046: Draw Mermaid diagrams with Kit's own renderer

## Status

Accepted. Amended by
[ADR 0092](0092-lay-out-mermaid-diagrams-for-the-apple-clients.md), which
lays diagrams out graphically for the Apple clients; the layout below is the
terminal's.

## Context

Agents explain systems with Mermaid diagrams in fenced `mermaid` code blocks.
Read as source, a diagram's structure is hard to follow; drawn, it reads at a
glance. The terminal client renders Markdown in Ard with Cooper
([ADR 0035](./0035-build-the-terminal-client-with-ard-and-cooper.md)), so
diagrams are drawn as text cells that keep their shape, colors, and selection
like the rest of the transcript. The macOS and iPhone clients render Markdown
natively in SwiftUI, and a diagram should read the same in every client: the
same syntax drawn, the same reasons for what isn't, and the same parts to
point at.

Mermaid's reference renderer is JavaScript that lays out SVG. Go libraries
that draw Mermaid as text exist, but they cover their own subsets, accept
malformed input by drawing something plausible, can panic, and do not bound
their running time. Their output is plain text, so it cannot take the theme's
semantic colors.

## Decision

Every client draws Mermaid diagrams with Kit's own renderer, which has no
third-party dependency. The reference renderer is written in Ard in
`apps/cli/tui/mermaid` and draws the terminal client's diagrams. The Apple
clients read diagrams with a Swift port of its parsers, held to the
reference by shared fixtures (see [The Apple clients](#the-apple-clients)),
and lay them out as graphics (ADR 0092).

- **Reviewed subset.** Each diagram type supports a documented subset of
  Mermaid's syntax. A parser accepts exactly that subset and rejects anything
  else, rather than drawing a guess.
- **Source fallback.** A diagram that is unsupported, malformed, or over its
  limits shows its source as a code block with the reason it wasn't drawn.
  A fence that hasn't closed yet, such as streaming output, shows its source
  without a reason until it closes.
- **Bounded synchronous rendering.** Limits on source size, statements,
  participants, and drawing size keep the worst case to about fifteen
  milliseconds, so the terminal draws a diagram on the UI thread when its
  source changes and caches it with its styled text until the source or theme
  changes.
- **Semantic cells.** The terminal's layout draws on a grid whose cells
  record the role they depict, such as frame, arrow, or label, and the
  directions their lines connect. Junctions resolve to the matching
  box-drawing character, and the view maps roles to theme colors.
- **Shape over wrapping.** A drawn diagram never wraps in the terminal. A
  diagram wider than its pane scrolls sideways, as tables do.

Sequence diagrams are the first supported type. Flowcharts and other types are
added as separately reviewed subsets, to the reference and the port together.

### Sequence diagrams in the terminal

Each participant is a column: its box, with its name, above its lifeline
and again below it; an `actor`'s box has rounded corners. Each message is
an arrow between lifelines with its text above, `autonumber`'s number
leading it. `<br/>` breaks a name, a message, a note, or a block's condition
onto another line, and text wraps at 64 cells, breaking a longer word where
the width runs out; every participant's box is as tall as the most lines a
name has. A block's condition starts on its frame's border and goes on
under it, inside the frame.

A `rect` block tints the rows it holds and a margin above and below them,
and two columns past what it holds either side, widening a frame or band
around it. Its tint is the terminal's ANSI hue (red, yellow, green, cyan,
blue, or magenta) nearest its color's OKLCH hue, each at the angle of the
CSS primary it's named for, washed over the background; a gray or a color
that isn't `rgb(…)`, `rgba(…)`, hex or a CSS name is a neutral tint. A
block inside another is washed a shade deeper. An activation deepens the
tint a shade along its lifeline and a column either side, from the arrow
that starts it to the one that ends it, or between statements for an
`activate` or `deactivate` with something drawn between it and the last
message; one inside
another deepens it again, and one left open runs to the participants
below. Arrows still meet the lifeline. Notes stand clear of the
tint. Tints are recorded in the fixtures beside each drawing's cells.
Annotations quote a part's text on one line, cut at 64 cells with an
ellipsis, so they read the same in every client.

### The Apple clients

The macOS and iPhone clients read diagrams with `KitMermaid`, a Swift module
in `apps/apple/KitShared/Sources/KitMermaid` that ports the reference's
parsers. It depends on nothing beyond Foundation. They lay out what it reads
as graphics, in points, in their own fonts (ADR 0092); the reference's grid
and its layout below are the terminal's alone.

- **Same syntax.** The port accepts exactly the reference's syntax, rejects
  everything else with the same reason, applies the same limits on the
  source, its statements, and its parts, and numbers parts as the reference
  does. Where the reference works on a string's UTF-8 bytes, so does the
  port. The reference's limits on its drawing's columns and rows are its
  grid's; the Apple clients have their own limits on a graphic.
- **Shared fixtures.** `testdata/mermaid` holds diagram sources and, for
  each, the reference's drawing as rows of text and the role of each cell, or
  the reason it isn't drawn. The terminal client's tests check the reference
  against the fixtures. The Apple clients' tests check that the port reads
  each fixture the reference draws and refuses each it refuses for the same
  reason, but for its grid's limits. A change to a parser regenerates the
  fixtures from the reference and updates the port in the same change, so
  neither side reads a diagram the other doesn't.
- **Same presentation rules.** A diagram is read when it's first shown, and
  what's read is cached by source, so a streaming message doesn't read its
  diagrams again with each token. Its source can be copied. A diagram that
  isn't drawn shows its source as a code block with the reason, and a fence
  that hasn't closed shows its source until it does.

### Layered layout

Flowcharts use a layered layout in `apps/cli/tui/mermaid/layers.ard`, which
other graph-shaped diagrams can share:

- **Loops.** A depth-first walk from each node in declaration order marks the
  edges that return to a node still being walked. Layout uses the remaining
  edges, and each marked edge leaves its source through the channel below,
  climbs its own column past the right edge, and drops into its target
  through the channel above, adding a channel at either end when needed.
  Shorter loops take the inner columns, chosen once routing has stopped
  moving vertices so no vertex lands on one. A loop's text sits beside its
  climb on the row nearest the middle that no other line crosses.
- **Layers.** A node's layer is one past its deepest predecessor, or two past
  it along a labeled edge whose source and target both have other edges; a
  start node moves down to sit just above its nearest successor. An edge
  that skips layers passes through a placeholder in each layer between,
  drawn in the edge's stroke.
- **Order.** Layers are reordered by the mean position of each node's
  neighbors in alternating downward and upward sweeps, keeping the order with
  the fewest crossings.
- **Placement.** Nodes are pulled toward their neighbors without overlapping,
  then each long edge's placeholders are lined up in one column so the edge
  runs straight, pushing later nodes in a layer aside when needed.
- **Ports.** An edge leaves its node's bottom border through a stem port and
  enters its target's top border through a drop port. Edges from one node
  with the same stroke share a stem port, and edges into one node with the
  same stroke and head share a drop port, so a shared line is drawn as each
  of its edges is. Lines joined through shared ports must not suggest edges
  that don't exist, so a set of joined lines is kept only when each of its
  stem ports leads to each of its drop ports; otherwise each of its edges
  gets its own drop port, or its own stem port when that takes fewer. An
  edge that skips layers, or a loop, joins lines in two channels, so it
  shares a port at one end only: when both are shared, its last drop gets
  its own. A node's ports sit two cells apart in the order of their other
  ends, and its box grows to fit them.
- **Routing.** Between two layers runs a channel of tracks. An edge leaves its
  stem port, runs sideways on a track, and drops into its drop port. Edges
  sharing a port share a track so they branch or merge. Taken from the left,
  each other set of lines joins the track, or opens a new one at the place
  among them, where the fewest lines cross its run, and shares a track only
  with sets whose spans never touch. A node's drops shift to line one up
  with its predecessor's stem when they all stay inside the box, and a stem
  never shares a column with an unrelated drop.
- **Labels.** Edge text sits only where its edge runs alone: on the drop into
  a node no other edge enters, on the stem from a node no other edge leaves,
  or beside the layers the edge skips. An edge with text whose source and
  target both have other edges spans at least two layers, as in Mermaid's
  own layout, so its text has a placeholder of its own. Nodes and
  placeholders carrying text are spaced to make room for it, and a diagram
  whose text would cover another line shows its source.
- **Directions.** Layout works in top-down terms: layers stack along the
  flow and members of a layer spread across it. Each node's extent along the
  flow is its box's height when flowing down or up and its box's width when
  flowing sideways, where boxes are three rows tall and spaced a row apart;
  a layer is as thick as its thickest member, and a shorter member's line
  runs on to the layer's end. A pen maps every line, arrowhead, and corner
  from layout coordinates onto the drawing for the diagram's direction, so
  junctions resolve the same way in all four, while boxes and text are placed
  directly on the drawing so text always reads left to right. Flowing
  sideways, labels sit on their edge's line and their bands are as long as
  the label.

### Subgraphs

A subgraph is not drawn as a frame inside its flowchart. Nesting frames
would need clustered layering and ordering, frame-aware spacing and routing,
and a combined layout for subgraphs that flow in their own direction, and a
large frame in a narrow pane is hard to read. Instead the flowchart is drawn
in sections, one under another:

- The flowchart comes first, with each top-level subgraph drawn as one
  dashed box marked `▸` with its title. Edges to and from the nodes inside a
  subgraph attach to its box, and an edge may name a subgraph directly.
- Each subgraph follows in the order it is declared, under its title, with
  its own nodes and the edges among them. A subgraph inside it is again one
  box, drawn in its own section after.
- An edge that crosses a subgraph's boundary also appears in that
  subgraph's section, reaching a dashed box for the node outside, named with
  the subgraph that holds it, so each section shows exactly which nodes
  connect beyond it. Only a subgraph inside a section is marked `▸`; a
  subgraph outside is named with where it is, and an edge naming a subgraph
  reaches an `all of …` box in that subgraph's own section.
- Edges between the same boxes collapse into one unless their strokes,
  heads, or text differ, and each section flows in its subgraph's
  `direction`, else its parent's.

As in Mermaid, a subgraph takes the nodes its own statements mention when
its `end` is reached, unless a subgraph that ended earlier took them, so
inner subgraphs take their nodes first. An edge can appear in each section
along its way, so the sections are bounded together: each counts as the
square of its nodes and edges, since layout grows faster than a graph's
size, and together they may cost no more than the largest flowchart without
subgraphs.

### State diagrams

State diagrams are a subset of `stateDiagram` and `stateDiagram-v2`,
parsed in `apps/cli/tui/mermaid/state.ard`: states, `[*]` as the start and
the end, transitions `A --> B` with optional text after a `:` (`<br/>`
breaks a line), `state Id`, `state "Text" as Id`, `Id : text`, composite
states and their concurrent regions, `direction`, notes, choice, fork and
join states, and `%%` comments, within 60 states, at most 20 of them
composite, 20 notes, 120 transitions, 200 statements, and 200 characters of
text each. Styling is refused.

A choice, fork or join state is declared `state Id <<choice>>`, `state Id
<<fork>>` or `state Id <<join>>`, before or after transitions name it. It
has no text, holds no states, and keeps its kind: `Id : text`, `state
"Text" as Id`, a block, or a second kind for it is refused, as are a
stereotype anywhere but its declaration, other stereotypes, and notes on a
fork or a join. Its annotation names it with its kind, as `Check
(choice)`.

A note is `note left of Id : text` or `note right of Id : text`, or the
same without the text, opening a block of text lines that `end note`
closes; the block's lines and `<br/>` break its text, which may hold
`-->`. A note may name a state the source hasn't yet, which declares it. A
state has at most one note on each side. Floating notes (`note "text" as
N`), `note over`, and notes on composite states are refused.

A composite state is `state Id {` or `state "Text" as Id {`, then its
statements, then `}` on a line of its own; blocks nest. A state is in the
composite state whose block first names it, and stays where it was first
named when a later block names it again. A `[*]` is the start or end of the
composite state whose block holds it, or of the diagram, and a `direction`
in a block is that composite state's. A composite state is a `state` part
of its own, numbered where the source first names it, as any state is.

A `--` line of its own in a composite state's block divides it into
concurrent regions. A state is in the region whose part of the block first
names it, and each region has its own `[*]` start and end. Transitions from
outside the composite state may enter or leave any region, but one
joining two regions of the same composite state, directly or through
composite states they hold, is refused, as are `--` outside a composite
state and a region that names no state. Annotations name a region from 1,
as `[*] (start of Active, region 2 of 3)`, and give a composite state's
count of regions.

The terminal draws state diagrams with the layered layout; the Apple
clients draw them as graphics (ADR 0092). Each state is a rounded box with
its text, cut as a flowchart node's is; the start is a rounded box around
`●` and the end one around `◉`. A choice is a decision's box around `◇`,
its branches forking at `◆` as a flowchart decision's do. A fork or a join
is a heavy bar across the flow, `━` flowing down or up and `┃` flowing
across, one cell thick along it; each transition leaves and enters it at
its own place, joined to it as `┯`, `┷`, `┠` or `┨`. Each transition is a
solid arrow with its text, and repeated transitions are each drawn.

The terminal draws composite states as a flowchart's subgraphs, in
sections: a composite state is one dashed box marked `▸` with its title in
the drawing that holds it, then drawn on its own beneath, under its title,
flowing in its `direction`, else its parent's. A transition from a state
outside a composite state to one inside it is drawn in both, reaching a
dashed box named with where the other state is. A transition naming a
composite state itself is drawn only where its box is: inside, its own
start and end show where it's entered and left, so there is no `all of …`
box. A composite state's box and heading point at it. A composite state
with concurrent regions draws them in its section one under another, each
flowing as the state does, with a dashed rule across the section between
them and its heading over the first; a transition entering a region from
outside reaches a dashed box in that region alone.

A note is drawn as Mermaid places it: beside its state across the flow, on
the left or right flowing down or up and above or below flowing across,
joined to the middle of the state's side by a short dotted line. It is a
square box in the note style around its text on one line, cut as a node's
is, and layout keeps room for it so nothing else is drawn there. A note on
a state inside a composite state is drawn in that composite state's
section.

### Class diagrams

`classDiagram` uses the layered graph layout with a heading and separate
attribute and method compartments in each class box. Relationships reuse the
solid and dotted routes, with directional triangles or chevrons and filled or
hollow diamonds at either endpoint. Quoted multiplicities sit by their own
ports without covering the routes. The [supported syntax](../features/mermaid.md#class-diagrams)
is shared with the Apple clients.

### Entity relationship diagrams

`erDiagram` uses the layered layout for entity boxes with an attribute
compartment. Solid and dotted lines distinguish identifying and
non-identifying relationships. Each end has its own cardinality marker;
the circle or bar gives the minimum and the bar or fork gives the maximum.
The clients accept the same [ER syntax](../features/mermaid.md#entity-relationship-diagrams).

### Mindmaps

A `mindmap` has one root. Space indentation defines parents and siblings;
a dedent must return to a level on the current ancestor chain. Nodes are
numbered in source order regardless of repeated labels. Plain, square,
rounded, and circle syntax are supported. The tree uses the layered layout
with unlabelled branches and no arrowheads. Only nodes can be annotated;
a node's annotation names its parent when it has one.

### Pie charts

A `pie` chart has up to twelve distinct quoted labels with nonnegative
values and a positive total. Decimal values are read in millionths so
percentages round consistently. The terminal rasterizes a disc with two
samples per cell and paints them as Unicode half-blocks in theme colors.
Without color it uses lettered wedges. A wedge and its legend row annotate
the same slice; slices too small to fill a cell are still in the legend.

### Gantt charts

A `gantt` chart lays out tasks in declaration order under optional sections.
The parsers use calendar days in UTC with `YYYY-MM-DD` input. Task ends are
exclusive. A named task's end can start a later declaration via `after ID`.
A milestone has the same start and end. The terminal draws dated bounds, bars
on a shared scale, and diamonds for milestones. A bar or diamond and its row
label identify one annotation target, indexed by declaration order.

### Timelines

A `timeline` draws a vertical spine with period markers and indented event
branches in declaration order. Optional sections group periods without adding
annotation targets. Periods and events have independent source-order indices.
A line that starts with `:` continues the latest period in its own section.

### Annotating a diagram

A person can point at a part of a drawn diagram and comment on it, as on a
file's or a diff's lines. The comment goes in the message being written,
followed by what Kit read from the diagram about that part.

- **Regions.** As it draws, the renderer records the cells where each part
  a person can point at was drawn: flowchart nodes, edges, and subgraphs,
  state diagram states, transitions, and notes, and sequence participants,
  messages, notes, and blocks. Each part is named
  by its kind and its index in the parsed source. A box (a node, a
  subgraph's box or section heading, a participant, a message with its
  text, a note, a block's legend, or an edge's text) is recorded as a box.
  Edge lines, lifelines, and block frames are recorded as lines. The box
  standing for a subgraph, or for a node drawn in another section, names that
  subgraph or node. Regions never change a cell.
- **Hit-testing.** A cell points at the smallest box over it. Where there is
  no box, it points at the one part whose lines run through it. Lines two
  parts share, as where edges branch or merge, point at neither, so the
  person picks the branch or its text instead. The Apple clients pick parts
  on their graphics by the same rules (ADR 0092).
- **What the model gets.** Each annotation is a block appended to the
  message: the person's comment, then the diagram's type and title, the part
  with its edges and neighbors, the blocks around it, or what it holds, and
  the diagram's source. Everything after the comment comes from a reply, so
  it is fenced as untrusted with a nonce. A message's first block on a
  diagram carries its source; later blocks on the same diagram point back to
  it. The terminal and Apple clients write the same text, held to the
  fixtures in `testdata/mermaid/annotations`. A client shows a sent
  message's blocks as comments under its text, and recalls only the text.
- **Shared fixtures.** Each drawn fixture's regions are recorded beside its
  drawing in a `.regions` file, from the reference, with the summary the
  model gets of each part, so the Apple clients name each part the
  reference draws as it does.

Annotations are drafts in one client's composer, like the in-app browser's
element annotations. They aren't server annotation anchors
([ADR 0022](./0022-model-draft-annotations-as-session-inputs.md)): a diagram lives
in an immutable reply, so it can't go stale, and keeping drafts in the client
needs no change to the session protocol.

## Consequences

- Diagrams follow the theme and the client's selection and layout rules, and
  their tests assert exact rows like the rest of the terminal client.
- The parsers exist twice. Every change to what a diagram type accepts is
  made in Ard and Swift together, and the shared fixtures fail whichever
  side falls behind. Layout isn't shared: the terminal and the Apple clients
  each place a diagram their own way.
- The Apple clients draw only what the terminal client reads, rather than
  the wider syntax a graphical Mermaid renderer would accept.
- Supported syntax grows only as Kit implements it. Diagrams using other
  syntax show their source, which remains readable.
- Layout quality is Kit's responsibility. Flowchart layout in particular
  needs its own design for layering, crossing reduction, edge routing, and
  cycles.
