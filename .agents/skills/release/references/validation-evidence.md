# Matching validation evidence

Read with [Validation evidence](../SKILL.md#validation-evidence) in the
release skill. It covers when evidence counts, what is never a pass, and the
checks every release runs anyway.

## Records

One line per check, carried into the release report:

```
<check> | <tested SHA> | pass | <run URL, or local + host> | <toolchain>
go test -race ./... | 1a2b3c4d… | pass | https://github.com/akonwi/kit/actions/runs/N (ubuntu-24.04, macos-latest) | Go from go.mod
xcodebuild test (apps/macos) | 1a2b3c4d… | pass | local, operator Mac | <xcodebuild -version>, <sw_vers -productVersion>
```

## Inputs per check

A change to any listed path, or a different toolchain, reruns the check.

| Check | Inputs |
|---|---|
| Go (gofmt, build, vet, test, `-race`) | the tree outside `apps/` (less the paths no check reads, below), plus `apps/macos/perf/`; `go version`, Bun 1.3.14 |
| `apps/cli` (Ard and bridges) | `apps/cli/` plus the Go inputs; `ard version` equal to `.github/actions/setup-ard` |
| actionlint | `.github/` |
| Mac tests and scripts (step 3) | `apps/macos/`, `apps/apple/`, `api/`, `internal/version/`, `internal/serverbundle/`, `internal/apphome/`, `apps/cli/command_line.ard`, `apps/cli/command_line/`, `assets/kit/`, `testdata/mermaid/`, `testdata/server-feed/`, `website/server.json`; `xcodebuild -version`, `sw_vers` |
| iPhone unit tests | `apps/ios/`, `apps/apple/`, `api/`; Xcode, simulator runtime and device |
| iPhone UI scripts | the unit-test inputs plus the Go and `apps/cli` inputs, since they run against a server built from the source |

No check reads `docs/releases/`, `docs/adrs/`, `.agents/skills/`, or
`website/` other than `website/server.json`, which `ard test
test/server_feed_test.ard` in `apps/cli` and `test_server_feed.sh` read.

## Walkthrough (hypothetical)

**Notes-only promotion.** `v0.80.0-rc.1` was validated at C, and the stable
notes are at N:

```
$ git diff --name-only C N
docs/releases/v0.80.0.md     # read by no check
website/server.json          # the feed commit offering the candidate
```

Reuse C's Go, `apps/cli` and actionlint evidence. Rerun `ard test
test/server_feed_test.ard` in `apps/cli` and its `--race` run, and
`test_server_feed.sh` for a Mac release at N. `KIT_RELEASE` already reads `0.80.0`. Then run everything
the skill lists as not reusable, for `v0.80.0`.

**Shared change.** Kit for Mac `0.9.0` adds a `fix(apple): …` in
`apps/apple/KitShared` after `0.9.0-beta.1`. The beta's Go and `apps/cli`
evidence still holds; the Mac step 3 checks, the iPhone unit tests and the UI
scripts for the flows it touches rerun. With a change to `api/` or
`internal/version/` as well, everything reruns, after a protocol review.
