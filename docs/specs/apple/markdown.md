# Markdown: Mac and iPhone

Read an answer as one document, even when a paragraph leads into a chart,
a code sample or a diagram. Keep the same content, order and meaning on
both platforms. Use one set of shared Markdown views and styles. At the same
width and theme, a narrow Mac tile and Chat render the same blocks with the
same actions, each at its platform's [text size](#reading-a-reply-01).
Reflow on measurement, never on a platform check. Keep native
navigation and gesture handling outside the renderer.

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

At standard size, use 12/18 pt code. On iPhone use 16/24 pt body text and
semibold 20, 18 and 16 pt headings for H1, H2 and H3–6. The Mac uses 14 pt
body text with 5 pt between lines, and 20, 17 and 15 pt headings. Its excerpts
on these boards draw body text at 16 pt; build it at 14. Leave 4 pt extra above
headings, 6 pt between list items and 8 pt between marker and text.
Respect the reader’s text size and remeasure rather than clipping.

- Use the interface font for prose and Mica mono for code. Keep all six
  heading levels for accessibility and section navigation even when sizes
  coincide. A compact summary in a tool well uses body-sized headings.
- Strong text adds weight, emphasis adds italics and deletion strikes
  through the words. Preserve combinations. Inline code has a quiet raised
  fill behind the run, not a button. Keep punctuation outside the fill.
- Accent web, file and session links. Underline on hover. Don't turn
  examples inside code into links. See [Links and media](transcript.md#links-and-media)
  for destinations, menus and unavailable files.
- Keep an ordered list's starting number. Align wrapped lines and nested
  blocks with the item's text, not its marker.
- Use the same read-only `MarkdownCheckbox` for inline tasks and checklist
  figures: 16 pt square, 4 pt corners and a 1 pt muted outline. For `[x]`,
  fill the box with muted ink and centre a 12 pt contrasting check. Leave
  `[ ]` empty. Inline, centre the box on the first line in place of the
  bullet. Keep body type for both. Indent subtasks to the parent’s text
  and align continuations with the subtask text. Announce each task’s
  state without offering a toggle. Only a fenced `checklist` gets the
  figure card and toolbar (05).
- Quote with a 2 pt vertical rule, 12 pt gap and quieter text. Preserve
  child blocks. A thematic break is a single horizontal hairline.
- A supported image on a line by itself fits within the column without
  cropping or stretching. Use 8 pt corners and the alt text for VoiceOver.
  Keep a text alternative for inline or unavailable images. Render raw
  HTML as text (a code block for block HTML), never as a live page.

[Markdown file previews](../../features/markdown-files.md) reuse the block
styles. Only a file can start with a front matter properties card: muted
keys up to a third of the width, wrapping values, mono for nested YAML.
A document has more hierarchy than a message: 26/32 and 20/26
bold, then 17/22 semibold. Keep preview annotations tied to source lines.

## Tables and callouts (02)

- Honour column alignment. Use a semibold header and keep empty cells in
  their columns. A wide table scrolls inside the answer, never taking
  neighbouring paragraphs with it.
- Use 15 pt text, a tinted header, row hairlines, a quiet border and 8 pt
  outside corners. Inset cells 10 pt and top-align them. Measure each column
  across all rows, share available room, then wrap prose to fit. Keep numbers
  and short labels intact. If that still needs more space, scroll the table
  horizontally. A row is as tall as its tallest cell.
- Recognise the five GitHub alerts. **Note** (info) and **Important**
  (circled exclamation) use accent, **Tip** (bulb) success, **Warning**
  (triangle) warning and **Caution** (octagon) danger. Keep the kind even
  with a title; separate the two with a middle dot. An unknown kind stays
  in the quote. These are authored text, not dismissible app notices.
- Use a 15 pt icon and 14 pt semibold heading in the alert colour. Put
  both on a light tint with a quiet outline and 8 pt corners. Inset 16 pt
  horizontally, 12 above and 14 below. Leave 6 pt before the Markdown body.

## Code and diffs (03)

Use a quiet raised card with 12 pt corners for code, figures and Mermaid.
Keep controls in the card, not in the paragraph. Use semantic colours in
both themes. Syntax highlighting changes ink, not layout. Display plain
code while highlighting or when no grammar matches. Preserve indentation,
blank lines and source order.

- On code, figure, diagram and fallback cards, hide **Copy** at rest.
  Reveal it while the pointer is over the card or the action has keyboard
  focus. Reserve its space so nothing shifts. Keep the action available to
  VoiceOver and in the touch long-press menu. Board 04 shows the first
  Mac figure hovered and the others at rest.
- Show **Wrap** in the code header, and no language name; the boards still
  draw one. Start wrapped except for box drawings. Indent continuations two columns
  beyond the source indentation, capped at half the card. Break a long token
  if necessary. With Wrap off, scroll sideways. Remember the choice for each
  block until the view closes. Long-press for **Copy Code** on touch.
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

Show the title or kind in 12 pt muted mono with **Copy**. Inset the body
14 pt horizontally, 8 above and 10 below. Copy takes the whole figure
fence, including attributes. Long press offers the same action. Use 14 pt
labels and 13 pt notes. Task, step and event titles are 15 pt on iPhone and
14 pt on Mac, so they never exceed its body text. Reveal truncated labels on
hover and expose the complete label to VoiceOver.

Size columns to what they hold, with labels at least 78 pt wide so charts in
one reply start together. Where a chart can't keep its track beside its
label and value, put them over it; the boards don't draw this.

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
  dot with a halo and hollow upcoming dots. Cap the date lane at the smaller
  of 128 pt and a quarter of the available width. Wrap detail under the
  event, not the date.
- **steps:** 20 pt numbered circles on a rail. Completed steps have checks;
  retain the number on the accent current step and quieter upcoming steps.
- **checklist:** 16 pt boxes without a rail. Mute finished tasks, tint the
  task in hand and indent children 26 pt. Keep the parent's own state.
- **tree:** 22 pt rows with vertical guides every 16 pt. Align trailing
  notes. Several paths can be highlighted.

### Choices and properties (06)

- **compare:** centre options, keep criteria leading and tint the preferred
  column as a band. Use a check for yes and muted dash for no. If the grid
  overflows, pin the criteria column (up to 140 pt) while options scroll. On
  iPhone, shade each edge that has more options past it, so the scroll shows
  even where no column is cut. Use a 30 pt
  header and 32 pt rows at standard size.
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

- Try the source direction first. If it overflows, try downward flow,
  then tighter spacing and earlier label wraps, then scale to fit. Keep
  sequences vertical. Cap the inline drawing viewport at 440 pt.
- Keep zoom, Fit, Annotate, Open and Copy in the same order. Use 44 pt
  targets. If the toolbar cannot fit, keep Open and move the rest into
  More. Pinch to zoom. Pan with Space-drag or two fingers on a touchscreen.
  Wheel scrolling and one-finger swipes stay with the transcript.
- Open the original direction in a tab beside Agent or a full-screen
  viewer in Chat. Offer image copy and PNG export from the viewer.
- Give the Mac viewer the card's toolbar without Open, and a More menu with
  **Actual Size**, **Copy Image** and **Save As…**. Put it on the header
  beside the diagram's kind and size, without the glass group board 08
  draws, as in the other panes.

### Inspect a part (08)

In a session that accepts comments, offer **Annotate** both inline and
in the viewer. On iPhone the inline button opens the viewer ready to pick a
part, since taps and swipes on the card belong to the transcript. Preview a part on hover. Click or tap to select the smallest
enclosing part or an unambiguous nearby line. Keep the accent outline
attached through pan and zoom. Show what the part is with the comment field.
On Mac, name its kind and words above the field, as in **State · Sending**.
On iPhone, write it in the [composer](review.md#comment-on-lines-iphone-1),
whose placeholder names it, as in **Comment on Sending**. The waiting chip
shows the kind and words on both. Typing and dictation share that field.
Cancelling discards the draft; **Comment**, or Send on iPhone, queues it
above the composer for the next message. See [review](review.md) for
sending. Leaving the viewer returns to the same place in the transcript.

## Streaming and fallback (09)

1. An unfinished figure or Mermaid fence shows the shared skeleton.
   Don't flash partial source or a parser error. Keep draft controls inert.
   Reduce Motion stops the pulse. Follow the [streaming rules](../../adrs/0100-stream-assistant-markdown-in-apple-transcripts.md).
2. When the fence closes, keep the same skeleton, height, label and pulse
   through layout. Don't switch to a spinner or restart the animation.
   Prepare the drawing off the main thread and replace the skeleton directly
   with the finished content or fallback. On resize, keep the previous
   drawing until the new one is ready. Preserve the reader's anchor.
3. If a recognised block is malformed, unsupported or over budget, keep its
   source in a copyable code card. Leave 6 pt to a muted italic explanation:
   **Figure not drawn:** or **Diagram not drawn:** and the actual reason,
   13 pt on both. Let it wrap. Omit Wrap, Open, zoom and
   annotation. Don't fail the turn or interrupt the next paragraph.
4. An unknown fence language is ordinary code, not a failed figure.
