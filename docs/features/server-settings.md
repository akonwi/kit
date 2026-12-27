# Server settings

The settings that govern what a Kit server does live in the server's
`$KIT_HOME/settings.json`. Clients read and change the settings in the table
through the session API. A client attached to a server on another machine changes that
server's settings, not its own.

| Setting | Key | Effect |
| --- | --- | --- |
| Default model | `defaultModel` | the model of a new session whose request names none |
| Compaction model | `compactionModel` | the model that summarizes context; see [compaction](compaction.md) |
| Model overrides | `modelOverrides` | per-model context windows; see [model overrides](model-overrides.md) |
| Prompt cache retention | `promptCacheRetention` | `short` or `long`; see [prompt caching](prompt-caching.md) |
| Claude Code configuration | `readClaudeConfigs` | whether to read `.claude/commands`; see [prompt commands](prompt-commands.md) |
| MCP code mode | `mcp.codeMode` | whether sessions with MCP servers get `codemode`; see [MCP code mode](mcp-code-mode.md) |

The server reads its settings each time it uses one, so a change needs no
restart. The default model applies to the next new session,
and prompt cache retention to the next request. Model overrides apply to
newly opened session runtimes or after a [reload](session-reload.md), and
`readClaudeConfigs` and `mcp.codeMode` when a runtime next loads or reloads.
The compaction model
applies when a session runtime next opens, such as after a server restart or a
model change. Editing the file by hand works the same way.

Client preferences in the same file, such as `theme`, `diffWrapLines`,
`diffLayout` (`unified` or `split`), and `workspacePanes` (`rex` or `tabs`;
see [workspace views in panes](workspace-views.md)), stay with each client. The server's
access settings under `server` are changed with `kit server expose` or by
editing the file, not through the API.

## MCP resource reactions

In the **server's** `$KIT_HOME/settings.json`, set `mcp.resourceReactions` to
`false` to stop subscribed resource updates from starting turns. This setting
is file-only. Keep any other keys already in the `mcp` object:

```json
{
  "mcp": {
    "resourceReactions": false
  }
}
```

Omit the key or set it to `true` to enable reactions. No session reload or
server restart is needed. If Kit can't read the setting or it isn't a boolean,
Kit leaves updates Inform-only until the setting can be read again.

When on, a resource update can start a context-only turn in an idle, loaded
session. Updates during an ordinary turn are available to its next model step.
If still unread at turn end, eligible updates are read together by a single
follow-up, behind any queued user prompt. Kit coalesces unread updates from the
same MCP server. Turning the setting off suppresses new admissions without
canceling a reaction that already started or losing the pending context.

To prevent a resource reaction from feeding itself, Kit holds updates that
arrive during that reaction until it settles. Those updates and batches that
arrive within two seconds after settlement are Inform-only, not delayed starts.
Only the current loaded session's subscriptions can wake it; updates are
untrusted resource metadata, and normal tool permissions and approvals apply.
See [ADR 0098](../adrs/0098-react-to-subscribed-mcp-resource-updates.md).

## Server settings API

The API names code mode `mcpCodeMode`, and reports it only while it's off, so
clients from before [ADR 0095](../adrs/0095-let-clients-ignore-members-they-dont-know.md),
which reject members they don't know, can still read the settings while it's
on, its default. Changing it keeps the file's other `mcp` members. A server
from before code mode doesn't report it either, so clients show it on there,
and turning it off fails.

## New sessions

A request to create a session may leave out its model and thinking level, and
`kit` and `kit -p` do when `--model` and `--thinking` aren't given. The server
then uses:

- **Model:** `defaultModel` when the catalog lists it and its provider has
  credentials, otherwise the first of `openai-codex/gpt-6.1-sol`,
  `openai/gpt-5.6-sol`, and `anthropic/claude-sonnet-4-6` with credentials,
  otherwise another model of
  the first of those providers with credentials, otherwise the first model in
  the [catalog](model-catalog.md) with credentials. With no credentials at all, creation fails
  with "no model is available; log in to a provider".
- **Thinking level:** the model's default.

Sessions that agents create with the `session` tool follow the same rules.

## Session API

| Operation | Purpose |
| --- | --- |
| `GET /v1/settings` | the settings, and the model and thinking level a new session would start with now |
| `PATCH /v1/settings` | change the settings the request carries and return the result |

A `PATCH` leaves absent fields unchanged. An empty string clears
`defaultModel` or `compactionModel`, and a model
override with a `contextWindow` of `0` is removed. Models must be in the
server's catalog, except when removing an override, and a server keeps at most
256 overrides. Other entries in the file are kept, and the file is replaced
atomically, through a symlink if it is one. A settings file the server can't
parse makes both operations report a conflict, with the reason in the
server's log, until it is fixed; new sessions meanwhile use the built-in
defaults.

Go clients use `Client.ServerSettings`, `UpdateServerSettings`, and
`SetModelContextWindow`.

## Clients

### Terminal client

`/settings` opens a dialog with two sections:

- **Server** (labeled with the attached server's name when it isn't this
  home's own): default model, compaction model, prompt cache retention, and
  Claude Code commands, read and changed through the API.
- **This terminal**: diff layout, diff line wrapping, opening views in Rex
  panes (shown only in Rex), and theme, saved in this client's own
  `settings.json`.

Each change saves at once. A row shows a spinner while it saves; if saving
fails, it keeps the last confirmed value and shows the reason beneath it. The
server's settings change one at a time: while one saves, the other server rows
wait.
Enter or Space changes the selected row, and ←/→ change a choice. The model
rows open a model picker in the same frame, where models whose provider has no
credentials are disabled, and the Theme row opens the theme picker, which
returns to Settings. When the server's settings can't be read, the Server
section shows why and `Ctrl+R` reloads; the terminal's preferences still work.
The Diff tab's Split/Unified button saves the layout too, as its Wrap button
saves wrapping.

The `/model` picker also edits context-window overrides on the attached server
with `Ctrl+O`.

### macOS app

Settings › Models reads and changes the server's default model, compaction
model, prompt cache retention, Claude Code commands, and context-window
overrides through the API. A failed change keeps the server's last settings
and shows the reason under the setting. New sessions start on the server's
default model, then the most recent session's model, then the server's own
choice. Diff layout and line wrapping are app preferences under Settings ›
Workspace, and every Diff pane follows them.
