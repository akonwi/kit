# 0102: Share credentials among development homes

## Status

Accepted

## Context

A channel-bound build has its own home,
`~/.local/state/kit/<channel>/home`
([ADR 0047](./0047-give-development-builds-an-isolated-kit-home.md)).
Isolation keeps development servers away from production state, but each
channel home also has its own `auth.json` and `mcp-auth.json`. A developer
running several worktrees, each on its own channel, therefore logs in to every
provider and MCP server once per channel.

Copying or linking credential files between homes is not a safe workaround.
OAuth refresh tokens rotate: two servers holding copies of one credential
refresh independently, and the first refresh invalidates the other's token.
The credential store's lock and revision checks
([ADR 0003](./0003-provider-credential-storage.md)) prevent stale writes only
among servers that use the same file.

## Decision

A channel's own home keeps its provider and MCP credentials in one directory
shared by every channel:

```
~/.local/state/kit/credentials/auth.json
~/.local/state/kit/credentials/mcp-auth.json
```

`apphome.Resolve` points `Paths.Auth` and `Paths.MCPAuth` there when the build
is bound to a channel and the resolved home is that channel's default home,
whether it was chosen by default or named explicitly, as a server is started
with `--home`. The store itself is unchanged. Its lock file, generation
checks, atomic replacement, and bounds apply to every server that shares the
files, as they apply to the servers of one home. A login, logout, or refresh
on one development server is seen by the others before their next model
request.

Every other home keeps its credentials inside the home:

- a build that names no channel, so production `~/.kit`, `KIT_HOME` homes,
  tests, and releases are unchanged;
- a scratch home a channel build is pointed at with `KIT_DEV_HOME`, so test
  homes and login-flow experiments stay isolated;
- another channel's home named explicitly.

The shared location is visible: `kit version` from a channel build names it
on a `credentials:` line after the home.

Existing channel homes' own credential files are not imported. They stay in
place, unused, and a developer logs in once to the shared store.

## Consequences

- One login per provider and MCP server serves every channel build, including
  Kit Dev's included server.
- Logging out from any development server logs every development server out.
- A development build that writes a malformed or newer credential format
  affects every channel home. Production credentials are never shared with
  development, so it cannot affect them.
- Credentials still live in user-readable `0600` files. Moving them into the
  macOS Keychain remains a separate decision.
