package filedownload

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"

	protocol "github.com/akonwi/kit/api/contract"
)

// SaveVideo writes a bounded, revision-checked local copy of a linked clip.
// Like transcript Open/Download, it leaves a private temporary file for the user.
func SaveVideo(ctx context.Context, source Downloader, input protocol.DownloadFileInput) (string, error) {
	response, body, err := source.DownloadFile(ctx, input, protocol.DownloadConditions{})
	if err != nil {
		return "", err
	}
	defer body.Close()
	info := response.Info
	if !info.KnownLength() || info.Size <= 0 || info.Size > protocol.MaxVideoAttachmentBytes || response.NotModified || response.Offset != 0 {
		return "", errors.New("video must have a known size of at most 64 MiB")
	}
	file, err := os.CreateTemp("", "kit-video-*-"+filepath.Base(info.Path))
	if err != nil {
		return "", err
	}
	name := file.Name()
	keep := false
	defer func() {
		if !keep {
			_ = os.Remove(name)
		}
	}()
	count, writeErr := io.Copy(file, io.LimitReader(body, info.Size+1))
	closeErr := file.Close()
	if err := errors.Join(writeErr, closeErr); err != nil {
		return "", err
	}
	if count != info.Size {
		return "", errors.New("the video download was incomplete")
	}
	current, err := source.CheckFile(ctx, input)
	if err != nil {
		return "", err
	}
	if current.Revision != info.Revision || current.Path != info.Path {
		return "", errors.New("the video changed during download; try again")
	}
	keep = true
	return name, nil
}
