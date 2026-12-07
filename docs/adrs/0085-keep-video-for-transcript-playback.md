# 0085: Keep video for transcript playback

**Status:** Proposed

## Context

A video can be a file a session links to, or durable evidence that a user or
session presents in its transcript. Playback should not require a model that
accepts video, nor give the model access to a video the user attached for
people to watch. The maintained clients are macOS, iPhone and the terminal.

## Decision

Mac and iPhone use their native player in the image gallery, which also holds
video. An explicit Play action on a transcript tile opens that item in the
existing gallery presentation: a tab beside the transcript on Mac, or a
full-screen viewer on iPhone. Moving through the gallery does not start a
video, and leaving the item pauses it. An ordinary workspace or host link
opens the normal File tab instead of creating a transcript attachment. The
terminal offers explicit Open and Download actions without decoding media or
starting an external player when a row is selected.

The first supported container is MP4 with H.264 video and optional AAC audio,
up to 64 MiB per clip. Playable files are copied on demand by the authenticated
client transport into a private, bounded, short-lived staging area. The native
player seeks locally and cannot resolve external media references. Workspace
and host copies are revision-checked; the player does not read partial files.
The explicit Save As, Share and Download actions are distinct from playback
and can use the existing file access boundaries when no preview is possible.

Composer uploads and the built-in Show Video tool create session-owned video
attachments. Use the existing `file` transcript content kind with `video/mp4`
metadata, not a new member of the closed protocol-52 transcript union. Video
upload and read are opt-in typed operations with the existing session access
checks. An older client can decode and display a generic file reference; its
image/text attachment operations do not return video. A newer client uses
existing file download operations for linked files on an older server and
reports that uploads are unavailable without retrying against its image/text
endpoint.

Durable history keeps an attachment reference, never video bytes. A display-only
composer attachment contributes neither bytes nor metadata to the provider-facing
request, and a submission with only display-only attachments requires a
model-visible input. Show Video returns an ordinary tool result without
adding its clip, audio, frames, or derived metadata to the model input.
Custom plugin video inputs and outputs are not introduced by this decision.

Protocol 52 compatibility covers connecting clients, not opening the same Kit
home with an older daemon. Do not use a pre-video development daemon against a
video-enabled home: it cannot maintain video ownership when forking or deleting
sessions. No database migration is added for video. If a daemon that understands
schema 0017 but not video ships before this feature, revisit the downgrade
policy before releasing video.

## Consequences

Files can be sought without adding range or credential behavior to the media
player. Downloading before playing costs time proportional to clip size, so
loading is local to the view and cancellable. The older transcript fallback
preserves reading and replay even when playback requires a newer client.
