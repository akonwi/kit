# Diff: Mac and iPhone

Vellum: `Kit/apple/flows/diff`
([export](../../../design/apple/flows/diff.json)). The same comparison
and recovery rules apply to the Mac pane and the iPhone Diff tab. Keep
[Review](review.md) line selection, cards and comment chips, and the
[workspace layout preferences](settings.md#workspace-02).

## Comparisons (iPhone 1, Mac 1)

- Start on **Uncommitted** for the working tree. **Branch** compares the
  current branch against the base supplied by the server. Name both, for
  example “theme-fix against main”. If there is no base, disable Branch
  and say why. Don't infer a base from a branch name.
- Select the requested segment immediately. Dim the previous diff and
  disable interaction with its lines while loading. Replace old totals
  with loading status. A newer selection supersedes an earlier one.
  Replace the files and totals together only for the requested comparison.
- Put the comparison name beside the segments on Mac and below them on
  iPhone or in a narrow pane. Let it wrap. VoiceOver reads the comparison
  and loading state. Keep the active control visible while scrolling.
- Read files in one scroll with folding headers. Check for changes while
  visible. Preserve the reading position and folded sections on refresh.
  Follow the server's continuation pages. Show a lower bound such as
  “100+ files” while more remain. Omit unknown totals.

## Opening a comment (iPhone 1, Mac 1)

- A chip opens Diff for its own session. Read the comment's comparison,
  revision, file and lines using the saved anchor and annotation ID. The
  current [comparison list](../../../api/contract/diff_target.go) may not
  include it. Never substitute the working copy or match on a label alone.
- For a commit or a different branch base, leave both segments unselected.
  Show “Commit” with its abbreviated ID and subject, or name both branches.
  If metadata is missing, say “Comment comparison”. Either available
  segment leaves this view without moving the comment.
- Expand the file, reveal the exact range and focus its card. Keep the
  composer draft and chips. If only that file is loaded, identify the file
  and range instead of implying a complete file count. An explicit switch
  cancels any outstanding jump, including its scroll and focus changes.

## Empty states and recovery (iPhone 2, Mac 1)

- A complete, successful empty result says “Working tree is clean” for
  Uncommitted or “No changes” for another comparison. If the folder isn't
  a Git repository, say so in place of the comparison controls.
- Use skeletons on a slow initial load. On failure, show the reason and
  **Retry** where the content would appear. A failed switch restores the
  previous selection and content together. Name the failed comparison
  beside Retry. Don't show old files under a new comparison name.
- A refresh failure keeps the last readable changes with an inline notice.
  A single file or continuation failure offers Retry at that file or page,
  leaving loaded content intact. Retry the failed read, not the whole pane.
  If its revision expired, recheck the comparison before enabling comments
  or appending pages. Never combine revisions.
- If a comment's comparison can't load, keep the chip and draft. Retry
  the original lookup. A missing catalog entry, failed read or partial
  listing doesn't establish that the file disappeared. Only confirmed
  changes to the original lines or file enter [Review's changed-line
  flow](review.md#the-lines-changed-iphone-4). Never delete a comment
  automatically.
