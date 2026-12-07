package attachment

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"testing"
)

func testMP4Box(kind string, parts ...[]byte) []byte {
	body := bytes.Join(parts, nil)
	box := make([]byte, 8+len(body))
	binary.BigEndian.PutUint32(box, uint32(len(box)))
	copy(box[4:8], kind)
	copy(box[8:], body)
	return box
}

func testMP4Container(codec string) []byte {
	// A structural fixture, not a playable movie: no actual encoded samples.
	sample := testMP4Box(codec, make([]byte, 86))
	track := testMP4Box("trak", testMP4Box("mdia", testMP4Box("minf", testMP4Box("stbl",
		testMP4Box("stsd", []byte{0, 0, 0, 0, 0, 0, 0, 1}, sample)))))
	return bytes.Join([][]byte{
		testMP4Box("ftyp", []byte("mp42\x00\x00\x00\x00mp42")),
		testMP4Box("moov", track),
		testMP4Box("mdat", []byte{0}),
	}, nil)
}

func TestVideoStoreKeepsGenericAttachmentStorageSeparate(t *testing.T) {
	store, err := NewVideoFilesystem(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	legacy, err := NewFilesystem(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	put := func(codec string) PutInput {
		input := InspectVideo("clip.mp4", bytes.NewReader(testMP4Container(codec)))
		input.SessionID = "parent"
		return input
	}
	ctx := context.Background()
	if _, err := legacy.Put(ctx, put("avc1")); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("legacy video upload: %v", err)
	}
	if _, err := store.Put(ctx, put("hvc1")); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("unsupported codec: %v", err)
	}
	stored, err := store.Put(ctx, put("avc1"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := legacy.Stat(ctx, "parent", stored.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("legacy video lookup: %v", err)
	}
	if _, err := store.Stat(ctx, "child", stored.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("unowned lookup: %v", err)
	}
	if err := store.ForkSession(ctx, "parent", "child"); err != nil {
		t.Fatal(err)
	}
	if err := store.RemoveSession(ctx, "parent"); err != nil {
		t.Fatal(err)
	}
	if got, err := store.Stat(ctx, "child", stored.ID); err != nil || got.MediaType != VideoMediaType || got.SHA256 != stored.SHA256 {
		t.Fatalf("inherited video: %#v, %v", got, err)
	}
}

func TestVideoContainerRejectsTruncatedBox(t *testing.T) {
	file := testMP4Container("avc1")
	if err := validateVideo(bytes.NewReader(file[:len(file)-1])); err == nil {
		t.Fatal("truncated media data accepted")
	}
}
