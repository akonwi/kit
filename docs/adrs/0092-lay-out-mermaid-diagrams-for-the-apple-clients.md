# 0092: Lay out Mermaid diagrams for the Apple clients

## Status

Proposed. Amends
[ADR 0046](0046-draw-mermaid-diagrams-with-kits-own-renderer.md) for the
macOS and iPhone apps.

## Context

A graphical client could draw a Mermaid diagram from the terminal client's
layout (ADR 0046), cell for cell, so a diagram reads the same everywhere. It
would look like a terminal: every node, gap and label on a monospaced grid,
edges that branch or merge sharing tracks, text cut at a cell count with an
ellipsis, and subgraphs drawn as sections rather than frames. Recovering
shapes and curves from cells means tracing them, a stroke for each cell, on
the main thread.

People ask agents for diagrams the subset doesn't cover. State diagrams
(`stateDiagram-v2`, [#281](https://github.com/akonwi/kit/issues/281)) are
common in replies about workflows, and every client shows their source.

Mermaid renderers written in Swift exist, but each is a few months old with
one author. They draw a wider syntax leniently, dropping what they can't read,
and none numbers a diagram's parts the way Kit's annotations do, so Kit would
parse every diagram twice and still own the annotation contract. Pele, which
renders Mermaid for Obsidian, shows the target: quiet strokes, rounded
states, curved edges, text on plates, wrapped rather than cut, and a layout
that adapts to a narrow column.

## Decision

The Apple clients lay out Mermaid diagrams graphically with Kit's own Swift
code, on Kit's parsers, and add no dependency. What a diagram *means* stays
shared with the terminal; how it is *placed* is each client's own.

- **Shared with the terminal.** The reviewed syntax, the reason a diagram
  isn't drawn, the parsers' limits, how parts are numbered, and the
  annotation text the model gets. `testdata/mermaid` and its annotation
  fixtures still hold the Swift parsers and annotation text to the
  reference.
- **The Apple clients' own.** Layout, in points from measured text in the
  app's fonts; shapes and curves; text wrapped at a width; and limits on the
  laid-out drawing (its size and the time layout may take) in place of the
  terminal's limits on columns and rows. A diagram over them shows its source
  with the reason, as today.
- **Hit-testing on the drawing.** Every drawn element names the part it
  stands for. A point picks the smallest box over it, else the one part
  whose line runs nearest within a few points; where two parts' lines run as
  near, it picks neither. ADR 0046's cell regions are the terminal's.
- **Bounded layout.** Layout checks a time budget between passes and gives
  up with a reason when it runs out, so no diagram can stall the app; one
  that ran out is tried again after a while rather than every time it's
  shown. A drawing is at most 8,000 points a side and 15 million square
  points, so both apps can always draw it whole as an image. Its size holds
  everything drawn, loops and arrowheads included.
  Graphics are cached by source, fonts and direction, apart from the theme,
  and the cache is safe to use from any thread. A transcript card draws a
  graphic already laid out at once; otherwise it lays the diagram out off
  the main thread, showing a small placeholder in the card until it's
  drawn, keeps the diagram's previous graphic drawn while it fits a new
  width, and lays a diagram that ran out of time out again when it may.
  A fence that hasn't closed isn't laid out.
- **Narrow columns.** The iPhone's transcript card lays a sideways diagram
  out flowing down when it is too wide for the column, keeping its text full
  size. One still too wide is laid out compact when that fits: text the same
  size but wrapped sooner, the texts between two layers staggered along the
  flow instead of side by side, lines that bend round them, and closer
  spacing. A diagram that does not fit at full size is scaled to fit its
  card after layout. A sequence
  diagram, which always runs down, is only laid out compact. The layouts
  tried share one time budget. Opened on its own, and on the Mac, a diagram keeps the
  direction its source gives.
- **Inline pan and zoom.** Transcript cards fit the diagram in a bounded
  viewport, with Zoom In, Zoom Out, and Fit controls. On Mac, trackpad
  pinch zooms and Space-drag pans; wheel and two-finger scroll stay with
  the transcript. On iPhone, pinch zooms and two fingers pan; one-finger
  swipes stay with the transcript. Zoom never resizes the card. The
  separate diagram viewer remains available.
- **Theme and accessibility.** Elements name inks and text roles that each
  app resolves from its theme. A drawn diagram
  describes itself to VoiceOver by its kind, title and size, with its source
  as the value.

Diagram types move to the graphical layout one at a time, each a reviewed
change. State diagrams come first, then flowcharts, their subgraphs
framed, then sequence diagrams.

### State diagrams

The Apple clients draw the subset of `stateDiagram` and `stateDiagram-v2`
ADR 0046 reads: states, `[*]` as the start and the end, transitions with
optional text (`<br/>` breaks a line), `state "Text" as Id`, `Id : text`,
composite states and their concurrent regions, `direction`, notes beside a
state, choice, fork and join states, and `%%` comments, within 60 states,
at most 20 of them composite, 20 notes, 120 transitions, 200 statements,
and 200 characters of text each. Styling and what else ADR 0046 refuses
show the source with the reason. The parser is the Swift port of
the terminal's (ADR 0046), so both accept the same syntax and refuse the
rest for the same reasons.

A state is a rounded rectangle, the start a filled dot and the end a ring
around a dot. A choice is a small diamond with no text. A fork or a join
is a filled bar across the flow, turned upright flowing sideways, and
pointed at with a few points' grace around it, as the dot and the ring
are. Each transition is a curve with its own arrowhead, so a merge
shows one head per transition, and a transition from a state to itself loops
beside it. Several loops on one state are drawn one after another along its
side, in their order, each leaving and entering it at its own points, so
their arrowheads land apart, and reaching out level with its own text,
which sits just beyond it. Transition text sits on a plate in the card's color that layout
sized, so nothing is drawn over it.

A composite state is a group (see Layered layout below) under its whole
text, holding the states its block first names, with its own start and
end, and flowing its own `direction` when no transition crosses it. A
transition naming a composite state ends on its frame, or loops beside it.
A transition between a composite state and a state it holds can't be laid
out around the frame, so such a diagram shows its source with the reason.
A composite state's concurrent regions, as in Mermaid, are groups of their
own inside its frame, each with a dashed frame and no title, side by side
across the flow, under the state's title. A region isn't a part: pointing
in one away from what it holds points at the state. If the natural
layout is too wide for a card, compact layout turns sideways composites
vertical. If that is still too wide it also tries stacking concurrent
regions along the flow, subject to the ordering of their transitions.
The card fits the resulting drawing in its zoomable viewport when no layout fits at full text size.

A note sits beside its state across the flow, as in the terminal: on the
left or right flowing down or up, above or below flowing sideways. It is a
box in the note colors around its text, wrapped as a transition's is,
joined to the state's side by a short dotted line. A state's loops are
usually drawn beside it, opposite a lone note. With notes on both sides,
the loops use a free end along the flow. If both ends have transitions,
the loops and the offset right-note connector use separate parts of the
same side. Layout reserves room for the notes and loops within their
state's layer and any enclosing frames.

Parts are `state`, `transition`, and `note`, numbered in the order the
parser meets them, `[*]` and composite states included; a composite state is pointed at
by its title and along its frame, as a group is. Their annotation blocks follow the format every client
writes, so a sent message reads the same in the terminal.

### Flowcharts

The Apple clients draw a flowchart as a graphic, read by
the Swift port of the terminal's parser, so it accepts the syntax ADR 0046 lists
and refuses the rest for the same reasons. The parser keeps each node's and
link's text as the source writes it, without the terminal's cut, and the
graphic wraps it; `<br/>` breaks a line, as in a state diagram, and the
title is the frontmatter's whole.

Each node is drawn in the shape its brackets name: `[text]` a box with
slightly rounded corners, `(text)` a rounded box, `([text])` a stadium,
`((text))` a circle, `[(text)]` a cylinder and `{text}` a diamond. Each
shape has its own size around its text, and edges meet it on its outline,
at ports spread across the side that faces them and kept clear of where the
outline turns away; a loop leaves and enters the side beside the flow.
Circles and diamonds wrap their text sooner, since they grow both ways with
it. Links are solid, dotted or thick, and end in an arrowhead, a cross, a
circle or nothing at their target.

Each subgraph is a group (see Layered layout below) under its whole title,
holding the nodes and subgraphs the parser gives it, and flowing its own
`direction` when no edge crosses it, as Mermaid does. A node whose id names
a subgraph stands for it: it isn't drawn, and edges naming it end on the
subgraph's frame, or loop beside it. An edge between a subgraph and
something it holds can't be laid out around the frame, so such a flowchart
shows its source with the reason, though the terminal draws it in the
subgraph's section.

Parts are `node`, `edge` and `subgraph`, numbered as the terminal numbers
them, a repeated edge once, so annotations read the same everywhere. A node
standing for a subgraph isn't a part.

### Sequence diagrams

The Apple clients draw a sequence diagram as a graphic, as Mermaid lays one
out, read by the Swift port of the terminal's parser, so it accepts the syntax
`apps/cli/tui/mermaid/sequence.ard` lists and refuses the rest for the same
reasons. The parser keeps each participant's, message's, note's and
condition's text as the source writes it, and the graphic wraps it; `<br/>`
breaks a line.

Each participant is a column: its box, with its name, above its lifeline
and again below it, or an `actor`'s stick figure with its name under it.
Columns are placed left to right, each far enough from those before it for
the boxes, the message text and the notes between them. Statements run down
the lifelines in the source's order:

- A message is a straight line from its sender's lifeline to its
  receiver's, solid or dashed, ending in a filled arrowhead, an open one, a
  cross or nothing, with a head at both ends for a message both ways; its
  text sits above it. A message to itself is a loop beside its lifeline,
  its text past the loop. `autonumber`'s number is on a badge where the
  message leaves its sender.
- A note is a box in the note colors, beside a lifeline or over one or two.
- A block (`loop`, `alt`, `opt`, `par`, `critical`, `break`) is a frame
  around what it holds and the frames inside it, its keyword in a tag at
  the frame's top left and its condition, in brackets, beside the tag.
  `else`, `and` and `option` divide it with a dashed line, their condition
  under it.
- A `rect` block is a band behind what it
  holds, tinted with the theme's accent hue nearest its color (Flexoki's
  eight, as angles of OKLCH hue) mixed into the card, or with the neutral
  color for a gray or a color that can't be read, so it reads in light and
  dark themes. A band inside another is tinted a little more and drawn over
  it.
- An activation is a narrow bar on its participant's lifeline, from the
  arrow that starts it to the one that ends it, as the terminal places
  them; one inside another is stepped right by half a bar and drawn over
  it. Messages start and stop at the edge of the bars open on their
  lifelines, counting one the message itself starts, and notes are drawn
  over them.

Lifelines leave a gap where text crosses them. Parts are `participant`,
`message`, `note` and `block`, numbered as the terminal numbers them;
dividers point at their block, and a participant is pointed at by its boxes
and along its lifeline.

### Class diagrams

Class diagrams use the layered layout with square boxes, a centered class
name, and separate left-aligned attribute and method compartments. Triangles,
diamonds, and open arrows mark endpoints independently. Multiplicities sit
beside their own endpoints, apart from the relationship label. The parser
accepts the same [class syntax](../features/mermaid.md#class-diagrams) as the
terminal.

### Entity relationship diagrams

`erDiagram` uses the layered layout for entity boxes with an attribute
compartment. Solid and dotted lines distinguish identifying and
non-identifying relationships. Each end has its own cardinality marker;
the circle or bar gives the minimum and the bar or fork gives the maximum.
The clients accept the same [ER syntax](../features/mermaid.md#entity-relationship-diagrams).

### Mindmaps

A mindmap uses the layered graph with one vertex per source node and one
unmarked edge per parent-child relationship. Node shapes use the flowchart
outlines. Node hit regions follow source order; branches have no hit region.

### Pie charts

Pie charts use the proportions of the parsed values as sector angles, with a
legend listing each source label and its rounded percentage. The sector and
legend target the same slice; a zero value has only a legend target. A chart
places the legend beside the sectors where there is room and below them
on a narrow card.

### Layered layout

Graph-shaped diagrams share a layered layout in points. Edges that close a
loop are turned around; layers come from the longest path from a source,
with a source moved down beside its nearest successor. Node layers alternate
with layers of placeholders only, so each edge passes through a placeholder
between its ends, and its text is a placeholder of the text's size. Crossings
are reduced by sweeping neighbors' mean positions, keeping the order with
the fewest; the sweeps start from several orders of ties, so they don't
settle where one start leaves a crossing another avoids, except in a
drawing without groups too large to spend the time on. Positions across a layer are placed repeatedly as near their
neighbors as spacing allows, by a weighted least-squares fit, with long edges
weighted to run straight. A node's edges leave and enter it at separate
ports in the order of their other ends. Then each edge's placeholders, its
text's among them, line up with one of its ends where every layer they're in
has room for them there, so the edge runs straight from that end and turns
once, near the other; else as near that end as they all have room. That is
the end with fewer edges beside it on its node. Placeholders in different
groups that have no room in common line up apart. Nothing changes order or
widens the drawing, so crossings and frames are kept. Edges run as curves
that leave and arrive along the flow, whose controls reach half way between
two points, or less for a curve running far across, which then crosses in a
straighter line. A long edge bends only at the placeholders it must: one
whose curve between its neighbors stays in its room is passed by, so the
edge doesn't wobble at every layer. Its room reaches as near what's beside
it as it could be placed, and half way to a placeholder beside it, whose
edge may pass it by too. Layout works top-down and is mapped onto the
diagram's direction; text always reads left to right.

A group frames the nodes and groups it holds, under its title, and groups
nest. A group no edge crosses is laid out on its own, inside out, flowing
its own direction if it gives one, and placed in the layout holding it
as one node of its frame's size; edges to it end on its frame like edges
to a node. A group an edge crosses, to or from something inside it, is
laid out with what holds it, as Mermaid lays it out: in the same layers,
flowing the same way, so edges are laid out and their crossings reduced
across the whole diagram, each as one line. It spans from a layer of its
own above everything it holds to one below, and an edge from outside
reaches into it from above its first layer, or leaves below its last,
wherever the order of the edge's ends allows; otherwise it crosses the
frame's side. An edge from inside one group into another that doesn't
hold it ends the first group's layers before the second's begin, so its
text has a gap outside both. In every rank the group spans, what it holds is kept
together between a border on either side, groups beside each other keep
one order in every rank, and the borders line up, everything beside them
making room; a group pushed aside to make room carries what it holds with
it, so what lines up inside it stays lined up. The frame is the rectangle
between the borders, along the flow around what the group holds, padded,
and the drawing ends where what is drawn does. An edge's text sits outside every
frame the edge crosses, where it can. An edge ending on the frame of a
group edges cross ends where it meets the frame, on the side it comes
to.
A frame's title sits at its top left. Flowing down or up, it is kept
room first in the rank of placeholders just inside the group's layer
drawn on top, past where edges into the group come in, so one layer's gap
separates it from what the frame holds; flowing sideways, in a band above
what the frame holds.
A group is pointed at by its title and along its frame, so what it holds
can still be pointed at.

## Consequences

- Diagrams on the Mac and iPhone look like drawings rather than terminal
  output.
- The same diagram is placed differently in the terminal and the Apple
  clients, and on an iPhone's card and its full screen. Annotation text is
  the same everywhere, since it comes from the parse.
- Layout quality for the Apple clients is Kit's responsibility, tested by
  checking drawings as a reader would: every part can be pointed at, nothing
  is drawn over a node or another label, every edge runs between its ends,
  frames hold what they hold and nothing else, and no text is cut.
- The Apple clients draw every diagram type Kit reads as a graphic, and
  have no cell drawing: only the terminal draws on ADR 0046's grid. A
  diagram the terminal refuses as too many columns or rows for its grid
  can be drawn in the Apple clients, within their own limits.

### Gantt charts

A Gantt chart puts task labels and optional section headings in source order,
with a shared horizontal date axis. Tasks are measured in calendar days;
zero-duration milestones use a diamond. The graphical mark and its label
share the same task annotation target.

### Timelines

A timeline lays out periods top to bottom on a shared spine. Sections name
groups of periods. The scene wraps period and event labels to fit narrow
cards, retaining separate annotation targets for the period and each event.
