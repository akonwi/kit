# Research: moving `auth.json` into secure storage (Keychain)

Status: research only, uncommitted. Branch `explore/secure-auth-storage` at
`6a06aae0`. No product code changed; no daemon, keychain, or `~/.kit` access.

Markers: **[F]** is a fact read from this repository. **[H]** is a hypothesis or
outside knowledge that needs a probe on a real Mac or Linux host before it is
relied on.

## 000. Outcome

The user chose the shared development store and deferred the Keychain. It is
implemented as
[ADR 0102](../adrs/0102-share-credentials-among-development-homes.md):

- **Who shares.** A channel build's own home uses
  `~/.local/state/kit/credentials/{auth,mcp-auth}.json`.
- **Who doesn't.** Production, `KIT_HOME` homes, tests, and scratch
  `KIT_DEV_HOME` homes keep their own files.
- **No new variable.** Whether a home shares follows from the channel and
  the home.

The Keychain notes below remain for a later decision.

## 00. Keychain as the credential store (deferred)

This section supersedes the recommendations in §0, §0b, and §6.

### Goal

The user set the goal: credentials entered through Kit (`auth.json`,
`mcp-auth.json`) should be readable only by the Kit server, so agents can't
leak them into transcripts. The environment is out of scope. Dev servers
should share one login.

### Why the Keychain fits

The Keychain is the direct fix, and redaction is no longer needed.

- **Only the server is trusted.** The item's access list trusts only the
  signed server that created it. An agent's `cat`, `security
  find-generic-password`, or script is a different program, and it gets a
  system prompt that you deny [H: probe].
- **No plaintext anywhere.** There is no file to read, so there is no
  cross-home gap.
- **Redaction was weaker.** It is only exact-match, and it was a workaround
  for the file existing at all.

The earlier objections were about friction, not fit. Each has a contained
answer.

### Objections and their answers

- **No compare-and-swap in the Keychain.**
  - Keep today's lock file and revisions.
  - Swap only the read and write steps (`readAuthEntries` and
    `writeAuthEntries` in `internal/auth/store.go`) for one Keychain item
    per store holding the same JSON.
  - `List`, revisions, MCP tombstones, and the 1 MiB bound are unchanged.
- **A Keychain read on every model request.**
  - Keep a small non-secret generation number beside the lock and cache the
    decoded entries in memory.
  - Re-read the item only when the generation changes, after this or
    another server's login, logout, or refresh.
  - The cost per request stays one small file read, as today.
- **Prompts when the binary's signature changes.**
  - Kit Server.app is signed with a Developer ID, so its identity is stable
    and an update doesn't prompt [H].
  - The Homebrew/tarball `kit` is signed ad hoc, so it would prompt after
    each update unless the release signs the darwin `kit` with the Developer
    ID, or it stays on the file.
  - Dev builds need a stable signature (`codesign -s "Apple Development:
    …"` in the dev build) for the shared dev item to stop prompting [H].
- **Headless SSH has a locked keychain.** Rare on a personal Mac. Report a
  clear error such as "credential store locked"; there is no silent file
  fallback.
- **CGO.** The release is already built with CGO, so cgo
  `Security.framework` is fine. Builds without CGO, Linux, and `go test`
  use the file backend.

### Shape

**Backend selection**

| Build | Credential store |
| --- | --- |
| Production (Kit Server.app; Homebrew if signed) | Keychain item `com.akonwi.kit.credentials`, account = the home's absolute path, kinds `auth` and `mcp-auth` |
| Channel (dev) builds | One shared item `com.akonwi.kit.credentials.dev` |
| `KIT_DEV_CREDENTIALS=home` | That home's own store |
| Tests, Linux, builds without CGO | Files |

**Migration.** On the first start with the Keychain backend, import an
existing `auth.json`, read it back, then delete the file. A downgraded
server sees no file and reports "not logged in"; it fails safe and never
overwrites. If it then logs in, it writes a file, and the next newer server
imports that file again.

**Remaining dev-store exposure [H].** In dev, agents build Kit. An agent
that builds a modified `kit` and signs it with the same Apple Development
identity would be trusted by the shared dev item. The dev store is
therefore only as protected as that signing identity, whose private key is
itself a Keychain item that `codesign` may prompt for. The production item
is bound to the Developer ID team and has no such exposure.

**Size [H].**

| Piece | Size |
| --- | --- |
| darwin cgo Keychain backend | ~200 LOC |
| Backend seam in `store.go` | ~80 LOC |
| Generation cache | ~80 LOC |
| Import/migration | ~80 LOC |
| Dev sharing in `apphome` | ~60 LOC |
| Tests (file backend plus fake Keychain) | ~300 LOC |

It also needs an ADR (superseding parts of ADR 0003 and the CGO line in
AGENTS.md), a dev build signing step, and optionally release signing of the
darwin `kit`.

**Probe first [H]:**

- A Developer ID-signed and an Apple Development-signed binary reading the
  item across rebuilds.
- What an ad-hoc build and `security find-generic-password` see: an
  "Allow" prompt or a keychain-password prompt (partition list).
- The launchd agent at login.
- A detached SSH start.

### Decisions

1. Homebrew/tarball `kit`: sign the darwin release binary with the
   Developer ID (Keychain, no prompts), or keep it on the file?
2. Dev builds: add Apple Development signing to the dev build so the shared
   dev item doesn't prompt on every rebuild?
3. Headless or locked keychain: fail with a clear error (proposed), or fall
   back to the file?
4. Linux: file only (proposed)? The Linux "keychain" is the freedesktop
   Secret Service (GNOME Keyring, KWallet, KeePassXC over D-Bus; reachable
   from pure Go with `godbus`). It doesn't give the property wanted here
   [H, widely documented]:
   - **No per-app access control.** Any process in the user's session can
     read any item in an unlocked collection (`secret-tool lookup …`), so
     agents running as the user can read it.
   - **Not there headless.** It needs a desktop login with a session bus
     and an unlocked collection, which SSH sessions, systemd services,
     containers and typical servers lack.
   - **The kernel keyring (`keyctl`) doesn't help either.** It is readable
     by the same user and doesn't survive a reboot.

   Real isolation on Linux means a separate Unix user for the server, or
   sandboxing agent commands. Landlock is unprivileged and CGO-free, but
   it only allows paths rather than denying them, which makes "everything
   except the credential files" awkward. Either is a separate project.

## TL;DR

- Only the Go server reads or writes `auth.json`; every login, API key, logout,
  refresh, and model request goes through one `auth.Store` type. That makes the
  backend easy to swap. `mcp-auth.json` uses the same type and holds secrets of
  the same kind.
- On macOS, the Keychain protects against one real threat: another process
  running as the same user, including Kit's own agent shell tools, reading the
  file. It does that only if the item's access list trusts a **stably signed**
  Kit binary and not `/usr/bin/security`. Kit Server.app is signed with a
  Developer ID and qualifies. The Homebrew/tarball `kit`, which the Go linker
  signs ad hoc, and dev builds, do not: every update or rebuild would trigger a
  Keychain prompt.
- The Keychain can't be read in a headless macOS session (SSH with nobody
  logged in to the desktop), and ADR 0076 supports exactly that case. Any
  design therefore needs a file fallback and a clear failure mode.
- **Recommended smallest viable path:** keep the file with all its current
  semantics, encrypt it with a 256-bit key kept in one Keychain item per Kit
  home, and use that only for Kit Server.app on macOS. Everything else keeps
  today's plaintext `0600` file. Until that is worth building, keeping
  `auth.json` at `0600` is reasonable. The cheap hardening steps are listed in
  §6.

## 0. Update: the goal is keeping credentials out of agent transcripts

The user's goal is to keep credentials from leaking into **agent
transcripts**. That changes the recommendation. Moving the file into the
Keychain only closes one of the paths by which a credential reaches a
transcript.

### How a credential reaches a transcript today [F]

1. **Reading the files.** The agent reads `~/.kit/auth.json` or
   `mcp-auth.json` with the `read`, `grep` or `bash` tools. Nothing in
   `internal/codingtools` refuses the Kit home. Only `saveattachment`
   refuses it, and only for *writes*.
2. **The environment.** The agent runs `env`, `printenv`, or a script that
   logs its config.
   - `internal/codingtools/command_unix.go:233` `commandEnvironment` passes
     the server's **whole environment** to bash and background commands,
     dropping only the session ID.
   - On macOS the server also loads the login-shell environment (ADR 0076).
   - So `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `OPENAI_CODEX_*`,
     `GITHUB_TOKEN`, and anything else exported in `~/.zshrc` are visible
     to every agent command.
3. **MCP and plugin tools.** These tools can echo tokens in their results.
4. **Persistence.** Each result travels:
   - to the model provider;
   - into the session database;
   - to every attached client;
   - into exports and shares.

The redaction that already exists covers MCP diagnostics only:
`internal/mcpruntime/diagnostic.go:42` `redactSecrets` replaces the values of
environment variables whose names match KEY, TOKEN, SECRET, PASSWORD and the
like.

### Where redaction must run [F]

In droids, `finishPreparedTool` (`droids/sdk_loop.go:1548-1573`) persists
the **raw** tool result (`tool.raw_result`) **before** the `AfterToolCall`
hook runs (`sdk_loop.go:1613-1625`). Streaming deltas are published to
clients as they arrive (`sdk_loop.go:1807-1815`).

A redaction step in `AfterToolCall` would therefore still leave the secret in
the stored raw record and in the streamed output. Redaction has to run where
a tool's output is produced: wrap each tool's `execute`, which also covers its
streamed deltas. Alternatively, droids could gain a result filter that runs
before the raw result is persisted.

### What each measure does against this goal

| Measure | Stops path 1 (files) | Stops path 2 (env) | Stops path 3 (MCP/plugins) | Size |
| --- | --- | --- | --- | --- |
| **R. Remove known credential values from tool output** | yes | yes, for values the server knows | yes | small–medium |
| ~~E. Drop provider credential variables from agent subprocesses~~ (dropped: the environment is left alone) | — | yes, at the source | — | tiny |
| **D. `read`/`grep`/`find` refuse the Kit home's secret files** | partly (`bash cat` still works) | — | — | tiny |
| Keychain (design A) | `cat` shows ciphertext; `security` prompts | no | no | medium |

**R** works like this:

- The server knows every live credential value: the stored entries in both
  auth files (access/refresh/id tokens, API keys, MCP tokens, client
  secrets) and its own credential environment variables.
- A Kit-side wrapper around every tool (built-in, MCP, plugin, subagent)
  replaces exact matches with `[redacted <provider>]`.
- It scrubs `Content`, `Details`, and streamed deltas. Deltas need a small
  carry-over buffer so a secret split across two chunks still matches.
- It reloads the set of secrets when the store's revision changes, so a
  rotated refresh token is still caught.

**Limits of R [H]:**

- Exact-value matching misses transformed output (base64, a partial print,
  `xxd`).
- It doesn't stop an agent from deliberately sending a token over the
  network. Only sandboxing or network policy stops that, and that isn't a
  transcript leak.
- It doesn't scrub transcripts already stored.

It can also be applied to user messages and model output, if pasted keys
should be caught too.

**Revised recommendation (scope set by the user: Kit-managed credentials
only, i.e. the values entered through Kit and kept in `auth.json` and
`mcp-auth.json`; the environment is left alone, so E is dropped):**

1. **R, limited to Kit-managed stores.** Remove from every tool's output
   (built-in, MCP, plugin, subagent; content, details, and streamed deltas)
   the values the server keeps in its credential stores:
   - access, refresh and ID tokens;
   - API keys;
   - MCP access and refresh tokens and client secrets.

   Do **not** add environment values. The secret set reloads when a store's
   revision changes, so rotated tokens are covered.
2. **D.** `read`, `grep`, and `find` refuse the credential files and their
   locks, with a clear error. The model then gets an explanation rather than
   trying again with `bash`; R still covers `bash cat`.
3. **The Keychain or an encrypted file is optional.** See the gap below.

**Gap: credentials from another home [F/H].** R knows only the values in
the stores *its own server* uses. An agent in a dev server can still `cat`
production's `~/.kit/auth.json`, and a production agent can `cat` the shared
dev store (§0b). Those values aren't in that server's set, so they pass
through unredacted. Ways to close it:

- **(a) Wider secret set.** Each server also loads the other known Kit
  stores on the machine: production `~/.kit` plus the shared dev store.
  This is read-only, but a dev build reading production's file conflicts
  with AGENTS.md's "don't open production `~/.kit`" rule unless that rule
  is amended.
- **(b) Wider D.** Refuse any Kit credential file path in
  `read`/`grep`/`find`. This is cheap, but `bash` bypasses it.
- **(c) Encryption at rest** (design A / S3). With the files encrypted and
  the key in the Keychain, `cat` from any home yields only ciphertext. This
  is the one fix that is complete for file reads, and it is where the
  Keychain earns its keep for this goal.

Rough sizes [H]:

| Piece | Size |
| --- | --- |
| Secret-set provider | ~100 LOC |
| Tool wrapper with streaming carry-over | ~150 LOC |
| D | ~40 LOC |
| Tests | ~300 LOC |

Decisions for this path:

1. **Decided: leave the environment alone.** E is out, and R covers only
   Kit-managed stores.
2. How should the gap from another home be closed: (a), (b), (c), or
   accepted for now?
3. Should R also scrub user and model messages, or only tool results?
4. What should the model see: a marker such as
   `[redacted anthropic credential]`, so it stops retrying, or a neutral
   `[redacted]`?

## 0b. Update: reusing one login across several servers on the machine

The second goal is to log in once and have every Kit home on the machine use
those credentials: production, channel builds, and worktree dev homes. That
matters most during development.

### Facts [F]

- Each home has its own `auth.json`, and the lock beside it (`auth.json.lock`)
  coordinates only the servers of **that home**
  (`internal/auth/store.go` `NewStore`, `withLock`).
- The worktree skill forbids copying or linking managed auth files between
  homes (`.agents/skills/worktree-development/SKILL.md:30`). Channel homes
  keep their credentials across rebuilds (line 24), so today each new
  channel or worktree home needs its own login.
- OAuth refresh tokens rotate. For Codex, `droids/openaicodex/oauth.go:345`
  says "Rotated refresh and ID tokens are preserved". Anthropic's refresh
  also returns a new `refresh_token` (`droids/anthropicoauth/oauth.go:69,102-108`).
- Codex and Anthropic check the store's revision before each request, and API
  keys are read on every request (ADR 0003, `server.go:932`). Any server
  sharing the store therefore picks up another server's login, logout, or
  refresh without restarting.

### The real requirement is a shared store and a shared lock, not the Keychain

If two servers hold **copies** of an OAuth credential, the first to refresh
invalidates the other's refresh token. Some providers also revoke the whole
token family when an old refresh token is reused [H]. So sharing is safe only
if every server reads and writes **one** record, under **one** cross-process
lock, with ADR 0003's revision check. A single shared store gives that whether
it lives in a file or in the Keychain.

### Shared Keychain item: works, but adds the most friction for development [H]

- **No compare-and-swap.** `SecItemUpdate` is last-writer-wins, so a lock
  *file* at a user-wide path is still needed beside the item.
- **Prompts on every rebuild.** Dev builds are signed ad hoc (or are plain
  `go build`), so their designated requirement changes with each build.
  Every rebuilt dev server reading the shared item would raise a Keychain
  prompt.
  - The workaround is signing dev builds with a stable *Apple Development*
    identity in the build script. That makes the requirement stable, so
    "Always Allow" sticks.
  - The data-protection keychain with an access group needs entitlements and
    a provisioning profile, which isn't practical for a CLI.
- **Per-request reads.** Several servers would read the Keychain on every
  request. Avoiding that needs a non-secret revision kept outside the secret,
  for example in the lock file or an item attribute, plus caching.

### Options

**S1. Shared credential file, opt-in per home (no Keychain)**

- **How it works.**
  - A home can point its `auth.json` (and optionally `mcp-auth.json`) at a
    user-wide store, for example
    `~/.local/state/kit/credentials/<profile>/auth.json`.
  - It opts in with a setting or variable such as
    `KIT_CREDENTIALS=<profile>`.
  - The existing `Store` works unchanged on the new path: its lock, revision
    check, atomic rename, and bounds already cover many processes once they
    share the path.
- **Size.** About 50–100 LOC for path resolution, the opt-in, and
  `kit auth status` showing the profile, plus docs and an update to the
  worktree skill.
- **Testing.** Tests never set it, so `t.TempDir()` homes stay isolated.

**S2. Shared Keychain item plus a shared lock file**

- **What it gives.** Everything S1 gives, and the credential is not in a
  file.
- **Costs.**
  - Dev rebuilds prompt unless they are stably signed.
  - A headless SSH server can't read it.
  - It needs revision caching.
- **Size.** Medium–large.

**S3. S1 with the file encrypted by a Keychain-held key (design A on a shared path)**

- **What it gives.** The credential is ciphertext at rest.
- **Costs.**
  - The Keychain is read once per server start.
  - Dev rebuilds still prompt unless they are stably signed.
- **Size.** Medium. It is S1 plus design A.

### Risks of sharing, whatever the backend

- **A broken dev build can damage the shared store.** If it writes a bad or
  newer format, every home using that store fails, because the store fails
  closed on malformed data.
- **Mitigation by profile.** Keep separate profiles: production uses its own
  home, or a `main` profile, and dev homes share a `dev` profile. Then a
  dev bug can't take production down, and you log in once per profile
  rather than once per home.
- **Catalog refresh after login.** `refreshModelsAfterLogin`
  (`internal/server/provider_login_refresh.go`) resets the Codex model
  catalog only on the server that ran the login. Other servers show the
  previous account's models until their next catalog refresh. This is a
  minor issue.
- **Environment variables still win.** A home that sets credential
  variables doesn't use the shared store for those providers. That is
  unchanged behaviour.

### Recommendation for this goal

- **S1 with named profiles meets the dev-reuse goal at the smallest cost and
  with no Keychain friction.** Combined with R/E/D from §0, it also covers
  the transcript goal.
- **Add the Keychain (S3) later, and only if at-rest protection is wanted**,
  after deciding how dev builds are signed.

Decisions:

1. **Decided: only dev homes share.** Production (unchanneled builds) keeps
   its own per-home `auth.json`.
2. **Decided: opt in the same way homes do.** Proposed shape, mirroring
   `internal/apphome/paths.go` `Resolve`/`HomeVariable` and ADR 0047:
   - **Channel builds share by default.** A build with
     `--define channel=NAME` keeps its home at
     `~/.local/state/kit/<channel>/home` but reads and writes credentials in
     one dev store, e.g. `~/.local/state/kit/shared/{auth,mcp-auth}.json`
     plus their locks. The directory name must not be usable as a channel
     name; either reserve it or put the store outside the channel namespace.
   - **An environment override.** `KIT_DEV_CREDENTIALS` is honoured only by
     channel builds, as with `KIT_DEV_HOME`. The value `home` uses the
     home's own files (an isolated scratch home, e.g. for testing login
     flows), and an absolute path selects another shared store.
   - **Unchanneled builds ignore it.** Release and production builds and
     `go test` (empty `version.Channel`) are unchanged, so
     `t.TempDir()` isolation holds.
   - **No import.** Existing channel homes keep their old `auth.json`
     unused; you log in once to the shared store.
   - **Surfacing.** `kit auth status`, and the startup warning that already
     reports an ignored `KIT_HOME` (`IgnoredHome`), should name the
     credential store in use.
   - **Documentation.** The worktree-development skill's "never link auth
     files" rule gets an exception for this mechanism.
3. **Decided: share `mcp-auth.json` too.**
4. Open: if the Keychain comes later, are you willing to sign dev builds
   with an Apple Development identity to avoid a prompt on every rebuild?

## 1. Current readers and writers

| Path | Role | Evidence |
| --- | --- | --- |
| `internal/apphome/paths.go:178-179` | `Paths.Auth = <home>/auth.json`, `Paths.MCPAuth = <home>/mcp-auth.json` [F] | `FromHome` |
| `internal/auth/store.go` | The only owner. `Store{path, lockPath=path+".lock"}`. Every operation does `withLock` (gofrs/flock, 25 ms poll, ctx-cancellable), then `readAuthEntries` (Lstat, regular-file check, 1 MiB cap, chmod 0600, single JSON object), then optionally `writeAuthEntries` (temp file in the same directory, chmod, fsync, rename, directory fsync) [F] | `withLock`, `readAuthEntries`, `writeAuthEntries` |
| `internal/auth/store.go` methods | Codex Load/Save(CAS)/Replace; Anthropic Load/Save(CAS)/ReplaceOAuth; API key Load/Replace (`openai`, `anthropic`, `opencode`, `opencode-go`, `google`, `subq`); `Delete`; `List` (non-secret metadata) [F] | |
| `internal/auth/mcp.go` | MCP OAuth Load/Save(CAS)/Delete/DeleteRevision with **tombstone** entries, on a second `Store` over `mcp-auth.json` [F] | `server.go:318`, `mcpruntime/launcher.go:43-46`, `mcpruntime/oauth.go:173,193,382` |
| `internal/server/server.go:843-925` `providersFromEnvironment` | At startup: environment variables win and are held in memory (`OPENAI_API_KEY`, `ANTHROPIC_OAUTH_TOKEN` > `ANTHROPIC_API_KEY`, `OPENCODE_API_KEY`, `GEMINI_API_KEY`/`GOOGLE_API_KEY`, `SUBQ_API_KEY`, `OPENAI_CODEX_*`). Otherwise providers get an `APIKeySource` closure or a `CredentialStore` that reads the store **on every model request** [F] | `providerAPIKey`, `droids/provider_*.go` |
| `internal/server/server.go:948-993` `availableProviderIDs` | Loads each provider to report availability [F] | |
| `internal/server/server.go:522` + `providers_api.go` | Login flows (Codex device code, Anthropic browser PKCE), `SetProviderAPIKey`, `DeleteProviderCredentials` (`store.Delete`), `ListProviders`. The API refuses changes to environment-sourced providers (`changeable`) [F] | `providers_api.go:37-90,230-240` |
| `internal/auth/{codex,anthropic,api_key}_login.go` | Call `Replace*`, which always creates a new revision [F] | |
| droids refresh | `OpenAICodexCredentialStore`/`AnthropicCredentialStore`: load + revision, refresh outside the lock, `Save*` only if the revision is unchanged; never recreates an absent entry [F] | `droids/provider_openai_codex.go:56`, `droids/provider_anthropic.go:61`, ADR 0003 |
| CLI / TUI / macOS / iOS | Never touch the file. `kit auth login/logout/status` and the TUI's `/connect` call the session API [F] | `docs/features/provider-login.md`, `apps/cli/command_line/auth.ard` |
| Tests | `internal/auth/*_test.go` (file semantics, concurrency, symlinks, malformed files), `internal/server/{server,providers_api}_test.go` (`auth.NewStore(paths.Auth)`), `apps/cli/ffi/servertest/servertest.go:62` **writes `paths.Auth` directly** to simulate a login [F] | |
| `internal/saveattachment` | Refuses writes inside the Kit home, `auth.json` included. Nothing stops an agent's bash tool from *reading* it [F] | `saveattachment_test.go:192` |

Isolation [F]: the store path comes from the Kit home: `KIT_HOME`, a
channel's `~/.local/state/kit/<channel>/home` (ADR 0047), or `KIT_DEV_HOME`.
Tests use `t.TempDir()`. Isolation therefore depends entirely on the
filesystem path, and nothing global (such as a Keychain) is touched.

Stale documentation [F]: ADR 0003 still says "`kit login openai-codex`" and
that login/logout "hold the startup lock" while writing. Today the server
performs every write behind the session API. Any follow-up ADR should
restate the current model.

Other secrets in the home, out of scope but relevant to the same threat:
`server-tokens.json` (bearer tokens for saved URL servers, read by the CLI,
`apps/cli/command_line/servers.ard:124`) and `mcp-auth.json`.

## 2. Platform constraints

### Build and CGO [F]

AGENTS.md says "Keep the release build CGO-free unless an ADR explicitly
changes that goal". In practice the release `kit` **is already built with
`CGO_ENABLED=1`**: Tree-sitter (`internal/highlight/grammar*/binding.go`
`import "C"`), libghostty (ADR 0101, accepted), the
`.agents/skills/release/SKILL.md` steps 3–5, `apps/cli/README.md:153`, and
`apps/macos/script/include_kit.sh:135`. Linking `Security.framework` through
cgo is therefore not a new kind of dependency. It still needs `//go:build
darwin && cgo` plus a non-cgo fallback so `go test`/`go vet` keep working
with `CGO_ENABLED=0`. AGENTS.md's line is stale either way.

### How the server runs on macOS [F]

ADR 0076 and `internal/daemonctl/launch_darwin.go` give three cases:

- a per-user launchd agent in `gui/<uid>`;
- **or a detached process when there is no GUI domain** (SSH, nobody logged
  in);
- the program is either Kit.app's **Kit Server.app** (Developer ID, hardened
  runtime, notarized, `apps/macos/Server.entitlements`, with no
  keychain-access-groups) or a Homebrew/tarball `kit`, which the release
  doesn't codesign.

### Keychain behaviour that matters [H, needs probes]

1. **Access-list identity.** File-based login-keychain items trust apps by
   their designated requirement.
   - Developer ID: the requirement is team + identifier, stable across
     updates, so no prompt after an update.
   - The Go linker ad-hoc signs darwin/arm64 binaries. Their requirement is
     a cdhash, so **every release or rebuild triggers a "kit wants to use
     your confidential information" prompt**.
   - Dev channel builds would prompt on every rebuild.
2. **Prompts from a daemon.** In `gui/<uid>`, SecurityAgent can show the
   prompt. In the detached SSH case, or when nobody is at the screen, a call
   fails with `errSecInteractionNotAllowed` or blocks. A daemon that reads
   on every model request would surface this as failed turns.
3. **Locked keychain.** Without a GUI login, the login keychain is locked.
   Over SSH it needs `security unlock-keychain`. Headless macOS (the ADR
   0076 case) can't depend on the Keychain alone.
4. **The `/usr/bin/security` route** (zalando/go-keyring, CGO-free). The
   item's access list trusts `security` itself, so **any same-user process
   can run `security find-generic-password -w` silently**. That removes the
   main benefit. Older versions also pass the secret on argv.
5. **Data-protection keychain** (`kSecUseDataProtectionKeychain`, the iOS
   style used by `DeviceTokens.swift`) needs a `keychain-access-groups`
   entitlement, which for Developer ID means an embedded provisioning
   profile. That is possible for Kit Server.app only, adds work to release
   signing, and isn't possible for Homebrew `kit`.
6. **Keychain backups.** `login.keychain-db` is backed up by Time Machine,
   encrypted by the login password, so restoring on another Mac needs that
   password. `~/.kit/auth.json` is backed up in plaintext, unless the backup
   itself is encrypted.
7. **Cost.** `SecItemCopyMatching` takes about 1 ms. Forking `security`
   takes about 10–30 ms. Today every model request does a locked file read
   (ADR 0003, Trade-offs).

### Linux [H]

- The Secret Service API over D-Bus (gnome-keyring, KWallet, KeePassXC) is
  reachable CGO-free with `godbus/dbus`. It needs a session bus and an
  unlocked collection, which SSH sessions, systemd services, containers, and
  servers usually lack. It may prompt.
- The kernel keyring (`keyctl`) doesn't survive a reboot, so it can't hold a
  rotating refresh token.
- On Linux, the file is the realistic default, and Secret Service could only
  ever be opt-in.

## 3. Shape decisions

- **One item vs per-provider items.** Per-provider items match Keychain idioms,
  but they force a rewrite of `List`, the MCP tombstones, CAS, legacy
  revisions, and "preserve unknown entries". They multiply prompts by item
  count, and enumerating secret items through the API is awkward. **One item
  per Kit home** keeps every current invariant. CAS never spans providers,
  because each operation changes one entry under one lock, so per-item
  atomicity buys nothing.
- **JSON blob vs individual fields.** A blob keeps the existing encoder and
  validators, the bounds, and the format. Fields would only duplicate them.
- **Master key + encrypted file vs secret in the Keychain.**
  - With a master key, the Keychain is read once per server start and cached.
    The lock, atomic rename, symlink checks, 1 MiB bound, revisions, and test
    fixtures stay as they are.
  - Keychain exposure (prompts, locked keychain, per-request cost) is reduced
    to startup. That is the decisive point for a daemon.
  - The cost: lose the key and you lose the file, which means re-login.
    ADR 0003 already accepts re-authentication over import.
- **Keychain namespacing.** The Keychain is per user, not per home, so the
  account must be the canonical absolute home path, as `DeviceTokens.swift`
  uses `credential.home`. For example: service `com.akonwi.kit.auth-key`,
  account `<abs home>`.
- **Isolation.** Tests and channel builds must never touch the real keychain
  by default. Select the backend explicitly; never infer it from the
  platform alone.

## 4. Designs compared

### A. Encrypted file with its key in the Keychain (recommended)

- **How it works.** `auth.json` becomes an envelope:
  `{"kit_auth":1,"alg":"AES-256-GCM","nonce":..,"ct":..}`. The AAD is the
  envelope version plus the home path. The 32-byte random key is one Keychain
  generic-password item per home, created through cgo `Security.framework`
  with the default access list (trusts the creating Developer ID app). The key
  is cached in memory for the life of the process.
  `readAuthEntries`/`writeAuthEntries` gain a decrypt/encrypt step. Lock,
  CAS, rename, and bounds are unchanged. `mcp-auth.json` can reuse the same
  key.
- **Applies to.** Kit Server.app on macOS by default. Plaintext elsewhere:
  Linux, Homebrew `kit` (or opt in), dev channels, tests, and `CGO_ENABLED=0`
  builds.
- **Migration.** On the first locked read with the backend enabled, a
  plaintext file is encrypted in place: write, read back, then rename. A
  missing key with an existing envelope fails closed with an actionable
  "credentials can't be decrypted; log in again or restore the keychain"
  error. It never silently overwrites.
- **Downgrade.** An older server sees an envelope and fails closed with
  "malformed" (today's behaviour, `TestStoreDoesNotOverwriteMalformedCredentialFile`).
  It never clobbers the file. Recovery needs either re-login after deleting
  the file or a `kit auth decrypt`-style escape hatch. ADR 0076 already
  prevents an older `kit` from replacing a newer server, which reduces how
  often this happens.
- **Protects against.** Same-user processes that read `~/.kit` (agent shell
  tools after prompt injection, other apps, sync or backup tools, support
  tarballs, dotfile repositories). They get ciphertext, and fetching the key
  triggers a prompt that names the requesting binary.
- **Doesn't protect against.**
  - root or a compromised user login password;
  - code running inside the server;
  - a user who clicks "Always Allow" for a foreign binary;
  - reading memory of an unhardened `kit` [H].
- **Failure modes.**
  - Keychain locked at startup (SSH, no GUI): the server can't decrypt. It
    must report this clearly. Options: start with the store unavailable, or
    refuse to start the encrypted home. That's a decision (§7).
  - The key item is deleted: re-login.
  - A restore to another Mac without the keychain: re-login.
- **Size [H].**
  - darwin cgo key provider and fallback: ~150 LOC
  - envelope: ~100 LOC
  - store wiring, migration, and errors: ~120 LOC
  - tests: ~300 LOC
  - ADR, plus update ADR 0003 and AGENTS.md's CGO line
  - Kit Server.app packaging is unchanged.

### B. Whole JSON blob in the Keychain

- **How it works.** `readAuthEntries`/`writeAuthEntries` call
  `SecItemCopyMatching`/`SecItemUpdate` on one item per home. Keep the flock
  lock file in the home for coordination.
- **Protects against.** The same threats as A, and leaves no ciphertext on
  disk.
- **Costs.**
  - A Keychain call on **every model request**, availability check, and
    refresh.
  - A prompt or lock failure surfaces mid-session.
  - Some size risk for a large `mcp-auth.json`.
  - Backups only through the keychain.
  - Test isolation needs a fake backend everywhere a test does `NewStore`.
  - `servertest.go` writes the file directly and must change.
- **Migration.** As in A, import then delete the plaintext. A downgraded
  server sees "no credentials" rather than an error, so a later login on it
  creates a plaintext fork, which is worse than A.
- **Size [H].** It is about the size of A, with more failure handling, so
  ~1.3× A.

### C. Per-provider Keychain items (or a library such as go-keyring / 99designs/keyring)

- **How it works.** One item per provider and per MCP server.
- **What it takes.**
  - Rewrite the store: revisions become attributes, tombstones become items,
    `List` becomes an enumeration, and unknown-entry preservation is lost.
  - go-keyring's macOS path trusts `/usr/bin/security`, which defeats the
    point (§2 H4). 99designs/keyring's macOS backend is keybase/go-keychain,
    which is cgo anyway.
- **Size.** Large: most of `store.go` (783 LOC), `mcp.go` (292), and their
  tests.
- **Verdict.** Not recommended.

### 0. Keep `auth.json` at `0600` and harden it cheaply

Steps, each small:

- Exclude `auth.json`/`mcp-auth.json` from Time Machine (`tmutil
  addexclusion`, or the `com.apple.metadata:com_apple_backup_excludeItem`
  xattr).
- Make agent tools refuse to read the Kit home's secret files, as
  `saveattachment` already refuses writes. This is only best-effort, since
  a shell can still `cat` them.
- Document the threat model.

This protects against nothing that runs as the user. Its virtue is zero new
failure modes for headless servers.

## 5. Threat summary

| Threat | 0 (status quo) | A | B | C (go-keyring) |
| --- | --- | --- | --- | --- |
| Agent/other same-user process `cat`s the file | exposed | ciphertext; key read prompts | protected | exposed via `security` |
| Plaintext in Time Machine/cloud sync/dotfiles | exposed (unless excluded) | ciphertext | protected | protected |
| Root, malware with login password, in-process code | exposed | exposed | exposed | exposed |
| Headless SSH daemon start | works | needs fallback/decision | breaks per request | breaks |
| Prompt after each `kit` update (ad-hoc signed) | none | only if enabled for brew `kit` | every update | every update |

## 6. Recommendation

1. **Now:** keeping `auth.json` at `0600` is a reasonable baseline. The
   store is already careful about atomicity, symlinks, bounds, and failing
   closed. Two cheap wins carry no new failure modes:
   - Time Machine exclusion for the secret files;
   - correcting the stale ADR 0003 and AGENTS.md CGO text.
2. **If you want Keychain protection:** do **Design A**, scoped to Kit
   Server.app on macOS through a cgo `Security.framework` key provider, with
   one item per home and a plaintext fallback everywhere else. It is the
   smallest change that buys real protection against same-user reads,
   because the Developer ID signature gives a stable access-list identity. It
   also keeps every ADR 0003 invariant and touches the Keychain only at
   startup.
3. **Before writing any code, run a 30-minute probe** on a Mac with a signed
   test binary. It should confirm:
   - startup works in `gui/<uid>`;
   - a fresh Developer ID-signed build reads the item without a prompt;
   - an ad-hoc build prompts;
   - the detached SSH start gets `errSecInteractionNotAllowed` or a locked
     keychain.

## 7. Decisions needed before implementation

1. **Goal.** Is the threat you care about same-user and agent reads, or
   backups and sync? Backups alone points to option 0 plus Time Machine
   exclusion.
2. **Scope.** Kit Server.app only, or the Homebrew `kit` too (accepting a
   Keychain prompt after every update)? Should Linux Secret Service be
   opt-in or out of scope?
3. **Coverage.** Should `mcp-auth.json` (and `server-tokens.json`) move with
   `auth.json`?
4. **Headless behaviour when the key can't be read.** Pick one:
   - refuse to start;
   - start with stored credentials unavailable and report it in
     `kit auth status`;
   - fall back to plaintext (not recommended).
5. **Migration and downgrade.** Choose between:
   - automatically encrypting the existing file versus re-login;
   - whether an escape hatch (`kit auth export/decrypt` or "forget key")
     ships.
6. **Release signing.** Is it acceptable to use cgo `Security.framework`
   (a release-pipeline change) and to amend AGENTS.md's CGO rule through an
   ADR?
7. **Backend selection.** How is the backend chosen: by build/bundle
   identity, by a settings flag, or by an env override such as
   `KIT_AUTH_BACKEND=file|keychain`? Tests and channels must default to
   `file`.
