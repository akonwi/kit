package sessionbridge

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
)

func subagentDetails(t *testing.T, value any) json.RawMessage {
	t.Helper()
	encoded, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return encoded
}

func TestMessagesProjectSubagentMessagesAndOutcomes(t *testing.T) {
	messages := []protocol.TranscriptMessage{{
		ID: "history_1", TurnID: "turn_1", Sequence: 2, Role: "context",
		BoundaryID: "submsg_1", BoundaryKind: "subagent_message", BoundarySource: "reviewer",
		Content: []protocol.TranscriptContent{
			protocol.TextBlock("[subagent_message from reviewer]"),
			protocol.TextBlock("Message submsg_1 from reviewer:"),
			protocol.TextBlock("Please check **auth**."),
		},
		Details: subagentDetails(t, map[string]any{"version": 1, "messageId": "submsg_1", "sender": "reviewer"}),
	}, {
		ID: "history_2", TurnID: "turn_1", Sequence: 3, Role: "context",
		BoundaryID: "mail_1", BoundaryKind: "subagent_result", BoundarySource: "subagent",
		Content: []protocol.TranscriptContent{protocol.TextBlock("model fallback")},
		Details: subagentDetails(t, map[string]any{"version": 2, "items": []any{
			map[string]any{"agent": "reviewer", "state": "completed", "summary": "Looks good."},
			map[string]any{"agent": "tester", "state": "failed", "error": "Build failed."},
		}}),
	}}
	got := Messages(messages)
	want := []*SubagentBoundary{
		{ID: "submsg_1", Kind: "message", Sender: "reviewer", Text: "Please check **auth**."},
		{ID: "mail_1", Kind: "result", Outcomes: []SubagentOutcome{
			{Kind: "task", Agent: "reviewer", State: "completed", Summary: "Looks good."},
			{Kind: "task", Agent: "tester", State: "failed", Error: "Build failed."},
		}},
	}
	if len(got) != 2 || got[0].Role != "subagent_boundary" || got[1].Role != "subagent_boundary" || !reflect.DeepEqual(got[0].SubagentBoundary, want[0]) || !reflect.DeepEqual(got[1].SubagentBoundary, want[1]) {
		t.Fatalf("Messages() = %#v, want exchanges %#v", got, want)
	}
}

func TestSubagentMessageDetailsTextAndFallbackSenderWin(t *testing.T) {
	got := Messages([]protocol.TranscriptMessage{{
		ID: "history_1", Role: "context", BoundaryID: "submsg_1", BoundaryKind: "subagent_message", BoundarySource: "source-agent",
		Content: []protocol.TranscriptContent{protocol.TextBlock("ignored body")},
		Details: subagentDetails(t, map[string]any{"version": 1, "messageId": "submsg_1", "text": "details body"}),
	}})
	want := &SubagentBoundary{ID: "submsg_1", Kind: "message", Sender: "source-agent", Text: "details body"}
	if len(got) != 1 || !reflect.DeepEqual(got[0].SubagentBoundary, want) {
		t.Fatalf("Messages() = %#v, want %#v", got, want)
	}
}

func TestMessagesProjectLegacyInboxAndResultFallbacks(t *testing.T) {
	got := Messages([]protocol.TranscriptMessage{{
		ID: "history_1", Role: "context", BoundaryID: "inbox_1", BoundaryKind: "subagent_inbox", BoundarySource: "subagent",
		Content: []protocol.TranscriptContent{protocol.TextBlock("fallback request")},
		Details: subagentDetails(t, map[string]any{"version": 1, "kind": "request", "from": "planner", "message": "Review this."}),
	}, {
		ID: "history_2", Role: "context", BoundaryID: "inbox_2", BoundaryKind: "subagent_inbox", BoundarySource: "subagent",
		Content: []protocol.TranscriptContent{protocol.TextBlock("fallback reply")},
		Details: subagentDetails(t, map[string]any{"version": 1, "kind": "reply", "from": "reviewer", "failure": "request expired"}),
	}, {
		ID: "history_3", Role: "context", BoundaryID: "mail_1", BoundaryKind: "subagent_request_result", BoundarySource: "subagent",
		Content: []protocol.TranscriptContent{protocol.TextBlock("Subagent reviewer replied to request req_1 with state replied.\nResult: Done.")},
		Details: subagentDetails(t, map[string]any{"version": 2, "items": []any{map[string]any{"agent": "reviewer", "state": "replied"}}}),
	}})
	want := []*SubagentBoundary{
		{ID: "inbox_1", Kind: "request", Sender: "planner", Text: "Review this."},
		{ID: "inbox_2", Kind: "request_result", Outcomes: []SubagentOutcome{{Kind: "request", Agent: "reviewer", State: "expired", Error: "request expired"}}},
		{ID: "mail_1", Kind: "request_result", Outcomes: []SubagentOutcome{{Kind: "request", Agent: "reviewer", State: "replied", Summary: "Done."}}},
	}
	for index := range want {
		if !reflect.DeepEqual(got[index].SubagentBoundary, want[index]) {
			t.Errorf("message %d = %#v, want %#v", index, got[index].SubagentBoundary, want[index])
		}
	}
}

func TestEventsProjectSubagentMessagesLive(t *testing.T) {
	got := Events([]protocol.SessionEvent{{Payload: protocol.BoundaryCreatedEvent{
		BoundaryID: "submsg_1", BoundaryKind: "subagent_message", BoundarySource: "reviewer",
		Content: protocol.ContextContent([]protocol.TranscriptContent{
			protocol.TextBlock("Message submsg_1 from reviewer:"), protocol.TextBlock("Live body."),
		}),
		Details: subagentDetails(t, map[string]any{"version": 1, "messageId": "submsg_1", "sender": "reviewer"}),
	}}})
	want := &SubagentBoundary{ID: "submsg_1", Kind: "message", Sender: "reviewer", Text: "Live body."}
	if len(got) != 1 || got[0].Kind != "boundary.created" || !reflect.DeepEqual(got[0].SubagentBoundary, want) {
		t.Fatalf("Events() = %#v, want %#v", got, want)
	}
}

func TestSubagentMessageFallbackStripsTheFlattenedHeadingFromLongPlainText(t *testing.T) {
	body := strings.Repeat("plain text ", 200)
	got := subagentPage(protocol.SubagentLiveEventPage{Events: []protocol.SubagentLiveEvent{{
		Sequence: 1, Kind: "boundary.created", BoundaryID: "submsg_1", BoundaryKind: "subagent_message", BoundarySource: "reviewer",
		Text: "[subagent_message from reviewer]\nMessage submsg_1 from reviewer:\n" + body,
	}}})
	if len(got.Events) != 1 || got.Events[0].SubagentBoundary == nil || got.Events[0].SubagentBoundary.Text != strings.TrimSpace(body) {
		t.Fatalf("subagentPage() body = %#v, want authored body only", got.Events)
	}
}

func TestSubagentPagesProjectFlattenedMessageBodies(t *testing.T) {
	got := subagentPage(protocol.SubagentLiveEventPage{StreamID: "substream_1", Events: []protocol.SubagentLiveEvent{{
		Sequence: 1, Kind: "boundary.created", BoundaryID: "submsg_1", BoundaryKind: "subagent_message", BoundarySource: "reviewer",
		Text:    "Message submsg_1 from reviewer:\nLive child body.",
		Details: subagentDetails(t, map[string]any{"version": 1, "messageId": "submsg_1"}),
	}}})
	want := &SubagentBoundary{ID: "submsg_1", Kind: "message", Sender: "reviewer", Text: "Live child body."}
	if len(got.Events) != 1 || got.Events[0].Kind != "boundary.created" || !reflect.DeepEqual(got.Events[0].SubagentBoundary, want) {
		t.Fatalf("subagentPage() = %#v, want %#v", got, want)
	}
}
