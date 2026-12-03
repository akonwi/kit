package sessionbridge

import (
	"encoding/json"
	"reflect"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
)

const peerSender = "session_0123456789abcdef0123456789abcdef"

func peerDetails(t *testing.T, details map[string]any) json.RawMessage {
	t.Helper()
	raw, err := json.Marshal(details)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func peerContent(text string) []protocol.TranscriptContent {
	return []protocol.TranscriptContent{
		protocol.TextBlock("[peer_message from " + peerSender + "]"),
		protocol.TextBlock("Message peermsg_1 from session \"Coordinator\" (" + peerSender + "):\n" + text),
	}
}

func TestMessagesProjectPeerMessagesAsTheirText(t *testing.T) {
	got := Messages([]protocol.TranscriptMessage{{
		ID: "message_1", TurnID: "turn_1", Sequence: 4, Role: "context",
		BoundaryID: "peermsg_1", BoundaryKind: "peer_message", BoundarySource: peerSender,
		Content: peerContent("Run the **API** tests."),
		Details: peerDetails(t, map[string]any{
			"version": 1, "messageId": "peermsg_1", "senderSessionId": peerSender, "senderName": "Coordinator",
			"inReplyTo": "peermsg_0", "text": "Run the **API** tests.",
		}),
	}, {
		ID: "message_2", TurnID: "turn_2", Sequence: 5, Role: "context",
		BoundaryID: "peermsg_2", BoundaryKind: "peer_message", BoundarySource: peerSender,
		Content: peerContent("Thanks."),
		Details: peerDetails(t, map[string]any{"version": 1, "messageId": "peermsg_2", "senderSessionId": peerSender, "text": "Thanks."}),
	}})
	want := []Message{{
		ID: "message_1", TurnID: "turn_1", Sequence: 4, Role: "peer",
		Content: []Content{{Kind: "text", Text: "Run the **API** tests."}},
		Peer:    &Peer{MessageID: "peermsg_1", SenderSessionID: peerSender, SenderName: "Coordinator", Text: "Run the **API** tests."},
	}, {
		ID: "message_2", TurnID: "turn_2", Sequence: 5, Role: "peer",
		Content: []Content{{Kind: "text", Text: "Thanks."}},
		Peer:    &Peer{MessageID: "peermsg_2", SenderSessionID: peerSender, Text: "Thanks."},
	}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("Messages() = %#v, want %#v", got, want)
	}
	if got[0].Peer.Sender() != "Coordinator" || got[1].Peer.Sender() != peerSender {
		t.Fatalf("senders = %q, %q, want the name, then the ID", got[0].Peer.Sender(), got[1].Peer.Sender())
	}
}

func TestPeerMessagesThisClientCannotReadStayContext(t *testing.T) {
	for name, details := range map[string]map[string]any{
		"later version":   {"version": 2, "messageId": "peermsg_1", "senderSessionId": peerSender, "text": "Hi"},
		"invalid sender":  {"version": 1, "messageId": "peermsg_1", "senderSessionId": "session_partial", "text": "Hi"},
		"no text":         {"version": 1, "messageId": "peermsg_1", "senderSessionId": peerSender, "text": "  "},
		"another message": {"version": 1, "messageId": "peermsg_2", "senderSessionId": peerSender, "text": "Hi"},
		"another sender":  {"version": 1, "messageId": "peermsg_1", "senderSessionId": "session_fedcba9876543210fedcba9876543210", "text": "Hi"},
	} {
		got := Messages([]protocol.TranscriptMessage{{
			ID: "message_1", TurnID: "turn_1", Sequence: 1, Role: "context",
			BoundaryID: "peermsg_1", BoundaryKind: "peer_message", BoundarySource: peerSender,
			Content: peerContent("Hi"), Details: peerDetails(t, details),
		}})
		if len(got) != 1 || got[0].Role != "context" || got[0].Peer != nil {
			t.Errorf("%s: Messages() = %#v, want an unshown context message", name, got)
		}
	}
}

func TestEventsProjectPeerMessageBoundaries(t *testing.T) {
	projected := Events([]protocol.SessionEvent{{
		Sequence: 3, SessionID: "session_1", TurnID: "turn_1",
		Payload: protocol.BoundaryCreatedEvent{
			BoundaryID: "peermsg_1", BoundaryKind: "peer_message", BoundarySource: peerSender, CreatedAt: "2026-10-09T10:00:01Z",
			Content: protocol.ContextContent(peerContent("Run the tests.")),
			Details: peerDetails(t, map[string]any{"version": 1, "messageId": "peermsg_1", "senderSessionId": peerSender, "senderName": "Coordinator", "text": "Run the tests."}),
		},
	}})
	want := Peer{MessageID: "peermsg_1", SenderSessionID: peerSender, SenderName: "Coordinator", Text: "Run the tests."}
	if len(projected) != 1 || projected[0].Kind != "boundary.created" || projected[0].Peer == nil || !reflect.DeepEqual(*projected[0].Peer, want) || projected[0].Bash != nil {
		t.Fatalf("Events() = %+v, want peer %+v", projected, want)
	}
}

// Transcripts from before ADR 0080 keep their peer query boundaries, which
// no client shows.
func TestPeerQueryBoundariesStayContext(t *testing.T) {
	got := Messages([]protocol.TranscriptMessage{{
		ID: "message_1", TurnID: "turn_1", Sequence: 1, Role: "context",
		BoundaryID: "peer_1", BoundaryKind: "peer_query", BoundarySource: peerSender,
		Content: []protocol.TranscriptContent{protocol.TextBlock("Peer question")},
	}, {
		ID: "message_2", TurnID: "turn_2", Sequence: 2, Role: "context",
		BoundaryID: "peer_2", BoundaryKind: "peer_result", BoundarySource: peerSender,
		Content: []protocol.TranscriptContent{protocol.TextBlock("Peer reply")},
	}})
	want := []Message{
		{ID: "message_1", TurnID: "turn_1", Sequence: 1, Role: "context", Content: []Content{{Kind: "text", Text: "Peer question"}}},
		{ID: "message_2", TurnID: "turn_2", Sequence: 2, Role: "context", Content: []Content{{Kind: "text", Text: "Peer reply"}}},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("Messages() = %#v, want %#v", got, want)
	}
}
