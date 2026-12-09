package subagent

import "fmt"

// Limits bounds durable subagent queueing. The supervisor does not cap how
// many children run at once: each child conversation runs at most one task at
// a time, and every eligible task is claimed as soon as it is queued.
type Limits struct {
	PerConversationQueue int
	PerSessionQueue      int
	GlobalQueue          int
}

// DefaultLimits returns the centrally defined queue limits.
func DefaultLimits() Limits {
	return Limits{PerConversationQueue: 16, PerSessionQueue: 64, GlobalQueue: 256}
}

// Validate checks that limits are positive and internally coherent.
func (l Limits) Validate() error {
	if l.PerConversationQueue < 1 || l.PerSessionQueue < 1 || l.GlobalQueue < 1 {
		return fmt.Errorf("subagent limits must be positive")
	}
	if l.PerConversationQueue > l.PerSessionQueue || l.PerSessionQueue > l.GlobalQueue {
		return fmt.Errorf("subagent queue limits are not ordered conversation <= session <= global")
	}
	return nil
}
