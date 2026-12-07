// Package attachmentbridge adapts attachment downloads and image decoding
// that Ard cannot express: a three-result download and image scaling.
package attachmentbridge

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"

	kit "github.com/akonwi/kit/api"
	protocol "github.com/akonwi/kit/api/contract"
	"golang.org/x/image/draw"
	_ "golang.org/x/image/webp"
)

// maxSourcePixels bounds a decoded image so a small file cannot expand into
// an unbounded allocation. Stored images are no larger.
const maxSourcePixels = protocol.MaxStoredImagePixels

// Download is an attachment's metadata and content. The caller closes
// Content.
type Download struct {
	Info    protocol.AttachmentInfo
	Content io.ReadCloser
}

// Open starts downloading an attachment of the session.
func Open(session *kit.Session, ctx context.Context, attachmentID string) (Download, error) {
	info, content, err := session.OpenAttachment(ctx, attachmentID)
	if err != nil {
		return Download{}, err
	}
	return Download{Info: info, Content: content}, nil
}

// UploadVideo stores a display-only MP4 with the common staged-file metadata shape.
func UploadVideo(session *kit.Session, ctx context.Context, filename string, reader io.Reader) (protocol.AttachmentInfo, error) {
	info, err := session.UploadVideo(ctx, filename, reader)
	return protocol.AttachmentInfo(info), err
}

// OpenVideo starts a verified video download from the separate video store.
func OpenVideo(session *kit.Session, ctx context.Context, attachmentID string) (Download, error) {
	info, content, err := session.OpenVideo(ctx, attachmentID)
	return Download{Info: protocol.AttachmentInfo(info), Content: content}, err
}

// Bytes is the attachment's stored size.
func (d Download) Bytes() int {
	return int(d.Info.Size)
}

// Pixels is a scaled image as straight-alpha RGBA8 bytes in row-major order,
// with the size of the image it was scaled from.
type Pixels struct {
	Width        int
	Height       int
	RGBA         []byte
	SourceWidth  int
	SourceHeight int
}

// Decode reads a PNG, JPEG, GIF, or WebP image and scales it down, keeping
// its proportions, to fit within maxWidth by maxHeight pixels. Smaller images
// keep their size.
func Decode(content io.Reader, maxWidth, maxHeight int) (Pixels, error) {
	if maxWidth <= 0 || maxHeight <= 0 {
		return Pixels{}, errors.New("preview bounds must be positive")
	}
	encoded, err := io.ReadAll(io.LimitReader(content, protocol.MaxStoredImageBytes+1))
	if err != nil {
		return Pixels{}, err
	}
	if len(encoded) > protocol.MaxStoredImageBytes {
		return Pixels{}, errors.New("image is too large to preview")
	}
	return DecodeBytes(encoded, maxWidth, maxHeight)
}

// DecodeBytes scales an encoded image as Decode does. The caller bounds the
// encoded size; the decoded size is bounded here.
func DecodeBytes(encoded []byte, maxWidth, maxHeight int) (Pixels, error) {
	if maxWidth <= 0 || maxHeight <= 0 {
		return Pixels{}, errors.New("preview bounds must be positive")
	}
	config, _, err := image.DecodeConfig(bytes.NewReader(encoded))
	if err != nil {
		return Pixels{}, fmt.Errorf("unsupported image: %w", err)
	}
	if config.Width <= 0 || config.Height <= 0 || config.Width > maxSourcePixels/config.Height {
		return Pixels{}, errors.New("image dimensions are too large to preview")
	}
	source, _, err := image.Decode(bytes.NewReader(encoded))
	if err != nil {
		return Pixels{}, fmt.Errorf("unsupported image: %w", err)
	}
	bounds := source.Bounds()
	width, height := fit(bounds.Dx(), bounds.Dy(), maxWidth, maxHeight)
	target := image.NewNRGBA(image.Rect(0, 0, width, height))
	if width == bounds.Dx() && height == bounds.Dy() {
		draw.Copy(target, image.Point{}, source, bounds, draw.Src, nil)
	} else {
		// CatmullRom averages the source region behind each output pixel, so
		// shrunken screenshots stay legible.
		draw.CatmullRom.Scale(target, target.Bounds(), source, bounds, draw.Src, nil)
	}
	return Pixels{
		Width:        width,
		Height:       height,
		RGBA:         target.Pix,
		SourceWidth:  bounds.Dx(),
		SourceHeight: bounds.Dy(),
	}, nil
}

// fit scales width by height down to fit within the bounds, keeping the
// proportions and at least one pixel on each side.
func fit(width, height, maxWidth, maxHeight int) (int, int) {
	if width <= maxWidth && height <= maxHeight {
		return width, height
	}
	if width*maxHeight > height*maxWidth {
		return maxWidth, max(1, height*maxWidth/width)
	}
	return max(1, width*maxHeight/height), maxHeight
}
