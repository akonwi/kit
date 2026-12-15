package session

import "github.com/akonwi/kit/droids"

const (
	// SearchMemoryToolName searches the droid's own earlier messages.
	SearchMemoryToolName = "search_memory"
	// ReadMemoryToolName reads the exact text of the droid's earlier messages.
	ReadMemoryToolName = "read_memory"
)

// memoryTools let a session's droid, or a subagent's, recall its own
// conversation, including what compaction removed from context (ADR 0090).
func memoryTools() []droids.AnyTool {
	return []droids.AnyTool{
		droids.SearchMemoryTool(SearchMemoryToolName),
		droids.ReadMemoryTool(ReadMemoryToolName),
	}
}
