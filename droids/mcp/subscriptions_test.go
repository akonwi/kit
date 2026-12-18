package mcp

import (
	"context"
	"fmt"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

// subscribableServer serves notes:// resources and reports each subscribe
// and unsubscribe it handles on changes.
func subscribableServer(changes chan<- string) *sdkmcp.Server {
	server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "notes", Version: "1"}, &sdkmcp.ServerOptions{
		SubscribeHandler: func(_ context.Context, request *sdkmcp.SubscribeRequest) error {
			changes <- "subscribe " + request.Params.URI
			return nil
		},
		UnsubscribeHandler: func(_ context.Context, request *sdkmcp.UnsubscribeRequest) error {
			changes <- "unsubscribe " + request.Params.URI
			return nil
		},
	})
	server.AddResource(&sdkmcp.Resource{URI: "notes://today", Name: "today", MIMEType: "text/plain"},
		func(context.Context, *sdkmcp.ReadResourceRequest) (*sdkmcp.ReadResourceResult, error) {
			return &sdkmcp.ReadResourceResult{Contents: []*sdkmcp.ResourceContents{{URI: "notes://today", Text: "Shipped."}}}, nil
		})
	return server
}

// acknowledgedListens reports each resource the server acknowledges a
// subscriptions/listen for. The server registers a listen's subscription only
// after its SubscribeHandler returns and acknowledges the listen once it has,
// so an update sent before the acknowledgement can reach no subscriber. It
// never holds up the server: what doesn't fit in the channel is dropped.
func acknowledgedListens(server *sdkmcp.Server) <-chan string {
	acknowledged := make(chan string, 8)
	server.AddSendingMiddleware(func(next sdkmcp.MethodHandler) sdkmcp.MethodHandler {
		return func(ctx context.Context, method string, request sdkmcp.Request) (sdkmcp.Result, error) {
			result, err := next(ctx, method, request)
			if params, ok := request.GetParams().(*sdkmcp.SubscriptionsAcknowledgedParams); ok && err == nil {
				for _, uri := range params.Notifications.ResourceSubscriptions {
					select {
					case acknowledged <- uri:
					default:
					}
				}
			}
			return result, err
		}
	})
	return acknowledged
}

// awaitAcknowledged waits until the server has acknowledged a listen for uri.
func awaitAcknowledged(t *testing.T, acknowledged <-chan string, uri string) {
	t.Helper()
	for receive(t, acknowledged) != uri {
	}
}

func receive[T any](t *testing.T, from <-chan T) T {
	t.Helper()
	select {
	case value := <-from:
		return value
	case <-time.After(5 * time.Second):
		t.Fatal("timed out")
		panic("unreachable")
	}
}

// The model subscribes to a resource. The server's updates to it reach the
// receiver as one batch naming it once; updates after unsubscribing don't.
func TestSubscribedResourceUpdatesReachTheReceiver(t *testing.T) {
	for _, transport := range elicitationTransports {
		t.Run(transport.name, func(t *testing.T) {
			changes := make(chan string, 8)
			server := subscribableServer(changes)
			acknowledged := acknowledgedListens(server)
			manager, err := NewManager(Server{Name: "notes", Transport: transport.connect(t, server)})
			if err != nil {
				t.Fatal(err)
			}
			defer manager.Close()
			manager.namespaces[0].updateDelay = 50 * time.Millisecond
			updates := make(chan ResourceUpdate, 4)
			manager.SetResourceUpdates("conversation_1", func(update ResourceUpdate) { updates <- update })

			result := runNamespace(t, manager, namespaceRequest{Action: "subscribe", URI: "notes://today"})
			if got := texts(t, result); !reflect.DeepEqual(got, []string{"Subscribed to notes://today on notes. When it changes, you'll be told at your next step; read it then to see what changed."}) {
				t.Fatalf("subscribe = %q", got)
			}
			if got := receive(t, changes); got != "subscribe notes://today" {
				t.Fatalf("server saw %q", got)
			}
			// Revisions after 2025-11-25 subscribe through a listen, which
			// Subscribe doesn't wait for the server to register.
			if transport.revision != "2025-11-25" {
				awaitAcknowledged(t, acknowledged, "notes://today")
			}
			for _, uri := range []string{"notes://today", "notes://today"} {
				if err := server.ResourceUpdated(t.Context(), &sdkmcp.ResourceUpdatedNotificationParams{URI: uri}); err != nil {
					t.Fatal(err)
				}
			}
			want := ResourceUpdate{Server: "notes", URIs: []string{"notes://today"}}
			if got := receive(t, updates); !reflect.DeepEqual(got, want) {
				t.Fatalf("update = %+v, want %+v", got, want)
			}

			result = runNamespace(t, manager, namespaceRequest{Action: "unsubscribe", URI: "notes://today"})
			if got := texts(t, result); !reflect.DeepEqual(got, []string{"Unsubscribed from notes://today on notes."}) {
				t.Fatalf("unsubscribe = %q", got)
			}
			if got := receive(t, changes); got != "unsubscribe notes://today" {
				t.Fatalf("server saw %q", got)
			}
			if err := server.ResourceUpdated(t.Context(), &sdkmcp.ResourceUpdatedNotificationParams{URI: "notes://today"}); err != nil {
				t.Fatal(err)
			}
			select {
			case update := <-updates:
				t.Fatalf("update after unsubscribing: %+v", update)
			case <-time.After(200 * time.Millisecond):
			}
		})
	}
}

// Only the conversation that receives updates subscribes, and only to a
// server that supports it, within the namespace's bound.
func TestSubscribeRefusals(t *testing.T) {
	changes := make(chan string, 64)
	manager := resourceManager(t, subscribableServer(changes), 0)
	subscribe := func(call droids.ToolContext, uri string) error {
		_, err := manager.namespaces[0].execute(manager.callContext(t.Context(), call, nil, nil), namespaceRequest{Action: "subscribe", URI: uri})
		return err
	}
	expect := func(err error, want string) {
		t.Helper()
		if err == nil || err.Error() != want {
			t.Fatalf("error = %v, want %q", err, want)
		}
	}
	expect(subscribe(ownerCall, "notes://today"), "only the session's own conversation can subscribe to resources")
	manager.SetResourceUpdates("conversation_1", func(ResourceUpdate) {})
	expect(subscribe(droids.ToolContext{ConversationID: "subagent_1", TurnID: "turn_1", ToolCallID: "call_1"}, "notes://today"),
		"only the session's own conversation can subscribe to resources")
	_, err := manager.namespaces[0].execute(manager.callContext(t.Context(), droids.ToolContext{ConversationID: "subagent_1", TurnID: "turn_1", ToolCallID: "call_1"}, nil, nil),
		namespaceRequest{Action: "unsubscribe", URI: "notes://today"})
	expect(err, "only the session's own conversation can unsubscribe from resources")
	expect(subscribe(ownerCall, "notes://to\nday"), "uri must be at most 2048 bytes with no control characters")
	expect(subscribe(ownerCall, ""), "uri must be at most 2048 bytes with no control characters")

	ns := manager.namespaces[0]
	ns.mu.Lock()
	ns.subscriptions = map[string]struct{}{}
	for index := range maxSubscriptions {
		ns.subscriptions[fmt.Sprintf("notes://day/%d", index)] = struct{}{}
	}
	ns.mu.Unlock()
	expect(subscribe(ownerCall, "notes://today"), "the notes MCP namespace is already subscribed to 32 resources; unsubscribe from one first")
	if err := subscribe(ownerCall, "notes://day/3"); err != nil {
		t.Fatalf("subscribing again to a subscribed resource: %v", err)
	}

	plain := resourceManager(t, resourceServer(), 0)
	plain.SetResourceUpdates("conversation_1", func(ResourceUpdate) {})
	_, err = plain.namespaces[0].execute(plain.callContext(t.Context(), ownerCall, nil, nil), namespaceRequest{Action: "subscribe", URI: "notes://today"})
	expect(err, "the notes MCP server doesn't support resource subscriptions")
}

// A batch names updates to a subscribed resource and those beneath it, at
// most MaxUpdatedURIs of them, and counts the rest. Others are dropped.
func TestResourceUpdatesAreBounded(t *testing.T) {
	updates := make(chan ResourceUpdate, 1)
	manager, err := NewManager(Server{Name: "logs", Transport: func(context.Context) (sdkmcp.Transport, error) { return nil, nil }})
	if err != nil {
		t.Fatal(err)
	}
	defer manager.Close()
	manager.SetResourceUpdates("conversation_1", func(update ResourceUpdate) { updates <- update })
	ns := manager.namespaces[0]
	ns.updateDelay = 50 * time.Millisecond
	ns.subscriptions = map[string]struct{}{"logs://tail": {}}
	var want []string
	for index := range MaxUpdatedURIs + 5 {
		uri := fmt.Sprintf("logs://tail/%03d", index)
		if index < MaxUpdatedURIs {
			want = append(want, uri)
		}
		for range 2 {
			ns.receiveResourceUpdate(t.Context(), &sdkmcp.ResourceUpdatedNotificationRequest{Params: &sdkmcp.ResourceUpdatedNotificationParams{URI: uri}})
		}
	}
	for _, uri := range []string{"logs://tailing", "logs://other", "logs://tail/" + strings.Repeat("x", maxURIBytes)} {
		ns.receiveResourceUpdate(t.Context(), &sdkmcp.ResourceUpdatedNotificationRequest{Params: &sdkmcp.ResourceUpdatedNotificationParams{URI: uri}})
	}
	got := receive(t, updates)
	if !reflect.DeepEqual(got.URIs, want) || got.More != 5 {
		t.Fatalf("update names %d resources and %d more", len(got.URIs), got.More)
	}
}

// Closing the manager drops updates it hasn't handed over.
func TestClosingDropsPendingUpdates(t *testing.T) {
	var mu sync.Mutex
	var received []ResourceUpdate
	manager, err := NewManager(Server{Name: "logs", Transport: func(context.Context) (sdkmcp.Transport, error) { return nil, nil }})
	if err != nil {
		t.Fatal(err)
	}
	manager.SetResourceUpdates("conversation_1", func(update ResourceUpdate) {
		mu.Lock()
		received = append(received, update)
		mu.Unlock()
	})
	ns := manager.namespaces[0]
	ns.updateDelay = 20 * time.Millisecond
	ns.subscriptions = map[string]struct{}{"logs://tail": {}}
	ns.receiveResourceUpdate(t.Context(), &sdkmcp.ResourceUpdatedNotificationRequest{Params: &sdkmcp.ResourceUpdatedNotificationParams{URI: "logs://tail"}})
	if err := manager.Close(); err != nil {
		t.Fatal(err)
	}
	time.Sleep(60 * time.Millisecond)
	mu.Lock()
	defer mu.Unlock()
	if len(received) != 0 {
		t.Fatalf("received %+v after close", received)
	}
}

// Every Close waits for a receiver already running, so none outlives the
// manager.
func TestCloseWaitsForARunningReceiver(t *testing.T) {
	entered := make(chan struct{})
	release := make(chan struct{})
	manager, err := NewManager(Server{Name: "logs", Transport: func(context.Context) (sdkmcp.Transport, error) { return nil, nil }})
	if err != nil {
		t.Fatal(err)
	}
	manager.SetResourceUpdates("conversation_1", func(ResourceUpdate) {
		close(entered)
		<-release
	})
	ns := manager.namespaces[0]
	ns.updateDelay = time.Millisecond
	ns.subscriptions = map[string]struct{}{"logs://tail": {}}
	ns.receiveResourceUpdate(t.Context(), &sdkmcp.ResourceUpdatedNotificationRequest{Params: &sdkmcp.ResourceUpdatedNotificationParams{URI: "logs://tail"}})
	receive(t, entered)
	closed := make(chan error, 2)
	go func() { closed <- manager.Close() }()
	go func() { closed <- manager.Close() }()
	select {
	case err := <-closed:
		t.Fatalf("Close returned %v while the receiver ran", err)
	case <-time.After(50 * time.Millisecond):
	}
	close(release)
	for range 2 {
		if err := receive(t, closed); err != nil {
			t.Fatal(err)
		}
	}
}

// A reconnect renews the namespace's subscriptions on the new session.
func TestReconnectingRenewsSubscriptions(t *testing.T) {
	changes := make(chan string, 8)
	manager := resourceManager(t, subscribableServer(changes), 0)
	manager.SetResourceUpdates("conversation_1", func(ResourceUpdate) {})
	runNamespace(t, manager, namespaceRequest{Action: "subscribe", URI: "notes://today"})
	if got := receive(t, changes); got != "subscribe notes://today" {
		t.Fatalf("server saw %q", got)
	}
	ns := manager.namespaces[0]
	ns.mu.Lock()
	session := ns.session
	ns.mu.Unlock()
	ns.invalidateSession(session)
	_ = session.Close()
	runNamespace(t, manager, namespaceRequest{Action: "read", URI: "notes://today"})
	// The server may first end the closed session's subscription.
	got := receive(t, changes)
	if got == "unsubscribe notes://today" {
		got = receive(t, changes)
	}
	if got != "subscribe notes://today" {
		t.Fatalf("server saw %q after reconnecting", got)
	}
}

// flakyServer serves notes:// resources and refuses the first refusals
// subscriptions, reporting each subscribe it handles on changes.
func flakyServer(changes chan<- string, refusals int) *sdkmcp.Server {
	var mu sync.Mutex
	server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "notes", Version: "1"}, &sdkmcp.ServerOptions{
		SubscribeHandler: func(_ context.Context, request *sdkmcp.SubscribeRequest) error {
			mu.Lock()
			refuse := refusals > 0
			refusals--
			mu.Unlock()
			if refuse {
				changes <- "refuse " + request.Params.URI
				return fmt.Errorf("not now")
			}
			changes <- "subscribe " + request.Params.URI
			return nil
		},
		UnsubscribeHandler: func(context.Context, *sdkmcp.UnsubscribeRequest) error { return nil },
	})
	server.AddResource(&sdkmcp.Resource{URI: "notes://today", Name: "today", MIMEType: "text/plain"},
		func(context.Context, *sdkmcp.ReadResourceRequest) (*sdkmcp.ReadResourceResult, error) {
			return &sdkmcp.ReadResourceResult{Contents: []*sdkmcp.ResourceContents{{URI: "notes://today", Text: "Shipped."}}}, nil
		})
	return server
}

// A subscription whose stream ended is re-opened by the renewal timer, and
// updates reach the receiver again.
func TestRenewalReopensAnEndedSubscription(t *testing.T) {
	changes := make(chan string, 16)
	server := flakyServer(changes, 1)
	manager := resourceManager(t, server, 0)
	ns := manager.namespaces[0]
	ns.updateDelay = 10 * time.Millisecond
	ns.renewEvery = 50 * time.Millisecond
	updates := make(chan ResourceUpdate, 4)
	manager.SetResourceUpdates("conversation_1", func(update ResourceUpdate) { updates <- update })
	runNamespace(t, manager, namespaceRequest{Action: "subscribe", URI: "notes://today"})
	if got := receive(t, changes); got != "refuse notes://today" {
		t.Fatalf("server saw %q", got)
	}
	if got := receive(t, changes); got != "subscribe notes://today" {
		t.Fatalf("server saw %q after renewal", got)
	}
	// An open subscription isn't opened again.
	select {
	case got := <-changes:
		t.Fatalf("server saw %q while the subscription was open", got)
	case <-time.After(200 * time.Millisecond):
	}
	if err := server.ResourceUpdated(t.Context(), &sdkmcp.ResourceUpdatedNotificationParams{URI: "notes://today"}); err != nil {
		t.Fatal(err)
	}
	if got, want := receive(t, updates), (ResourceUpdate{Server: "notes", URIs: []string{"notes://today"}}); !reflect.DeepEqual(got, want) {
		t.Fatalf("update = %+v, want %+v", got, want)
	}
}

// Reading through the namespace re-opens an ended subscription at once.
func TestReadingReopensAnEndedSubscription(t *testing.T) {
	changes := make(chan string, 16)
	manager := resourceManager(t, flakyServer(changes, 1), 0)
	manager.namespaces[0].renewEvery = time.Hour
	manager.SetResourceUpdates("conversation_1", func(ResourceUpdate) {})
	runNamespace(t, manager, namespaceRequest{Action: "subscribe", URI: "notes://today"})
	if got := receive(t, changes); got != "refuse notes://today" {
		t.Fatalf("server saw %q", got)
	}
	// go-sdk forgets the subscription after the refusal arrives; a read
	// before then finds it open.
	deadline := time.Now().Add(5 * time.Second)
	for {
		runNamespace(t, manager, namespaceRequest{Action: "read", URI: "notes://today"})
		select {
		case got := <-changes:
			if got != "subscribe notes://today" {
				t.Fatalf("server saw %q after reading", got)
			}
			return
		case <-time.After(20 * time.Millisecond):
		}
		if time.Now().After(deadline) {
			t.Fatal("reading didn't re-open the subscription")
		}
	}
}

// Unsubscribing from the last resource, logging out, and closing stop the
// renewal timer.
func TestRenewalStopsWithoutSubscriptions(t *testing.T) {
	changes := make(chan string, 16)
	manager := resourceManager(t, subscribableServer(changes), 0)
	ns := manager.namespaces[0]
	ns.renewEvery = time.Hour
	manager.SetResourceUpdates("conversation_1", func(ResourceUpdate) {})
	renewing := func() bool {
		ns.mu.Lock()
		defer ns.mu.Unlock()
		return ns.renewTimer != nil
	}
	runNamespace(t, manager, namespaceRequest{Action: "subscribe", URI: "notes://today"})
	if !renewing() {
		t.Fatal("no renewal after subscribing")
	}
	runNamespace(t, manager, namespaceRequest{Action: "unsubscribe", URI: "notes://today"})
	if renewing() {
		t.Fatal("renewal after unsubscribing from the last resource")
	}
	runNamespace(t, manager, namespaceRequest{Action: "subscribe", URI: "notes://today"})
	if err := manager.Close(); err != nil {
		t.Fatal(err)
	}
	if renewing() {
		t.Fatal("renewal after closing")
	}
}

// A session before 2026-07-28 keeps subscriptions on the server, so nothing
// renews them.
func TestOlderSessionsDontRenew(t *testing.T) {
	changes := make(chan string, 16)
	manager, err := NewManager(Server{Name: "notes", Transport: elicitationTransports[2].connect(t, subscribableServer(changes))})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = manager.Close() })
	ns := manager.namespaces[0]
	ns.renewEvery = 10 * time.Millisecond
	manager.SetResourceUpdates("conversation_1", func(ResourceUpdate) {})
	runNamespace(t, manager, namespaceRequest{Action: "subscribe", URI: "notes://today"})
	if got := receive(t, changes); got != "subscribe notes://today" {
		t.Fatalf("server saw %q", got)
	}
	runNamespace(t, manager, namespaceRequest{Action: "read", URI: "notes://today"})
	select {
	case got := <-changes:
		t.Fatalf("server saw %q", got)
	case <-time.After(150 * time.Millisecond):
	}
	ns.mu.Lock()
	defer ns.mu.Unlock()
	if ns.renewTimer != nil {
		t.Fatal("renewal timer on an older session")
	}
}
