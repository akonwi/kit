package attachment

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net/http"
)

const (
	// VideoMediaType is the only stored video container.
	VideoMediaType = "video/mp4"
	// MaxVideoBytes bounds an uploaded or presented clip.
	MaxVideoBytes = 64 << 20
)

// InspectVideo stages an MP4 and checks its container and track descriptions
// in the video store before publication. Native clients check actual playability.
func InspectVideo(filename string, content io.Reader) PutInput {
	return PutInput{Filename: filename, Content: content, MediaType: VideoMediaType, MaxBytes: MaxVideoBytes}
}

func validateVideo(content io.ReadSeeker) error {
	end, err := content.Seek(0, io.SeekEnd)
	if err != nil {
		return err
	}
	if end <= 0 || end > MaxVideoBytes {
		return ErrInvalidInput
	}
	var header [512]byte
	n := min(int(end), len(header))
	if _, err := content.Seek(0, io.SeekStart); err != nil {
		return err
	}
	if _, err := io.ReadFull(content, header[:n]); err != nil {
		return err
	}
	if http.DetectContentType(header[:n]) != VideoMediaType {
		return errors.New("not an MP4 file")
	}
	boxes := mp4Boxes{content: content, remaining: 32_768}
	var tracks, video, audio int
	var movie, media bool
	err = boxes.each(0, end, func(kind string, start, end int64) error {
		switch kind {
		case "mdat":
			media = media || end > start
		case "moov":
			if movie {
				return errors.New("multiple MP4 movie headers")
			}
			movie = true
			return boxes.each(start, end, func(kind string, start, end int64) error {
				if kind != "trak" {
					return nil
				}
				tracks++
				if tracks > 2 {
					return errors.New("too many MP4 tracks")
				}
				codec, err := boxes.trackCodec(start, end)
				if err != nil {
					return err
				}
				switch codec {
				case "avc1", "avc3":
					video++
				case "mp4a":
					audio++
				default:
					return fmt.Errorf("unsupported MP4 sample entry %q", codec)
				}
				return nil
			})
		}
		return nil
	})
	if err != nil {
		return err
	}
	if !movie || !media || video != 1 || audio > 1 {
		return errors.New("MP4 requires one H.264 track and optional AAC audio")
	}
	return nil
}

type mp4Boxes struct {
	content   io.ReadSeeker
	remaining int
}

func (boxes *mp4Boxes) read(offset int64, bytes []byte) error {
	if _, err := boxes.content.Seek(offset, io.SeekStart); err != nil {
		return err
	}
	_, err := io.ReadFull(boxes.content, bytes)
	return err
}

// each walks headers only, strictly inside the parent; it never allocates
// or reads a whole box based on an untrusted length.
func (boxes *mp4Boxes) each(start, end int64, visit func(string, int64, int64) error) error {
	for start < end {
		boxes.remaining--
		if boxes.remaining < 0 || end-start < 8 {
			return errors.New("invalid MP4 box layout")
		}
		var header [16]byte
		if err := boxes.read(start, header[:8]); err != nil {
			return err
		}
		length, overhead := uint64(binary.BigEndian.Uint32(header[:4])), int64(8)
		switch length {
		case 0:
			length = uint64(end - start)
		case 1:
			overhead = 16
			if end-start < overhead {
				return errors.New("missing extended MP4 length")
			}
			if err := boxes.read(start+8, header[8:]); err != nil {
				return err
			}
			length = binary.BigEndian.Uint64(header[8:])
		}
		if length < uint64(overhead) || length > uint64(end-start) {
			return errors.New("invalid MP4 box length")
		}
		next := start + int64(length)
		if err := visit(string(header[4:8]), start+overhead, next); err != nil {
			return err
		}
		start = next
	}
	return nil
}

func (boxes *mp4Boxes) child(start, end int64, name string) (int64, int64, error) {
	var from, to int64
	err := boxes.each(start, end, func(kind string, start, end int64) error {
		if kind == name {
			if from != 0 {
				return errors.New("duplicate MP4 box")
			}
			from, to = start, end
		}
		return nil
	})
	if err == nil && from == 0 {
		err = fmt.Errorf("missing MP4 box %s", name)
	}
	return from, to, err
}

func (boxes *mp4Boxes) trackCodec(start, end int64) (string, error) {
	for _, name := range []string{"mdia", "minf", "stbl", "stsd"} {
		var err error
		start, end, err = boxes.child(start, end, name)
		if err != nil {
			return "", err
		}
	}
	var header [8]byte
	if end-start < 8 {
		return "", errors.New("truncated MP4 sample description")
	}
	if err := boxes.read(start, header[:]); err != nil {
		return "", err
	}
	if binary.BigEndian.Uint32(header[4:]) != 1 {
		return "", errors.New("unsupported MP4 sample description count")
	}
	var codec string
	err := boxes.each(start+8, end, func(kind string, start, end int64) error {
		if codec != "" || end-start < 8 {
			return errors.New("invalid MP4 sample description")
		}
		codec = kind
		return nil
	})
	return codec, err
}
