# Stream assistant Markdown in Apple transcripts

macOS and iPhone show a provisional Markdown reply in main and subagent
transcripts. The client keeps this draft separate from durable messages so it
can make progress visible without treating partial prose as history. The
server's completed message is authoritative. Existing watch consumers need not
opt into drafts, and no wire-protocol change is required.

Both apps use the same streaming parser, pacing model, and final Markdown
projection. The parser keeps stable blocks and reparses an unsettled tail so
that text can arrive in short phrases without a full parse on every beat.
Preview links and controls are inert. Code and rich blocks can appear as they
settle; an unfinished diagram or figure uses a placeholder. Standalone web
images use a shared resolver with loading and fallback states.

The preview keeps its message identity through completion. If a matching
reply has a short reveal backlog, it catches up without keeping the run busy;
Latest skips that backlog. The clients do not animate scroll geometry. While
following, the transcript shows an overflowing reply from its start instead of
chasing its bottom, and a reader who scrolls back keeps their place.

Reduce Motion shows the arriving text without fades or reveal delay. VoiceOver
gets a stable reply status in place of provisional content and can navigate
the durable reply as soon as it arrives. Thinking and tool activity retain
their own presentations.

The standalone macOS streaming playground shares the renderer but is available
only in its dedicated development build. It does not require a daemon.
