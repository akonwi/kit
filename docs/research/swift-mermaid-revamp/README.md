# Swift Mermaid revamp: research and proposal

Status: research only. Nothing here is built, benchmarked or decided. No
dependency is added and no ADR is changed until the user picks an option.

- Base: local `main` at `11cc2d7f`, branch `explore/swift-mermaid-revamp`.
- Evidence: [evidence/](evidence/) (Pele and mermaid.js renders of the
  sanitized state diagram), [mockups.html](mockups.html) (visual targets).
- Related: #281 (state diagrams in every client). An Apple-only delivery
  references #281 and doesn't close it.

## 1. What the Apple clients do today

```text
MarkdownContent (KitTranscript)            fenced ```mermaid
  MermaidDiagram.drawing                   parse + grid layout, sync, on first body eval
    MermaidDrawings.shared (NSCache, 64)   keyed by source
      Mermaid.render(source)               KitMermaid: port of apps/cli/tui/mermaid (Ard)
        Flowchart.parse / Sequence.parse   reviewed subset, NotDrawn(reason)
        Layers + LayersRoute / Sequence.draw   cell grid: roles, Figures, Regions
MermaidSceneCache.shared (@MainActor)      KitMermaidScene: traces cells into strokes
  MermaidScene(canvas, metrics)            one stroke element per cell side; figures as shapes
Mac  MermaidPicture  SwiftUI Canvas bands  apps/macos/.../MermaidDiagramView.swift
     DiagramPane     ImageRenderer CGImage per zoom step, on main
iOS  MermaidPicture  (duplicate of Mac's draw code, UIKit fonts)
     MermaidScreen   UIScrollView + ImageRenderer UIImage per zoom step, on main
Annotations  Region cells -> Canvas.hit(x,y) -> Part(target, index)
             DiagramAnnotationText.describe(source, part) re-parses source
```

Observations that matter for the revamp:

1. **Layout is terminal-cell layout.** ADR 0046 holds the Swift port to the
   Ard reference cell for cell (`testdata/mermaid/*.txt`, `*.regions`).
   Every node, gap and label lives on a monospace grid, so the Apple look is
   bounded by what a terminal can show: shared tracks where edges branch or
   merge, labels cut to 40 cells (`Flowchart.maxText`) or 64
   (`Sequence.maxText`) with an ellipsis, subgraphs as sections instead of
   frames, three-row boxes.
2. **The scene reverse-engineers geometry from cells.** `MermaidScene.Builder`
   walks every cell, bridges label gaps, and emits a stroke per cell side, so
   "a large diagram has tens of thousands" of elements (its own cache comment).
   That cost is paid on the main actor and again on every transcript redraw.
3. **Everything is synchronous on the main thread.** Parse and grid layout in
   `MermaidDiagram.drawing` (called from `body`), scene building in a
   `@MainActor` cache, and full-screen rasterisation with `ImageRenderer` up to
   16 MP after each zoom on both platforms. There is no cancellation.
4. **The parser is cleanly separable.** `Flowchart.parse`/`Sequence.parse`
   return models (`Flowchart.Chart`, `Sequence.Diagram`) that annotation text
   already reuses without layout. `Part(target, index)` is the identity
   contract: index in parse order, not a byte span. Annotation text is held
   to `testdata/mermaid/annotations` and is model-visible, so it must not
   change.
5. **Only two rejections are layout-time** ("wider than 480 columns"); all
   other 40+ reasons are parse-time and stay shared with the terminal.
6. **Mac and iOS duplicate the draw code** (`MermaidPicture.draw` and
   `color(_:)` are near-identical) with different cell fonts (Mac: transcript
   mono at 12; iOS: system mono at 13).
7. ADR 0046 still describes a Pele-based browser client that ADR 0083 removed.
   Kit has used Pele before (commit `da94a0bd`): it ported Kit's parsers to
   TypeScript for annotation identity and mapped Pele's drawn elements back to
   Kit's parts, with a test that every part is reachable. That is the hybrid
   pattern, already proven once.

## 2. Public Swift options (surveyed 2026-12-15, source read, nothing built)

| | MermaidKit | MermaidSwift | BeautifulMermaid | AemiMermaid |
|---|---|---|---|---|
| Repo | 2389-research/MermaidKit | nessielabs/mermaid-swift | lukilabs/beautiful-mermaid-swift | g-cqd/AemiMermaid |
| License | MIT | MIT | MIT, **depends on elk-swift (EPL-2.0)** | MIT |
| Age / activity | created 2026-07, last push 2026-12-03, ~176 commits | created & last push 2026-09-25, ~264 commits | created 2026-02, last push 2026-04-27, 7 commits | created 2026-11, last push 2026-12-14, ~85 commits |
| People | 1 main author (169), 2 minor | 1 | 1 | 1 |
| Stars | 18 | 1 | 375 | 0 |
| Size (non-test Swift) | ~36k lines | ~24k | ~24k | ~5.5k |
| Types | 30 claimed, incl. `stateDiagram-v2` (composites, fork/join, choice) | all Mermaid types claimed, incl. state | 6 incl. state | flowchart, sequence, pie; state/class/ER translated to flowchart |
| Apple, offline, native | CoreGraphics/CoreText, macOS 14 / iOS 17 | CoreGraphics/CoreText, macOS 13 / iOS 16 | CoreGraphics, iOS 15 / macOS 12 | macOS 15 / iOS 18, **tools 6.4**, extra deps |
| Parser / layout / render split | yes: `MermaidLayout` (platform-free) vs `MermaidRender` | yes: parse → `Scene` → renderers | partly; parse → `PositionedGraph` | yes: Syntax / Layout / Scene / Text / SVG |
| Part identity for hit targets | nodes by Mermaid id; edges carry polyline + label, **no index** | groups with `id`/`role`; errors carry line:col | positioned nodes/edges, no spans | semantic roles; no spans seen |
| Acceptance | "core syntax"; unknown flowchart statements **dropped** (with `diagnose` notes) | Mermaid-compatible, lenient, `classDef`/`style`/HTML labels | core syntax | total, non-failing parse |
| Input limits | 50k chars, 500 edges | none found | none found | explicit limits (500 nodes, 2000 edges) |
| Performance claim | "most types under ~15 ms cold", sync | none | sync + async | bounded by limits |
| Theming | own `DiagramTheme` | Mermaid theme variables | 17 themes | roles |

None of these can be the renderer as-is:

- **Annotation contract.** None numbers parts as Kit's parser does or exposes
  edge identity, so annotations need Kit's parser anyway (as the web client
  needed it with Pele).
- **Acceptance contract.** ADR 0046 rejects what it can't draw faithfully
  ("rather than drawing a guess"). The libraries draw a superset leniently and
  drop or ignore statements, so a diagram can look right while missing parts.
- **Maturity.** All four are months old with one author each, and the
  breadth (30 types in 36k lines in five months) is hard to review as code
  that renders untrusted model output in the transcript. BeautifulMermaid is
  the only one with an audience and it has been quiet since April, with an
  EPL-2.0 layout engine underneath.
- **Threading.** All are designed to render synchronously; none offers
  cooperative cancellation or a time budget.

Useful as references, not dependencies: MermaidKit's layout linter idea
(machine-checked overlap/crossing rules in CI) and its network-simplex
layering; AemiMermaid's "state diagrams read as flowcharts" translation;
MermaidSwift's per-type scene groups with ids.

## 3. Options

### A. Adopt a library as the renderer
Fast breadth (state, class, ER). Costs: a large young dependency in the
transcript path; Kit's parser still needed for annotations and fallback
reasons; double parsing; lenient acceptance unless gated by Kit's parser;
theming and limits re-plumbed; ADR 0046's "no third-party dependency" rule
reversed for Apple. **Not recommended.**

### B. Hybrid: Kit parsers + library layout
Kit's parser decides what is drawn and names parts; Kit's model is translated
into the library's model for layout; drawn elements are mapped back to parts
(the web client's Pele pattern). Costs: mapping edges back without an index
is fragile; we'd pin and review a 36k-line package to use its layered layout;
threading and cancellation still ours. Worth keeping as a fallback if our own
layout disappoints.

### C. Own Swift graphical layout on Kit's parsers (recommended)
Keep what is good and contractual, replace what is terminal-shaped:

| Keep (shared with terminal, fixtures unchanged) | Replace for Apple only |
|---|---|
| `Mermaid.read`, `Flowchart.parse`, `Sequence.parse`, reasons, source and statement limits | cell grid `Canvas` as the Apple drawing |
| `Part(target, index)`, `DiagramAnnotationText`, annotation fixtures | `Layers` placement/ports/routing in cells, `MermaidScene` cell tracing |
| Layer assignment, cycle marking, crossing-reduction sweeps (coordinate-free ideas in `Layers`) | layout-time cell limits (480 columns) → point/element limits |
| Source fallback, streaming rule, Copy | label truncation → wrapping |

New pieces (all Foundation + CoreGraphics/CoreText, no SwiftUI, `Sendable`):

```text
KitMermaid            parsers (+ State.parse), Part, annotation text   (existing + state)
KitMermaidLayout      new: graph model, measured text, layered layout,
                      sequence layout, Diagram (display list + hit shapes per Part)
KitMermaidScene       becomes: theme inks, highlight, hit-testing on the Diagram,
                      CoreGraphics drawer usable off-main (export, zoom tiles)
Mac / iOS             one shared SwiftUI view in KitMermaidScene; apps keep their
                      containers (FenceCard, DiagramPane, MermaidScreen)
```

The Swift cell port stays in `KitMermaid` while the terminal-parity fixture
tests guard the shared parser; whether the Apple apps keep a cell-traced path
at all is decided per diagram type as each moves over.

## 4. What is preserved, and how

- **Graceful source fallback.** Unchanged UI and wording. Parse-time reasons
  stay identical to the terminal's. A layout that can't satisfy its bounds
  (elements, size, time budget) returns `NotDrawn` with a specific reason, as
  "wider than 480 columns" does today. Unclosed fences never lay out.
- **Annotations and their source identity.** Parts keep `(target, index)` from
  the parser; annotation text is generated from the parse exactly as now, so
  `testdata/mermaid/annotations` still passes and messages read the same to
  the model and other clients. The new layout attaches each drawn element to
  its `Part`; hit-testing uses geometry with the ADR's rules (smallest box
  wins, lines get a tolerance band, a segment two parts share points at
  neither). State diagrams add targets (`state`, `transition`) to the same
  block format; sent-annotation parsing reads `Target:` as free text in both
  Swift and Ard (`annotation.ard` `parse_block`), so the terminal still shows
  them as comments.
- **Pan / zoom.** Containers stay (`DiagramPane` with `ImageCanvas`,
  `MermaidZoomingView`). Rasterisation moves off-main to a CoreGraphics drawer
  of the display list (cancellable per zoom step), and a vector path lets the
  card draw crisply at any scale. Overlays keep riding the zoom.
- **Theming.** Same `Ink` roles resolved per app from Mica; layout is theme
  independent, so a theme switch redraws without re-layout. Text style roles
  replace cell roles.
- **Accessibility.** Today: one element labelled "Mermaid diagram" with the
  raw source as value. Proposed: a generated summary from the parse ("State
  diagram, 7 states, 10 transitions, starts at Idle") as the label, source as
  the value, and in Annotate mode each part as an accessibility element with
  its annotation summary, so VoiceOver users can pick parts.
- **Layout parity with the terminal.** Proposed to end for Apple only: same
  accepted syntax and reasons, same parts and annotation text, *different
  layout*. This needs a new ADR that amends 0046's "same drawing" and
  "native drawing of the same layout" sections for Apple (and drops the stale
  browser section). The terminal keeps its renderer and fixtures untouched.

## 5. Fixtures and benchmarks

Fixtures (Swift tests only; no Ard or fixture regeneration):

1. **Parser parity, unchanged:** every `testdata/mermaid/*.mmd` still parses to
   the same accept/reject and reason; annotation fixtures unchanged.
2. **Part coverage:** for every drawn fixture, each part the parser declares
   has at least one hit shape, every hit shape names a real part, and a point
   inside each node's box hits that node (the web client's rule).
3. **Geometric lint** (borrowing MermaidKit's idea): no node overlaps; no label
   overlaps a node, another label or an arrowhead; every edge starts and ends
   on its nodes' outlines; no two edges share a drawn segment unless they share
   an endpoint and stroke; bends rounded; all inside the bounds.
4. **Golden layouts:** a small set of JSON geometry snapshots (rounded to 0.5 pt)
   for the acceptance examples, plus rendered PNGs reviewed by eye, never
   pixel-asserted across OS versions.
5. **New Swift-only fixtures** under a separate directory (so terminal fixtures
   stay authoritative for the terminal): the sanitized state diagram, #281's
   example (expected: composite states rejected with a reason in the first
   slice), and size and shape stress cases.

Benchmarks (`swift test` target or XCTest `measure`, run only after handoff):

- Stages timed separately: read+parse, text measurement, layout, display list,
  draw to bitmap at 1×/2×/3×, hit-test (1k random points).
- Inputs: every fixture; generated worst cases at the limits (60 nodes/120
  edges, 24 participants/200 statements, 16 KiB source, long labels, dense
  crossings, deep cycles); the sanitized state diagram.
- Budgets to agree: p95 parse+layout ≤ 4 ms on the typical fixture set and a
  hard cap checked cooperatively (proposed 50 ms) that cancels to fallback;
  no main-thread work beyond a cache lookup; peak memory and display-list
  element counts per fixture (today's per-cell scene as baseline).
- Transcript impact: a Mac UI or signpost test that scrolls a transcript of 50
  diagrams and records hitches and row-height changes; an iOS equivalent.
- Threading: layout runs on a background executor with a deadline; a cache hit
  draws synchronously so heights are stable; a miss reserves a placeholder
  height, and the transcript updates once with its anchor kept. Cache keyed by
  source + text size + font (not theme), cost-limited, shared by card, pane and
  full-screen. Streaming tokens never trigger layout.

## 6. Visual acceptance examples

See [mockups.html](mockups.html). Each must hold in light and dark, Mac and
iPhone:

1. Sanitized state diagram (`evidence/state-sanitized.mmd`): start dot, end
   bullseye, branch, merge with a head per edge, long label wrapped beside its
   loop, nothing cut.
2. `flowchart-crossing-branches-and-merges-read-as-a-grid`: four distinct edges,
   no shared track.
3. Decision with labelled branches, a database, dotted and thick links.
4. `sequence-docs-example` plus a `loop` block and a note: proportional
   spacing, wrapped long messages.
5. Fallbacks: unsupported kind and an unclosed fence look exactly as today.
6. Annotate mode: hover halo on an edge and its label, picked node ring,
   waiting-comment badge, merge segments pick no part.

## 7. Recommended first slice

**Flat `stateDiagram-v2` on Mac and iPhone through a new graphical layout,
with flowcharts and sequences left on today's path.**

- `State.parse` in `KitMermaid`: states, `[*]` start/end, transitions with
  labels and `<br/>`, `state "Label" as Id`, `direction`, comments; composite
  states, notes, fork/join/choice and concurrency rejected with specific
  reasons. Parts: state, transition.
- `KitMermaidLayout`: graph model, CoreText measurement, layered layout reusing
  `Layers`' cycle/layer/order ideas with point placement, rounded orthogonal
  routing, label slots, per-edge heads at merges; display list with parts;
  deadline and cancellation.
- One shared SwiftUI drawing view and CoreGraphics drawer in
  `KitMermaidScene`; Mac card + `DiagramPane`, iOS card + `MermaidScreen`
  render state diagrams through it, with annotations, export and zoom.
- Tests from section 5 for state diagrams, plus the benchmark harness for all
  stages (it measures today's flowchart/sequence path too, as the baseline).
- A new ADR draft (Apple layout diverges from the terminal; Apple-only state
  diagrams), for review before merge.

Why this slice: it fixes the reported failure, proves the engine on a graph
type without regressing any diagram that draws today, and exercises every
contract (fallback, parts, annotations, zoom, theme, threading). Later slices:
flowcharts onto the new layout (decide subgraphs as frames vs sections),
sequences, composite states; and #281's terminal half when Ard work is in
scope.

## 8. Decisions (user, 2026-12-15)

1. **Option C**: Kit's own graphical layout on Kit's parsers; no dependency.
2. **Apple layout may diverge from the terminal's**: syntax, reasons, parts
   and annotation text stay shared. A new ADR amends 0046.
3. **First slice: flat `stateDiagram-v2`** on Mac and iPhone. It references
   #281 and doesn't close it.
4. **iPhone cards fit the column width**, as Pele does: a diagram too wide for
   the column is laid out again for that width (for example, a sideways chart
   turns vertical) and keeps full-size text. As a result:
   - layout takes an available width, and the cache key adds a width bucket;
   - the full-screen view and export keep the natural layout, so a part can
     sit in different places in the card and full screen. Parts still match
     because hit shapes come from whichever layout is drawn;
   - the Mac card keeps the natural layout with sideways scroll unless we
     decide otherwise.

## 9. Coordination

- Files this work would touch: `apps/apple/KitShared/Sources/KitMermaid*`,
  `KitShared/Package.swift` (new target), `apps/macos/.../MermaidDiagramView.swift`,
  `DiagramPane.swift`, `DiagramAnnotationLayer.swift`,
  `apps/ios/Kit/Session/MermaidViews.swift`, `DiagramAnnotations.swift`, tests.
- #119 (`explore/script-completion-notices`) touches KitShared's KitClient,
  KitConversationUI, KitPresentation, iOS `TranscriptViews.swift`, Mac
  `NativeTranscript.swift`, `WorkspaceState.swift`. Overlap only if transcript
  row-height handling is needed; avoid those files in slice 1 or sequence after
  #119 lands.
- iOS share fix (`fix/ios-share-dismissal`) touches `apps/ios/KitShare/*` only:
  no overlap.
- Builds, tests, benchmarks, simulator or launch need an explicit handoff; unbound
  test runs use an isolated `KIT_HOME`.

## 10. Slice 1 as implemented (uncommitted, not yet built)

- `KitMermaid/State.swift`: the flat `stateDiagram`/`stateDiagram-v2` parser,
  with parts `state` and `transition` (new `Target` cases) and annotation text
  in `Annotation.swift`. `Mermaid.render` still refuses state diagrams, so
  terminal parity and `testdata/mermaid` are unchanged.
- `KitMermaidScene/Graphic/`: `MermaidGraphic` (display list, hit shapes,
  hit-testing, highlight), `LayeredLayout` (point-based layered layout),
  `StateGraphic`, `MermaidGraphicCache` (thread-safe, keyed by source, fonts
  and direction; `fitting:` turns sideways diagrams down for narrow columns),
  `MermaidGraphicPicture` (shared SwiftUI drawing), `MermaidPartMap`
  (annotation layers on cells or graphics), and `LayoutBudget` (50 ms).
- `KitTranscript`: `MermaidDiagram.state`, cached by source.
- Mac: `MermaidBlock` draws state diagrams in the same fence card with
  Annotate. `DiagramPane` draws them with zoom, Copy and Save. Annotation
  layers take a `MermaidPartMap`.
- iPhone: `MermaidBlock` fits the column width; `MermaidScreen` and
  `MermaidImage` take a `MermaidContent` (cells or graphic).
- Tests: a new `KitMermaidTests` target in KitShared with Swift-only fixtures,
  parser, annotation, layout and lint tests, and opt-in stage benchmarks
  (`KIT_MERMAID_BENCH=1`).
- Differences from the mockups: edges are curves that leave and arrive along
  the flow, as Pele draws them, not rounded orthogonal runs. A back edge
  (the retry loop) runs through the middle on placeholders, not up the side.
- Still to do: off-main rasterisation for the pane and full screen, an async
  placeholder for cache misses (needs transcript row-height work in files
  #119 touches), and updating `apps/macos/README.md`'s Mermaid paragraph.

### Code review follow-ups (not yet built)

- Fixed: the 200-character text limit counted UTF-8 bytes; it counts
  characters now.
- Fixed: a drawing's size now holds everything drawn (loop curves, arrowheads,
  plates), shifting the drawing when something bulges past the margin.
- Fixed: drawings are capped at 8,000 pt a side and 15 M pt², so both apps can
  rasterise one at 1x; the Mac's Copy/Save scale is capped like the pane's.
- Fixed: layout checks its budget before ordering, refuses too many
  placeholders before allocating them, and buckets vertices by rank
  (was quadratic). A layout that ran out of time is cached for 30 s, then
  tried again.
- Open: cache misses still lay out on the main thread (at most ~50 ms, twice
  on iPhone when fitting). Moving them off-main needs a placeholder and row
  height handling in transcript files #119 owns.

### Fitting the iPhone column (Phase A, Mac-rendered checks)

- The card's diagram width is the screen less 68 pt (20 pt transcript row
  insets and the card's 14 pt inset, each side): 307 pt on a 375 pt iPhone,
  322 on 390, 334 on 402, and 252 under Display Zoom (320 pt screens).
- Compact layout (staggered texts, lines that bend round them, closer
  spacing, text wrapped at 150 pt, same font size) draws #281's flattened
  diagram about 298 pt wide, so it fits every iPhone at standard zoom.
- Under Display Zoom, #281 can't fit at full text size: its last layer
  (accepted, failed, uncertain, and the DELETE line) needs about 270 pt. It
  is turned down and scrolls sideways; the layouts tried share one 50 ms
  budget.
- Runs: `/tmp/kitmermaid-qa2.Gmjl/` keeps the first run (compact too wide at
  ~420 pt while lines were held straight; logs `snapshots-1.log`,
  `tests-1.log`, PNGs `snapshots-run1/`) and the correction rerun.
- Deferred polish: the branch-merge fixture keeps one avoidable crossing
  (Done/Failed). A transpose pass (neighbor swaps after the sweeps, with
  equal-cost rounds) was tried and removed: in `/tmp/kitmermaid-qa3.*` it
  removed no crossing in any fixture, standard or compact.
  Single edges between offset nodes curve in an S (queued → sending in the
  turned #281). Both need better ordering and straighter placement
  (Brandes–Köpf style), not narrow fixes.
