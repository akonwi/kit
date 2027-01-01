# Mermaid diagrams

Kit draws fenced `mermaid` code blocks as diagrams, in transcripts and anywhere
else Markdown appears. The terminal client draws them with box-drawing
characters; the macOS and iOS apps lay them out as drawings of their own, with
shaped nodes, curved lines, and text in their interface font
([ADR 0092](../adrs/0092-lay-out-mermaid-diagrams-for-the-apple-clients.md)).
Kit reads them with its own parsers
([ADR 0046](../adrs/0046-draw-mermaid-diagrams-with-kits-own-renderer.md)),
which support a reviewed subset of Mermaid's syntax, the same in every client.

````markdown
```mermaid
sequenceDiagram
  actor U as User
  participant K as Kit
  U->>K: ask
  K-->>U: answer
```
````

In the terminal a diagram keeps its shape: one wider than the pane scrolls
sideways rather than being laid out again to fit. On an iPhone a wide
diagram is laid out to fit the column where it can. Its colors follow the
active theme. In the macOS app, a diagram's
**Copy** button copies its source.

## Commenting on part of a diagram

You can point at part of a drawn diagram and comment on it: a flowchart's
nodes, edges, and subgraphs; a sequence diagram's participants, messages,
notes, and blocks; a class diagram's classes and relationships; an ER
diagram's entities and relationships; a mindmap's nodes; a pie chart's slices;
a Gantt chart's tasks and milestones; or a timeline's periods and events.

1. Turn on **Annotate**: under the diagram in the terminal, or on the
   diagram in the macOS and iOS apps. On iOS it opens the diagram full screen.
2. Hover to see which part you'd pick, then click (or tap) it.
3. Write the comment and save it. The macOS and iOS apps can take it by
   dictation. In the terminal, Enter saves and Esc cancels.

Each comment waits above the composer until you send your next message, and
× removes it. A message holds up to 16. Kit adds each one after your text with
what it read from the diagram about the part, such as its edges and
neighbours or what it contains, and the diagram's source. Your message shows
the comments under its text. Prompt commands don't take them.

Comments stay in the client you wrote them in until they're sent.

## When a diagram isn't drawn

A diagram that uses unsupported syntax, is malformed, or is too large shows its
source with the reason it wasn't drawn, such as
``Diagram not drawn: `journey` diagrams aren't drawn yet``. While a
reply is streaming, the Mac and iPhone apps show a placeholder until the
closing fence arrives. The terminal shows the source in the meantime.

## Supported syntax

A diagram may start with YAML frontmatter, of which only `title` is used, and
`%%` comments and `%%{init: …}%%` directives, which are ignored.

### Sequence diagrams

| Syntax | Drawn as |
|---|---|
| `participant A`, `participant A as Label` | A box above its lifeline and again below it |
| `actor A`, `actor A as Label` | The same with rounded corners |
| `A->>B: text` | A solid arrow |
| `A-->>B: text` | A dashed arrow |
| `A->B`, `A-->B` | A solid or dashed line without a head |
| `A-xB`, `A--xB` | A line ending in `×` |
| `A-)B`, `A--)B` | A line ending in an open head |
| `A<<->>B`, `A<<-->>B` | A line with heads at both ends |
| `A->>A: text` | A loop back to the same lifeline |
| `Note left of A: text`, `Note right of A: text` | A note beside a lifeline |
| `Note over A: text`, `Note over A,B: text` | A note covering one or two lifelines |
| `loop`, `opt`, `break` … `end` | A labeled frame |
| `alt` … `else` … `end` | A frame divided by dashed lines |
| `par` … `and` … `end` | A frame divided by dashed lines |
| `critical` … `option` … `end` | A frame divided by dashed lines |
| `rect rgb(…)` … `end` | A tint behind what it holds |
| `activate A` … `deactivate A`, `A->>+B`, `B-->>-A` | An activation on the lifeline |
| `autonumber`, `autonumber 10 5`, `autonumber off` | Message text numbered from a start by a step, 1 and 1 by default |
| `title Text` | A bold title above the diagram |

Participants appear in the order they are declared or first used. Their names
can't contain `:`, `,`, `;`, `<`, `>`, or arrow pieces such as `->` and `-x`.
Keywords match in any case. `<br/>` breaks a name, a message, a note, or a
condition onto another line, and text wraps at 64 columns. A `rect` block's
color can be `rgb(…)`, `rgba(…)`, a hex color, or a CSS color name; the
terminal tints it with its own nearest hue, red, yellow, green, cyan, blue,
or magenta, and a gray or a color it can't read with a neutral tint. A block
inside another is tinted a shade deeper.

A `+` on a message activates its receiver and a `-` deactivates its sender;
`activate` or `deactivate` with nothing drawn between it and a message
starts or ends at that message too, as in Mermaid. In the apps an activation is a narrow bar on the lifeline, each
one inside another stepped right, and messages stop at its edge; in the
terminal it's a strip of neutral tint along the lifeline, a shade deeper for
each one inside another. One left open runs to the bottom, and deactivating
a participant that isn't active shows the source. `box`, `create`, `destroy`, links,
participant metadata, and every other statement show the source instead.

### Limits

A diagram is drawn when its source is at most 16 KiB, with at most 24
participants and 200 statements, and the drawing fits within 480 columns and
800 rows.

### Flowcharts

| Syntax | Drawn as |
|---|---|
| `flowchart TD`, `flowchart TB`, `graph TD` | Layers flowing top down |
| `flowchart BT` | Layers flowing bottom up |
| `flowchart LR`, `flowchart RL` | Layers flowing left to right, or right to left |
| `A`, `A[text]`, `A["text"]` | A box |
| `A(text)`, `A((text))` | A box with rounded corners |
| `A([text])` | A rounded box with `(` `)` sides |
| `A[(text)]` | A box with `║` sides, for a database |
| `A{text}` | A box with `<` `>` sides, for a decision; branches sharing a line fork at a `◆` |
| `A --> B`, `A ---> B` | An arrow into the target |
| `A <--> B`, `A <-->\|text\| B` | One solid, annotatable edge with an arrowhead at each end; laid out from `A` to `B` |
| `A --- B` | A line joining the target |
| `A -.-> B`, `A -.- B` | A dotted arrow or line |
| `A ==> B`, `A === B` | A thick arrow or line |
| `A --x B`, `A --o B` | A line ending in `×` or `○` |
| `A -->|text| B`, `A -- text --> B` | An edge with its text on it |
| `A --> B --> C` | A chain of edges |
| `A & B --> C & D` | An edge from each node on the left to each on the right |
| `A:::name` | The node; the class is ignored |

Statements may be separated by `;`, and a repeated edge is drawn once.
Keywords match exactly, as in Mermaid, so `End` or `Style` can name a node.

Nodes appear in layers by their longest path from a start node, and an edge
that skips layers runs straight past them. Edges from one node with the same
line style can branch from a shared line, unless the edge has a source
arrowhead. Edges into one node with the same line style and end can merge
into one arrow, as long as every source on the
joined lines leads to every target on them. Otherwise edges get their own
lines and arrows, and a node grows to fit them. An edge that loops back, including one from a node to itself,
runs around the outside of the diagram, to the right of a diagram flowing up
or down and beneath one flowing sideways; shorter loops sit inside longer
ones. In a diagram flowing sideways, nodes in a layer sit one above another
and line up at the layer's start, and node text still reads left to right.
Node and edge text is one line; text over 40 columns is cut short with an
ellipsis.

Edge text sits where only its edge runs: just above the arrow into a node no
other edge enters, else just below a node no other edge leaves, else beside
the layers the edge skips. An edge with text between a node other edges leave
and a node other edges enter skips a layer to make that room. A loop's
text sits beside its climb, or on its run beneath a diagram flowing sideways.
In a diagram flowing sideways, text sits on its edge's line, as in
`─ yes ─►`. A diagram whose edge text has no such room shows its source.

`subgraph` … `end` blocks are drawn as sections, one under another. The
flowchart comes first, with each subgraph drawn as one dashed box marked
`▸` with its title; edges to and from its nodes attach to the box, and an
edge may name a subgraph by its id. Each subgraph is then drawn on its own
under its title, with its nodes and the edges among them, and a dashed box,
such as `Server · API`, for each node outside it that its edges reach. A
subgraph inside another is a box in its parent's section and gets its own
section after. Only a subgraph inside a section is marked `▸`; one outside
is named with where it is, and an edge naming a subgraph reaches an
`all of …` box in that subgraph's own section. A subgraph is written
`subgraph id`, `subgraph id[title]`, or `subgraph "title"`; a `direction`
inside it sets the way its section flows. As in Mermaid, a subgraph takes
the nodes its statements mention when its `end` is reached, unless a
subgraph that ended earlier took them, so a node listed in a subgraph
belongs to it even if edges mentioned it first.

`classDef`, `class`, `style`, `linkStyle`, and `click` statements are accepted
but not drawn. Other node shapes and links show the source instead.

A flowchart is drawn when it has at most 60 nodes, 120 edges, 200
statements, and 20 subgraphs, and its drawing, with all its sections, fits
within 480 columns and 800 rows. Since an edge can appear in several
sections, the sections together are also bounded: each counts as the square
of its nodes and edges, and together they may cost no more than the largest
flowchart without subgraphs.

### Class diagrams

Use `classDiagram`, then declare classes with `class Name`, optionally with a
label (`class Name["Display name"]`). Members go on separate lines inside
`class Name {` … `}`, or on `Name: member` lines. Members containing `(` go in
the methods compartment; other members go in the attributes compartment.
Relationships can name classes before they are declared.

```mermaid
classDiagram
  class Order {
    -number: String
    +total() Money
  }
  Order "1" *-- "0..*" Line: contains
  Line ..> Money: uses
```

Kit draws solid and dotted relationships, with inheritance (`<|--`),
composition (`*--`), aggregation (`o--`), association (`-->`), dependency
(`..>`), and realization (`..|>`) markers on the end that names them.
Labels after `:` sit along the relationship, and quoted multiplicities sit
beside their respective classes. `direction TB`, `TD`, `BT`, `LR`, and `RL`
control the layout. Namespaces, notes, styling, and links are not supported.
The parser limits each diagram to 60 classes, 120 relationships, and 200
statements.

### Entity relationship diagrams

Use `erDiagram` and name each entity on its own line, in a relationship, or
with a braced attribute block. Attributes take a type, a name, optional
`PK`, `FK`, and `UK` keys (comma-separated), and an optional quoted comment.

```mermaid
erDiagram
  CUSTOMER {
    int id PK
    string name
  }
  CUSTOMER ||--o{ ORDER : places
```

A relationship has one cardinality at each end, a solid identifying (`--`)
or dotted non-identifying (`..`) line, and a quoted or bare label after `:`.
Each end can be exactly one, zero or one, one or more, or zero or more.
`direction TB`, `TD`, `BT`, `LR`, and `RL` control the layout. Entity aliases,
word-form cardinalities, and styling are not supported.

### Mindmaps

Use `mindmap` with one root. Indent child nodes farther than their parent
using spaces, and align siblings at the same indentation. Kit draws the
branches as a tree without arrowheads.

```mermaid
mindmap
  release((Release))
    build[Build]
      Package
      Sign
    verify(Verify)
    Publish
```

Kit draws plain labels and the `id[label]`, `id(label)`, and `id((label))`
shapes. Labels may repeat. Each diagram can have at most 60 nodes and 12
levels. Icons and custom classes are not supported.

### Pie charts

Use `pie` with one quoted label and nonnegative decimal value per line. Add
`showData` to show the original values alongside the percentages. An optional
`title` comes on the header line or on its own line before the slices.

```mermaid
pie showData
  title Time allocation
  "Build" : 5.5
  "Review" : 3
  "Support" : 1.5
```

All clients draw a circular pie. The terminal uses Unicode half-blocks and
terminal theme colors, with lettered wedges in monochrome. Its legend moves
below the pie when space is tight. Each chart has at most 12 distinct labels
and needs a positive total. Zero values stay in the legend. Values support
up to nine digits before the decimal point and six after it.

### Gantt charts

Use `gantt` to plot tasks on a shared calendar. Add an optional `title` and
`dateFormat YYYY-MM-DD` before any tasks or `section` headings.

```mermaid
gantt
  title Release plan
  dateFormat YYYY-MM-DD
  section Build
    Sketch : sketch, 2028-02-24, 3d
    Implement : impl, after sketch, 1w
  section Ship
    Review : review, after impl, 2028-03-07
    Release : milestone, after review, 0d
```

Each task takes a start and an exclusive end. Use a date or `after ID` to start
at a previously declared task's end, and a date or a positive duration in
calendar days (`3d`) or weeks (`1w`) to end it. IDs, when present, precede the
start and are unique. Prefix a zero-duration milestone with `milestone,`; it
appears as a diamond rather than a bar. Click a label, bar, or diamond to
annotate that task. Charts support up to 36 tasks and a 3,660-day span.
Status tags, holiday exclusions, and custom date formats aren't supported.

### Timelines

Use `timeline` to list periods in source order, with optional `title` and
`section` headings. A period can stand alone or list events after ` : `.
An event line starting with `:` stays with the preceding period in the same
section. Colons inside a word, such as `09:30`, stay in the text.

```mermaid
timeline
  title Product rollout
  section Preview
    Monday : Publish preview : Invite testers
      : Triage feedback at 09:30
    Wednesday : Open public beta
  section Launch
    Friday : Ship to everyone
    Next week
```

Periods are labels, not dates that Kit sorts or spaces. The chart supports up
to 24 periods and 48 events. Each period and each event can be annotated.

### Other diagram types

Other diagram types aren't drawn yet and show their source.
