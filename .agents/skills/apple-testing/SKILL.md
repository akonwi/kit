---
name: apple-testing
description: >-
  Design, write, and refactor unit tests and XCUITests for Kit's Apple apps (apps/apple/KitShared, apps/ios, apps/macos). Use when adding or updating Swift Testing suites or XCUITest flows, designing test seams or stub services, replacing live-server or pairing prerequisites, tightening brittle UI assertions, or fixing accessibility queries in Apple tests — even if the user only says "add a test for this view", "clean up the UI tests", or "stop needing a server for tests". Not for triaging existing failures (use test-triage) or manual exploratory QA (use user-testing).
---

# Apple Testing

Test app logic at the narrowest boundary that proves the behavior, inject
services instead of stubbing HTTP, and assert user-visible outcomes rather than
transient copy.

## Where each test belongs

Pick the lowest layer that exercises the behavior under test:

1. **`apps/apple/KitShared` (`swift test`)** — shared protocol projection,
   formatters, state machines (`SessionOperations`, `DiffState`,
   `ScratchpadState`, `InteractionFlow`), and anything shared by macOS and iOS.
2. **App unit tests (`KitTests` / macOS `xcodebuild`)** — app-specific stores
   and models (`ServerStore`, `SessionsStore`, `SessionActions`,
   `SessionComposer`, `SessionFeed`, `SubagentFocus`) driven by narrow protocol
   fakes.
3. **App UI tests (`KitUITests` against `StubServer`)** — SwiftUI layout,
   gestures, navigation, focus, scrolling, sheets, menus, and multi-screen
   flows. Ordinary UI logic tests must **not** require pairing, `KIT_HOME`, a
   live Kit server, or a model.
4. **Live-server smoke & pairing flows (`PairingUITests`, `script/test_*.sh`)**
   — keep real pairing in `PairingUITests` and selected end-to-end smoke checks
   via live-server env vars; do not couple ordinary UI flows to them.

## Service injection and `StubServer` (iOS)

- **Inject at the service boundary, not the network.** Stores and child views
  should depend on the narrowest `KitClient` protocol they call (`any
  ScratchpadClient`, `any DiffClient & AnnotationClient`, `any
  FileDownloadClient & AnnotationClient`). Concrete `ServerClient` enters
  through one iOS-only protocol (`SessionService` in
  `apps/ios/Kit/Servers/SessionService.swift`) returned by
  `SessionsNetwork.client(for:)`. Do not add test-only cases to shared
  `ServerConnector` in `KitShared`.
- **Reuse one in-memory `StubServer` (`apps/ios/Kit/UITesting/`).** Add
  capabilities once to `actor StubServer` + `StubClient` and express each UI
  flow as a declarative entry in `UITestScenarios`, launched via
  `XCUIApplication.withScenario("<name>")` (`KIT_UITEST_SCENARIO`).
- **Keep test wiring strictly `#if DEBUG`.** Never let stub code leak into
  Release; verify with `xcodebuild -configuration Release build`.
- **Isolate all persistence.** `AppEnvironment` uses a temp `servers.json`,
  in-memory `StubDeviceTokens`, and scenario-scoped `UserDefaults` (clearing
  drafts unless `KIT_KEEP_DRAFTS=1`) so UI tests never touch App Group files,
  Keychain, or production drafts.

## Assertion hygiene

- **Assert outcomes and state transitions, not transient copy.** Do not assert
  incidental wording such as alert titles (`"Delete session?"` vs `"Delete this
  session"`), helper subtitles, or non-contract prose in XCUITests. They break
  whenever UI copy is tightened without catching real bugs.
  - Bad: `XCTAssertTrue(app.staticTexts["Delete this session"].exists)`
  - Good: confirm the alert's destructive action exists
    (`app.alerts.firstMatch.buttons["Delete session"]`), tap it, and assert the
    app returned to Sessions and the deleted session row is gone.
- **Test exact copy only where wording is the contract** — in unit tests beside
  the formatter or model that defines it (or an ADR-mandated warning string).
- **Prefer semantic and behavioral checks** in UI tests: element existence and
  hittability, selection state, ordering, wrapping/geometry, navigation stack
  transitions, and domain data supplied by the scenario.

## Accessibility queries

- **Never write fallback queries in tests.** Patterns like
  `app.buttons["id"].exists ? app.buttons["id"] : app.buttons["Label"]` are a
  smell: they hide dead `.accessibilityIdentifier` modifiers and mask real
  accessibility regressions. Pick one authoritative query per control; if a
  control is hard to target, fix the view's accessibility instead.
- **Do not attach `.accessibilityIdentifier` to SwiftUI `Menu` items.** On iOS
  26/27, UIKit's `UIMenu`/`UIAction` bridge silently drops
  `accessibilityIdentifier` on `Button`s inside a `Menu` (and can drop it on
  toolbar `Menu` controls in multi-item toolbars). Give menu items clear
  accessible titles/labels and query them directly by label (e.g.
  `app.buttons["Open File…"]`, `app.buttons["Scratchpad"]`,
  `app.buttons["Changes options"]`).
- **Use `.accessibilityIdentifier` on controls that reliably expose it**:
  custom rows, composer controls, docks, chips, editors, sheets, and standalone
  buttons whose visible label changes dynamically.

## Determinism and Gotchas

- **Avoid `sleep(...)` as synchronization.** Use `waitForExistence(timeout:)` or
  `XCTNSPredicateExpectation` on an observable UI change (e.g., waiting for
  transcript prose or a button label transition).
- **Watch out for stale "idle" states.** After tapping Send or an action, an
  idle element (`dictate` mic, absent dock) may still be left over from *before*
  the tap. Wait for the busy state (`Stop`, `interaction-dock`) before waiting
  for idle again.
- **Accessibility frames ignore `.offset` and `.scaleEffect`.** Verify visual
  movement (panning/zooming an image) with screenshot comparison, not
  `element.frame`.
- **`StubServer` must satisfy client-side wire invariants.** The real client
  models validate responses strictly even against stubs:
  - `watch`, `watchVCS`, and `watchSessionDeletions` must stay suspended until
    task cancellation; returning immediately causes `SessionFeed` reconnect
    loops.
  - `InteractionFlow` rejects request IDs without the `"interaction_"` prefix.
  - `BashExecution` rejects IDs without `"bash_"` and enforces status/field
    combinations (`running` has nil `completedAt`/`output`; `aborted` requires
    a non-empty `errorMessage`).
  - `FileDownloadTarget` / `FileAnnotation` require `"workspace_"` and
    `"file_"` tokens with 43 base64url characters after the prefix.
  - `SessionOperations.reconcile` ignores `session.followUps == nil`; clear a
    follow-up queue with `FollowUpState(WireFollowUpQueue(count: 0, ...))`, and
    include accepted turn IDs in `observedTurns` so drafts clear cleanly.
  - `ScratchpadState` enters `.conflict` only on
    `ScratchpadFailure.conflict(latestRecord)`, not generic HTTP errors.
- **Simulator and CI load flakes.** When running full `KitTests` in parallel,
  timing/scroll tests (`FileFindTests/aLargeFileCountsToTheLimitQuickly`,
  `StreamingScrollTests`, `DictationTests`) can fail under machine load. Rerun
  them isolated with `-only-testing:KitTests/<Suite> test-without-building`
  before treating them as regressions. For macOS Xcode suites, run serially
  when parallel clones contend on shared state.

## Validation commands

```sh
# Shared package (macOS + iOS)
swift test --package-path apps/apple/KitShared

# iOS unit tests
cd apps/ios && xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath .build/xcode -skipPackagePluginValidation \
  -only-testing:KitTests test

# iOS non-pairing UI tests (no KIT_HOME, no server)
cd apps/ios && xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath .build/xcode -skipPackagePluginValidation \
  -only-testing:KitUITests -skip-testing:KitUITests/PairingUITests test

# Release build check (verifies #if DEBUG isolation)
cd apps/ios && xcodebuild -project Kit.xcodeproj -scheme Kit \
  -configuration Release \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath .build/xcode-release -skipPackagePluginValidation build
```
