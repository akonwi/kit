package session

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/mcp"
	"github.com/akonwi/kit/internal/identifier"
)

// mcp_resources.go tells a session's model which subscribed MCP resources
// changed. Each server has at most one such boundary pending: later updates
// are folded into it until a turn reads it, so updates can't crowd out the
// session's other pending boundaries.

const (
	// maxResourceUpdateURIBytes bounds the URIs one boundary names, so its
	// details stay within what a live event carries. Further resources are
	// only counted.
	maxResourceUpdateURIBytes = 32 << 10
	// resourceUpdateTimeout bounds recording one update.
	resourceUpdateTimeout = 10 * time.Second
)

// attachResourceUpdates sends the resource updates of bundle's MCP servers to
// the session's own conversation. Subagents borrowing the namespaces can't
// subscribe. The receiver only hands the update to a goroutine the session
// manager owns: the MCP manager waits for running receivers as it closes,
// which can happen while the runtime's locks are held.
func (m *Manager) attachResourceUpdates(bundle *RuntimeBundle, sessionID string) {
	manager := bundle.MCP
	if manager == nil {
		return
	}
	manager.SetResourceUpdates(droids.ConversationID(sessionID), func(update mcp.ResourceUpdate) {
		m.resourceUpdatesMu.Lock()
		defer m.resourceUpdatesMu.Unlock()
		if m.resourceUpdatesClosed {
			return
		}
		m.resourceUpdates.Add(1)
		go func() {
			defer m.resourceUpdates.Done()
			m.informResourceUpdate(sessionID, manager, update)
		}()
	})
}

// stopResourceUpdates stops recording resource updates and waits for those
// being recorded.
func (m *Manager) stopResourceUpdates() {
	m.resourceUpdatesMu.Lock()
	m.resourceUpdatesClosed = true
	m.resourceUpdatesMu.Unlock()
	m.resourceUpdates.Wait()
}

// informResourceUpdate records update for the session's model: folded into
// the server's pending update when one is waiting, otherwise as a new one.
// It drops the update when the session isn't loaded, can't take it, or no
// longer runs on from, the MCP manager whose subscription reported it.
func (m *Manager) informResourceUpdate(sessionID string, from *mcp.Manager, update mcp.ResourceUpdate) {
	if m.isClosed() {
		return
	}
	m.mu.Lock()
	loaded := m.runtimes[sessionID]
	m.mu.Unlock()
	if loaded == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), resourceUpdateTimeout)
	defer cancel()
	loaded.transitionMu.RLock()
	defer loaded.transitionMu.RUnlock()
	loaded.mu.Lock()
	defer loaded.mu.Unlock()
	if loaded.bundle.MCP != from {
		return
	}
	droid := loaded.droid
	if pending, accepted, ok := pendingResourceUpdate(ctx, droid, update.Server); ok {
		boundary, err := resourceUpdateBoundary(pending.ID, mergeResourceUpdate(pending.Details, update))
		if err != nil {
			return
		}
		revised, err := droid.ReviseBoundary(ctx, boundary)
		if err != nil {
			return
		}
		if revised {
			publishBoundary(loaded.events, sessionID, boundary, accepted)
			return
		}
	}
	id, err := identifier.New("mcpupdate_")
	if err != nil {
		return
	}
	boundary, err := resourceUpdateBoundary(id, mergeResourceUpdate(contract.MCPResourceUpdatedDetails{Version: 1, Server: update.Server}, update))
	if err != nil {
		return
	}
	// A session with no room for another pending boundary misses this update;
	// the model can still read the resource.
	_ = informBoundary(ctx, droid, loaded.events, sessionID, boundary)
}

// pendingResource is the server's update boundary that no turn has read.
type pendingResource struct {
	ID      string
	Details contract.MCPResourceUpdatedDetails
}

func pendingResourceUpdate(ctx context.Context, droid *droids.Droid, server string) (pendingResource, time.Time, bool) {
	snapshot, err := droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
	if err != nil {
		return pendingResource{}, time.Time{}, false
	}
	for _, pending := range snapshot.Pending.Boundaries {
		message := pending.Message
		if message.Kind != contract.MCPResourceUpdatedBoundaryKind || message.Source != server {
			continue
		}
		var details contract.MCPResourceUpdatedDetails
		if json.Unmarshal(message.Details, &details) != nil || details.Validate(server) != nil {
			continue
		}
		return pendingResource{ID: message.ID, Details: details}, pending.AcceptedAt, true
	}
	return pendingResource{}, time.Time{}, false
}

// mergeResourceUpdate adds update's resources to details, each once, within
// the bounds on what one boundary names.
func mergeResourceUpdate(details contract.MCPResourceUpdatedDetails, update mcp.ResourceUpdate) contract.MCPResourceUpdatedDetails {
	merged := contract.MCPResourceUpdatedDetails{Version: 1, Server: update.Server, More: details.More + update.More}
	seen := make(map[string]struct{}, len(details.URIs)+len(update.URIs))
	size := 0
	for _, uri := range append(append([]string(nil), details.URIs...), update.URIs...) {
		if _, ok := seen[uri]; ok {
			continue
		}
		seen[uri] = struct{}{}
		if len(merged.URIs) >= mcp.MaxUpdatedURIs || size+len(uri) > maxResourceUpdateURIBytes {
			merged.More++
			continue
		}
		size += len(uri)
		merged.URIs = append(merged.URIs, uri)
	}
	return merged
}

// resourceUpdateBoundary is the context the model reads, framed by droids
// as "[mcp_resource_updated from <server>]".
func resourceUpdateBoundary(id string, details contract.MCPResourceUpdatedDetails) (droids.BoundaryMessage, error) {
	if err := details.Validate(details.Server); err != nil {
		return droids.BoundaryMessage{}, err
	}
	encoded, err := droids.EncodeDetails(details)
	if err != nil {
		return droids.BoundaryMessage{}, err
	}
	var text strings.Builder
	fmt.Fprintf(&text, "The %s MCP server says these subscribed resources changed:\n", details.Server)
	for _, uri := range details.URIs {
		fmt.Fprintf(&text, "- %s\n", uri)
	}
	if details.More > 0 {
		fmt.Fprintf(&text, "- and %d more\n", details.More)
	}
	text.WriteString("Read a resource with the server's tool to see what changed.")
	return droids.BoundaryMessage{
		ID: id, Kind: contract.MCPResourceUpdatedBoundaryKind, Source: details.Server,
		Content: []droids.InputContent{droids.TextInput{Text: text.String()}},
		Details: encoded,
	}, nil
}
