# ADR 0101: Host Authoritative Remote Terminals in the Go Server with `libghostty-vt`

## Status

Accepted

## Context

Kit's maintained clients (macOS, iPhone, and CLI) need interactive terminal tabs
that run on the Kit Server's host rather than only on the client machine. A
terminal should survive client disconnects, render accurately when a new or
reconnecting client attaches, support multiple clients watching or typing into
the same shell simultaneously, and allow optional future inspection of terminal
output by agents.

Raw byte ring-buffer replay cannot reliably reconstruct terminal state after a
long-running session: alternate screens, DEC private modes, scroll regions,
cursor position, and wrapped lines drift or corrupt across reconnects and
different client sizes.

The Kit release build already uses `CGO_ENABLED=1` for `apps/cli`'s
tree-sitter grammars. `go.mitchellh.com/libghostty` provides Go bindings to
`libghostty-vt` with static linkage and only `libc` as a runtime dependency,
and Kit's macOS client already uses `libghostty-vt` behind `TerminalTransport`
and `TerminalVtView`.

## Decision

### 1. Server-authoritative terminal domain (`internal/terminal`)

The Go server owns interactive terminal lifecycles in a dedicated
`internal/terminal` package:

- Each terminal owns one PTY process and one `libghostty-vt` instance wrapped
  behind a narrow internal interface so `go-libghostty` API churn stays confined
  to a single package.
- Server-side terminals are scoped to a Kit session, created with an explicit
  working directory, optional initial dimensions, and optional initial command.
- The server tracks terminal metadata: `id`, `sessionId`, `title` (OSC 0/2),
  `directory` (OSC 7), `columns`, `lines`, `hasForegroundProcess`, `running`,
  `exitStatus`, and `createdAt`.
- A bounded goroutine per terminal reads PTY output, feeds bytes into the
  server's `libghostty-vt` instance under serialized session mutation, and fans
  out raw output frames to all attached clients.
- When a terminal closes or the server shuts down, the PTY is terminated
  cleanly and resources are released deterministically.

### 2. Multi-client attach via canonical snapshot + live stream

Clients attach to a server terminal over a bidirectional WebSocket (using
`github.com/coder/websocket`):

- On attach, the server acquires a consistent point-in-time snapshot from its
  `libghostty-vt` instance using the VT formatter (preserving screen content,
  attributes, colors, cursor position, alternate-screen state, and relevant DEC
  modes) together with current metadata, and sends it before streaming live
  output bytes.
- Clients feed the snapshot directly into their local `TerminalVtGrid` /
  `TerminalVtView`, avoiding a second renderer or protocol-specific cell format.
- Multiple clients may attach to the same terminal concurrently. Input from
  attached clients is serialized into the PTY; output fans out through bounded
  per-client queues (slow consumers receive a fresh snapshot or disconnect cleanly
  rather than blocking the PTY reader).
- Resize requests carry client dimensions. The terminal resizes to the most
  recently active attaching/resizing client (last-writer-wins) and broadcasts
  the resulting dimensions to all other attached clients.

### 3. Session API contract

Follow `docs/api-development.md` for lifecycle operations in `api/contract`,
`internal/httpapi`, `api/kit-session.openapi.json`, the public Go client, and
the Swift client:

- `GET /sessions/{sessionId}/terminals` — list terminals for a session.
- `POST /sessions/{sessionId}/terminals` — create a terminal.
- `DELETE /sessions/{sessionId}/terminals/{terminalId}` — close a terminal.
- `GET /sessions/{sessionId}/terminals/{terminalId}/attach` — WebSocket upgrade
  for snapshot, live output, input, resize, and metadata updates.

### 4. Client transport

The macOS app implements `RemotePtyTransport: TerminalTransport` over the
generated/typed session client and attaches it to the existing
`InteractiveTerminalView` and `TerminalVtView`. Local PTY terminals continue
to share the same `TerminalTransport` boundary.

### 5. Build and CGO boundary

The root server Go module links `libghostty-vt` statically via `pkg-config`
using `go.mitchellh.com/libghostty`, built with `CGO_ENABLED=1` and a pinned
Ghostty commit and Zig version. Cross-compilation targets Linux and macOS
using `zig cc` and `zig c++` as documented by `go-libghostty`.

## Consequences

- Reconnecting clients and late-joining second clients (e.g., iPhone or CLI
  attaching to a Mac-created terminal) receive accurate screen state, modes,
  and cursor position immediately.
- All `go.mitchellh.com/libghostty` calls remain isolated in
  `internal/terminal`, limiting risk while the upstream Go API stabilizes.
- The server build pipeline requires a pinned `libghostty-vt` static library
  (via Zig / `pkg-config`) and `CGO_ENABLED=1` for server releases.
- Future agent tools can read formatted plain-text or VT snapshots from the
  same `internal/terminal` manager without spawning a second emulator.

## Alternatives considered

- **Pure Go raw PTY byte ring-buffer relay**: avoids adding `libghostty-vt` to
  the root Go module, but cannot reconstruct alternate screens, modes, or
  clean snapshots for reconnecting or multi-client viewers.
- **Custom structured cell-grid wire protocol**: duplicates `libghostty-vt`'s
  renderer state over the wire and adds a second rendering path in clients,
  whereas VT-formatted snapshots reuse every client's existing VT emulator.
