# 0083: Remove the browser client

## Status

Accepted. Supersedes
[ADR 0059](0059-serve-a-browser-client-from-the-kit-server.md).

## Context

Kit's maintained clients are the terminal client, the macOS app, and the
iPhone app. A browser client served by the Kit server would implement the
transcript, composer, interactions, diffs, figures, and diagrams yet again,
keep a TypeScript build in every release, and hold a device token where any
script in its origin can read it. Nobody uses one.

## Decision

Kit has no browser client.

- The server serves only its session API. It answers no page, asset, or web
  app manifest paths; `/`, `/pair`, and `/sessions/{id}` are unknown paths
  like any other and pass the same credential checks.
- Pairing links keep the form `https://host/pair#CODE`. The iPhone app scans
  or pastes them and the macOS app adds servers with them; following one in a
  browser pairs nothing.
- The session API has no operation that only a browser client needs. It has
  no `highlightCode` operation; clients highlight code themselves, and diffs
  carry their highlighting when a client asks for it (ADR 0062). Removing
  `highlightCode` is not a breaking change for any released client: its only
  caller was the browser client that the same server shipped. The session
  protocol is unchanged.
- The release build does not need Bun. Bun remains a development dependency of
  the TypeScript plugin helper in `sdk/plugin`.

## Consequences

- An Android phone, or a computer without Kit installed, cannot use Kit.
- Releases build only the Go and Ard executable, and the `kit` executable
  carries no web assets and serves no static files without a credential.
- A browser that paired with an earlier server keeps a device token the
  server still lists until it expires or is revoked with
  `kit server devices`.
