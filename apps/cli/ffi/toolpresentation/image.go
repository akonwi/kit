package toolpresentation

import (
	"encoding/json"
	"strings"
)

// ShownImage is an image a show_image call presented to the user.
type ShownImage struct {
	// AttachmentID names the stored image; it is empty when the call shows
	// none.
	AttachmentID string
	Filename     string
	Caption      string
	// Width and Height are the image's size in pixels, or zero when the
	// result doesn't record it.
	Width  int
	Height int
}

// ShowsImage returns the image a finished call presented, if it is a
// successful show_image call whose details mark one.
func ShowsImage(call Call, result Result) ShownImage {
	if !strings.EqualFold(call.Name, "show_image") || !result.Succeeded {
		return ShownImage{}
	}
	var details struct {
		Presentation string `json:"presentation"`
		AttachmentID string `json:"attachmentId"`
		Filename     string `json:"filename"`
		Caption      string `json:"caption"`
		Width        int    `json:"width"`
		Height       int    `json:"height"`
	}
	if json.Unmarshal([]byte(result.Details), &details) != nil ||
		details.Presentation != "transcript-image" || details.AttachmentID == "" {
		return ShownImage{}
	}
	return ShownImage{
		AttachmentID: details.AttachmentID,
		Filename:     details.Filename,
		Caption:      strings.TrimSpace(details.Caption),
		Width:        max(details.Width, 0),
		Height:       max(details.Height, 0),
	}
}
