# Markdown: Mac and iPhone

Read an answer as one document, even when a paragraph leads into a chart,
a code sample or a diagram. Keep the same content, order and meaning on
both platforms. Adapt the type, spacing and controls to the available room.

The nine boards on `Kit/apple/flows/markdown` are exported to
[design/apple/flows/markdown.json](../../../design/apple/flows/markdown.json).
Each pairs a 556 pt Mac excerpt with a 370 pt iPhone excerpt. These are
examples, not fixed widths. Use the [transcript](transcript.md) column,
including its margins and the Mac full-width preference. The notes beside
the samples are for the designer, not part of the message.

## Reading a reply (01)

Use Mica text on the opaque reading surface. Paragraphs, headings, list
markers, quote rules and the outside of block cards start at the same edge.
Leave 10 pt between blocks. Don't multiply that gap for blank source lines.
Keep deliberate line breaks; a soft break in prose is a space.

| At standard text size, in points | Mac | iPhone |
|---|---:|---:|
| Body size / line height | 14 / 21 | 16 / 24 |
| H1, H2, H3–6 (semibold) | 20, 17, 15 | 20, 18, 16 |
| Extra space before a heading | 4 | 4 |
| List item gap / marker to text | 8 / 10 | 6 / 8 |
| Code size / line height | 12 / 18 | 12 / 18 |

- Use the interface font for prose and Mica mono for code. Keep all six
  heading levels for accessibility and section navigation even when sizes
  coincide. A compact summary in a tool well uses body-sized headings.
- Strong text adds weight, emphasis adds italics and deletion strikes
  through the words. Preserve combinations. Inline code has a quiet raised
  fill behind the run, not a button. Keep punctuation outside the fill.
- Accent web, file and session links. Underline on Mac hover. Don't turn
  examples inside code into links. See [Links and media](transcript.md#links-and-media)
  for destinations, menus and unavailable files.
- Keep an ordered list's starting number. Align wrapped lines and nested
  blocks with the item's text, not its marker. Task boxes report the
  source state; clicking one doesn't change the answer.
- Quote with a 2 pt vertical rule, 12 pt gap and quieter text. Preserve
  child blocks. A thematic break is a single horizontal hairline.
- A supported image on a line by itself fits within the column without
  cropping or stretching. Use 8 pt corners and the alt text for VoiceOver.
  Keep a text alternative for inline or unavailable images. Render raw
  HTML as text (a code block for block HTML), never as a live page.

[Markdown file previews](../../features/markdown-files.md) reuse the block
styles. Only a file can start with a front matter properties card: muted
keys up to a third of the width, wrapping values, mono for nested YAML.
On iPhone a document has more hierarchy than a message: 26/32 and 20/26
bold, then 17/22 semibold. Keep preview annotations tied to source lines.

## Tables and callouts (02)

- Honour column alignment. Use a semibold header and keep empty cells in
  their columns. A wide table scrolls inside the answer, never taking
  neighbouring paragraphs with it.
- **Mac:** equal columns at least 180 pt wide. Wrap and top-align contents
  with 10 pt insets. Use the tallest cell for row height. Give the header
  a raised fill, separate rows with hairlines and round the outside by 8 pt.
- **iPhone:** use natural column widths with 15 pt type, 16 pt between
  columns and 8 pt between rows. Use just the rule below the header.
- Recognise the five GitHub alerts. **Note** (info) and **Important**
  (circled exclamation) use accent, **Tip** (bulb) success, **Warning**
  (triangle) warning and **Caution** (octagon) danger. Keep the kind even
  with a title; separate the two with a middle dot. An unknown kind stays
  in the quote. These are authored text, not dismissible app notices.
- **Mac:** 14 pt icon, 13 pt semibold heading, light tint and quiet outline.
  Inset 16 pt horizontally, 12 above and 14 below. **iPhone:** 15 pt
  semibold heading, raised fill and a 2 pt leading colour rule, inset 12
  horizontally and 10 vertically. On both leave 6 pt before the Markdown body.

## Code and diffs (03)

Use a quiet raised card with 12 pt corners for code, figures and Mermaid.
Keep controls in the card, not in the paragraph. Use semantic colours in
both themes. Syntax highlighting changes ink, not layout. Display plain
code while highlighting or when no grammar matches. Preserve indentation,
blank lines and source order.

- **Mac:** show the language when known, **Wrap** and **Copy**. Start
  wrapped unless the source contains box drawing. Indent continuations
  two columns beyond the line's indentation, capped at half the card. Break
  a long token if necessary. With Wrap off, scroll sideways. Remember the
  choice separately for each block until the view closes.
- **iPhone:** in Chat omit the language toolbar. Scroll source lines
  sideways within the card. Long-press for **Copy Code**.
- Copy code without fences, controls or visual line breaks. Whole-message
  copy still uses the [message copy rules](transcript.md).
- In a unified diff or patch, mute the hunk heading. Keep context on the
  plain fill. Carry the success or danger wash across the entire addition
  or deletion, including continuations. Keep the sign on the first line.
  A diff inside Markdown doesn't become an editable review surface.

## Figures (04–06)

Use the [figure grammar](../../figures.md) and the same native drawing on
both platforms. Respect source order, labels, units, precision and author
emphasis. Don't choose a winner, sort values or infer completion. Use
monospaced digits. Keep notes muted. A highlighted row or column isn't a
button. Expose labels, values and states in reading order, not just ink
colours or a series of unlabelled shapes.

On Mac show the title or kind in a muted uppercase header with **Copy**.
Inset the body 20 pt horizontally, 18 above and 20 below. On iPhone show
only a supplied title, in 12 pt mono, and offer **Copy** on long press.
Inset the body 14 pt horizontally, 8 above and 10 below. Both copy the
whole figure fence, including attributes. Use 13/12 pt labels/notes on
Mac and 14/13 pt on iPhone. Show a clipped label in full on Mac hover.

### Measurements (04)

- **stat:** 26 pt semibold values over 12 pt labels. Move from a row to
  two columns to one before cutting a number. A value longer than 16
  characters uses the smaller size and wraps. A sparkline has a muted
  line, soft fill and accent endpoint.
- **bars:** align labels, 6 pt tracks, values and optional percentages.
  Use a shared scale. Keep at least 64 pt for the track. Shorten labels
  before numbers. With a highlighted row, mute the other bars.
- **meter:** a single ratio fills its track. For multiple targets align
  the target ticks at 80% of each track. Keep the actual and target
  visible when the bar hits its limit. An overrun takes warning colour.
- **stack:** 8 pt segmented tracks, 2 pt gaps, a trailing total and one
  legend in segment order. Keep at least 96 pt for the track. Use shares
  by default; on a shared scale compare totals by length.
- **delta:** align signed changes or before and after columns. Separate
  a supplied total with a rule. Colour improvement and regression only
  when the author specifies which direction is better. Keep the sign.

### Progress and structure (05)

- **timeline:** a 1 pt rail connects filled past dots, the current accent
  dot with a halo and hollow upcoming dots. Cap the date lane at 128 pt on
  Mac and 88 pt on iPhone. Wrap detail under the event, not the date.
- **steps:** 20 pt numbered circles on a rail. Completed steps have checks;
  retain the number on the accent current step and quieter upcoming steps.
- **checklist:** 16 pt boxes without a rail. Mute finished tasks, tint the
  task in hand and indent children 26 pt. Keep the parent's own state.
- **tree:** 22 pt rows with vertical guides every 16 pt. Align trailing
  notes. Several paths can be highlighted.

### Choices and properties (06)

- **compare:** centre options, keep criteria leading and tint the preferred
  column as a band. Use a check for yes and muted dash for no. Scroll the
  whole grid on Mac. On iPhone pin the criteria column (up to 140 pt)
  while options scroll. Use a 30 pt header and 32 pt rows on iPhone.
- **decision:** put status and date above the options. A filled dot marks
  the choice, a cross a ruled-out option and a ring an alternative. Keep
  reasons beside their options and the closing note below a rule.
- **score:** 9 pt dots at 5 pt intervals between dots. Draw half scores
  with a half fill and include the written rating and common denominator.
- **spec:** a muted key column up to 180 pt. Wrap values and notes in the
  other column. Accent the highlighted value.

## Mermaid (07–08)

Use Kit's [supported Mermaid subset](../../features/mermaid.md) and native
[Apple layout](../../adrs/0092-lay-out-mermaid-diagrams-for-the-apple-clients.md).
Measure labels in the interface font, wrap before scaling, route curves
clear of text and give each arrow its own head. Put edge text on a plate
the colour of the card. Resolve strokes, fills and labels from the theme.
Don't execute embedded actions or let a diagram override the app palette.

- **Flowchart:** retain node shapes and frame subgraphs. **Sequence:**
  align participant headers over lifelines. Keep message order and the
  distinction between calls and dashed returns.
- **State:** rounded states, solid start and ringed end, diamonds for
  choices and bars for forks and joins. Keep transitions with their labels.
- **Class and ER:** keep names and members inside their boxes, with
  relationship labels and endpoint notation on the connections.
- **Mindmap:** keep parent and child branches legible. **Pie:** pair slices
  with labels and values. **Gantt:** align tasks and milestones to time.
  **Timeline:** group events by period. These follow Mermaid syntax, not
  the similarly named figure fences.

### Inline (07)

Start fitted. **−**, **+** and **Fit** change the drawing, never the card
height or reading position. Copy the diagram source, not a picture. Expose
the diagram kind, title when present, source and named controls to VoiceOver.

- **Mac:** retain source direction. Pinch to zoom and Space-drag to pan.
  Scrolling still moves the transcript. Open in a tab beside Agent for
  more room, **Copy Image** or PNG export.
- **iPhone:** try turning an over-wide sideways graph downward, then try
  tighter spacing and earlier label wraps before scaling. A sequence stays
  vertical. Cap the inline drawing viewport at 440 pt. Pinch to zoom and
  pan with two fingers. One finger scrolls Chat. Give controls 44 pt
  targets. Long-press to copy. Open full screen in the source direction.

### Inspect a part (08)

In a session that accepts comments, offer **Annotate** inline and in the
Mac diagram tab, and in the iPhone full-screen viewer. Preview a part on
hover. Click or tap to select the smallest enclosing part or an unambiguous
nearby line. Keep the accent outline attached through pan and zoom. Show
the target summary before the comment field. Typing and dictation share
that field. **Cancel** discards the draft; **Comment** queues it above the
composer for the next message. See [review](review.md) for sending. Leaving
the viewer returns to the same place in the transcript.

## Streaming and fallback (09)

1. An unfinished figure or Mermaid fence reserves a quiet placeholder.
   Don't flash partial source or a parser error. Keep draft controls inert.
   Reduce Motion stops the pulse. Follow the [streaming rules](../../adrs/0100-stream-assistant-markdown-in-apple-transcripts.md).
2. Lay out a closed diagram off the main thread. Show Mica's arc while
   waiting for the first drawing. When resizing, keep the previous drawing
   until the new one is ready. Preserve the reader's anchor.
3. If a recognised block is malformed, unsupported or over budget, keep its
   source in a copyable code card. Leave 6 pt to a muted italic explanation:
   **Figure not drawn:** or **Diagram not drawn:** and the actual reason,
   12 pt on Mac or 13 pt on iPhone. Let it wrap. Omit Wrap, Open, zoom and
   annotation. Don't fail the turn or interrupt the next paragraph.
4. An unknown fence language is ordinary code, not a failed figure.
