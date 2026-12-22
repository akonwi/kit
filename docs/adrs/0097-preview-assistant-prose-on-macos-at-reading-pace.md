# Preview assistant prose on macOS at a reading pace

The main conversation on macOS can show readable prose while an assistant
reply is in progress. A client may opt into a provisional, bounded draft
alongside its coalesced session watch. The draft is not a transcript message
and does not participate in selection, copying, annotations, or history.
Only fresh assistant messages on that watch are eligible. Reattachment and
replay do not animate old text.

The Mac reveals short groups of words on one clock. Each beat targets seven characters every 120 ms, respecting word boundaries.
New text fades from 20% opacity over 300 ms without animating geometry.
Reduce Motion disables the fade.
The preview uses the final body typography and adds the Markdown block
gap only when the next paragraph starts, limiting reflow on completion.
Only the active draft receives text updates; prior rows keep identity.
The draft keeps settled paragraphs and parses only the growing paragraph
on each beat that needs formatting. Headings, emphasis, and inline code
use the same native blocks as the final reply. Simple open spans can be
closed on a display copy; that copy never becomes transcript source.
Links stay inert and fenced content waits for the final reply. If the model completes
before a preview is shown, the reply appears in one step.

The authoritative final Markdown enters session state immediately. If the
same trailing reply has a visible preview and more prose to show, the Mac
keeps revealing it with one extra character per beat. This does not
extend Working. Latest skips catch-up. A different message, changed prefix
or new watch cancels it. The final view uses the same row identity and
Markdown renderer as a buffered reply. While following the
bottom, the transcript pins the start of the reply the first time its
measured draft or final row exceeds the viewport. It keeps that position
through final layout, unless the reader scrolls or resumes following with
Latest. The watch's default remains atomic, including for iPhone and
subagents.

The main macOS conversation's fixed-height thinking slot uses its own
75 ms interval and the same word boundaries. It keeps its muted inline Markdown
and shows only the latest thinking line. A new line replaces queued text
without blanking the visible slot. Working, errors, and other activity
states take over immediately; they are not paced.
