package mcp

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"
	"unicode"

	"github.com/akonwi/kit/droids"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

// subscriptions.go lets the model subscribe to a server's resources and
// hands the application the resources a server says changed.

const (
	// maxSubscriptions bounds the resources one namespace is subscribed to.
	maxSubscriptions = 32
	// MaxUpdatedURIs bounds the resources one ResourceUpdate names. Later
	// resources in the same batch are only counted.
	MaxUpdatedURIs = 100
	// maxURIBytes bounds a resource URI the model subscribes to or a server
	// says changed.
	maxURIBytes = 2 << 10
	// maxCountedURIs bounds the resources beyond MaxUpdatedURIs a batch
	// tells apart while counting them; past it, each update counts.
	maxCountedURIs = 1000
	// resubscribeTimeout bounds renewing a namespace's subscriptions after a
	// reconnect.
	resubscribeTimeout = 30 * time.Second
	// defaultUpdateDelay is how long a namespace collects updates before
	// handing them over, so that a burst becomes one ResourceUpdate.
	defaultUpdateDelay = time.Second
	// defaultRenewEvery is how often a namespace with subscriptions renews
	// them on a 2026-07-28 session, re-opening any whose stream ended.
	defaultRenewEvery = 30 * time.Second
)

// ResourceUpdate names the subscribed resources of one server that changed.
type ResourceUpdate struct {
	// Server is the namespace's name.
	Server string
	// URIs are the changed resources in the order the server reported them,
	// each once, at most MaxUpdatedURIs.
	URIs []string
	// More counts the further resources that changed beyond URIs.
	More int
}

// ResourceUpdates receives a namespace's resource updates. The manager calls
// it from its own goroutine, never while a namespace tool call waits on it,
// and never once Close has begun. Close waits for a receiver already running,
// so a receiver must return promptly and must not wait on anything held while
// the manager closes.
type ResourceUpdates func(ResourceUpdate)

// SetResourceUpdates sets where resource updates go. Only the owner
// conversation's calls may subscribe, so every update belongs to it. Without
// a receiver, subscribe fails.
func (m *Manager) SetResourceUpdates(owner droids.ConversationID, receive ResourceUpdates) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.updatesOwner, m.updates = owner, receive
}

// resourceUpdates returns the receiver of updates, and whether a call in
// conversation may subscribe.
func (m *Manager) resourceUpdates(conversation droids.ConversationID) (ResourceUpdates, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.updates, m.updates != nil && conversation == m.updatesOwner
}

// updateBatch collects one namespace's updates until they are handed over.
type updateBatch struct {
	uris []string
	seen map[string]struct{}
	// counted are the resources beyond uris that more counts.
	counted map[string]struct{}
	more    int
	timer   *time.Timer
}

func (ns *namespace) subscribe(ctx context.Context, uri string) (droids.ToolResult, error) {
	if !validURI(uri) {
		return droids.ToolResult{}, fmt.Errorf("uri must be at most %d bytes with no control characters", maxURIBytes)
	}
	if !ns.canSubscribe(ctx) {
		return droids.ToolResult{}, fmt.Errorf("only the session's own conversation can subscribe to resources")
	}
	session, err := ns.connect(ctx)
	if err != nil {
		return droids.ToolResult{}, err
	}
	if !supportsSubscriptions(session) {
		return droids.ToolResult{}, fmt.Errorf("the %s MCP server doesn't support resource subscriptions", ns.config.Name)
	}
	ns.subscribeMu.Lock()
	defer ns.subscribeMu.Unlock()
	ns.mu.Lock()
	_, subscribed := ns.subscriptions[uri]
	full := len(ns.subscriptions) >= maxSubscriptions
	ns.mu.Unlock()
	if !subscribed {
		if full {
			return droids.ToolResult{}, fmt.Errorf("the %s MCP namespace is already subscribed to %d resources; unsubscribe from one first", ns.config.Name, maxSubscriptions)
		}
		if err := session.Subscribe(ctx, &sdkmcp.SubscribeParams{URI: uri}); err != nil {
			if isConnectionError(err) && ns.invalidateSession(session) && errors.Is(err, ErrAuthenticationChanged) {
				_ = closeSessionBounded(context.Background(), session)
			}
			return droids.ToolResult{}, fmt.Errorf("subscribe to %s on MCP namespace %q: %w", uri, ns.config.Name, err)
		}
		ns.mu.Lock()
		if ns.subscriptions == nil {
			ns.subscriptions = make(map[string]struct{})
		}
		ns.subscriptions[uri] = struct{}{}
		if listensPerResource(session) {
			ns.scheduleRenewalLocked()
		}
		ns.mu.Unlock()
	}
	text := fmt.Sprintf("Subscribed to %s on %s. When it changes, you'll be told at your next step; read it then to see what changed.", uri, ns.config.Name)
	return resourceResult(ns.config.Name, "subscribe", uri, text, 1), nil
}

func (ns *namespace) unsubscribe(ctx context.Context, uri string) (droids.ToolResult, error) {
	if !validURI(uri) {
		return droids.ToolResult{}, fmt.Errorf("uri must be at most %d bytes with no control characters", maxURIBytes)
	}
	if !ns.canSubscribe(ctx) {
		return droids.ToolResult{}, fmt.Errorf("only the session's own conversation can unsubscribe from resources")
	}
	ns.subscribeMu.Lock()
	defer ns.subscribeMu.Unlock()
	ns.mu.Lock()
	_, subscribed := ns.subscriptions[uri]
	session := ns.session
	ns.mu.Unlock()
	if !subscribed {
		return resourceResult(ns.config.Name, "unsubscribe", uri, fmt.Sprintf("Not subscribed to %s on %s.", uri, ns.config.Name), 0), nil
	}
	if session != nil {
		if err := session.Unsubscribe(ctx, &sdkmcp.UnsubscribeParams{URI: uri}); err != nil && !isConnectionError(err) {
			return droids.ToolResult{}, fmt.Errorf("unsubscribe from %s on MCP namespace %q: %w", uri, ns.config.Name, err)
		}
	}
	ns.mu.Lock()
	delete(ns.subscriptions, uri)
	if len(ns.subscriptions) == 0 {
		ns.stopRenewalLocked()
	}
	ns.mu.Unlock()
	return resourceResult(ns.config.Name, "unsubscribe", uri, fmt.Sprintf("Unsubscribed from %s on %s.", uri, ns.config.Name), 1), nil
}

// canSubscribe reports whether the call running in ctx belongs to the
// conversation that receives updates.
func (ns *namespace) canSubscribe(ctx context.Context) bool {
	c, ok := callerIn(ctx)
	if !ok || ns.manager == nil {
		return false
	}
	_, ok = ns.manager.resourceUpdates(c.call.ConversationID)
	return ok
}

// resubscribe renews the namespace's subscriptions on a new session, after a
// reconnect. It doesn't depend on the call that reconnected, which may end
// first. A subscription that isn't renewed, because the server refuses it or
// renewal runs out of time, is dropped, so the model can subscribe again.
func (ns *namespace) resubscribe(session *sdkmcp.ClientSession) {
	ns.subscribeMu.Lock()
	defer ns.subscribeMu.Unlock()
	ns.mu.Lock()
	uris := make([]string, 0, len(ns.subscriptions))
	for uri := range ns.subscriptions {
		uris = append(uris, uri)
	}
	ns.mu.Unlock()
	if len(uris) == 0 {
		return
	}
	slices.Sort(uris)
	ctx, cancel := ns.operationContext(context.Background())
	defer cancel()
	ctx, stop := context.WithTimeout(ctx, resubscribeTimeout)
	defer stop()
	supported := supportsSubscriptions(session)
	for _, uri := range uris {
		if supported && session.Subscribe(ctx, &sdkmcp.SubscribeParams{URI: uri}) == nil {
			continue
		}
		ns.mu.Lock()
		delete(ns.subscriptions, uri)
		ns.mu.Unlock()
	}
	ns.mu.Lock()
	if len(ns.subscriptions) > 0 && listensPerResource(session) {
		ns.scheduleRenewalLocked()
	} else {
		ns.stopRenewalLocked()
	}
	ns.mu.Unlock()
}

// renewSubscriptions re-opens any of the namespace's subscriptions whose
// stream has ended on session. On a 2026-07-28 session each subscription is
// its own subscriptions/listen stream, and go-sdk forgets one that ends
// without telling anyone; subscribing again re-opens it, and does nothing
// while it is open. Older sessions keep subscriptions on the server, so
// there is nothing to renew. Namespace reads and lists renew, as does a
// timer while subscriptions exist.
func (ns *namespace) renewSubscriptions(session *sdkmcp.ClientSession) {
	if session == nil || !listensPerResource(session) {
		return
	}
	ns.mu.Lock()
	if ns.closed || len(ns.subscriptions) == 0 {
		ns.mu.Unlock()
		return
	}
	ns.renewals.Add(1)
	ns.mu.Unlock()
	defer ns.renewals.Done()
	// Holding subscribeMu keeps a renewal from re-opening a subscription
	// being dropped.
	ns.subscribeMu.Lock()
	defer ns.subscribeMu.Unlock()
	ns.mu.Lock()
	if ns.closed || ns.session != session {
		ns.mu.Unlock()
		return
	}
	uris := make([]string, 0, len(ns.subscriptions))
	for uri := range ns.subscriptions {
		uris = append(uris, uri)
	}
	ns.mu.Unlock()
	slices.Sort(uris)
	ctx, cancel := ns.operationContext(context.Background())
	defer cancel()
	for _, uri := range uris {
		// Subscribe only starts the stream on this protocol, so it fails
		// only for an empty URI, which a subscription never has.
		_ = session.Subscribe(ctx, &sdkmcp.SubscribeParams{URI: uri})
	}
}

// scheduleRenewalLocked starts the renewal timer unless it is running.
// ns.mu must be held.
func (ns *namespace) scheduleRenewalLocked() {
	if ns.renewTimer != nil || ns.closed {
		return
	}
	every := ns.renewEvery
	if every <= 0 {
		every = defaultRenewEvery
	}
	ns.renewTimer = time.AfterFunc(every, ns.renewOnTimer)
}

// stopRenewalLocked stops the renewal timer. ns.mu must be held.
func (ns *namespace) stopRenewalLocked() {
	if ns.renewTimer != nil {
		ns.renewTimer.Stop()
		ns.renewTimer = nil
	}
}

// renewOnTimer renews the subscriptions on the current session and runs
// the timer again while any remain. Without a session it stops: the next
// connection renews them and starts the timer.
func (ns *namespace) renewOnTimer() {
	ns.mu.Lock()
	ns.renewTimer = nil
	session := ns.session
	if ns.closed || len(ns.subscriptions) == 0 || session == nil || !listensPerResource(session) {
		ns.mu.Unlock()
		return
	}
	ns.mu.Unlock()
	ns.renewSubscriptions(session)
	ns.mu.Lock()
	if len(ns.subscriptions) > 0 && ns.session == session {
		ns.scheduleRenewalLocked()
	}
	ns.mu.Unlock()
}

// receiveResourceUpdate collects an update to a subscribed resource, or to
// one beneath it, and hands the batch over once the update delay passes.
func (ns *namespace) receiveResourceUpdate(_ context.Context, request *sdkmcp.ResourceUpdatedNotificationRequest) {
	if request == nil || request.Params == nil || !validURI(request.Params.URI) {
		return
	}
	uri := request.Params.URI
	ns.mu.Lock()
	defer ns.mu.Unlock()
	if ns.closed || !ns.subscribedTo(uri) {
		return
	}
	if ns.pendingUpdates == nil {
		ns.pendingUpdates = &updateBatch{seen: make(map[string]struct{}), counted: make(map[string]struct{})}
	}
	batch := ns.pendingUpdates
	_, seen := batch.seen[uri]
	_, counted := batch.counted[uri]
	switch {
	case seen || counted:
	case len(batch.uris) < MaxUpdatedURIs:
		batch.seen[uri] = struct{}{}
		batch.uris = append(batch.uris, uri)
	case len(batch.counted) < maxCountedURIs:
		batch.counted[uri] = struct{}{}
		batch.more++
	default:
		batch.more++
	}
	if batch.timer == nil {
		delay := ns.updateDelay
		if delay <= 0 {
			delay = defaultUpdateDelay
		}
		batch.timer = time.AfterFunc(delay, ns.flushResourceUpdates)
	}
}

// subscribedTo reports whether uri is a subscribed resource or lies beneath
// one, which a server may report instead. ns.mu must be held.
func (ns *namespace) subscribedTo(uri string) bool {
	if _, ok := ns.subscriptions[uri]; ok {
		return true
	}
	for subscribed := range ns.subscriptions {
		if strings.HasPrefix(uri, strings.TrimSuffix(subscribed, "/")+"/") {
			return true
		}
	}
	return false
}

// flushResourceUpdates hands the collected updates to the receiver.
func (ns *namespace) flushResourceUpdates() {
	ns.mu.Lock()
	batch := ns.pendingUpdates
	ns.pendingUpdates = nil
	closed := ns.closed
	ns.mu.Unlock()
	if closed || batch == nil || len(batch.uris) == 0 || ns.manager == nil {
		return
	}
	m := ns.manager
	m.mu.Lock()
	receive := m.updates
	if receive == nil || m.closed {
		m.mu.Unlock()
		return
	}
	m.deliveries.Add(1)
	m.mu.Unlock()
	defer m.deliveries.Done()
	receive(ResourceUpdate{Server: ns.config.Name, URIs: batch.uris, More: batch.more})
}

// dropSubscriptions forgets the namespace's subscriptions and any updates not
// yet handed over. ns.mu must be held.
func (ns *namespace) dropSubscriptionsLocked() {
	ns.subscriptions = nil
	ns.stopRenewalLocked()
	if ns.pendingUpdates != nil && ns.pendingUpdates.timer != nil {
		ns.pendingUpdates.timer.Stop()
	}
	ns.pendingUpdates = nil
}

func supportsSubscriptions(session *sdkmcp.ClientSession) bool {
	result := session.InitializeResult()
	return result != nil && result.Capabilities != nil && result.Capabilities.Resources != nil && result.Capabilities.Resources.Subscribe
}

// listensPerResource reports whether session subscribes to each resource
// with its own subscriptions/listen stream, as from protocol 2026-07-28.
func listensPerResource(session *sdkmcp.ClientSession) bool {
	return declaresFreshness(session)
}

func validURI(uri string) bool {
	return strings.TrimSpace(uri) != "" && len(uri) <= maxURIBytes && strings.IndexFunc(uri, unicode.IsControl) < 0
}

func resourceResult(namespace, action, uri, text string, count int) droids.ToolResult {
	details, _ := droids.EncodeDetails(DiscoveryDetails{Namespace: namespace, Action: action, URI: uri, Count: count})
	return droids.ToolResult{Content: []droids.ResultContent{droids.TextContent{Text: text}}, Details: details}
}
