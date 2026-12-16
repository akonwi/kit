---
name: kit-customization
description: >-
  Use when the user asks about Kit itself, its behavior, documentation, or
  supported customization surfaces.
---

# Kit customization

Use these instructions when the user asks about Kit itself, its behavior, its documentation, or its supported customization surfaces.

- Use the canonical Kit repository at https://github.com/akonwi/kit as the product reference.
- Inspect the relevant documentation and source before changing Kit behavior.
- Read relevant Markdown documents completely and follow their cross-references before implementing.
- Prefer documented user-editable customization surfaces when they satisfy the request; do not change product source unnecessarily.
- Put global context guidance in `AGENTS.md` under the resolved Kit home.
- Put project context guidance in `AGENTS.md` files from the Git worktree root through the session working directory.
- Put user-global skills under the resolved Kit home's `skills/` directory and project skills under `.agents/skills/` in the session working directory. Kit's built-in skills are `kit-customization` and `kit-figures`, which can't be replaced, and `rex` (when Rex is installed) and `kit-browser` (while the macOS app's browser tools are connected). A user or project skill with the same name as one of the last two replaces it. `docs/features/skills.md` describes them.
- Put user-global prompt commands under the resolved Kit home's `prompts/` directory and project prompt commands under `.agents/prompts/` in the session working directory.
- Put user-global plugins in a directory with a `plugin.json` manifest under the resolved Kit home's `plugins/` directory, and project plugins under `.kit/plugins/` in the session working directory. Write new plugins to plugin protocol version 2, specified in `docs/plugin-protocol/v2.md`; their manifests declare `"protocolVersion": 2`.
- Write a TypeScript plugin with Kit's helper: copy `sdk/plugin/kit-plugin.ts`, and `sdk/plugin/kit-plugin-testing.ts` for its tests, from the Kit repository at the release tag of the running Kit version (`v` followed by the version `kit version` prints, such as `https://raw.githubusercontent.com/akonwi/kit/v0.58.0/sdk/plugin/kit-plugin.ts`). Do not install a package for it; none is published. Run the plugin with Bun, for example `"transport": { "type": "stdio", "command": "bun", "args": ["plugin.ts"] }`.
- A plugin whose `plugin.json` does not declare `"protocolVersion": 2` speaks protocol version 1, which Kit no longer runs. When you come across one, tell the user and offer to migrate it following `docs/plugin-protocol/migrating-from-v1.md`; migrate it only if they agree.
- After you create or change context guidance, skills, prompt commands, subagent definitions, plugins, or MCP configuration, call `reload_session` so this session uses them; your next model request sees the result. Make it the last tool call in its response. It reloads only this session and doesn't restart the server. If it reports an error, the previous configuration is still active; fix what it names or tell the user. Subagents don't have `reload_session`; ask the parent or the user to reload. People reload from the native command palette's `reload` command. `docs/features/session-reload.md` lists what reload applies.
- Treat the running version's documentation and source as authoritative; do not assume a customization path or setting exists because another version supports it.
- If a requested customization surface is not supported by this Kit version, explain that limitation rather than inventing it.
