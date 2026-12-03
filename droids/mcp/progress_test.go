package mcp

import (
	"context"
	"fmt"
	"reflect"
	"sync"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

func TestProgressLines(t *testing.T) {
	for _, test := range []struct {
		name      string
		params    sdkmcp.ProgressNotificationParams
		line, key string
	}{
		{"message and total", sdkmcp.ProgressNotificationParams{Message: "Analyzing", Progress: 3, Total: 5}, "Analyzing (3/5)", "Analyzing\x0060%"},
		{"total only", sdkmcp.ProgressNotificationParams{Progress: 0.25, Total: 1}, "0.25/1", "25%"},
		{"past the total", sdkmcp.ProgressNotificationParams{Progress: 7, Total: 5}, "7/5", "100%"},
		{"message only", sdkmcp.ProgressNotificationParams{Message: "Fetching", Progress: 12}, "Fetching", "Fetching"},
		{"progress only", sdkmcp.ProgressNotificationParams{Progress: 12}, "Progress: 12", "12"},
		{"several lines", sdkmcp.ProgressNotificationParams{Message: " Copying\n\tfile 1\r\nfile 2 ", Progress: 1}, "Copying file 1 file 2", "Copying file 1 file 2"},
		{"control characters", sdkmcp.ProgressNotificationParams{Message: "a\x1b[2Kb", Progress: 1}, "a [2Kb", "a [2Kb"},
		{"negative", sdkmcp.ProgressNotificationParams{Message: "x", Progress: -1}, "", ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			params := test.params
			if line, key := progressLine(&params); line != test.line || key != test.key {
				t.Fatalf("progressLine = %q, %q; want %q, %q", line, key, test.line, test.key)
			}
		})
	}
}

type recordedOutput struct {
	mu    sync.Mutex
	lines []string
	added chan struct{}
}

func newRecordedOutput() *recordedOutput {
	return &recordedOutput{added: make(chan struct{}, 64)}
}

func (o *recordedOutput) update(delta droids.ToolResultDelta) {
	o.mu.Lock()
	for _, content := range delta.Content {
		o.lines = append(o.lines, content.(droids.TextContent).Text)
	}
	o.mu.Unlock()
	o.added <- struct{}{}
}

func (o *recordedOutput) written() []string {
	o.mu.Lock()
	defer o.mu.Unlock()
	return append([]string(nil), o.lines...)
}

func notifyProgress(ns *namespace, token, message string, progress, total float64) {
	ns.receiveProgress(context.Background(), &sdkmcp.ProgressNotificationClientRequest{Params: &sdkmcp.ProgressNotificationParams{
		ProgressToken: token, Message: message, Progress: progress, Total: total,
	}})
}

// A burst of progress writes one line; a later one is written once the
// interval has passed and it says something new; none after the call ends.
func TestProgressIsThrottledAndEndsWithTheCall(t *testing.T) {
	manager, err := NewManager(Server{Name: "docs", Transport: func(context.Context) (sdkmcp.Transport, error) { return nil, nil }})
	if err != nil {
		t.Fatal(err)
	}
	ns := manager.namespaces[0]
	clock := time.Date(2026, 12, 2, 10, 0, 0, 0, time.UTC)
	ns.now = func() time.Time { return clock }
	output := newRecordedOutput()
	token, untrack := ns.trackProgress(manager.callContext(t.Context(), ownerCall, output.update, nil))

	for step := 1; step <= 50; step++ {
		notifyProgress(ns, token, fmt.Sprintf("Step %d", step), float64(step), 50)
	}
	clock = clock.Add(progressInterval)
	notifyProgress(ns, token, "Step 50", 50, 50)
	notifyProgress(ns, "another-token", "Elsewhere", 1, 2)
	clock = clock.Add(progressInterval)
	notifyProgress(ns, token, "Done", 50, 50)
	untrack()
	clock = clock.Add(progressInterval)
	notifyProgress(ns, token, "After", 50, 50)

	want := []string{"Step 1 (1/50)\n", "Step 50 (50/50)\n", "Done (50/50)\n"}
	if got := output.written(); !reflect.DeepEqual(got, want) {
		t.Fatalf("lines = %q, want %q", got, want)
	}
}

// A server's progress reaches the call's output at either revision.
func TestServerProgressReachesTheCallsOutput(t *testing.T) {
	for _, transport := range elicitationTransports {
		t.Run(transport.name, func(t *testing.T) {
			release := make(chan struct{})
			server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "slow", Version: "1"}, nil)
			sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "work"}, func(ctx context.Context, request *sdkmcp.CallToolRequest, _ struct{}) (*sdkmcp.CallToolResult, any, error) {
				for step := 1; step <= 20; step++ {
					if err := request.Session.NotifyProgress(ctx, &sdkmcp.ProgressNotificationParams{
						ProgressToken: request.Params.GetProgressToken(), Message: fmt.Sprintf("Step %d", step), Progress: float64(step), Total: 20,
					}); err != nil {
						return nil, nil, err
					}
				}
				select {
				case <-release:
				case <-ctx.Done():
					return nil, nil, ctx.Err()
				}
				return &sdkmcp.CallToolResult{Content: []sdkmcp.Content{&sdkmcp.TextContent{Text: "done"}}}, nil, nil
			})
			manager, err := NewManager(Server{Name: "slow", Transport: transport.connect(t, server)})
			if err != nil {
				t.Fatal(err)
			}
			defer manager.Close()
			ns := manager.namespaces[0]
			clock := time.Date(2026, 12, 2, 10, 0, 0, 0, time.UTC)
			ns.now = func() time.Time { return clock }
			output := newRecordedOutput()
			called := make(chan error, 1)
			go func() {
				_, err := ns.execute(manager.callContext(t.Context(), ownerCall, output.update, nil), namespaceRequest{Action: "call", Tool: "work"})
				called <- err
			}()
			select {
			case <-output.added:
				close(release)
			case <-time.After(10 * time.Second):
				close(release)
				<-called
				t.Fatal("no progress reached the call's output")
			}
			if err := <-called; err != nil {
				t.Fatal(err)
			}
			if got, want := output.written(), []string{"Step 1 (1/20)\n"}; !reflect.DeepEqual(got, want) {
				t.Fatalf("lines = %q, want %q", got, want)
			}
		})
	}
}
