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
| `archive/*` | Earlier token and component experiments, kept for reference. Not the current system. |

## References

Captures of the shipped apps and the boards of the retired Paper files are in
the separate Vellum project **Kit references**, kept out of the repository for
size. The export also writes the leftover `reference/` assets here;
`.gitignore` leaves them out.
