# Files

Find a file in the session, read it and comment on the lines the agent
should change. Opening a file doesn't edit it, attach it or send a message.

Boards **01–10** on `Kit/apple/flows/files` in Vellum, exported to
[files.json](../../../design/apple/flows/files.json). [Workspace](workspace.md)
owns where a file opens, [Review](review.md) owns comments and
[Markdown](markdown.md) owns the rendered blocks.

## Open a file (01)

- **Mac:** **Open File…** (⌘O), the tile’s **+** menu and the `files`
  command open the same picker with Search files focused. Esc returns focus
  to the caller. Open in the focused tile, or select an existing tab for
  that file. A link from Agent opens beside it, as in Workspace.
- **iPhone:** Files starts on the list, with the keyboard down. Tap the
  search field to type. Scrolling dismisses the keyboard. Opening a result
  pushes the file. A link from Chat switches to Files and opens the target
  there. Back from a file returns to the list with its query and position;
  Back from the list returns to sessions. Switching tabs preserves the open
  file, scroll position and shared message draft.
- List the session folder’s indexed files in index order. Skip directories
  and ignored entries. Typing ranks paths with the shared fuzzy matcher;
  it doesn't search contents. Clear restores the unfiltered list. Show the
  best 200 and, only if more match, **Type more to narrow the results.**
- `FileResult` shows the name above its directory. Middle-truncate long
  paths, preserving the extension and nearest parent. Offer the whole path
  on hover, long press and to VoiceOver. Arrow keys move the selected
  capsule; Return opens it. Click or tap opens the chosen row directly.
- Refresh the index from the picker (⌘R), or pull down on the list. Keep
  the query and selected path if still present. Distinguish the first load,
  **No files in this folder**, **No matching files**, an incomplete index
  and a failed request. Keep partial results usable. Retry keeps the query.

## Which machine? (02)

- `/…` and `~/…` offer **Open on [server]** above results, even without an
  index. Return opens that exact path. Resolve home on the server. Never
  substitute a fuzzy result or a file from the device after an error.
- An absolute path inside the working folder opens the same workspace file
  as its canonical relative path. Other absolute and home paths use the
  server file route. Show the server name and directory outside the folder.
  Keep workspace traversal and symlink restrictions intact. See
  [ADR 0050](../../adrs/0050-view-files-outside-the-working-directory.md).
- **Open File on This Mac…** (⇧⌘O) is a separate system panel. Open each
  chosen file locally and label it **This Mac**. Never send local contents
  or a local path to the server as a side effect of reading. Local Markdown
  links stay local; ask for access if needed. A typed server path and a
  local pick with identical spelling remain distinct.
- **Copy Path** works for every file. **Reveal in Finder**, **Open in
  Default App** and **Open With…** require a local pick or a server verified
  to run on this Mac. Otherwise show the disabled commands with the reason.
  Confirm before launching a program. Opening in Kit never executes it.

## Source and links (03)

- A tab or navigation title owns the filename. `FileTools` adds location,
  Find, Refresh and More. Use the navigation bar’s More when present rather
  than showing two. Put the path in the subtitle if available. Omit the
  language and total line count from the toolbar and footer.
- `SourceLine` uses 14 pt monospaced type on a 24 pt line at standard size.
  Highlight syntax with the shared code palette. Unknown languages and
  tokenisation failures still show selectable plain text. Render visible
  lines first. Keep the gutter wide enough for the largest line number and
  fixed when scrolling across code.
- **Wrap Lines** in More remembers the reader’s preference, initially off.
  Off scrolls sideways. On, continue two columns beyond the indent, at most
  halfway across. Break long tokens as needed. Number only the first visual
  row. Copy and Find use original text, not visual wraps or gutter numbers.
- Resolve relative links in a preview from its containing folder, and in a
  reply from the session folder. Follow the shared [file link grammar](../../features/file-links.md):
  only a target fragment such as `#L12` or `#L12-L13` names lines. A colon
  in a filename stays literal. Invalid fragments open the file normally.
- A line range is a destination, not file identity. Reveal it in the open
  view, centred when possible. Tint the lines and their numbers. Scrolling
  alone keeps the mark; interacting with the text clears it. Arrival never
  opens a comment editor. If a valid range is outside the loaded portion,
  explain that limit instead of highlighting unrelated lines.

## Find in file (04)

- The magnifier or ⌘F opens `FileFind` for the focused file, selecting its
  previous query. On Mac it stays under the header; on iPhone it occupies
  the composer’s place above the keyboard. Hide the draft and chips without
  changing them. ⌘E uses selected source text on Mac.
- Search the displayed representation. Source searches logical lines;
  Preview searches rendered text, not markup, diagrams or figure internals;
  a table searches header and cells in display order. Recompute on a mode,
  sort or revision change. Ignore stale results from a previous search.
- Match literally, ignoring case by default. **Aa** offers **Match Case**
  and **Whole Words**. Matches don't overlap or cross lines. Follow the
  shared [Find cases](../../../testdata/find), including CJK boundaries.
- Start at or below the top visible position, wrapping if necessary. Keep
  the current occurrence while refining a query that still matches it.
  Tint other occurrences. Fill the current one, mark a rendered block’s
  margin and reveal the match on both axes.
- Return, ⌘G or Next advances. Shift-Return, ⇧⌘G or Previous goes back.
  Wrap at either end. Show **2 of 3**, cap totals at **10,000+** and qualify
  counts for partial reads. **No matches** disables both arrows. Clearing
  the query removes marks and count without closing the bar.
- Done or Esc returns focus to the file, leaving the current match marked.
  Restore the composer. ⌘G reopens at the next match.

## Line comments (05)

- A current, stable revision of a workspace **or server** file can take
  comments, per [ADR 0087](../../adrs/0087-annotate-files-outside-the-working-directory.md).
  This Mac files, media and stale or unstable content can’t take comments.
- Keep line numbers visible on hover, focus and selection. Click a number
  for one line or drag across numbers in the gutter to select a range.
  Selecting text and choosing Comment
  uses the lines it covers. On touch, tap a line and drag the two handles.
  A swipe scrolls. Cap a range at 200 source lines.
- Mac uses Review’s inline `CommentBox` below the last selected line.
  On iPhone, switch the bottom [composer](composer.md) to comment mode.
  If Find is open, close it and retain the query. Finish or cancel the
  comment before reopening Find. Adjusting the range keeps the text.
  A save error leaves the editor intact.
- Saving shows the note at its anchor and the chip above the composer,
  not in the space needed for typing. Edit and Delete appear on hover,
  focus or the note’s touch menu. Revealing a chip returns to the anchor.
  The same session comment appears in Diff where its lines are visible.
- If the anchored lines change, keep the original quote and comment, warn
  at the anchor and block Send. **Choose New Lines** carries the text to
  a replacement range. Replace only after saving. If the lines disappear,
  move the warning to the top. Follow Review for deletion and sending.

## Rendered Markdown (06)

- Open Markdown in Preview. `FileMode` switches between **Preview** and
  **Source**; ⇧⌘M and the Mac tab menu switch the focused file. Keep the
  choice per open file, including restored Mac tabs. Preserve the nearest
  source line, not a percentage of the old scroll height.
- Use the shared Markdown reading column and blocks, including checklists,
  tables and diagrams. Use the same content in a narrow tile and on a
  phone. Source shows the original Markdown and starts wrapped.
- A linked range marks the corresponding blocks and their margin in
  Preview. If it can't be represented, reveal it in Source. Commenting on
  a block takes all its lines, including fences or a heading underline.
  Use Source for part of a block or one over 200 lines. Show each note
  once, following the block containing its last line.
- If rendering exceeds the parser budget, give the reason and **Show
  Source** in place. Don’t lose a pending line destination or show an
  empty preview. A partial read stays labelled in either mode.

### Jump between headings (10)

- In Preview, use the [transcript’s section chooser](transcript.md#mac)
  when the document is taller than the reading area and has at least two
  destinations. Hide it in Source. Use rendered headings in document order,
  with **Overview** for content before the first heading. Index only loaded
  content. Identify headings by source location, not title.
- Place `SectionChooser` on the left of the file header. Draw both the full
  and compact controls directly on the header, without a glass background.
  Keep Preview/Source at the far right, after Find and Refresh, even when
  the chooser is hidden.
  The chooser stays visible as the document scrolls. Show the current
  heading, position (e.g. **4 / 6**) and Previous and Next arrows.
  Disable the arrow at either end. The title opens the full outline with the
  current section checked. Choosing a section reveals its heading clear of
  the controls. Dismissing the outline leaves the reading position alone.
- Fit the chooser to the available header space without adding a row or
  moving the document. Shorten the title first, then collapse to a
  **Sections** button in the same spot. Keep a 44 pt touch target.
  VoiceOver announces the full heading and position even when collapsed.
- Follow the heading at or above the top reading line. Scrolling, Find,
  links and comment jumps update the indicator without a second scroll.
  On refresh or return from Source, restore the nearest source line and
  recompute the active heading there.

## CSV and TSV (07)

- Treat the first record as the header. Keep it and the original row
  numbers visible. Scroll horizontally rather than squeezing columns or
  wrapping values. On iPhone, a table narrower than the screen shares the
  room left among its columns. A column menu offers ascending, descending and file
  order, sizing and freezing through that column. Leave room for at least
  one scrolling column. Preserve the sort indicator and frozen boundary.
- Sorting changes display order only. Keep equal values in file order.
  Copy Cell takes the value; Copy Row takes the record. A comment on row 5
  can refer to line 6, or several lines if a quoted field spans lines.
  On iPhone, name its row while you write it, as in **Comment on row 5**;
  its chip names the file's lines. In a sorted grid extend only through
  consecutive records in file order, still capped at 200 lines.
- Use the shared parser limits: 8 MiB, 100,000 data rows, 512 columns,
  1,000,000 stored cells and 64 KiB per field. Label partial results and
  keep only complete records. Malformed input shows source with the first
  failing line and reason, not a misleading grid.

## Images and video (08)

- Fit PNG, JPEG, GIF and WebP in the viewport. Keep aspect ratio. Pinch
  or use + and −; pan a zoomed image. **Fit** recentres. Show original
  dimensions. Copy Image and Save use the original, not the scaled display.
  Use native export or sharing where available.
- Bound image reads to 16 MiB and decoding to a safe working size. The
  Mac decoder caps images at 24 megapixels; iPhone downsamples to a
  maximum side of 3,072 pixels. Report a size limit separately from an
  unreadable image. Animated images have Play and Pause; start still with
  Reduce Motion.
- For server MP4s up to 64 MiB use native playback controls, H.264 video
  and optional AAC audio. Wait for Play. Reject incomplete or changed
  downloads. Pause when hidden and release inactive players. A local Mac
  video can open in its default app rather than the server player.
- No Find or line comments on media. An unsupported binary names the
  file, for example **No preview for archive.zip**. Keep path actions.

## Refresh and recovery (09)

- On first open, show `FileSkeleton` in the file viewport. Match the source
  gutter, indentation and scaled line height. Replace placeholders in place
  with complete lines as they become available. Keep the reading position
  steady. If the file is ready immediately, show it without a loading flash.
- For rendered previews, reserve the content area through decoding and
  layout. Reveal only ready content. Remove remaining placeholders on
  completion, cancellation or error. Never put a skeleton over a refresh.
- Keep Cancel and, when known, byte progress in the toolbar. VoiceOver
  announces loading once and skips the placeholders. Cancel stops the
  download and leaves Refresh available. Don’t restart a cancelled download
  on the next automatic refresh.
- Refresh rereads the open file, not the index. Recheck visible server
  files after session work; defer hidden files until shown. This isn't a
  disk watcher. Keep old content visible while loading. Only the latest
  request for this session, location and file may replace it. Preserve the
  reading position and revalidate comments on success.
- A failed first read shows its reason and Retry when useful. A failed
  refresh keeps the previous copy selectable, labels it stale and offers
  Retry. A file that changes during download gets one fresh read. If text
  is still unstable, show it without comment actions until a stable read.
- Distinguish **Empty file** from no preview, a missing path, denied
  access and a server needing an update. Use `FileMessage` at the affected
  surface. On disconnect keep the last copy; suspend server actions and
  let Workspace own reconnection.
- Server text reads stop at 8 MiB. Respect tighter reader bounds: iPhone
  Markdown reads stop at 2 MiB; Mac local text at 1,000,000 bytes or 5,000
  lines. A Mac server line over 1 MiB can't be displayed. Report the
  actual limit reached and the portion shown; never imply a partial
  search covered the entire file.

## Layout and accessibility

Share the result, source, tools, Find, preview, record and error components
in `KitShared`. Measure after text scaling. Move secondary actions into More
before clipping a title. If Find no longer fits, put the query first and
its count, options and navigation below. Keep touch controls at least 44 pt
and support larger text without shrinking code to fit. Reflow notes to the
viewport width independently of the source’s horizontal scroll.

Expose each result as its name and path, each line with its number, and
cells with their header and original row. Provide Comment and range changes
as accessibility actions, not only through dragging. Announce the current
match and total, sort direction, partial reads and failures without reading
out every progress update. Preserve focus through refresh and mode changes.

## Differences from the shipped apps

The iPhone moves from an Open File sheet to Workspace’s Files tab. The
shared design keeps a rendered Markdown destination in Preview when it can
show the anchor, rather than always opening Source on iPhone. It uses the
same Find options and table interactions at both widths. Review’s whole-line
touch targets and early warning for changed lines apply here too.
