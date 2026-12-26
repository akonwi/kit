# Apple client development: stability audit and plan

Status: audit only. No product code changed, no build run for this document,
no issue filed. Every number below is either read from a file in this
repository, from a retained result bundle or log, or measured with a
read-only command (`du`, `sysctl`, `xcresulttool`, `kit-heavy-slot --status`).
Where I did not measure something, the text says so.

The complaint being audited: Apple builds are memory intensive, computationally
expensive, and the test suite is not consistent.

## Evidence used

- Repository: `apps/macos/README.md`, `apps/ios/README.md`,
  `apps/macos/Package.swift`, `apps/apple/KitShared/Package.swift`,
  `apps/macos/script/test.sh`, `apps/macos/script/build_ghosttyvt.sh`,
  `apps/macos/script/build_and_run.sh`, `apps/ios/script/test_*.sh`,
  `.github/workflows/macos.yml`, `.github/actions/setup-ghostty`,
  `.github/workflows/macos-ghostty-cache.yml`, `.github/workflows/pr-changes.yml`,
  `apps/macos/perf/README.md`.
- Retained release evidence: `/tmp/kit-release-0.80.0.E7ZplQ/evidence.md`
  (and its logs and result bundles), `/tmp/kit-mac036-triage.mN5ccz/findings.md`,
  `/tmp/kit-editor-scroll-merge.5y6lYo`.
- The `KitTests.xcresult` and `KitWebKitTests.xcresult` in
  `/tmp/kit-release-0.80.0.E7ZplQ/macos-results-retry`, read with
  `xcrun xcresulttool get test-results …`.
- Machine state at audit time (read only).

## 1. What the setup is

### Code and build graph

| Piece | Fact |
|---|---|
| macOS app | `apps/macos`, SwiftPM package `Kit`, 242 source files / 55,285 LOC |
| Shared Apple code | `apps/apple/KitShared`, 191 source files / 119,540 LOC, 11 library products, 18 test files / 3,507 LOC |
| iPhone app | `apps/ios` Xcode project (`Kit`, `KitShare`, `KitTests`, `KitUITests`), 85 app files / 20,168 LOC, 49 unit test files, 25 UI test files, 23 flow scripts |
| macOS tests | 241 files / 47,529 LOC in one app-hosted `KitTests` bundle |
| External pins | 14 in `apps/macos/Package.resolved`, 13 in `KitShared/Package.resolved` |
| In-tree packages | `apps/macos/Vendor/CodeEditTextView`, `Vendor/CodeEditSourceEditor`, `apps/ios/KitGrammars` |
| Native dependency | `GhosttyVt` binary target, built from Ghostty `83edd491…` with Zig 0.16.0 by `build_ghosttyvt.sh` |
| Build plugins | `swift-openapi-generator` (committed output is checked with `generate_openapi.sh --check`), SwiftLint build-tool plugins from the CodeEdit packages |

The macOS test bundle is hosted by the `Kit` app executable, so every test
process brings up AppKit and a window server connection. That is the documented
reason `swift test` is unreliable here and `xcodebuild` is required.

### How tests run today

macOS (`apps/macos/script/test.sh`):

1. `xcodebuild build-for-testing` once.
2. The ordinary pass, `test-without-building`, skipping the 8 WebKit suites.
3. A second pass, `-parallel-testing-enabled NO`, running only those 8 suites
   one at a time.
4. A zero-selection guard on the WebKit pass.

The ordinary pass is parallel (Swift Testing runs tests in parallel by
default; `TestTiming.swift` says so explicitly). The wait helper is
`eventually`, with a 60-second limit whose comment admits the main actor and
the cooperative pool have been "busy for seconds at a time" on CI runners.

CI (`.github/workflows/macos.yml`): pull requests only, `macos-latest`,
`DEVELOPER_DIR` from `.xcode-version` (27.3 since the pin was moved to the
Xcode the app ships with; it was 26.6 before). Jobs: path
selection, macOS test, protocol check, release staging, channel bundle. Only
`Vendor/GhosttyVt` is cached (`setup-ghostty`); there is no SwiftPM or
DerivedData cache. `macos-ghostty-cache.yml` rebuilds Ghostty on `main` twice a
week so pull requests can restore it. There is **no CI job for the iPhone app**
anywhere under `.github` (grep for `iOS Simulator`, `simctl`, `iPhone` finds
nothing).

### Toolchains in play

| Where | Fact |
|---|---|
| This Mac | macOS 27.3 (26C62), Xcode 27.3 (27C47), only the iOS 27.2 simulator runtime |
| CI | Xcode 27.3 since 2026-12-25 (26.6 before), `macos-latest` |
| iPhone target | `IPHONEOS_DEPLOYMENT_TARGET = 26.0` |
| Documented | `apps/macos/README.md`: "Requires macOS 15+ and Xcode 26 or newer", and that CI tests with the Xcode `.xcode-version` names, whose test host gives SwiftUI's newer selectable text, which some Markdown tests still expect in its old form |

Until 2026-12-25 the local machine could not reproduce CI's test host, and CI
could not reproduce the local one; that split was the single largest source of
"the suite isn't consistent". The pin now names 27.3 on both sides. What
remains is not a toolchain split but the 28 tests that still expect the older
selectable text.

### Cost of a build

Measured facts (not estimates):

- One checkout's macOS build products: `apps/macos/.build/xcode` = **6.7 GB**
  (previous-mac checkout in the release evidence).
- One checkout's iOS build products: `apps/ios/.build/xcode` = **2.0 GB**.
- Global caches: SwiftPM **5.4 GB**, Xcode DerivedData **3.2 GB**,
  CoreSimulator **21 GB**.
- The 0.80.0 release evidence directory alone is **28 GB**
  (`/tmp/kit-release-0.80.0.E7ZplQ`), with 7.0 GB in a Mac editor-triage worktree
  and 14 GB in a CLI release checkout. Disk at audit time: 710 GB used of 926 GB.
- Machine: MacBook Pro M3 Pro, 12 cores, 18 GiB RAM. At audit time swap was
  **10.6 GB of 11.3 GB used**, memory 38 % free, and **five simulators were
  booted** (all but one belonging to other sessions or projects), with an
  Xcode process at 100 % CPU from the concurrent release session.
- macOS suite timing from the retained bundle: start 1798140990.76, finish
  1798141149.27 → **158.5 s** wall for 2,053 test cases; the serialized WebKit
  pass was **32.2 s** for 40 cases. CI timings were not measured here.

I did not measure peak memory of a build or of a test run. The 18 GiB/10.6 GB
swap state and the heavy-slot's compressed-memory limit are the only memory
evidence I have; they support "memory is contended" and do not by themselves
prove which process used it.

### The heavy slot

`/Users/akonwi/.local/share/kit-heavy-slot/bin/kit-heavy-slot` wraps every
Xcode build or test and is required by the release and perf workflows.
Its config is `HEAVY_MIN=1`, `HEAVY_MAX=1`: exactly one heavy command at a time
across all Kit workers, so one Mac build blocks every other worker's Mac or iOS
build.

`--status` at audit time:

```
slot 1 (always open): busy: bash (pid 71663…); bash (pid 71709…);
  bash (pid 72998…); xcodebuild (pid 73013…)
room now: no (load 13.89 of 12 allowed; compressed memory 3 of 4 GB allowed;
  memory pressure normal; swap in use 10.3 GB, not counted);
  seconds until the next start above slot 1: 330
disk now: yes (181 GB free; heavy jobs start at 15 GB or more)
```

Note the admission policy counts load and compressed memory but **not swap**,
which was 10.3 GB. A machine can be deeply swapped and still be admitted if
load and compression dip. That is a design fact of the slot, not a bug I
measured.

## 2. What is inconsistent, classified

Facts are marked **F**; hypotheses and unproven attributions **H**.

### 2a. Environment and toolchain

- **F** Local Xcode is 27.3; CI pinned 26.6 until 2026-12-25, when the user
  had it moved to 27.3 because that is the Xcode the app is built and released
  with. The README documents four suites failing under Xcode 27 because its
  test host gets SwiftUI's newer selectable text.
- **F** The retained full-suite bundle in the 0.80.0 evidence carries 2,121
  runtime warnings: 1,442 "Accessing Environment<Optional<TranscriptSessionLink>>'s
  value outside of being installed on a View" and 679 the same for
  `TranscriptToolContext`. This is SwiftUI misuse in the product, independent
  of the toolchain, and it floods logs and result bundles. Fixed in
  b9e1bfad by passing both values from the SwiftUI parent as plain parameters
  instead of reading `@Environment` in the representable's coordinator: the
  full suite now reports 0 warnings (2,065 cases), and the transcript suite's
  431 fell to 0. The 28 SDK-mismatch failures were unchanged by the fix, so
  they are not explained by the missing environment.
- **F** The same bundle reports two different totals: top level 2,001 passed /
  33 failed / 19 skipped (`totalTestCount` 2,053), but its
  `devicesAndConfigurations` entry for the one device says 2,923 passed / 36
  failed / 19 skipped. Resolved: they count different units. The top level
  counts test **cases**; the device entry counts test **runs**, where a
  parameterized case runs once per argument. The tree has 73 parameterized
  cases with 998 argument runs, and 2,053 + 998 - 73 = 2,978 = 2,923 + 36 + 19.
  The one case that moves between passed and failed is
  `SessionSidebarDragTests.theLastRowOfAScrolledListDragsLikeTheOthers(short:)`,
  whose two argument runs are one passed and one failed. So a bare "passed N"
  is ambiguous, not inconsistent; a run log should say cases or runs. The
  run log's "Using the first of multiple matching destinations" warning is a
  separate observation: `platform=macOS` matches six variants on this Mac
  (arm64/x86_64, Mac Catalyst, DriverKit, Designed for iPad/iPhone), and
  xcodebuild takes the first. It does not duplicate test runs; adding
  `arch=arm64` narrows it to four (plain, Catalyst, DriverKit, Designed for
  iPad/iPhone), and only `id=` or a `variant` removes the warning.
- **F** Xcode 27.3 is the only Xcode installed here, so a local run cannot
  verify CI's configuration at all. Decision (2026-12-25): no second Xcode
  will be installed locally, so the SDK-mismatch attribution stays a
  hypothesis settled only by CI, and local runs stay on 27.3. Later that day
  the pin was moved to 27.3 so CI tests what ships.
- **F** A probe (a temporary test, since deleted) shows what Xcode 27 builds
  for a selectable Markdown paragraph: `NSHostingView > SwiftUI.AppKitTextInteractionView`
  (`NSCoreInteractionView<NSTextInteraction, AppKitTextInteractionRepresentable>`),
  an `AXStaticText` with the whole string as its value, no subviews, no
  `NSTextInputClient`, no field editor. There is **no `NSTextField`** in the
  hierarchy.
- **F** `TextLinkHover` (Sources/Kit/Support/TextLinkHover.swift:188, 221-224,
  246, 392, 430, 446, 462) finds the `NSTextField` under the pointer and uses
  its layout manager for link rectangles, menus, tooltips and selection items.
  So under Xcode 27 the app's link hover, link menus, comment marks and find
  lose their text view too, not only the tests. This is a product break with
  the newer SwiftUI text, not just a test-expectation mismatch.
- **H** The fix is a migration: render the Markdown body's text in an
  app-owned AppKit text view (so layout, links and selection are ours and
  stable across SDKs). Adapting `TextLinkHover` to `AppKitTextInteractionView`
  is not feasible from what the probe shows, since it exposes no text storage
  or glyph geometry.

### 2b. Test concurrency and timing

- **F** 33 failures in the 2,053-case macOS run, spread over 10 suites:
  TextLinkMenu 17, TextCommentReveal 4, FileLineLink 3, TranscriptHover 3,
  FileFind 1, KitScroller 1, FileEditor 1, InteractiveTerminal 1,
  SessionSidebarDrag 1, AppUpdateSheet 1. A later run on the integrated
  editor fix is recorded in the release evidence as 2,011 passed / 35 failed /
  19 skipped plus 40 WebKit passes (totals recorded in the release evidence,
  not re-read by me from `/tmp/kit-editor-scroll-merge.5y6lYo`).
- **F** A capped run after Option 1 (`KIT_TEST_WORKERS=4`, `test.sh`, 2,065
  cases, Xcode 27.3, isolated homes) gave the same count: 2,013 passed / 33
  failed / 19 skipped in 178 s (the earlier run was 158 s), plus 40/40 WebKit
  in 36 s. The 28 SDK-mismatch failures were the same suites, but the rest
  rotated: KitScroller and FileEditor passed, while
  InlineAnnotationEditor, TileTabStripPresentation and DiagramAnnotation
  failed instead. So the worker cap has not reduced failures in its first
  measurement, and the non-SDK failures are not a stable set to chase one by
  one. Evidence: `/tmp/kit-audit-full/results`.
- **F** Bundle insights: 57 % of failures are "Expectation failed: field"
  (20 runs of 19 tests); 12 % are the 60-second `eventually` timeout
  (5 runs of 4 tests).
- **F** Six of the failures outside the SDK-mismatch group were rerun individually on the same
  source (1168a5bc) and toolchain and **all passed**: TaskLogFollower (2),
  InteractiveTerminal foreground PTY, SessionSidebarDrag (both parameter
  cases), AppUpdateSheet Done, StreamingConformance stream drain
  (`/tmp/kit-mac036-triage.mN5ccz/findings.md`).
- **F** KitScroller was rerun afterwards on the same source and toolchain, as a
  suite (`KitTests/KitScrollerTests`, 12 tests, heavy slot, isolated homes),
  in parallel and serialized: both runs failed. `commentMarksStayOutOfTheGutter(dark:)`
  and `theKnobWidensUnderThePointer(dark:)` failed for both `dark` values at
  the 60-second `eventually` timeout; the other 10 passed. Yet the knob test
  had passed in the earlier broad bundle (1m 7s for two cases) with the same
  file, so these sat at the limit rather than being fixed failures.
- **F** Both waits were then rewritten and the suite rerun (12 tests, 2.2 s):
  `theKnobWidensUnderThePointer` **passes** in 2.2 s. Its wait depended on a
  0.12-second `NSAnimationContext` animation that the test host may never
  service; `KitScroller` now has an `animatesWidening` seam (next to the
  existing `increasesContrast` injection) that tests turn off, so the resting
  and widened states are asserted directly.
- **F** `commentMarksStayOutOfTheGutter` then failed in 1.8 s with a
  measurement instead of a timeout: the accent wash reached x 660 while the
  reading column ended at x 668, and the test expected the wash at x 664 (the
  column end less 4). The wash is applied to the commented words' text range,
  and that code has not changed since it was written, so the test's premise
  ("the accent wash is drawn on the rows, to the column's end") disagreed with
  the implementation. The user chose to keep the words-based wash, so the test
  now asserts that the wash is drawn and that its rightmost extent stays
  inside the reading column, keeping the gutter check.
- **F** With both rewrites, `KitTests/KitScrollerTests` **passes**: 12 tests in
  24.8 s. The two rewritten tests take about 22 s each, mostly the transcript
  setup and one full-window snapshot scan, not the removed waits; the suite
  was 81 s when they timed out. Evidence: `/tmp/kit-audit-kitscroller/results`.
- **F** A first attempt with `-only-testing:…/commentMarksStayOutOfTheGutter`
  selected **0 tests** and xcodebuild still printed "TEST EXECUTE SUCCEEDED".
  Only the zero-selection guard caught it: a parameterized test needs a suite
  selector or its argument syntax.
- **H** These are starvation under parallel app-hosted execution, not product
  defects. Supporting: identical 55 s and 82 s durations across unrelated
  failures in the bundle; passing when alone; `eventually`'s own comment about
  a busy main actor. Not proven: no CPU or scheduling measurement was taken.
- **F** The suite contains 236 `Task.sleep`/`Thread.sleep`/`usleep` sites and a
  60-second wait; `TestTiming.swift` already provides a deterministic
  `ManualSleeper`, but most tests do not use it.
- **F** WebKit suites fail when run beside the rest and pass when serialized;
  the script already implements that, and the WebKit pass was 40/40 in 32 s.
- **F** iOS unit run: 435/436 passed; `FileFindTests.aLargeFileCountsToTheLimitQuickly`
  took 3,496 ms against a 2,000 ms limit, then passed 8/8 (0.263 s) focused.
  The iOS README documents this test as load-sensitive.

### 2c. SwiftUI accessibility and UI automation

- **F** iOS `FilesUITests` cannot find the Open File menu identifier while the
  label is visible; the same failure reproduces on a pre-candidate baseline
  (4192f80), so it is not caused by the candidate. A worker's test-only
  selector fix got the menu flow passing, but the full test then failed
  reopening a chip while the keyboard covered it (computed hit point -1, -1).
- **F** `ShellUITests` uninterrupted typing produced `cho hidden-from-agente`
  instead of `echo hidden-from-agent` ("ho" lost) at 49 s; the same happened at
  the feature's introduction commit. The user reports the flow working on a
  physical iPhone. **H** simulator keyboard/rotation timing, not product logic.
- **F** `DockDetailUITests` failed on the candidate twice while passing on the
  baseline once; the snapshot shows the interaction dock collapsed while the
  request was still waiting. **H** either a real transition regression or UI
  timing; not resolved, and it is the only differential failure in the iOS UI
  evidence.
- **F** Many waits are `waitForExistence(timeout:)` with 5–30 s values (368
  sleep/wait/waiter sites across `KitUITests`), on a booted simulator that is
  shared with other sessions.

### 2d. Missing isolation

- **F** `KIT_HOME` isolates server state, not `UserDefaults` or window
  restoration. The release evidence records that an exact signed-app launch
  with the same bundle ID was therefore **not performed**, and settings,
  drafts, restoration, and upgrade/recovery gates were not run.
- **F** Five simulators were booted at once on this Mac, and a simulator keeps
  its app group after uninstall (documented, and `test_pairing.sh` works around
  it).
- **F** iOS UI scripts share one derived-data directory per app and one
  simulator; each flow starts a real server and fixture model, and the retained
  logs show cleanup failures (a fixture directory already existing) and a
  wrapper exiting 0 while inner flows returned 65.

### 2e. Product regressions and pre-existing defects

- **F** `FileEditorTests.changedContentPreservesRenderedSelectionAndScroll`
  fails with a 2-point scroll delta on both the candidate and the previous Mac
  0.35 baseline (12 pass / 1 fail), so it is pre-existing, not a regression. It
  also failed again in a later 3-suite geometry run (15/16). It was waived for
  Mac 0.36.0 only by explicit user decision, never passed.
- **F** The SwiftUI environment warnings were product defects (an
  `Environment` value read outside a view), fixed in b9e1bfad; they caused no
  test failure but hid that rows never saw the session link or tool context.
- **H** Whether any of the 28 SDK-mismatch-symptom failures (the group the macOS
  README attributes to Xcode 27's test host) hides a real product bug is
  unknown. The README's toolchain explanation is strong for the mechanism but
  is not per-test proof.

### 2f. Unknown

- Dock detail differential (candidate fail, baseline pass).
- Adjacent, not Apple: the CLI's `Ard test --race` had 15 failures / 18 race
  warnings in the 0.80.0 evidence, partially reproduced at the v0.79.0
  baseline. It is part of the same release cost but out of scope here.

Nothing in the evidence was dropped from this list; every retained failure is
above with its disposition.

## 3. Plan

Three options, ordered by cost and risk. They compose: 1 and 2 are the
stabilization, 3 is the cost work.

### Option 1 — Make the signal trustworthy (1 week, low risk) [recommended first]

Goal: every run states the toolchain, the machine state and the exact counts,
so a red run means something.

1. **One toolchain source of truth.** Add `.xcode-version` (27.3 since
   2026-12-25; 26.6 when this was written) used
   by `macos.yml` (`DEVELOPER_DIR` derived from it) and by a new
   `apps/macos/script/check_toolchain.sh` that `test.sh` calls: it prints the
   active Xcode and warns (not fails) when it differs from the pinned one. Update
   the macOS README's "Xcode 26 or newer" to the pinned version and say plainly
   that Xcode 27 results are not CI-comparable until the SwiftUI test-host
   mismatch is resolved.
2. **An evidence header.** `test.sh` (and an iOS flow wrapper) write, before
   running: `git rev-parse HEAD`, `swift --version`, `xcodebuild -version`,
   `sysctl vm.loadavg vm.swapusage hw.memsize`, `memory_pressure` summary,
   `xcrun simctl list devices booted`, and the destination. The 0.80.0 evidence
   shows how expensive it is to interpret a run that lacks this.
3. **Fix iOS harness exit aggregation.** The release logs show outer exit 0
   with inner `RESULT … 65`. Add `apps/ios/script/lib/flow.sh` with a `trap`
   that always stops the fixture and server and that exits non-zero if any
   inner xcodebuild failed. Keep screenshots in the result bundle.
4. **Bound parallelism instead of hoping.** In `test.sh`, pass
   `-maximum-parallel-testing-workers` (start at 4 on an 18 GiB Mac; CI can
   differ) and keep the WebKit pass serialized. Tradeoff: longer wall time,
   fewer starvation failures. The first capped measurement did not show the
   intended benefit: 33 failures and 178 s against 33 and 158 s. Keep it only
   as a variable to test over several runs, not as a fix.
5. **Simulator hygiene before UI flows.** The wrapper refuses when more than one
   simulator is booted (or shuts down the ones it did not boot itself), and
   records the runtime and UDID in the evidence header. Five booted simulators
   were live during this audit.

Early win: after this, "inconsistent" becomes measurable. Cost: a worker cap
slows the ordinary pass; installing a second Xcode costs disk (I did not
measure how much).

### Option 2 — Split the suite by what it actually needs (2–3 weeks, medium risk)

Goal: stop paying the app-hosted, main-actor, WebKit price for tests that do
not need it.

1. **Tag tests** with Swift Testing tags: `pure`, `appHosted`, `webKit`,
   `live`. `test.sh --fast` runs `pure` only; the WebKit list in the script is
   replaced by the tag plus the existing zero-selection guard.
2. **Move pure logic tests out of the app host** into `KitShared`'s test
   target, where `swift test --filter` actually works (the Mermaid tests already
   run that way). `KitShared` has 3,507 test LOC against 47,529 in the macOS
   bundle; even a partial move shortens the app-hosted pass and makes those
   tests toolchain-independent.
3. **Deterministic waits for the known-flaky set.** Convert TaskLogFollower,
   stream drain, PTY foreground, sidebar drag, AppUpdateSheet and the two
   KitScroller waits to `ManualSleeper`-style synchronization (the helper
   already exists in `TestTiming.swift`) before touching anything else. Do not
   raise `eventuallyLimit`; that hides the problem.
4. **Quarantine with a record, not a skip.** A small `KnownUnstable` list in
   the test target, each entry naming its evidence path and owner, so the
   runner can report `unstable` instead of silently passing or failing.

Tradeoffs: moving tests touches many files; some tests genuinely need the app
host (UserDefaults, window restoration) and must stay; tags must be enforced or
they rot.

### Option 3 — Cost, isolation and the iPhone loop (deeper, 3–6 weeks)

Goal: cut the multi-GB, multi-simulator, multi-worktree cost.

1. **One cache, many worktrees.** Keep per-worktree DerivedData for isolation
   but share SwiftPM checkouts explicitly (`-clonedSourcePackagesDirPath`) and
   add a prune step for finished worktrees (`poo` already inspects and cleans
   build outputs). Today 6.7 GB (macOS) + 2.0 GB (iOS) exist per checkout, plus
   5.4 GB of SwiftPM cache and 21 GB of simulators. Do not share DerivedData
   itself across worktrees: the worktree-development skill exists because
   cross-worktree contamination is real.
2. **One iPhone flow harness.** A manifest per flow (simulator UDID + runtime,
   the `kit` binary's SHA-256, the fixture model, the session title) and one
   script that boots, pairs, seeds, runs, collects, and tears down. Evidence
   bundles are 1–57 MB each, so retention policy matters too.
3. **CI for iOS units only.** At least build and run `KitTests` on a simulator
   in CI (or a scheduled rehearsal), since there is no iOS CI today. UI flows
   stay local: they need a real server, a simulator and 20+ minutes.
4. **Deterministic app isolation for launch tests.** Give tests a bundle ID of
   their own, wipe its `defaults` domain and container, and stop pretending
   `KIT_HOME` isolates preferences or restoration. That closes the "exact signed
   app launch not performed" gap honestly.
5. **Memory guardrail.** Propose counting swap (or refusing above a swap
   threshold) in the heavy-slot config, since it currently admits jobs while
   10 GB of swap is in use. That is a shared-infrastructure change and needs
   the slot's owner.

Tradeoffs: shared caches can cross-contaminate; iOS CI adds runner minutes;
the harness is real code to maintain.

### Recommended sequence

1. Option 1 now: toolchain parity, evidence header, harness exit codes,
   worker cap, simulator hygiene. Cheap, no product changes, immediately
   reduces ambiguous red runs.
2. Option 2's items 1 and 3 next, because they attack the failures that
   reproduced when focused but fail in the suite.
3. Option 3 only after 1 and 2, and after the heavy slot's owner agrees on the
   memory policy.

### What to measure to prove it worked

- Same source, same toolchain, three consecutive full macOS runs: failure
  count, wall time, swap high-water mark, and how many failures reproduce
  focused. Today that number is 33 broad in both the capped and uncapped
  runs, of which 6 passed focused, 2 KitScroller tests failed focused (both
  since fixed), and the rest were not rerun.
- iOS: per-flow pass rate over three runs on one recorded simulator/runtime,
  with the differential (candidate vs baseline) tracked for dock detail only.
- Cost: disk per worktree before/after, and heavy-slot wait time per job.

## 4. Open items this audit did not resolve

- Which of the two focused KitScroller failures is a product defect and
  which is Xcode 27 drawing: needs a run under the pinned Xcode, which was
  declined, so this stays open unless CI answers it.
- Whether the dock-detail differential is a regression.
- Peak memory and CPU of a build were not measured; the release session was
  holding the heavy slot during the audit and I did not run anything heavy.
- The exact signed-app launch remains unperformed, because `KIT_HOME` cannot
  isolate `UserDefaults` and window restoration.

## 5. Option 1 implementation status

The user approved Option 1 on 2026-12-25. What this worktree now has:

- `.xcode-version` (27.3 since 2026-12-25, 26.6 before) and `apps/macos/script/check_toolchain.sh`: prints
  the active Xcode and warns on a mismatch; `--require` makes it fail (CI).
  Verified locally: with 26.6 pinned, Xcode 27.3 warned and exited 0 and
  `--require` exited 1; with 27.3 pinned, both pass.
- `run_evidence_header` in `scripts/run-evidence.sh` (POSIX sh):
  source, Xcode, Swift, load, memory and swap, pressure, booted simulators.
  Used by `apps/macos/script/test.sh` (which also caps test workers with
  `KIT_TEST_WORKERS`, default 4) and by the iOS flow helper.
- `apps/ios/script/lib/flow.sh`: home guard, simulator resolution with a
  multiple-booted-simulator warning, tracked-process cleanup on exit, and
  `flow_run`/`flow_finish`, which aggregate inner `xcodebuild` exits into
  `RESULT <label> <code>` lines. `test_pairing.sh` and `test_shell.sh` use it.
  Verified with a stub flow: two passing flows and one failing flow exit 1,
  the default home is refused, and an unset `KIT_HOME` fails.
- `.github/workflows/macos.yml` runs `check_toolchain.sh --require` in the
  macOS test job.

Not done: actionlint is not installed here, so the workflow edit is only
eyeballed (two lines, matching the neighbouring step indentation); the full
suite was not run, so the worker cap and the iOS helper are not yet exercised
against a real xcodebuild run.

A focused KitScroller suite run was done under the heavy slot after the audit
(12 tests): `commentMarksStayOutOfTheGutter(dark:)` and
`theKnobWidensUnderThePointer(dark:)` failed at the 60-second wait, in a
parallel run and again serialized, while the same knob test had passed in the
earlier broad bundle. Both waits were then rewritten (an `animatesWidening`
seam for the animation, a single measured snapshot for the comment wash), and
the suite now passes 12 tests in 24.8 s. The first attempt selected zero
tests while xcodebuild reported success, which is the strongest argument in
this audit for keeping a zero-selection guard in every script that uses
`-only-testing`. The final validation run took 18m32s of wall time for a
one-file test change (3 Swift files compiled, suite 25 s); I did not
attribute the rest, and it is itself an example of the cost complaint.

## 6. Backlog: Markdown and text rendering opportunities

The migration to an app-owned text view is kept because it fixes the link
interaction failures, but it costs suite time (131 s to 216 s). The user wants
further optimization of how the Apple apps handle and render Markdown. Known
opportunities, none measured yet:

- **One text field per block, not per inline run.** `MarkdownInline` is used
  for every inline element; a single AppKit text view per block would cut the
  number of views (and field editors) many times over.
- **Pool and reuse fields** across rows that scroll, as the transcript already
  reuses `NSTableCellView`s.
- **Cache the converted `NSAttributedString`** and the measured height by
  (width, text identity), invalidating on width or content change; the
  paragraph style should be shared per (lineSpacing, alignment).
- **Selectable only where needed**: `isSelectable` enables a field editor per
  view; plain prose could stay non-selectable until a click asks for it.
- **Drop `.textSelection(.enabled)` from the container** once every text site
  is ours, so no `AppKitTextInteractionView` is built at all.
- **Measure before and after** with `apps/macos/perf` (Time Profiler under the
  heavy slot) and the suite's wall time, not by impression.

## 7. Review: the remaining timing failures

All ten remaining broad-run failures share one smell: they poll for a state
that the app changes asynchronously, with `eventually` (10 ms polls, 60 s
limit, on the main actor), while the rest of the app-hosted suite saturates
that actor. Six of them passed when run alone on the same source.

| Test | Observed | Proposal |
|---|---|---|
| `OfflineSessionTests` (7 cases) | 8/8 pass alone in 6 s; broad run times out. The file has 20 `eventually` and uses a fast retry schedule (20/40 ms). | **Fix structurally:** run it in a serialized "timing" pass like the WebKit pass (a second `-only-testing` list with `-parallel-testing-enabled NO` in `test.sh`). **Then simplify:** wait on the connection's status transition through an AsyncStream or the async call under test instead of polling. Keep the coverage; it tests real offline/read-only behavior. |
| `NativeTranscriptTests.reasoningFoldsIntoToolGroupsWhileTheReplyStays(live:)` | File has 22 `eventually` and 13 sleeps; the parameter named `live` only means "the turn is still running". | **Simplify:** rename `live` to `running`; keep the height waits, replace the colour-band assertions with row-height/structure assertions where the state is available. |
| `ProgressiveToolGroupTests.reasoningFoldsWithItsBatchAndReturnsMutedInOrder(dark:)` | Fixed `Task.sleep(50 ms)` before layout, then pixel bands. | **Fix:** wait for the laid-out height (`eventually` on `fittingSize`) instead of sleeping, and assert the drawer state plus height rather than colours where possible. |
| `SessionSidebarDragTests.theLastRowOfAScrolledListDragsLikeTheOthers(short:)` | Synthetic mouse events are coalesced under load: at 30 ms the first drag was lost, at 100 ms the second landed somewhere no single move explains, and a 60 s wait never helped. | **Remove the ordering assertions.** `SessionSidebarDragLogicTests` now covers hit testing, drop resolution and reordering deterministically. If a smoke test of the gesture is wanted, keep one case and assert only that some reorder happened. |

Policy for new tests, from this review:

- A sleep may pace synthetic events; it may not gate an assertion. Wait on
  the state instead.
- Assert state (row heights, model values, drawer state) before pixels; a
  pixel assertion needs a comment saying why no state is observable.
- A suite that depends on the main actor being free belongs in the timing
  pass, not in the general pool.
