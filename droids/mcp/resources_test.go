package mcp

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

var pixel = []byte("\x89PNG\r\n\x1a\nnot really a png")

func resourceServer() *sdkmcp.Server {
	server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "notes", Version: "1"}, nil)
	text := func(uri, mimeType, value string) sdkmcp.ResourceHandler {
		return func(context.Context, *sdkmcp.ReadResourceRequest) (*sdkmcp.ReadResourceResult, error) {
			return &sdkmcp.ReadResourceResult{Contents: []*sdkmcp.ResourceContents{{URI: uri, MIMEType: mimeType, Text: value}}}, nil
		}
	}
	blob := func(uri, mimeType string, value []byte) sdkmcp.ResourceHandler {
		return func(context.Context, *sdkmcp.ReadResourceRequest) (*sdkmcp.ReadResourceResult, error) {
			return &sdkmcp.ReadResourceResult{Contents: []*sdkmcp.ResourceContents{{URI: uri, MIMEType: mimeType, Blob: value}}}, nil
		}
	}
	server.AddResource(&sdkmcp.Resource{URI: "notes://today", Name: "today", Title: "Today's notes", MIMEType: "text/markdown", Description: "What happened today."},
		text("notes://today", "text/markdown", "# Today\nShipped elicitation."))
	server.AddResource(&sdkmcp.Resource{URI: "notes://archive", Name: "archive", MIMEType: "text/plain"},
		text("notes://archive", "text/plain", strings.Repeat("é", 40)))
	server.AddResource(&sdkmcp.Resource{URI: "notes://logo", Name: "logo", MIMEType: "image/png"}, blob("notes://logo", "image/png", pixel))
	server.AddResource(&sdkmcp.Resource{URI: "notes://backup", Name: "backup", MIMEType: "application/zip"}, blob("notes://backup", "application/zip", make([]byte, 2048)))
	server.AddResourceTemplate(&sdkmcp.ResourceTemplate{URITemplate: "notes://day/{date}", Name: "day", Description: "One day's notes."},
		text("notes://day/2026-12-02", "text/plain", "x"))
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "link"}, func(context.Context, *sdkmcp.CallToolRequest, struct{}) (*sdkmcp.CallToolResult, any, error) {
		return &sdkmcp.CallToolResult{Content: []sdkmcp.Content{
			&sdkmcp.ResourceLink{URI: "notes://today", Name: "today", MIMEType: "text/markdown", Description: "What happened today."},
			&sdkmcp.EmbeddedResource{Resource: &sdkmcp.ResourceContents{URI: "notes://inline", MIMEType: "text/plain", Text: "Inline note."}},
		}}, nil, nil
	})
	return server
}

func runNamespace(t *testing.T, manager *Manager, request namespaceRequest) droids.ToolResult {
	t.Helper()
	result, err := manager.namespaces[0].execute(manager.callContext(t.Context(), ownerCall, nil, nil), request)
	if err != nil {
		t.Fatal(err)
	}
	return result
}

func resourceManager(t *testing.T, server *sdkmcp.Server, maxReadBytes int) *Manager {
	t.Helper()
	manager, err := NewManager(Server{Name: "notes", MaxReadBytes: maxReadBytes, Transport: elicitationTransports[0].connect(t, server)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = manager.Close() })
	return manager
}

func texts(t *testing.T, result droids.ToolResult) []string {
	t.Helper()
	var out []string
	for _, content := range result.Content {
		switch content := content.(type) {
		case droids.TextContent:
			out = append(out, content.Text)
		case droids.FileContent:
			out = append(out, "file "+content.MediaType+" "+content.URL)
		default:
			t.Fatalf("unexpected content %T", content)
		}
	}
	return out
}

func TestModelListsResources(t *testing.T) {
	manager := resourceManager(t, resourceServer(), 0)
	got := texts(t, runNamespace(t, manager, namespaceRequest{Action: "resources"}))
	want := []string{strings.Join([]string{
		"notes MCP namespace: 5 resource(s)",
		"",
		"- notes://archive — archive (text/plain)",
		"- notes://backup — backup (application/zip)",
		"- notes://logo — logo (image/png)",
		"- notes://today — Today's notes (text/markdown): What happened today.",
		"- notes://day/{date} — day: One day's notes. (template)",
		"",
		"Read one with action read and its URI. Fill in a template's {placeholders} first.",
	}, "\n")}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("resources =\n%s\nwant\n%s", got[0], want[0])
	}
	got = texts(t, runNamespace(t, manager, namespaceRequest{Action: "resources", Query: "TODAY"}))
	if want := "notes MCP namespace: 1 resource(s)\n\n- notes://today — Today's notes (text/markdown): What happened today.\n\nRead one with action read and its URI. Fill in a template's {placeholders} first."; len(got) != 1 || got[0] != want {
		t.Fatalf("query = %q", got)
	}
}

func TestAServerWithoutResourcesSaysSo(t *testing.T) {
	server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "bare", Version: "1"}, nil)
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "noop"}, func(context.Context, *sdkmcp.CallToolRequest, struct{}) (*sdkmcp.CallToolResult, any, error) {
		return &sdkmcp.CallToolResult{}, nil, nil
	})
	got := texts(t, runNamespace(t, resourceManager(t, server, 0), namespaceRequest{Action: "resources"}))
	if want := []string{"The notes MCP server offers no resources."}; !reflect.DeepEqual(got, want) {
		t.Fatalf("resources = %q", got)
	}
}

func TestModelReadsResources(t *testing.T) {
	// 150 bytes, 64 of them kept for the note: 86 for the archive's header
	// and as many of its 40 two-byte characters as fit.
	manager := resourceManager(t, resourceServer(), 150)
	for _, test := range []struct {
		uri  string
		want []string
	}{
		{"notes://today", []string{"notes://today (text/markdown)\n# Today\nShipped elicitation."}},
		{"notes://archive", []string{"notes://archive (text/plain)\n" + strings.Repeat("é", 28), "[Truncated: a read shows at most 150 bytes.]"}},
		{"notes://logo", []string{"notes://logo (image/png)", "file image/png data:image/png;base64," + base64.StdEncoding.EncodeToString(pixel)}},
		{"notes://backup", []string{"notes://backup (application/zip): binary content, 2048 bytes, not shown."}},
	} {
		t.Run(test.uri, func(t *testing.T) {
			result := runNamespace(t, manager, namespaceRequest{Action: "read", URI: test.uri})
			got := texts(t, result)
			if !reflect.DeepEqual(got, test.want) {
				t.Fatalf("read = %q\nwant %q", got, test.want)
			}
			if test.uri != "notes://logo" {
				if size := len(strings.Join(got, "")); size > 150 {
					t.Fatalf("read shows %d bytes", size)
				}
			}
			var details DiscoveryDetails
			if err := json.Unmarshal(result.Details, &details); err != nil || details != (DiscoveryDetails{Namespace: "notes", Action: "read", URI: test.uri, Count: 1}) {
				t.Fatalf("details = %+v, %v", details, err)
			}
		})
	}
}

func TestToolResultResourcesAreReadable(t *testing.T) {
	got := texts(t, runNamespace(t, resourceManager(t, resourceServer(), 0), namespaceRequest{Action: "call", Tool: "link"}))
	want := []string{
		"Resource link: notes://today — today (text/markdown): What happened today.\nRead it with action read and this URI.",
		"notes://inline (text/plain)\nInline note.",
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("call = %q\nwant %q", got, want)
	}
}

// A 2026-07-28 server's tool list stays cached as long as the server says,
// and an older server's until it says the list changed.
func TestToolListsStayFreshAsLongAsTheServerSays(t *testing.T) {
	for _, test := range []struct {
		transport testTransport
		ttl       int
		requests  int
		stale     time.Duration
	}{
		{elicitationTransports[0], 60_000, 1, time.Minute},
		{elicitationTransports[0], 0, 2, 0},
		{elicitationTransports[0], 7_200_000, 1, 2 * time.Hour},
		{elicitationTransports[2], 0, 1, -1},
	} {
		t.Run(test.transport.name, func(t *testing.T) {
			var requests atomic.Int32
			server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "tools", Version: "1"}, &sdkmcp.ServerOptions{
				SetCacheable: func(_ context.Context, _ sdkmcp.Request, c *sdkmcp.Cacheable) { c.TTLMs = test.ttl },
			})
			server.AddReceivingMiddleware(func(next sdkmcp.MethodHandler) sdkmcp.MethodHandler {
				return func(ctx context.Context, method string, request sdkmcp.Request) (sdkmcp.Result, error) {
					if method == "tools/list" {
						requests.Add(1)
					}
					return next(ctx, method, request)
				}
			})
			sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "noop"}, func(context.Context, *sdkmcp.CallToolRequest, struct{}) (*sdkmcp.CallToolResult, any, error) {
				return &sdkmcp.CallToolResult{}, nil, nil
			})
			manager, err := NewManager(Server{Name: "tools", Transport: test.transport.connect(t, server)})
			if err != nil {
				t.Fatal(err)
			}
			defer manager.Close()
			ns := manager.namespaces[0]
			clock := time.Date(2026, 12, 2, 10, 0, 0, 0, time.UTC)
			ns.now = func() time.Time { return clock }
			runNamespace(t, manager, namespaceRequest{Action: "list"})
			ns.mu.Lock()
			stale := ns.toolsStale
			ns.mu.Unlock()
			if want := clock.Add(test.stale); (test.stale < 0 && !stale.IsZero()) || (test.stale >= 0 && !stale.Equal(want)) {
				t.Fatalf("tools stale at %v", stale)
			}
			clock = clock.Add(time.Second)
			runNamespace(t, manager, namespaceRequest{Action: "list"})
			if got := int(requests.Load()); got != test.requests {
				t.Fatalf("tools/list requests = %d, want %d", got, test.requests)
			}
		})
	}
}

// A server's lists are read across at most maxListPages pages.
func TestListsSpanAtMostMaxListPages(t *testing.T) {
	for _, test := range []struct {
		name, action string
		items        int
		err          string
	}{
		{"tools at the limit", "list", maxListPages, ""},
		{"tools past the limit", "list", maxListPages + 1, `list tools for MCP namespace "paged": the server lists tools across more than 100 pages`},
		{"resources at the limit", "resources", maxListPages, ""},
		{"resources past the limit", "resources", maxListPages + 1, `list resources for MCP namespace "paged": the server lists resources across more than 100 pages`},
	} {
		t.Run(test.name, func(t *testing.T) {
			server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "paged", Version: "1"}, &sdkmcp.ServerOptions{PageSize: 1})
			for index := range test.items {
				name := fmt.Sprintf("item%03d", index)
				if test.action == "list" {
					sdkmcp.AddTool(server, &sdkmcp.Tool{Name: name}, func(context.Context, *sdkmcp.CallToolRequest, struct{}) (*sdkmcp.CallToolResult, any, error) {
						return &sdkmcp.CallToolResult{}, nil, nil
					})
				} else {
					server.AddResource(&sdkmcp.Resource{URI: "paged://" + name, Name: name}, func(context.Context, *sdkmcp.ReadResourceRequest) (*sdkmcp.ReadResourceResult, error) {
						return &sdkmcp.ReadResourceResult{}, nil
					})
				}
			}
			manager, err := NewManager(Server{Name: "paged", Transport: elicitationTransports[0].connect(t, server)})
			if err != nil {
				t.Fatal(err)
			}
			defer manager.Close()
			_, err = manager.namespaces[0].execute(manager.callContext(t.Context(), ownerCall, nil, nil), namespaceRequest{Action: test.action})
			if test.err == "" && err != nil || test.err != "" && (err == nil || err.Error() != test.err) {
				t.Fatalf("error = %v, want %q", err, test.err)
			}
		})
	}
}

// A limit smaller than the room kept for the note shows what fits of it.
func TestATinyReadLimitHolds(t *testing.T) {
	got := texts(t, runNamespace(t, resourceManager(t, resourceServer(), 10), namespaceRequest{Action: "read", URI: "notes://today"}))
	if want := []string{"[Truncated"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("read = %q, want %q", got, want)
	}
}

// A read shows at most maxReadContents contents, and says how many more
// there are within its limit.
func TestAReadShowsAtMostMaxReadContents(t *testing.T) {
	many := make([]*sdkmcp.ResourceContents, maxReadContents+2)
	for index := range many {
		many[index] = &sdkmcp.ResourceContents{URI: "m", Text: "x"}
	}
	got := readContents(many, 1000)
	if len(got) != maxReadContents+1 || got[maxReadContents] != (droids.TextContent{Text: "[2 more contents not shown.]"}) {
		t.Fatalf("read = %#v", got)
	}
	// Entries with nothing to show take no budget, so the note can be all
	// there is; it fits the limit.
	if got := readContents(make([]*sdkmcp.ResourceContents, maxReadContents+2), 10); !reflect.DeepEqual(got, []droids.ResultContent{droids.TextContent{Text: "[2 more co"}}) {
		t.Fatalf("tiny read = %#v", got)
	}
}
