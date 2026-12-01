# Sparkle for Kit for Mac: evaluation

Evaluation, not a decision. Checked against Kit at `00e5eb96` (latest app
release `macos-v0.24.0`, the first that includes Kit Server), Sparkle 2.10.1
(the framework and headers vendored in Surf), and Surf's integration:
Surf ADR 0040 (`docs/adrs/0040-mac-distribution-notarized-download-sparkle-updates.md`),
`scripts/fetch-sparkle.sh`, `scripts/build.sh`, `scripts/make-appcast.sh`,
`scripts/release.sh`, `Sources/Surf/Updates.swift` and
`spikes/mas/update-test.sh` in `~/Developer/agent/surf`. Nothing was built,
signed or published for this page.

## Summary

- **Kit's updater works and verifies well.** It checks Developer ID, team and
  notarization, not only a checksum. Its weak spots are installation and
  scope: it replaces the bundle from inside `applicationWillTerminate`, can't
  ask for an administrator's permission, blocks a thread on `ditto` and
  `spctl` (#225), never downloads without a click, and depends on paging
  GitHub's API.
- **Sparkle replaces the engine:** the check, download, verification, install,
  relaunch and the update schedule. It adds a separate installer process that
  asks for permission when it needs to, EdDSA-signed archives and feed,
  install-on-quit without the app's help, optional silent updates, and
  channels.
- **Kit keeps its own UI.** Sparkle's standard windows don't follow the design
  language. A Kit `SPUUserDriver` can drive the existing chip and update sheet,
  whose states map one-to-one onto Sparkle's callbacks. Release notes for every
  release since the installed one, Kit › Release Notes and the newest CLI
  version in Settings › Servers keep reading GitHub's release list.
- **The Kit Server flow doesn't change.** Sparkle replaces Kit.app as a whole;
  the running server runs from `<home>/server/Versions`, outside the bundle,
  and the relaunched app installs its included Kit Server as it does today
  (ADR 0076).
- **Migration is free if the ZIP stays on GitHub Releases.** Today's updater
  installs the first Sparkle release like any other: same asset name, same
  Developer ID, notarized. From then on Sparkle updates it.
- **Recommendation:** adopt Sparkle with a Kit-styled user driver, the feed at
  a stable HTTPS URL with the enclosure pointing at the existing GitHub Release
  ZIP, no deltas at first, in four stages.

## 1. Kit's updater today

Files: `Models/AppUpdater.swift` (404 lines),
`Support/AppUpdateInstaller.swift` (172), `Views/AppUpdateViews.swift` (399),
`Support/KitReleases.swift`; wired in `KitApp.swift`, `SessionTabs.swift`,
`SessionSidebarChrome.swift`, `SessionWindowRoot.swift` and
`ServersSettingsView.swift`. Decision record:
[ADR 0048](../adrs/0048-check-for-updates-from-each-client.md).

```mermaid
flowchart LR
  A[start: launch, every 2 h] --> B[GET api.github.com releases page 1]
  B -->|newest macos-v > current| C[pages 2..5 until current found]
  C --> D[chip: Update available]
  D -->|sheet: Update| E[URLSession download ZIP]
  E --> F[SHA-256 = GitHub asset digest]
  F --> G[ditto -x -k into itemReplacementDirectory]
  G --> H[Info.plist: id + version]
  H --> I[SecStaticCode: Developer ID, team M7B73F53MK, nested code]
  I --> J[spctl --assess: notarized]
  J --> K[chip: Relaunch to update]
  K -->|NSApp.terminate| L[applicationWillTerminate: installOnQuit]
  L --> M[recheck bundle + signature, FileManager.replaceItemAt]
  M --> N[sh: wait for pid, open Kit.app]
```

**Check.** `AppUpdater.start()` runs only when `releaseVersion()` is non-nil:
bundle id `com.akonwi.kit`, no `KitDevHome` (channel), and a parseable
`CFBundleShortVersionString`. It reads page 1 of
`api.github.com/repos/akonwi/kit/releases` (100 per page) at launch and every
2 hours, records the newest `v*` (CLI) for Settings › Servers, and the newest
`macos-v*`. Only while the installed version isn't yet listed does it read more
pages (up to 5), caching the complete list while the newest tag is unchanged.
Failures are silent. Kit › Check for Updates… runs the same check and shows an
alert or the sheet.

**UI.** `AppUpdateChip` sits at the bottom of the sidebar (side tabs) or
before the tab-placement toggle (top tabs): *Update available* → *Updating…
N%* → *Relaunch to update* → or *Update failed*. Its sheet
(`AppUpdateSheet`, 720 pt) lists every release since the installed one beside
the selected one's notes (`ReleaseNotesBrowser`, Markdown, folded
Compatibility), with *Later* / *Update*, or the failure with *Try Again*. Kit ›
Release Notes shows the running release's notes in the same browser.

**Download and verification.** `AppUpdateDownload` downloads
`kit_macos-vX.Y.Z_darwin_arm64.zip` with progress, then
`AppUpdateInstaller.prepare` checks the SHA-256 against GitHub's asset
`digest`, unpacks with `ditto` into an `itemReplacementDirectory` on the app's
volume, checks `Info.plist` identity and version, verifies the code against
Kit's Developer ID requirement (`kSecCSStrictValidate | kSecCSCheckNestedCode`)
and runs `spctl --assess`.

**Install and relaunch.** *Relaunch to update* calls `NSApp.terminate`, which
still goes through `applicationShouldTerminate` (it asks when terminal tabs are
busy). `applicationWillTerminate` calls `installOnQuit()`: re-checks the staged
bundle (it may have waited days), `replaceItemAt` over the running bundle, puts
the old one back on failure and saves the failure in `UserDefaults`
(`AppUpdateQuitFailure`) to show next launch. A relaunch spawns
`/bin/sh -c 'while kill -0 PID; do sleep 0.2; done; open Kit.app'`. Quitting
normally also installs a ready update.

**Homebrew.** The `kit-app` cask installs the same ZIP from GitHub Releases
and declares `auto_updates true`, so `brew upgrade` leaves the app to its own
updater (only `--greedy` reinstalls it) and Homebrew's recorded version goes
stale. The cask's `binary` links `$(brew --prefix)/bin/kit` into
`Kit.app/Contents/Helpers/Server.kit`, a path the update keeps.

### Known gaps and bugs

| Gap | Effect |
| --- | --- |
| Install runs inside `applicationWillTerminate` | A crash, force quit, or a logout that kills the app skips it; the staged copy is lost and must download again. Replacement time counts against the app's termination. |
| No privilege escalation (`canReplace`) | A Kit.app in a folder the user can't write (another admin installed it into `/Applications`) can never update: *Kit can't change …*. |
| Translocation | A quarantined Kit run from Downloads has a read-only translocated `bundleURL`; the same failure, with no hint to move it. |
| #225 | `ditto` and `spctl` block a thread with `waitUntilExit`. |
| Manual download | Nothing downloads until *Update* is clicked; there are no silent updates. |
| GitHub API | Unauthenticated, 60 requests/hour per IP (shared NATs), pagination logic, and a schema Kit doesn't own. The checksum comes from the same origin as the file, so authenticity rests on the Developer ID and notarization checks (strong, but GitHub is in the path). |
| Shell relaunch | A polling `sh` loop and `open`; works, but ad hoc. |
| No channels | Prereleases are ignored; there's no app beta path. |
| #228 | The "server needs a newer Kit for Mac" state (S15) links to the releases page instead of offering the in-app update. |
| Upkeep | ~975 lines plus tests that Kit owns, in a security-sensitive path. |

## 2. What Sparkle replaces, and what stays

| Area | With Sparkle |
| --- | --- |
| Schedule, check, newer-version decision | **Sparkle** (`SPUUpdater`, appcast, `CFBundleVersion`) |
| Download, extraction, EdDSA check, code-signature and team check | **Sparkle** |
| Install over the running app, permission prompt, translocation error, relaunch | **Sparkle** (`Autoupdate`, after the app exits) |
| `AppUpdateInstaller`, `AppUpdateDownload`, `installOnQuit`, `AppUpdateQuitFailure`, the `sh` relaunch | **Removed** |
| Update chip and sheet, *Updating… N%*, *Relaunch to update*, *Update failed* | **Stay**, driven by a Kit `SPUUserDriver` (or replaced by Sparkle's windows; see decisions) |
| Notes of every release since the installed one, Kit › Release Notes | **Stay** on GitHub's release list. Sparkle hands the driver only the best appcast item. |
| Newest CLI in Settings › Servers, *Update…* (`kit update` in a tab) | **Stays** on GitHub's release list. It's about `kit`, not the app. |
| Kit Server install on launch, waiting version, never older over newer, Restart Server, idle restart | **Unchanged** (ADR 0076). A Sparkle update is an app replacement followed by a launch. |
| Set up Kit and its permission rule (`SetUpKitPermission`) | **Unchanged.** The updater gets the same kind of rule. |
| Homebrew cask, `auto_updates true` | **Unchanged.** |

### Sparkle's standard UI against the design language

`SPUStandardUpdaterController` brings an alert-style window with Sparkle's icon
layout, a WebKit release-notes pane (HTML or Markdown), *Skip This Version* /
*Remind Me Later* / *Install Update*, a separate progress window, and a
first-run "check automatically?" prompt (suppressed by
`SUEnableAutomaticChecks`). It uses system fonts and AppKit chrome, not Mica's
surfaces, type scale, `MicaButtonStyle` or the chip. Surf accepted it because
it updates silently and shows the window only when silent installs are off;
Kit's chip-and-sheet flow is already designed (ADR 0048) and lists every
release since the installed one, which Sparkle's window can't.

A custom driver is small. `SPUUserDriver` has about 15 required methods, and
they map onto `AppUpdater.State`:

| `SPUUserDriver` callback | Kit state |
| --- | --- |
| `showUpdateFound(with:state:reply:)` | `.available`; *Update* replies `.install`, *Later* `.dismiss` |
| `showDownloadInitiated`, `…ExpectedContentLength`, `…ReceiveDataOfLength`, extraction progress | `.updating(progress:)` |
| `showReadyToInstallAndRelaunch(reply:)` | `.ready`; *Relaunch to update* replies `.install` |
| `showUpdaterError`, `showUpdateNotFoundWithError` | `.failed` / the menu's "up to date" alert |
| `showUserInitiatedUpdateCheck`, `showUpdateInFocus` | menu check, bring the sheet forward |

With automatic downloads on, `SPUUpdaterDelegate.updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`
returning `true` gives *Relaunch to update* its block, as Surf does.

## 3. Integration plan

### Dependency and bundle

Kit is a SwiftPM package that `xcodebuild -scheme Kit` builds and
`build_and_run.sh` assembles into `Kit.app` by hand, so nothing embeds
frameworks automatically.

- **Dependency.** Either SwiftPM
  (`.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")`,
  a binary target; resolved into `Package.resolved`, which release builds
  already pin with `-disableAutomaticPackageResolution`) or Surf's approach, a
  pinned, SHA-256-checked tarball fetched into `Vendor/` with `-F` flags.
  Recommend SwiftPM: Kit already pins its other packages there, and the
  checksum is in the binary target. `sign_update`, `generate_keys` and
  `BinaryDelta` come with the resolved package
  (`.build/xcode/SourcePackages/artifacts/sparkle/Sparkle/bin`), so no separate
  fetch is needed.
- **Embedding.** `build_and_run.sh` copies `Sparkle.framework` from the build
  products into `Contents/Frameworks`, and the Kit target links with
  `-rpath @executable_path/../Frameworks` (`linkerSettings`, as Surf does).
  Thin it to arm64 (`lipo`/`ditto --arch arm64`) since Kit is Apple Silicon
  only.
- **XPC services.** Kit isn't sandboxed (`Kit.entitlements` has no
  `app-sandbox`), so Sparkle doesn't use `Installer.xpc` or `Downloader.xpc`;
  its documentation allows removing them for unsandboxed apps. Removing them
  means less nested code to sign. The spike removed them, and the update still
  worked.
- **Signing (release).** In `package_app.sh`, inside-out, with the Developer ID,
  `--options runtime --timestamp`, before the app, as Sparkle documents for
  Developer ID and Surf does: `Autoupdate`, `Updater.app`, (the XPC services if
  kept; `Downloader.xpc` with `--preserve-metadata=entitlements`), then
  `Sparkle.framework`. Kit Server's signing and the app's own stay as they
  are; never `--deep`.
- **Guards to change.** `package_app.sh` refuses any `*.framework`, `*.app` or
  extra Mach-O ("New nested code bundles require an explicit signing review").
  Replace that with an allowlist naming exactly Sparkle's paths, and check
  each one's Developer ID authority, team, hardened runtime and timestamp, as
  it does for Kit Server. ADR 0076's "The app still carries no other nested
  code" changes with it.
- **Dev builds.** `build_and_run.sh` ad-hoc signs the framework too (before the
  app), so `codesign --verify --deep --strict` keeps passing. Surf found no
  notarization issues with Sparkle 2.10.1 (accepted, 0 issues).
- **Size.** Sparkle 2.10.1 is 2.9 MB universal; arm64-only without the XPC
  services is roughly 1.3 MB, about 2% of the 52 MB ZIP.

### Info.plist and dev/channel builds

Release bundles only (`KIT_MACOS_RELEASE_BUILD=1`) get:

| Key | Value |
| --- | --- |
| `SUFeedURL` | the appcast URL (HTTPS) |
| `SUPublicEDKey` | the EdDSA public key (base64) |
| `SUEnableAutomaticChecks` | `true` (no first-run prompt; ADR 0048 has no off switch) |
| `SUScheduledCheckInterval` | `7200` (today's 2 hours) |
| `SURequireSignedFeed`, `SUVerifyUpdateBeforeExtraction` | `true` (the feed is signed too; Sparkle requires both together) |
| `SUAutomaticallyUpdate` | per the decision below |
| `SUEnableSystemProfiling` | absent (off) |

Dev and channel builds never self-update:

- Without `SUFeedURL`, Kit never creates an `SPUUpdater`.
- At runtime the updater also refuses unless the bundle passes today's
  `AppUpdater.releaseVersion` rule (id `com.akonwi.kit`, no `KitDevHome`), the
  same shape as `SetUpKitPermission`. The only exception is a test bundle
  (`com.akonwi.kit.dev.*`) given a `localhost` feed, as Surf's `UpdateChannel`
  allows, for an end-to-end test.
- The *Check for Updates…* alert for development builds stays.

### Appcast and hosting

The enclosure stays the GitHub Release ZIP
(`releases/download/macos-vX.Y.Z/kit_macos-vX.Y.Z_darwin_arm64.zip`), so one
artifact serves Sparkle, the cask and today's updater. Only the feed needs a
stable URL. `releases/latest/download/…` doesn't work: app releases are
`--latest=false`, so *latest* is the CLI.

| Option | URL | Publish step | Notes |
| --- | --- | --- | --- |
| GitHub Pages (this repository's `website/`, served at `akonwi.io/kit/`; not the `akonwi.github.io` repository) | `https://akonwi.io/kit/appcast.xml` | commit `website/appcast.xml` to `main`, push; `deploy.yml` deploys | Already hosted, custom domain, cached ~10 min. Publishing means a commit after the tag (fine: the tag's source doesn't change). |
| Fixed GitHub release asset | `…/releases/download/macos-appcast/appcast.xml` | `gh release upload macos-appcast appcast.xml --clobber` | No commit. An odd extra release in the list (ignored by Kit's tag parsing). |
| `raw.githubusercontent.com` | `…/akonwi/kit/main/website/appcast.xml` | commit to `main` | No deploy, but not meant as a CDN. |
| Cloudflare R2 (Surf's model) | a Kit bucket/domain | `wrangler` upload | New infrastructure and login for Kit. |

Generate the feed like Surf's `make-appcast.sh`, not `generate_appcast`: one
item (the newest; Sparkle needs nothing older), `sparkle:version` =
`CFBundleVersion` (the commit count, which only grows on `main`),
`shortVersionString`, `minimumSystemVersion` 15.0, the enclosure's
`sparkle:edSignature` and length, and the feed signed by `sign_update`. Notes
can be a short Markdown `<description sparkle:format="markdown">` (shown only by
the standard UI) or omitted, since Kit's sheet reads GitHub. The script refuses
a key whose public half isn't the app's `SUPublicEDKey`, and refuses a build
number not above the live feed's.

### EdDSA key

- Make a new Kit key; don't reuse Surf's (a compromise or loss would then hit
  both apps).
- The user creates it, following `~/.apple-developer/README.md`'s convention:
  `~/.apple-developer/keys/kit_sparkle_ed25519.key`, `chmod 600`, a row in the
  README with its public half and what uses it. Either `generate_keys -x` to
  export or CryptoKit as Surf did; not the login Keychain, so the release
  script can use `sign_update --ed-key-file`. Never printed, copied into the
  repo, `/tmp` or a chat; backed up with the other keys (Time Machine).
- The public key goes in `build_and_run.sh` for release builds.
- If it's lost, a ZIP update can't rotate the key. One release whose
  enclosure is a Developer ID–signed disk image can, through Sparkle's
  code-signing fallback; otherwise each copy needs a manual install.
  Sparkle's ordinary key rotation (a release signed with the old key that
  carries a new `SUPublicEDKey`) needs the old key, so a backup matters.

### Release skill and scripts (PM approval before editing)

- `package_app.sh`: embed-and-sign Sparkle, the nested-code allowlist,
  `spctl` checks unchanged, plus `codesign --verify` of each Sparkle
  component.
- A new `apps/macos/script/make_appcast.sh` (feed from the packaged ZIP and
  key, signed, verified, refusing a wrong key or a non-increasing build).
- Release skill, macOS steps 4–8: after the draft release is verified and
  published, publish the feed last (so it never offers an archive that isn't
  there), then check the live feed offers the new build. Approval gate:
  publishing the feed updates every installed copy.
- `.github/workflows/macos.yml` stays a staging build; it embeds Sparkle
  ad-hoc and checks the bundle shape. No CI signing.
- An update test script (as Surf's `update-test.sh`): two builds under a
  throwaway bundle id bound to a channel home, a temporary key, a
  `localhost` feed; checks install on quit, *Relaunch to update*, a
  tampered feed refused, and that the relaunched app installs its Kit Server
  into the channel home.

### Cask

Unchanged: same URL and digest, `auto_updates true`. `brew upgrade --greedy`
or a reinstall puts the cask's version over a Sparkle-updated app, which is
harmless (same or newer).

### Migration from 0.24.x

The first Sparkle release (call it `macos-v0.25.0`) ships through both paths:

1. It's published as today: the same asset name on GitHub Releases with its
   digest. 0.24.x's updater finds it, verifies it (Developer ID with nested
   code, team, notarization; Sparkle's framework signed with the same identity
   passes `kSecCSCheckNestedCode`) and installs it.
2. Its feed goes live right after the GitHub Release is public (the feed
   always goes last), so it updates itself from then on.
3. Keep publishing the ZIP on GitHub Releases for every release: users who skip
   versions on 0.24.x keep landing on the newest Sparkle release, and the cask
   needs it anyway.
4. The Sparkle build drops `installOnQuit`, so the two updaters never both
   install. It removes the stale `AppUpdateQuitFailure` default.

Stage 1 should install the Sparkle build with 0.24.0's updater on a throwaway
copy to prove step 1 before release.

## 4. Risks

| Risk | Assessment |
| --- | --- |
| Bundle size | +1.3–2.9 MB on a 52 MB ZIP. Low. |
| Kit Server helper during replacement | Sparkle swaps the whole bundle after Kit exits. The running server runs from `<home>/server/Versions`, not the bundle, so it keeps running. `~/.local/bin/kit` leads to `Current`, untouched. The cask's `bin/kit` points into the bundle and is briefly missing during the swap, as today. Sparkle checks that the new bundle's signature, which seals `Helpers/Server.kit`, is intact; Kit's installer checks the Developer ID requirement again when it copies it into the home. Low. |
| Update while sessions run | Sessions run in the server, which an app update doesn't stop. Terminal tabs die with the app; *Relaunch to update* and Sparkle's immediate install both go through `applicationShouldTerminate`, which asks when terminals are busy. Silent install-on-quit happens only when the user quits. The server restart stays the user's choice or idle restart. Low. |
| Delta updates and the bundled server | `Server.kit`'s `kit` (~65 MB unpacked) is re-signed every release, so even an unchanged CLI differs in its signature blob; a binary delta is still small, and on a CLI change the delta is near the full size. Deltas need `generate_appcast` or `BinaryDelta` with the previous archives at hand and extra assets per release. Sparkle verifies the patched bundle and falls back to the full archive. Defer: little gain while most app releases carry a new CLI. |
| Weaker verification than today | Sparkle 2.10.1 (`SUUpdateValidator.m`) accepts an update when *either* the archive's EdDSA signature verifies against the installed key *or* the new app's code signature matches the installed app's, the key-rotation fallback. After a valid EdDSA signature it only requires the new app's code signature to be intact, from any signer, even ad hoc (the spike's update was ad hoc). It runs no `spctl`. Today Kit requires its Developer ID, team and notarization. The release script still asserts all three before publishing, but installed copies rely on the EdDSA key alone. Sparkle offers no hook to veto an unpacked update, so requiring both would need a fork. Accepted, and stated in the ADR. |
| EdDSA key custody | A new secret, as powerful as the Developer ID for installed copies: theft lets someone ship them any intact-signed app. Loss strands installed copies on a manual install, since a ZIP can't use the code-signing fallback (only signed DMGs or packages can). |
| Feed publishing mistakes | A feed published before its archive, or with a lower build, misleads every copy. Mitigated by publishing last and the script's checks. |
| Third-party code in the update path | Sparkle is widely used and maintained; pin its version and checksum and update deliberately. |
| `CFBundleVersion` | Commit counts only grow on `main`; never rewrite `main` or release from a branch with fewer commits. Already true for Kit. |

## 5. Recommendation

Adopt Sparkle as the engine, keep Kit's UI with a custom `SPUUserDriver`, keep
GitHub for notes and the CLI version, host the feed at a stable HTTPS URL with
the enclosure on GitHub Releases, no deltas or channels at first. Record it in
an ADR that amends ADR 0048 (the macOS section) and ADR 0076 (nested code).

```steps
1. Spike and ADR: SwiftPM Sparkle, embed and sign in dev and package scripts, a local-feed update between two throwaway channel builds, and 0.24.0's updater installing a Sparkle build. Write the ADR.
2. Kit-styled driver: a Developer ID signing and notarization trial first, then SPUUserDriver behind AppUpdater's existing state, delete the installer and quit-install path, the runtime guard, betas, xcodebuild tests.
3. Release tooling: release-only Info.plist keys, make_appcast.sh, release skill steps and gates. The user creates the key. Stages 2 and 3 merge together, so releases never lack an updater.
4. First Sparkle release: ship through GitHub Releases and the feed, verify on a separate account that 0.24.x moves over, then that the next release arrives through Sparkle.
```

Sparkle's standard UI instead of a custom driver is less work, but it brings
windows that don't match Kit and loses the releases-since list in the update
prompt.

## Spike (2026-12-01)

Stage 1 is proposed as
[ADR 0078](../adrs/0078-update-kit-for-mac-with-sparkle.md). Its code is on
the local branch `explore/macos-sparkle` (commit `82a686b5`), which isn't
merged; stage 2 builds on it. Only this page and the ADR are on `main`.

- **Build.** Sparkle 2.10.1 through SwiftPM (`Package.resolved` gains only
  Sparkle's pin), linked with `@rpath/Sparkle.framework` and
  `-rpath @executable_path/../Frameworks`. `build_and_run.sh` embeds it,
  thinned to arm64 without XPC services (1.5 MB), and ad-hoc signs
  `Autoupdate`, `Updater.app` and the framework before the app.
  `codesign --verify --deep --strict` passes, and dyld loads the framework
  from the bundle.
- **Packaging.** `package_app.sh` allows exactly Sparkle's three code
  bundles and executables, checks they are arm64, and signs them inside out
  with the Developer ID, hardened runtime and timestamp, checking each one's
  authority and team. The allowlist was run against a dev bundle: it passed,
  and it refused an added `Installer.xpc`. The Developer ID signing and
  notarization weren't run, since they need release credentials.
- **Gate.** `UpdateFeedPermission` allows the release (`com.akonwi.kit`, no
  channel home) an HTTPS feed only, and a `com.akonwi.kit.dev.NAME` test
  bundle a feed on 127.0.0.1 or localhost only. Kit Dev and channel builds
  get nothing. `UpdateFeedPermissionTests` covers the refusals. Release
  bundles carry no feed yet, so `AppUpdater` still updates releases.
  `SparkleUpdater` is a stand-in that uses Sparkle's standard driver.
- **Update test** (`apps/macos/script/sparkle_update_test.sh`, run with the
  user's OK). Two ad-hoc builds under `com.akonwi.kit.dev.sparkletest`,
  bound to the channel `sparkle-update-test`, with `KIT_HOME` set
  explicitly, a throwaway key in the work folder, and a signed feed on
  127.0.0.1. All checks passed:
  - v1 installed its Kit Server into the channel home, found v2, downloaded
    it, and installed it on quit.
  - The replaced app is build 2. Its signature is valid, and
    `Helpers/Server.kit` has a valid signature, is byte-identical to v2's,
    and isn't quarantined.
  - v2 launched with the Kit Server running from
    `<home>/server/Versions`, and reported no newer update.
  - A feed changed after signing was refused ("The update feed is improperly
    signed", EdDSA mismatch).
  - Cleanup stopped the channel's server and removed the home, the
    preferences and the work folder. Only the production launchd label was
    left, untouched.
- **Not covered:**
  - Both builds carry the same `dev` Kit Server, so v2's launch found it
    already installed. A newer server becoming the waiting version after a
    Sparkle update is the same code path as today's, but wasn't exercised.
  - *Relaunch to update* (the immediate install).
  - Sparkle's administrator prompt.
  - A Developer ID–signed, notarized update.
  - 0.24.0's updater installing a Sparkle build, which needs a signed
    candidate.
- **Findings for later stages:**
  - Sparkle accepted ad-hoc signed builds because the EdDSA signature
    matched, so the update test needs no signing identity.
  - The Debug binary carries an absolute rpath to DerivedData's
    `PackageFrameworks`, as SwiftPM products do. The release binary carries
    none (see the signing trial).
  - The update test needs the pinned Ard (v0.49.1) on `PATH` to build the
    channel's Kit Server.

## Decisions (2026-11-30)

The user chose:

- **UI:** Kit-styled. A custom `SPUUserDriver` drives the existing chip and
  sheet.
- **Feed:** GitHub Pages at `https://akonwi.io/kit/appcast.xml`, from
  `website/appcast.xml` on `main` through `deploy.yml`. Archives stay on
  GitHub Releases.
- **Beta channel:** yes, in the first version (see below).
- **Automatic downloads:** on. An update downloads in the background, then
  the chip reads *Relaunch to update*. It installs on relaunch or quit, never
  on its own.
- **When:** spike and ADR now, then build.

### Beta channel

- **Releases.** A beta is tagged `macos-vX.Y.Z-beta.N` and published as a
  GitHub **prerelease** with the same ZIP naming. Today's updater, the CLI and
  the TUI already ignore prereleases (ADR 0048), so 0.24.x users never get a
  beta. `package_app.sh` and the release skill gain a beta path. The cask
  stays on stable.
- **Feed.** The appcast holds the newest stable item, with no channel, and,
  when it's newer, the newest beta item with `<sparkle:channel>beta</sparkle:channel>`.
  Sparkle offers the highest build among the channels a copy allows. Build
  numbers are commit counts, so the next stable release, cut from a later
  commit, supersedes a beta.
- **Opting in.** A setting (Settings › General, *Get beta updates*, off by
  default) returns `["beta"]` from `allowedChannels(for:)`. Turning it off
  doesn't downgrade: a beta user stays on the beta until a stable release
  with a higher build arrives.
- **Notes.** With betas on, the sheet's release list includes `macos-v*`
  prereleases since the installed version.
- **Version parsing.** `ReleaseVersion` and `package_app.sh` accept only
  `X.Y.Z` today. Betas need a `-beta.N` suffix in `CFBundleShortVersionString`
  and in tag parsing. `CFBundleVersion` stays the commit count, which is what
  Sparkle compares.

### Signing trial (2026-12-01)

`package_app.sh` ran for real in a throwaway clone of `feat/macos-sparkle`,
with a local tag `macos-v0.99.0` that was never pushed. Nothing was published,
and the clone was deleted afterwards.

- The app included Kit 0.68.0 (protocol 51). Notarization was Accepted, with
  no issues in the notary log, and the app was stapled.
- All of the script's checks passed: Kit Server's checks, Sparkle's
  allowlist and signatures, and Gatekeeper for the app, Kit Server and a
  quarantined Kit Server.
- On the ZIP extracted and quarantined like a download:
  - Kit.app is `Notarized Developer ID`, and
    `codesign --verify --deep --strict --all-architectures` passes.
  - `stapler validate` passes.
  - `Autoupdate`, `Updater.app` and the framework each carry Kit's
    Developer ID, team, the hardened runtime and a secure timestamp. Each
    is accepted as `Notarized Developer ID`; the non-app parts were checked
    with `-t open --context context:primary-signature`.
- 0.24.0's updater will accept it: the app satisfies `AppUpdateInstaller`'s
  code requirement with nested code checked.
- The release binary's rpaths are `/usr/lib/swift`, `@executable_path/../lib`
  and `@executable_path/../Frameworks`, with no build-machine path.
- **Size.** Sparkle adds 1.5 MB to the app and 0.58 MB to the ZIP. The
  trial ZIP is 52.8 MB, against 52.2 MB for 0.24.0.

### Stage 2 decisions (2026-12-01)

- **Background downloads.** Sparkle reports no progress for them, so the
  chip stays hidden while one runs and appears as *Relaunch to update* when
  it's ready. *Update available* and *Updating… N%* remain for a check from
  the menu, and for an update Sparkle can't download on its own.
- **#228** (S15 offering the in-app update) waits for a later change.
- **Get beta updates** lives in a new Settings › Updates section, with the
  version, the update's state and one action. The user approved the
  rendered UI.
