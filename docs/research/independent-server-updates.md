# Independent Kit Server updates for Kit for Mac: evaluation

Evaluation, not a decision. Checked against Kit at `88bb2e51` (latest
releases `v0.69.0` and `macos-v0.25.0`; `v0.69.1` and `macos-v0.25.1` in
flight). Read: [ADR 0048](../adrs/0048-check-for-updates-from-each-client.md),
[ADR 0076](../adrs/0076-include-the-kit-server-in-the-macos-app.md),
[ADR 0078](../adrs/0078-update-kit-for-mac-with-sparkle.md),
`internal/serverbundle`, `internal/selfupdate`, `apps/cli/ffi/cli/update.go`,
`apps/cli/ffi/cli/installed_kit.go`, `apps/cli/ffi/updatebridge`,
`apps/macos/script/include_kit.sh`, `package_app.sh`, `check_included_kit.sh`,
`Models/KitServer.swift`, `Views/KitServerPanel.swift`,
`Views/ServersSettingsView.swift`, `.github/workflows/release.yml` and the
release skill. Nothing was built, signed or published for this page.

## Summary

- **Today a server fix reaches Mac users only through a Mac release.** The
  `kit` inside Kit.app defers `kit update` to the app, and the app installs
  only the Kit Server it carries. `v0.69.1`, a server-only Gemini fix, needs
  `macos-v0.25.1` to reach them.
- **The bare CLI tarball can't be that update.** Kit Server is a bundle
  whose `Info.plist` (name, identifier, privacy strings) is sealed by its
  Developer ID signature. The app can't sign at runtime, and an ad hoc
  signature would fail the install check and lose the server's privacy
  grants. An independent update needs a **signed, notarized Kit Server
  bundle per CLI release**: a new release asset.
- **Most releases would qualify.** Of the last 16 CLI releases, 14 kept the
  session protocol (50 → 51 at `v0.65.0`, 51 → 52 at `v0.69.0`). An update
  limited to the installed app's protocol never breaks the app, and would
  have carried those 14.
- **The install side already exists.** `serverbundle.Installer` installs any
  newer bundle as the waiting version, checks Kit's Developer ID, and never
  installs older over newer. Restart Server, idle restart and the "ready:
  restart to use it" panel are already there. What's missing is getting the
  bundle: discovery, download and verification.
- **Recommendation:** one Go implementation used from two places. The
  `kit` in a Kit Server bundle downloads the newest same-protocol Kit Server
  release, verifies it and installs it as the waiting version, from
  `kit update` in a terminal or from the app's background check. Each CLI
  release gains a step that signs, notarizes and uploads the Kit Server
  bundle. A small server feed on akonwi.io (or GitHub's release list)
  decides what's offered. The app's own Sparkle updates don't change.

## 1. How a server reaches Mac users today

```mermaid
flowchart LR
  T[tag vX.Y.Z] --> CI[release.yml: 4 unsigned tarballs]
  CI --> F[formula: brew upgrade / kit update]
  CI --> M[Mac release macos-vA.B.C]
  M --> P[package_app.sh: download darwin_arm64 tarball,<br/>wrap as Server.kit, Developer ID sign,<br/>notarize with the app]
  P --> S[Sparkle feed → app relaunch]
  S --> I[launch: install Server.kit into<br/>~/.kit/server/Versions as waiting]
  I --> R[Restart Server / idle restart → Current]
```

So a server-only fix for Mac users costs a CLI release *and* a full Mac
release: notes, package, notarize, GitHub Release, Sparkle feed approval,
cask bump, an app relaunch for every user, and still a server restart.
Formula users take the same fix with `kit update`.

## 2. Constraints every option has to meet

1. **Kit Server is a signed bundle.** `include_kit.sh` writes
   `Server.kit/Contents/Info.plist` (identifier `com.akonwi.kit.server`,
   **Kit Server**, `LSUIElement`, usage descriptions, version, commit) and
   `package_app.sh` signs the bundle with Developer ID, the hardened runtime
   and `Server.entitlements`. The signature covers the `Info.plist`. macOS
   attributes privacy decisions to Kit Server through its designated
   requirement (identifier + team), so grants survive version changes only
   while every version is signed the same way.
2. **Developer ID signing and notarization run only on the user's Mac.**
   The identity is in the user's keychain and the notary profile is `kit`
   (`~/.apple-developer`). `release.yml` builds CLI tarballs on GitHub
   runners with no Apple credentials. The `darwin_*` tarballs are unsigned
   (the linker's ad hoc signature only).
3. **Protocols match exactly.** `clienttransport.CheckCompatibility`, the
   Swift client and the iPhone app attach only when the session protocol is
   equal. A server with another protocol breaks every Mac tab until the app
   updates.
4. **The app drives its server through `kit` commands, and those run
   `Current`.** The app runs its included `kit`
   (`server status --json`, `server start`, `server restart [--if-idle --pid N]`),
   which installs its bundle if newer and then `exec`s the home's `Current`
   (`forwardToInstalledKit`). So the command-line interface between app and
   `kit` is a second compatibility surface besides the session protocol,
   and new `kit` features reach the app only once a version that has them
   is `Current`.
5. **Versions are monotonic with protocols.** Releases are cut only from
   `main`, so a higher version never speaks an older protocol. Every
   protocol bump starts a new, higher range of versions.
6. **Installs from any source already compose.** `Installer.Install`
   compares with `Next()` (waiting, else current). Whatever installed the
   newer version, an app launch with an older included server is a no-op,
   and the launch never touches `Current`.

## 3. Options

### (a) The app fetches a signed Kit Server from GitHub Releases

The app checks for a newer CLI release on its own protocol, downloads a
**Kit Server asset** (not the tarball, see §2.1), verifies it and installs it
as the waiting version.

- Needs a new per-release asset, `kit-server_vX.Y.Z_darwin_arm64.zip`,
  containing `Kit Server.app` signed with Developer ID and notarized (§4).
- Needs to know a release's protocol before downloading (§5).
- If written in Swift, it duplicates in the app what `kit update` does in Go,
  and terminal users still get "Kit for Mac updates this kit".

### (b) The bundled `kit update` installs into Versions

`kit update`, run from a Kit Server bundle, installs the newer Kit Server
into `<home>/server/Versions` as the waiting version through
`serverbundle.Installer`, instead of opening the app. Then it offers the
same restart that `kit update` offers formula users.

- Same asset and protocol needs as (a). Downloading in Go reuses
  `selfupdate` (GitHub check, digest-checked download with progress) and
  `serverbundle` (Developer ID check, install lock, never older over newer).
- A machine-readable form (`kit server update --check|--install --json`)
  lets the app run the same code in the background and show progress.
  That makes (a) and (b) one mechanism with two entry points.
- Runs as `Current` (§2.4): the first version with the feature has to be
  `Current` before the app can use it. A home on an older `Current` just
  isn't offered server updates until its next restart.

### (c) A second Sparkle feed for the server

Sparkle 2 can update a bundle other than the host app. It doesn't fit:

- Sparkle replaces a bundle at one path. Kit Server runs from
  `Versions/<X.Y.Z>` with a `Current` link and at most one waiting version,
  activated only by a server restart under the startup lock. Sparkle would
  need to write into a version directory it doesn't own, or bypass waiting
  and `Current`.
- Sparkle doesn't filter by protocol, only by OS version and channel.
  Encoding protocols as channels (`protocol-52`) would be a hack.
- It would put a second Sparkle updater, with its own installer process and
  key trust, in the app for a job `serverbundle` already does.

Its feed format and publish gate are worth copying (see (a)/(b) discovery);
Sparkle itself is not.

### (d) Keep the coupling, automate patch Mac releases

A script turns "CLI `vX.Y.Z` published" into "Mac `A.B.(C+1)` including it":
notes from the CLI notes, package, notarize, draft release, feed and cask
steps waiting on approvals.

- No new trust surface, no new runtime code.
- Every server patch still costs a Mac release: two approval gates, a cask
  bump, notarization time, and a ~19 MB download plus relaunch for every
  user, then a server restart.
- Mac version numbers churn with server patches, and app release notes are
  mostly server notes.
- Still needs the operator's Mac (signing), so it automates typing, not
  the release.

### Comparison

| | (a) app fetches | (b) `kit update` installs | (a)+(b) one Go path | (c) Sparkle feed | (d) patch Mac releases |
|---|---|---|---|---|---|
| Reaches Mac users without a Mac release | yes | terminal users only | yes | yes | no |
| New release asset (signed Kit Server) | yes | yes | yes | yes | no |
| New runtime code | Swift download + verify | Go | Go + small Swift UI | Sparkle second updater | none |
| Fits Versions/Current/waiting | yes | yes | yes | poorly | yes |
| Protocol filtering | needs metadata | needs metadata | needs metadata | channel hack | packaging gate (today) |
| Per-patch user cost | server restart | server restart | server restart | server restart | relaunch + restart |

## 4. Trust and signing

### What has to be signed

The asset is `Kit Server.app` as `package_app.sh` builds `Server.kit`
today: the published `darwin_arm64` `kit`, the generated `Info.plist`,
signed inside-out with Developer ID, the hardened runtime, a secure
timestamp and `Server.entitlements`, then notarized. Zipped with
`ditto -c -k --keepParent` as `kit-server_vX.Y.Z_darwin_arm64.zip` and
uploaded to the CLI release `vX.Y.Z`.

- **`Info.plist` comes from the CLI tag**, so the bundle's shape (usage
  descriptions, entitlements) becomes part of the CLI release. Add
  `KitSessionProtocol` to it: it's sealed by the signature, so after
  verification it's a trustworthy protocol claim (§5).
- **`CFBundleVersion`** is today the app's build. For a standalone asset it
  becomes the CLI tag commit's `rev-list --count`. Only development builds
  use the build number to order versions, so releases are unaffected.
- **The app then includes the same artifact.** `package_app.sh` can download
  and include the signed asset instead of re-signing the tarball, so the app
  and the independent update ship byte-identical Kit Servers. That removes a
  signing step from the Mac release.
- **Stapling.** `package_app.sh` staples only the app; the nested Server.kit
  is accepted by Gatekeeper through an online ticket lookup. A standalone
  bundle should be stapled if `stapler` accepts a `.app` bundle with
  `LSUIElement` (expected) and `check_included_kit.sh`'s file allowlist
  admits the ticket (`Contents/CodeResources`). To check in the first stage.
- The tarballs themselves stay as they are. Signing and notarizing the bare
  `darwin_*` `kit` for formula and tarball users is a separate improvement
  that this design doesn't need.

### Where signing runs (user's decision: it touches their keys)

| | Local step in the CLI release | CI with secrets |
|---|---|---|
| How | After `release.yml` publishes, the operator runs `apps/macos/script/package_server.sh vX.Y.Z` on their Mac (Developer ID identity in the keychain, `kit` notary profile). It downloads the published tarball, checks GitHub's digest, wraps, signs, notarizes, staples, checks a quarantined copy, and runs `gh release upload`. | `release.yml`'s `darwin_arm64` job imports a Developer ID `.p12` and an App Store Connect API key from GitHub secrets into a temporary keychain, signs, notarizes and attaches the asset. |
| Keys | Stay on the user's Mac, as for the app today | Developer ID private key and a notary API key copied into GitHub secrets; anyone who can change workflows on `main` or tags can sign as Kit |
| Release shape | CLI release gains a manual step, like Homebrew's; asset appears minutes after the tarballs | Fully automatic; asset published with the release |
| Reuses | `package_app.sh`'s signing and checks, factored out | New workflow code; the app's packaging stays local |

Recommendation: **local step**. It keeps the keys where ADR 0078 and the
credentials skill keep them, and the CLI release already has a manual
Homebrew step on the same Mac. Clients treat a release without the asset
as not yet offered, so the gap between the two steps is harmless.

### What the client verifies

In order, before anything is installed:

1. **Which release.** Newest stable `vX.Y.Z` above the home's `Next()`
   whose protocol equals the protocol in force (§5), from the server feed or
   GitHub's release list.
2. **Integrity.** The ZIP's SHA-256 equals the digest GitHub reports for the
   asset (as `kit update` and `include_kit.sh` already check), over HTTPS.
3. **Origin.** `serverbundle.VerifyDeveloperID`: Kit Server's identifier,
   Apple's Developer ID markers, team `M7B73F53MK`, strict deep verify. This
   is the trust root: GitHub or Pages access alone can't produce it.
4. **Notarization.** `spctl --assess --type execute` on the extracted bundle
   (stapled ticket, else online lookup), as ADR 0048's updater did for the
   app.
5. **Claims.** The signed `Info.plist` names the expected version, no
   channel, and `KitSessionProtocol` equal to the expected protocol; the
   `kit` reports `kit X.Y.Z (<commit>)`.
6. **Install.** `Installer.Install` copies it into `Versions/<X.Y.Z>`, under
   the install lock, only if it's newer than `Next()`. It never touches
   `Current`.

**EdDSA.** Sparkle needs EdDSA because a ZIP of the app can't carry a code
signature that Sparkle checks before extracting. Here, the bundle's Developer
ID signature is checked before anything runs, so EdDSA on the asset adds
nothing an attacker without the Developer ID can defeat. A signed *feed*
would protect only the choice of version, and a forged choice can offer only
a genuine Kit Server, never an older one, and one whose sealed protocol is
checked. Recommendation: **no new key**. If the user wants a signed feed
anyway, use a new server-feed key rather than the app's Sparkle key, which
`make_appcast.sh` deliberately limits to app ZIPs and the app feed.

**Quarantine and Gatekeeper under launchd.** A file the non-sandboxed app or
`kit` writes isn't quarantined (no `LSFileQuarantineEnabled`), and launchd
runs `Current`'s `kit` by path, so Gatekeeper's first-launch check doesn't
come into play. The steps above still assess notarization explicitly, as
`package_app.sh` does today for a quarantined copy of Kit Server. If a
quarantine flag is ever present, the installer clears it only after steps
2–5 pass, as Sparkle does for the app.

## 5. Protocol compatibility

**Rule: a server-only update installs only a release whose protocol equals
the protocol of the home's newest installed version (`Next()`), and the app
offers one only when that is also its own protocol.**

- The protocol in force is known without the network: `Next()`'s signed
  `KitSessionProtocol`, or, for versions installed before the key existed,
  what its `kit` reports.
- Before downloading, the client learns each release's protocol from the
  server feed, or, with GitHub discovery, from a protocol in the asset name
  (`kit-server_vX.Y.Z_p52_darwin_arm64.zip`) or a small JSON asset. Either
  way step 5 of §4 checks the signed claim after download, so wrong metadata
  only wastes a download.

| Situation | What happens |
|---|---|
| App P, server P, newer release on P | Offered, installed as waiting; restart runs it. |
| App P, newest release on P+1 | Offers the newest release on P, if any. Settings says the next Kit Server needs a newer Kit for Mac; the app's Sparkle update brings it. |
| App P, independently installed server 0.69.2 (P); app update includes 0.69.1 (P) | Launch install is a no-op (older than `Next()`); server stays 0.69.2. ADR 0076's never-older rule, unchanged. |
| App update includes 0.70.0 (P+1) over independent 0.69.2 (P) | 0.70.0 is newer (§2.5): waiting, "Kit Server needs a restart to finish updating", as today. |
| App older than the server's protocol (user reinstalled an old app) | Not caused by this design: updates never change protocol. Existing behavior: tabs ask to update Kit.app; the server check offers nothing. |
| Server needs app behavior beyond the protocol | Covered by §2.4: the `kit` commands the app runs are a compatibility surface. Changes to them stay additive within a protocol; a breaking change needs a protocol bump. A feed can also carry an optional minimum app build per release if that's ever needed. |
| Rollback of a bad server patch | Remove it from the feed (or the asset from the release); copies that installed it keep it until a higher version. Never downgraded, like Sparkle. |

Other clients are unaffected: the iPhone app, web client and terminal
attach by protocol, which a server-only update never changes.

## 6. UX

Most of the UI already exists. The Kit Server panel in Settings › Servers
shows "Kit Server X is ready: restart to use it" with **Restart Server…**,
and **Restart automatically when idle**. What's added is how the waiting
version arrives.

- **Automatic download and install as waiting** (recommended). The app
  checks with its own two-hour schedule. When it finds a same-protocol
  release, it downloads and installs it as the waiting version without a
  click. That's harmless: nothing runs until a restart, which stays the
  user's choice or idle restart. This matches Sparkle's automatic download
  for the app. The alternative is an **Update Server…** button in the panel.
- **Panel states** (the Kit Server panel, one action each, per the design
  language):
  - *Kit Server 0.69.0* · Running on this Mac. → unchanged
  - *Downloading Kit Server 0.69.1…* with a spinner, while a click-free
    download runs (or only when asked; Sparkle shows no progress for its
    automatic download).
  - *Kit Server 0.69.1 is ready: restart to use it* → unchanged
  - *Kit Server 0.69.1 couldn't download* · the reason → **Try Again**
  - *Kit Server 0.70.0 needs a newer Kit for Mac* · muted detail when the
    newest release changes protocol, linking Settings › Updates.
- **Versions shown separately.** Settings › Updates keeps "Kit for Mac
  updates itself and the Kit Server it includes", amended to say Kit
  Server also updates on its own. It shows the app version; the Kit Server
  panel shows the running and waiting server versions. Neither names the
  included server version, which no longer says what runs.
- **The update chip** stays the app's, unless a version is waiting and idle
  restart won't run it: then **Restart to update server** (see Decisions),
  so a server-only fix isn't left waiting where only Settings shows it.
- **Terminal.** `kit update` from Kit's `kit` installs the waiting server and
  offers the restart, like formula users get, instead of opening the app.
  The TUI footer's update dialog does the same instead of **Open Kit for
  Mac**.
- **Betas.** CLI release candidates are prereleases. **Get beta updates**
  in Settings › Updates also takes same-protocol candidates (see
  Decisions).
- **Development and channel builds** never check, as ADR 0048 already says.

Visible UI changes (the download states, the chip question, the Settings ›
Updates line) get designed in Paper before implementation, once the
direction is approved.

## 7. Release process and Homebrew

**CLI release** (release skill, Go CLI section), after step 6 (workflow
published and verified):

- New step: `apps/macos/script/package_server.sh vX.Y.Z` on the operator's
  Mac, with the same keychain identity and notary profile the Mac release
  uses. It needs release authorization, like `gh release upload`.
- If the server feed is chosen: publish it as its own commit to
  `website/`, with its own approval, as for the app's appcast. "Publishing
  the feed is publishing the server update" to every Mac.
- CLI notes become what Mac users see for a server-only update, so they
  should read well for people who use the app (they already follow that
  rule).
- Release candidates: no Kit Server asset, or one that's never offered.

**Mac release:** `include_kit.sh` downloads the signed Kit Server asset
instead of the tarball, checks it, and includes it as `Server.kit`;
`package_app.sh` stops re-signing it. The "app includes the newest CLI
release at its commit" rule stays. App notes keep naming the included Kit
version, adding that Kit Server also updates on its own.

**Homebrew:**

- **Formula** unchanged; formula users keep `kit update`/`brew upgrade`.
- **Cask** unchanged: `auto_updates true` already covers an app that
  updates itself, and Kit Server lives in `~/.kit/server`, outside the cask.
  `bin/kit` still leads into Kit.app's `Server.kit`, which runs `Current`,
  so it picks up independently installed servers. `zap` still removes
  `~/.kit/server`.
- Cask caveat text ("updates them with itself") gets a small wording change.

**Rollout:** the first release with this needs its `kit` to be `Current`
before the app can use it (§2.4). The order is: a CLI release with the
updater and the first Kit Server asset, then a Mac release that includes it
and has the UI, then a server restart. After that, each CLI release reaches
Mac users on its own.

## 8. Risks

- **Signing step forgotten or failing.** A CLI release without its Kit Server
  asset just isn't offered to Mac users, and the next one that has it is.
  It's the same failure mode as forgetting the formula.
- **App–`kit` command contract drift** (§2.4). Today it's implicitly versioned
  by the app including its server; after this, an app talks to newer `kit`s.
  Needs an explicit rule and a test in the Mac suite against the commands'
  JSON.
- **A server-only release that needs app changes** to be useful (a new
  server capability with app UI) reaches the server first; the UI waits for
  the app. Fine on the same protocol, but notes need to say so.
- **More `~/.kit/server` churn.** Still at most two versions (about 65 MB
  each).
- **Supply chain.** The Developer ID is now used for every CLI release, not
  just Mac releases. If signing moved to CI, the key would also leave the
  user's Mac (§4).
- **Notarization or stapling of a standalone bundle** hasn't been tried; the
  first stage checks it.
- **Prerelease ordering.** Taking release candidates means `serverbundle`
  and `selfupdate` must order `X.Y.Z-rc.N` below `X.Y.Z`. Today they treat
  it as a development build, and `Bundle.newer` replaces anything with a
  development build, which would put a candidate over a newer stable.
- **Network.** Same as today's checks: offline or blocked GitHub means no
  offer, silently.

## 9. Recommendation and staged plan

Adopt **(a)+(b) as one Go path**. The `kit` in a Kit Server bundle checks,
downloads, verifies and installs a same-protocol Kit Server as the waiting
version. The app calls it in the background and shows the result in the
existing Kit Server panel. Sign the asset in a **local CLI release step**.
Keep the app's Sparkle updates as they are. Record it in **ADR 0079**,
amending ADR 0076's "`kit` doesn't update itself inside Kit.app" and
"each app release includes a published CLI release" sections, and ADR
0048's macOS server notes.

Stages:

1. **Asset.** `package_server.sh` (factored from `package_app.sh`), the
   `KitSessionProtocol` key, the staple/allowlist check, and a trial on a
   throwaway tag or a scratch release, not published. Release skill update
   (PM approval).
2. **Go.** `serverbundle` download + verify + install, `kit server update
   --check|--install --json`, `kit update` and the TUI footer installing
   instead of opening the app, protocol rule, tests with a fake release
   source and isolated homes.
3. **Discovery.** The server feed (or GitHub list + protocol metadata),
   per the user's decision, and its publish step in the release skill.
4. **App.** Paper designs, then the Kit Server panel states, background
   check, Settings › Updates wording, optional chip; Mac tests against an
   isolated home. `include_kit.sh` takes the signed asset.
5. **Rollout.** CLI release with stage 2 and its first asset, Mac release
   with stage 4, then verify on a separate account: an independent update
   arrives, waits, restarts, keeps privacy grants, and a later app update
   with an older included server leaves it alone.

Fallback: if the user prefers no new runtime path, **(d)** with a script is
the cheapest way to cut the manual work, at the per-patch cost in §3.

## Decisions

Recorded in [ADR 0079](../adrs/0079-update-kit-server-independently-of-kit-for-mac.md)
(Proposed):

- **Direction:** one Go path. The `kit` in a Kit Server bundle installs
  same-protocol Kit Server updates as the waiting version, from the app's
  background check and from `kit update`.
- **Signing:** a local step in the CLI release on the operator's Mac
  (`package_server.sh`). Keys stay out of CI.
- **Discovery:** a server feed on akonwi.io (`website/server.json`) with its
  own publish approval, like the app's appcast.
- **No EdDSA key.** Kit's Developer ID is the trust root; the feed is
  unsigned.
- **Automatic:** the app downloads and installs an update as the waiting
  version without a click. Restarting stays the user's choice or idle
  restart.
- **Chip:** with idle restart not going to run it, a waiting server shows
  in the update chip as **Restart to update server**, below the app's own
  states.
- **Betas:** **Get beta updates** also takes Kit Server release candidates
  on the home's protocol. That needs prerelease ordering in `serverbundle`
  and `selfupdate`, which today treat `X.Y.Z-rc.N` as a development build
  (never installed into `~/.kit`, and `kit update` refuses it), and a Kit
  Server asset and feed item for each candidate.
