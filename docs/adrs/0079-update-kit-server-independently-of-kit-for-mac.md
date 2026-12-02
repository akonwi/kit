# 0079: Update Kit Server independently of Kit for Mac

## Status

Proposed. Amends [ADR 0076](0076-include-the-kit-server-in-the-macos-app.md)
(*`kit` doesn't update itself inside Kit.app*, *Kit.app starts and replaces
its own server*, *Each app release includes a published CLI release*),
the macOS server notes of
[ADR 0048](0048-check-for-updates-from-each-client.md), and the update chip
and beta setting of [ADR 0078](0078-update-kit-for-mac-with-sparkle.md).
The evaluation behind it is
[docs/research/independent-server-updates.md](../research/independent-server-updates.md).

## Context

Kit for Mac includes one CLI release as Kit Server and installs it into its
Kit home, where it runs under launchd (ADR 0076). The app updates itself
through Sparkle (ADR 0078). A home's server versions live in
`<home>/server/Versions`, with `Current` running and at most one newer
version waiting for a restart. An install never puts an older version over
a newer one.

Most CLI releases change only the server and keep the session protocol: 14
of the 16 releases from `v0.54.0` to `v0.69.0`. Homebrew's formula and the
release tarballs take them with `kit update`. Kit for Mac takes them only
through a new app release.

Kit Server is an application bundle. Its `Info.plist`, which names it and
carries its privacy usage descriptions, is sealed by its Developer ID
signature, and macOS keys privacy decisions to that signature's designated
requirement. A bare `kit` can't become a Kit Server on the user's Mac
without a signature the Mac doesn't hold. Developer ID signing and
notarization run only on the operator's Mac; the CLI release workflow runs
on GitHub's runners without them.

Clients and servers attach only when their session protocols are equal. A
release is cut only from `main`, so a higher version never speaks an older
protocol.

## Decision

### Each CLI release publishes a Kit Server

Each CLI release `vX.Y.Z`, and each release candidate `vX.Y.Z-rc.N`, also
publishes `kit-server_<tag>_darwin_arm64.zip`: `Kit Server.app`, built
from that release's published `kit_<tag>_darwin_arm64.tar.gz`.

- The bundle is what ADR 0076's `Server.kit` is: the published `kit`
  unchanged except for its signature, and an `Info.plist` with Kit Server's
  identifier, name, `LSUIElement`, usage descriptions, version and source
  commit. It also carries `KitSessionProtocol`, the release's session
  protocol. `CFBundleVersion` is the release commit's commit count. The
  `Info.plist` and entitlements come from the release's tag.
- It is signed inside-out with Kit's Developer ID, the hardened runtime, a
  secure timestamp and Kit Server's entitlements, notarized, and stapled.
  Gatekeeper must accept it and a quarantined copy of it.
- `apps/macos/script/package_server.sh <tag>` builds it on the operator's
  Mac after the release workflow has published the tarballs. It downloads
  the tarball, checks it against the SHA-256 digest GitHub reports, refuses
  a `kit` that doesn't report its tag's version and commit or names a channel,
  and uploads the ZIP to the release with the release's authorization. The
  Developer ID identity, notary credentials and keys never leave that Mac.
- The tarballs don't change.

Kit for Mac includes this asset as `Contents/Helpers/Server.kit` instead of
signing a tarball itself. The app and an independent update therefore carry
the same Kit Server. Packaging still refuses a Kit Server that doesn't speak
the app's protocol.

### The server feed

`https://akonwi.io/kit/server.json`, served from `website/server.json` by
`deploy.yml`, lists the Kit Servers on offer. Each item names the version,
tag, session protocol, channel (`stable` or `beta`), the asset's URL on
GitHub Releases, and its SHA-256.

- For each protocol it holds the newest stable release, and the newest
  release candidate when that is newer. Clients need nothing older.
- `apps/macos/script/make_server_feed.sh` writes it. It refuses an asset that
  isn't published on the release, whose digest differs from GitHub's, that
  isn't Kit's notarized Developer ID build, or whose signed version or
  protocol differs from the item.
- **Publishing the feed is publishing the update.** Every Kit for Mac picks
  it up at its next check. Each publish is one commit that changes only
  `website/server.json`, pushed with the user's explicit approval for that
  release, after the GitHub Release and its Kit Server asset are verified.
- Reverting the commit withdraws a version from homes that haven't
  installed it. A home that has keeps it until a higher version arrives.
- The feed isn't signed. Kit's Developer ID is the trust root: the feed
  only chooses among Kit Servers, and the client verifies the one it gets.

### Installing a server update

The `kit` in a Kit Server bundle (Kit.app's, or a version installed in a
home) updates its home's Kit Server:

1. **Choose.** Read the feed and take the newest item above the home's next
   version (waiting, else current) whose protocol equals that version's.
   Release candidates are considered only when asked for. Development and
   channel builds never check, as under ADR 0048.
2. **Download** the asset over HTTPS and check its SHA-256 against the item.
3. **Verify** the extracted bundle before anything runs it: Kit Server's
   Developer ID requirement (`serverbundle.DeveloperIDRequirement`),
   Gatekeeper's notarization assessment, and a signed `Info.plist` with the
   item's version, its protocol and no channel.
4. **Install** it as the waiting version with `serverbundle.Installer`,
   under the home's install lock and only when it is still newer than the
   next version. Installing never changes `Current` or stops a server.

A quarantine flag on the download is removed only after verification.
A failure leaves the home as it was.

Release candidates order below their release (`0.70.0-rc.2` < `0.70.0`)
and above every earlier release. An installed candidate is a release build
for installing, activating and `kit update`, never a development build.

### Only same-protocol updates

A server update never changes the session protocol of a home. A release on
another protocol reaches a home only inside a Kit for Mac release, through
ADR 0076's waiting version. A server update therefore never breaks the
app, the terminal `kit`, or the iPhone and web clients attached to it.

ADR 0076's ordering rules hold whatever installed a version. An app whose
included Kit Server is older than the home's next version installs nothing
on launch. An app update that brings a newer protocol installs a version
newer than any on the old one.

The `kit` commands Kit for Mac runs (`kit server status --json`,
`kit server start`, `kit server restart`, `kit server update`) are a
contract between the app and newer `kit`s on its protocol. Within a protocol
they change only by adding; a breaking change comes with a protocol change.

### Commands

- `kit server update [--check] [--beta] [--json]` checks for and installs a
  server update in its home. With `--check` it only reports. With `--json`
  it prints one JSON object per line: progress, then the outcome (the
  installed or offered version, or why nothing is offered, such as a newer
  release needing a newer Kit for Mac).
- `kit update` from a Kit Server bundle installs the server update for
  stable releases and offers to restart the server, as for other
  installations. It no longer opens Kit for Mac. The terminal client's
  update notice does the same.
- Neither writes inside Kit.app.

### Kit for Mac downloads server updates on its own

- With each of its own scheduled checks, and on **Check Now**, the app runs
  `kit server update --json`, with `--beta` when **Get beta updates** is on.
  An update downloads and installs as the waiting version without a click;
  the server keeps running until the user restarts it or idle restart does.
- The Kit Server panel in Settings › Servers shows the download while it
  runs, the waiting version and **Restart Server…** as today, a failed
  download with **Try Again**, and, when the newest release needs a newer
  app, that a newer Kit for Mac brings it.
- **Get beta updates** also takes Kit Server release candidates on the
  home's protocol. Turning it off never downgrades the server.
- Settings › Updates shows the app's version and says the app and Kit
  Server update separately; the Kit Server panel shows the server's
  running and waiting versions.

### The update chip offers a server restart

When a Kit Server version is waiting and idle restart won't run it, the
update chip reads **Restart to update server** and opens the Restart Kit
Server confirmation, with the count of sessions a restart stops. The app's
own states (**Update available**, **Updating… N%**, **Relaunch to update**,
**Update failed**) take precedence. Relaunching the app doesn't restart
the server.

### Homebrew

The formula is unchanged. The cask is unchanged except its caveat: Kit
Server lives in `<home>/server`, outside the cask, and the cask's `kit`
runs the home's `Current`, so it follows independent updates.

## Consequences

- A server-only fix reaches Kit for Mac without an app release. The cost
  for the user is a server restart, as with any update.
- Each CLI release gains a signing step on the operator's Mac and a feed
  commit with its own approval. A release without its Kit Server asset
  isn't offered to Kit for Mac, and the next one with it is.
- Kit's Developer ID signs every CLI release's Kit Server, not only app
  releases.
- A protocol change still reaches Kit for Mac only with an app release.
- The app talks to `kit`s newer than the one it includes, so its command
  contract is versioned with the protocol.
- New server features can arrive before the app UI that uses them.
- The first release with this reaches homes only after its `kit` is
  `Current`: the CLI release with the updater, then the app release that
  includes it, then a server restart.
