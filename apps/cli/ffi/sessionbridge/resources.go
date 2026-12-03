package sessionbridge

import (
	"encoding/json"

	protocol "github.com/akonwi/kit/api/contract"
)

// ResourceUpdate names the subscribed resources an MCP server said changed.
type ResourceUpdate struct {
	// BoundaryID is the boundary's ID, which the update keeps while later
	// changes fold into it.
	BoundaryID string
	Server     string
	// URIs are the changed resources, each once.
	URIs []string
	// More counts the further resources that changed beyond URIs.
	More int
}

// Count is how many resources changed.
func (u ResourceUpdate) Count() int {
	return len(u.URIs) + u.More
}

// resourceUpdateBoundary projects an MCP resource update boundary from its
// details. A boundary of another kind, or whose details this client doesn't
// read, has no row. The details name the boundary's source, which must agree.
func resourceUpdateBoundary(id, kind, source string, raw json.RawMessage) (ResourceUpdate, bool) {
	var details protocol.MCPResourceUpdatedDetails
	if kind != protocol.MCPResourceUpdatedBoundaryKind || id == "" || len(raw) == 0 || json.Unmarshal(raw, &details) != nil || details.Validate(source) != nil {
		return ResourceUpdate{}, false
	}
	return ResourceUpdate{BoundaryID: id, Server: details.Server, URIs: details.URIs, More: details.More}, true
}
