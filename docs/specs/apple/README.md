# Apple app specs

What the Mac and iPhone apps do, one area per file, written as the behaviour
to build and test against. Each spec's boards are a page under
`Kit/apple/flows/` in Vellum, exported to
[design/apple/flows/](../../../design/apple/flows/). The visual design they
follow is [ADR 0103](../../adrs/0103-draw-the-apple-apps-with-mica-components.md).

| Area | Spec |
|---|---|
| Workspace: tiles, tabs, panes, losing the server | [workspace.md](workspace.md) |
| Review: commenting on lines and text, sending comments, changed lines | [review.md](review.md) |
| Interactions: questions, approvals and sign-ins that wait on you | [interactions.md](interactions.md) |
| Composer: writing, attachments, model, commands, shell, queue, dictation | [composer.md](composer.md) |
| Sessions: the sidebar and list, starting, renaming, forking and deleting | [sessions.md](sessions.md) |
| Servers and pairing: adding a server, SSH, device access and recovery | [servers.md](servers.md) |
| Transcript: reading replies, tool calls, message actions, participants and failures | [transcript.md](transcript.md) |
| Markdown: typography, tables, callouts, code, figures and Mermaid | [markdown.md](markdown.md) |
