# Skills

Skills are Markdown instruction bundles that Kit advertises to the model and loads on demand through `activate_skill`.

## Discovery locations and precedence

For each session runtime, Kit discovers skills in this order:

1. the embedded, reserved `kit-customization` and `kit-figures` skills, and the
   embedded [`rex`](#the-rex-skill) and [`kit-browser`](#the-browser-skill)
   skills where they apply;
2. user-global skill directories under the resolved Kit home's `skills/` directory; and
3. project skill directories under `<session-cwd>/.agents/skills/`.

The default global directory is `~/.kit/skills/`. `KIT_HOME` changes that
location; set it to an explicit isolated directory for development and tests.
Project discovery uses the session's explicit cwd and never process-global cwd.

The first definition of a name wins. A project skill cannot override a global skill, and no filesystem skill can override `kit-customization` or `kit-figures`. Omitted collisions produce reload diagnostics.

## The Rex skill

When the Kit server's machine has [Rex](https://www.superlogical.com/rex/docs),
Kit also offers a built-in `rex` skill. Kit looks for the `rex` command in
`REX_BIN_DIR`, then on `PATH`, then where Rex.app installs it, then in
`/usr/local/bin` and `/usr/bin`, where Rex installs it on Linux, each time a
session loads or reloads, and runs nothing to do so.

The skill tells the model where `rex` is and to follow the guide that
`rex skill show` prints, which matches the installed Rex. It adds what's
different for Kit: the model's commands run on the Kit server rather than in a
Rex pane, so it ignores inherited `REX_SESSION` and `REX_BLOCK`, opens panes
without taking focus, and passes the variables a pane needs explicitly. For a
long job the model only needs to hear the end of, it points the model at
[background tasks](background-tasks.md) instead of a pane.

A user or project skill named `rex` replaces Kit's, with an informational
reload diagnostic.

## The browser skill

While the macOS app shows a session, it hosts the in-app browser's tools
(`browser__tabs`, `browser__navigate`, `browser__snapshot`, `browser__act`,
and `browser__screenshot`; see
[ADR 0051](../adrs/0051-let-attached-clients-host-session-plugins.md#the-macos-browser-plugin)).
While all five are connected, Kit also offers the built-in `kit-browser`
skill. It covers when to use the browser instead of curl or fetching, the
snapshot→act loop, screenshots, the user's tabs and sign-ins, untrusted pages,
downloads, and showing the user what was done.

The skill appears in the model's catalog when the app connects and leaves it
when the app disconnects, with no reload. Subagents that receive the browser
tools get it too. Asking `activate_skill` for it while the tools aren't
connected returns a message saying it isn't available.

A user or project skill named `kit-browser` replaces Kit's, with an
informational reload diagnostic, and is offered all the time like any other
skill.

## Directory and file format

A skill is a directory containing an exact `SKILL.md` file. Discovery recursively visits ordinary subdirectories in deterministic name order, skipping hidden directories, `node_modules`, and symlinks. Once a directory containing `SKILL.md` is found, Kit treats it as a skill root and does not recurse below it.

A discovered `SKILL.md` uses YAML frontmatter:

```markdown
---
name: review
description: Review recent code changes for correctness
disable-model-invocation: false
---

# Review instructions
...
```

`name` defaults to the skill directory's name and must match that directory. Names use lowercase letters, digits, and single hyphens. `description` is required. Setting `disable-model-invocation: true` keeps the skill out of the model-visible catalog.

The catalog contains each visible skill's absolute `SKILL.md` location. When activated, Kit returns the complete file. Relative paths in its instructions are resolved against the skill directory.

## Lifecycle and diagnostics

Discovery occurs when a session runtime is first loaded and on explicit reload. Only the listing of `kit-browser` changes between reloads, as the browser tools come and go. Add, remove, or edit skills, then run **reload** from the native command palette, or have the model call `reload_session`, to update both the advertised catalog and `activate_skill` atomically ([Reloading a session](./session-reload.md)). Reload remains available during active work; an in-flight provider request keeps its captured catalog and the next request uses the replacement. Changing the session cwd retargets relative filesystem tools but does not implicitly replace the skill registry; reload after moving when project skills from the destination should apply.

Unreadable, malformed, invalid, duplicate, reserved, oversized, escaped, and over-limit definitions are omitted with bounded structured diagnostics. One skill file is limited to 256 KiB, a registry to 128 skills including the embedded skills, and the model-visible catalog to 256 KiB.
