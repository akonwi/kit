package session

import (
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"strings"
	"unicode/utf8"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/attachment"
	"github.com/akonwi/kit/internal/attachmentmeta"
	"github.com/akonwi/kit/internal/codingtools"
	"github.com/akonwi/kit/internal/identifier"
	"github.com/akonwi/kit/internal/workspace"
)

const showVideoName = "show_video"
const transcriptVideo = "transcript-video"

type showVideoArguments struct {
	Path    string `json:"path"`
	Caption string `json:"caption,omitempty"`
}

type showVideoDetails struct {
	Presentation string `json:"presentation"`
	AttachmentID string `json:"attachmentId"`
	Filename     string `json:"filename"`
	MediaType    string `json:"mediaType"`
	Caption      string `json:"caption,omitempty"`
}

func showVideoTool(sessionID string, cwd func() string, store attachment.Store, files *workspace.Service) (droids.AnyTool, error) {
	return droids.NewTool(droids.Tool[showVideoArguments]{
		Name: showVideoName, Description: "Present a local MP4 video to the user without sending its contents to the model.",
		Parameters: map[string]any{"type": "object", "additionalProperties": false, "required": []string{"path"},
			"properties": map[string]any{"path": map[string]any{"type": "string", "minLength": 1},
				"caption": map[string]any{"type": "string", "maxLength": 200}}},
		Execute: func(ctx context.Context, _ droids.ToolContext, args showVideoArguments, _ droids.ToolUpdate) (droids.ToolResult, error) {
			details, err := presentVideo(ctx, sessionID, cwd, store, files, args)
			if err != nil {
				if ctx.Err() != nil {
					return droids.ToolResult{}, ctx.Err()
				}
				return droids.ToolResult{IsError: true, Content: []droids.ResultContent{droids.TextContent{Text: err.Error()}}}, nil
			}
			encoded, err := droids.EncodeDetails(details)
			if err != nil {
				return droids.ToolResult{}, err
			}
			return droids.ToolResult{Details: encoded, Content: []droids.ResultContent{droids.TextContent{Text: "Video displayed successfully."}}}, nil
		},
	})
}

func presentVideo(ctx context.Context, sessionID string, cwd func() string, store attachment.Store, files *workspace.Service, args showVideoArguments) (showVideoDetails, error) {
	path := args.Path
	if strings.TrimSpace(path) == "" || utf8.RuneCountInString(args.Caption) > 200 {
		return showVideoDetails{}, errors.New("provide a video path and an optional caption of up to 200 characters")
	}
	if !filepath.IsAbs(path) {
		dir := cwd()
		if err := codingtools.CheckCWD(dir, "use an absolute path"); err != nil {
			return showVideoDetails{}, err
		}
		path = filepath.Join(dir, path)
	}
	file, err := files.OpenHostDownload(ctx, sessionID, protocol.DownloadFileInput{Path: path})
	if err != nil {
		return showVideoDetails{}, err
	}
	defer file.Close()
	if file.Info.Size > attachment.MaxVideoBytes {
		return showVideoDetails{}, attachment.ErrTooLarge
	}
	if err := file.StartBody(); err != nil {
		return showVideoDetails{}, err
	}
	input := attachment.InspectVideo(filepath.Base(file.Info.Path), file.File)
	input.SessionID = sessionID
	record, err := store.Put(ctx, input)
	if err != nil {
		return showVideoDetails{}, err
	}
	after, err := files.OpenHostDownload(ctx, sessionID, protocol.DownloadFileInput{Path: path})
	if err != nil || after.Info.Revision == "" || after.Info.Revision != file.Info.Revision {
		if after != nil {
			after.Close()
		}
		_ = store.Remove(context.WithoutCancel(ctx), sessionID, record.ID)
		return showVideoDetails{}, errors.New("the video changed while it was being read")
	}
	after.Close()
	return showVideoDetails{Presentation: transcriptVideo, AttachmentID: record.ID, Filename: record.Filename, MediaType: record.MediaType, Caption: args.Caption}, nil
}

func projectVideoPresentation(content []TranscriptContent, toolName string, isError bool, raw json.RawMessage) []TranscriptContent {
	if toolName != showVideoName || isError {
		return content
	}
	var details showVideoDetails
	if json.Unmarshal(raw, &details) != nil || details.Presentation != transcriptVideo ||
		!identifier.Valid(details.AttachmentID, attachment.IDPrefix) || !attachmentmeta.ValidFilename(details.Filename) ||
		details.MediaType != attachment.VideoMediaType || utf8.RuneCountInString(details.Caption) > 200 {
		return content
	}
	return append(content, TranscriptContent{Kind: TranscriptContentFile, Filename: details.Filename, MediaType: details.MediaType, AttachmentID: details.AttachmentID})
}
