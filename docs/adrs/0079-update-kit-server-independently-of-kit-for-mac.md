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

Clients and servers attach only when their session protocols are equal.
Releases are cut from `main`, so protocols never go backwards from one
release commit to the next; versions are chosen by hand.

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
tag, session protocol, channel (`stable` or `beta`) and the asset's
SHA-256.

- For each protocol it holds the newest stable release, and the newest
  release candidate when that is newer. Clients need nothing older.
- `apps/macos/script/make_server_feed.sh <tag>` writes it. It refuses an
  asset that isn't published on the release, whose digest differs from
  GitHub's, that isn't Kit's notarized Developer ID build, or whose signed
  version or protocol differs from the item.
- **Publishing the feed is publishing the update.** Every Kit for Mac picks
  it up at its next check. Each publish is one commit that changes only
  `website/server.json`, pushed to `main` with the user's explicit approval
  for that release, after the release's Kit Server asset is uploaded and
  verified. A rejected push is rebased, never forced. The release then
  checks that the deploy ran and the live feed matches the commit.
- **Order.** A CLI release pushes its commits and tag, uploads its Kit
  Server asset, then pushes the server feed. When a Kit for Mac release
  goes out with it, its appcast commit (ADR 0078) is pushed after the
  server feed has deployed, never at the same time.
- **Withdrawing** a version means reverting its feed commit and deleting
  its Kit Server asset. Homes that installed it keep it until a higher
  version arrives.
- The feed isn't signed. It only chooses among Kit Servers: the client
  takes the asset's location, digest and channel from GitHub and from the
  bundle's signature, not from the feed. What an altered feed can still do
  is offer a genuine Kit Server early, before its feed commit is approved,
  or offer again one whose asset wasn't deleted.
- `package_server.sh` and `make_server_feed.sh` refuse a tag that isn't
  higher than every earlier release, candidates included, or whose protocol
  is lower than an earlier release's. So a higher version never speaks an
  older protocol.

### Installing a server update

The `kit` in a Kit Server bundle (Kit.app's, or a version installed in a
home) updates its home's Kit Server. Each step must pass, and a failure
leaves the home as it was:

1. **Choose.** Read the feed, which is size-limited and strictly parsed;
   items that don't validate are skipped. Take the newest item above the
   home's next version (waiting, else current) whose protocol equals that
   version's. The next version's protocol is its signed
   `KitSessionProtocol`, or this `kit`'s own protocol when it is that
   version. Otherwise nothing is offered. Release candidates count only
   when asked for. An unreachable or malformed feed offers nothing.
   Development and channel builds never check, as under ADR 0048.
2. **Resolve on GitHub.** The asset's URL is built from the tag on
   `github.com/akonwi/kit` releases. GitHub's API must list a published
   release with that asset and a SHA-256 digest equal to the item's. That
   release is a prerelease exactly when the tag is a release candidate.
3. **Download** over HTTPS into a private temporary directory in
   `<home>/server`, and check the SHA-256 before opening the archive.
4. **Extract** only Kit Server's own files: its `Info.plist`, `kit`, code
   signature, stapled ticket and their directories. An absolute or parent
   path, a link, a special file, another top-level entry, or a size over
   the fixed limits fails the update.
5. **Verify** the extracted bundle before anything runs it. It must satisfy
   Kit Server's Developer ID requirement (`serverbundle.DeveloperIDRequirement`:
   Developer ID, identifier `com.akonwi.kit.server`, team `M7B73F53MK`).
   Gatekeeper must accept it while it carries a quarantine flag. Its signed
   `Info.plist` must name the tag's version, the item's protocol and no
   channel. A release candidate's version says it is one, so it is never
   taken as stable.
6. **Install.** The quarantine flag is removed from the whole bundle.
   `serverbundle.Installer` copies it into `Versions/<version>` under the
   home's install lock. There it rechecks that the bundle is still newer
   than the next version and still speaks its protocol, and it verifies
   the installed copy: Developer ID, and no quarantine flag. Verification
   is mandatory for every release bundle, whoever installs it. Installing
   never changes `Current` or stops a server.

A per-home update lock (`<home>/server/update.lock`) is held from choosing
until the outcome, through download, verification and install, so the
app's background check and `kit update` never update at once: the second
reports that an update is in progress. The install lock
serializes the final copy with Kit.app's launch install and with a server
start's activation, as under ADR 0076.

Release candidates order below their release (`0.69.2-rc.1` < `0.69.2`)
and above every earlier release. An installed candidate is a release build
for installing, activating and `kit update`, never a development build.

### Only same-protocol updates

A server update never changes the session protocol of a home. A release on
another protocol reaches a home only inside a Kit for Mac release, through
ADR 0076's waiting version. A server update therefore never breaks the
app, the terminal `kit`, or the iPhone app attached to it.

ADR 0076's ordering rules hold whatever installed a version. An app whose
included Kit Server is older than the home's next version installs nothing
on launch, and the waiting version stays as it was. An app update that
brings a newer protocol installs a version newer than any on the old one.
Nothing ever installs a version older than the next one, so a feed that
offers an older Kit Server, or a user who turns betas off, is never moved
backwards.

The `kit` commands Kit for Mac runs (`kit server status --json`,
`kit server start`, `kit server restart`, `kit server update`) are a
contract between the app and newer `kit`s on its protocol. Within a protocol
they change only by adding flags, outcomes and fields; a breaking change
comes with a protocol change. Contract tests in `apps/cli` pin each
command's flags, exit codes and JSON fields.

### Commands

- `kit server update [--check] [--beta] [--protocol N] [--json]` checks
  for and installs a server update in its home. With `--check` it only
  reports. With `--protocol N` it offers nothing unless the next version
  speaks protocol `N`. With `--json`
  it prints one JSON object per line: progress, then the outcome. The
  outcome is the installed or offered version, or why nothing is offered:
  up to date, an update already in progress, the feed unreachable or
  malformed, or a newer release needing a newer Kit for Mac.
- `kit update` from a Kit Server bundle installs the server update for
  stable releases and offers to restart the server, as for other
  installations. It no longer opens Kit for Mac. The terminal client's
  update notice does the same.
- Neither writes inside Kit.app.

### Kit for Mac downloads server updates on its own

- With each of its own scheduled checks, and on **Check Now**, the app runs
  `kit server update --json --protocol N` with its own session protocol, and
  `--beta` when **Get beta updates** is on. An app on another protocol than
  its home's next version, such as an older app reinstalled, is offered
  nothing.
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

When a Kit Server version is waiting, the update chip reads **Restart to
update server** and opens the Restart Kit Server confirmation, with the
count of sessions a restart stops. It shows while idle restart waits for
sessions to finish too, since a session that stays busy or waiting on the
user keeps the version waiting; then its tooltip says the server restarts on
its own once no session is working or waiting on the user. The app's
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
- Every CLI release, candidates included, needs the operator's Mac with
  Kit's Developer ID after the workflow publishes. It signs, notarizes and
  uploads the Kit Server, then pushes a second commit to `main`, the feed,
  behind its own approval. A release without its Kit Server asset
  isn't offered to Kit for Mac, and the next one with it is.
- Kit's Developer ID signs every CLI release's Kit Server, not only app
  releases.
- A protocol change still reaches Kit for Mac only with an app release.
- The app talks to `kit`s newer than the one it includes, so its command
  contract is versioned with the protocol.
- New server features can arrive before the app UI that uses them.
- A Kit for Mac reaches server updates only through a `kit` that has this
  updater, so a home on an older current version is offered them only after
  its server restarts onto one.
- The unsigned feed lets an altered akonwi.io offer a published Kit Server
  before its approval, or offer again one whose asset wasn't deleted. It
  can't offer anything Kit didn't sign, anything older, or another
  protocol.
