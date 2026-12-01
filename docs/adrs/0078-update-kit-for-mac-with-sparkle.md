# 0078: Update Kit for Mac with Sparkle

## Status

Proposed. Amends the macOS sections of
[ADR 0048](0048-check-for-updates-from-each-client.md), and the nested-code
rule of [ADR 0076](0076-include-the-kit-server-in-the-macos-app.md). The
evaluation behind it is [docs/research/macos-sparkle.md](../research/macos-sparkle.md).

## Context

Kit for Mac is a Developer ID, notarized app that is not sandboxed. It is
distributed as a ZIP on GitHub Releases (`macos-vX.Y.Z`, never the latest
release) and as the `kit-app` Homebrew cask, which declares `auto_updates`.
Each release includes Kit Server, which the app installs into its Kit home on
every launch (ADR 0076).

An app update has to replace a running, signed bundle: wait for the app to
exit, swap the bundle, ask for an administrator's permission when the folder
needs it, and relaunch. It also has to prove that the new bundle came from Kit.
Sparkle is the established framework for this, used by many Developer ID
apps. Its installer runs as a separate process after the app exits. It checks
an EdDSA signature on the feed and on each archive, and it supports update
channels. Sparkle accepts an update when either check passes: the archive's
EdDSA signature against the installed copy's key, or a code signature that
matches the installed app's (the fallback that allows a key rotation). In
both cases the new app's code signature must be intact. A ZIP can't carry a
code signature, so with verification before extraction, Kit's updates
depend on the EdDSA signature.

## Decision

### Sparkle installs app updates

Kit for Mac embeds Sparkle 2 in `Contents/Frameworks/Sparkle.framework`.
Sparkle reads the feed, downloads, verifies, installs and relaunches.

- **Dependency.** A SwiftPM dependency pinned to an exact version in
  `apps/macos/Package.swift`, with its revision in `Package.resolved`.
  Release builds resolve nothing new (`-disableAutomaticPackageResolution`).
  Sparkle is updated deliberately: change the pinned version, read its release
  notes and security advisories, and run the update test below before the next
  release. `sign_update` comes from the same resolved package.
- **Bundle.** The framework is thinned to arm64. It carries no XPC services,
  which only sandboxed apps use. The nested code is exactly the framework,
  `Autoupdate` and `Updater.app`. Packaging refuses any other nested code.
- **Signing.** Packaging signs Sparkle's code inside out with Kit's Developer
  ID, the hardened runtime and a secure timestamp: `Autoupdate`, then
  `Updater.app`, then the framework, then the app. It checks each one's
  authority, team and runtime, and never uses `--deep`. Notarization covers
  the whole app, as it does Kit Server.

### Only the release updates itself

- Only a release bundle (`com.akonwi.kit`, not bound to a channel) carries
  `SUFeedURL` and `SUPublicEDKey`, and the updater reads its feed only over
  HTTPS. Kit Dev and a channel's Kit Dev have no feed and never check, as
  under ADR 0048 and the same rule Set up Kit follows.
- To test an update end to end, a development bundle with an identity of its
  own (`com.akonwi.kit.dev.NAME`) may read a feed served from this Mac, and
  only from this Mac. `apps/macos/script/sparkle_update_test.sh` runs such an
  update with a throwaway identity, channel home and key.

### The feed

- The feed is `https://akonwi.io/kit/appcast.xml`, served by the Kit
  repository's GitHub Pages site (`website/appcast.xml`, deployed by
  `deploy.yml`).
- Each item's enclosure is the release's ZIP on GitHub Releases, the same asset
  the cask installs.
- The feed and every archive are signed with Kit's EdDSA key
  (`SURequireSignedFeed`, `SUVerifyUpdateBeforeExtraction`). A copy refuses a
  feed that doesn't verify against its `SUPublicEDKey`, and a ZIP archive
  that doesn't verify before it is unpacked.
- `sparkle:version` is `CFBundleVersion`, the commit count of the release
  commit, which only grows on `main`; a beta's is `COUNT.N`, which Sparkle
  orders above the release before it and below the next release's commit
  count. A release therefore follows its last beta by at least one commit.
  Publishing refuses a build that isn't above the feed's.
- The feed holds the newest stable release and, when it is newer, the newest
  beta (below). Sparkle needs nothing older.
- The release publishes the feed last, after the GitHub Release and its assets
  are public and verified, so a feed never offers an archive that isn't there.
  `apps/macos/script/make_appcast.sh` writes and signs it, and refuses an app
  that isn't Kit's notarized Developer ID build, a ZIP that isn't the published
  GitHub asset, or a key the app doesn't trust.
- Publishing is one commit that changes only `website/appcast.xml`, pushed to
  `main` with the user's explicit approval for that release. It is the Mac
  release's one push to `main` besides its notes. A rejected push is rebased,
  never forced. `deploy.yml` deploys all of `website/`, so the release checks
  what else is waiting and then checks the live feed against the commit.
  When a CLI release goes out alongside, its commits are pushed first.
- Each item's notes are the release's curated notes for people who use the
  app, the same text as its GitHub Release, so the update sheet reads the
  same from either source.
- Reverting the feed commit withdraws an update from copies that haven't
  downloaded it, once its deploy has run and the live feed matches. It
  doesn't undo an update already downloaded or installed; those copies move
  on only with a new release with a higher build.
- There are no delta updates.

### The EdDSA key

- Kit has its own Ed25519 key, separate from any other app's. The private
  half is a file in `~/.apple-developer/keys/` (mode 600), recorded in that
  folder's README and backed up with the other keys. It is never printed,
  copied into a repository or committed.
- The public half is in the release bundle's `Info.plist`.
- The key is as powerful as Kit's Developer ID for installed copies:
  whoever holds it can serve them any app with an intact code signature,
  even one Kit didn't sign. Guard it like the signing identity.
- If the private key is lost, a ZIP update can't move copies to a new key,
  because a ZIP can't fall back to code signing. The recovery is one release
  whose enclosure is a disk image signed with Kit's Developer ID. Sparkle
  accepts it by its team, and the app inside carries the new `SUPublicEDKey`.
  Without that release, each copy needs one manual install. Either path
  needs the user's approval.

### Kit's update UI stays

- Kit drives Sparkle with its own `SPUUserDriver` and delegate. The update
  chip and sheet of ADR 0048 keep their looks and states: **Update
  available**, **Updating… N%**, **Relaunch to update**, **Update failed**.
- **Automatic downloads.** When Sparkle finds an update on its own, it
  downloads and verifies it in the background, without a click, and
  reports no progress. The chip stays hidden until the update is ready,
  then reads **Relaunch to update**.
- **Update available** and **Updating… N%** appear when Kit › Check for
  Updates… finds an update, and when Sparkle can't download one on its own,
  as when installing needs an administrator. The sheet offers **Update**,
  and once the update is ready, **Relaunch to Update**.
- Kit › Check for Updates… asks Sparkle to check and shows the sheet for
  what it finds, or says Kit is up to date. With an update ready, it shows
  the sheet without checking. While Sparkle is already checking or an
  update is downloading, it says so instead.
- Sparkle checks every two hours (`SUScheduledCheckInterval`), counted
  across launches: a launch checks when two hours have passed since the
  last check. There is no setting to turn checks off.
- The update installs when the user relaunches or quits Kit, never while it
  runs. Relaunching is an ordinary quit, so busy terminals still ask first.
  When that quit is cancelled, **Relaunch to update** asks again, and the
  update still installs when Kit quits.
- The sheet lists the notes of every release since the installed one, up to
  the offered one, and Kit › Release Notes shows the running release's
  notes. Both read GitHub's release list, as does the newest CLI version in
  Settings › Servers. A release GitHub doesn't list yet shows the feed's
  notes.
- **Settings › Updates** shows the running version and where its update
  stands, with one action: **Check Now**, **Update…**, **Relaunch to
  Update**, or **Try Again**. A build that doesn't update itself says so.
- Sparkle's system profile stays off.

### A beta channel

- Betas are tagged `macos-vX.Y.Z-beta.N` and published as GitHub
  prereleases, with the same asset naming. Their feed items carry
  `<sparkle:channel>beta</sparkle:channel>`.
- **Get beta updates** in Settings › Updates, off by default, lets a copy
  take them.
  Turning it off never downgrades: the copy stays on its beta until a stable
  release with a higher build arrives.
- The cask and the GitHub Releases updater of earlier versions never offer a
  beta.

### Kit Server is unchanged

- Sparkle replaces Kit.app as a whole, including `Contents/Helpers/Server.kit`.
- The running server runs from `<home>/server/Versions`, so an app update
  never stops it.
- The relaunched app installs its included Kit Server and applies ADR 0076's
  waiting-version rules, as after any app update. Restarting the server
  stays the user's choice, or the opt-in idle restart.

### Homebrew and earlier versions

- The cask is unchanged and keeps `auto_updates true`.
- Every release still publishes its ZIP and checksum on GitHub Releases, so
  copies from before Sparkle, which update through GitHub, install the first
  Sparkle release like any other and move to Sparkle from then on.
- The first Sparkle release is installed by that earlier updater on a
  throwaway copy before it is published. The feed's first publish holds only
  that release. A copy that skips it keeps the earlier updater, and the cask
  remains its path.

## Consequences

- Kit no longer owns the installer: no in-process replacement at quit, no
  relaunch script, no thread blocked on `ditto` or `spctl`. Folders that
  need an administrator ask for permission instead of failing.
- Updates download without a click, and betas have a path.
- Installed copies trust Kit's EdDSA key in place of the Developer ID and
  notarization checks Kit ran itself. The key is a new secret as powerful as
  the signing identity: theft lets someone ship an update, and loss needs a
  Developer ID–signed disk-image release to rotate it.
- Sparkle checks the code signature but doesn't run a Gatekeeper
  assessment. Packaging still asserts notarization before anything is
  published.
- A release has one more step, the feed, and a new approval gate, because
  publishing it reaches every installed copy.
- Kit.app grows by about 1.5 MB.
- Sparkle is third-party code in the update path, updated deliberately.
