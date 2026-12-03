package sessionbridge

import (
	"reflect"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
)

func TestMessagesProjectResourceUpdates(t *testing.T) {
	got := Messages([]protocol.TranscriptMessage{{
		ID: "message_1", TurnID: "turn_1", Sequence: 2, Role: "context",
		BoundaryID: "mcpupdate_1", BoundaryKind: "mcp_resource_updated", BoundarySource: "filesystem",
		Content: []protocol.TranscriptContent{protocol.TextBlock("[mcp_resource_updated from filesystem]")},
		Details: peerDetails(t, map[string]any{"version": 1, "server": "filesystem", "uris": []string{"file:///a.md", "file:///b.md"}, "more": 3}),
	}})
	want := []Message{{
		ID: "message_1", TurnID: "turn_1", Sequence: 2, Role: "resource_update",
		Content:        []Content{{Kind: "text", Text: "[mcp_resource_updated from filesystem]"}},
		ResourceUpdate: &ResourceUpdate{BoundaryID: "mcpupdate_1", Server: "filesystem", URIs: []string{"file:///a.md", "file:///b.md"}, More: 3},
	}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("Messages() = %#v, want %#v", got, want)
	}
	if got[0].ResourceUpdate.Count() != 5 {
		t.Fatalf("Count() = %d, want 5", got[0].ResourceUpdate.Count())
	}
}

func TestResourceUpdatesThisClientCannotReadStayContext(t *testing.T) {
	for name, details := range map[string]map[string]any{
		"later version":  {"version": 2, "server": "filesystem", "uris": []string{"file:///a.md"}},
		"another server": {"version": 1, "server": "github", "uris": []string{"file:///a.md"}},
		"no resources":   {"version": 1, "server": "filesystem", "uris": []string{}},
		"blank resource": {"version": 1, "server": "filesystem", "uris": []string{" "}},
	} {
		got := Messages([]protocol.TranscriptMessage{{
			ID: "message_1", TurnID: "turn_1", Sequence: 1, Role: "context",
			BoundaryID: "mcpupdate_1", BoundaryKind: "mcp_resource_updated", BoundarySource: "filesystem",
			Details: peerDetails(t, details),
		}})
		if len(got) != 1 || got[0].Role != "context" || got[0].ResourceUpdate != nil {
			t.Errorf("%s: Messages() = %#v, want an unshown context message", name, got)
		}
	}
}

func TestEventsProjectResourceUpdateBoundaries(t *testing.T) {
	projected := Events([]protocol.SessionEvent{{
		Sequence: 3, SessionID: "session_1",
		Payload: protocol.BoundaryCreatedEvent{
			BoundaryID: "mcpupdate_1", BoundaryKind: "mcp_resource_updated", BoundarySource: "filesystem", CreatedAt: "2026-10-09T10:00:01Z",
			Content: protocol.ContextContent([]protocol.TranscriptContent{protocol.TextBlock("The filesystem MCP server says these subscribed resources changed:")}),
			Details: peerDetails(t, map[string]any{"version": 1, "server": "filesystem", "uris": []string{"file:///a.md"}}),
		},
	}})
	want := ResourceUpdate{BoundaryID: "mcpupdate_1", Server: "filesystem", URIs: []string{"file:///a.md"}}
	if len(projected) != 1 || projected[0].ResourceUpdate == nil || !reflect.DeepEqual(*projected[0].ResourceUpdate, want) || projected[0].Peer != nil {
		t.Fatalf("Events() = %+v, want update %+v", projected, want)
	}
}
