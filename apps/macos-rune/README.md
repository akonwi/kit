# Kit for Mac, in Rune (MVP)

A first port of the Kit Mac app's main window to [Rune](https://github.com/anomalyco/rune),
built as a Rune app in `apps/macos-rune` of a Kit worktree.

This is an experiment, not a maintained client. It talks to a real Kit Server
over the published session API, but it covers only the surfaces below.

## Covered

- **Launcher**: the empty state, with New session, a search over sessions and
  folders, and the Active and Recent lists.
- **New session**: a sheet with the working directory (typed or chosen in a
  folder dialog), an optional name, the model, the thinking level and
  Temporary session. It creates the session on the server and opens it.
- **Sidebar**: open sessions as side tabs, each with its child sessions
  beneath it and its running, waiting or finished status; the connection
  status sits at the foot.
- **Session tile**: the Agent tab and file tabs. No browser or terminal tabs,
  and one tile only.
- **Transcript**: user messages, prose and thinking as Markdown, and tool
  calls grouped into expandable rows. It reads `GET /v1/sessions/{id}`,
  follows the event stream from the snapshot's cursor, and reads a new
  snapshot for each page of events the last one doesn't include, so it
  applies no event itself. A snapshot older than the one on screen is
  dropped. It sticks to the bottom while messages arrive, and rows are
  virtualised.
- **Composer**: sends a prompt, queues one behind a running turn, and stops
  the running turn.
- **File tabs**: `+` or ⌘O opens a palette over the session's file index; a
  file a tool call names opens from its row. Markdown files show a preview,
  other files monospaced text.
- **Interaction dock**: confirm, select and input requests above the
  composer, with the keys the design gives them. Any other kind can only be
  cancelled.

⌘N starts a new session, ⌘T shows the launcher and ⌘W closes the front tab.

The look follows the Kit App Paper file: "4 · Empty · no open session",
"5 · Active session · side tabs", "6 · New session · form" and "Explore ·
interaction dock". The window frame is Liquid Glass under the frame colour
([ADR 0064](../../docs/adrs/0064-draw-the-macos-window-frame-on-liquid-glass.md)),
opaque under Reduce Transparency. Light and dark follow the system.

## Not covered yet

- Guided interactions, and any kind beyond confirm, select and input.
- Splitting a session into tiles, top tabs, the Scratchpad and Diff tabs, and
  subagent cards in the transcript.
- The session bar's branch, pull request and status items.
- Message paging (the snapshot's latest page only), search, annotations,
  attachments, slash commands and prompt commands.
- A server picker: it connects to the local server registered in
  `$KIT_HOME/run/server.json` (default `~/.kit`).

## Build and run

```sh
cd apps/macos-rune
cargo run
```

A Kit Server must be running for the same home (`kit server` or the Kit app),
and this build must speak its protocol version. The client reads the URL,
instance id and protocol version from `run/server.json` and the bearer token
from `run/server.token`.

Debug builds include Rune's headless tooling, which is how this MVP is checked
in a terminal:

```sh
# one frame, no window
cargo run -- --snap /tmp/kit-mvp.png

# replay clicks against the live server, dump the element tree
cargo run -- --script /tmp/tap.json --frames 360 --realtime --tree /tmp/tree.json

# a design fixture instead of the server: session, launcher, new-session,
# confirm, select, input or unsupported
cargo run -- --scene session --size 1440x900 --theme dark --snap /tmp/kit-mvp.png

cargo test
```

## The local Rune source

`Cargo.toml` points at `.rune-src/`, a git-ignored clone of Rune, instead of a
git dependency. Cargo's git source could not resolve several Rune workspace
packages (`rune`, `rune-core`, `rune-kit`, ...) from
`https://github.com/anomalyco/rune`, while it resolved others from the same
repo; a path dependency also needed a few `default-features = false` entries
in Rune's workspace manifest to line up. `.rune-src` carries both workarounds
so the MVP builds today.

To rebuild from scratch:

```sh
git clone --local ~/.cargo/git/checkouts/rune-*/<rev> .rune-src
# then re-apply the workspace `default-features = false` entries
```

Replacing this with a pinned git dependency is a follow-up once the Cargo
resolution issue is understood.

## Layout

- `src/client.rs`: blocking Kit API client, server discovery, SSE stream.
- `src/models.rs`: the API records this client reads.
- `src/worker.rs`: the dispatcher thread, four request threads behind a
  bounded queue, and one event-stream thread per open session.
- `src/state.rs`: UI state and transitions.
- `src/transcript.rs`: messages into transcript rows, and how each tool call reads.
- `src/theme.rs`, `src/icons.rs`: the Kit palette and type, and the icons.
- `src/fixtures.rs`: the design scenes `--scene` shows without a server.
- `src/main.rs`: the Rune view and app wiring.

## Measurements so far

On an M3 Pro: a debug build of Rune, `rune-kit` and this app took 2m07s from
cold, and an incremental rebuild after a UI change took 5–31s. Rune's
workspace has 122 members. A 37-message transcript (925 layout nodes) rendered
in headless CPU mode at p95 13.6 ms per frame, with 13 of 359 frames over the
16.67 ms budget during load; a later run of the same transcript (1,487 layout
nodes) hit p99 42 ms with 42 of 239 frames over budget. Headless CPU numbers
are not the GPU path, but the layout and Markdown cost they show is real and
is the first thing to profile. Virtualising the transcript rows with
`virtual_rows` took a 310-message session's worst frame from 16.7 s (a beachball)
to 180 ms, with p95 21.8 ms and 6 of 119 frames over budget. Those numbers
predate the Paper redesign. After it, opening a long live session in the same
headless mode ran at p95 19.0 ms with a worst frame of 198 ms and 24 of 419
frames over budget.
