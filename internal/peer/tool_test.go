package peer

import (
	"context"
	"fmt"
	"testing"

	"github.com/akonwi/kit/droids"
)

type fakeService struct {
	call      droids.ToolContext
	recipient string
	text      string
	inReplyTo string
	err       error
}

func (f *fakeService) DiscoverPeers(context.Context, string, int) ([]Session, error) {
	return []Session{{ID: "session_b", Name: "B", Availability: "idle"}}, nil
}
func (f *fakeService) DiscoverChildSessions(_ context.Context, sender string, limit int) ([]Session, error) {
	descendants := 2
	return []Session{{ID: "session_child", Name: "Child", ParentSessionID: sender, Availability: "idle", Descendants: &descendants}}, nil
}
func (f *fakeService) SendPeerMessage(_ context.Context, sender string, call droids.ToolContext, recipient, text, inReplyTo string) (Message, error) {
	f.call, f.recipient, f.text, f.inReplyTo = call, recipient, text, inReplyTo
	if f.err != nil {
		return Message{}, f.err
	}
	return Message{ID: MessageID(sender, call), RecipientSessionID: recipient, InReplyTo: inReplyTo, Delivery: DeliveryPending}, nil
}

func resultText(t *testing.T, result droids.ToolResult) string {
	t.Helper()
	if len(result.Content) != 1 {
		t.Fatalf("result content = %+v", result.Content)
	}
	text, ok := result.Content[0].(droids.TextContent)
	if !ok {
		t.Fatalf("result content = %+v", result.Content[0])
	}
	return text.Text
}

func TestSendReportsTheDeliveredMessage(t *testing.T) {
	service := &fakeService{}
	tool := &ToolService{Service: service}
	call := droids.ToolContext{TurnID: "turn_one", ToolCallID: "call_one"}
	result := tool.execute(t.Context(), "session_a", call, toolArguments{Action: "send", SessionID: " session_b ", Message: "status?", InReplyTo: " peermsg_00000000000000000000000000000000 "})
	if service.call != call || service.recipient != "session_b" || service.text != "status?" || service.inReplyTo != "peermsg_00000000000000000000000000000000" {
		t.Fatalf("send got call=%+v recipient=%q text=%q inReplyTo=%q", service.call, service.recipient, service.text, service.inReplyTo)
	}
	want := fmt.Sprintf(`{"action":"send","message":{"id":"%s","recipientSessionId":"session_b","inReplyTo":"peermsg_00000000000000000000000000000000","delivery":"pending"}}`, MessageID("session_a", call))
	if got := resultText(t, result); result.IsError || got != want {
		t.Fatalf("result = %s (error %v), want %s", got, result.IsError, want)
	}
}

func TestSendReportsARefusalAsAToolError(t *testing.T) {
	tool := &ToolService{Service: &fakeService{err: ErrFull}}
	result := tool.execute(t.Context(), "session_a", droids.ToolContext{TurnID: "turn_one", ToolCallID: "call_one"}, toolArguments{Action: "send", SessionID: "session_b", Message: "status?"})
	want := `{"action":"send","error":"peer session is full: it has too many unread messages"}`
	if got := resultText(t, result); !result.IsError || got != want {
		t.Fatalf("result = %s (error %v), want %s", got, result.IsError, want)
	}
}

func TestToolRejectsActionsItDoesNotOffer(t *testing.T) {
	tool := &ToolService{Service: &fakeService{}}
	result := tool.execute(t.Context(), "session_a", droids.ToolContext{}, toolArguments{Action: "wait"})
	want := `{"action":"wait","error":"invalid peer message: unsupported action \"wait\""}`
	if got := resultText(t, result); !result.IsError || got != want {
		t.Fatalf("result = %s (error %v), want %s", got, result.IsError, want)
	}
}

func TestDiscoverWithChildrenListsTheSendersChildSessions(t *testing.T) {
	tool := &ToolService{Service: &fakeService{}}
	result := tool.execute(t.Context(), "session_a", droids.ToolContext{}, toolArguments{Action: "discover", Children: true})
	want := `{"action":"discover","sessions":[{"id":"session_child","name":"Child","cwd":"","parentSessionId":"session_a","availability":"idle","descendants":2}]}`
	if got := resultText(t, result); result.IsError || got != want {
		t.Fatalf("result = %s, want %s", got, want)
	}
}

func TestMessageIDIsStablePerToolCall(t *testing.T) {
	first := MessageID("session_a", droids.ToolContext{TurnID: "turn_one", ToolCallID: "call_one"})
	again := MessageID("session_a", droids.ToolContext{TurnID: "turn_one", ToolCallID: "call_one"})
	other := MessageID("session_a", droids.ToolContext{TurnID: "turn_one", ToolCallID: "call_two"})
	if first != again || first == other || len(first) != len(MessageIDPrefix)+32 {
		t.Fatalf("message IDs = %q, %q, %q", first, again, other)
	}
}
