package session

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/bgtask"
	"github.com/akonwi/kit/internal/peer"
	"github.com/akonwi/kit/internal/subagent"
)

// Some boundaries are reactions: Kit makes sure a turn reads them rather than
// leaving them pending on an idle session. Peer messages (ADR 0080),
// subagent posts, background task outcomes and actionable pull-request status
// transitions are reactions. A boundary that arrives when the session can
// start a turn starts one that reads it; otherwise a running turn reads it at
// its next model boundary, and one left unread when a turn, transition or
// runtime load ends starts a turn then. The droid's pending boundaries and
// receipts are their only durable state.

// reactionWakeMaxDelay bounds how long a wake worker waits between attempts
// while its session's admission is held without a running turn, for example
// while it compacts or settles.
const reactionWakeMaxDelay = time.Second

// startReactionTurn records boundary and starts the turn that reads it in
// one droids operation, when loaded can start a turn now and admit, if not
// nil, still holds. It reports false, having recorded nothing, when it can't.
func (m *Manager) startReactionTurn(ctx context.Context, loaded *runtime, sessionID string, boundary droids.BoundaryMessage, admit func() bool) (bool, error) {
	if !loaded.transitionMu.TryRLock() {
		return false, nil
	}
	defer loaded.transitionMu.RUnlock()
	if !loaded.admissionMu.TryLock() {
		return false, nil
	}
	loaded.mu.Lock()
	release := func() {
		loaded.mu.Unlock()
		loaded.admissionMu.Unlock()
	}
	if m.sessionDeleting(sessionID) {
		release()
		return false, peer.ErrDeleting
	}
	if loaded.activeRun != "" || loaded.followUps.Count > 0 || admit != nil && !admit() {
		release()
		return false, nil
	}
	snapshot, err := loaded.droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
	if err != nil {
		release()
		return false, fmt.Errorf("%w: %v", peer.ErrUnavailable, err)
	}
	if snapshot.Active != nil {
		release()
		return false, nil
	}
	subscription, err := loaded.droid.Subscribe(context.Background(), droids.SubscribeOptions{
		After: loaded.eventCursor, IncludeTransient: true, Buffer: 256,
	})
	if err != nil {
		release()
		return false, fmt.Errorf("%w: %v", peer.ErrUnavailable, err)
	}
	if err := m.touchSessionActivity(ctx, sessionID, time.Now().UTC()); err != nil {
		subscription.Close()
		release()
		return false, fmt.Errorf("%w: %v", peer.ErrUnavailable, err)
	}
	handle, err := loaded.droid.ReactTo(ctx, boundary)
	if err != nil {
		subscription.Close()
		if errors.Is(err, droids.ErrDuplicateBoundary) {
			status, statusErr := loaded.droid.BoundaryStatus(context.WithoutCancel(ctx), boundary.ID)
			release()
			return statusErr == nil && status.TurnID != "", nil
		}
		release()
		if errors.Is(err, droids.ErrBusy) {
			return false, nil
		}
		return false, fmt.Errorf("%w: %v", peer.ErrUnavailable, err)
	}
	turnID := string(handle.TurnID())
	events := []NewEvent{{SessionID: sessionID, TurnID: turnID, RunID: turnID, Kind: EventRunStarted, Status: RunStatusRunning}}
	if announced, err := boundaryCreatedEvent(sessionID, boundary, time.Now()); err == nil {
		events = append(events, announced)
	}
	// The droid recorded the message in the turn's history either way. A
	// turn that fails to launch, because the server is stopping, is aborted
	// and leaves it there, so the message counts as delivered.
	_, _ = m.launchAdmittedRunLocked(loaded, sessionID, handle, subscription, true, events)
	return true, nil
}

// wakeReactions makes sure a turn starts for sessionID's pending reactions
// if they would otherwise wait on an idle session. Hooks call it
// when a turn or transition ends and when a runtime loads; it starts at most
// one worker per session.
func (m *Manager) wakeReactions(sessionID string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return
	}
	if worker := m.reactionWakers[sessionID]; worker != nil {
		worker.dirty = true
		return
	}
	if m.reactionWakers == nil {
		m.reactionWakers = make(map[string]*mailboxReactionWorker)
	}
	m.reactionWakers[sessionID] = &mailboxReactionWorker{}
	m.ops.Add(1)
	go m.runReactionWake(sessionID)
}

// wakeReactionsIfPending wakes loaded's session when it may hold unread
// reactions or undelivered task outcomes.
func (m *Manager) wakeReactionsIfPending(loaded *runtime, sessionID string) {
	if loaded.reactionsPending.Load() || loaded.taskOutcomesPending.Load() {
		m.wakeReactions(sessionID)
	}
}

// notePendingReactions records whether a runtime that just loaded holds
// reactions left pending across a restart, and wakes it if so.
func (m *Manager) notePendingReactions(loaded *runtime, sessionID string) {
	loaded.mu.Lock()
	id, err := pendingReaction(context.Background(), loaded.droid, loaded.pullRequestReaction)
	if err == nil && id != "" {
		loaded.reactionsPending.Store(true)
	}
	loaded.mu.Unlock()
	if err == nil && id != "" {
		m.wakeReactions(sessionID)
	}
}

func (m *Manager) runReactionWake(sessionID string) {
	defer m.ops.Done()
	delay := 10 * time.Millisecond
	for {
		// Outcomes of settled background tasks join the pending boundaries
		// first, so the turn this worker starts reads them too.
		retry := m.flushTaskOutcomes(m.mailboxContext, sessionID)
		retry = m.reactToPending(m.mailboxContext, sessionID) || retry
		if !retry {
			m.mu.Lock()
			worker := m.reactionWakers[sessionID]
			if !m.closed && worker != nil && worker.dirty {
				worker.dirty = false
				m.mu.Unlock()
				delay = 10 * time.Millisecond
				continue
			}
			delete(m.reactionWakers, sessionID)
			m.mu.Unlock()
			return
		}
		timer := time.NewTimer(delay)
		select {
		case <-m.mailboxContext.Done():
			timer.Stop()
			m.mu.Lock()
			delete(m.reactionWakers, sessionID)
			m.mu.Unlock()
			return
		case <-timer.C:
		}
		delay = min(delay*2, reactionWakeMaxDelay)
	}
}

// reactToPending starts a reaction turn for sessionID's pending reactions
// when nothing else will read them. It reports whether to try
// again: the session's admission was held without a turn whose end would
// wake it again.
func (m *Manager) reactToPending(ctx context.Context, sessionID string) bool {
	m.mu.Lock()
	loaded := m.runtimes[sessionID]
	deleting := m.deleting[sessionID]
	m.mu.Unlock()
	// An unloaded session is woken when it loads.
	if loaded == nil || deleting || ctx.Err() != nil {
		return false
	}
	loaded.mu.Lock()
	// A running turn reads pending reactions, and its end wakes the session
	// again. A queued follow-up's turn reads them when it starts.
	busy := loaded.activeRun != "" || loaded.followUps.Count > 0
	var pending string
	var err error
	if !busy {
		pending, err = pendingReaction(ctx, loaded.droid, loaded.pullRequestReaction)
		if err == nil && pending == "" {
			loaded.reactionsPending.Store(false)
		}
	}
	loaded.mu.Unlock()
	switch {
	case busy:
		return false
	case err != nil:
		return !errors.Is(err, droids.ErrClosed)
	case pending == "":
		return false
	}
	if !loaded.transitionMu.TryRLock() {
		return true
	}
	defer loaded.transitionMu.RUnlock()
	if !loaded.admissionMu.TryLock() {
		return true
	}
	loaded.mu.Lock()
	release := func() {
		loaded.mu.Unlock()
		loaded.admissionMu.Unlock()
	}
	if m.sessionDeleting(sessionID) || m.refusesWork() {
		release()
		return false
	}
	if loaded.activeRun != "" || loaded.followUps.Count > 0 {
		release()
		return false
	}
	snapshot, err := loaded.droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
	if err != nil {
		release()
		return !errors.Is(err, droids.ErrClosed)
	}
	if snapshot.Active != nil {
		// A turn the droid's queue started is not followed yet.
		release()
		return true
	}
	// A pull-request transition is revalidated at admission.
	if reaction := loaded.pullRequestReaction; reaction != nil && reaction.id == pending && !reaction.admit() {
		release()
		return false
	}
	subscription, err := loaded.droid.Subscribe(context.Background(), droids.SubscribeOptions{
		After: loaded.eventCursor, IncludeTransient: true, Buffer: 256,
	})
	if err != nil {
		release()
		return true
	}
	if err := m.touchSessionActivity(ctx, sessionID, time.Now().UTC()); err != nil {
		subscription.Close()
		release()
		return true
	}
	// The admission key's prefix predates the other reactions; droids keep
	// the key of their last admission, so it stays.
	handle, replayed, err := loaded.droid.React(ctx, "peer:"+pending)
	if err != nil || replayed {
		subscription.Close()
		release()
		// Nothing pending any more is not worth another attempt.
		return err != nil && !errors.Is(err, droids.ErrUnsafeContinuation) && !errors.Is(err, droids.ErrClosed)
	}
	turnID := string(handle.TurnID())
	_, _ = m.launchAdmittedRunLocked(loaded, sessionID, handle, subscription, true, []NewEvent{
		{SessionID: sessionID, TurnID: turnID, RunID: turnID, Kind: EventRunStarted, Status: RunStatusRunning},
	})
	return false
}

// pendingReaction returns the ID of the first reaction pending in droid, or
// "" when none is: a peer message, subagent post or background task outcome,
// or pr's boundary while its transition still holds.
func pendingReaction(ctx context.Context, droid *droids.Droid, pr *pendingPullRequestReaction) (string, error) {
	snapshot, err := droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
	if err != nil {
		return "", err
	}
	for _, pending := range snapshot.Pending.Boundaries {
		if pending.Message.Kind == peer.BoundaryKind || pending.Message.Kind == subagent.PostKind || pending.Message.Kind == bgtask.BoundaryKind ||
			pr != nil && pending.Message.ID == pr.id && pr.admit() {
			return pending.Message.ID, nil
		}
	}
	return "", nil
}
