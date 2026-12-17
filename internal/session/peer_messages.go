package session

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/bgtask"
	"github.com/akonwi/kit/internal/identifier"
	"github.com/akonwi/kit/internal/peer"
	"github.com/akonwi/kit/internal/subagent"
)

// A peer message is a context boundary in the recipient's droid (ADR 0080).
// The droid's pending boundaries and receipts are its only durable state: a
// running turn reads pending boundaries at its next model boundary, and any
// turn reads them when it starts. Kit starts a reaction turn when a message
// would otherwise wait on an idle session.

// peerWakeMaxDelay bounds how long a wake worker waits between attempts while
// its session's admission is held without a running turn, for example while
// it compacts or settles.
const peerWakeMaxDelay = time.Second

// SendPeerMessage delivers text from sender to recipient before it returns.
// It starts a turn when the recipient can start one now, and otherwise leaves
// the message pending in the recipient's droid. It never waits for the
// recipient's admission: the sending turn holds its own, and two sessions
// messaging each other would otherwise deadlock.
func (m *Manager) SendPeerMessage(ctx context.Context, sender string, call droids.ToolContext, recipient, text, inReplyTo string) (peer.Message, error) {
	if err := m.beginAdmission(); err != nil {
		return peer.Message{}, peer.ErrUnavailable
	}
	defer m.endAdmission()
	if call.TurnID == "" || call.ToolCallID == "" {
		return peer.Message{}, fmt.Errorf("%w: the send has no tool call identity", peer.ErrInvalid)
	}
	if err := validatePeerMessage(sender, recipient, text, inReplyTo); err != nil {
		return peer.Message{}, err
	}
	senderRecord, err := m.store.GetSession(ctx, sender)
	if err != nil {
		return peer.Message{}, fmt.Errorf("%w: sender: %v", peer.ErrUnavailable, err)
	}
	record, err := m.store.GetSession(ctx, recipient)
	switch {
	case errors.Is(err, ErrNotFound):
		return peer.Message{}, peer.ErrNotFound
	case err != nil:
		return peer.Message{}, fmt.Errorf("%w: %v", peer.ErrUnavailable, err)
	case !record.Persistent:
		return peer.Message{}, peer.ErrNotFound
	case record.ArchivedAt != nil:
		return peer.Message{}, peer.ErrArchived
	}
	if err := m.beginPeerDelivery(sender, recipient); err != nil {
		return peer.Message{}, err
	}
	defer m.endPeerDelivery(sender, recipient)
	loaded, err := m.runtime(ctx, recipient)
	switch {
	case errors.Is(err, ErrDeleteBusy):
		return peer.Message{}, peer.ErrDeleting
	case errors.Is(err, ErrNotFound):
		return peer.Message{}, peer.ErrNotFound
	case err != nil:
		return peer.Message{}, fmt.Errorf("%w: %v", peer.ErrUnavailable, err)
	}
	message := peer.Message{ID: peer.MessageID(sender, call), RecipientSessionID: recipient, InReplyTo: inReplyTo}
	boundary, err := peerMessageBoundary(message.ID, senderRecord, text, inReplyTo)
	if err != nil {
		return peer.Message{}, fmt.Errorf("%w: %v", peer.ErrInvalid, err)
	}
	started, err := m.startPeerMessageTurn(ctx, loaded, recipient, boundary, nil)
	if err != nil {
		return peer.Message{}, err
	}
	if started {
		message.Delivery = peer.DeliveryStarted
		return message, nil
	}
	if err := m.informPeerMessage(ctx, loaded, recipient, boundary); err != nil {
		return peer.Message{}, err
	}
	message.Delivery = peer.DeliveryPending
	return message, nil
}

// reactToPullRequestStatus starts a turn for an actionable pull-request
// status boundary the way SendPeerMessage does for a message. It reports
// false, having recorded nothing, when it can't, and the informer then
// informs the boundary like any other.
func (m *Manager) reactToPullRequestStatus(ctx context.Context, loaded *runtime, sessionID string, boundary droids.BoundaryMessage, admit func() bool) bool {
	if err := m.beginAdmission(); err != nil {
		return false
	}
	defer m.endAdmission()
	started, err := m.startPeerMessageTurn(ctx, loaded, sessionID, boundary, admit)
	return err == nil && started
}

func validatePeerMessage(sender, recipient, text, inReplyTo string) error {
	switch {
	case !identifier.Valid(recipient, "session_"):
		return fmt.Errorf("%w: sessionId must be a session ID", peer.ErrInvalid)
	case recipient == sender:
		return fmt.Errorf("%w: a session can't message itself", peer.ErrInvalid)
	case strings.TrimSpace(text) == "":
		return fmt.Errorf("%w: the message is blank", peer.ErrInvalid)
	case len(text) > peer.MaxMessageBytes:
		return fmt.Errorf("%w: the message exceeds %d bytes", peer.ErrInvalid, peer.MaxMessageBytes)
	case !utf8.ValidString(text) || strings.IndexByte(text, 0) >= 0:
		return fmt.Errorf("%w: the message must be UTF-8 without NUL", peer.ErrInvalid)
	case inReplyTo != "" && !identifier.Valid(inReplyTo, peer.MessageIDPrefix):
		return fmt.Errorf("%w: inReplyTo must be a peer message ID", peer.ErrInvalid)
	}
	return nil
}

// peerMessageBoundary is the context the recipient's model reads, framed by
// droids as "[peer_message from <sender ID>]".
func peerMessageBoundary(id string, sender SessionRecord, text, inReplyTo string) (droids.BoundaryMessage, error) {
	name := rendererSafePeerName(sender.Name)
	from := "session " + sender.ID
	if name != "" {
		from = fmt.Sprintf("session %q (%s)", name, sender.ID)
	}
	heading := "Message " + id + " from " + from
	if inReplyTo != "" {
		heading += ", in reply to " + inReplyTo
	}
	details, err := droids.EncodeDetails(struct {
		Version         int    `json:"version"`
		MessageID       string `json:"messageId"`
		SenderSessionID string `json:"senderSessionId"`
		SenderName      string `json:"senderName,omitempty"`
		InReplyTo       string `json:"inReplyTo,omitempty"`
		Text            string `json:"text"`
	}{1, id, sender.ID, name, inReplyTo, text})
	if err != nil {
		return droids.BoundaryMessage{}, err
	}
	return droids.BoundaryMessage{
		ID: id, Kind: peer.BoundaryKind, Source: sender.ID,
		Content: []droids.InputContent{droids.TextInput{Text: heading + ":\n" + text}},
		Details: details,
	}, nil
}

// startPeerMessageTurn records boundary and starts the turn that reads it in
// one droids operation, when loaded can start a turn now and admit, if not
// nil, still holds. It reports false, having recorded nothing, when it can't.
func (m *Manager) startPeerMessageTurn(ctx context.Context, loaded *runtime, sessionID string, boundary droids.BoundaryMessage, admit func() bool) (bool, error) {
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

// informPeerMessage leaves boundary pending in loaded's droid, where a
// running turn reads it at its next model boundary, and makes sure a turn
// starts for it if the session is or becomes idle.
func (m *Manager) informPeerMessage(ctx context.Context, loaded *runtime, sessionID string, boundary droids.BoundaryMessage) error {
	loaded.mu.Lock()
	err := informBoundary(ctx, loaded.droid, loaded.events, sessionID, boundary)
	if err != nil && boundaryReceived(context.WithoutCancel(ctx), loaded.droid, boundary) {
		err = nil
	}
	if err == nil {
		loaded.peerMessagesPending.Store(true)
	}
	loaded.mu.Unlock()
	switch {
	case errors.Is(err, droids.ErrBusy):
		return peer.ErrFull
	case err != nil:
		return fmt.Errorf("%w: %v", peer.ErrUnavailable, err)
	}
	m.wakePeerMessages(sessionID)
	return nil
}

// wakePeerMessages makes sure a turn starts for sessionID's pending peer
// messages if they would otherwise wait on an idle session. Hooks call it
// when a turn or transition ends and when a runtime loads; it starts at most
// one worker per session.
func (m *Manager) wakePeerMessages(sessionID string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return
	}
	if worker := m.peerWakers[sessionID]; worker != nil {
		worker.dirty = true
		return
	}
	if m.peerWakers == nil {
		m.peerWakers = make(map[string]*mailboxReactionWorker)
	}
	m.peerWakers[sessionID] = &mailboxReactionWorker{}
	m.ops.Add(1)
	go m.runPeerWake(sessionID)
}

// wakePeerMessagesIfPending wakes loaded's session when it may hold unread
// peer messages.
func (m *Manager) wakePeerMessagesIfPending(loaded *runtime, sessionID string) {
	if loaded.peerMessagesPending.Load() || loaded.taskOutcomesPending.Load() {
		m.wakePeerMessages(sessionID)
	}
}

// notePendingPeerMessages records whether a runtime that just loaded holds
// peer messages left pending across a restart, and wakes it if so.
func (m *Manager) notePendingPeerMessages(loaded *runtime, sessionID string) {
	loaded.mu.Lock()
	id, err := pendingPeerMessage(context.Background(), loaded.droid, loaded.pullRequestReaction)
	if err == nil && id != "" {
		loaded.peerMessagesPending.Store(true)
	}
	loaded.mu.Unlock()
	if err == nil && id != "" {
		m.wakePeerMessages(sessionID)
	}
}

func (m *Manager) runPeerWake(sessionID string) {
	defer m.ops.Done()
	delay := 10 * time.Millisecond
	for {
		// Outcomes of settled background tasks join the pending boundaries
		// first, so the turn this worker starts reads them too.
		retry := m.flushTaskOutcomes(m.mailboxContext, sessionID)
		retry = m.reactToPeerMessages(m.mailboxContext, sessionID) || retry
		if !retry {
			m.mu.Lock()
			worker := m.peerWakers[sessionID]
			if !m.closed && worker != nil && worker.dirty {
				worker.dirty = false
				m.mu.Unlock()
				delay = 10 * time.Millisecond
				continue
			}
			delete(m.peerWakers, sessionID)
			m.mu.Unlock()
			return
		}
		timer := time.NewTimer(delay)
		select {
		case <-m.mailboxContext.Done():
			timer.Stop()
			m.mu.Lock()
			delete(m.peerWakers, sessionID)
			m.mu.Unlock()
			return
		case <-timer.C:
		}
		delay = min(delay*2, peerWakeMaxDelay)
	}
}

// reactToPeerMessages starts a reaction turn for sessionID's pending peer
// messages when nothing else will read them. It reports whether to try
// again: the session's admission was held without a turn whose end would
// wake it again.
func (m *Manager) reactToPeerMessages(ctx context.Context, sessionID string) bool {
	m.mu.Lock()
	loaded := m.runtimes[sessionID]
	deleting := m.deleting[sessionID]
	m.mu.Unlock()
	// An unloaded session is woken when it loads.
	if loaded == nil || deleting || ctx.Err() != nil {
		return false
	}
	loaded.mu.Lock()
	// A running turn reads pending messages, and its end wakes the session
	// again. A queued follow-up's turn reads them when it starts.
	busy := loaded.activeRun != "" || loaded.followUps.Count > 0
	var pending string
	var err error
	if !busy {
		pending, err = pendingPeerMessage(ctx, loaded.droid, loaded.pullRequestReaction)
		if err == nil && pending == "" {
			loaded.peerMessagesPending.Store(false)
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

// pendingPeerMessage returns the ID of the first peer message pending in
// droid, or "" when none is. reaction's boundary counts as one while it still
// holds.
func pendingPeerMessage(ctx context.Context, droid *droids.Droid, reaction *pendingPullRequestReaction) (string, error) {
	snapshot, err := droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
	if err != nil {
		return "", err
	}
	for _, pending := range snapshot.Pending.Boundaries {
		if pending.Message.Kind == peer.BoundaryKind || pending.Message.Kind == subagent.PostKind || pending.Message.Kind == bgtask.BoundaryKind ||
			reaction != nil && pending.Message.ID == reaction.id && reaction.admit() {
			return pending.Message.ID, nil
		}
	}
	return "", nil
}

// beginPeerDelivery counts a delivery between sender and recipient, which
// neither can be deleted during. It fails when the server is stopping or
// either session is being deleted.
func (m *Manager) beginPeerDelivery(sender, recipient string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	switch {
	case m.closed:
		return peer.ErrUnavailable
	case m.deleting[recipient]:
		return peer.ErrDeleting
	case m.deleting[sender]:
		return fmt.Errorf("%w: the sending session is being deleted", peer.ErrUnavailable)
	}
	m.peerDeliveries[sender]++
	m.peerDeliveries[recipient]++
	return nil
}

func (m *Manager) endPeerDelivery(sender, recipient string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, sessionID := range []string{sender, recipient} {
		if m.peerDeliveries[sessionID]--; m.peerDeliveries[sessionID] <= 0 {
			delete(m.peerDeliveries, sessionID)
		}
	}
}

func rendererSafePeerName(value string) string {
	value = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) {
			return ' '
		}
		return r
	}, strings.ToValidUTF8(value, "�"))
	value = strings.Join(strings.Fields(value), " ")
	if len(value) <= 256 {
		return value
	}
	end := 256
	for end > 0 && !utf8.RuneStart(value[end]) {
		end--
	}
	return value[:end]
}

// DiscoverPeers lists the persistent sessions sender can message.
func (m *Manager) DiscoverPeers(ctx context.Context, sender string, limit int) ([]peer.Session, error) {
	if limit <= 0 || limit > 20 {
		limit = 20
	}
	records, err := m.store.ListSessions(ctx, "")
	if err != nil {
		return nil, err
	}
	out := make([]peer.Session, 0, min(limit, len(records)))
	for _, r := range records {
		if r.ID == sender || !r.Persistent || r.ArchivedAt != nil {
			continue
		}
		availability, deleting := m.peerAvailability(r.ID)
		if deleting {
			continue
		}
		out = append(out, peer.Session{ID: r.ID, Name: rendererSafePeerName(r.Name), CWD: r.CWD, ParentSessionID: r.ParentSessionID, Availability: availability})
		if len(out) == limit {
			break
		}
	}
	return out, nil
}

// DiscoverChildSessions lists the persistent sessions whose stored parent is
// sender, most recently active first, each with its number of descendants.
func (m *Manager) DiscoverChildSessions(ctx context.Context, sender string, limit int) ([]peer.Session, error) {
	if limit <= 0 || limit > 50 {
		limit = 50
	}
	records, err := m.store.ListSessions(ctx, "")
	if err != nil {
		return nil, err
	}
	children := map[string][]SessionRecord{}
	for _, r := range records {
		if r.Persistent && r.ArchivedAt == nil && r.ParentSessionID != "" {
			children[r.ParentSessionID] = append(children[r.ParentSessionID], r)
		}
	}
	var descendants func(string, map[string]bool) int
	descendants = func(id string, seen map[string]bool) int {
		count := 0
		for _, child := range children[id] {
			if seen[child.ID] {
				continue
			}
			seen[child.ID] = true
			count += 1 + descendants(child.ID, seen)
		}
		return count
	}
	direct := append([]SessionRecord(nil), children[sender]...)
	sort.Slice(direct, func(i, j int) bool {
		if !direct[i].UpdatedAt.Equal(direct[j].UpdatedAt) {
			return direct[i].UpdatedAt.After(direct[j].UpdatedAt)
		}
		return direct[i].ID < direct[j].ID
	})
	out := make([]peer.Session, 0, min(limit, len(direct)))
	for _, r := range direct {
		if r.ID == sender {
			continue
		}
		availability, deleting := m.peerAvailability(r.ID)
		if deleting {
			continue
		}
		count := descendants(r.ID, map[string]bool{sender: true, r.ID: true})
		out = append(out, peer.Session{ID: r.ID, Name: rendererSafePeerName(r.Name), CWD: r.CWD, ParentSessionID: r.ParentSessionID, Availability: availability, Descendants: &count})
		if len(out) == limit {
			break
		}
	}
	return out, nil
}

// peerAvailability reports whether a session is running a turn and whether
// it is being deleted.
func (m *Manager) peerAvailability(sessionID string) (availability string, deleting bool) {
	m.mu.Lock()
	loaded := m.runtimes[sessionID]
	deleting = m.deleting[sessionID]
	m.mu.Unlock()
	availability = "idle"
	if loaded != nil {
		loaded.mu.Lock()
		if loaded.activeRun != "" {
			availability = "busy"
		}
		loaded.mu.Unlock()
	}
	return availability, deleting
}

var _ peer.Service = (*Manager)(nil)
