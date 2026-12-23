package session

import (
	"context"
	"errors"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/alarm"
)

// WithAlarmTools enables the given scheduler's tools for persistent primary sessions.
func WithAlarmTools(tools []droids.AnyTool) ManagerOption {
	return func(options *managerOptions) error {
		options.alarmTools = append([]droids.AnyTool(nil), tools...)
		return nil
	}
}

// WithAlarmDroid loads a persistent session and offers its current droid to
// the scheduler. The ordinary queue follower supervises any admitted turn.
func (m *Manager) WithAlarmDroid(ctx context.Context, id droids.ConversationID, deliver func(*droids.Droid) error) error {
	if err := m.beginAdmission(); err != nil {
		return err
	}
	defer m.endAdmission()
	sessionID := string(id)
	record, err := m.sessionRecord(ctx, sessionID)
	if errors.Is(err, ErrNotFound) {
		return alarm.ErrConversationGone
	}
	if err != nil {
		return err
	}
	if !record.Persistent || record.ArchivedAt != nil {
		return alarm.ErrConversationGone
	}
	loaded, err := m.runtime(ctx, sessionID)
	if errors.Is(err, ErrNotFound) {
		return alarm.ErrConversationGone
	}
	if err != nil {
		return err
	}
	if !loaded.transitionMu.TryRLock() {
		return droids.ErrBusy
	}
	defer loaded.transitionMu.RUnlock()
	if !loaded.admissionMu.TryLock() {
		return droids.ErrBusy
	}
	defer loaded.admissionMu.Unlock()
	if err := m.validateQueueRuntime(sessionID, loaded); err != nil {
		return err
	}
	loaded.mu.Lock()
	defer loaded.mu.Unlock()
	if err := deliver(loaded.droid); err != nil {
		return err
	}
	loaded.refreshFollowUpsLocked(ctx, sessionID, true)
	return nil
}
