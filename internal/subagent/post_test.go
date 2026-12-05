package subagent

import (
	"strings"
	"testing"

	"github.com/akonwi/kit/droids"
)

func TestPlainPostKeepsFullEscapedBodyOutsideDetails(t *testing.T) {
	args := postArguments{Message: strings.Repeat("<", 16<<10)}
	call := droids.ToolContext{TurnID: "turn", ToolCallID: "call"}
	post, err := newPost("sender", call, args)
	if err != nil || !post.Valid() {
		t.Fatalf("post = %#v, %v", post, err)
	}
	again, err := newPost("sender", call, args)
	if err != nil || post.ID != again.ID {
		t.Fatalf("replayed post = %#v, %v", again, err)
	}
	post.Sender = "scout"
	boundary, err := post.Boundary(args.Message)
	if err != nil || boundary.Kind != PostKind || boundary.Source != "scout" || len(boundary.Details) >= 1<<10 {
		t.Fatalf("boundary details = %s, %v", boundary.Details, err)
	}
	if len(boundary.Content) != 2 || boundary.Content[1] != (droids.TextInput{Text: args.Message}) {
		t.Fatal("bounded details lost message body")
	}
}
