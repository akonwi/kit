# Kit design

The design for Kit's Apple apps is the Vellum project **Kit**. Vellum's
library is where it changes; this folder is its export, committed with the
code that builds it. Don't edit these files by hand.

- Open it: `vellum open Kit`, or connect an agent from the repository root.
- Write it back after a change: `vellum export Kit design` from the repository
  root.
- Bring it into a library that doesn't have it: `vellum import design`.

`.agents/skills/design/SKILL.md` describes the design language in words; this
project holds its tokens, components and boards.

## Pages

| Page | What it holds |
|---|---|
| `apple/mica-forward` | The accepted design for the Mac and iPhone apps ([ADR 0103](../docs/adrs/0103-draw-the-apple-apps-with-mica-components.md)). |
| `apple/glass` | Where the apps use glass and how it's drawn ([ADR 0105](../docs/adrs/0105-choose-glass-by-surface.md)). Its native captures are in the library, not in this export. |
| `apple/flows/*` | User flows for the Mac and iPhone apps, one page per area, each board a step or state with its behaviour written above it. Built on `apple/mica-forward`. |
| `archive/*` | Earlier token and component experiments, kept for reference. Not the current system. |

`apple/mica-forward` builds on the Vellum project **Mica**, its foundations
and its Mac and iOS components, so a library needs Mica to draw it. The export
refers to Mica's own export in a Vellum checkout beside this one,
`../vellum/projects/mica`. `icons-mica/` holds Mica's icons for these boards.

## References

Captures of the shipped apps and the boards of the retired Paper files are in
the separate Vellum project **Kit references**, kept out of the repository for
size. The export also writes the leftover `reference/` assets here;
`.gitignore` leaves them out.
