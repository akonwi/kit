# KitShared

Swift code shared by Kit's Apple clients, the macOS app (`apps/macos`) and the
iOS app. It holds no AppKit or UIKit code.

- `KitClient` is the session client: the generated OpenAPI transport and types
  in `GeneratedSources`, and the projections, validation, pairing, and device
  tokens both apps build on. `SessionOperations` holds a session's sends,
  follow-up queue changes, and aborts, so both apps settle uncertain sends
  and queue edits the same way. `ComposerConfiguration` loads the model
  catalog and changes a session's model and thinking level.
  `TranscriptAttachmentStore`
  downloads a transcript's attachments, previews images and text, and caches
  them for one session. `ComposerAttachments` validates, converts, and
  uploads the files a draft attaches. `SessionCreation` resolves a new
  session's typed folder and default thinking level, and tells a refused
  create from one whose answer was lost. `FilePathSearch` ranks a
  session's file paths for a search, and `MarkdownFilePaths` tells which
  files are Markdown. `FilePaths` reads the file and lines a link names
  (`a.go#L42-L50`); `testdata/file-links` holds the cases
  every client's parser agrees on. `TextFind` finds a query in a file tab's
  text for its find bar, by the rules and cases in `testdata/find`, and
  `FileFind` is the bar's state: its query, options, matches, and current
  match.
  `DelimitedTable` parses a CSV or TSV file tab within fixed limits and
  sorts, indexes for find, and copies its rows off the main actor;
  `DelimitedTableModel` is a tab's table: the parsed file, its row order,
  sort, find index and frozen columns. Each app draws its own grid.
  Regenerate the transport after changing
  `api/kit-session.openapi.json`:

  ```sh
  apps/apple/KitShared/script/generate_openapi.sh
  apps/apple/KitShared/script/generate_openapi.sh --check
  ```

  Connecting to a server over SSH runs the system `ssh`, so that connector is
  compiled only for macOS; elsewhere an SSH server reports that it can only be
  reached from a Mac. See [`docs/api-development.md`](../../../docs/api-development.md).
- `KitMermaid` reads Mermaid diagrams with a port of the terminal client's
  parsers, and writes the annotation text the model gets
  ([ADR 0046](../../../docs/adrs/0046-draw-mermaid-diagrams-with-kits-own-renderer.md)).
- `KitMermaidScene` lays what `KitMermaid` reads out as a graphic of shapes,
  curves and text, draws it, and caches it
  ([ADR 0092](../../../docs/adrs/0092-lay-out-mermaid-diagrams-for-the-apple-clients.md));
  each app resolves its inks to theme colors.
- `KitFigures` reads and lays out Kit's data figures, a port of the terminal
  client's ([ADR 0054](../../../docs/adrs/0054-draw-data-figures-from-fenced-markdown.md)).
- `KitTranscript` is what a transcript shows, apart from how each app draws
  it: the Markdown projection (`MarkdownContent`), which links bare web
  addresses as GitHub does (`WebAutolinks`), links whatever else the app's
  `MarkdownLinks` say, and reads a file's front matter (`FrontMatter`) as the
  terminal client does. It never imports `KitClient`.
- `KitPresentation` is how Kit presents its own transcripts, on `KitClient`'s
  models: tool call presentation (`ToolPresentation`) and the row models
  `KitConversationUI` draws from it, with each tool's icon, tool group activity,
  session mention links (`SessionMentions`), Kit's Markdown links to files
  and sessions (`MarkdownLinks.kit`, `MarkdownContentCache.kit`), and the
  `InteractionFlow` for a pending interaction request, with its answers as
  the request's response. It also builds the composer's `QueuedPrompts` and
  `ComposerAttachmentTile`s from Kit's queue and uploads.
- `KitHighlighting` highlights code with tree-sitter: fence language aliases,
  capture-to-role mapping, and a bounded span cache. Each app supplies the
  grammars it bundles through `SyntaxGrammars`; the macOS app uses the ones in
  CodeEditLanguages, which its editors also use.
- `KitArdGrammar` is Ard's grammar and highlight query from tree-sitter-ard,
  which both apps bundle because CodeEditLanguages has no Ard.
- `KitDictation` is voice input for text fields: `Dictation` asks for
  microphone and speech recognition access, records, and returns the words
  once recording stops. `SpeechDictationEngine` transcribes on the device
  with `SpeechAnalyzer`, so audio never leaves it; `ScriptedDictationEngine`
  stands in for UI tests. Its types need iOS 26 or macOS 26 and are marked
  `@available`, so the package's minimums don't change. The app's
  Info.plist must say why it uses the microphone and speech recognition.
- `KitConversationUI` holds conversation views that any Swift app can use
  ([ADR 0073](../../../docs/adrs/0073-make-droids-the-unit-applications-compose-and-share-conversation-ui.md)).
  It never imports `KitClient`: its views take view models, and they draw
  with the `ConversationTheme` in the environment, which each app fills from
  its own colors and fonts. `ConversationChrome` is what else an app
  supplies: the images for the icons and how content scrolls.
  `ConversationIcon` is the Phosphor icons those
  views draw, in the module's asset catalog. An icon moves here when a shared
  view first uses it, and an app that also draws it elsewhere loads it from
  `ConversationIcon.bundle`, so there's one copy of each. `FigureView` draws a
  `KitFigures` figure; each app puts it in its own fence card.
  `ToolCallBatch` draws a batch of tool calls from `ToolCallRowModel`s, with
  their disclosure header, chips, and facts; the app keeps its state and
  supplies what each chip opens and what an opened row shows. `KitSpinner`
  is Kit's Braille spinner, which both apps use everywhere. Where the Mac
  and iOS designs differ, in type sizes, tooltips, the compare figure's
  layout, and a tool row's chips, hover, and title column, the view keeps
  each platform's. `InteractionFlow` is a pending request's questions,
  answers and highlight, as an interaction dock asks them; an app builds one
  from its own request with plain fields and reads the answers back.
  `InteractionHold` keeps an answered request docked while a next one
  arrives, and `AuthorizationRedirect` recognizes the loopback address an
  authorization page sends the browser back to. `InteractionDock` asks a
  flow's questions in the composer's place: on the Mac the TUI's dock, keys
  included, and on iOS a card that folds into `CollapsedInteractionDock`.
  The app supplies a detail's Markdown and the field a typed answer goes in,
  with its dictation, and is told when to send or cancel. A composer's parts
  are here too; the composer itself, its editor, commands, and dictation
  stay in each app. `QueuedPromptsTray` shows `QueuedPrompts` behind a
  running turn, `ComposerActionButton` and `ComposerActionFace` are Send
  or Stop for a `ComposerAction`, `ComposerChip` frames a chip in the
  composer's row, and `ComposerAttachmentView` shows a
  `ComposerAttachmentTile` as it uploads. Each says what it may do, such
  as when Send now can act or a failed upload offers Retry, as a value a
  test can check.

The macOS app's tests cover these modules (client, Mermaid, figure, Markdown, tool presentation, and highlighting tests);
run them as the macOS README describes. The iOS app's tests cover `KitDictation`. Check that the package still builds
for iOS with:

```sh
cd apps/apple/KitShared
xcodebuild -scheme KitShared-Package -destination 'generic/platform=iOS Simulator' build
```

## Comparing the interaction controls with Vellum

`MicaActionTests` renders actions, rows and field surfaces offscreen at 2×
on Mac and 3× on iPhone, with light and dark colors and system fonts. It
checks dimensions and attaches PNGs. From this directory, with a booted
simulator's UDID in `SIMULATOR_ID`:

```sh
export KIT_HOME=$(mktemp -d)
mkdir -p .build
out=$(mktemp -d .build/interactions.XXXXXX)
mkdir "$out/mac"
swift test --filter MicaActionTests --attachments-path "$out/mac"
xcodebuild -scheme KitShared-Package -destination "platform=iOS Simulator,id=$SIMULATOR_ID" \
  -parallel-testing-enabled NO -only-testing:KitConversationUITests \
  -resultBundlePath "$out/phone.xcresult" test
xcrun xcresulttool export attachments --path "$out/phone.xcresult" --output-path "$out/phone"
```

On `Kit/apple/flows/interactions`, compare with the matching theme and
`tolerance: 8`. The iPhone manifest maps filenames to suggested names.

| PNG | Mac ref | iPhone ref |
| --- | --- | --- |
| deny / allow | `n3pz` / `n3q0` | `n3ul` / `n3um` |
| options | `n398` | `n3r7` |
| multiple | `n3qc` | `n3vk` |
| dots | `n425` | `n426` |
| field | `n3qs` | — |
| waiting | `n3mz` (Waiting part) | `n40i` |
| folded | — | `n3un` |

Close and Collapse are parts, not standalone nodes. Crop `n396` at 2× to
`48x48+952+14` and `n3r5` at 3× to `84x84+1062+72` for their resting images.
The iPhone button itself occupies 44×44 pt around that 28 pt slot.

These are isolated controls over the board's backdrop, not a test of the
glass, app font preferences or sheet layout. Mac rows render without the
native scroll view; the Mac app tests cover scrolling. Field fixtures put a
SwiftUI label on the actual surface rather than rendering a native editor.
The iPhone authorization sheet has no paste field in the design.

For the `session-*` attachments use `Kit/apple/flows/sessions`. The marks
are parts of a row. Compare the lane at the following pixel rectangles
within Vellum row screenshots (x, y, width, height), without resizing:

- Mac at 2×: `n1l` waiting, `n1o` working, `n1k` idle, `(440, 10, 36, 36)`.
  The idle row uses this space for its title if needed.
- iPhone at 3×: `nni` waiting, `noj` working, `nry` stale,
  `(60, 33, 60, 66)`. For `nok` (finished), compare `session-idle` at
  `(126, 33, 60, 66)` because this child row is indented 22 pt.

These renders check the shared mark at rest, not spinner motion or the
position of a row within the app.

### Markdown blocks

`MarkdownBlockTests` renders callouts, tables, fence cards, diagram toolbars
and task boxes the same way, and `FigureTests` renders every figure with the
content boards 04 to 06 show. Compare them on `Kit/apple/flows/markdown`; text wraps at the board's 556 pt on Mac
and 370 pt on iPhone.

| PNG | Mac ref | iPhone ref |
| --- | --- | --- |
| callout-note / -tip / -important | `n5m` / `n5s` / `n5y` | `n73` / `n79` / `n7f` |
| callout-warning / -caution | `n64` / `n6b` | `n7l` / `n7r` |
| table | `n52` | `n6l` |
| fence-wrapped (header only) | `nam` | `nmy` |

Table columns are sized to their text, so the last two sit 13 to 23 pt further
right than on the boards, whose columns are fixed shares of the width.

Figure columns are sized to their text, so tracks are longer than on the
boards. Titles on Mac are 14 pt, not the boards' 15. The offscreen renderer
can't draw scroll views, so a comparison too wide for its card shows no
options there.

Task boxes are parts of `MarkdownTask`, 16 pt square, 4 pt below the row's
top in `n17p` (done) and `n17q` (open). Headings measure half a point taller
in the system font than on the boards.
