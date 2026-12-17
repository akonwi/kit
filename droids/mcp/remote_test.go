package mcp

import (
	"context"
	"reflect"
	"strings"
	"sync"
	"testing"

	"github.com/akonwi/kit/droids"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

type bucketsOutput struct {
	Items []string `json:"items"`
}

// inventoryServer has a read-only tool with structured results, a read-only
// tool that reports a failure, and a tool not marked read-only.
func inventoryServer() *sdkmcp.Server {
	server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "inventory", Version: "1"}, nil)
	readOnly := &sdkmcp.ToolAnnotations{ReadOnlyHint: true}
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "list_buckets", Description: "List buckets", Annotations: readOnly},
		func(context.Context, *sdkmcp.CallToolRequest, struct{}) (*sdkmcp.CallToolResult, bucketsOutput, error) {
			return nil, bucketsOutput{Items: []string{"logs", "media"}}, nil
		})
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "get_bucket", Description: "Get a bucket", Annotations: readOnly},
		func(context.Context, *sdkmcp.CallToolRequest, struct{}) (*sdkmcp.CallToolResult, any, error) {
			return &sdkmcp.CallToolResult{IsError: true, Content: []sdkmcp.Content{&sdkmcp.TextContent{Text: "no such bucket"}}}, nil, nil
		})
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "delete_bucket", Description: "Delete a bucket"},
		func(context.Context, *sdkmcp.CallToolRequest, struct{}) (*sdkmcp.CallToolResult, any, error) {
			return &sdkmcp.CallToolResult{Content: []sdkmcp.Content{&sdkmcp.TextContent{Text: "deleted"}}}, nil, nil
		})
	return server
}

func TestNamespacesAreListedWithoutConnecting(t *testing.T) {
	var connections int
	factory := inMemoryTransport(t, inventoryServer())
	manager, err := NewManager(
		Server{Name: "Inventory", Description: " Storage buckets ", Transport: func(ctx context.Context) (sdkmcp.Transport, error) {
			connections++
			return factory(ctx)
		}},
		Server{Name: "team-directory", Transport: factory},
	)
	if err != nil {
		t.Fatal(err)
	}
	defer manager.Close()
	want := []Namespace{{Name: "Inventory", Tool: "inventory", Description: "Storage buckets"}, {Name: "team-directory", Tool: "team-directory"}}
	if got := manager.Namespaces(); !reflect.DeepEqual(got, want) {
		t.Fatalf("namespaces = %#v, want %#v", got, want)
	}
	if connections != 0 {
		t.Fatalf("listing namespaces connected %d times", connections)
	}
}

func TestRemoteCallsReportToolsAndResults(t *testing.T) {
	manager, err := NewManager(Server{Name: "Inventory", Transport: inMemoryTransport(t, inventoryServer())})
	if err != nil {
		t.Fatal(err)
	}
	defer manager.Close()
	remote := manager.Remote(ownerCall, nil, RemoteOptions{})
	defer remote.Release()

	tools, err := remote.Tools(t.Context(), "inventory")
	if err != nil {
		t.Fatal(err)
	}
	wantTools := []RemoteTool{
		{Name: "delete_bucket", Description: "Delete a bucket"},
		{Name: "get_bucket", Description: "Get a bucket", ReadOnly: true},
		{Name: "list_buckets", Description: "List buckets", ReadOnly: true},
	}
	if !reflect.DeepEqual(tools, wantTools) {
		t.Fatalf("tools = %#v, want %#v", tools, wantTools)
	}

	listed, err := remote.Call(t.Context(), "inventory", "list_buckets", nil)
	if err != nil {
		t.Fatal(err)
	}
	want := RemoteResult{Structured: map[string]any{"items": []any{"logs", "media"}}, Text: `{"items":["logs","media"]}`}
	if !reflect.DeepEqual(listed, want) {
		t.Fatalf("list_buckets = %#v, want %#v", listed, want)
	}

	failed, err := remote.Call(t.Context(), "inventory", "get_bucket", map[string]any{})
	if err != nil {
		t.Fatal(err)
	}
	if want := (RemoteResult{Text: "no such bucket", IsError: true}); !reflect.DeepEqual(failed, want) {
		t.Fatalf("get_bucket = %#v, want %#v", failed, want)
	}

	if _, err := remote.Call(t.Context(), "inventory", "missing", nil); err == nil || err.Error() != `tool "missing" was not found in MCP namespace "Inventory"` {
		t.Fatalf("calling a missing tool: %v", err)
	}
	if _, err := remote.Call(t.Context(), "storage", "list_buckets", nil); err == nil || err.Error() != `droids/mcp: unknown namespace "storage"` {
		t.Fatalf("calling a missing namespace: %v", err)
	}
}

func TestDescribeSaysWhetherAToolIsReadOnly(t *testing.T) {
	manager, err := NewManager(Server{Name: "Inventory", Transport: inMemoryTransport(t, inventoryServer())})
	if err != nil {
		t.Fatal(err)
	}
	defer manager.Close()
	for tool, want := range map[string]string{"list_buckets": "list_buckets\nList buckets\n\nRead-only: yes\n\nInput schema:", "delete_bucket": "delete_bucket\nDelete a bucket\n\nRead-only: no\n\nInput schema:"} {
		described, err := manager.namespaces[0].execute(t.Context(), namespaceRequest{Action: "describe", Tool: tool})
		if err != nil {
			t.Fatal(err)
		}
		if got := described.Content[0].(droids.TextContent).Text; !strings.HasPrefix(got, want) {
			t.Fatalf("describe %s = %q, want it to start %q", tool, got, want)
		}
	}
}

// A remote call asks the person whose tool call it runs for, and tells the
// binding while it waits for the answer.
func TestRemoteCallsAskTheCallsUser(t *testing.T) {
	manager, err := NewManager(Server{Name: "booking", Transport: inMemoryTransport(t, elicitingServer(&sync.Map{}))})
	if err != nil {
		t.Fatal(err)
	}
	defer manager.Close()
	var events []string
	manager.SetAsker("conversation_1", func(_ context.Context, call droids.ToolContext, _ droids.Question) (droids.Settlement, error) {
		events = append(events, "asked "+string(call.ToolCallID))
		return answered("2"), nil
	})
	remote := manager.Remote(ownerCall, nil, RemoteOptions{Waiting: func(waiting bool) {
		if waiting {
			events = append(events, "waiting")
		} else {
			events = append(events, "answered")
		}
	}})
	result, err := remote.Call(t.Context(), "booking", "book", nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.Text != `accept {"seats":2}` {
		t.Fatalf("server received %q", result.Text)
	}
	if want := []string{"waiting", "asked " + string(ownerCall.ToolCallID), "answered"}; !reflect.DeepEqual(events, want) {
		t.Fatalf("events = %v, want %v", events, want)
	}

	// Once released, the binding's calls can no longer ask.
	remote.Release()
	events = nil
	result, err = remote.Call(t.Context(), "booking", "book", nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(events) != 0 || result.Text != "cancel null" || len(result.Notes) != 1 {
		t.Fatalf("after release: events %v, result %#v", events, result)
	}
}

// A call without arguments to a tool that requires some says how to pass
// them, without calling the server.
func TestACallWithoutRequiredArgumentsSaysHowToPassThem(t *testing.T) {
	server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "storage", Version: "1"}, nil)
	var calls int
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "delete_bucket"},
		func(_ context.Context, _ *sdkmcp.CallToolRequest, _ struct {
			Name string `json:"name"`
		}) (*sdkmcp.CallToolResult, any, error) {
			calls++
			return &sdkmcp.CallToolResult{Content: []sdkmcp.Content{&sdkmcp.TextContent{Text: "deleted"}}}, nil, nil
		})
	manager, err := NewManager(Server{Name: "storage", Transport: inMemoryTransport(t, server)})
	if err != nil {
		t.Fatal(err)
	}
	defer manager.Close()
	ns := manager.namespaces[0]
	_, err = ns.execute(t.Context(), namespaceRequest{Action: "call", Tool: "delete_bucket"})
	want := `storage.delete_bucket requires the arguments name, but the call has none. Pass them in the arguments field: {"action": "call", "tool": "delete_bucket", "arguments": {"name": ...}}`
	if err == nil || err.Error() != want || calls != 0 {
		t.Fatalf("error = %v, server calls = %d\nwant %s", err, calls, want)
	}
	result, err := ns.execute(t.Context(), namespaceRequest{Action: "call", Tool: "delete_bucket", Arguments: map[string]any{"name": "logs"}})
	if err != nil || result.Content[0].(droids.TextContent).Text != "deleted" {
		t.Fatalf("call with arguments = %#v, %v", result, err)
	}
}
