# 0087: Annotate files outside the working directory

## Status

Accepted. Amends [ADR 0022](0022-model-draft-annotations-as-session-inputs.md)
with a host file anchor and
[ADR 0050](0050-view-files-outside-the-working-directory.md), whose host file
tabs take annotations. Session protocol 53.

## Context

A session can show any file its server's OS user can read
(ADR 0050): a log under `/var/log`, a file in another checkout, a note in the
home directory. Those host file tabs show the same text, Markdown, and
CSV/TSV views as a workspace file's tab, but their lines can't be annotated,
only because the annotation anchors of ADR 0022 name a workspace. A person
reviewing a log or another checkout wants to comment on its lines exactly as
on a file in the working directory.

A host file download already carries what an annotation needs: the server's
cleaned absolute path for the file and a `hostfile_` revision derived as a
workspace file's revision is (ADR 0074). The server can read the same file
again to derive a preview and revalidate it.

Files on the Mac that the macOS app opens with **Open File on This Mac…** are
different. The server can't read them, so it can't derive or revalidate an
annotation's evidence.

## Decision

### The host file anchor

`AnnotationAnchor` gains the `host_file` kind:

```go
type HostFileAnnotationAnchor struct {
    Path         string // cleaned absolute path on the server
    FileRevision string // hostfile_ revision of a host file download
    StartLine    int
    EndLine      int
}
```

`Path` is the path a host file download reports in `X-Kit-File-Path`:
absolute, already cleaned, with `~` expanded, and renderer-safe. A relative,
`~`, or uncleaned path is invalid. `FileRevision` is that download's revision.
Lines, bounds, bodies, previews, listing, events, snapshots, and submission
are as for every anchor (ADR 0022).

### Evidence and access

The server reads a host file anchor's lines as a host file download of the
same path may read them (ADR 0050). It follows symbolic links, opens only a
regular file, takes the per-session and daemon read admission, and derives the
revision from the opened file. It reads nothing a download couldn't. A file
that reports a size of zero has no download revision, so it can't be
annotated, nor can a binary file or one without the anchored lines.

`internal/workspace` stays the authority for host file reads; the annotation
service validates host anchors through a reader that it doesn't bypass.

### Staleness

A host file anchor belongs to its file, not to the session's workspace:
changing the working directory leaves it current. It is stale
(`file_changed`) when the file's revision differs from the anchor's, or the
file no longer exists. As for every anchor, a stale annotation keeps its frozen
preview and blocks submission until it is deleted or replaced.

### Model projection and transcripts

The model-facing resource is
`{"kind":"host_file","path":"/abs/path","startLine":…,"endLine":…}`. The
revision stays in the immutable transcript snapshot. Submitted snapshots
record the kind, path, and revision, so a sent message keeps its host file
annotations.

### Persistence

The annotations table accepts `host_file` rows with no workspace, diff target,
or side. SQLite can't relax a CHECK constraint in place, so a migration
rebuilds the table, keeping every live, reserved, and committed-target row,
its owner, its sequence, and its indexes and triggers.

### Clients

Every maintained client annotates a host file tab's lines as it annotates a
workspace file tab's: the terminal client's gutter, the macOS app's source,
Markdown preview, and table, and the iPhone app's lines and table rows. A
copy that changed while it downloaded has no revision and takes no new
annotations. A host file annotation's chip opens its host File tab. Files on
the Mac stay view-only.

The terminal client and the macOS app open a host file named by a `~` or
`~/` path by the absolute path a metadata request (`HEAD`) for it reports,
so the file has one tab, whichever way it was opened, and its annotations'
chips open that tab. When the server can't report the path, the tab opens
as named and shows why the file can't be read. The iPhone app shows one file
at a time and needs no such step.

## Consequences

- Comments on files outside the working directory are shared with every
  attached client, go stale, and go out with the next message, as workspace
  file comments do.
- `AnnotationAnchor` is a closed union, so the new kind is a breaking change:
  session protocol 53. The terminal client, the macOS app, and the iPhone app
  must be updated with the server.
- A server rolled back past this change can't read a database or transcripts
  that hold host file annotations.
- Opening a host file by a `~/` path takes one extra request before its tab
  opens.
- A file reached through a symbolic link and the same file by its target
  path are separate tabs with separate annotations, as workspace files are.
- The model sees absolute paths on the server's machine, as it already does
  in tool output.

## Related

- [ADR 0019: Expose session workspace files through bounded contracts](0019-expose-session-workspace-files.md)
- [ADR 0022: Model draft annotations as session inputs](0022-model-draft-annotations-as-session-inputs.md)
- [ADR 0050: View files outside the working directory](0050-view-files-outside-the-working-directory.md)
- [ADR 0074: Download file content to clients](0074-download-file-content-to-clients.md)
