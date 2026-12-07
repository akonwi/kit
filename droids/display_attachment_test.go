package droids

import (
	"reflect"
	"strings"
	"testing"
)

func TestDisplayAttachmentIsDurableButNotModelVisible(t *testing.T) {
	video := DisplayAttachmentInput{AttachmentID: "attachment_clip", Filename: "private-name.mp4", MediaType: "video/mp4"}
	if _, err := inputToMessage(Input{Content: []InputContent{video}}); err == nil {
		t.Fatal("display-only input started a turn")
	}
	want := []InputContent{TextInput{Text: "first"}, video, TextInput{Text: "last"}}
	user, err := inputToMessage(Input{Content: want})
	if err != nil {
		t.Fatal(err)
	}
	queued, err := inputToWire(want)
	if err != nil {
		t.Fatal(err)
	}
	if replay, err := inputFromWire(queued); err != nil || !reflect.DeepEqual(replay, want) {
		t.Fatalf("queued replay = %#v, %v", replay, err)
	}
	stored, err := contentToWire(want)
	if err != nil {
		t.Fatal(err)
	}
	restored, err := inputContentFromWire(stored)
	if err != nil || !reflect.DeepEqual(restored, want) {
		t.Fatalf("persisted replay = %#v, %v", restored, err)
	}
	user.Content = restored
	projected := modelMessages([]Message{user})
	if got := projected[0].(UserMessage).Content; !reflect.DeepEqual(got, []InputContent{want[0], want[2]}) {
		t.Fatalf("model projection = %#v", got)
	}
	if got := compactionInputText(restored); strings.Contains(got, video.Filename) || got != "first\nlast" {
		t.Fatalf("summary projection = %q", got)
	}
	if !reflect.DeepEqual(user.Content, want) {
		t.Fatal("model projection mutated durable content")
	}
}
