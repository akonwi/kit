---
name: release
description: Prepare and publish Kit CLI and/or native macOS app releases, and upload the iPhone app to TestFlight. Use when asked to release Kit, cut a CLI or macOS app release, publish a new version, bump the package for release, or push an iPhone build to TestFlight or its testers.
---

# Release skill

Kit's Go executable and native macOS app are **independent releases**. For an
ambiguous "release Kit" request, ask whether to release the CLI, the macOS app,
or both before tagging or publishing. For both, follow each path separately;
do not force matching product versions or let one release implicitly publish the
other. Never tag, push, publish, or access signing credentials without
authorization for the relevant release.

The macOS app includes a published CLI release, so order matters: when `main`
has CLI or protocol changes that no CLI release has, release the CLI first,
then the app. The first app release with Kit Server needs a CLI release at
least `MIN_KIT` (`apps/macos/script/include_kit.sh`): release CLI `v0.68.0`
with the formula's Apple Silicon caveat, then the app, then the new cask. The
formula and cask shapes, and what happens when both are installed, are in
[references/homebrew-kit-server.md](references/homebrew-kit-server.md).

The iPhone app ships through TestFlight, not GitHub, and has no version tag;
see [iPhone app on TestFlight](#iphone-app-on-testflight). A build speaks one
session protocol, so after a protocol change it ships with the CLI release
that has that protocol, never before it.

## Validation evidence

Run the broad checks (the validation in CLI step 3, Mac step 3 and iPhone step
2) once per set of inputs, and reuse each passing result for every candidate
with the same inputs: a CLI candidate and its stable release, a Mac beta and
its release, the commit an iPhone build was checked on and R. This is the
default; run only the checks with no matching evidence.

- **Evidence** is one passing run of one check, from CI or a local run on a
  clean tree (`git status --short` empty) at a known commit, with an isolated
  `KIT_HOME`. Record each, and carry the records into the release report:
  ```
  <check> | <tested SHA> | pass | <run URL, or local + host> | <toolchain>
  go test -race ./... | 1a2b3c4d… | pass | https://github.com/akonwi/kit/actions/runs/N (ubuntu-24.04, macos-latest) | Go from go.mod
  xcodebuild test (apps/macos) | 1a2b3c4d… | pass | local, operator Mac | <xcodebuild -version>, <sw_vers -productVersion>
  ```
  A result recalled but not recorded is not evidence; run the check.
- **Match.** For each check, `git diff --name-only <tested> <candidate>` must
  change none of its inputs, and its toolchain must be the same. Inputs
  include code, tests, fixtures and testdata, dependency manifests and
  locks, and the scripts and workflows that build or run the check. When
  unsure whether a path is an input, treat it as one.

  | Check | Inputs |
  |---|---|
  | Go (gofmt, build, vet, test, `-race`) | the tree outside `apps/` (less the paths no check reads, below), plus `apps/macos/perf/`; `go version`, Bun 1.3.14 |
  | `apps/cli` (Ard and bridges) | `apps/cli/` plus the Go inputs; `ard version` equal to `.github/actions/setup-ard` |
  | actionlint | `.github/` |
  | Mac tests and scripts (step 3) | `apps/macos/`, `apps/apple/`, `api/`, `internal/version/`, `internal/serverbundle/`, `internal/apphome/`, `apps/cli/ffi/cli/`, `assets/kit/`, `testdata/mermaid/`, `website/server.json`; `xcodebuild -version`, `sw_vers` |
  | iPhone unit tests | `apps/ios/`, `apps/apple/`, `api/`; Xcode, simulator runtime and device |
  | iPhone UI scripts | the unit-test inputs plus the Go and `apps/cli` inputs, since they run against a server built from the source |

  No check reads `docs/releases/`, `docs/adrs/`, `.agents/skills/`, or
  `website/` other than `website/server.json`, which `go test
  ./internal/serverfeed/` and `test_server_feed.sh` read. A change to the
  protocol (`api/`, `internal/version/`) or to `apps/apple/` is shared:
  rerun every product's checks it reaches.
- **CI gotchas.** Tests run only on `pull_request` (`go-tests.yml`,
  `macos.yml`, `plugin-sdk.yml`); pushes to `main` run none, and most `main`
  commits land without a PR, so local runs are the usual source. Find runs
  with `gh run list --commit <PR head SHA>`; such a run tested that head
  merged into its base, so match against the head (base changes since then
  show up in the diff). Every job and matrix OS must have succeeded.
  `macos.yml` and `plugin-sdk.yml` are path-filtered: no run is no
  evidence. `macos.yml` builds staging with `KIT_MACOS_STAGING_KIT`, which
  only warns. CI never runs actionlint, the CLI dry run,
  `test_update_feed.sh`, `test_server_packaging.sh` (only `bash -n`),
  `bash -n make_appcast.sh`, `check_update_keys.sh`, or any iPhone check.
  The OpenAPI gate compares with the latest release at the time it ran.
- **Never a pass.** A failed, cancelled, skipped, unrun or waived check is
  reported as such, never as passed. A waiver covers only the release it was
  given for: ask again for the next release, including a stable after its
  candidate. A known iPhone timing flake that passes rerun alone counts;
  record both runs.
- **Not reusable.** Reuse covers only the broad checks. Run for every release,
  whatever the evidence: `git diff --check`; the protocol comparison and
  notes review (CLI step 2–3); the CLI dry run, which builds the release's
  version; the release workflow's builds, smoke tests, assets and body; Kit
  Server packaging, signing, notarization, Gatekeeper and protocol checks;
  the Mac Release staging build with its included Kit Server and
  `check_update_keys.sh`, packaging and artifact inspection; compatibility,
  incompatible-server recovery and upgrade checks; Set up Kit; downloads and
  digests; both feeds and their deploys; Homebrew; TestFlight upload and
  processing; and every authorization, approval, tag-target and `origin/main`
  check.

Example (hypothetical). Promoting `v0.80.0-rc.1`, validated at C, with
stable notes at N:
```
$ git diff --name-only C N
docs/releases/v0.80.0.md     # read by no check
website/server.json          # the candidate's feed commit
```
A notes-only promotion still carries the candidate's server feed commit,
when it was offered there. Reuse C's
Go, `apps/cli` and actionlint evidence; rerun `go test -count=1
./internal/serverfeed/` and its `-race` run (and `test_server_feed.sh` for a
Mac release at N). `KIT_RELEASE` already reads `0.80.0`. Then run everything
under **Not reusable** for `v0.80.0`. If instead Kit for Mac `0.9.0` adds a
`fix(apple): …` in `apps/apple/KitShared` after `0.9.0-beta.1`, the beta's Go
and `apps/cli` evidence still holds, but the Mac step 3 checks, iPhone unit
tests and the UI scripts for the flows it touches rerun; with a change to
`api/` or `internal/version/`, everything does, after a protocol review.

## Go CLI release (`vX.Y.Z`)

Publish Kit's executable through GitHub Releases and the `kit` Homebrew
formula. The `v*` tag workflow builds **only** CLI artifacts. The released
`kit` is the Ard project in `apps/cli` (the Ard + Cooper terminal client and
Kit's command line and server); see `apps/cli/README.md`. A release candidate
(`vX.Y.Z-rc.N`) follows the same steps with the differences in
[Release candidates](#release-candidates).

### Steps

1. Inspect `git status --short`, the current branch, and recent release tags.
   Do not include unrelated changes. Release from reviewed, committed `main`.
   Check open issues (`gh issue list`) to identify relevant limitations. Open
   issues are tracked work, not automatic release blockers; report material limitations honestly.

2. Review commits since the last published release (`gh release list` and
   `git log <previous-tag>..HEAD`). Choose a patch for fixes and maintenance,
   minor for new capabilities; ask if ambiguous. Use a stable `vX.Y.Z` tag.
   The tag is the release version: there is no package.json version bump.
   `internal/version.Version` and `Commit` keep their development defaults;
   the workflow sets them through the `apps/cli` build values `version` and
   `commit`. Compare the current session
   protocol with the previous stable tag. All breaking wire changes since that
   tag share one next protocol number; normalize accidental additional bumps
   before release and regenerate maintained clients.

3. Write release notes in `docs/releases/vX.Y.Z.md` before publishing, using
   [`docs/releases/TEMPLATE.md`](../../../docs/releases/TEMPLATE.md). Release
   notes are for people who use Kit: describe only changes they can notice
   (features, fixes, behavior, compatibility, and the public SDK, plugin, and
   API surfaces they build on). Leave out how the project is developed:
   repository agents and skills, tests, CI, ADRs and design docs, refactors,
   development scripts, and release housekeeping. The "What's changed"
   section may use the user-facing commits since the previous release as its
   changelog. Include an "Upgrade guide" only when the release has breaking
   changes; for runtime, protocol, SDK, or plugin breaks, give version-matched
   migration guidance that users and coding assistants can follow. Document
   relevant compatibility and platform limits. Review the notes against the
   shipped code; do not claim outstanding checks have passed. The workflow
   requires this file and publishes it verbatim.

   Set `KIT_RELEASE` in `sdk/plugin/kit-plugin.ts` to `"X.Y.Z"`, without the
   `v`. Plugins copy the helper from the release tag, and this constant tells
   them which release their copy came from. A release candidate sets the
   stable version it is a candidate for, so promotion can tag the same commit.
   Commit it with the release notes.

   Validate before publishing, reusing matching evidence and running the
   rest ([Validation evidence](#validation-evidence)):
   ```sh
   gofmt -l .
   go build ./...
   go vet ./...
   go test ./...
   go test -race ./...
   go run github.com/rhysd/actionlint/cmd/actionlint@latest .github/workflows/*.yml
   git diff --check
   ```
   Then run the `apps/cli` checks listed in `apps/cli/README.md` (Ard
   formatting, type checks, and tests; vet and tests of its Go bridges) with
   the Ard version pinned in `.github/actions/setup-ard/action.yml`.
   Formatting must produce no filenames. Use an isolated `KIT_HOME` for tests.
   CGO and a C/C++ toolchain are required for Tree-sitter (ADR 0021).

4. Dry-run the release build on the local platform before tagging. Substitute
   the intended version below. Use a temporary output directory, not tracked
   build artifacts:
   ```sh
   version=1.2.3
   commit=$(git rev-parse HEAD)
   out=$(mktemp -d)
   # On macOS, also export MACOSX_DEPLOYMENT_TARGET=14.0.
   (cd apps/cli && ard deps fetch && CGO_ENABLED=1 GOFLAGS="-trimpath -ldflags=-s" \
     ard build main.ard --release --define version="$version" \
     --define commit="$commit" --out "$out/kit")
   tar -czf "$out/kit.tar.gz" -C "$out" kit
   mkdir "$out/extracted"
   tar -xzf "$out/kit.tar.gz" -C "$out/extracted"
   KIT_HOME="$out/home" "$out/extracted/kit" version
   KIT_HOME="$out/home" "$out/extracted/kit" --help
   ```
   Assert the first line of version output is exactly
   `kit X.Y.Z (<full commit SHA>)` and the tarball contains only `kit`. With
   `KIT_HOME` set, a second line names that home (`home: <KIT_HOME>`); any
   other home is a channel home, which a release must not have: naming a
   channel is what binds a build to an isolated
   `~/.local/state/kit/<channel>/home`, and a release names none (ADR 0047).
   Remove the temporary directory when done.
   This validates only the host platform, not all four release targets.
   Run it for every release; a candidate's dry run built another version.

5. Commit any intended release preparation with a Conventional Commit and push
   `main`. No empty version-bump commit is needed. Ensure the working tree is
   clean and the intended commit is on `origin/main`. Only with authorization
   to publish, tag that commit and push the tag:
   ```sh
   git tag vX.Y.Z
   git push origin vX.Y.Z
   ```
   `.github/workflows/release.yml` builds on native macOS/Linux arm64/amd64
   runners using Go from `apps/cli/go.mod` and the pinned Ard release, with CGO
   enabled. macOS targets 14.0 or newer;
   Linux builds use Ubuntu 24.04 (glibc 2.39 baseline). Tree-sitter is compiled
   in; system libraries remain platform dependencies. Do not claim fully
   static Linux binaries or compatibility with older libc versions.

6. Watch the tag's workflow (`gh run list --workflow=release.yml`, then
   `gh run watch <run-id> --exit-status`). Each job packages only the `kit`
   executable and smoke-tests the extracted binary's version and help.
   The release job publishes `docs/releases/vX.Y.Z.md`, not generated PR summaries
   or web-bundled notes. Verify the published body matches the curated notes.
   Confirm all four `kit_vX.Y.Z_<platform>.tar.gz` assets exist:
   ```sh
   gh release view vX.Y.Z --json assets,body
   ```
   Platforms: `darwin_arm64`, `darwin_amd64`, `linux_arm64`, `linux_amd64`.

7. Publish the release's **Kit Server**, which Kit for Mac installs and
   includes ([ADR 0079](../../../docs/adrs/0079-update-kit-server-independently-of-kit-for-mac.md)).
   On the operator's Mac, from a clean checkout at the tag, with the
   Developer ID identity in the keychain and the `kit` notarytool profile
   (see the `apple-developer-credentials` skill; never print a key):
   ```sh
   KIT_DEVELOPER_ID_APPLICATION='Developer ID Application: Akonwi Ngoh (M7B73F53MK)' \
     KIT_NOTARY_KEYCHAIN_PROFILE=kit \
     apps/macos/script/package_server.sh vX.Y.Z --upload
   ```
   It downloads the published `kit_vX.Y.Z_darwin_arm64.tar.gz`, checks
   GitHub's digest, refuses a tag that isn't above every earlier release or
   whose session protocol is lower than theirs, wraps `kit` as `Kit
   Server.app`, signs it with the hardened runtime and Kit Server's
   entitlements, checks it serves the release's protocol in a temporary Kit
   home, notarizes and staples it, checks Gatekeeper on it and on a
   quarantined copy, and uploads `kit-server_vX.Y.Z_darwin_arm64.zip`. Without
   `--upload` it only writes `apps/macos/dist/servers/`. Uploading needs the
   release's authorization; it refuses to replace an asset the release
   already has. Confirm the asset and its digest:
   ```sh
   gh release view vX.Y.Z --json assets --jq '.assets[] | select(.name | startswith("kit-server_")) | .name + " " + .digest'
   ```
   A release without its Kit Server still installs everywhere else; Kit for
   Mac takes the next release that has one.

8. **Publish the server feed**, only with the user's explicit OK for this
   release and only after step 7's asset is uploaded and confirmed. Every
   Kit for Mac on the release's session protocol installs it at its next
   check, without a click
   ([ADR 0079](../../../docs/adrs/0079-update-kit-server-independently-of-kit-for-mac.md)).
   From an up-to-date `main` (`git pull --rebase`), on the operator's Mac,
   with the tag and the ZIP step 7 wrote:
   ```sh
   apps/macos/script/make_server_feed.sh vX.Y.Z
   ```
   It checks that the tag is the same commit here and on GitHub, that the
   release is published (a prerelease exactly when it is a candidate), and
   that the ZIP is the asset GitHub publishes (same SHA-256). It also checks
   the release order against every published release, and that Kit Server is
   Kit's notarized Developer ID build of the tag's version, commit and
   protocol, which Gatekeeper accepts quarantined. Then it rewrites
   `website/server.json`. Review the diff: the new item, and only older
   items of its protocol dropped. Commit only that file as
   `chore(release): offer Kit Server X.Y.Z` and push it.
   - **This is a second commit the CLI release pushes to `main`**, after its
     release commit and tag. If the push is rejected, `git pull --rebase`
     and push again; never force. When a Kit for Mac release goes out too,
     push its appcast only after this feed has deployed.
   - `deploy.yml` deploys what `website/script/build.sh` copies, which
     refuses a feed `server_feed.py check` rejects. Other `website/` changes
     already on `main` go live with it; check what else is waiting.
   - A feed that fails that check fails the **whole** site deploy, so
     nothing in it goes live, an appcast change included. Run
     `python3 apps/macos/script/server_feed.py check website/server.json`
     before pushing, and when a deploy fails on it, fix or revert the feed
     first; the next deploy then carries everything waiting.
   - Watch the deploy (`gh run list --workflow=deploy.yml`, then
     `gh run watch <id> --exit-status`), then check the live feed:
     ```sh
     python3 apps/macos/script/server_feed.py live website/server.json
     ```
     It waits up to ten minutes for `https://akonwi.io/kit/server.json` to
     match the committed file byte for byte.
   - **Withdrawing** a Kit Server: revert its feed commit, push and check it
     the same way, and delete its asset (`gh release delete-asset vX.Y.Z
     kit-server_vX.Y.Z_darwin_arm64.zip`). Homes that installed it keep it
     until a higher version arrives, which only a new release brings.

9. Update `../homebrew-tap/Formula/kit.rb` using downloaded release assets and
   their SHA-256 hashes. Update version, all four URLs/hashes, install logic
   (the archive now contains only `kit`, no `runtime`), OS requirements, and
   the version test. Keep the Apple Silicon caveat from
   [references/homebrew-kit-server.md](references/homebrew-kit-server.md#formula-kit),
   added with `v0.68.0`. Inspect the formula before editing. Commit with subject
   `kit X.Y.Z` and push with release authorization. Verify:
   ```sh
   brew update && brew upgrade akonwi/tap/kit && brew test kit
   ```
   Verify manual extraction/install too. Follow the migration guidance and
   report any unverified distribution behavior without treating open issues
   as release gates.

10. Report the version, validation records and platform limits, release
    commit, tag, GitHub release URL, the Kit Server asset and its digest, the
    server feed commit and its deploy run, and Homebrew tap commit. Never
    imply a local dry run published a release or verified other platforms.

### Release candidates

A release candidate tests the release process and a build before promoting
it. Tag it `vX.Y.Z-rc.N` (the workflow rejects other prerelease forms), with
notes in `docs/releases/vX.Y.Z-rc.N.md` that say what the candidate tests and
how to try it. The workflow publishes it as a GitHub **prerelease**, so it never
becomes the latest release that in-app release history and the OpenAPI
compatibility gate read. Publish its Kit Server with `package_server.sh
vX.Y.Z-rc.N --upload` as for a release; the script checks the candidate is a
prerelease. Offer it in the server feed with `make_server_feed.sh
vX.Y.Z-rc.N`, with the same approval, as a beta item: Kit for Mac copies with
**Get beta updates** on install it. The release `vX.Y.Z` replaces it there.
Do not update the Homebrew formula for a candidate.

Client/server compatibility depends only on the session protocol
(`internal/clienttransport`), so a candidate that keeps the stable
protocol can attach to a running stable daemon. Prefer an isolated `KIT_HOME`
anyway: a candidate's daemon may migrate the database in ways older releases
cannot reopen. Download each platform's archive
you can run and check `kit version`, `kit --help`, and an interactive session.

Fix problems forward and tag `rc.N+1`. To promote, tag `vX.Y.Z` on the tested
commit (or on a later commit that only adds the stable notes) and follow the
stable steps, including Homebrew. Step 3 reuses the candidate's evidence for
unchanged inputs; a feed commit offering the candidate changes
`website/server.json`
(see the example in [Validation evidence](#validation-evidence)).

## Native macOS app release (`macos-vX.Y.Z`)

The app is a regular Apple Silicon, macOS 15+ release that includes Kit
Server: the published `kit` of one CLI release, in
`Kit.app/Contents/Helpers/Server.kit`. Follow
[ADR 0029](../../../docs/adrs/0029-distribute-native-macos-app-separately.md),
[ADR 0076](../../../docs/adrs/0076-include-the-kit-server-in-the-macos-app.md),
and [`apps/macos/README.md`](../../../apps/macos/README.md). The app release is **manual**:
`.github/workflows/macos.yml` builds a non-distributable PR staging app; it
does not sign, notarize, tag, or publish an app.

Installed copies update themselves through Sparkle
([ADR 0078](../../../docs/adrs/0078-update-kit-for-mac-with-sparkle.md)). They
read the feed `https://akonwi.io/kit/appcast.xml`, which is
`website/appcast.xml` on `main`, deployed by `deploy.yml`. Each feed item
points at the release's ZIP on GitHub Releases and carries its notes. The feed
and every archive are signed with Kit's update key,
`~/.apple-developer/keys/kit_sparkle_ed25519.key`.

- **Publishing the feed is publishing the update.** Pushing a change to
  `website/appcast.xml` reaches every installed copy at its next check (every
  two hours), and copies download it on their own. It has its own approval
  gate: never change, commit or push the feed without the user's explicit OK
  for that release, given after the GitHub Release is published and verified.
- **The key** is passed to `make_appcast.sh` as a path and nothing else. Never
  print, copy, move or commit it. Sign only through `make_appcast.sh`, which
  signs a random nonce to prove the key is the app's, then only a notarized
  release ZIP that GitHub publishes and the feed; it refuses anything else.
  If the key is lost, installed copies can move to a new one only through a
  release whose enclosure is a disk image signed with Kit's Developer ID, or
  by a manual install (ADR 0078). Ask the user before either.
  The public key in `apps/macos/script/update_feed.sh` is meant to be
  committed.
- **Build numbers** are the release commit's `git rev-list --count`; a beta's is
  `COUNT.N`. Sparkle installs only a higher one, and `make_appcast.sh` refuses a
  build that isn't above the feed's. A release therefore needs at least one
  commit after its last beta (its notes commit does it), and `main` is never
  rewritten.
- **The first Sparkle release** reaches copies through the updater of 0.24.x
  and earlier, which reads GitHub Releases, not the feed; Sparkle takes over
  only after it is installed. Before publishing it, install it with 0.24.x's
  updater on a throwaway copy and check that the result updates from the feed.
  Its feed holds only that release. People who skip it keep the old updater
  and the cask (`brew upgrade --cask kit-app`) as their path.

1. Check both the Kit and `../homebrew-tap` worktrees, current tags and published
   releases. Release only from reviewed, committed `main`. Choose the app's own
   `X.Y.Z` version (starting at `0.1.0`), not the CLI version, or a beta
   `X.Y.Z-beta.N` (see [App betas](#app-betas)). Review app changes
   since the previous `macos-v*` tag and ensure the source-derived
   `CFBundleVersion` build number increases. Identify the included CLI
   release: the newest stable `vX.Y.Z` tag merged into the release commit (a
   beta may include a newer candidate; see [App betas](#app-betas)). It
   must be published, at least `MIN_KIT` in `apps/macos/script/include_kit.sh`
   (the first CLI release with Kit Server support), and speak the app's
   session protocol. The app includes exactly that CLI release. When main
   carries CLI changes or a protocol change that no CLI release has, release
   the CLI first; the first app release that includes Kit Server must follow
   the CLI release that reaches `MIN_KIT`. Changes to the protocol or
   compatibility policy require explicit review.
2. Prepare curated, version-matched app notes for the reviewed release commit
   before tagging, for people who use the app only (the same rule as the CLI
   notes: no development-process changes). The same file is the GitHub
   Release's `--notes-file` and the feed's notes, which Kit's update sheet
   shows until GitHub lists the release; `make_appcast.sh` refuses empty notes or notes that differ
   from the GitHub Release. Include its full source SHA, supported macOS/architecture,
   the included Kit version, protocol compatibility, manual
   install/update path, Cask status, and material limitations or skipped checks.
   While users may still move over from Homebrew's formula, say what Set up
   Kit changes and how to undo it: remove the `~/.local/bin/kit` link, and
   `brew install akonwi/tap/kit` to return to the formula.
   The app release is manual: supply the finalized notes to `gh release create`
   with `--notes-file`; no workflow reads a tracked app notes file. If committing
   notes, do so **before** selecting the release commit—do not change or retag
   the source merely to put its own SHA in a tracked file. Confirm the intended
   tag and release commit before building.
3. Verify generated OpenAPI code (`apps/apple/KitShared/script/generate_openapi.sh --check`), shell syntax (`bash -n apps/macos/script/build_and_run.sh
   apps/macos/script/package_app.sh apps/macos/script/make_appcast.sh`),
   `git diff --check`, the feed tooling's own test
   (`apps/macos/script/test_update_feed.sh`, throwaway keys only), the Kit
   Server packaging test (`apps/macos/script/test_server_packaging.sh`, no
   keys), the server feed test (`apps/macos/script/test_server_feed.sh`, no
   keys), and the
   full macOS suite from `apps/macos`:
   ```sh
   xcodebuild -scheme Kit -destination 'platform=macOS' \
     -derivedDataPath .build/xcode -skipPackagePluginValidation test
   ```
   Reuse matching evidence for these, except `git diff --check`, and run the
   rest ([Validation evidence](#validation-evidence)). For every release, run
   the arm64 Release staging build and check its architecture, bundle
   version/build, source commit, client-release identity, fixture exclusion,
   and included Kit Server (`KitServerVersion`, `check_included_kit.sh` with
   the protocol) as in `.github/workflows/macos.yml`, without
   `KIT_MACOS_STAGING_KIT`, so it refuses what a release would. Run
   `apps/macos/script/check_update_keys.sh` on the staged app as well: a
   release carries Kit's feed and public key. This staging app is ad-hoc signed and
   must **not** be published. Do not start, replace, or restart a production
   daemon to run compatibility checks; use an isolated `KIT_HOME` when a
   development server or database is needed.
4. With authorization, tag the reviewed clean commit `macos-vX.Y.Z`. From that
   exact checkout, with the operator's Developer ID Application identity in the
   keychain and the `kit` notarytool keychain profile, run:
   ```sh
   KIT_DEVELOPER_ID_APPLICATION='Developer ID Application: Akonwi Ngoh (M7B73F53MK)' \
     KIT_NOTARY_KEYCHAIN_PROFILE=kit \
     apps/macos/script/package_app.sh macos-vX.Y.Z
   ```
   The script needs GitHub access: it downloads the included CLI release's
   Kit Server, `kit-server_vX.Y.Z_darwin_arm64.zip`, signed and notarized
   when the CLI release published it, and checks it against the digest
   GitHub reports. It refuses a release at or after `MIN_SERVER_ASSET`
   (`apps/macos/script/include_kit.sh`) that has none. For an older release
   it downloads `kit_vX.Y.Z_darwin_arm64.tar.gz` instead and signs Kit Server
   itself. It fails rather than building `kit` when it can't download. It
   builds arm64 Release, checks or signs Kit Server, signs the app with
   hardened runtime,
   runs the included server in a temporary Kit home to check its protocol,
   notarizes, staples, assesses Gatekeeper for the app, Kit Server, and a
   quarantined copy of Kit Server, prints the included Kit version, and
   creates
   `apps/macos/dist/releases/kit_macos-vX.Y.Z_darwin_arm64.zip` and `.sha256`.
   It refuses dirty or untagged source; never publish the ad-hoc development
   bundle or expose keychain credentials in notes or logs.
5. Verify the ZIP checksum, extract it outside the checkout, and inspect the
   app's architecture, source commit, bundle version/build,
   Developer ID signature, stapled ticket, and Gatekeeper assessment. Inspect
   `Contents/Helpers/Server.kit` too: its Developer ID signature, hardened
   runtime and entitlements, `spctl` assessment, and that its `kit version`
   under a temporary `KIT_HOME` names the included CLI release and commit. Exercise
   the installed artifact against a compatible running server and check
   incompatible-server recovery without altering that server. For upgrades,
   verify retained settings, drafts, and window restoration. Do not claim
   cross-version live testing unless it was actually done.
6. Check Set up Kit by hand with the notarized app, on a separate macOS user
   account or a VM, **never the operator's own account**: only a release
   build changes anything, so this is its only real run before users. Start
   with Homebrew's `kit` formula and the published `kit-app` cask both
   installed and the formula's server running with a session working. Copy
   the candidate app over the cask's `/Applications/Kit.app`. Then check:
   - Launching shows the Set up Kit sheet once, after restored windows open.
     The Server item names Homebrew's kit; the Command line item names
     Homebrew's formula.
   - **Restart Now** asks inside the item with the busy count. Restarting
     brings up the included version, running from
     `~/.kit/server/Versions` under launchd
     (`launchctl list | grep com.akonwi.kit.server`).
   - **Switch to Kit's kit** lists `brew uninstall akonwi/tap/kit` and the
     `~/.local/bin/kit` link. Confirming shows brew's output, uninstalls the
     formula, and makes the link; no shell profile changes.
   - If the account's shell doesn't have `~/.local/bin` on `PATH`, the item
     shows the `export PATH=…` line with **Copy Command**; after adding it to
     the profile, **Check Again** turns the item done.
   - The item turns done from a new login shell, and `kit version` in a new
     terminal names the included CLI release.
   - Quitting and relaunching doesn't show the sheet again; the checklist is
     gone from Settings › Servers.
   Record the results in the app notes, or record that the check was waived.
7. With push/publication authorization, push `main` and the app tag. Create a
   **draft** regular GitHub Release using the curated notes, ZIP, and checksum;
   use `--verify-tag --latest=false` so the macOS app does not replace the CLI's
   Latest release. Check tag target, draft body, asset names, sizes, and digests
   against the local candidate. Fresh-download verification of draft assets is
   the default distribution check; if the user explicitly waives it, record
   that it was not performed. Publish the draft only after the agreed checks
   pass (or explicitly waived checks are recorded). There is no Go release
   workflow for `macos-v*` tags.
8. **Publish the feed**, only with the user's explicit OK for this release
   and only after step 7's release is published and verified. When a CLI
   release goes out alongside, its session pushes its commits first, and its
   server feed deploys; push the appcast after them, never at the same time. From an up-to-date `main`
   (`git pull --rebase`), with step 2's notes file:
   ```sh
   apps/macos/script/make_appcast.sh macos-vX.Y.Z notes.md \
     apps/macos/dist/releases/kit_macos-vX.Y.Z_darwin_arm64.zip
   ```
   It checks the app is Kit's notarized Developer ID build, the ZIP is the
   asset GitHub publishes (same SHA-256), the notes are the GitHub Release's,
   and the key is the one the app trusts, then rewrites `website/appcast.xml`
   and signs it. Review the diff: the new item, its build and notes, and
   nothing else changed. Commit only that file as
   `chore(macos): offer Kit for Mac X.Y.Z` and push it.
   - **This is the one commit the Mac release pushes to `main`** besides its
     notes. If the push is rejected, `git pull --rebase` and push again; never
     force.
   - `deploy.yml` runs on any push to `main` that touches `website/`, and
     deploys what `website/script/build.sh` copies, an explicit file list
     that includes `appcast.xml`. Other `website/` changes already on `main`
     go live with the feed. Check what else is waiting before pushing; a
     `website/server.json` that fails `server_feed.py check` fails the whole
     deploy, this appcast included.
   - Watch the deploy (`gh run list --workflow=deploy.yml`, then
     `gh run watch <id> --exit-status`), then check that
     `curl -fsSL https://akonwi.io/kit/appcast.xml` matches the committed
     file byte for byte. GitHub Pages may serve the old feed for a short
     while; check again until it matches.
   - **Rollback:** reverting the feed commit and pushing stops copies that
     haven't downloaded the update. It doesn't undo an update a copy has
     already downloaded or installed. Those copies recover only through a new
     release with a higher build. Confirm a revert the same way: its deploy
     run succeeds and the live feed matches the reverted file.
9. Update `../homebrew-tap/Casks/kit-app.rb` to the shape in
   [references/homebrew-kit-server.md](references/homebrew-kit-server.md#cask-kit-app),
   using the **published** app asset URL and exact SHA-256. Leave
   `Formula/kit.rb` to the CLI release. Check macOS 15+
   and arm64 constraints, run `brew audit --cask --strict akonwi/tap/kit-app`
   and `brew style --cask akonwi/tap/kit-app` from a tap visible to Homebrew,
   and test `brew install --cask akonwi/tap/kit-app` (or `brew upgrade --cask`
   for an existing installation). Verify the installed `/Applications/Kit.app`
   metadata, signature, Gatekeeper assessment, launch, and that
   `$(brew --prefix)/bin/kit` leads into the app's `Server.kit` (or that
   Homebrew skipped the link because the formula's `kit` is there). Installing
   the cask starts nothing; the app installs and starts its Kit Server when it
   launches. On the separate account or VM from step 6, before pushing, check
   the new cask from the local tap change:
   - `brew install --cask` while the formula is installed warns that it skips
     linking `bin/kit` and succeeds.
   - `brew reinstall --cask akonwi/tap/kit-app` leaves the server running,
     links `bin/kit` once the formula is gone, and the relaunched app keeps
     using the server.
   - `brew uninstall --zap --cask akonwi/tap/kit-app`, after `kit server
     stop`, removes `~/.kit/server` and nothing else in `~/.kit`.
   Push the tap change only with authorization.
10. Report the app version, full source commit and tag, checksum, the feed
    commit and its deploy run, validation records
    (including waived or untested checks), GitHub Release URL, Cask commit and
    installation result. Keep CLI and app release outcomes distinct.

### App betas

A beta (`macos-vX.Y.Z-beta.N`) reaches only copies with Settings › Updates ›
**Get beta updates** on. It follows the steps above, with these differences:

- Tag `macos-vX.Y.Z-beta.N`; `package_app.sh` builds version `X.Y.Z-beta.N`
  with build `COUNT.N`.
- Its notes follow the same rule and say what the beta changes for people who
  use the app.
- Publish the GitHub Release as a **prerelease** (`--prerelease`, still
  `--latest=false`). Kit's GitHub check and the cask never offer one.
- Skip step 9: the cask stays on the last release.
- It includes the newest CLI release or release candidate merged into its
  commit, whichever is newer (`include_kit.sh --beta-release`). A candidate
  `vX.Y.Z-rc.N` must be a published GitHub prerelease with its Kit Server
  and speak the app's protocol, as a release must. So a beta can ship a
  protocol change with that protocol's candidate before its CLI release:
  tag the beta on a commit that has the candidate's tag merged, after the
  candidate's Kit Server is uploaded. A release never includes a candidate.
- `make_appcast.sh` keeps the newest release and adds the beta with
  `<sparkle:channel>beta</sparkle:channel>`. The next release replaces both.
- The release after a beta reuses the beta's step 3 evidence for unchanged
  inputs. Its included Kit is usually a newer CLI release, which the
  staging build and packaging check again anyway.

## iPhone app on TestFlight

`apps/ios/script/upload_testflight.sh` archives the Release app
(`com.akonwi.kit.ios`) and uploads it; the build number is the UTC time,
`YYYYMMDD.HHMM`. App Store Connect IDs, TestFlight groups and signing are in
`~/.apple-developer/README.md`, and the `apple-developer-credentials` skill
shows the `asc` commands. Uploading needs authorization; so does adding a
build to the external group, which submits it for beta review.

1. Pick the commit. Alongside a CLI release, use that release commit R;
   otherwise, reviewed `main`. Check its `SessionProtocolVersion` against
   the newest published CLI: if `main` is ahead, wait for the CLI release.
   List the app changes since the last TestFlight build
   (`git log <last-build-commit>..R -- apps/ios apps/apple`).
2. Check the source you'll upload: the unit tests and the essential UI test
   scripts against an isolated server built from it (`apps/ios/README.md`),
   the distribution certificate and the "Kit iOS App Store" and "Kit iOS
   Share App Store" profiles, and the key from `. ~/.apple-developer/env.sh`.
   Known timing flakes rerun alone. To get ready before R exists, check the
   candidate R will be made from, then reuse that evidence for R by
   [Validation evidence](#validation-evidence): a change to the Go or
   `apps/cli` inputs reruns the UI scripts, since their server is built from
   the source, and a change under `apps/ios`, `apps/apple` or `api/` reruns
   the unit tests too.
3. Upload from a clean detached checkout of R, never a working branch:
   ```sh
   git worktree add --detach ../kit-worktrees/ios-release R
   cd ../kit-worktrees/ios-release && . ~/.apple-developer/env.sh
   apps/ios/script/upload_testflight.sh
   ```
4. Wait for processing (`asc builds list --app 6829863594 --limit 3`; App Store Connect shows
   `20261130.0358` as `20261130.358`) until it's `VALID`. The internal group
   gets it automatically.
5. Set "What to Test" notes: what changed for someone using the app (or
   "no app changes since <build>"), and the oldest Kit server it works with,
   plus any feature that needs a newer one.
6. Only when asked, add it to the external TestFlight group with the public
   link. Look up its current name and ID in `~/.apple-developer/README.md`.
   Adding the build submits it for beta review; check the review state after.
7. Remove the release worktree and its `.build` output, and report the build
   number, processing and review state, the commit, the groups it's in, and
   the validation records.
