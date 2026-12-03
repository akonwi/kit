package session

import (
	"context"
	"encoding/json"
	"fmt"
	"reflect"
	"strings"
	"testing"

	"github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/mcp"
)

type resourceUpdateStream struct{}

func (resourceUpdateStream) Events() <-chan droids.StreamEvent {
	events := make(chan droids.StreamEvent, 2)
	message := resourceUpdateStream{}.Result()
	events <- droids.StreamStart{Partial: droids.AssistantMessage{Provider: "test", Model: "echo"}}
	events <- droids.StreamDone{Message: message}
	close(events)
	return events
}

func (resourceUpdateStream) Result() droids.AssistantMessage {
	return droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonStop, Content: []droids.AssistantContent{droids.TextContent{Text: "done"}}}
}

func resourceUpdateRuntime(t *testing.T) (*Manager, *runtime, *mcp.Manager) {
	t.Helper()
	base := droids.Model{ID: "echo", Provider: "test", API: droids.ModelAPIOpenAIResponses, ContextWindow: 128_000, MaxOutputTokens: 8_192}
	model, err := droids.BindModel(droids.AdaptProvider("test", []droids.Model{base}, func(context.Context, droids.Model, droids.Request) droids.Stream {
		return resourceUpdateStream{}
	}), base)
	if err != nil {
		t.Fatal(err)
	}
	droid, err := droids.Spawn(t.Context(), "session_updates", droids.Config{Model: model})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	events, err := newEventLog()
	if err != nil {
		t.Fatal(err)
	}
	servers, err := mcp.NewManager()
	if err != nil {
		t.Fatal(err)
	}
	loaded := &runtime{droid: droid, events: events, bundle: RuntimeBundle{MCP: servers}}
	return &Manager{runtimes: map[string]*runtime{"session_updates": loaded}}, loaded, servers
}

func pendingUpdates(t *testing.T, droid *droids.Droid) []droids.BoundaryMessage {
	t.Helper()
	snapshot, err := droid.Snapshot(t.Context(), droids.SnapshotOptions{RecentMessageLimit: 1})
	if err != nil {
		t.Fatal(err)
	}
	var out []droids.BoundaryMessage
	for _, pending := range snapshot.Pending.Boundaries {
		out = append(out, pending.Message)
	}
	return out
}

func updateDetails(t *testing.T, message droids.BoundaryMessage) contract.MCPResourceUpdatedDetails {
	t.Helper()
	var details contract.MCPResourceUpdatedDetails
	if err := json.Unmarshal(message.Details, &details); err != nil {
		t.Fatal(err)
	}
	return details
}

// A server's updates fold into its one pending boundary until a turn reads
// it; the next update after that starts another. Each change is announced
// under the boundary's ID, so a client's row follows it.
func TestResourceUpdatesFoldIntoOnePendingBoundaryPerServer(t *testing.T) {
	m, loaded, servers := resourceUpdateRuntime(t)
	m.informResourceUpdate("session_updates", servers, mcp.ResourceUpdate{Server: "notes", URIs: []string{"notes://today"}})
	m.informResourceUpdate("session_updates", servers, mcp.ResourceUpdate{Server: "notes", URIs: []string{"notes://today", "notes://archive"}, More: 2})
	m.informResourceUpdate("session_updates", servers, mcp.ResourceUpdate{Server: "logs", URIs: []string{"logs://tail"}})
	// A manager the session no longer runs on, after a reload, is ignored.
	replaced, err := mcp.NewManager()
	if err != nil {
		t.Fatal(err)
	}
	m.informResourceUpdate("session_updates", replaced, mcp.ResourceUpdate{Server: "notes", URIs: []string{"notes://stale"}})

	pending := pendingUpdates(t, loaded.droid)
	if len(pending) != 2 || pending[0].Source != "notes" || pending[1].Source != "logs" {
		t.Fatalf("pending = %+v", pending)
	}
	notes := pending[0]
	want := contract.MCPResourceUpdatedDetails{Version: 1, Server: "notes", URIs: []string{"notes://today", "notes://archive"}, More: 2}
	if got := updateDetails(t, notes); !reflect.DeepEqual(got, want) {
		t.Fatalf("details = %+v, want %+v", got, want)
	}
	wantText := "The notes MCP server says these subscribed resources changed:\n- notes://today\n- notes://archive\n- and 2 more\nRead a resource with the server's tool to see what changed."
	if len(notes.Content) != 1 || notes.Content[0] != droids.InputContent(droids.TextInput{Text: wantText}) {
		t.Fatalf("content = %+v", notes.Content)
	}
	var announced []string
	for _, event := range loaded.events.page("", 0).Events {
		if event.Kind == EventBoundaryCreated {
			announced = append(announced, event.BoundaryKind+" "+event.BoundarySource+" "+event.BoundaryID)
		}
	}
	wantAnnounced := []string{
		"mcp_resource_updated notes " + notes.ID,
		"mcp_resource_updated notes " + notes.ID,
		"mcp_resource_updated logs " + pending[1].ID,
	}
	if !reflect.DeepEqual(announced, wantAnnounced) {
		t.Fatalf("announced %q, want %q", announced, wantAnnounced)
	}

	handle, err := loaded.droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{droids.TextInput{Text: "anything new?"}}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := handle.Wait(t.Context()); err != nil {
		t.Fatal(err)
	}
	m.informResourceUpdate("session_updates", servers, mcp.ResourceUpdate{Server: "notes", URIs: []string{"notes://today"}})
	pending = pendingUpdates(t, loaded.droid)
	if len(pending) != 1 || pending[0].ID == notes.ID {
		t.Fatalf("pending after a turn = %+v", pending)
	}
	want = contract.MCPResourceUpdatedDetails{Version: 1, Server: "notes", URIs: []string{"notes://today"}}
	if got := updateDetails(t, pending[0]); !reflect.DeepEqual(got, want) {
		t.Fatalf("details after a turn = %+v, want %+v", got, want)
	}
}

// One boundary names at most mcp.MaxUpdatedURIs resources, within a byte
// budget that keeps its details in a live event, and counts the rest.
func TestResourceUpdateBoundaryIsBounded(t *testing.T) {
	var many []string
	for index := range mcp.MaxUpdatedURIs + 3 {
		many = append(many, fmt.Sprintf("notes://day/%d", index))
	}
	merged := mergeResourceUpdate(contract.MCPResourceUpdatedDetails{Version: 1, Server: "notes", URIs: []string{"notes://day/0"}, More: 1},
		mcp.ResourceUpdate{Server: "notes", URIs: many, More: 4})
	if len(merged.URIs) != mcp.MaxUpdatedURIs || merged.More != 1+4+3 {
		t.Fatalf("merged %d resources and %d more", len(merged.URIs), merged.More)
	}

	long := strings.Repeat("x", 2000)
	var wide []string
	for index := range 40 {
		wide = append(wide, fmt.Sprintf("notes://%d/%s", index, long))
	}
	merged = mergeResourceUpdate(contract.MCPResourceUpdatedDetails{}, mcp.ResourceUpdate{Server: "notes", URIs: wide})
	boundary, err := resourceUpdateBoundary("mcpupdate_1", merged)
	if err != nil {
		t.Fatal(err)
	}
	if len(merged.URIs) != 16 || merged.More != 24 || len(boundary.Details) > maxLiveEventDetailsBytes {
		t.Fatalf("merged %d resources and %d more in %d bytes", len(merged.URIs), merged.More, len(boundary.Details))
	}
}
