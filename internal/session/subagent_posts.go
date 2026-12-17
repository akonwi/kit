package session

import (
	"context"

	"github.com/akonwi/kit/internal/subagent"
)

// PostToSubagentParent delivers a message from a bound child to its owning
// conversation. The supervisor holds the owner's deletion gate for the call.
func (m *Manager) PostToSubagentParent(ctx context.Context, child subagent.Conversation, post subagent.Post, text string) (subagent.PostResult, error) {
	if err := m.beginAdmission(); err != nil {
		return subagent.PostResult{}, err
	}
	defer m.endAdmission()
	owner := child.OwnerSessionID
	record, err := m.store.GetSession(ctx, owner)
	if err != nil {
		return subagent.PostResult{}, err
	}
	if !record.Persistent || record.ArchivedAt != nil {
		return subagent.PostResult{}, subagent.ErrNotFound
	}
	loaded, err := m.runtime(ctx, owner)
	if err != nil {
		return subagent.PostResult{}, err
	}
	boundary, err := post.Boundary(text)
	if err != nil {
		return subagent.PostResult{}, err
	}
	started, err := m.startPeerMessageTurn(ctx, loaded, owner, boundary, nil)
	if err != nil {
		return subagent.PostResult{}, err
	}
	if started {
		return subagent.PostResult{MessageID: post.ID, Delivery: "started"}, nil
	}
	if err := m.informPeerMessage(ctx, loaded, owner, boundary); err != nil {
		return subagent.PostResult{}, err
	}
	return subagent.PostResult{MessageID: post.ID, Delivery: "pending"}, nil
}
