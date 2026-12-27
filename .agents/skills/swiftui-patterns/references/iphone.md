# iPhone (apps/ios)

Read this before changing views, gestures, scrolling or UI tests in the
iPhone app. The rest of the swiftui-patterns skill is about desktop scenes;
here the app is portrait-only and touch-first. These are the iPhone app's own lessons, each from a real bug.

## Gestures

- **Two gestures added with `.gesture` on one view run one after the
  other: the second waits for the first to fail.** A `MagnifyGesture`
  fails only when the fingers lift, so a `DragGesture` added after it
  gets nothing during a one-finger drag, then everything at once at the
  end: a zoomed image stays put, then jumps. Add a gesture that must run
  alongside another with `.simultaneousGesture`, and use
  `including: scale > 1 ? .all : .subviews` to let a paging scroll view have
  the drag while not zoomed (`ZoomableImage` in
  `Kit/Session/TranscriptAttachments.swift`).
- A zoomable page inside a paging `ScrollView` disables the scroll while
  zoomed (`.scrollDisabled`) and resets its zoom when the pager moves on.

## Paging and scrolling

- **A `ForEach` of pages that passes each one a fresh `Binding` or closure
  redraws every page on any change to the parent**, including state the
  pages don't show. Make the page `Equatable` (comparing its inputs, with
  reference models compared by identity, `===`), apply `.equatable()`, and
  have it read changing state from a per-item `@Observable` model rather
  than from the parent's `@State`. Then moving on redraws two pages.
- **Don't change what's around a scroll view while the finger is on it.**
  Updating a title, a thumbnail strip, or a `scrollTo` animation on every
  `scrollPosition` change during a swipe stutters. Commit the new position
  when `onScrollPhaseChange` reports `.idle`; a programmatic jump (a
  thumbnail tap) commits at once.
- **Decode before the page shows, not when it appears.** A page that
  decodes a large photo in `.task` decodes it in the middle of the swipe
  that shows it. Keep the shown item and its neighbours decoded in a model
  that owns the loads (`ViewerPages`), and release the rest.
- The transcript (`TranscriptList`) follows the end while the reader is
  there, shows a reply too tall for the screen from its top, and holds
  still while the reader looks back. Tests about where a reply ends up
  must account for that: a short transcript that fits on screen never
  leaves the end.

## Concurrency

- **Cancelling a task doesn't cancel a `Task.detached` it awaits.** The
  detached work runs on, so rapid cancel-and-restart (fast swipes) piles up
  heavy work such as 64 MB decodes. Run it through an actor that does one
  at a time and checks `Task.isCancelled` when each job's turn comes
  (`ViewerDecoder`).
- Release decoded images when the screen closes, not only when an item
  leaves the kept window.

## Measuring jank

Profile before fixing. To compare variants on the simulator with numbers:

- A `CADisplayLink` probe that logs each frame gap through `os.Logger`,
  plus a UI test that performs the same gestures each run, gives hitch
  time per second of gesture and the worst frame. A gap of 25 ms or more
  at 60 Hz is a hitch.
- `log stream --predicate 'subsystem == "com.apple.SwiftUI" AND category
  == "Changed Body Properties"'` on the simulator shows which views
  redrew, and why, during the gesture.
- `xctrace` with Time Profiler confirms where main-thread time went.
- Keep the probe out of the commit, and report before-and-after numbers
  over several runs; single runs vary a lot.

## UI tests (XCUITest)

- **Default: write a unit test in `KitTests` or `KitShared`, not an XCUITest.**
  Only add an XCUITest when the behavior requires real UIKit/SwiftUI touch,
  gesture, scroll-anchoring, sheet-detent, or typing-transition mechanics; for
  new screen navigation wiring, extend `SmokeUITests` instead of adding another
  cold app launch. See the `apple-testing` skill for the full qualification
  checklist.
- **Accessibility frames don't move with `.offset` or `.scaleEffect`.**
  To check that something moved on screen, compare screenshots of the
  area, not `element.frame`.
- **After a tap, an "idle" state may still be the one from before it.**
  Wait for the busy state (Stop) before waiting for idle again.
- An empty composer's main button is the mic (identifier `dictate`); it
  becomes `composer-action` (Send or Stop) when there's text or a run.
- XCUITest can't sample mid-gesture; `press(forDuration:thenDragTo:…)`
  reports only the end. Check mid-gesture behavior with a probe instead.

How to structure, write, and isolate Apple unit and UI tests (including
`StubServer` scenarios, assertion hygiene, and SwiftUI `Menu` accessibility
gotchas) is in the `apple-testing` skill (`.agents/skills/apple-testing/SKILL.md`).
How to run the UI tests is in `apps/ios/README.md`.
