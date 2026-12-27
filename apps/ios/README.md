# Kit for iPhone

The iPhone client ([ADR 0056](../../docs/adrs/0056-build-a-native-ios-client.md)):
a SwiftUI app for iOS 26 that pairs with a Kit server and works in its
sessions. It shares `KitClient`, `KitTranscript` and the other packages in
[`apps/apple/KitShared`](../apple/KitShared) with the Mac app, and talks to
the server only through the session API.

- `Kit/`: the app, by feature (`Session/`, `Sessions/`, `Files/`,
  `Pairing/`, `Servers/`, `Dictation/`, `Settings/`, …).
- `KitShare/`: the share extension, which adds links, images and files to a
  session's draft.
- `Shared/`: code the app and the extension both use (paired servers,
  drafts, the share inbox), kept in the app group.
- `KitTests/`, `KitUITests/`: unit tests, and UI tests run by the scripts in
  `script/`.

The Debug build is **Kit Dev** (`com.akonwi.kit.dev`, app group
`group.com.akonwi.kit.dev`) and installs beside the TestFlight app; Release
is `com.akonwi.kit.ios`. Each keeps its own paired servers and drafts.

## Compatibility

The app speaks one session protocol, `SessionProtocolVersion` in
`internal/version/version.go`, and a server on another protocol refuses it.
A build from `main` after a protocol change needs a server from that same
`main`, or a CLI release that has it. So a TestFlight build from such a
`main` waits for that CLI release and ships with it (see the release
skill).

## Unit tests

From this directory, on any iOS 26 simulator:

```sh
xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath .build/xcode -skipPackagePluginValidation \
  -only-testing:KitTests test
```

Timing tests can fail on a loaded machine, among them FileFindTests'
`aLargeFileCountsToTheLimitQuickly` and DictationTests. Rerun a failing one
alone with `-only-testing:KitTests/<Suite>` and `test-without-building`
before treating it as a regression.

## UI tests

Every UI test suite except `PairingUITests` runs directly against an in-memory
`StubServer` scenario (`KIT_UITEST_SCENARIO`, Debug builds only), requiring no
pairing, no `KIT_HOME`, no live Kit server, and no model:

```sh
xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath .build/xcode -skipPackagePluginValidation \
  -only-testing:KitUITests/SessionsUITests \
  -only-testing:KitUITests/DockUITests test
```

To run the full non-pairing UI suite directly against stubs:

```sh
xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath .build/xcode -skipPackagePluginValidation \
  -only-testing:KitUITests -skip-testing:KitUITests/PairingUITests test
```

### Live-server smoke and pairing flows

Each `script/test_*.sh` still runs its flow against a real Kit server (passing
the live-server environment variables that switch the suite off its stub
scenario), says in its header what it needs, and keeps screenshots in a result
bundle under `.build/`. Use `script/test_pairing.sh` to cover real pairing and
selected scripts for end-to-end smoke checks against a live server. They all
use the server of `$KIT_HOME` and refuse `~/.kit`. A flow script sources `script/lib/flow.sh`: it guards the home,
resolves the simulator (warning when several are booted), prints the run's
evidence header, and reports each `xcodebuild` as a `RESULT <label> <code>`
line so a script that runs several flows cannot pass because only its last
one did. Every flow script sources it. To run them:

1. Build `kit` from the same commit as the app (`apps/cli/README.md`), into
   a scratch folder such as `/tmp/kit-ios/kit`. Unbound (no
   `--define channel=…`), it uses `KIT_HOME`; a channel-bound build ignores
   `KIT_HOME` and uses `KIT_DEV_HOME`. The scripts read `KIT_HOME`, so set
   both to the same server home.
2. Start its server on an empty home, in the foreground, with a stand-in
   model when the script needs one:

   ```sh
   export KIT_HOME=/tmp/kit-ios-home KIT_DEV_HOME=/tmp/kit-ios-home PATH=/tmp/kit-ios:$PATH
   python3 script/fixtures/long_reply_model.py 60932 &
   OPENAI_API_KEY=stand-in OPENAI_BASE_URL=http://127.0.0.1:60932/v1/ \
     kit server run --listen 127.0.0.1:61123 &
   ```

3. Pair the simulator with `script/test_pairing.sh [simulator-udid]`. It
   reinstalls the app and empties its app group, so the app starts unpaired.
4. Make the sessions a script names through the API
   (`POST /v1/sessions` with `name` and `cwd`, authenticated with the home's
   `run/server.token`), then run it:
   `script/test_gallery.sh "Gallery demo" [simulator-udid]`.
5. Stop the server with `kit server stop` for that home **before** deleting
   the home, and stop the stand-in model. Check that
   `launchctl list | grep com.akonwi.kit.server` lists no agent for it.

Stand-in models (`script/fixtures/*_model.py`) answer as the OpenAI
Responses API, so turns run with no real model or key; a new session's
default OpenAI model uses them:

| Fixture | Used by | What it does |
|---|---|---|
| `long_reply_model.py` | long reply, session links, gallery | One-line replies, or several screens for "long" |
| `composer_model.py` | composer | Runs a prompt's `` run `cmd` `` with bash, then replies as asked |
| `questions_model.py` | dock detail | Asks the four kinds of model question |
| `subagents_model.py` | subagents | Starts subagents |

Other fixtures make demo content: `make_files_demo.py` (a folder to browse),
`make_tables_demo.py` (CSV and TSV files for `test_tables.sh`),
`make_gallery_images.py`, `make_subagents_demo.py`, `post_figures.py`.

The essential flows before a release are pairing, shell commands, files,
gallery, sessions, composer and dock detail.

`test_shell.sh` selects all of `ShellUITests`, including both the shell
smoke flow and the uninterrupted `!echo` typing regression. To diagnose
these independently, use the script's `xcodebuild` command and environment
with one of these method selectors in place of its class selector:

```sh
-only-testing:KitUITests/ShellUITests/testShellCommandsRunFromTheComposer
-only-testing:KitUITests/ShellUITests/testUninterruptedBangCommandPreservesExactText
```

The smoke flow waits for the shell chip before typing each command; the
regression types the prefix and command without that wait and asserts the
exact resulting text. Passing only the smoke flow does not pass the full
shell gate or waive a failing or unrun regression. Both require
`TEST_RUNNER_KIT_SHELL_SESSION` to name a session on the paired isolated
server; missing configuration fails rather than skips.

### Gotchas

- **The scripts run whatever `kit` is first on `PATH`.** If the scratch
  build is missing (a failed build, a typo), `kit server pair` reaches the
  installed `kit`. Check `which kit` first.
- **Building `kit` needs the Ard version `apps/cli/ard.toml` asks for.**
  An older `ard` refuses with "this project requires Ard >= …"; get that
  release rather than building with another.
- **A simulator keeps the app group after uninstalling the app**, so paired
  servers survive a reinstall; `test_pairing.sh` empties it for you.
- **An empty draft's main button is the mic** (`dictate`), not
  `composer-action`. Right after sending, the mic from before the send is
  still there, so wait for Stop before waiting for the mic to say a turn
  ended.
- **Accessibility frames don't move with `.offset`.** To check that a
  picture moved (a zoomed pan, say), compare screenshots.
- Restore the simulator's appearance afterwards
  (`xcrun simctl ui <udid> appearance dark`) if a test changed it.

## On a phone

Install Kit Dev on a connected, paired iPhone:

```sh
xcodebuild -project Kit.xcodeproj -scheme Kit -configuration Debug \
  -destination 'id=<device-udid>' -derivedDataPath .build/device \
  -skipPackagePluginValidation -allowProvisioningUpdates build
xcrun devicectl device install app --device <device-udid> \
  .build/device/Build/Products/Debug-iphoneos/Kit.app
```

`xcrun devicectl list devices` lists phones.

## TestFlight

`script/upload_testflight.sh` archives the Release app and uploads it, from
a clean tree, with the App Store Connect key that
`. ~/.apple-developer/env.sh` exports. The release skill
(`.agents/skills/release/SKILL.md`) covers when to upload, notes and groups.
