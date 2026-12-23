# Transcript performance harness

Tools for measuring how the Kit for Mac transcript scrolls. None of this ships
or runs in the test suite by default. It uses only isolated Kit homes:
never point it at `~/.kit` (see `.agents/skills/worktree-development`). The
perf bundles are bound to the `perf` channel, so they use the home in their
`Info.plist` (`~/.local/state/kit/perf/home`) or `KIT_DEV_HOME`, never
`KIT_HOME`.

Record the load average (`sysctl vm.loadavg`) with every number; other builds
on the Mac move results by several percent.

## Headless scroll bench (no screen)

`Tests/KitTests/TranscriptScrollBench.swift` builds a synthetic 80-message
transcript in an off-screen 1200×900 window and scrolls it up and down five
times in 300 pt steps. It runs only with `KIT_PERF_BENCH` set.

- `perf/benchrun.sh LABEL`: Release build with testability, then two runs.
  Compare `BENCH total(passes 2-4)` between builds; passes 0–1 warm caches.
- `perf/profbench.sh`: one run with Time Profiler attached. It writes
  `perf/.out/bench.trace` and `perf/.out/bench.passes.json`, then:
  - `perf/steady.py TRACE PID PASSES [NEEDLE]`: inclusive main-thread time per
    frame in the steady passes, optionally only under `NEEDLE`.
  - `perf/buckets.py TRACE PID PASSES`: the same time by cause.
  - `perf/callers.py TRACE PID NEEDLE`: the commonest call paths into a frame.

## Arrival replay (windowless)

`Tests/KitTests/TranscriptArrivalBench.swift` measures short, long, and mixed
Markdown with the production event projection, detached native table, and
Markdown view. It separates buffered deltas, completion, row append, history
loading/prepend, cache misses/hits, and an isolated warm-cache fitting pass.
The table timings do not include row materialization in a live viewport. The
fitting pass does not wait for async work such as syntax highlighting. Neither
measures display, scrolling, network, or end-to-end frame latency.

From `apps/macos`, use the Mac heavy slot for the Release test run:

```sh
out="$PWD/perf/.out/arrival"
mkdir -p "$out/home" "$out/dev-home"
export KIT_HOME="$out/home" KIT_DEV_HOME="$out/dev-home"
export TEST_RUNNER_KIT_HOME="$KIT_HOME" TEST_RUNNER_KIT_DEV_HOME="$KIT_DEV_HOME"
export TEST_RUNNER_KIT_PERF_ARRIVAL=1
sysctl vm.loadavg
/Users/akonwi/.local/share/kit-heavy-slot/bin/kit-heavy-slot -- xcodebuild \
  -scheme Kit -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$out/xcode" -configuration Release ENABLE_TESTABILITY=YES \
  -skipPackagePluginValidation -parallel-testing-enabled NO \
  -only-testing:KitTests/TranscriptArrivalBench test
```

Compare `ARRIVAL` lines across runs on the same toolchain. Keep the same
fixture code in the baseline and candidate. Use `test-without-building` for
repeats with the same binary.

## Streaming engine bench (windowless)

`Tests/KitTests/StreamingBench.swift` feeds short, long, table-heavy and huge
Markdown through `MarkdownStream` in 40-character deliveries and times each
reveal against reparsing the whole visible prefix, the shape the provisional
renderer had before. It runs only with `KIT_PERF_STREAM=1`:

```sh
export TEST_RUNNER_KIT_PERF_STREAM=1
kit-heavy-slot -- xcodebuild -scheme Kit -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$PWD/perf/.out/arrival/xcode" -configuration Release \
  ENABLE_TESTABILITY=YES -skipPackagePluginValidation -parallel-testing-enabled NO \
  -only-testing:KitTests/StreamingBench test
```

Compare `STREAM` lines: `total`, `median`, `p95` and `max` are the reveal
cost, and `naiveTotal` the same beats reparsing everything. A 120 ms beat
budget is what matters. It measures no rendering, scrolling or display.

## Live app (needs the screen; ask before running)

- `perf/seed/main.go`: seeds and serves a session on a protocol-matched
  isolated home, with a fake model; it refuses `~/.kit`, symlinks included.
  Build it from the same tree as the app, and run it with
  `-home ~/.local/state/kit/perf/home -turns N -state perf/.out/windows.json -serve`.
  The session's files go in the home's `perf-workspace`; `-state` writes the
  window state that opens the seeded session. Stop it with Ctrl-C.
- `perf/buildvariant.sh LABEL`: builds the perf-channel Release app into
  `perf/bundles/KitPerf-LABEL.app`, with its dSYM.
- `perf/bench.py --state perf/.out/windows.json`: launches a bundle on its
  own home, restores the seeded session's window, and scrolls it with
  `scrolldrive.swift` while Time Profiler records, then summarises the trace
  with `perf/analyze.py`. `--mode ax` (the default) scrolls through
  accessibility; `--mode wheel` sends wheel events and moves the pointer.
- `framewatch.swift` reads frame rates from the window server; they are not
  valid (an idle Finder reads ~30 fps), so use traces instead.
- `winctl.swift`, `winshot.swift`: place and capture the app's window.
- Launch by hand with `open -n --env KIT_DEV_HOME=<perf home> <bundle>`, and
  check the process's environment with `ps -E`.

## Accessibility probe (no screen)

`perf/ax/ProseAXProbe.swift.txt` is a test that holds rendered Markdown in an
off-screen window. Copy it into `Tests/KitTests/` as a `.swift` file to run
it with `KIT_AX_PROBE=SECONDS`. While it runs, `perf/ax/axprose.swift` (built
with `swiftc`) dumps what an accessibility client such as VoiceOver reads:
roles, attributes, text-range runs, links and rotors. Compare a change's dump
with `perf/ax/prose-baseline-light.txt`, SwiftUI's selectable `Text`.
`prose-swiftui-selectable-vs-plain.txt` shows what `Text` loses without
`.textSelection(.enabled)`.

## Text micro-benchmarks

`perf/micro/` times NSString measurement for prose and code in the system
font and JetBrains Mono, with and without contextual alternates
(`swift micro/shapebench.swift FONTS_DIR`).
