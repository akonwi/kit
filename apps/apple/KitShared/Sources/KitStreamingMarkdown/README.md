# KitStreamingMarkdown

Streams an assistant reply into Markdown without reparsing the whole
document on every phrase, and without tying the reveal clock to a view.

```swift
let stream = MarkdownStream(links: .web)   // Configuration defaults to Kit's reading pace

stream.append("## Overview\n\nThis is **streaming")
stream.append(" Markdown**.\n")            // snapshots append only their new suffix
stream.finish()                            // no more input: drain, then settle on final Markdown
```

Feed it from any source. `append(_:)` takes a delta or the next snapshot
prefix, `finish()` says the source is done, `flush()` shows everything received
at once, and `interrupt()` keeps only what the reader has seen. `pause()` and
`resume()` stop and restart the reveal clock, which belongs to the stream, not
to a view, so recycling a row does not restart it. Set `revealsImmediately`
to clear the reveal backlog and bypass the clock for subsequent input. Kit
uses this mode for Reduce Motion and VoiceOver in live transcripts.

Read `stream.document` for the state: `source` (everything received),
`visibleCount` (characters revealed), `preview` (blocks to draw, plus a
`Pending` marker when a rich fence is still open), `figureLabel`, `ended`
(delivery complete) and `finished` (everything revealed).

Render with the host's own block views, so the stream never owns styling:

```swift
StreamingMarkdownView(stream: stream, color: theme.text) { blocks in
    MarkdownBlocks(blocks: blocks)
}
```

`StreamingMarkdownView` ticks only while prose is fading. With Reduce Motion
on, it draws the revealed text at full opacity. `stream.onParse` reports parse time, and
`stream.configuration` tunes the interval, phrase size, fade and catch-up.

## How the document develops

Delivery, reveal and rendering are independent. Delivered text waits in a
buffer; a beat reveals a phrase at a word boundary; the document keeps settled
blocks and reparses only a mutable tail. Anything that can change earlier
content (reference links, lists, fences, quotes) stays in the tail, and the
final parse is Kit's ordinary Markdown parser, so completed output is exactly
what a non-streaming renderer would show.

## Hosts

Kit's Mac and iPhone transcripts, and the Mac streaming playground, all use
this target. `StreamingDocument` `#include`s nothing app-specific: it depends
on `KitTranscript` (the shared Markdown projection) and `KitFigures`.
