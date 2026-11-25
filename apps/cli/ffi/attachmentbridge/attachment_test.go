package attachmentbridge

import (
	"bytes"
	"encoding/binary"
	"hash/crc32"
	"image"
	"image/color"
	"image/gif"
	"image/png"
	"math/rand/v2"
	"strings"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
)

func encodePNG(t *testing.T, width, height int, fill color.Color) []byte {
	t.Helper()
	source := image.NewNRGBA(image.Rect(0, 0, width, height))
	for y := range height {
		for x := range width {
			source.Set(x, y, fill)
		}
	}
	var encoded bytes.Buffer
	if err := png.Encode(&encoded, source); err != nil {
		t.Fatal(err)
	}
	return encoded.Bytes()
}

func TestDecodeScalesDownKeepingProportions(t *testing.T) {
	pixels, err := Decode(bytes.NewReader(encodePNG(t, 400, 100, color.NRGBA{R: 255, A: 255})), 100, 100)
	if err != nil {
		t.Fatal(err)
	}
	if pixels.Width != 100 || pixels.Height != 25 || len(pixels.RGBA) != 100*25*4 {
		t.Fatalf("scaled to %dx%d with %d bytes", pixels.Width, pixels.Height, len(pixels.RGBA))
	}
	if pixels.SourceWidth != 400 || pixels.SourceHeight != 100 {
		t.Fatalf("source = %dx%d, want 400x100", pixels.SourceWidth, pixels.SourceHeight)
	}
	if got := pixels.RGBA[:4]; !bytes.Equal(got, []byte{255, 0, 0, 255}) {
		t.Fatalf("first pixel = %v", got)
	}
}

func TestDecodeKeepsSmallImagesAndStraightAlpha(t *testing.T) {
	pixels, err := Decode(bytes.NewReader(encodePNG(t, 2, 3, color.NRGBA{R: 200, G: 100, A: 128})), 100, 100)
	if err != nil {
		t.Fatal(err)
	}
	if pixels.Width != 2 || pixels.Height != 3 {
		t.Fatalf("size = %dx%d", pixels.Width, pixels.Height)
	}
	if got := pixels.RGBA[:4]; !bytes.Equal(got, []byte{200, 100, 0, 128}) {
		t.Fatalf("first pixel = %v, want straight alpha", got)
	}
}

func TestDecodeReadsGIF(t *testing.T) {
	palette := color.Palette{color.Black, color.White}
	source := image.NewPaletted(image.Rect(0, 0, 4, 4), palette)
	var encoded bytes.Buffer
	if err := gif.Encode(&encoded, source, nil); err != nil {
		t.Fatal(err)
	}
	if pixels, err := Decode(&encoded, 10, 10); err != nil || pixels.Width != 4 {
		t.Fatalf("gif = %+v, %v", pixels, err)
	}
}

// show_image stores images up to the stored-image limit, which is larger
// than an uploaded one.
func TestDecodePreviewsAShownImageLargerThanAnUpload(t *testing.T) {
	source := image.NewNRGBA(image.Rect(0, 0, 1800, 1600))
	random := rand.New(rand.NewPCG(1, 2))
	for index := range source.Pix {
		source.Pix[index] = byte(random.Uint32())
	}
	var encoded bytes.Buffer
	if err := png.Encode(&encoded, source); err != nil {
		t.Fatal(err)
	}
	if encoded.Len() <= protocol.MaxImageAttachmentBytes || encoded.Len() > protocol.MaxStoredImageBytes {
		t.Fatalf("encoded = %d bytes, want between the upload and stored-image limits", encoded.Len())
	}
	pixels, err := Decode(&encoded, 90, 80)
	if err != nil || pixels.Width != 90 || pixels.Height != 80 {
		t.Fatalf("preview = %dx%d, %v; want 90x80", pixels.Width, pixels.Height, err)
	}
}

func TestDecodeRejectsTextAndBadBounds(t *testing.T) {
	if _, err := Decode(bytes.NewReader([]byte("hello")), 10, 10); err == nil {
		t.Fatal("text decoded as an image")
	}
	if _, err := Decode(bytes.NewReader(encodePNG(t, 1, 1, color.Black)), 0, 10); err == nil {
		t.Fatal("empty bounds accepted")
	}
}

func TestFitKeepsAtLeastOnePixel(t *testing.T) {
	if width, height := fit(1000, 1, 10, 10); width != 10 || height != 1 {
		t.Fatalf("fit = %dx%d", width, height)
	}
	if width, height := fit(1, 1000, 10, 10); width != 1 || height != 10 {
		t.Fatalf("fit = %dx%d", width, height)
	}
}

// pngHeader is a PNG that declares its size but holds no pixels, so a
// decoder can read its bounds without the allocation they imply.
func pngHeader(width, height uint32) []byte {
	var header bytes.Buffer
	header.WriteString("\x89PNG\r\n\x1a\n")
	chunk := make([]byte, 0, 17)
	chunk = append(chunk, "IHDR"...)
	chunk = binary.BigEndian.AppendUint32(chunk, width)
	chunk = binary.BigEndian.AppendUint32(chunk, height)
	chunk = append(chunk, 8, 6, 0, 0, 0)
	header.Write(binary.BigEndian.AppendUint32(nil, 13))
	header.Write(chunk)
	header.Write(binary.BigEndian.AppendUint32(nil, crc32.ChecksumIEEE(chunk)))
	return header.Bytes()
}

func TestDecodeRejectsImagesLargerThanStoredImagesBeforeDecoding(t *testing.T) {
	const tooLarge = "image dimensions are too large to preview"
	_, err := DecodeBytes(pngHeader(protocol.MaxStoredImagePixels/4000+1, 4000), 10, 10)
	if err == nil || err.Error() != tooLarge {
		t.Fatalf("one row over the limit: %v; want %q", err, tooLarge)
	}
	_, err = DecodeBytes(pngHeader(protocol.MaxStoredImagePixels/4000, 4000), 10, 10)
	if err == nil || strings.Contains(err.Error(), tooLarge) {
		t.Fatalf("at the limit: %v; want a decode error for the missing pixels", err)
	}
}
