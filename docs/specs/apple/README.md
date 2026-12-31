# Apple app specs

What the Mac and iPhone apps do, one area per file, written as the behaviour
to build and test against. Each spec's boards are a page under
`Kit/apple/flows/` in Vellum, exported to
[design/apple/flows/](../../../design/apple/flows/). The visual design they
follow is [ADR 0103](../../adrs/0103-draw-the-apple-apps-with-mica-components.md).

## One design for both apps

Use one shared component for the same content or action across every flow.
Keep its styling, labels, states and behaviour together in Vellum and in
`KitShared`. Adapt to measured space, text size and available input, not the
platform name. A narrow Mac tile should reflow like an equally wide phone.
Native navigation, system controls and gestures can differ where needed;
document the reason rather than maintaining a second version of the content.

In a row of action buttons, place the primary action on the right.

For loading content, use skeletons rather than spinners. Reserve the final
layout and replace placeholders in place as content arrives. Skip skeletons
for instant loads and keep existing content visible during refresh.

### Copy feedback

On Mac and iPhone, after a successful copy of selected text, sweep one
subtle accent glimmer across the visible selection over 350 ms. Clip it to
selected text on each line. Keep the text legible and preserve the native
selection, focus and scroll position. Don’t add a toast or replace the text.
With Reduce Motion, fade the highlight in place. Announce success once to
VoiceOver if the system hasn’t already done so. Never glimmer on failure.
[Copy Address](browser.md#agent-and-page-tools-03) uses the whole URL field
as the target. Copying an image or file is a separate action.

## Flows

| Area | Spec |
|---|---|
| Mac first run: provider sign-in, skipping setup and entering the workspace | [first-run.md](first-run.md) |
| Workspace: tiles, tabs, panes, losing the server | [workspace.md](workspace.md) |
| Diff: comparisons, opening comments, empty states and recovery | [diff.md](diff.md) |
| Review: commenting on lines and text, sending comments, changed lines | [review.md](review.md) |
| Interactions: questions, approvals and sign-ins that wait on you | [interactions.md](interactions.md) |
| Composer: writing, attachments, model, commands, shell, queue, dictation | [composer.md](composer.md) |
| Share to Kit: iPhone share sheet, drafts, sending and recovery | [share.md](share.md) |
| Command palette: search, arguments, choices and recovery | [palette.md](palette.md) |
| Session details: context, usage and MCP server status | [details.md](details.md) |
| Sessions: the sidebar and list, starting, renaming, forking and deleting | [sessions.md](sessions.md) |
| Servers and pairing: adding a server, SSH, device access and recovery | [servers.md](servers.md) |
| Transcript: reading replies, tool calls, message actions, participants and failures | [transcript.md](transcript.md) |
| Markdown: typography, tables, callouts, code, figures and Mermaid | [markdown.md](markdown.md) |
| Files: path search, source, Find, comments, previews and recovery | [files.md](files.md) |
| Notes: the shared scratchpad, autosave, conflict review and recovery | [notes.md](notes.md) |
| Shell: shared terminals, keyboard input, background tasks, logs and recovery | [shell.md](shell.md) |
| Browser: Mac tabs, agent actions, page comments, screenshots, downloads and iPhone links | [browser.md](browser.md) |
| Settings: appearance, workspace, updates, models and providers | [settings.md](settings.md) |
