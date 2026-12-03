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
  newer bundle as the waiting version and never installs older over newer.
  Its callers pass it a Kit Developer ID check, which becomes mandatory.
  Restart Server, idle restart and the "ready: restart to use it" panel are
  already there. What's missing is getting the
  bundle: discovery, download and verification.
- **Recommendation:** one Go implementation used from two places. The
  `kit` in a Kit Server bundle downloads the newest same-protocol Kit Server
  release, verifies it and installs it as the waiting version, from
  `kit update` in a terminal or from the app's background check. Each CLI
  release gains a step that signs, notarizes and uploads the Kit Server
  bundle. A small server feed on akonwi.io decides what's offered. The app's own Sparkle updates don't change.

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

Every step runs before anything is installed, and every step that fails
leaves the home as it was.

1. **Choose.** Read the feed (size-capped, strict JSON, unknown fields
   ignored, an item that doesn't validate skipped). Take the newest item
   above the home's `Next()` whose protocol equals the protocol in force
   (§5). Release candidates count only with `--beta`. An unreachable or
   malformed feed offers nothing: silently for a background check, with
   the reason for `kit update`, **Check Now** and **Try Again**.
2. **Resolve on GitHub, not from the feed.** The client builds the asset
   URL itself from the tag
   (`https://github.com/akonwi/kit/releases/download/<tag>/kit-server_<tag>_darwin_arm64.zip`)
   and reads that release from GitHub's API. The release must be published
   (not a draft), a prerelease exactly when the tag is a candidate, and
   list the asset with a `sha256:` digest. The feed's own digest must match
   it. This is one API request, made only when an update is found.
3. **Integrity before parsing.** Download into a private (0700) temporary
   directory in `<home>/server` and check the SHA-256 against GitHub's
   digest before opening the archive.
4. **Bounded extraction.** Kit's own extractor, not `ditto`, accepts only
   the exact entries a Kit Server has (`Kit Server.app/Contents/Info.plist`,
   `MacOS/kit`, `_CodeSignature/CodeResources`, the stapled ticket, and
   their directories). It rejects anything else: absolute or `..` paths,
   symlinks, special files, a second top-level entry, and archives or
   entries over fixed size caps. Packaging zips with
   `ditto -c -k --keepParent --norsrc --noextattr`, so a valid archive has
   nothing else.
5. **Origin.** `serverbundle.VerifyDeveloperID`, a pinned requirement:
   Apple's Developer ID markers, identifier `com.akonwi.kit.server`, team
   `M7B73F53MK`, strict deep verify. This is the trust root: GitHub or
   Pages access alone can't produce it.
6. **Gatekeeper as a download.** The client puts `com.apple.quarantine` on
   the extracted bundle, then `spctl --assess --type execute` must accept
   it. The stapled ticket makes that work offline; otherwise Gatekeeper
   looks it up online. This is the check `package_app.sh` already runs on a
   quarantined copy of Kit Server.
7. **Claims.** The signed `Info.plist` names the tag's version, no channel,
   and `KitSessionProtocol` equal to the item's protocol, and the `kit`
   reports `kit <version> (<commit>)`. Whether it's a candidate comes from
   the signed version (`X.Y.Z-rc.N`), so a feed can't present a candidate
   as stable.
8. **Clear quarantine and install.** Only now is the quarantine flag
   removed, recursively. `Installer.Install` copies the bundle into
   `Versions/<version>` under the install lock. With the lock held, it
   rechecks that the bundle is still newer than `Next()` and that `Next()`'s
   protocol still equals the bundle's. Its `Verify` (Developer ID, and no
   quarantine flag left) runs on the installed copy. `Verify` becomes
   mandatory for release bundles rather than optional (`Installer.Verify`
   may be nil today). Installing never touches `Current` or the running
   server.

**Serialization.** Two updaters can run at once, such as the app's
background check and `kit update` in a terminal. A per-home update lock
(`<home>/server/update.lock`, taken with `TryLock`) is held from choosing
until the outcome: download, verification and install. A second updater
reports that an update is already in progress and installs nothing. The existing install lock
(`<home>/server/install.lock`) serializes the final copy with Kit.app's
launch install and with `Activate` on a server start, as it does today.
The recheck in step 8 handles anything that changed during the download:
an app launch that installed a newer bundle, or a start that activated the
waiting version.

**Replay.** A feed that offers an older, correctly signed Kit Server gets
nothing: step 1 takes only items above `Next()`, and step 8 rechecks under
the lock. ADR 0076's never-older rule is the backstop.

**EdDSA (decided: none).** Sparkle needs EdDSA because a ZIP of the app
can't carry a code signature it checks before extracting. Here the archive
is authenticated by GitHub's digest before it's parsed (step 3), and the
bundle by its Developer ID before it runs. Even an unsigned feed can't
choose the URL, the digest or the beta/stable label (steps 2, 7). What it
still decides, and so what a compromised akonwi.io could do:

- offer a genuine Kit Server whose asset is uploaded to GitHub before the
  feed's approval gate, which skips that gate;
- offer again a version that was withdrawn by reverting the feed when its
  asset wasn't also deleted.

So withdrawing a version means reverting the feed *and* deleting its Kit
Server asset. A signed feed (a new key, never the app's Sparkle key) with a
monotonic generation would close both. The user chose not to add a key.

**Quarantine and launchd.** Files that `kit` writes with Go's HTTP client
aren't quarantined, but that isn't relied on. Steps 6 and 8 assess the
bundle as a quarantined download, then clear the flag recursively and check
that the installed copy has none, because launchd runs `Current`'s `kit` by
path and can't show Gatekeeper's prompt.

## 5. Protocol compatibility

**Rule: a server-only update installs only a release whose protocol equals
the protocol of the home's newest installed version (`Next()`), and the app
offers one only when that is also its own protocol.**

- The app passes its own protocol (`kit server update --protocol N`),
  because its command runs as the home's `Current` (§2.4), which can't
  know the app's protocol. The updater offers nothing when the next
  version's protocol differs from it.
- The protocol in force is known without the network: `Next()`'s signed
  `KitSessionProtocol`. A version installed before that key existed has a
  known protocol only when it is the updating `kit` itself, whose protocol
  is compiled in. `kit version` doesn't print the protocol. Otherwise
  nothing is offered until a restart activates a version that has the key.
- Before downloading, the client learns each release's protocol from the
  server feed. Step 7 of §4 checks the signed claim after the download, so a
  wrong feed only wastes a download.
- **Versions must follow protocols.** §2.5 holds only if release tags do:
  every release, candidates included, is higher than every earlier one,
  and its protocol is never lower than an earlier version's. Releases come
  from `main`, so protocols never go backwards by commit, but versions are
  chosen by hand. `package_server.sh` and the feed script refuse a tag that
  breaks either rule.

| Situation | What happens |
|---|---|
| App P, server P, newer release on P | Offered, installed as waiting; restart runs it. |
| App P, newest release on P+1 | Offers the newest release on P, if any. Settings says the next Kit Server needs a newer Kit for Mac; the app's Sparkle update brings it. |
| App P, independently installed server 0.69.2 (P); app update includes 0.69.1 (P) | Launch install is a no-op (older than `Next()`); server stays 0.69.2. ADR 0076's never-older rule, unchanged. |
| Current 0.69.0, independent 0.69.2 waiting; app update includes 0.69.1 | `Install` compares with `Next()` (0.69.2) and does nothing; 0.69.2 stays the waiting version and the next restart runs it. |
| Beta user on `0.70.0-rc.1`; stable `0.70.0` ships | `0.70.0-rc.1` < `0.70.0`, so `0.70.0` is offered and installed as waiting. |
| Beta user turns **Get beta updates** off while on `0.70.0-rc.2` | Nothing changes until a stable release above `0.70.0-rc.2` (`0.70.0` or later); never moved backwards. |
| App update includes `0.69.2` while the home runs `0.69.2-rc.1` | `0.69.2` is newer; installed as waiting. |
| App update includes 0.70.0 (P+1) over independent 0.69.2 (P) | 0.70.0 is newer (§2.5): waiting, "Kit Server needs a restart to finish updating", as today. |
| App older than the server's protocol (user reinstalled an old app) | Not caused by this design: updates never change protocol. Existing behavior: tabs ask to update Kit.app; the server check offers nothing. |
| Server needs app behavior beyond the protocol | Covered by §2.4: the `kit` commands the app runs are a compatibility surface. Changes to them stay additive within a protocol; a breaking change needs a protocol bump. This is enforced by contract tests in `apps/cli` that pin each command's flags, exit codes and JSON fields, and fail on removing or retyping any. |
| Rollback of a bad server patch | Revert the feed *and* delete the Kit Server asset (§4); homes that installed it keep it until a higher version. Never downgraded, like Sparkle. |

Other clients are unaffected: the iPhone app and the terminal attach by
protocol, which a server-only update never changes.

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

**CLI release** (release skill, Go CLI section). Signing locally means
every CLI release, candidates included, now needs the operator's Mac with
Kit's Developer ID identity and the `kit` notary profile. The release
grows to:

1. Push `main` with the notes, push the tag (as today).
2. `release.yml` builds and publishes the tarballs (as today).
3. **New:** `apps/macos/script/package_server.sh <tag>` on the operator's
   Mac. It downloads the published `darwin_arm64` tarball and checks
   GitHub's digest, wraps it, signs, notarizes, staples, assesses a
   quarantined copy, checks version and protocol monotonicity (§5), and
   runs `gh release upload <tag> kit-server_<tag>_darwin_arm64.zip`. It
   needs release authorization.
4. Homebrew formula (as today; skipped for candidates).
5. **New:** publish the server feed: `make_server_feed.sh <tag>` rewrites
   `website/server.json`, one commit that changes only that file
   (`chore(server): offer Kit Server X.Y.Z`), pushed to `main` with the
   user's explicit approval for that release. Then watch `deploy.yml` and
   check the live `https://akonwi.io/kit/server.json` matches the commit
   byte for byte. This is a second push to `main` from the CLI release,
   behind its own gate: publishing the feed is publishing the server update
   to every Mac. A rejected push is rebased, never forced.
   `website/script/build.sh` gains `server.json` in its explicit file list.

**Push order** when releases go out together: the CLI release's commits
and tag; its Kit Server asset; the server feed commit, once its deploy is
verified; then the Mac release; and the app's appcast commit last. Never
two feed pushes at once. Each feed push checks what else is waiting under
`website/`, as ADR 0078 already requires for the appcast.

CLI notes become what Mac users see for a server-only update. They already
follow the rule that notes are written for people who use Kit.

Release candidates get a Kit Server asset and a `beta` feed item (the
user's decision). The formula stays on stable.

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

### What changes in today's code

The `kit` inside Kit.app, or installed in a home, stops deferring its
update to the app (ADR 0076's *`kit` doesn't update itself inside
Kit.app*). Every place that defers today:

- `apps/cli/ffi/cli/update.go`: `updater.managed`/`openApp`. `kit update`
  in a bundle prints "Kit for Mac updates this kit" and opens the app. It
  will install the server update and offer the restart instead.
- `apps/cli/ffi/updatebridge/update.go`: `Update.ByApp`, `OpenApp`, and
  `install` refusing a `ByApp` update. The TUI's check reports
  `Install: "Kit for Mac"`.
- `apps/cli/tui/updates.ard` (`open_app`, the **Open Kit for Mac**
  confirmation) and `apps/cli/tui/shell.ard` (the `ByApp` branch): the
  footer dialog will install and offer the restart.
- `internal/serverbundle`: `OpenApp` loses its last callers, or stays only
  for a home whose `Next()` has no known protocol. `Installer` gains the
  locked protocol recheck and mandatory verification, and
  `Bundle.Release`/`newer` gain release-candidate ordering.
- `internal/selfupdate`: `ParseVersion`/`Compare` gain `-rc.N`, the server
  feed reader, and the Kit Server asset name.
- Kit for Mac: `ServersSettingsView` hides the local server's "available"
  row when the app includes a server, and `AppUpdateSheet` hides the "this
  Mac's server is older" line. Both stay hidden, since the Kit Server panel
  now owns this. `UpdatesSettingsView`'s "Kit for Mac updates itself and
  the Kit Server it includes." changes. `KitServerModel` and
  `KitServerPanel` gain the check and download states. `AppUpdateChip`
  gains **Restart to update server**.
- Packaging: `include_kit.sh` takes the signed asset; `package_app.sh`
  stops re-signing Kit Server; `check_included_kit.sh` allows the stapled
  ticket.
- Docs and skills: ADR 0076 and 0048 sections (via ADR 0079), the release
  skill, `references/homebrew-kit-server.md`'s cask caveat, and
  `apps/macos/README.md`.

## 8. Risks

- **Signing step forgotten or failing.** A CLI release without its Kit Server
  asset just isn't offered to Mac users, and the next one that has it is.
  It's the same failure mode as forgetting the formula.
- **App–`kit` command contract drift** (§2.4). Today it's implicitly versioned
  by the app including its server; after this, an app talks to newer `kit`s.
  Contract tests in `apps/cli` pin the commands' flags, exit codes and JSON
  fields (§5).
- **Unsigned feed.** A compromised akonwi.io can bypass the feed's approval
  gate for an uploaded asset, or re-offer a withdrawn version whose asset
  wasn't deleted (§4). The user accepted this rather than add a key.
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
2. **Go.** `serverbundle` download, bounded extraction, verification and
   locked install, release-candidate ordering,
   `kit server update [--check] [--beta] [--protocol N] [--json]`,
   `kit update` and the TUI footer installing instead of opening the app,
   the protocol rule, command contract tests, and tests with a fake feed, a
   fake GitHub and isolated homes.
3. **Feed.** `website/server.json`, `make_server_feed.sh`, `build.sh`, and
   the release skill's publish step (PM approval).
4. **App.** Paper designs with the user first: the Kit Server panel states,
   the **Restart to update server** chip, Settings › Updates wording. Then
   the background check, beta setting and Mac tests against an isolated
   home. `include_kit.sh` takes the signed asset.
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

UI, decided in Paper (Kit App › Explorations, "Decided · independent Kit
Server updates"; canonical states on the Servers and Updates pages):

- The Kit Server panel says what's happening: **Downloading Kit Server
  X…** with progress; **Kit Server X couldn't download** with the reason and
  **Try Again**; and, when the newest release needs a newer app, "Kit Server
  Y comes with the next Kit for Mac." Then today's "ready: restart to use
  it".
- The chip reads **Restart to update server** and opens the Restart Kit
  Server confirmation.
- Settings › Updates: "Kit for Mac and Kit Server update separately.
  Settings › Servers shows Kit Server's version." Get beta updates: "Betas
  of Kit for Mac and Kit Server, before they're out. Turning this off keeps
  your versions until newer releases."
- Restarting the server never restarts the app: tabs on this Mac's server
  reconnect to the new server, and work running there stops.

## Signing trial (2026-12-03)

`package_server.sh` was run in a throwaway clone at a local tag,
`v0.70.900`, with a `kit` built from that commit (`--kit`). It used the
Developer ID identity in the login keychain and the `kit` notary profile, on
macOS 26.6. Nothing was tagged on GitHub, uploaded or published. The clone,
the build and the archive were deleted afterwards.

- **Notarization** accepted `Kit Server.app` on its own, submitted as a ZIP
  of the bundle.
- **Stapling works** on the standalone bundle: `stapler staple` and
  `stapler validate` succeed, and the ticket is
  `Contents/CodeResources`.
- **The archive** holds exactly the bundle’s eight entries (17.7 MB):
  `Info.plist`, `MacOS/kit`, `_CodeSignature/CodeResources`, the ticket, and
  their directories. `check_server_archive.sh` accepts it.
- **Unpacked and quarantined**, the bundle still validates its stapled
  ticket. Gatekeeper accepts it as `Notarized Developer ID`. It satisfies
  Kit Server's Developer ID requirement, and its `kit` runs and installs
  itself into a scratch home.
- **Quarantine follows the copy.** Kit's installer copies with `ditto`, so a
  quarantined bundle's installed copy in `Versions` is quarantined too.
  macOS also adds `com.apple.provenance`, which can't be removed and doesn't
  affect launching. Stage 2's installer has to clear `com.apple.quarantine`
  after verifying, as ADR 0079 says, and check the installed copy has none.
