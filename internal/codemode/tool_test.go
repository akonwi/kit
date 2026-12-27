package codemode

import (
	"context"
	"encoding/json"
	"reflect"
	"testing"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/mcp"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

type bucket struct {
	Name      string `json:"name"`
	SizeBytes int    `json:"size_bytes"`
	OwnerTeam string `json:"owner_team_id,omitempty"`
}

type bucketPage struct {
	Items      []bucket `json:"items"`
	NextCursor string   `json:"next_cursor,omitempty"`
}

type cursorInput struct {
	Cursor string `json:"cursor,omitempty"`
}

type teamInput struct {
	ID string `json:"id"`
}

type team struct {
	ID       string `json:"id"`
	Archived bool   `json:"archived"`
}

// serve runs server for one in-memory connection, closed after the
// manager the test makes next.
func serve(t *testing.T, server *sdkmcp.Server) mcp.TransportFactory {
	t.Helper()
	clientTransport, serverTransport := sdkmcp.NewInMemoryTransports()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- server.Run(ctx, serverTransport) }()
	t.Cleanup(func() {
		cancel()
		<-done
	})
	return func(context.Context) (sdkmcp.Transport, error) { return clientTransport, nil }
}

func storageServer() *sdkmcp.Server {
	server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "storage", Version: "1"}, nil)
	pages := map[string]bucketPage{
		"":   {Items: []bucket{{Name: "logs", SizeBytes: 500, OwnerTeam: "team-001"}, {Name: "scratch", SizeBytes: 2000}}, NextCursor: "c2"},
		"c2": {Items: []bucket{{Name: "archive", SizeBytes: 800, OwnerTeam: "team-001"}, {Name: "media", SizeBytes: 900, OwnerTeam: "team-002"}}},
	}
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "list_buckets", Annotations: &sdkmcp.ToolAnnotations{ReadOnlyHint: true}},
		func(_ context.Context, _ *sdkmcp.CallToolRequest, input cursorInput) (*sdkmcp.CallToolResult, bucketPage, error) {
			return nil, pages[input.Cursor], nil
		})
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "delete_bucket"},
		func(context.Context, *sdkmcp.CallToolRequest, struct{}) (*sdkmcp.CallToolResult, any, error) {
			panic("a program called a tool not marked read-only")
		})
	return server
}

func teamServer() *sdkmcp.Server {
	server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "teams", Version: "1"}, nil)
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "get_team", Annotations: &sdkmcp.ToolAnnotations{ReadOnlyHint: true}},
		func(_ context.Context, _ *sdkmcp.CallToolRequest, input teamInput) (*sdkmcp.CallToolResult, team, error) {
			return nil, team{ID: input.ID, Archived: input.ID == "team-001"}, nil
		})
	return server
}

func newManager(t *testing.T) *mcp.Manager {
	t.Helper()
	storage, teams := serve(t, storageServer()), serve(t, teamServer())
	manager, err := mcp.NewManager(
		mcp.Server{Name: "storage", Description: "Storage buckets", Transport: storage},
		mcp.Server{Name: "team-directory", Transport: teams},
	)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = manager.Close() })
	return manager
}

var testCall = droids.ToolContext{ConversationID: "conversation_1", TurnID: "turn_1", ToolCallID: "call_1"}

func TestMCPRunCallsServersAcrossNamespaces(t *testing.T) {
	manager := newManager(t)
	var progress []string
	update := func(delta droids.ToolResultDelta) {
		for _, block := range delta.Content {
			progress = append(progress, block.(droids.TextContent).Text)
		}
	}
	result, err := execute(t.Context(), manager, manager.Namespaces(), DefaultLimits(), testCall, Request{Code: adrExample}, update)
	if err != nil {
		t.Fatal(err)
	}
	if result.IsError || len(result.Content) != 1 || result.Content[0].(droids.TextContent).Text != "archive" {
		t.Fatalf("result = %#v", result)
	}
	var details map[string]any
	if err := json.Unmarshal(result.Details, &details); err != nil {
		t.Fatal(err)
	}
	wantDetails := map[string]any{
		"outcome": "answered",
		"calls": []any{
			map[string]any{"namespace": "storage", "tool": "list_buckets", "args": map[string]any{}, "ok": true, "bytes": 127.0},
			map[string]any{"namespace": "team-directory", "tool": "get_team", "args": map[string]any{"id": "team-001"}, "ok": true, "bytes": 33.0},
			map[string]any{"namespace": "storage", "tool": "list_buckets", "args": map[string]any{"cursor": "c2"}, "ok": true, "bytes": 135.0},
			map[string]any{"namespace": "team-directory", "tool": "get_team", "args": map[string]any{"id": "team-002"}, "ok": true, "bytes": 34.0},
		},
		"remote_bytes": 329.0,
	}
	if !reflect.DeepEqual(details, wantDetails) {
		t.Fatalf("details = %#v\nwant %#v", details, wantDetails)
	}
	wantProgress := []string{
		"storage.list_buckets()\n",
		"team-directory.get_team({\"id\":\"team-001\"})\n",
		"storage.list_buckets({\"cursor\":\"c2\"})\n",
		"team-directory.get_team({\"id\":\"team-002\"})\n",
	}
	if !reflect.DeepEqual(progress, wantProgress) {
		t.Fatalf("progress = %q\nwant %q", progress, wantProgress)
	}
}

func TestMCPRunRefusesToolsNotMarkedReadOnly(t *testing.T) {
	manager := newManager(t)
	result, err := execute(t.Context(), manager, manager.Namespaces(), DefaultLimits(), testCall, Request{Code: `await storage.delete_bucket({ name: "logs" })`}, nil)
	if err != nil {
		t.Fatal(err)
	}
	want := "Error: storage.delete_bucket is not marked read-only, so a program cannot call it. Call it with the storage tool's call action instead.\n    at program.js:1:28"
	if !result.IsError || result.Content[0].(droids.TextContent).Text != want {
		t.Fatalf("result = %#v", result)
	}
}

func TestMCPRunIsOfferedOnlyWithNamespaces(t *testing.T) {
	if tool := New(nil, DefaultLimits()); tool != nil {
		t.Fatalf("New(nil) = %v", tool)
	}
	empty, err := mcp.NewManager()
	if err != nil {
		t.Fatal(err)
	}
	if tool := New(empty, DefaultLimits()); tool != nil {
		t.Fatalf("New(no namespaces) = %v", tool)
	}
	if tool := New(newManager(t), DefaultLimits()); tool == nil || tool.Name() != ToolName {
		t.Fatalf("New(namespaces) = %v", tool)
	}
}

func TestCodeModeToolNameAvoidsReservedPrefixes(t *testing.T) {
	if droids.ReservedToolName(ToolName) {
		t.Fatalf("code mode tool %q uses a tool-name prefix the Anthropic API reserves", ToolName)
	}
}
